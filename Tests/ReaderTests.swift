import AppKit
import PDFKit

// Headless tests of the reader: ReaderModel + DocumentTextView + ImageLoader in
// an offscreen window, plus printing and the --pdf command. Run with
// `./build.sh test`.
//
// Links are recorded instead of opened; a local TCP listener catches any
// network connection a document might cause.

@main
@MainActor
struct ReaderTests {
    static var failures = 0
    static var opened: [URL] = []

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do { try await run() } catch { check(false, "unexpected error: \(error)") }
            print(failures == 0 ? "\nAll reader tests passed." : "\n\(failures) reader test(s) FAILED.")
            exit(failures == 0 ? 0 : 1)
        }
        app.run()
    }

    static func run() async throws {
        let fixtures = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Tests/fixtures", isDirectory: true).standardizedFileURL
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "mdrd-reader-tests-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let listener = try LocalListener()

        let model = ReaderModel(openLink: { opened.append($0) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 800), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = model.view.scrollView
        let textView = model.view.textView

        // Showcase: outline, text, images.
        let showcase = fixtures.appending(path: "showcase.md")
        let start = Date()
        model.show(try String(contentsOf: showcase, encoding: .utf8), fileURL: showcase, style: ReaderStyle())
        check(await until { textView.string.contains("That's it.") }, "showcase renders")
        check(Date().timeIntervalSince(start) < 1, "showcase shows in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        check(model.outline.map(\.title).prefix(3) == ["Markdown Reader showcase", "Text", "Lists"], "outline")
        check(await until { attachments(textView).contains { ($0.image?.size.width ?? 0) > 100 } },
              "local SVG image arrives via the thumbnail service")
        let svg = attachments(textView).compactMap { $0 as? FittingImageAttachment }.first
        check(svg.map { abs($0.naturalSize.width - 520) < 1 && abs($0.naturalSize.height - 90) < 1 } == true,
              "SVG is shown at the size it declares (\(svg.map { "\($0.naturalSize)" } ?? "none"))")
        if let svg, let layout = textView.layoutManager, let storage = textView.textStorage {
            var location = 0
            storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
                if value as AnyObject === svg { location = range.location; stop.pointee = true }
            }
            window.setContentSize(NSSize(width: 420, height: 800))
            layout.ensureLayout(forCharacterRange: NSRange(location: location, length: 1))
            let fitted = layout.attachmentSize(forGlyphAt: layout.glyphIndexForCharacter(at: location))
            check(fitted.width <= textView.textContainer!.size.width && fitted.width > 200, "image scales down to fit a narrower window (\(Int(fitted.width)) pt)")
            window.setContentSize(NSSize(width: 1000, height: 800))
        }

        // Images: a tall image on a Retina screen, one decode per distinct image, the memory budget.
        let tall = scratch.appending(path: "tall.png")
        let context = CGContext(data: nil, width: 2_000, height: 6_000, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 2_000, height: 6_000))
        let destination = CGImageDestinationCreateWithURL(tall as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        check(CGImageDestinationFinalize(destination), "test setup: tall PNG")
        let tallImage = await ImageLoader.bitmap(for: .local(tall), root: realPath(scratch), scale: 2)
        check(tallImage != nil, "a 2000 × 6000 image loads at 2x (\(tallImage.map { "\($0.image.width) × \($0.image.height) px" } ?? "nil"))")
        let dot = scratch.appending(path: "dot.png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!.write(to: dot)
        let repeated = (0..<12).map { ImageSlot(location: $0, source: .local(dot), alt: "dot") }
        var loaded: [LoadedImage?] = []
        await ImageLoader.load(repeated, root: realPath(scratch), scale: 2) { _, image in loaded.append(image) }
        check(loaded.count == 12 && Set(loaded.compactMap { $0.map { ObjectIdentifier($0.image as AnyObject) } }).count == 1,
              "twelve references to one image share one decode")
        loaded.removeAll()
        await ImageLoader.load([ImageSlot(location: 0, source: .local(dot), alt: "dot"), ImageSlot(location: 1, source: .local(tall), alt: "tall")],
                               root: realPath(scratch), scale: 2, budget: 1 << 20) { _, image in loaded.append(image) }
        check(loaded.count == 2 && loaded.compactMap { $0 }.count == 1, "images past the document's memory budget show their alt text")

        // Links: recorded with their real destination; anchors scroll; nothing else.
        click(textView, on: "link to example.com")
        click(textView, on: "Open the hostile test document")
        click(textView, on: "Reveal the images folder in Finder")
        check(opened == [URL(string: "https://example.com")!, fixtures.appending(path: "hostile.md"), URL(filePath: fixtures.path + "/images/")],
              "clicks open exactly the web, Markdown and folder links (got \(opened.map(\.absoluteString)))")
        opened.removeAll()
        model.view.scroll(toCharacter: textView.string.utf16.count - 1)
        click(textView, on: "Jump back to Text")
        let textHeading = model.outline.first { $0.title == "Text" }!
        check(opened.isEmpty && isNearTop(textView, textHeading.location), "anchor link scrolls to its heading")
        _ = model.view.textView(textView, clickedOnLink: URL(string: "file:///System/Applications/Calculator.app")!, at: 0)
        _ = model.view.textView(textView, clickedOnLink: "javascript:alert(1)", at: 0)
        check(opened.isEmpty, "forged link values are ignored")

        // Copy, drag and the context menu carry real addresses, never internal link values.
        let linkStart = textView.string.distance(of: "link to example.com")
        textView.setSelectedRange(NSRange(location: linkStart, length: "link to example.com".utf16.count))
        let board = NSPasteboard(name: NSPasteboard.Name("mdrd-tests-\(ProcessInfo.processInfo.processIdentifier)"))
        check(textView.writeSelection(to: board, types: [.rtf, .string]), "selection copies")
        let copied = board.data(forType: .rtf).flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) }
        let copiedLink = copied.flatMap { $0.length > 0 ? $0.attribute(.link, at: 1, effectiveRange: nil) : nil }
        check((copiedLink as? URL)?.absoluteString == "https://example.com" || (copiedLink as? String) == "https://example.com",
              "copied rich text links to the real address (got \(String(describing: copiedLink)))")
        let menuEvent = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        let menu = model.view.textView(textView, menu: NSMenu(), for: menuEvent, at: linkStart)
        let copyLink = menu?.items.first { $0.title == "Copy Link" }
        check((copyLink?.representedObject as? URL)?.absoluteString == "https://example.com", "context menu copies the real link address")
        let localLink = textView.string.distance(of: "Open the hostile test document")
        check(model.view.textView(textView, menu: NSMenu(), for: menuEvent, at: localLink)?.items.contains { $0.title == "Copy Link" } == false,
              "local links offer no Copy Link")
        let detection = NSMenuItem(title: "Data Detectors", action: #selector(NSTextView.toggleAutomaticDataDetection(_:)), keyEquivalent: "")
        textView.toggleAutomaticDataDetection(nil)
        check(!textView.validateUserInterfaceItem(detection) && !textView.isAutomaticDataDetectionEnabled, "data detection cannot be switched on")
        board.releaseGlobally()
        textView.setSelectedRange(NSRange(location: 0, length: 0))

        // Hostile document: blocked links are not links; nothing reaches the network.
        let hostile = fixtures.appending(path: "hostile.md")
        let hostileText = try String(contentsOf: hostile, encoding: .utf8)
            .replacingOccurrences(of: "https://example.com/pixel.gif", with: "http://127.0.0.1:\(listener.port)/pixel.gif")
        model.show(hostileText, fileURL: hostile, style: ReaderStyle())
        check(await until { textView.string.contains("SMB share") }, "hostile document renders")
        check(link(textView, on: "javascript") == nil && link(textView, on: "SMB share") == nil, "blocked links are not clickable")
        check(textView.string.contains("<script>document.body.innerHTML"), "raw HTML is shown as text")
        check(await until { !attachments(textView).isEmpty && attachments(textView).allSatisfy { $0.image != nil } }, "hostile images resolve")
        let shownImages = attachments(textView).filter { $0 is FittingImageAttachment }
        check(shownImages.count == 1, "only the document's own SVG is shown; the disguised and outside images are placeholders (\(shownImages.count) shown)")
        try await Task.sleep(for: .seconds(1))
        check(listener.acceptedConnections() == 0, "no network connections were made")

        // A file named like an image but not one becomes a placeholder.
        let doc = scratch.appending(path: "doc.md")
        try Data("not an image".utf8).write(to: scratch.appending(path: "fake.png"))
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
        let markdown = "# One\n\n![fake](fake.png) ![dot](data:image/png;base64,\(png.base64EncodedString()))\n\n"
            + String(repeating: "Filler paragraph for scrolling.\n\n", count: 120) + "# Two\n\nEnd one."
        try Data(markdown.utf8).write(to: doc)
        model.show(markdown, fileURL: doc, style: ReaderStyle())
        check(await until { textView.string.contains("End one.") }, "test document renders")
        check(await until { attachments(textView).count == 2 && attachments(textView).allSatisfy { $0.image != nil } }, "both images resolve")
        let sizes = attachments(textView).map { $0.bounds.size }
        check(sizes.count == 2 && sizes[0].width > 20 && sizes[0].height < 30, "disguised file shows the alt-text placeholder")
        check(sizes.count == 2 && sizes[1].width <= 2 && sizes[1].height <= 2, "inline data image loads at (about) its natural size")

        // Live reload keeps the reader's place; rename follows the file.
        model.view.scroll(to: ScrollPosition(character: fillerLocation(textView, 60), offset: 5))
        let place = model.view.position
        try Data((markdown + "\n\nAppended on disk.").utf8).write(to: doc, options: .atomic)
        check(await until { textView.string.contains("Appended on disk.") }, "atomic save on disk reloads")
        check(place.character > 0 && model.view.position == place, "reload keeps the reader's place (\(place) → \(model.view.position))")
        let moved = scratch.appending(path: "moved.md")
        try FileManager.default.moveItem(at: doc, to: moved)
        try Data("# Moved\n\nNew place.".utf8).write(to: moved, options: .atomic)
        model.documentMoved(to: moved)
        check(await until { textView.string.contains("New place.") && model.outline.map(\.title) == ["Moved"] }, "rename re-reads from disk")

        // Reading settings re-render the text.
        model.show(markdown, fileURL: doc, style: ReaderStyle())
        _ = await until { textView.string.contains("End one.") }
        model.view.scroll(to: ScrollPosition(character: fillerLocation(textView, 80), offset: 0))
        let beforeZoom = model.view.position.character
        model.setStyle(ReaderStyle(zoom: 1.5, theme: .night, font: .georgia))
        check(await until { (textView.textStorage?.attribute(.font, at: textView.string.distance(of: "Filler"), effectiveRange: nil) as? NSFont)?.pointSize == 24 },
              "zoom re-renders the text larger")
        check(abs(model.view.position.character - beforeZoom) < 40, "zoom keeps the reader's place")
        let bodyFont = textView.textStorage?.attribute(.font, at: textView.string.distance(of: "Filler"), effectiveRange: nil) as? NSFont
        check(bodyFont?.familyName == "Georgia", "font applies")
        check(textView.backgroundColor == Palette(.night).background && model.view.scrollView.appearance?.name == .darkAqua, "theme applies")
        model.setStyle(ReaderStyle())
        _ = await until { (textView.textStorage?.attribute(.font, at: textView.string.distance(of: "Filler"), effectiveRange: nil) as? NSFont)?.pointSize == 16 }

        // Requests that overlap a render are not lost.
        func fillerSize() -> CGFloat? {
            let location = textView.string.distance(of: "Filler")
            return location < 0 ? nil : (textView.textStorage?.attribute(.font, at: location, effectiveRange: nil) as? NSFont)?.pointSize
        }
        model.show(markdown + "\n\nFirst render.", fileURL: doc, style: ReaderStyle())
        model.setStyle(ReaderStyle(zoom: 2, theme: .night))   // while that first render runs
        check(await until { textView.string.contains("First render.") && fillerSize() == 32 }
              && textView.backgroundColor == Palette(.night).background, "a style change during a render applies")
        try Data((markdown + "\n\nChanged on disk.").utf8).write(to: doc, options: .atomic)
        model.documentMoved(to: doc)                          // reload from disk…
        model.setStyle(ReaderStyle())                         // …and a style change before it is done
        check(await until { textView.string.contains("Changed on disk.") && fillerSize() == 16 },
              "a style change during a reload keeps the reload")
        try Data(markdown.utf8).write(to: doc, options: .atomic)
        model.documentMoved(to: doc)
        _ = await until { !textView.string.contains("Changed on disk.") && textView.string.contains("End one.") }

        // Source view: the file itself, line numbers, own scroll position.
        model.view.scroll(to: ScrollPosition(character: fillerLocation(textView, 50), offset: 0))
        let renderedPlace = model.view.position
        model.setMode(.source)
        check(textView.string == markdown, "source view shows the file unchanged")
        check(model.view.scrollView.rulersVisible && textView.maxTextWidth == nil, "source view has line numbers and full width")
        check(model.view.position == .top, "source view starts at its own position")
        model.setMode(.rendered)
        check(renderedPlace.character > 0 && model.view.position == renderedPlace && !model.view.scrollView.rulersVisible,
              "rendered view restores its position")
        model.setMode(.source)
        model.reveal(model.outline.last!)
        check(model.mode == .rendered && isNearTop(textView, model.outline.last!.location),
              "outline click returns to the rendered view at the heading")

        // An image loading above the reader's place does not move the text.
        let imageDoc = scratch.appending(path: "pictures.md")
        try FileManager.default.copyItem(at: fixtures.appending(path: "images/diagram.svg"), to: scratch.appending(path: "diagram.svg"))
        let pictures = "# Pictures\n\n![diagram](diagram.svg)\n\n" + String(repeating: "Filler paragraph for scrolling.\n\n", count: 120)
        try Data(pictures.utf8).write(to: imageDoc)
        model.show(pictures, fileURL: imageDoc, style: ReaderStyle())
        _ = await until { attachments(textView).first?.image != nil }
        model.view.scroll(to: ScrollPosition(character: fillerLocation(textView, 60), offset: 0))
        let picturePlace = model.view.position
        try Data((pictures + "More.").utf8).write(to: imageDoc, options: .atomic)
        check(await until { textView.string.hasSuffix("More.") && attachments(textView).first?.image != nil },
              "document with an image reloads and the image returns")
        check(model.view.position == picturePlace, "image arriving above the reader's place keeps it (\(picturePlace) → \(model.view.position))")

        // A large document shows quickly and scrolls to its end.
        var big = ""
        for index in 0..<4_000 {
            big += "## Section \(index)\n\nSome **bold** text with a [link](https://example.com/\(index)) and `code`.\n\n"
            big += "- item\n- item\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet x = \(index)\n```\n\n"
        }
        let bigStart = Date()
        model.show(big, fileURL: nil, style: ReaderStyle())
        check(await until(timeout: .seconds(10)) { textView.string.hasSuffix("let x = 3999") }, "large document renders")
        let shown = Date().timeIntervalSince(bigStart)
        let middle = model.outline[2_000]
        let jumpStart = Date()
        model.reveal(middle)
        window.displayIfNeeded()
        let jumped = Date().timeIntervalSince(jumpStart)
        check(isNearTop(textView, middle.location), "large document: outline jump lands on its heading")
        model.reveal(model.outline.last!)
        check(isNearTop(textView, model.outline.last!.location), "large document: jump to the last heading reaches the end")
        let resizeStart = Date()
        window.setContentSize(NSSize(width: 900, height: 800))
        window.displayIfNeeded()
        let resized = Date().timeIntervalSince(resizeStart)
        let reloadStart = Date()
        model.view.show(NSAttributedString(attributedString: textView.attributedString()), anchors: [:], images: [], at: model.view.position)
        window.displayIfNeeded()
        let replaced = Date().timeIntervalSince(reloadStart)
        check(shown < 3 && jumped < 0.2 && resized < 0.2 && replaced < 0.2,
              String(format: "large document (%d KB): shows in %.2f s; jump %.0f ms, resize %.0f ms, replace %.0f ms",
                     big.utf8.count / 1024, shown, jumped * 1000, resized * 1000, replaced * 1000))
        model.show(markdown, fileURL: doc, style: ReaderStyle())
        _ = await until { textView.string.contains("End one.") }

        // Find and print.
        model.showFind()
        check(model.view.scrollView.isFindBarVisible, "find bar opens")
        let info = PrintDocument.a4()
        if let printable = await model.makePrintView(for: info) {
            let color = printable.textStorage?.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? NSColor
            check(printable.string.contains("End one.") && printable.appearance?.name == .aqua, "print copy has the document in light appearance")
            check(color != nil && color != Palette(.night).text, "print copy uses the White theme")
            check(attachments(printable).count == 2 && attachments(printable).allSatisfy { $0.image != nil }, "print copy has its images resolved")
            let pages = (try? PrintDocument.pdf(of: printable, printInfo: info))?.pages ?? 0
            check(pages >= 2, "print copy paginates (\(pages) A4 pages)")
        } else {
            check(false, "print copy")
        }
        let fence = String(repeating: "`", count: 3)
        let long = "# Long\n\n| a | b |\n|---|---|\n" + (0..<70).map { "| row \($0) | a longer note for row \($0) |" }.joined(separator: "\n")
            + "\n\n## Code\n\n\(fence)\n" + (0..<70).map { "line \($0)" }.joined(separator: "\n") + "\n\(fence)\n\n"
            + (0..<40).map { "## Heading \($0)\n\nText \($0).\n\n" }.joined()
        if let view = await PrintDocument.makeView(long, fileURL: nil, font: .sanFrancisco, printInfo: info) as? PrintTextView {
            let problems = pageBreakProblems(view, info)
            check(problems.isEmpty, "page breaks fall between lines, never after a heading" + (problems.isEmpty ? "" : ": \(problems.prefix(3))"))
        } else {
            check(false, "long print copy")
        }

        // The --pdf command.
        let pdf = scratch.appending(path: "showcase.pdf").path
        check(await PDFCommand.convert(showcase.path, to: pdf) == 0, "--pdf converts the showcase")
        if let document = PDFDocument(url: URL(filePath: pdf)) {
            let links = (0..<document.pageCount).flatMap { document.page(at: $0)!.annotations.compactMap(\.url) }
            check(document.pageCount >= 2 && (document.string ?? "").contains("That's it."), "PDF has the whole document on \(document.pageCount) pages")
            let page = document.page(at: 0)!.bounds(for: .mediaBox).size
            check(abs(page.width - 595.28) < 1 && abs(page.height - 841.89) < 1, "PDF pages are A4")
            check(links.contains(URL(string: "https://example.com")!) && links.allSatisfy { ["https", "http", "mailto"].contains($0.scheme) },
                  "PDF keeps web links and nothing else (\(links.count) links)")
        } else {
            check(false, "PDF is readable")
        }
        let hostilePDF = scratch.appending(path: "hostile.pdf").path
        check(await PDFCommand.convert(hostile.path, to: hostilePDF) == 0, "--pdf converts the hostile document")
        if let document = PDFDocument(url: URL(filePath: hostilePDF)) {
            let links = (0..<document.pageCount).flatMap { document.page(at: $0)!.annotations.compactMap(\.url) }
            check(links.allSatisfy { ["https", "http", "mailto"].contains($0.scheme) }, "hostile PDF has only web and mail links")
        }
        check(listener.acceptedConnections() == 0, "still no network connections")
        check(await PDFCommand.convert(scratch.appending(path: "missing.md").path, to: pdf) == 1, "--pdf reports an unreadable input")
        check(await PDFCommand.convert(hostile.path, to: hostile.path) == 2, "--pdf refuses to overwrite its input")
    }

    // MARK: Helpers

    static func click(_ textView: NSTextView, on needle: String) {
        let location = textView.string.distance(of: needle)
        guard location >= 0, let value = textView.textStorage?.attribute(.link, at: location, effectiveRange: nil) else {
            check(false, "link exists: \(needle)")
            return
        }
        _ = (textView.delegate as? DocumentTextView)?.textView(textView, clickedOnLink: value, at: location)
    }

    static func link(_ textView: NSTextView, on needle: String) -> Any? {
        let location = textView.string.distance(of: needle)
        return location >= 0 ? textView.textStorage?.attribute(.link, at: location, effectiveRange: nil) : nil
    }

    static func attachments(_ textView: NSTextView) -> [NSTextAttachment] {
        guard let storage = textView.textStorage else { return [] }
        var result: [NSTextAttachment] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment { result.append(attachment) }
        }
        return result
    }

    /// Whether the line holding `location` is at the top of the view (or on
    /// screen, if the document ends before it could get there).
    static func isNearTop(_ textView: NSTextView, _ location: Int) -> Bool {
        guard let layout = textView.layoutManager, let scrollView = textView.enclosingScrollView else { return false }
        let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: location), effectiveRange: nil)
        let visible = scrollView.contentView.bounds
        let y = line.minY + textView.textContainerOrigin.y - visible.minY
        let atEnd = visible.maxY >= textView.frame.height - 1
        return (y >= 0 && y < 40) || (atEnd && y >= 0 && y < visible.height)
    }

    /// Paginates `view` as printing does and lists breaks that cut through a
    /// line or leave a heading at the bottom of a page.
    static func pageBreakProblems(_ view: PrintTextView, _ info: NSPrintInfo) -> [String] {
        guard let layout = view.layoutManager, let container = view.textContainer else { return ["no layout"] }
        let pageHeight = info.paperSize.height - info.topMargin - info.bottomMargin
        var problems: [String] = []
        var top: CGFloat = 0
        while top < view.bounds.height - 1 {
            var bottom = min(top + pageHeight, view.bounds.height)
            view.adjustPageHeightNew(&bottom, top: top, bottom: bottom, limit: top + pageHeight / 2)
            guard bottom > top else { return problems + ["stuck at \(top)"] }
            if bottom < view.bounds.height - 1 {
                for step in 0...8 {
                    let point = NSPoint(x: container.size.width * CGFloat(step) / 8, y: bottom - 0.5)
                    let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndex(for: point, in: container), effectiveRange: nil)
                    if line.minY < bottom - 0.5 && line.maxY > bottom + 0.5 { problems.append("line cut at \(Int(bottom))") }
                }
                let last = layout.characterIndexForGlyph(at: layout.glyphIndex(for: NSPoint(x: 0, y: bottom - 1), in: container))
                if view.headings.contains(where: { NSLocationInRange(last, $0) }) { problems.append("heading ends page at \(Int(bottom))") }
            }
            top = bottom
        }
        return problems
    }

    /// Where the `index`th "Filler" paragraph starts.
    static func fillerLocation(_ textView: NSTextView, _ index: Int) -> Int {
        let string = textView.string as NSString
        var range = NSRange(location: 0, length: string.length)
        var found = 0
        for _ in 0...index {
            found = string.range(of: "Filler", range: range).location
            guard found != NSNotFound else { return 0 }
            range = NSRange(location: found + 1, length: string.length - found - 1)
        }
        return found
    }

    static func until(timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// The path as `realpath` resolves it (/var → /private/var), like ImagePolicy.
    static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path(percentEncoded: false), nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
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

private extension String {
    /// UTF-16 offset of `needle`, or -1.
    func distance(of needle: String) -> Int {
        let range = (self as NSString).range(of: needle)
        return range.location == NSNotFound ? -1 : range.location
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
