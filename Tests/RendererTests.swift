import AppKit

// Renderer and content-policy tests. Run with `./build.sh test`.
//
// Security properties checked on every fixture: in the preview nothing is
// clickable and nothing is loaded; in the reader every link value is an opaque
// `mdrd-open:` URL, and images are empty attachments for ImageLoader to fill.

@main
@MainActor
struct RendererTests {
    static var failures = 0

    static func main() throws {
        let fixtures = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Tests/fixtures", isDirectory: true)
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "mdrd-tests-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        testLinkPolicy(in: scratch)
        try testImagePolicy(in: scratch)
        for name in ["hostile.md", "showcase.md"] {
            let url = fixtures.appending(path: name)
            let markdown = try String(contentsOf: url, encoding: .utf8)
            assertPreviewInert(render(markdown, at: url), name)
            assertReaderLinksOpaque(render(markdown, at: url, mode: .reader), name)
            assertPrintLinksExternal(render(markdown, at: url, mode: .print), name)
        }
        testHostile(fixtures)
        testStructure()
        testTables()
        testInline()
        testReaderMode(in: scratch)
        testPrintMode(in: scratch)
        testLinkWarnings()
        testOutline()
        testSpacing()
        testOptions()
        testSource()
        testRobustness()

        print(failures == 0 ? "\nAll renderer tests passed." : "\n\(failures) renderer test(s) FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Policy

    static func testLinkPolicy(in directory: URL) {
        let directoryURL = directory
        func target(_ raw: String) -> LinkTarget {
            LinkPolicy.classify(URL(string: raw)!, documentDirectory: directoryURL)
        }
        check(target("https://example.com/a") == .external(URL(string: "https://example.com/a")!), "https is external")
        check(target("HTTP://example.com") == .external(URL(string: "HTTP://example.com")!), "scheme check is case-insensitive")
        check(target("mailto:a@example.com") == .external(URL(string: "mailto:a@example.com")!), "mailto is external")
        check(target("#intro") == .anchor("intro"), "fragment is an in-page anchor")
        check(target("other.md#part") == .markdown(URL(filePath: directoryURL.path + "/other.md")), "relative .md opens in reader")
        check(target("file:///System/Applications/Calculator.app") == .localFile(URL(filePath: "/System/Applications/Calculator.app")),
              "app bundle link is reveal-only")
        check(target("run.command") == .localFile(URL(filePath: directoryURL.path + "/run.command")), "script link is reveal-only")
        for nul in ["secret.txt%00.md", "file:///etc/passwd%00.md", "a%0Ab.md"] {
            if case .blocked = target(nul) { check(true, "control character in a link path is blocked: \(nul)") }
            else { check(false, "control character in a link path is blocked: \(nul) → \(target(nul))") }
        }
        for blocked in ["javascript:alert(1)", "JaVaScRiPt:alert(1)", "data:text/html;base64,PHA+", "vbscript:x",
                        "smb://host/share", "afp://host/share", "ssh://host", "x-apple.systempreferences:x",
                        "file://evil.example.com/share/x.md", "//evil.example.com/x", "about:blank", "https:///nohost",
                        "file:etc/hosts", "mdrd-open:x"] {
            if case .blocked = target(blocked) { check(true, "blocked: \(blocked)") } else { check(false, "blocked: \(blocked)") }
        }
        check(LinkPolicy.classify(URL(string: "other.md")!, documentDirectory: nil) == .blocked("other.md"),
              "relative link without a document is blocked")
        let original = URL(string: "https://example.com/a b?q=\"x\"&y=<1>#frag")!
        let href = LinkPolicy.opaqueLink(for: original)
        check(href.hasPrefix("mdrd-open:") && href.dropFirst(10).allSatisfy { $0.isLetter || $0.isNumber || $0 == "%" },
              "link value is opaque")
        check(LinkPolicy.target(fromOpaqueLink: URL(string: href)!) == original, "link value round-trips")
        check(LinkPolicy.target(fromOpaqueLink: URL(string: "https://example.com")!) == nil, "only mdrd-open: values are decoded")
    }

    static func testImagePolicy(in directory: URL) throws {
        let fm = FileManager.default
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
        try png.write(to: directory.appending(path: "dot.png"))
        try Data("secret".utf8).write(to: directory.appending(path: "secret.txt"))
        try fm.createSymbolicLink(at: directory.appending(path: "link.png"), withDestinationURL: directory.appending(path: "secret.txt"))
        try fm.createSymbolicLink(at: directory.appending(path: "good-link.png"), withDestinationURL: directory.appending(path: "dot.png"))
        check(mkfifo(directory.appending(path: "pipe.png").path, 0o600) == 0, "test setup: create FIFO")
        try fm.createDirectory(at: directory.appending(path: "folder.png"), withIntermediateDirectories: true)

        func reference(_ raw: String) -> ImageReference {
            ImagePolicy.reference(for: URL(string: raw)!, documentDirectory: directory)
        }
        func usable(_ name: String) -> Bool {
            guard case .local(let url) = reference(name) else { return false }
            return (try? ImagePolicy.checkedFile(url, within: realPath(directory))) != nil
        }
        check(reference("dot.png") == .local(URL(filePath: directory.path + "/dot.png")), "local image resolves without touching the disk")
        check(usable("dot.png"), "regular PNG is allowed")
        check(usable("good-link.png"), "symlink to an image is allowed")
        check(!usable("link.png"), "symlink to a non-image is refused")
        let start = Date()
        check(!usable("pipe.png"), "FIFO is refused")
        check(Date().timeIntervalSince(start) < 1, "FIFO does not block")
        check(!usable("folder.png"), "directory is refused")
        check(!usable("missing.png"), "missing file is refused")
        for nul in ["secret.txt%00.png", "secret.txt%00/x.png", directory.path + "/secret.txt%00.png", "dot.png%0A.png"] {
            check(!usable(nul), "control character in the path is refused: \(nul.suffix(20))")
        }
        check((try? ImagePolicy.checkedFile(URL(filePath: directory.path + "/secret.txt\u{0}.png"), within: "/")) == nil,
              "checkedFile refuses an embedded NUL")

        // Images come only from the document's folder, or its Git repository.
        let fm2 = FileManager.default
        try fm2.createDirectory(at: directory.appending(path: "repo/.git"), withIntermediateDirectories: true)
        try fm2.createDirectory(at: directory.appending(path: "repo/docs"), withIntermediateDirectories: true)
        try fm2.createDirectory(at: directory.appending(path: "plain/sub"), withIntermediateDirectories: true)
        check(ImagePolicy.imageRoot(for: directory.appending(path: "repo/docs/guide.md")) == realPath(directory.appending(path: "repo")),
              "a document in a Git repository may use the repository's images")
        check(ImagePolicy.imageRoot(for: directory.appending(path: "plain/sub/notes.md")) == realPath(directory.appending(path: "plain/sub")),
              "a document outside a repository may use only its own folder")
        let dotFile = directory.appending(path: "dot.png")
        check((try? ImagePolicy.checkedFile(dotFile, within: realPath(directory.appending(path: "plain/sub")))) == nil,
              "an image outside the document's folder is refused")
        check((try? ImagePolicy.checkedFile(dotFile, within: realPath(directory))) != nil, "an image inside it is allowed")
        check((try? ImagePolicy.checkedFile(dotFile, within: nil)) == nil, "without a document folder no local image is allowed")
        for refused in ["secret.txt", "/etc/passwd", "x.pdf", "javascript:alert(1)", "//host/x.png", "file://host/x.png"] {
            if case .unavailable = reference(refused) { check(true, "refused: \(refused)") } else { check(false, "refused: \(refused)") }
        }
        check(reference("https://example.com/pixel.gif") == .remote(URL(string: "https://example.com/pixel.gif")!), "remote image is never loaded")
        let dataURI = "data:image/png;base64,\(png.base64EncodedString())"
        check(reference(dataURI) == .inline(dataURI), "inline PNG data URI is allowed")
        check(ImagePolicy.inlineData(dataURI)?.data == png && ImagePolicy.inlineData(dataURI)?.fileExtension == "png", "inline data decodes to bytes")
        for refused in ["data:text/html;base64,PHNjcmlwdD4=", "data:image/svg+xml,<svg onload=alert(1)>"] {
            if case .unavailable = reference(refused) { check(true, "refused: \(refused.prefix(24))") } else { check(false, "refused: \(refused.prefix(24))") }
        }
    }

    // MARK: Rendering

    static func testHostile(_ fixtures: URL) {
        let url = fixtures.appending(path: "hostile.md")
        let markdown = try! String(contentsOf: url, encoding: .utf8)
        let preview = render(markdown, at: url)
        check(preview.string.contains("<script>document.body.innerHTML = \"PWNED\"</script>"), "raw HTML is shown as text")
        let tips = toolTips(preview)
        check(tips.contains("Blocked link: javascript:alert(document.cookie)"), "blocked link explains itself")
        check(tips.contains { $0.hasPrefix("Remote image (not loaded): https://example.com/pixel.gif") }, "remote image is a placeholder")
        let reader = AttributedRenderer.render(markdown, documentURL: url, options: RenderOptions(mode: .reader))!
        check(!reader.images.isEmpty && reader.images.allSatisfy {
            if case .local = $0.source { return true }
            if case .inline = $0.source { return true }
            return false
        }, "reader image slots are only local files or validated inline data")
    }

    static func testStructure() {
        let text = render("""
            # Title

            Para with **bold**, *italic* and `code`.

            - one
              - nested
            - [x] done
            - [ ] open
            - `[x] code span`

            5. five
            6. six

            > quoted

            ```swift
            let x = 1
            ```

            ---

            ###### Small heading
            """)
        let string = text.string
        check(font(text, of: "Title")?.pointSize == 26, "H1 is large")
        check(font(text, of: "bold").map { $0.fontDescriptor.symbolicTraits.contains(.bold) } == true, "bold")
        check(font(text, of: "italic").map { $0.fontDescriptor.symbolicTraits.contains(.italic) } == true, "italic")
        check(font(text, of: "code")?.isFixedPitch == true, "code span is monospaced")
        check(string.contains("•\tone") && string.contains("◦\tnested"), "bullets by depth")
        check(string.contains("☑\tdone") && string.contains("☐\topen") && !string.contains("[x] done"), "task boxes replace markers")
        check(string.contains("•\t[x] code span"), "code span starting with [x] is not a task")
        check(render("- - x").string.contains("•\t◦\tx"), "an item starting with a nested list keeps both bullets")
        check(render("1. - a").string.contains("1.\t◦\ta"), "a numbered item starting with a nested list keeps its number")
        let orderedTask = render("1. [ ] task\n2. [x] done").string
        check(orderedTask.contains("1.\t☐ task") && orderedTask.contains("2.\t☑ done") && !orderedTask.contains("[ ]"),
              "a numbered task keeps its number and its box")
        check(string.contains("5.\tfive") && string.contains("6.\tsix"), "ordered list keeps its numbers")
        // The preview's text is 15 pt: a paragraph gap of 15, list items a quarter of that.
        check(paragraphStyle(text, of: "open")?.paragraphSpacing == 4 && paragraphStyle(text, of: "code span")?.paragraphSpacing == 15,
              "space after a list, tight items within it")
        check(attribute(.foregroundColor, in: text, of: "quoted") as? NSColor == .secondaryLabelColor, "quote is muted")
        check(paragraphStyle(text, of: "quoted")?.textBlocks.isEmpty == false, "quote has a bar")
        check(font(text, of: "let x = 1")?.isFixedPitch == true, "code block is monospaced")
        check(paragraphStyle(text, of: "let x = 1")?.textBlocks.first is FilledTextBlock, "code block is boxed")
        check(attribute(.foregroundColor, in: text, of: "Small heading") as? NSColor == .secondaryLabelColor, "H6 is muted")
    }

    static func testTables() {
        let text = render("""
            | a | b | c |
            |:--|:-:|--:|
            | 1 |   | 3 |
            |   | 5 |
            """)
        var cells: [Int: Set<Int>] = [:]
        var table: NSTextTable?
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let style = value as? NSParagraphStyle else { return }
            for case let cell as NSTextTableBlock in style.textBlocks {
                cells[cell.startingRow, default: []].insert(cell.startingColumn)
                table = cell.table
            }
        }
        check(table?.numberOfColumns == 3, "table has 3 columns")
        check(cells == [0: [0, 1, 2], 1: [0, 1, 2], 2: [0, 1, 2]], "every row has every cell (got \(cells))")
        check(paragraphStyle(text, of: "b")?.alignment == .center && paragraphStyle(text, of: "3")?.alignment == .right, "column alignment")
        check(font(text, of: "a").map { $0.fontDescriptor.symbolicTraits.contains(.bold) } == true, "header is bold")
    }

    static func testInline() {
        let text = render("Press <kbd>Cmd</kbd>, H<sub>2</sub>O, <b onclick=x>no</b>, x <br><br> y and a<br>b")
        check(font(text, of: "Cmd")?.isFixedPitch == true, "<kbd> is monospaced")

        // Inline code: warm text on a warm chip, spaced by kerning; the text itself is unchanged.
        let palette = Palette(.auto)
        let code = render("See (`OrderID`) and <kbd>Esc</kbd>.")
        check(code.string.contains("(OrderID)"), "code keeps its text (copy and find still match)")
        // Dynamic colours are compared by what they resolve to in light and dark.
        func same(_ value: Any?, _ expected: NSColor) -> Bool {
            guard let color = value as? NSColor else { return false }
            return [NSAppearance.Name.aqua, .darkAqua].allSatisfy { name in
                var pair: (NSColor?, NSColor?)
                NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                    pair = (color.usingColorSpace(.sRGB), expected.usingColorSpace(.sRGB))
                }
                return pair.0 != nil && pair.0 == pair.1
            }
        }
        check(same(attribute(.codeChip, in: code, of: "OrderID"), palette.codeFill)
              && same(attribute(.foregroundColor, in: code, of: "OrderID"), palette.codeText)
              && attribute(.backgroundColor, in: code, of: "OrderID") == nil, "inline code is warm text on a warm chip")
        check(attribute(.kern, in: code, of: "(") as? CGFloat == CodeChip.gap && attribute(.kern, in: code, of: "D)") as? CGFloat == CodeChip.gap,
              "the chip has room on both sides")
        check(same(attribute(.codeChip, in: code, of: "Esc"), palette.fill)
              && !same(attribute(.foregroundColor, in: code, of: "Esc"), palette.codeText), "<kbd> is a neutral key cap")
        // Quick Look gives previews a vibrant appearance; the fills must stay light tints there.
        for (name, color) in [("fill", palette.fill), ("code chip", palette.codeFill), ("code text", palette.codeText)] {
            var resolved: NSColor?
            NSAppearance(named: .vibrantDark)!.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
            check((resolved?.redComponent ?? 0) > 0.8, "\(name) is light under the vibrant dark appearance")
        }
        check((attribute(.baselineOffset, in: text, of: "2") as? CGFloat ?? 0) < 0, "<sub> is lowered")
        check(text.string.contains("<b onclick=x>"), "tag with attributes is shown as text")
        check(text.string.contains("x \u{2028}\u{2028} y") && text.string.contains("a\u{2028}b"), "<br> breaks the line, also twice")
        let unclosed = render("<b>bold\n\nnext paragraph")
        check(font(unclosed, of: "next").map { !$0.fontDescriptor.symbolicTraits.contains(.bold) } == true, "unclosed tag ends with its block")
    }

