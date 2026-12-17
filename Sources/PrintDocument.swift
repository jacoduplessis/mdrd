import AppKit

/// A light, paginated copy of a document, for printing (⌘P) and PDF export
/// (`--pdf`): the White theme at print size, with images. Rendered in print
/// mode, so web and mail links stay clickable in the PDF and nothing else is
/// a link.
@MainActor
enum PrintDocument {
    /// Body text at 12 pt.
    static let zoom = 0.75

    /// Pagination shared by ⌘P and `--pdf`: fit the width, break pages
    /// between lines.
    @discardableResult
    static func configure(_ info: NSPrintInfo) -> NSPrintInfo {
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        return info
    }

    /// A4 portrait with 2 cm margins, for `--pdf`.
    static func a4() -> NSPrintInfo {
        let info = NSPrintInfo()
        info.paperSize = NSSize(width: 595.28, height: 841.89)
        info.orientation = .portrait
        info.topMargin = 56
        info.bottomMargin = 56
        info.leftMargin = 56
        info.rightMargin = 56
        return configure(info)
    }

    /// The document as a text view as wide as the page's printable area, with
    /// its images loaded (or their alt text where they cannot be).
    static func makeView(_ markdown: String, fileURL: URL?, font: ReaderFont, printInfo: NSPrintInfo) async -> NSTextView? {
        let options = RenderOptions(mode: .print, style: ReaderStyle(zoom: zoom, theme: .white, font: font))
        guard let document = await Task.detached(priority: .userInitiated, operation: {
            AttributedRenderer.render(markdown, documentURL: fileURL, options: options)
        }).value else { return nil }

        let width = printInfo.paperSize.width - printInfo.leftMargin - printInfo.rightMargin
        let view = PrintTextView(usingTextLayoutManager: false)   // TextKit 1: tables and text blocks
        view.textContainer?.replaceLayoutManager(CodeChipLayoutManager())
        view.frame = NSRect(x: 0, y: 0, width: width, height: 100)
        view.textContainerInset = .zero
        view.isEditable = false
        view.drawsBackground = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        view.appearance = NSAppearance(named: .aqua)
        view.textStorage?.setAttributedString(document.text)
        let string = document.text.string as NSString
        view.headings = document.outline.map { string.paragraphRange(for: NSRange(location: $0.location, length: 0)) }

        if let storage = view.textStorage {
            let color = Palette(.white).secondary
            let root = fileURL.flatMap(ImagePolicy.imageRoot(for:))
            await ImageLoader.load(document.images, root: root, scale: 2) { slot, image in
                guard slot.location < storage.length else { return }
                let font = storage.attribute(.font, at: slot.location, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: 12)
                let attachment = ImageLoader.attachment(for: image, alt: slot.alt, font: font, color: color)
                storage.addAttribute(.attachment, value: attachment, range: NSRange(location: slot.location, length: 1))
            }
        }
        view.sizeToFit()
        return view
    }

    /// Lays `view` out on pages and returns the PDF and its page count.
    static func pdf(of view: NSView, printInfo: NSPrintInfo) throws -> (data: Data, pages: Int) {
        // A print job saved to a file paginates (a PDF operation into memory
        // would make one long page). The file is private and removed after.
        let file = FileManager.default.temporaryDirectory.appending(path: "mdrd-print-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let info = printInfo.copy() as? NSPrintInfo ?? printInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.run() else { throw CocoaError(.fileWriteUnknown) }
        let data = try Data(contentsOf: file)
        guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider), pdf.numberOfPages > 0
        else { throw CocoaError(.fileWriteUnknown) }
        return (data, pdf.numberOfPages)
    }
}

/// Breaks pages between lines, never through one (NSTextView does this
/// itself only outside boxed blocks such as code), and never right after a
/// heading: a heading that would end a page moves to the next one.
final class PrintTextView: NSTextView {
    /// Character ranges of the headings, in order.
    var headings: [NSRange] = []

    override func adjustPageHeightNew(_ newBottom: UnsafeMutablePointer<CGFloat>, top oldTop: CGFloat,
                                      bottom oldBottom: CGFloat, limit bottomLimit: CGFloat) {
        super.adjustPageHeightNew(newBottom, top: oldTop, bottom: oldBottom, limit: bottomLimit)
        guard let layout = layoutManager, let container = textContainer, layout.numberOfGlyphs > 0 else { return }
        let origin = textContainerOrigin
        func line(at x: CGFloat, _ y: CGFloat) -> (range: NSRange, minY: CGFloat, maxY: CGFloat) {
            var range = NSRange()
            let glyph = layout.glyphIndex(for: NSPoint(x: x, y: y - origin.y), in: container)
            let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            return (range, rect.minY + origin.y, rect.maxY + origin.y)
        }
        var bottom = newBottom.pointee
        // A line the break would cut (in any table column) moves down.
        var moved = true
        for _ in 0..<8 where moved {
            moved = false
            for step in 0...4 {
                let crossing = line(at: container.size.width * CGFloat(step) / 4, bottom - 0.5)
                if crossing.minY < bottom - 0.5, crossing.maxY > bottom + 0.5, crossing.minY >= bottomLimit {
                    bottom = crossing.minY
                    moved = true
                }
            }
        }
        // A heading ending the page moves down with it.
        let last = line(at: 0, bottom - 1)
        let character = layout.characterRange(forGlyphRange: last.range, actualGlyphRange: nil).location
        if let heading = headings.first(where: { NSLocationInRange(character, $0) }) {
            let headingTop = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: heading.location), effectiveRange: nil).minY + origin.y
            if headingTop >= bottomLimit, headingTop > oldTop { bottom = headingTop }
        }
        newBottom.pointee = bottom
    }
}
