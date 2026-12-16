import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

// Headless tests of the real web view setup (ReaderModel + NavigationGuard +
// LocalImageHandler). Run with `./build.sh test`.
//
// Links are recorded instead of opened, and a local TCP listener catches any
// network connection the page might make.

@main
@MainActor
struct WebKitTests {
    static var failures = 0
    static var opened: [URL] = []

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do { try await run() } catch { check(false, "unexpected error: \(error)") }
            print(failures == 0 ? "\nAll WebKit tests passed." : "\n\(failures) WebKit test(s) FAILED.")
            exit(failures == 0 ? 0 : 1)
        }
        app.run()
    }

    static func run() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "mdrd-webkit-tests-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let listener = try LocalListener()

        let stylesheet = try String(contentsOfFile: "Resources/reader.css", encoding: .utf8)
        let model = ReaderModel(openLink: { opened.append($0) }, stylesheet: stylesheet)
        let page = model.page
        let document = scratch.appending(path: "doc.md")
        try writeImages(to: scratch)
        let markdown = """
            # Top

            Formats: ![png](i.png) ![jpeg](i.jpg) ![gif](i.gif) ![webp](i.webp) ![svg](i.svg)

            Links: [md](other.md) [web](http://127.0.0.1:\(listener.port)/clicked)
            [file](/etc/hosts) [anchor](#top) [bad](javascript:alert(1))

            Remote image: ![remote](http://127.0.0.1:\(listener.port)/pixel.png)

            <img src="http://127.0.0.1:\(listener.port)/raw.png"><script>document.title = 'SCRIPT RAN'</script>

            \(String(repeating: "Filler paragraph so the page scrolls.\n\n", count: 80))
            Last line.
            """
        try Data(markdown.utf8).write(to: document)
        model.show(markdown, fileURL: document, style: ReaderStyle())
        check(await waitFor(page, "document.body?.innerText.includes('Last line.')"), "document loads")

        // Lockdown Mode is really on.
        check(await js(page, "return typeof WebAssembly") as? String == "undefined", "Lockdown Mode is active (no WebAssembly)")
        check(await js(page, "return document.title") as? String != "SCRIPT RAN", "page scripts do not run")

        // Images arrive through the mdrd-image: handler, in every allowed format.
        _ = await waitFor(page, "Array.from(document.images).every(i => i.complete)")
        for (alt, decoded) in await imageStates(page) {
            check(decoded, "\(alt) image decodes under Lockdown Mode")
        }

        // Clicks reach the router with the real destination; nothing else opens.
        for index in 0..<5 {
            _ = await js(page, """
                document.getElementById('\(MarkdownRenderer.contentElementID)')
                    .querySelectorAll('p:nth-of-type(2) a, p:nth-of-type(2) span')[\(index)]?.click()
                """)
        }
        try await Task.sleep(for: .milliseconds(800))
        let expected = [
            URL(filePath: scratch.path(percentEncoded: false) + "other.md"),
            URL(string: "http://127.0.0.1:\(listener.port)/clicked")!,
            URL(filePath: "/etc/hosts"),
        ]
        check(opened.map(\.standardized) == expected.map(\.standardized),
              "clicks open exactly md, web and file links (got \(opened.map(\.absoluteString)))")

        // Nothing contacted the network: not the click, the remote image, or raw HTML.
        try await Task.sleep(for: .milliseconds(700))
        check(listener.acceptedConnections() == 0, "no network connections were made")

        // Live updates swap content in place; zoom applies.
        _ = await js(page, "window.marker = 42")
        try Data((markdown + "\n\nAppended on disk.").utf8).write(to: document, options: .atomic)
        check(await waitFor(page, "document.body.innerText.includes('Appended on disk.')"), "atomic save on disk reloads the view")
        check(await js(page, "return window.marker") as? Int == 42, "reload swaps content without a new page load")
        model.setStyle(ReaderStyle(zoom: 1.5, theme: .night, font: .georgia))
        check(await waitFor(page, "document.documentElement.style.zoom === '1.5'"), "zoom applies")
        check(await waitFor(page, "document.documentElement.dataset.theme === 'night'"), "theme applies")
        check(await waitFor(page, "getComputedStyle(document.body).fontFamily.includes('Georgia')"), "font applies")
        check(await js(page, "return getComputedStyle(document.body).color") as? String == "rgb(176, 176, 176)", "night theme text colour")

        // Every offered font really renders under Lockdown Mode (not a fallback).
        for font in ReaderFont.installed where font != .sanFrancisco {
            let differs = await js(page, """
                const width = (fontFamily) => {
                    const span = document.createElement('span');
                    span.textContent = 'Hamburgefonstiv 0123 WWWiii';
                    span.style.fontFamily = fontFamily;
                    span.style.fontSize = '40px';
                    document.body.appendChild(span);
                    const result = span.getBoundingClientRect().width;
                    span.remove();
                    return result;
                };
                const own = width(family + ', monospace');
                return own !== width('monospace') && own !== width('-apple-system');
                """, arguments: ["family": font.cssFamily])
            check(differs as? Bool == true, "\(font.label) renders under Lockdown Mode")
        }

        // Source view: escaped text, own scroll position, outline click goes back.
        _ = await js(page, "window.scrollTo(0, 120)")
        model.setMode(.source)
        check(await waitFor(page, "document.querySelector('pre.source') !== null"), "source view shows")
        check(await js(page, "return document.querySelector('pre.source').innerText.includes('<script>document.title')") as? Bool == true,
              "source view shows raw markup as text")
        check(await js(page, "return document.title") as? String != "SCRIPT RAN", "source view runs nothing")
        model.setMode(.rendered)
        check(await waitFor(page, "document.querySelector('pre.source') === null && window.scrollY > 0"),
              "rendered view restores its scroll position")
        model.setMode(.source)
        _ = await waitFor(page, "document.querySelector('pre.source') !== null")
        model.reveal(model.outline[0])
        check(await waitFor(page, "document.querySelector('pre.source') === null"), "outline click returns to the rendered view")
        check(model.mode == .rendered, "mode follows")

        // A rename shows what is on disk at the new location.
        let moved = scratch.appending(path: "moved.md")
        try FileManager.default.moveItem(at: document, to: moved)
        try Data("# Moved\n\nNew place.".utf8).write(to: moved, options: .atomic)
        model.documentMoved(to: moved)
        check(await waitFor(page, "document.body.innerText.includes('New place.')"), "rename re-reads from disk")
        check(model.outline.map(\.title) == ["Moved"], "outline follows the document")

        // Defense in depth: even raw injected markup in our page shell is inert.
        let raw = ReaderModel(openLink: { opened.append($0) })
        let injected = "<p id=x>static</p><script>document.getElementById('x').textContent='SCRIPT'</script>"
            + "<img src=nope onerror=\"document.getElementById('x').textContent='HANDLER'\">"
        for try await _ in raw.page.load(html: MarkdownRenderer.page(body: injected, stylesheet: "", style: ReaderStyle())) {}
        try await Task.sleep(for: .milliseconds(300))
        check(await js(raw.page, "return document.getElementById('x').textContent") as? String == "static",
              "injected script and event handler do not run")
    }

    // MARK: Helpers

    static func writeImages(to directory: URL) throws {
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let image = context.makeImage()!
        for (name, type) in [("i.png", UTType.png), ("i.jpg", .jpeg), ("i.gif", .gif)] {
            let destination = CGImageDestinationCreateWithURL(directory.appending(path: name) as CFURL, type.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
        // ImageIO cannot write WebP; a known-good 1×1 lossless WebP.
        try Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")!.write(to: directory.appending(path: "i.webp"))
        try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><rect width="4" height="4" fill="red"/></svg>"#.utf8)
            .write(to: directory.appending(path: "i.svg"))
    }

    static func imageStates(_ page: WebPage) async -> [(String, Bool)] {
        let states = await js(page, "return Array.from(document.images).map(i => [i.alt, i.naturalWidth > 0])") as? [[Any]] ?? []
        return states.compactMap { pair in
            guard let alt = pair.first as? String, let ok = pair.last as? Bool else { return nil }
            return (alt, ok)
        }
    }

    static func js(_ page: WebPage, _ body: String, arguments: [String: Any] = [:]) async -> Any? {
        try? await page.callJavaScript(body, arguments: arguments, contentWorld: .defaultClient)
    }

    static func waitFor(_ page: WebPage, _ condition: String, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await js(page, "return Boolean(\(condition))") as? Bool == true { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    static func check(_ condition: Bool, _ name: String) {
        if condition {
            print("  ok    \(name)")
        } else {
            failures += 1
            print("  FAIL  \(name)")
        }
    }
}

/// A TCP listener on 127.0.0.1 that counts incoming connections.
final class LocalListener {
    let port: UInt16
    private let socketFD: Int32

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        socketFD = fd
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { close(socketFD) }

    func acceptedConnections() -> Int {
        var count = 0
        while true {
            let client = accept(socketFD, nil, nil)
            guard client >= 0 else { return count }
            close(client)
            count += 1
        }
    }
}