    static func testReaderMode(in directory: URL) {
        let doc = URL(filePath: directory.path + "/doc.md")
        let markdown = """
            # Top

            [site](https://example.com) [notes](notes.md) [here](#top) [bad](javascript:alert(1))
            ![pic](images/pic.png) ![remote](https://example.com/r.png) ![bin](tool.exe)
            """
        let rendered = AttributedRenderer.render(markdown, documentURL: doc, options: RenderOptions(mode: .reader))!
        let text = rendered.text
        func linkTarget(_ needle: String) -> URL? {
            (attribute(.link, in: text, of: needle) as? URL).flatMap(LinkPolicy.target(fromOpaqueLink:))
        }
        check(linkTarget("site") == URL(string: "https://example.com"), "web link decodes to its destination")
        check(linkTarget("notes") == URL(filePath: directory.path + "/notes.md"), "local link decodes to the absolute file")
        check(linkTarget("here")?.absoluteString == "#top", "anchor link decodes to its fragment")
        check(attribute(.link, in: text, of: "bad") == nil, "blocked link is not a link")
        check(rendered.images.count == 1 && rendered.images.first?.alt == "pic"
              && rendered.images.first?.source == .local(URL(filePath: directory.path + "/images/pic.png")), "local image becomes a slot")
        if let slot = rendered.images.first {
            let attachment = text.attribute(.attachment, at: slot.location, effectiveRange: nil) as? NSTextAttachment
            check(attachment != nil && attachment?.image == nil && attachment?.fileWrapper == nil, "slot is an empty attachment (nothing decoded)")
        }
        check(linkTarget("remote") == URL(string: "https://example.com/r.png"), "remote image placeholder links to its address")
        check(text.string.contains("🖼 bin"), "unsupported image is a placeholder")
    }

