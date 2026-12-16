import AppKit

// Tests for the Quick Look preview (native renderer + view controller).
// Run with `./build.sh test`. Set QL_SNAPSHOT_DIR to also write PNG snapshots.
//
// Security properties checked on every fixture: the output contains no links
// (nothing clickable) and no attachments (nothing loaded).

@main
@MainActor
struct QuickLookTests {
    static var failures = 0

    static func main() throws {
        let fixtures = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Tests/fixtures", isDirectory: true)
        _ = NSApplication.shared

        for name in ["hostile.md", "showcase.md"] {
            let url = fixtures.appending(path: name)
            let rendered = AttributedRenderer.render(try String(contentsOf: url, encoding: .utf8), documentURL: url)
            assertInert(rendered, name)
        }
        testHostile(fixtures)
        testStructure()
        testTables()
        testInline()
        testRobustness()
        try testController(fixtures)

        print(failures == 0 ? "\nAll Quick Look tests passed." : "\n\(failures) Quick Look test(s) FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Cases

    static func testHostile(_ fixtures: URL) {
        let url = fixtures.appending(path: "hostile.md")
        let text = AttributedRenderer.render(try! String(contentsOf: url, encoding: .utf8), documentURL: url)
        check(text.string.contains("<script>document.body.innerHTML = \"PWNED\"</script>"), "raw HTML is shown as text")
        let tips = toolTips(text)
        check(tips.contains("Blocked link: javascript:alert(document.cookie)"), "blocked link explains itself")
        check(tips.contains { $0.hasPrefix("Remote image (not loaded): https://example.com/pixel.gif") }, "remote image is a placeholder")
        check(tips.contains { $0.hasPrefix("Images are not shown in Quick Look") }, "local image is a placeholder")
    }

    static func testStructure() {
        let text = AttributedRenderer.render("""
            # Title

            Para with **bold**, *italic* and `code`.

            - one
              - nested
            - [x] done
            - [ ] open

            5. five
            6. six

            > quoted

            ```swift
            let x = 1
            ```

            ---

            ###### Small heading
            """, documentURL: nil)
        let string = text.string
        check(font(text, of: "Title")?.pointSize == 26, "H1 is large")
        check(font(text, of: "bold").map { $0.fontDescriptor.symbolicTraits.contains(.bold) } == true, "bold")
        check(font(text, of: "italic").map { $0.fontDescriptor.symbolicTraits.contains(.italic) } == true, "italic")
        check(font(text, of: "code")?.isFixedPitch == true, "code span is monospaced")
        check(string.contains("•\tone") && string.contains("◦\tnested"), "bullets by depth")
        check(string.contains("☑\tdone") && string.contains("☐\topen") && !string.contains("[x]"), "task boxes replace markers")
        check(string.contains("5.\tfive") && string.contains("6.\tsix"), "ordered list keeps its numbers")
        check(paragraphStyle(text, of: "open")?.paragraphSpacing == 10 && paragraphStyle(text, of: "done")?.paragraphSpacing == 4,
              "space after a list, tight items within it")
        check(attribute(.foregroundColor, in: text, of: "quoted") as? NSColor == .secondaryLabelColor, "quote is muted")
        check(paragraphStyle(text, of: "quoted")?.textBlocks.isEmpty == false, "quote has a bar")
        check(font(text, of: "let x = 1")?.isFixedPitch == true, "code block is monospaced")
        check(paragraphStyle(text, of: "let x = 1")?.textBlocks.isEmpty == false, "code block is boxed")
        check(!string.contains("let x = 1\n\n"), "code block has no trailing blank line")
        check(attribute(.foregroundColor, in: text, of: "Small heading") as? NSColor == .secondaryLabelColor, "H6 is muted")
    }

    static func testTables() {
        let text = AttributedRenderer.render("""
            | a | b | c |
            |:--|:-:|--:|
            | 1 |   | 3 |
            |   | 5 |
            """, documentURL: nil)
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
        let text = AttributedRenderer.render("Press <kbd>Cmd</kbd>, H<sub>2</sub>O, <b onclick=x>no</b> and a<br>b", documentURL: nil)
        check(font(text, of: "Cmd")?.isFixedPitch == true, "<kbd> is monospaced")
        check((attribute(.baselineOffset, in: text, of: "2") as? CGFloat ?? 0) < 0, "<sub> is lowered")
        check(text.string.contains("<b onclick=x>"), "tag with attributes is shown as text")
        check(text.string.contains("a\u{2028}b"), "<br> breaks the line")
        let link = AttributedRenderer.render("[site](https://example.com) [file](notes.md)", documentURL: URL(filePath: "/tmp/doc.md"))
        check(toolTips(link).contains("https://example.com") && toolTips(link).contains("/tmp/notes.md"), "links show their destination")
    }

    static func testRobustness() {
        var start = Date()
        let quotes = AttributedRenderer.render(String(repeating: "> ", count: 20_000) + "deep", documentURL: nil)
        check(quotes.string.contains("deep") && Date().timeIntervalSince(start) < 5, "20k nested quotes render")

        start = Date()
        let lazy = AttributedRenderer.render(String(repeating: "> ", count: 5_000) + "x\n" + String(repeating: "a\n", count: 20_000), documentURL: nil)
        check(lazy.length > 20_000 && Date().timeIntervalSince(start) < 3,
              "deep nesting with many lines stays cheap (\(String(format: "%.2f", Date().timeIntervalSince(start))) s)")

        var nested = ""
        for depth in 0..<500 { nested += String(repeating: "  ", count: depth) + "- item \(depth)\n" }
        let lists = AttributedRenderer.render(nested, documentURL: nil)
        let maxIndent = paragraphStyle(lists, of: "item 499")?.headIndent ?? .infinity
        check(maxIndent <= 8 * 24, "indentation is capped")

        start = Date()
        var big = ""
        for index in 0..<4_000 {
            big += "## Section \(index)\n\nSome **bold** text with a [link](https://example.com/\(index)) and `code`.\n\n"
            big += "- item\n- item\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet x = \(index)\n```\n\n"
        }
        let large = AttributedRenderer.render(big, documentURL: nil)
        check(large.string.contains("Section 3999"),
              "large document (\(big.utf8.count / 1024) KB) renders in \(String(format: "%.2f", Date().timeIntervalSince(start))) s")
    }

    static func testController(_ fixtures: URL) throws {
        let controller = PreviewViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = controller
        let start = Date()
        controller.show(fixtures.appending(path: "showcase.md"))
        controller.view.layoutSubtreeIfNeeded()
        controller.view.displayIfNeeded()
        let elapsed = Date().timeIntervalSince(start)
        let textView = (controller.view as? NSScrollView)?.documentView as? NSTextView
        check(textView?.string.hasPrefix("Markdown Reader showcase") == true, "controller shows the document")
        check(elapsed < 0.5, "showcase renders and draws in \(String(format: "%.0f", elapsed * 1000)) ms")
        check(textView?.isEditable == false, "preview is read-only")
        if let textView, let layout = textView.layoutManager, let container = textView.textContainer {
            layout.ensureLayout(for: container)
            let height = layout.usedRect(for: container).height
            check(height > 1_000 && height < 3_000, "showcase lays out at a sensible height (\(Int(height)) pt)")
        }

        let big = FileManager.default.temporaryDirectory.appending(path: "mdrd-ql-too-big-\(ProcessInfo.processInfo.processIdentifier).md")
        try Data(count: DocumentText.maxBytes + 1).write(to: big)
        defer { try? FileManager.default.removeItem(at: big) }
        controller.show(big)
        check(textView?.string.contains("too large to preview") == true, "oversized file shows a message")

        if let directory = ProcessInfo.processInfo.environment["QL_SNAPSHOT_DIR"] {
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                controller.show(fixtures.appending(path: "showcase.md"))
                // Tall enough for the whole document.
                textView?.layoutManager?.ensureLayout(for: textView!.textContainer!)
                let height = (textView?.layoutManager?.usedRect(for: textView!.textContainer!).height ?? 900) + 80
                window.setContentSize(NSSize(width: 900, height: height))
                controller.view.layoutSubtreeIfNeeded()
                let view = controller.view
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: directory).appending(path: "ql-\(name).png"))
            }
            print("  wrote snapshots to \(directory)")
        }
    }

    // MARK: Safety properties

    static func assertInert(_ text: NSAttributedString, _ name: String) {
        var clickable = 0
        var attachments = 0
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, _, _ in
            if attributes[.link] != nil { clickable += 1 }
            if attributes[.attachment] != nil { attachments += 1 }
        }
        check(clickable == 0 && attachments == 0, "\(name): nothing clickable, nothing loaded")
    }

    // MARK: Helpers

    static func range(_ text: NSAttributedString, of needle: String) -> NSRange? {
        let found = (text.string as NSString).range(of: needle)
        return found.location == NSNotFound ? nil : found
    }

    static func attribute(_ key: NSAttributedString.Key, in text: NSAttributedString, of needle: String) -> Any? {
        range(text, of: needle).flatMap { text.attribute(key, at: $0.location, effectiveRange: nil) }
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

    static func check(_ condition: Bool, _ name: String) {
        if condition {
            print("  ok    \(name)")
        } else {
            failures += 1
            print("  FAIL  \(name)")
        }
    }
}
