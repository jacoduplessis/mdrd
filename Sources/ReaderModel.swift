import AppKit
import WebKit
import os

private let log = Logger(subsystem: "local.mdrd.MarkdownReader", category: "render")

/// Owns one window's web view and keeps it in sync with the document.
///
/// The web view is locked down: WebKit Lockdown Mode, no JavaScript from the
/// page, no persistent storage, local images only through `LocalImageHandler`,
/// and every navigation vetted by `NavigationGuard`. The app's own small
/// scripts (swap content, zoom, jump to heading) run in a separate content
/// world the page cannot reach.
/// What a window shows: the rendered document or its Markdown source.
enum ViewMode: Sendable {
    case rendered, source
}

/// One render of a document: the rendered page body and the source view body.
struct RenderOutput: Sendable {
    let rendered: RenderedMarkdown
    let sourceHTML: String

    static func make(_ markdown: String, fileURL: URL?) -> RenderOutput? {
        guard let rendered = MarkdownRenderer.render(markdown, documentURL: fileURL) else { return nil }
        return RenderOutput(rendered: rendered, sourceHTML: MarkdownRenderer.sourceHTML(markdown))
    }
}

@MainActor
@Observable
final class ReaderModel {
    let page: WebPage
    private(set) var outline: [OutlineItem] = []
    private(set) var mode = ViewMode.rendered

    @ObservationIgnored private var pageLoaded = false
    @ObservationIgnored private var style = ReaderStyle()
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var bodies: [ViewMode: String] = [:]
    @ObservationIgnored private var scrollPositions: [ViewMode: Double] = [:]
    // At most one render runs at a time. A request that arrives meanwhile
    // cancels it and waits; only the newest waiting request is kept.
    @ObservationIgnored private var rendering: Task<Void, Never>?
    @ObservationIgnored private var queued: (@Sendable () -> RenderOutput?)?

    @ObservationIgnored private let stylesheet: String

    /// `openLink` receives the destination of every clicked link (see
    /// `LinkRouter`); tests pass a recorder instead.
    init(openLink: @escaping @MainActor (URL) -> Void = LinkRouter.open, stylesheet: String = ReaderModel.bundledStylesheet) {
        self.stylesheet = stylesheet
        page = WebPage(configuration: Self.makeConfiguration(), navigationDecider: NavigationGuard(openLink: openLink))
    }

    static func makeConfiguration() -> WebPage.Configuration {
        var configuration = WebPage.Configuration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultNavigationPreferences.allowsContentJavaScript = false
        configuration.defaultNavigationPreferences.isLockdownModeEnabled = true
        if let scheme = URLScheme(ImagePolicy.scheme) {
            configuration.urlSchemeHandlers[scheme] = LocalImageHandler()
        }
        return configuration
    }

    /// Shows the document as opened, and from then on re-renders whenever
    /// the file changes on disk.
    func show(_ markdown: String, fileURL: URL?, style: ReaderStyle) {
        self.style = style
        watch(fileURL)
        log.debug("Rendering \(markdown.utf8.count) bytes")
        schedule { RenderOutput.make(markdown, fileURL: fileURL) }
    }

    /// The document was renamed or moved: follow it and show what is on disk.
    func documentMoved(to newURL: URL?) {
        watch(newURL)
        reloadFromDisk()
    }

    func setStyle(_ newStyle: ReaderStyle) {
        style = newStyle
        guard pageLoaded else { return }   // load() applies it when done
        Task { await applyStyle() }
    }

    /// Switches between the rendered page and the source. Each keeps its own
    /// scroll position.
    func setMode(_ newMode: ViewMode) {
        guard newMode != mode else { return }
        let oldMode = mode
        mode = newMode
        Task {
            scrollPositions[oldMode] = await scrollOffset()
            await display()
            await scroll(to: scrollPositions[newMode] ?? 0)
        }
    }

    /// Scrolls to a heading, switching back to the rendered page if needed.
    func reveal(_ item: OutlineItem) {
        Task {
            if mode == .source {
                scrollPositions[.source] = await scrollOffset()
                mode = .rendered
                await display()
            }
            _ = try? await page.callJavaScript(
                "document.getElementById(id)?.scrollIntoView({ block: 'start', behavior: 'smooth' })",
                arguments: ["id": item.id], contentWorld: .defaultClient)
        }
    }