    static func testPrintMode(in directory: URL) {
        let doc = URL(filePath: directory.path + "/doc.md")
        let markdown = """
            # Top

            [site](https://example.com) [mail](mailto:a@example.com) [notes](notes.md) [here](#top) [bad](javascript:alert(1))
            ![pic](images/pic.png) ![remote](https://example.com/r.png)
            """
        let rendered = AttributedRenderer.render(markdown, documentURL: doc, options: RenderOptions(mode: .print))!
        let text = rendered.text
        check(attribute(.link, in: text, of: "site") as? URL == URL(string: "https://example.com")
              && attribute(.link, in: text, of: "mail") as? URL == URL(string: "mailto:a@example.com"),
              "print: web and mail links keep their real address")
        check(attribute(.link, in: text, of: "notes") == nil && attribute(.link, in: text, of: "here") == nil
              && attribute(.link, in: text, of: "bad") == nil, "print: local, anchor and blocked links are not links")
        check(attribute(.foregroundColor, in: text, of: "notes") as? NSColor != attribute(.foregroundColor, in: text, of: "site") as? NSColor,
              "print: links that don't work in a PDF don't look like links")
        check(rendered.images.count == 1 && rendered.images.first?.alt == "pic", "print: local image becomes a slot")
        check(attribute(.link, in: text, of: "remote") as? URL == URL(string: "https://example.com/r.png"),
              "print: remote image placeholder links to its address")
    }

