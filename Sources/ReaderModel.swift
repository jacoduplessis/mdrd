import AppKit
import os

private let log = Logger(subsystem: "local.mdrd.MarkdownReader", category: "render")

/// What a window shows: the rendered document or its Markdown source.
enum ViewMode: Sendable {
    case rendered, source
}

/// One render of a document: the rendered text and the source view.
struct RenderOutput: Sendable {
    let markdown: String
    let document: RenderedDocument
    let source: SourceDocument
    /// Where the document's local images may come from.
    let imageRoot: String?

    static func make(_ markdown: String, fileURL: URL?, style: ReaderStyle) -> RenderOutput? {
        let options = RenderOptions(mode: .reader, style: style)
        guard let document = AttributedRenderer.render(markdown, documentURL: fileURL, options: options) else { return nil }
        return RenderOutput(markdown: markdown, document: document, source: AttributedRenderer.source(markdown, options: options),
                            imageRoot: fileURL.flatMap(ImagePolicy.imageRoot(for:)))
    }
}

/// Owns one window's document view and keeps it in sync with the file and
/// the reading settings.
@MainActor
@Observable
final class ReaderModel {
    @ObservationIgnored let view = DocumentTextView()
    private(set) var outline: [OutlineItem] = []
    private(set) var mode = ViewMode.rendered

    @ObservationIgnored private var style = ReaderStyle()
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var current: RenderOutput?
    @ObservationIgnored private var positions: [ViewMode: ScrollPosition] = [:]
    // At most one render runs at a time. Requests only record what is wanted
    // (new text, a reload from disk, or the current style); each render starts
    // from the latest of all of them, and a request that arrives meanwhile
    // cancels it, so the next one starts over with everything up to date.
    private enum Content: Sendable { case text(String), disk(URL) }
    @ObservationIgnored private var pending: Content?
    @ObservationIgnored private var pendingID = 0
    @ObservationIgnored private var needsRender = false
    @ObservationIgnored private var rendering: Task<Void, Never>?

    /// `openLink` receives the destination of every clicked link (see
    /// `LinkRouter`); tests pass a recorder instead.
    init(openLink: @escaping @MainActor (URL) -> Void = LinkRouter.open) {
        view.openLink = openLink
        view.apply(Palette(style.theme), maxTextWidth: maxTextWidth)
    }

    isolated deinit {
        rendering?.cancel()
    }

    /// Shows the document as opened, and from then on re-renders whenever
    /// the file changes on disk.
    func show(_ markdown: String, fileURL: URL?, style: ReaderStyle) {
        self.style = style
        watch(fileURL)
        log.debug("Rendering \(markdown.utf8.count) bytes")
        request(.text(markdown))
    }

    /// The document was renamed or moved: follow it and show what is on disk.
    func documentMoved(to newURL: URL?) {
        watch(newURL)
        reloadFromDisk()
    }

    /// Size, theme or font changed: render again.
    func setStyle(_ newStyle: ReaderStyle) {
        guard newStyle != style else { return }
        style = newStyle
        request(nil)
    }

    /// Switches between the rendered document and the source. Each keeps its
    /// own place.
    func setMode(_ newMode: ViewMode) {
        guard newMode != mode else { return }
        positions[mode] = view.position
        mode = newMode
        display(at: positions[newMode] ?? .top)
    }

    /// Scrolls to a heading, switching back to the rendered document if needed.
    func reveal(_ item: OutlineItem) {
        if mode == .source { setMode(.rendered) }
        view.scroll(toCharacter: item.location)
    }

    func showFind() {
        view.showFindBar()
    }

    /// Prints (or saves as PDF) the document: White theme, print size, the
    /// reader's font, with images.
    func printDocument() {
        guard let window = view.scrollView.window else { return }
        let info = PrintDocument.configure(NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo())
        Task {
            guard let printable = await makePrintView(for: info) else { return }
            NSPrintOperation(view: printable, printInfo: info).runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        }
    }

    func makePrintView(for info: NSPrintInfo) async -> NSTextView? {
        guard let markdown = current?.markdown else { return nil }
        return await PrintDocument.makeView(markdown, fileURL: fileURL, font: style.font, printInfo: info)
    }

    // MARK: Rendering

    private var maxTextWidth: CGFloat? {
        mode == .source ? nil : 800 * Preferences.clampedZoom(style.zoom)
    }

    private func watch(_ url: URL?) {
        fileURL = url
        guard watcher?.url != url else { return }
        watcher = url.map { url in
            FileWatcher(url: url) { [weak self] in self?.reloadFromDisk() }
        }
    }

    private func reloadFromDisk() {
        guard let fileURL else { return }
        log.debug("File changed on disk; reloading")
        request(.disk(fileURL))
    }

    /// Asks for a render with the current style, of `content` if given (else
    /// of whatever is pending or shown).
    private func request(_ content: Content?) {
        if let content {
            pending = content
            pendingID += 1
        }
        needsRender = true
        if let rendering {
            rendering.cancel()   // it starts the next render as it ends
        } else {
            startRender()
        }
    }

    private func startRender() {
        guard needsRender, let content = pending ?? current.map({ .text($0.markdown) }) else { return }
        needsRender = false
        let contentID = pendingID, style = style, fileURL = fileURL
        rendering = Task { [weak self] in
            let output = await Self.run {
                let markdown: String
                switch content {
                case .text(let text):
                    markdown = text
                case .disk(let url):
                    // If the file is gone or unreadable, keep showing what we have.
                    guard let text = try? DocumentText.read(contentsOf: url) else { return nil }
                    markdown = text
                }
                return RenderOutput.make(markdown, fileURL: fileURL, style: style)
            }
            guard let self else { return }
            rendering = nil
            if !Task.isCancelled {
                if pendingID == contentID { pending = nil }
                if let output { present(output) }
            }
            startRender()
        }
    }

    private func present(_ output: RenderOutput) {
        let position = current == nil ? .top : view.position
        current = output
        outline = output.document.outline
        display(at: position)
    }

    /// Runs the render off the main actor, as a child of the calling task so
    /// that cancelling the task stops the render early.
    @concurrent
    private nonisolated static func run(_ render: @Sendable () -> RenderOutput?) async -> RenderOutput? {
        render()
    }

    private func display(at position: ScrollPosition) {
        guard let current else { return }
        view.apply(Palette(style.theme), maxTextWidth: maxTextWidth)
        switch mode {
        case .rendered:
            view.setSourceMode(false, lineStarts: [])
            view.show(current.document.text, anchors: current.document.anchors, images: current.document.images,
                      imageRoot: current.imageRoot, at: position)
        case .source:
            view.setSourceMode(true, lineStarts: current.source.lineStarts)
            view.show(current.source.text, anchors: [:], images: [], at: position)
        }
    }
}

/// What happens when the user clicks a link. Never runs or opens a local
/// file other than a Markdown document; never contacts a host by itself.
@MainActor
enum LinkRouter {
    static func open(_ url: URL) {
        switch LinkPolicy.classify(url, documentDirectory: nil) {
        case .external(let target):
            NSWorkspace.shared.open(target)
        case .markdown(let file):
            Task {
                do {
                    _ = try await NSDocumentController.shared.openDocument(withContentsOf: file, display: true)
                } catch {
                    NSApp.presentError(error)
                }
            }
        case .localFile(let file):
            if FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            } else {
                NSSound.beep()
            }
        case .anchor, .blocked:
            NSSound.beep()
        }
    }
}