    // MARK: Rendering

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
        schedule {
            // If the file is gone or unreadable, keep showing what we have.
            guard let markdown = try? DocumentText.read(contentsOf: fileURL) else { return nil }
            return RenderOutput.make(markdown, fileURL: fileURL)
        }
    }

    private func schedule(_ render: @escaping @Sendable () -> RenderOutput?) {
        guard rendering == nil else {
            queued = render
            rendering?.cancel()
            return
        }
        rendering = Task {
            defer { renderingFinished() }
            guard let output = await Self.run(render), !Task.isCancelled else { return }
            outline = output.rendered.outline
            bodies = [.rendered: output.rendered.bodyHTML, .source: output.sourceHTML]
            await display()
        }
    }

    private func renderingFinished() {
        rendering = nil
        if let next = queued {
            queued = nil
            schedule(next)
        }
    }

    /// Runs the render off the main actor, as a child of the calling task so
    /// that cancelling the task stops the render early.
    @concurrent
    private nonisolated static func run(_ render: @Sendable () -> RenderOutput?) async -> RenderOutput? {
        render()
    }

    /// The first time, loads a page; afterwards swaps the content in place,
    /// which keeps the scroll position and avoids a flash.
    private func display() async {
        guard let body = bodies[mode] else { return }
        if pageLoaded, await replaceContent(with: body) { return }
        await load(body)
    }

    private func load(_ bodyHTML: String) async {
        pageLoaded = false
        let html = MarkdownRenderer.page(body: bodyHTML, stylesheet: stylesheet, style: style)
        do {
            for try await _ in page.load(html: html) {}
            pageLoaded = true
            await applyStyle()   // in case it changed while loading
        } catch {
            // Superseded by a newer load, or the web process died; the next
            // render starts over with a full load.
        }
    }

    private func replaceContent(with bodyHTML: String) async -> Bool {
        let replaced = try? await page.callJavaScript(
            """
            const main = document.getElementById(id);
            if (!main) return false;
            main.innerHTML = html;
            return true;
            """,
            arguments: ["id": MarkdownRenderer.contentElementID, "html": bodyHTML], contentWorld: .defaultClient)
        return replaced as? Bool == true
    }

    private func applyStyle() async {
        _ = try? await page.callJavaScript(
            """
            const root = document.documentElement;
            root.style.zoom = String(zoom);
            root.dataset.theme = theme;
            root.style.setProperty('--reader-font', font);
            """,
            arguments: [
                "zoom": Preferences.clampedZoom(style.zoom),
                "theme": style.theme.rawValue,
                "font": style.font.cssFamily,
            ],
            contentWorld: .defaultClient)
    }

    private func scrollOffset() async -> Double {
        let offset = try? await page.callJavaScript("return window.scrollY", contentWorld: .defaultClient)
        return (offset as? NSNumber)?.doubleValue ?? 0
    }

    private func scroll(to offset: Double) async {
        _ = try? await page.callJavaScript(
            "window.scrollTo(0, y)", arguments: ["y": offset], contentWorld: .defaultClient)
    }

    static let bundledStylesheet: String = {
        guard let url = Bundle.main.url(forResource: "reader", withExtension: "css"),
              let css = try? String(contentsOf: url, encoding: .utf8)
        else { return "" }
        return css
    }()
}

/// Allows exactly two navigations: loading our own generated page, and
/// jumping to an anchor within it. A click on an `mdrd-open:` link is
/// cancelled and its destination handed to `openLink`; everything else
/// (drag-and-drop, redirects, …) is cancelled.
struct NavigationGuard: WebPage.NavigationDeciding {
    let openLink: @MainActor (URL) -> Void

    func decidePolicy(
        for action: WebPage.NavigationAction,
        preferences: inout WebPage.NavigationPreferences
    ) async -> WKNavigationActionPolicy {
        preferences.allowsContentJavaScript = false
        preferences.isLockdownModeEnabled = true
        guard let url = action.request.url else { return .cancel }
        let address = url.absoluteString
        switch action.navigationType {
        case .other where address == "about:blank":
            return .allow
        case .linkActivated where address.hasPrefix("about:blank#"):
            return .allow
        case .linkActivated:
            if let target = LinkPolicy.target(fromPageHref: url) { openLink(target) }
            return .cancel
        default:
            return .cancel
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