    static func testLinkWarnings() {
        func flagged(_ markdown: String, _ needle: String) -> Bool {
            (attribute(.toolTip, in: render(markdown, mode: .reader), of: needle) as? String ?? "").contains("goes to")
        }
        check(flagged("[https://bank.example/login](https://evil.example/x)", "https") && flagged("[bank.example](https://evil.example)", "bank"),
              "link text naming another site is flagged")
        check(!flagged("[https://example.com/a](https://example.com/b)", "https") && !flagged("[example.com](https://www.example.com)", "example")
              && !flagged("[click here](https://evil.example)", "click"), "matching or plain link text is not flagged")
        let long = render("[x](https://example.com/" + String(repeating: "a", count: 100_000) + ")", mode: .reader)
        check((attribute(.toolTip, in: long, of: "x") as? String)?.count ?? .max <= 301, "tooltips are capped")
        let headings = AttributedRenderer.render(String(repeating: "# h\n", count: 6_000), documentURL: nil, options: RenderOptions(mode: .reader))!
        check(headings.outline.count == 5_000 && headings.anchors.count == 6_000, "the outline is capped; every heading keeps its anchor")
    }

    static func testOutline() {
        let rendered = AttributedRenderer.render("""
            # Hello, World!
            # Hello, World!
            ## Ünïcode *Title*
            ### hello-world-1

            text

            # \(String(repeating: "x", count: 500))
            """, documentURL: nil)!
        let ids = rendered.outline.map(\.id)
        check(Array(ids.prefix(4)) == ["hello-world", "hello-world-1", "ünïcode-title", "hello-world-1-1"], "slugs are GitHub-style and unique (got \(ids))")
        check(rendered.outline.map(\.level) == [1, 1, 2, 3, 1], "outline levels")
        check(rendered.outline[2].title == "Ünïcode Title", "outline title drops formatting")
        check(rendered.outline.last?.title.count == 200, "outline titles are truncated")
        let text = rendered.text.string as NSString
        check(rendered.outline.allSatisfy { text.substring(from: $0.location).hasPrefix($0.title.prefix(5)) }, "outline locations point at the headings")
        check(rendered.anchors["ünïcode-title"] == rendered.outline[2].location, "anchors map to headings")
    }

