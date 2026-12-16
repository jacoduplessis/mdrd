import Foundation

/// Calls `onChange` on the main actor whenever the file at `url` is written,
/// or replaced by an atomic save (how most editors save). Bursts of events are
/// coalesced; a file written continuously still updates at least twice a
/// second.
@MainActor
final class FileWatcher {
    let url: URL
    private let onChange: @MainActor () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var debounce: Task<Void, Never>?
    private var reattach: Task<Void, Never>?
    private var firstUnreportedChange: ContinuousClock.Instant?

    init(url: URL, onChange: @escaping @MainActor () -> Void) {
        self.url = url
        self.onChange = onChange
        attach(attempt: 0)
    }

    isolated deinit {
        source?.cancel()
        debounce?.cancel()
        reattach?.cancel()
    }

    /// Starts watching whatever file is at `url` now. Returns false if there
    /// is none; it then keeps checking (quickly at first, since a file can be
    /// missing for a moment during a save) and reports a change once it appears.
    @discardableResult
    private func attach(attempt: Int) -> Bool {
        source?.cancel()
        source = nil
        let fd = open(url.path(percentEncoded: false), O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else {
            let delay: Duration = attempt < 20 ? .milliseconds(250) : .seconds(2)
            reattach = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                if self.attach(attempt: attempt + 1) { self.changed() }
            }
            return false
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.handleEvent() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        return true
    }

    private func handleEvent() {
        guard let event = source?.data else { return }
        // The watched inode is gone (atomic save, move, delete): follow the
        // path to the new file, or wait for one to appear.
        if !event.isDisjoint(with: [.delete, .rename, .revoke]), !attach(attempt: 0) { return }
        changed()
    }

    private func changed() {
        let now = ContinuousClock.now
        let first = firstUnreportedChange ?? now
        firstUnreportedChange = first
        let delay: Duration = now - first >= .milliseconds(500) ? .zero : .milliseconds(120)
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.firstUnreportedChange = nil
            self.onChange()
        }
    }
}
