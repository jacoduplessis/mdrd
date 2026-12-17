import AppKit

// Tests for the Quick Look preview controller. The renderer it shares with the
// app is covered by RendererTests. Run with `./build.sh test`. Set
// QL_SNAPSHOT_DIR to also write PNG snapshots.

@main
@MainActor
struct QuickLookTests {
    static var failures = 0

    static func main() throws {
        let fixtures = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Tests/fixtures", isDirectory: true)
        _ = NSApplication.shared

        let controller = PreviewViewController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = controller
        let textView = (controller.view as? NSScrollView)?.documentView as? NSTextView

        for name in ["hostile.md", "showcase.md"] {
            controller.show(fixtures.appending(path: name))
            var links = 0, attachments = 0
            if let storage = textView?.textStorage {
                storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, _, _ in
                    if attributes[.link] != nil { links += 1 }
                    if attributes[.attachment] != nil { attachments += 1 }
                }
            }
            check(textView?.string.isEmpty == false && links == 0 && attachments == 0, "\(name): shown, nothing clickable, nothing loaded")
        }

        let start = Date()
        controller.show(fixtures.appending(path: "showcase.md"))
        controller.view.layoutSubtreeIfNeeded()
        controller.view.displayIfNeeded()
        let elapsed = Date().timeIntervalSince(start)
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

        // A table bomb is selected in Finder: the preview stays quick.
        let bomb = FileManager.default.temporaryDirectory.appending(path: "mdrd-ql-table-\(ProcessInfo.processInfo.processIdentifier).md")
        try Data(("|" + String(repeating: " h |", count: 1_000) + "\n|" + String(repeating: "---|", count: 1_000) + "\n"
                  + String(repeating: "| x |\n", count: 1_000)).utf8).write(to: bomb)
        defer { try? FileManager.default.removeItem(at: bomb) }
        let bombStart = Date()
        controller.show(bomb)
        controller.view.layoutSubtreeIfNeeded()
        controller.view.displayIfNeeded()
        check(Date().timeIntervalSince(bombStart) < 1, String(format: "table bomb previews in %.2f s", Date().timeIntervalSince(bombStart)))

        // Quick Look's vibrant dark appearance: code chips and the table header
        // are light tints over the page, not black boxes.
        if let textView, let layout = textView.layoutManager, let container = textView.textContainer {
            let sample = FileManager.default.temporaryDirectory.appending(path: "mdrd-ql-code-\(ProcessInfo.processInfo.processIdentifier).md")
            try Data("Some `IsCurrent` code.\n\n| Header cell |\n|---|\n| x |\n".utf8).write(to: sample)
            defer { try? FileManager.default.removeItem(at: sample) }
            window.appearance = NSAppearance(named: .vibrantDark)
            window.setContentSize(NSSize(width: 900, height: 400))
            controller.show(sample)
            controller.view.layoutSubtreeIfNeeded()
            let visible = textView.visibleRect
            let rep = textView.bitmapImageRepForCachingDisplay(in: visible)!
            textView.cacheDisplay(in: visible, to: rep)
            let scale = CGFloat(rep.pixelsWide) / visible.width
            func brightness(_ point: NSPoint) -> CGFloat {
                rep.colorAt(x: Int((point.x - visible.minX) * scale), y: Int((point.y - visible.minY) * scale))?.usingColorSpace(.sRGB)?.redComponent ?? -1
            }
            func rect(of needle: String) -> NSRect {
                let characters = (textView.string as NSString).range(of: needle)
                let glyphs = layout.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
                return layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
            }
            let code = rect(of: "IsCurrent"), header = rect(of: "Header cell")
            let page = brightness(NSPoint(x: visible.maxX - 4, y: code.midY))
            check(brightness(NSPoint(x: code.minX - 1, y: code.midY)) > page + 0.02, "vibrant dark: the code chip is a light tint, not black")
            check(brightness(NSPoint(x: header.maxX + 40, y: header.midY)) > page + 0.01, "vibrant dark: the table header is a light tint, not black")
            window.appearance = nil
        }

        if let directory = ProcessInfo.processInfo.environment["QL_SNAPSHOT_DIR"], let textView {
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                controller.show(fixtures.appending(path: "showcase.md"))
                // Tall enough for the whole document.
                textView.layoutManager?.ensureLayout(for: textView.textContainer!)
                let height = (textView.layoutManager?.usedRect(for: textView.textContainer!).height ?? 900) + 80
                window.setContentSize(NSSize(width: 900, height: height))
                controller.view.layoutSubtreeIfNeeded()
                let view = controller.view
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: directory).appending(path: "ql-\(name).png"))
            }
            print("  wrote snapshots to \(directory)")
        }

        print(failures == 0 ? "\nAll Quick Look tests passed." : "\n\(failures) Quick Look test(s) FAILED.")
        exit(failures == 0 ? 0 : 1)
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