    static func testSpacing() {
        func spacing(_ markdown: String, zoom: Double, of needle: String) -> CGFloat? {
            let text = AttributedRenderer.render(markdown, documentURL: nil, options: RenderOptions(mode: .reader, style: ReaderStyle(zoom: zoom)))!.text
            return paragraphStyle(text, of: needle)?.paragraphSpacing
        }
        let prose = "First paragraph.\n\nSecond paragraph."
        check(spacing(prose, zoom: 1, of: "First") == 16, "paragraphs are one text size apart (16 pt at the default size)")
        check(spacing(prose, zoom: 1.5, of: "First") == 24 && spacing(prose, zoom: 0.75, of: "First") == 12, "the gap scales with zoom")
        let quote = AttributedRenderer.render("> One.\n>\n> Two.\n\nAfter.", documentURL: nil,
                                              options: RenderOptions(mode: .reader, style: ReaderStyle()))!.text
        let quoteBlock = paragraphStyle(quote, of: "Two")?.textBlocks.first
        check(paragraphStyle(quote, of: "One")?.paragraphSpacing == 16 && paragraphStyle(quote, of: "Two")?.paragraphSpacing == 0
              && quoteBlock?.width(for: .margin, edge: .maxY) == 16, "a quote's bar ends with its text; its margin is the gap after it")
    }

