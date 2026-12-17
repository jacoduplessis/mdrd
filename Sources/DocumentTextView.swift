import AppKit

/// A place in the text: the line holding `character` sits `offset` points
/// above the top of the view. Survives re-renders (live reload, zoom, font)
/// far better than a pixel offset, since only the text it points into has to
/// be laid out again.
struct ScrollPosition: Equatable {
    var character = 0
    var offset: CGFloat = 0
    static let top = ScrollPosition()
}

/// The reader's document view: a read-only text view in a scroll view.
///
/// Links in the text carry opaque `mdrd-open:` values. Every click goes
/// through `textView(_:clickedOnLink:at:)`, which re-checks the destination
/// with LinkPolicy: in-page anchors scroll, everything else goes to
/// `openLink` (the app's LinkRouter). Nothing else can follow a link.
@MainActor
final class DocumentTextView: NSObject, NSTextViewDelegate {
    let scrollView = NSScrollView()
    let textView = ReaderTextView(usingTextLayoutManager: false)   // TextKit 1: tables and text blocks
    var openLink: (URL) -> Void = { _ in }
    private var anchors: [String: Int] = [:]
    private var imageTask: Task<Void, Never>?
    private var generation = 0
    private var secondaryColor = NSColor.secondaryLabelColor
    private let ruler: LineNumberRuler

    override init() {
        ruler = LineNumberRuler(textView: textView)
        super.init()
        textView.textContainer?.replaceLayoutManager(CodeChipLayoutManager())
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.displaysLinkToolTips = false   // our own tooltips show the real destination
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]   // keep the renderer's colours
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        // Lay out only what is on screen (the rest follows in the background):
        // jumping and resizing then cost the same in long documents as in
        // short ones. Positions are kept by character (ScrollPosition).
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.delegate = self

        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.verticalRulerView = ruler
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = false
        scrollView.findBarPosition = .aboveContent
    }

    // MARK: Content

    /// Replaces the text and scrolls to `position` in it. Local images load
    /// only from inside `imageRoot` (see `ImagePolicy.imageRoot`).
    func show(_ text: NSAttributedString, anchors: [String: Int], images: [ImageSlot], imageRoot: String? = nil,
              at position: ScrollPosition) {
        generation += 1
        imageTask?.cancel()
        self.anchors = anchors
        // Emptying first is much faster than replacing laid-out text in place
        // (15 ms instead of about a second for a 600 KB document).
        textView.textStorage?.setAttributedString(NSAttributedString())
        textView.textStorage?.setAttributedString(text)
        scroll(to: position)
        loadImages(images, root: imageRoot, generation: generation)
    }

    func setSourceMode(_ isSource: Bool, lineStarts: [Int]) {
        ruler.lineStarts = lineStarts
        // Room for the widest line number.
        ruler.ruleThickness = max(46, CGFloat(String(lineStarts.count).count) * 7 + 18)
        if scrollView.rulersVisible != isSource {
            scrollView.rulersVisible = isSource
            scrollView.tile()   // make room for (or reclaim) the ruler now
        }
        ruler.needsDisplay = true
    }

    func apply(_ palette: Palette, maxTextWidth: CGFloat?) {
        let appearance = palette.appearanceName.flatMap(NSAppearance.init(named:))
        scrollView.appearance = appearance
        textView.backgroundColor = palette.background
        scrollView.backgroundColor = palette.background
        ruler.background = palette.background
        ruler.textColor = palette.secondary
        secondaryColor = palette.secondary
        textView.maxTextWidth = maxTextWidth
        textView.margin = maxTextWidth == nil ? 12 : 28
    }

    // MARK: Scrolling

    /// The reader's place: the first line at the top of the view.
    var position: ScrollPosition {
        guard let layout = textView.layoutManager, let container = textView.textContainer,
              layout.numberOfGlyphs > 0
        else { return .top }
        let top = scrollView.contentView.bounds.minY - textView.textContainerOrigin.y
        guard top > 0 else { return .top }
        let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: top), in: container)
        let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return ScrollPosition(character: layout.characterIndexForGlyph(at: glyph),
                              offset: min(max(top - line.minY, 0), line.height))
    }

    /// Scrolls so that the reader is at `position` (or as close as the end
    /// of the document allows).
    func scroll(to position: ScrollPosition) {
        guard let layout = textView.layoutManager, let length = textView.textStorage?.length,
              position != .top, length > 0
        else { return scroll(toY: 0) }
        let range = NSRange(location: min(position.character, length - 1), length: 1)
        layout.ensureLayout(forCharacterRange: range)
        // With partial layout the view may not have grown to include that
        // text yet; this makes it.
        textView.scrollRangeToVisible(range)
        let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: range.location), effectiveRange: nil)
        scroll(toY: line.minY + textView.textContainerOrigin.y + position.offset)
    }

    /// Puts the character at `location` near the top of the view.
    func scroll(toCharacter location: Int) {
        scroll(to: ScrollPosition(character: location, offset: -8))
    }

    private func scroll(toY y: CGFloat) {
        let maxY = max(0, textView.frame.height - scrollView.contentSize.height)
        // Keep the horizontal origin: with line numbers shown, the scroll view
        // shifts it to make room for the ruler.
        let x = scrollView.contentView.bounds.origin.x
        scrollView.contentView.scroll(to: NSPoint(x: x, y: min(max(y, 0), maxY)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func showFindBar() {
        textView.window?.makeFirstResponder(textView)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performTextFinderAction(item)
    }

    // MARK: Links

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let value = link as? URL ?? (link as? String).flatMap { URL(string: $0) }
        guard let value, let target = LinkPolicy.target(fromOpaqueLink: value) else { return true }   // swallow anything else
        if case .anchor(let fragment) = LinkPolicy.classify(target, documentDirectory: nil) {
            let slug = fragment.removingPercentEncoding ?? fragment
            if let location = anchors[slug] ?? anchors[slug.lowercased()] { scroll(toCharacter: location) }
        } else {
            openLink(target)
        }
        return true
    }

    /// A short menu of our own: AppKit's would offer "Copy Link" with the
    /// internal link value, and switches for link and data detection.
    func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        let menu = NSMenu()
        if view.selectedRange().length > 0 {
            menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        }
        if let storage = view.textStorage, charIndex < storage.length,
           let value = storage.attribute(.link, at: charIndex, effectiveRange: nil),
           let address = ReaderTextView.realAddress(of: value) {
            let item = NSMenuItem(title: "Copy Link", action: #selector(copyLink(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = address
            menu.addItem(item)
        }
        menu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "")
        return menu
    }

    @objc private func copyLink(_ sender: NSMenuItem) {
        guard let address = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([address as NSURL, address.absoluteString as NSString])
    }

    // MARK: Images

    private func loadImages(_ slots: [ImageSlot], root: String?, generation: Int) {
        guard !slots.isEmpty else { return }
        let scale = scrollView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        imageTask = Task { [weak self] in
            await ImageLoader.load(slots, root: root, scale: scale) { slot, image in
                self?.place(image, in: slot, generation: generation)
            }
        }
    }

    private func place(_ image: LoadedImage?, in slot: ImageSlot, generation: Int) {
        guard generation == self.generation, let storage = textView.textStorage, slot.location < storage.length,
              storage.attribute(.attachment, at: slot.location, effectiveRange: nil) != nil
        else { return }
        let font = storage.attribute(.font, at: slot.location, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: 15)
        let attachment = ImageLoader.attachment(for: image, alt: slot.alt, font: font, color: secondaryColor)
        // An image above the reader's place pushes the text down; stay put.
        let current = position
        let keep = current != .top && slot.location < current.character
        storage.addAttribute(.attachment, value: attachment, range: NSRange(location: slot.location, length: 1))
        if keep { scroll(to: current) }
    }
}

