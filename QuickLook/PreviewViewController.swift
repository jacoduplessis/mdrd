import AppKit
import QuickLookUI

/// The Quick Look preview (Finder's space bar, column view, Spotlight, …).
///
/// Runs in its own App Sandboxed process with no network access and read
/// access only to the file being previewed. Renders natively (no web view), so
/// a preview starts no helper processes. Nothing in the preview is clickable.
@objc(MDRDPreviewViewController)
final class PreviewViewController: NSViewController, QLPreviewingController {
    private let scrollView = NSScrollView()
    private let textView = CenteredTextView(usingTextLayoutManager: false)   // TextKit 1: tables and text blocks

    override func loadView() {
        textView.textContainer?.replaceLayoutManager(CodeChipLayoutManager())
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.frame = NSRect(x: 0, y: 0, width: 820, height: 720)
        textView.frame = scrollView.contentView.bounds
        view = scrollView
    }

    nonisolated func preparePreviewOfFile(at url: URL) async throws {
        await show(url)
    }

    func show(_ url: URL) {
        _ = view
        let content: NSAttributedString
        do {
            let markdown = try DocumentText.read(contentsOf: url)
            content = AttributedRenderer.render(markdown, documentURL: url)?.text ?? NSAttributedString()
        } catch {
            let message = (error as? CocoaError)?.code == .fileReadTooLarge
                ? "This file is too large to preview (the limit is \(DocumentText.maxBytes >> 20) MB)."
                : "This file could not be read."
            content = NSAttributedString(string: message, attributes: [
                .font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.secondaryLabelColor,
            ])
        }
        textView.textStorage?.setAttributedString(content)
        textView.scroll(.zero)
    }
}