    static func testOptions() {
        var style = ReaderStyle()
        style.zoom = 1.5
        style.font = .georgia
        style.theme = .night
        let text = AttributedRenderer.render("Body text\n\n# Head", documentURL: nil, options: RenderOptions(mode: .reader, style: style))!.text
        check(font(text, of: "Body")?.pointSize == 24, "zoom scales the text (16 × 1.5)")
        check(font(text, of: "Body")?.familyName == "Georgia", "font family applies")
        check(font(text, of: "Head").map { $0.fontDescriptor.symbolicTraits.contains(.bold) && $0.familyName == "Georgia" } == true, "headings use the family, bold")
        check((attribute(.foregroundColor, in: text, of: "Body") as? NSColor)?.usingColorSpace(.sRGB).map { abs($0.redComponent - 0xB0 / 255.0) < 0.01 } == true,
              "night theme text colour")
    }

    static func testSource() {
        let source = AttributedRenderer.source("# Title\r\n<script>x</script>\n\n  indented\n")
        check(source.text.string == "# Title\r\n<script>x</script>\n\n  indented\n", "source text is the file, unchanged")
        check(source.lineStarts == [0, 9, 28, 29], "line starts handle CRLF and blank lines (got \(source.lineStarts))")
        check((source.text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch == true, "source is monospaced")
        check(AttributedRenderer.source("").lineStarts == [0], "empty file has one line")
    }

    static func testRobustness() {
        // Table bombs: a short header declares many columns, rows have one cell.
        func sparseTable(columns: Int, rows: Int) -> String {
            "|" + String(repeating: " h |", count: columns) + "\n|" + String(repeating: "---|", count: columns) + "\n"
                + String(repeating: "| x |\n", count: rows)
        }
        func tableCells(_ text: NSAttributedString) -> Int {
            var cells = 0
            text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let style = value as? NSParagraphStyle, style.textBlocks.contains(where: { $0 is NSTextTableBlock }) { cells += 1 }
            }
            return cells
        }
        var tableStart = Date()
        let bomb = render(sparseTable(columns: 1_000, rows: 1_000), mode: .reader)
        check(Date().timeIntervalSince(tableStart) < 1 && tableCells(bomb) == 0, String(format: "1000 × 1000 table bomb (6 KB) renders as plain rows in %.2f s", Date().timeIntervalSince(tableStart)))
        tableStart = Date()
        let bombs = render(String(repeating: sparseTable(columns: 300, rows: 1_000) + "\n", count: 3), mode: .reader)
        check(Date().timeIntervalSince(tableStart) < 2 && tableCells(bombs) == 0, "several wide tables stay cheap")
        let wide = render(sparseTable(columns: 41, rows: 2), mode: .reader)
        check(tableCells(wide) == 0 && wide.string.contains("h  │  h"), "a table over 40 columns is shown as plain rows")
        let normal = render("| a | b | c |\n|---|---|---|\n" + String(repeating: "| 1 | 2 | 3 |\n", count: 200), mode: .reader)
        check(tableCells(normal) == 201 * 3, "an ordinary 200-row table is still a table")
        // Four 10-column, 900-row tables: each within budget (90k), together over it (300k).
        let tenColumns = "|" + String(repeating: " a |", count: 10) + "\n|" + String(repeating: "---|", count: 10) + "\n"
            + String(repeating: "|" + String(repeating: " 1 |", count: 10) + "\n", count: 900) + "\n"
        let many = render(String(repeating: tenColumns, count: 4), mode: .reader)
        check(tableCells(many) == 3 * 901 * 10, "the per-document table budget applies across tables (\(tableCells(many)) cells)")

        var start = Date()
        let quotes = render(String(repeating: "> ", count: 20_000) + "deep")
        check(quotes.string.contains("deep") && Date().timeIntervalSince(start) < 5, "20k nested quotes render")

        start = Date()
        let lazy = render(String(repeating: "> ", count: 5_000) + "x\n" + String(repeating: "a\n", count: 20_000))
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        check(lazy.length > 20_000 && Date().timeIntervalSince(start) < 3 && usage.ru_maxrss < 1 << 30,
              "deep nesting with many lines stays cheap (\(String(format: "%.2f", Date().timeIntervalSince(start))) s, peak \(usage.ru_maxrss >> 20) MB)")

        var nested = ""
        for depth in 0..<500 { nested += String(repeating: "  ", count: depth) + "- item \(depth)\n" }
        check((paragraphStyle(render(nested), of: "item 499")?.headIndent ?? .infinity) <= 8 * 24, "indentation is capped")

        var deepTask = ""
        for depth in 0..<40 { deepTask += String(repeating: "  ", count: depth) + "- level \(depth)\n" }
        deepTask += String(repeating: "  ", count: 40) + "- [x] deep task\n\nHello world paragraph\n"
        check(render(deepTask).string.contains("Hello world paragraph"), "task state does not leak past nesting")

        start = Date()
        var big = ""
        for index in 0..<4_000 {
            big += "## Section \(index)\n\nSome **bold** text with a [link](https://example.com/\(index)) and `code`.\n\n"
            big += "- item\n- item\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet x = \(index)\n```\n\n"
        }
        let large = render(big, mode: .reader)
        check(large.string.contains("Section 3999"),
              "large document (\(big.utf8.count / 1024) KB) renders in \(String(format: "%.2f", Date().timeIntervalSince(start))) s")
    }