/// Line numbers beside the source view.
final class LineNumberRuler: NSRulerView {
    var lineStarts: [Int] = [0]
    var background: NSColor = .textBackgroundColor
    var textColor: NSColor = .secondaryLabelColor
    private weak var textView: NSTextView?

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: nil, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 46
    }

    required init(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        if let clip = scrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    @objc private func redraw() { needsDisplay = true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        background.setFill()
        bounds.fill()
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer,
              let length = textView.textStorage?.length
        else { return }
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
        // First line at or before the visible range (binary search).
        var low = 0, high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= characters.location { low = mid } else { high = mid - 1 }
        }
        var line = low
        while line < lineStarts.count, lineStarts[line] <= NSMaxRange(characters) {
            let start = lineStarts[line]
            guard start <= length else { break }
            let glyph = start < length ? layout.glyphIndexForCharacter(at: start) : max(layout.numberOfGlyphs - 1, 0)
            let fragment = start < length ? layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil) : layout.extraLineFragmentRect
            let y = convert(NSPoint(x: 0, y: fragment.minY + textView.textContainerOrigin.y), from: textView).y
            let label = NSAttributedString(string: "\(line + 1)", attributes: attributes)
            let size = label.size()
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y + (fragment.height - size.height) / 2))
            line += 1
        }
    }
}

/// The reader's text view. Copying and dragging carry the real web and mail
/// addresses of links (other links become plain text), never the internal
/// `mdrd-open:` values; automatic link and data detection cannot be switched
/// on, since they would add links that bypass LinkPolicy.
final class ReaderTextView: CenteredTextView {
    /// The address behind an opaque link value, if it is a web or mail link.
    static func realAddress(of value: Any) -> URL? {
        guard let url = value as? URL, let target = LinkPolicy.target(fromOpaqueLink: url),
              case .external(let address) = LinkPolicy.classify(target, documentDirectory: nil)
        else { return nil }
        return address
    }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let storage = textStorage else { return false }
        let selection = NSMutableAttributedString()
        for range in selectedRanges.map(\.rangeValue) where range.length > 0 && NSMaxRange(range) <= storage.length {
            if selection.length > 0 { selection.append(NSAttributedString(string: "\n")) }
            selection.append(storage.attributedSubstring(from: range))
        }
        guard selection.length > 0 else { return false }
        selection.enumerateAttribute(.link, in: NSRange(location: 0, length: selection.length)) { value, range, _ in
            guard let value else { return }
            if let address = Self.realAddress(of: value) {
                selection.addAttribute(.link, value: address, range: range)
            } else {
                selection.removeAttribute(.link, range: range)
            }
        }
        pboard.clearContents()
        return pboard.writeObjects([selection])
    }

    override func toggleAutomaticLinkDetection(_ sender: Any?) {}
    override func toggleAutomaticDataDetection(_ sender: Any?) {}

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(toggleAutomaticLinkDetection(_:)) || item.action == #selector(toggleAutomaticDataDetection(_:)) {
            return false
        }
        return super.validateUserInterfaceItem(item)
    }
}