    // MARK: Safety properties

    static func assertPreviewInert(_ text: NSAttributedString, _ name: String) {
        var links = 0, attachments = 0
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, _, _ in
            if attributes[.link] != nil { links += 1 }
            if attributes[.attachment] != nil { attachments += 1 }
        }
        check(links == 0 && attachments == 0, "\(name) preview: nothing clickable, nothing loaded")
    }

    static func assertReaderLinksOpaque(_ text: NSAttributedString, _ name: String) {
        var problems: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let value else { return }
            guard let url = value as? URL, url.scheme == "mdrd-open", let target = LinkPolicy.target(fromOpaqueLink: url) else {
                problems.append("non-opaque link \(value)")
                return
            }
            if case .blocked = LinkPolicy.classify(target, documentDirectory: nil) { problems.append("blocked target is clickable: \(target)") }
        }
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment, attachment.image != nil || attachment.fileWrapper != nil {
                problems.append("attachment with content")
            }
        }
        check(problems.isEmpty, "\(name) reader: links are opaque and allowed, attachments empty" + (problems.isEmpty ? "" : " — \(problems.prefix(5))"))
    }

    static func assertPrintLinksExternal(_ text: NSAttributedString, _ name: String) {
        var problems: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let value else { return }
            guard let url = value as? URL, case .external = LinkPolicy.classify(url, documentDirectory: nil) else {
                problems.append("\(value)")
                return
            }
        }
        check(problems.isEmpty, "\(name) print: only web and mail links" + (problems.isEmpty ? "" : " — \(problems.prefix(5))"))
    }

    // MARK: Helpers

    static func render(_ markdown: String, at url: URL? = nil, mode: RenderOptions.Mode = .preview) -> NSAttributedString {
        AttributedRenderer.render(markdown, documentURL: url, options: RenderOptions(mode: mode))?.text ?? NSAttributedString()
    }

    static func attribute(_ key: NSAttributedString.Key, in text: NSAttributedString, of needle: String) -> Any? {
        let found = (text.string as NSString).range(of: needle)
        return found.location == NSNotFound ? nil : text.attribute(key, at: found.location, effectiveRange: nil)
    }

    static func font(_ text: NSAttributedString, of needle: String) -> NSFont? {
        attribute(.font, in: text, of: needle) as? NSFont
    }

    static func paragraphStyle(_ text: NSAttributedString, of needle: String) -> NSParagraphStyle? {
        attribute(.paragraphStyle, in: text, of: needle) as? NSParagraphStyle
    }

    static func toolTips(_ text: NSAttributedString) -> [String] {
        var tips: [String] = []
        text.enumerateAttribute(.toolTip, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            if let tip = value as? String { tips.append(tip) }
        }
        return tips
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
