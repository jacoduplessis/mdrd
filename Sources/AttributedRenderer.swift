import AppKit

// Markdown → styled text, shared by the reader and the Quick Look preview.
//
// Security: the output is styled text, so nothing in a document is ever
// interpreted as markup or code. Raw HTML is shown as text, apart from a few
// attribute-less formatting tags. Link targets go through LinkPolicy; in the
// reader a link's value is an opaque `mdrd-open:` URL that only the app's
// click handler understands; in print (PDF) only web and mail links are kept.
// Images are never decoded here: the reader and print get empty attachments
// that `ImageLoader` fills via macOS's sandboxed thumbnail service; the
// preview shows placeholders.

/// One heading in the document outline.
struct OutlineItem: Identifiable, Hashable, Sendable {
    /// GitHub-style slug, so `[x](#slug)` links work.
    let id: String
    let level: Int
    let title: String
    /// Where the heading starts in the rendered text.
    let location: Int
}

/// An image the reader should load into the attachment at `location`.
struct ImageSlot: Sendable {
    let location: Int
    let source: ImageReference
    let alt: String
}

struct RenderOptions: Sendable {
    enum Mode: Sendable {
        /// The app: links are clickable, images load.
        case reader
        /// Quick Look: nothing is clickable, images are placeholders.
        case preview
        /// Printing and PDF export: images load; web and mail links stay
        /// links (clickable in the PDF), nothing else does.
        case print
    }

    var mode = Mode.preview
    var bodySize: CGFloat = 15
    var font = ReaderFont.sanFrancisco
    var theme = ReaderTheme.auto

    init(mode: Mode = .preview, style: ReaderStyle? = nil) {
        self.mode = mode
        if let style {
            bodySize = 16 * Preferences.clampedZoom(style.zoom)
            font = style.font
            theme = style.theme
        }
    }
}

/// The result of a render. NSAttributedString is immutable here and only
/// handed from the render task to the main actor.
struct RenderedDocument: @unchecked Sendable {
    let text: NSAttributedString
    let outline: [OutlineItem]
    let anchors: [String: Int]
    let images: [ImageSlot]
}

/// The Markdown source with line starts, for the source view.
struct SourceDocument: @unchecked Sendable {
    let text: NSAttributedString
    /// UTF-16 offset at which each line (paragraph) starts.
    let lineStarts: [Int]
}

enum AttributedRenderer {
    /// Foundation's parser can hand two blocks the same identity when parses
    /// overlap (seen with concurrent renders), which would mis-nest blocks. So
    /// parsing and walking run one at a time per process.
    private static let lock = NSLock()

    /// Renders `markdown`; nil if the surrounding task is cancelled.
    static func render(_ markdown: String, documentURL: URL?, options: RenderOptions = RenderOptions()) -> RenderedDocument? {
        lock.withLock {
            autoreleasepool { renderAlone(markdown, documentURL: documentURL, options: options) }
        }
    }

    private static func renderAlone(_ markdown: String, documentURL: URL?, options: RenderOptions) -> RenderedDocument? {
        let parsingOptions = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        let palette = Palette(options.theme)
        // NSAttributedString rather than AttributedString: the Swift type stores
        // every run's full block chain, so a small deeply nested file can take
        // gigabytes. The NS form shares one parent chain per block.
        guard let parsed = try? NSAttributedString(markdown: markdown, options: parsingOptions, baseURL: nil) else {
            let text = NSAttributedString(string: markdown, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: options.bodySize * Typography.codeScale, weight: .regular),
                .foregroundColor: palette.text,
            ])
            return RenderedDocument(text: text, outline: [], anchors: [:], images: [])
        }
        guard !Task.isCancelled else { return nil }
        var writer = AttributedWriter(
            documentDirectory: documentURL?.deletingLastPathComponent(), options: options, palette: palette)
        return writer.render(parsed)
    }

    /// The raw Markdown, monospaced, for the source view.
    static func source(_ markdown: String, options: RenderOptions = RenderOptions()) -> SourceDocument {
        let palette = Palette(options.theme)
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.15
        let text = NSAttributedString(string: markdown, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: options.bodySize * Typography.codeScale, weight: .regular),
            .foregroundColor: palette.text,
            .paragraphStyle: style,
        ])
        // Lines as the text view lays them out (paragraphs), so numbers match.
        var starts: [Int] = []
        let string = markdown as NSString
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: [.byParagraphs, .substringNotRequired]) { _, range, _, _ in
            starts.append(range.location)
        }
        if starts.isEmpty { starts = [0] }
        return SourceDocument(text: text, lineStarts: starts)
    }
}

/// Fonts for one render.
private struct Typography {
    let size: CGFloat
    let family: ReaderFont

    var body: NSFont { family.font(size: size) }
    static let codeScale: CGFloat = 0.87

    /// Vertical space in proportion to the text size, so that it scales with
    /// zoom: `space(1)` (the gap between paragraphs) is 16 pt at the default size.
    func space(_ ems: CGFloat) -> CGFloat { (size * ems).rounded() }
    var code: NSFont { .monospacedSystemFont(ofSize: size * Self.codeScale, weight: .regular) }

    func heading(_ level: Int) -> NSFont {
        let scale: [CGFloat] = [1.75, 1.4, 1.2, 1.07, 1.0, 0.93]
        return family.font(size: (size * scale[min(max(level, 1), 6) - 1]).rounded(), bold: true)
    }

    static func adding(_ traits: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    static func monospaced(like font: NSFont) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: font.pointSize * codeScale, weight: .regular)
    }
}

/// Walks the parsed string's runs and builds attributed text. Each block
/// becomes one or more paragraphs; nesting becomes indentation and text blocks
/// (quote bars, code backgrounds, table cells). Iterative, so deep nesting
/// cannot overflow the call stack; indentation and boxes are capped.
private struct AttributedWriter {
    static let maxIndentLevels = 8
    static let maxBoxedLevels = 6
    static let maxImages = 500
    static let maxTitleLength = 200
    static let maxOutlineItems = 5_000      // the sidebar; anchors are kept for every heading
    static let maxToolTipLength = 300
    // TextKit's table layout grows with cells × columns, and a few hundred
    // bytes can declare a 100 × 100 table. Tables over these budgets (rows ×
    // columns², per table and per document) are shown as plain rows.
    static let maxTableColumns = 40
    static let maxTableCost = 100_000
    static let maxDocumentTableCost = 300_000
    static let indent: CGFloat = 24
    static let inlineTags: Set<String> = [
        "b", "i", "u", "s", "em", "strong", "del", "ins", "mark", "small", "sub", "sup", "kbd", "code", "br",
    ]

    enum BlockKind {
        case paragraph, orderedList, unorderedList, blockQuote, thematicBreak, tableHeaderRow, tableRow, codeBlock, other
        case header(Int)
        case listItem(ordinal: Int)
        case table(columns: [NSTextAlignment])
        case tableCell(column: Int)
    }

    struct Block {
        let identity: Int
        let kind: BlockKind
        let rawKind: Int       // the intent kind, to tell apart blocks that share an identity
        var cellsWritten = 0   // rows: cells emitted so far
        var rowCount = 0       // tables: rows started so far

        init(_ intent: __NSPresentationIntent) {
            identity = intent.identity
            rawKind = intent.intentKind.rawValue
            switch intent.intentKind {
            case .paragraph: kind = .paragraph
            case .header: kind = .header(intent.headerLevel)
            case .orderedList: kind = .orderedList
            case .unorderedList: kind = .unorderedList
            case .listItem: kind = .listItem(ordinal: intent.ordinal)
            case .codeBlock: kind = .codeBlock
            case .blockQuote: kind = .blockQuote
            case .thematicBreak: kind = .thematicBreak
            case .table:
                kind = .table(columns: (intent.columnAlignments ?? []).map {
                    switch $0.intValue {
                    case 1: .center
                    case 2: .right
                    default: .natural
                    }
                })
            case .tableHeaderRow: kind = .tableHeaderRow
            case .tableRow: kind = .tableRow
            case .tableCell: kind = .tableCell(column: intent.column)
            @unknown default: kind = .other
            }
        }

        init(identity: Int, kind: BlockKind) {
            self.identity = identity
            self.kind = kind
            rawKind = -1
        }
    }

    let documentDirectory: URL?
    let options: RenderOptions
    let palette: Palette
    let type: Typography
    private let out = NSMutableAttributedString()
    private var stack: [Block] = []
    private var paragraph: [NSAttributedString.Key: Any] = [:]   // attributes of the current paragraph
    private var paragraphStart = 0
    // Markers of list items whose first paragraph has not started yet,
    // outermost first ("- - x" has two), and an ordered task item's checkbox.
    private var pendingMarkers: [(text: String, isTask: Bool)] = []
    private var pendingCheckbox: String?
    private var stripTaskMarker = false
    private var openInlineTags: [String] = []
    // Text blocks must be the same object for every paragraph they span.
    private var textBlocks: [Int: NSTextBlock] = [:]
    private var tables: [Int: NSTextTable] = [:]
    private var plainTables: Set<Int> = []
    private var continuesPlainRow = false
    private var spaceAfterTable = false   // NSTextTable ignores its own bottom margin
    // Outline, anchors and images.
    private var heading: (level: Int, location: Int, title: String)?
    private var outline: [OutlineItem] = []
    private var anchors: [String: Int] = [:]
    private var slugCounters: [String: Int] = [:]
    private var images: [ImageSlot] = []

    init(documentDirectory: URL?, options: RenderOptions, palette: Palette) {
        self.documentDirectory = documentDirectory
        self.options = options
        self.palette = palette
        self.type = Typography(size: options.bodySize, family: options.font)
    }

    mutating func render(_ document: NSAttributedString) -> RenderedDocument? {
        let text = document.string as NSString
        plainTables = Self.oversizedTables(in: document)
        var currentLeaf: Int?
        var runs = 0
        var cancelled = false
        document.enumerateAttributes(in: NSRange(location: 0, length: document.length)) { attributes, range, stop in
            runs += 1
            if runs % 1024 == 0, Task.isCancelled {
                cancelled = true
                stop.pointee = true
                return
            }
            let string = text.substring(with: range)
            let leaf = attributes[.presentationIntentAttributeName] as? __NSPresentationIntent
            let inline = InlinePresentationIntent(
                rawValue: (attributes[.inlinePresentationIntent] as? NSNumber)?.uintValue ?? 0)
            let link = attributes[.link] as? URL ?? (attributes[.link] as? String).flatMap { URL(string: $0) }
            let image = attributes[.imageURL] as? URL

            if leaf?.identity != currentLeaf || inline.contains(.blockHTML) {
                currentLeaf = leaf?.identity
                var chain: [Block] = []
                var node = leaf
                while let intent = node {
                    chain.append(Block(intent))
                    node = intent.parent
                }
                let isPlain = inline.isEmpty && link == nil && image == nil
                enter(chain.reversed(), firstText: isPlain ? string : nil, isHTMLBlock: inline.contains(.blockHTML))
            }
            if inline.contains(.blockHTML) {
                appendHTMLBlock(string)
            } else {
                appendInline(string, inline: inline, link: link, image: image)
            }
        }
        if cancelled { return nil }
        while let block = stack.popLast() { close(block) }   // e.g. pads the last table row
        finishHeading()
        return RenderedDocument(text: out, outline: outline, anchors: anchors, images: images)
    }

    // MARK: Blocks

    private mutating func enter(_ target: [Block], firstText: String?, isHTMLBlock: Bool) {
        var common = 0
        while common < stack.count, common < target.count, stack[common].identity == target[common].identity,
              stack[common].rawKind == target[common].rawKind {
            common += 1
        }
        openInlineTags.removeAll()
        stripTaskMarker = false
        while stack.count > common { close(stack.removeLast()) }
        for index in common..<target.count {
            let child = index + 1 < target.count ? target[index + 1].kind : nil
            open(target[index], child: child, firstText: firstText)
        }
        // Every run with a new leaf (or an HTML block) starts a paragraph,
        // except the next cell of a table shown as plain rows.
        if continuesPlainRow {
            continuesPlainRow = false
            out.append(NSAttributedString(string: "  │  ", attributes: paragraph))
        } else if let leaf = stack.last, leaf.isLeaf || isHTMLBlock {
            startParagraph(isHTMLBlock: isHTMLBlock)
        } else if stack.isEmpty, isHTMLBlock {
            startParagraph(isHTMLBlock: true)
        }
    }

    private mutating func open(_ block: Block, child: BlockKind?, firstText: String?) {
        if case .tableCell(let column) = block.kind, let row = stack.indices.last {
            if isInPlainTable {
                continuesPlainRow = stack[row].cellsWritten > 0
                stack[row].cellsWritten += 1
            } else {
                // Foundation omits empty cells entirely; pad to keep columns aligned.
                let missing = stack[row].cellsWritten..<max(column, stack[row].cellsWritten)
                stack[row].cellsWritten = column + 1
                for index in missing { emptyCell(column: index) }
            }
        }
        stack.append(block)
        switch block.kind {
        case .listItem(let ordinal):
            let listDepth = stack.filter(\.isList).count
            var checkbox: String?
            if case .paragraph? = child, let text = firstText, let checked = Self.taskMarker(text) {
                checkbox = checked ? "☑" : "☐"
            }
            if let parent = stack.dropLast().last, case .orderedList = parent.kind {
                pendingMarkers.append(("\(ordinal).", false))
                pendingCheckbox = checkbox   // "1. ☐ task": number, then the box with the text
            } else if let checkbox {
                pendingMarkers.append((checkbox, true))
            } else {
                pendingMarkers.append((["•", "◦", "▪"][max(listDepth - 1, 0) % 3], false))
            }
        case .table where plainTables.contains(block.identity):
            break
        case .table(let columns):
            let table = NSTextTable()
            table.setValue(100, type: .percentageValueType, for: .width)
            table.setWidth(type.space(0.25), type: .absoluteValueType, for: .margin, edge: .minY)
            table.setWidth(type.space(1), type: .absoluteValueType, for: .margin, edge: .maxY)
            table.numberOfColumns = max(columns.count, 1)
            table.collapsesBorders = true
            table.hidesEmptyCells = false
            tables[block.identity] = table
        case .tableHeaderRow, .tableRow:
            if let index = stack.lastIndex(where: \.isTable) { stack[index].rowCount += 1 }
        default:
            break
        }
    }

    private mutating func close(_ block: Block) {
        switch block.kind {
        case .tableHeaderRow where !isInPlainTable, .tableRow where !isInPlainTable:
            stack.append(block)   // pad remaining cells while the row is still "open"
            if let table = stack.last(where: \.isTable), case .table(let columns) = table.kind {
                for column in block.cellsWritten..<max(columns.count, block.cellsWritten) { emptyCell(column: column) }
            }
            stack.removeLast()
        case .table:
            tables[block.identity] = nil
            spaceAfterTable = true
        case .blockQuote:
            textBlocks[block.identity] = nil
            // The quote's bottom margin is the gap after it; the bar ends with the text.
            setSpacingAfterCurrentParagraph(0, onlyIncrease: false)
        case .codeBlock:
            textBlocks[block.identity] = nil
        case .orderedList, .unorderedList:
            // Space after a top-level list, before whatever follows (items and
            // nested lists are tight).
            if !stack.contains(where: \.isList) { setSpacingAfterCurrentParagraph(type.space(1)) }
        default:
            break
        }
    }

    /// Whether the innermost open table is shown as plain rows.
    private var isInPlainTable: Bool {
        stack.last(where: \.isTable).map { plainTables.contains($0.identity) } ?? false
    }

    /// Tables over the layout budget, decided up front in document order.
    /// Table text sits directly in cells (cell → row → table), so this is one
    /// short parent walk per cell.
    private static func oversizedTables(in document: NSAttributedString) -> Set<Int> {
        var order: [Int] = []
        var columns: [Int: Int] = [:]
        var rows: [Int: Set<Int>] = [:]
        var lastCell: Int?
        document.enumerateAttribute(.presentationIntentAttributeName, in: NSRange(location: 0, length: document.length)) { value, _, _ in
            guard let cell = value as? __NSPresentationIntent, cell.identity != lastCell, cell.intentKind == .tableCell,
                  let row = cell.parent, let table = row.parent, table.intentKind == .table
            else { return }
            lastCell = cell.identity
            if columns[table.identity] == nil {
                columns[table.identity] = table.columnAlignments?.count ?? 0
                order.append(table.identity)
            }
            rows[table.identity, default: []].insert(row.identity)
        }
        var total = 0
        var oversized: Set<Int> = []
        for table in order {
            let width = columns[table] ?? 0
            let cost = (rows[table]?.count ?? 0) * width * width
            if width > maxTableColumns || cost > maxTableCost || total + cost > maxDocumentTableCost {
                oversized.insert(table)
            } else {
                total += cost
            }
        }
        return oversized
    }

    private mutating func emptyCell(column: Int) {
        stack.append(Block(identity: -1, kind: .tableCell(column: column)))
        startParagraph(isHTMLBlock: false)
        // A character to carry the cell's attributes, even at the end of the text.
        out.append(NSAttributedString(string: "\u{00A0}", attributes: paragraph))
        stack.removeLast()
    }

    private mutating func setSpacingAfterCurrentParagraph(_ spacing: CGFloat, onlyIncrease: Bool = true) {
        guard let current = paragraph[.paragraphStyle] as? NSParagraphStyle,
              onlyIncrease ? current.paragraphSpacing < spacing : current.paragraphSpacing != spacing,
              let style = current.mutableCopy() as? NSMutableParagraphStyle
        else { return }
        style.paragraphSpacing = spacing
        paragraph[.paragraphStyle] = style
        let range = NSRange(location: paragraphStart, length: out.length - paragraphStart)
        if range.length > 0 { out.addAttribute(.paragraphStyle, value: style, range: range) }
    }

    /// Ends the previous paragraph and sets up the attributes of a new one
    /// from the open block chain.
    private mutating func startParagraph(isHTMLBlock: Bool) {
        finishHeading()
        if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: paragraph)) }

        var font = type.body
        var color = palette.text
        var blocks: [NSTextBlock] = []
        var listDepth = 0
        var quoteDepth = 0
        var spacingBefore: CGFloat = 0
        var spacingAfter = type.space(1)
        var alignment = NSTextAlignment.natural
        var isBreak = false
        var headingLevel: Int?

        for (index, block) in stack.enumerated() {
            switch block.kind {
            case .blockQuote:
                quoteDepth += 1
                color = palette.secondary
                if quoteDepth <= Self.maxBoxedLevels { blocks.append(quoteBlock(block.identity)) }
            case .listItem:
                listDepth += 1
                spacingAfter = type.space(0.25)
            case .codeBlock:
                font = type.code
                spacingAfter = 0
                if blocks.count <= Self.maxBoxedLevels { blocks.append(codeBlock(block.identity)) }
            case .header(let level):
                font = type.heading(level)
                color = level == 6 ? palette.secondary : palette.text
                spacingBefore = level <= 2 ? type.space(1) : type.space(0.625)
                spacingAfter = type.space(0.375)
                headingLevel = min(max(level, 1), 6)
            case .tableHeaderRow:
                font = Typography.adding(.bold, to: font)
            case .tableCell where isInPlainTable:
                font = NSFont.monospacedSystemFont(ofSize: type.code.pointSize, weight: font.fontDescriptor.symbolicTraits.contains(.bold) ? .semibold : .regular)
                spacingAfter = 0
            case .tableCell(let column):
                if let cell = cellBlock(column: column, stackIndex: index) { blocks.append(cell) }
                if let table = stack.last(where: \.isTable), case .table(let columns) = table.kind,
                   columns.indices.contains(column) {
                    alignment = columns[column]
                }
                spacingAfter = 0
            case .thematicBreak:
                isBreak = true
            default:
                break
            }
        }
        if isHTMLBlock {
            font = type.code
            color = palette.secondary
        }
        if isBreak {
            let rule = NSTextBlock()
            rule.setValue(100, type: .percentageValueType, for: .width)
            rule.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
            rule.setBorderColor(palette.separator, for: .maxY)
            rule.setWidth(type.space(0.125), type: .absoluteValueType, for: .margin, edge: .minY)
            rule.setWidth(type.space(1.25), type: .absoluteValueType, for: .margin, edge: .maxY)
            blocks.append(rule)
            font = NSFont.systemFont(ofSize: 2)
        }

        if spaceAfterTable {
            spaceAfterTable = false
            if let outer = blocks.first, !(outer is NSTextTableBlock) {
                outer.setWidth(max(outer.width(for: .margin, edge: .minY), type.space(1)), type: .absoluteValueType, for: .margin, edge: .minY)
            } else if blocks.isEmpty {
                spacingBefore = max(spacingBefore, type.space(1))
            }
        }

        let style = NSMutableParagraphStyle()
        let indent = CGFloat(min(listDepth, Self.maxIndentLevels)) * Self.indent
        style.headIndent = indent
        style.firstLineHeadIndent = indent
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        style.lineHeightMultiple = font == type.code ? 1.1 : 1.2
        style.alignment = alignment
        style.textBlocks = blocks
        let markers = pendingMarkers
        if !markers.isEmpty {
            // Hanging markers: each sits one level left of the next; the text
            // starts at the last tab stop.
            let count = CGFloat(markers.count)
            style.firstLineHeadIndent = max(indent - count * Self.indent, 0)
            style.tabStops = (1...markers.count).map {
                NSTextTab(textAlignment: .left, location: max(indent - (count - CGFloat($0)) * Self.indent, 0))
            }
            stripTaskMarker = markers.last?.isTask == true || pendingCheckbox != nil
        }
        paragraph = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        paragraphStart = out.length
        if let level = headingLevel { heading = (level, out.length, "") }
        for marker in markers {
            var markerAttributes = paragraph
            markerAttributes[.foregroundColor] = marker.isTask ? palette.link : palette.secondary
            out.append(NSAttributedString(string: marker.text + "\t", attributes: markerAttributes))
        }
        if let checkbox = pendingCheckbox, !markers.isEmpty {
            var boxAttributes = paragraph
            boxAttributes[.foregroundColor] = palette.link
            out.append(NSAttributedString(string: checkbox + " ", attributes: boxAttributes))
        }
        pendingMarkers.removeAll()
        pendingCheckbox = nil
    }

    private mutating func finishHeading() {
        guard let finished = heading else { return }
        heading = nil
        let title = String(finished.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxTitleLength))
        let slug = uniqueSlug(for: title)
        anchors[slug] = finished.location
        if outline.count < Self.maxOutlineItems {
            outline.append(OutlineItem(id: slug, level: finished.level, title: title, location: finished.location))
        }
    }

    private mutating func quoteBlock(_ identity: Int) -> NSTextBlock {
        if let block = textBlocks[identity] { return block }
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
        block.setBorderColor(palette.separator, for: .minX)
        block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(type.space(0.25), type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(type.space(1), type: .absoluteValueType, for: .margin, edge: .maxY)
        textBlocks[identity] = block
        return block
    }

    private mutating func codeBlock(_ identity: Int) -> NSTextBlock {
        if let block = textBlocks[identity] { return block }
        let block = FilledTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.fill = palette.fill
        block.setWidth(10, type: .absoluteValueType, for: .padding)
        block.setWidth(type.space(0.25), type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(type.space(1), type: .absoluteValueType, for: .margin, edge: .maxY)
        textBlocks[identity] = block
        return block
    }

    private func cellBlock(column: Int, stackIndex: Int) -> NSTextBlock? {
        guard let tableBlock = stack[..<stackIndex].last(where: \.isTable),
              let table = tables[tableBlock.identity],
              column < table.numberOfColumns
        else { return nil }
        let row = max(tableBlock.rowCount - 1, 0)
        let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        cell.setWidth(0.5, type: .absoluteValueType, for: .border)
        cell.setBorderColor(palette.separator)
        cell.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
        cell.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
        cell.setWidth(4, type: .absoluteValueType, for: .padding, edge: .minY)
        cell.setWidth(4, type: .absoluteValueType, for: .padding, edge: .maxY)
        if row == 0 { cell.backgroundColor = palette.fill }
        return cell
    }

    private mutating func appendHTMLBlock(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.isOnlyComments(trimmed) else { return }
        out.append(NSAttributedString(string: trimmed, attributes: paragraph))
    }

    // MARK: Inline content

    private mutating func appendInline(_ text: String, inline: InlinePresentationIntent, link: URL?, image: URL?) {
        var text = text
        if let leaf = stack.last {
            if case .thematicBreak = leaf.kind { text = "\u{00A0}" }
            if case .codeBlock = leaf.kind, text.hasSuffix("\n") { text.removeLast() }
        }
        if stripTaskMarker {
            stripTaskMarker = false
            text = String(text.dropFirst(4))
        }
        if inline.contains(.softBreak) { text = " " }
        if inline.contains(.lineBreak) { text = "\u{2028}" }
        if inline.contains(.inlineHTML) {
            appendInlineHTML(text)
            return
        }
        if image == nil { heading?.title += text == "\u{2028}" ? " " : text }

        var attributes = paragraph
        var font = attributes[.font] as? NSFont ?? type.body
        var traits: NSFontDescriptor.SymbolicTraits = []
        if inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
        if inline.contains(.emphasized) { traits.insert(.italic) }
        var monospaced = inline.contains(.code)
        var strike = inline.contains(.strikethrough)
        var underline = false
        var highlight = false
        var baseline: CGFloat = 0
        var scale: CGFloat = 1
        for tag in openInlineTags {
            switch tag {
            case "b", "strong": traits.insert(.bold)
            case "i", "em": traits.insert(.italic)
            case "code", "kbd": monospaced = true
            case "s", "del": strike = true
            case "u", "ins": underline = true
            case "mark": highlight = true
            case "small": scale = 0.85
            case "sub": scale = 0.75; baseline = -font.pointSize * 0.2
            case "sup": scale = 0.75; baseline = font.pointSize * 0.35
            default: break
            }
        }
        if monospaced {
            font = Typography.monospaced(like: font)
            // Inline code: warm text on a warm chip. <kbd>: a neutral key cap.
            let isKey = !inline.contains(.code) && openInlineTags.contains("kbd") && !openInlineTags.contains("code")
            attributes[.codeChip] = isKey ? palette.fill : palette.codeFill
            if !isKey { attributes[.foregroundColor] = palette.codeText }
        }
        if !traits.isEmpty { font = Typography.adding(traits, to: font) }
        if scale != 1 { font = NSFont(descriptor: font.fontDescriptor, size: font.pointSize * scale) ?? font }
        attributes[.font] = font
        if strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if highlight { attributes[.backgroundColor] = NSColor(srgbRed: 1, green: 0.8, blue: 0, alpha: 0.35) }
        if baseline != 0 { attributes[.baselineOffset] = baseline }
        if let link { styleLink(link, text: text, in: &attributes) }

        if let image {
            appendImage(image, alt: text, attributes: attributes)
        } else if attributes[.codeChip] != nil {
            appendChip(text, attributes: attributes)
        } else {
            out.append(NSAttributedString(string: text, attributes: attributes))
        }
    }

    /// Code on a chip, with room around it: kerning after the character
    /// before it and after its own last character (the chip covers most of
    /// both gaps). The text itself is unchanged, so copy and find still match.
    private mutating func appendChip(_ text: String, attributes: [NSAttributedString.Key: Any]) {
        guard !text.isEmpty else { return }
        let previous = out.length - 1
        if previous >= paragraphStart, previous >= 0 {
            let character = out.mutableString.character(at: previous)
            if out.attribute(.codeChip, at: previous, effectiveRange: nil) != nil {
                out.removeAttribute(.kern, range: NSRange(location: previous, length: 1))   // the same chip goes on
            } else if character != 0x09, character != 0x0A, character != 0x2028 {
                out.addAttribute(.kern, value: CodeChip.gap, range: NSRange(location: previous, length: 1))
            }
        }
        out.append(NSAttributedString(string: text, attributes: attributes))
        out.addAttribute(.kern, value: CodeChip.gap, range: out.mutableString.rangeOfComposedCharacterSequence(at: out.length - 1))
    }

    private mutating func appendImage(_ url: URL, alt rawAlt: String, attributes: [NSAttributedString.Key: Any]) {
        // An empty alt text arrives as U+FFFC (object replacement character).
        let alt = rawAlt.replacingOccurrences(of: "\u{FFFC}", with: "")
        var attributes = attributes
        let reference = ImagePolicy.reference(for: url, documentDirectory: documentDirectory)
        switch reference {
        case .local, .inline:
            if options.mode != .preview, images.count < Self.maxImages {
                // An empty attachment; ImageLoader fills it in (or shows the alt text).
                images.append(ImageSlot(location: out.length, source: reference, alt: alt))
                attributes[.attachment] = NSTextAttachment()
                out.append(NSAttributedString(string: "\u{FFFC}", attributes: attributes))
                return
            }
            attributes[.toolTip] = options.mode == .preview ? "Images are not shown in Quick Look" : "Too many images"
        case .remote(let remote):
            attributes[.toolTip] = Self.tip("Remote image (not loaded): \(remote.absoluteString)")
            if attributes[.link] == nil, let link = linkValue(for: remote) {
                attributes[.link] = link
                attributes[.foregroundColor] = palette.link
            }
        case .unavailable(let reason):
            attributes[.toolTip] = Self.tip(reason)
        }
        if attributes[.link] == nil { attributes[.foregroundColor] = palette.secondary }
        out.append(NSAttributedString(string: "🖼 " + (alt.isEmpty ? "image" : alt), attributes: attributes))
    }

    /// Links look like links and show where they go. In the reader the value
    /// is an opaque `mdrd-open:` URL handled by the app; in print it is the
    /// real address of a web or mail link; in the preview there is no link.
    /// A link whose text names a different site than it goes to is flagged.
    private func styleLink(_ url: URL, text: String, in attributes: inout [NSAttributedString.Key: Any]) {
        let warning = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
        switch LinkPolicy.classify(url, documentDirectory: documentDirectory) {
        case .external(let destination):
            attributes[.toolTip] = Self.tip(destination.absoluteString)
            if let shown = Self.siteNamed(by: text), let real = destination.host()?.lowercased(),
               Self.bareHost(shown) != Self.bareHost(real) {
                attributes[.underlineStyle] = warning
                attributes[.underlineColor] = palette.warning
                attributes[.toolTip] = Self.tip("This link goes to \(real), not \(shown): \(destination.absoluteString)")
            }
        case .markdown(let file), .localFile(let file):
            attributes[.toolTip] = Self.tip(file.path(percentEncoded: false))
        case .anchor(let fragment):
            attributes[.toolTip] = Self.tip("#" + fragment)
        case .blocked(let raw):
            attributes[.underlineStyle] = warning
            attributes[.underlineColor] = palette.warning
            attributes[.toolTip] = Self.tip("Blocked link: \(raw)")
            return
        }
        attributes[.link] = linkValue(for: url)
        // In a PDF, only links that work there look like links.
        if options.mode != .print || attributes[.link] != nil { attributes[.foregroundColor] = palette.link }
    }

    /// The `.link` value for an allowed destination in this mode, if any.
    private func linkValue(for url: URL) -> URL? {
        let target = LinkPolicy.classify(url, documentDirectory: documentDirectory)
        switch (options.mode, target) {
        case (.preview, _), (_, .blocked):
            return nil
        case (.print, .external(let destination)):
            return destination
        case (.print, _):
            return nil
        case (.reader, .external(let destination)):
            return URL(string: LinkPolicy.opaqueLink(for: destination))
        case (.reader, .markdown(let file)), (.reader, .localFile(let file)):
            return URL(string: LinkPolicy.opaqueLink(for: file))
        case (.reader, .anchor(let fragment)):
            return URL(string: "#" + fragment).flatMap { URL(string: LinkPolicy.opaqueLink(for: $0)) }
        }
    }

    /// Attribute-less formatting tags (`inlineTags`) as formatting; anything else
    /// is shown as text.
    private mutating func appendInlineHTML(_ raw: String) {
        if Self.isOnlyComments(raw) { return }
        for token in Self.tagTokens(raw) ?? [Substring(raw)] {
            guard let (name, closing) = Self.simpleTag(token), Self.inlineTags.contains(name) else {
                if !Self.isOnlyComments(token) {
                    var attributes = paragraph
                    attributes[.font] = Typography.monospaced(like: paragraph[.font] as? NSFont ?? type.body)
                    attributes[.foregroundColor] = palette.secondary
                    out.append(NSAttributedString(string: String(token), attributes: attributes))
                }
                continue
            }
            if name == "br" {
                out.append(NSAttributedString(string: "\u{2028}", attributes: paragraph))
            } else if closing {
                if let index = openInlineTags.lastIndex(of: name) { openInlineTags.removeSubrange(index...) }
            } else if openInlineTags.count < 16 {
                openInlineTags.append(name)
            }
        }
    }

    // MARK: Helpers

    /// GitHub-style slug, unique within the document.
    private mutating func uniqueSlug(for title: String) -> String {
        var base = ""
        for character in title.lowercased() {
            if character.isLetter || character.isNumber || character == "-" || character == "_" {
                base.append(character)
            } else if character == " " {
                base.append("-")
            }
        }
        if base.isEmpty { base = "section" }
        var counter = slugCounters[base, default: 0]
        var candidate = counter == 0 ? base : "\(base)-\(counter)"
        while anchors[candidate] != nil {
            counter += 1
            candidate = "\(base)-\(counter)"
        }
        slugCounters[base] = counter + 1
        return candidate
    }

    /// Tooltips are capped: a multi-megabyte URL would make a multi-megabyte tooltip.
    static func tip(_ text: String) -> String {
        text.count <= maxToolTipLength ? text : String(text.prefix(maxToolTipLength)) + "…"
    }

    /// The site a link's text names, if it looks like a web address
    /// ("https://bank.example/login", "bank.example"), lowercased.
    static func siteNamed(by text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count < 2_000, !text.contains(where: \.isWhitespace) else { return nil }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: text)?.host()?.lowercased()
        }
        let host = lower.prefix { !"/?#:".contains($0) }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }),
              let top = labels.last, top.count >= 2, top.allSatisfy(\.isLetter)
        else { return nil }
        return String(host)
    }

    static func bareHost(_ host: String) -> String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    static func taskMarker(_ text: String) -> Bool? {
        for (marker, checked) in [("[ ]", false), ("[x]", true), ("[X]", true)]
        where text == marker || text.hasPrefix(marker + " ") {
            return checked
        }
        return nil
    }

    /// Splits "<b> <i>" into ["<b>", "<i>"]; nil if anything but tags and
    /// whitespace is present.
    static func tagTokens(_ raw: String) -> [Substring]? {
        var tokens: [Substring] = []
        var rest = Substring(raw)
        while true {
            rest = rest.drop(while: \.isWhitespace)
            if rest.isEmpty { return tokens }
            guard rest.first == "<", let end = rest.firstIndex(of: ">") else { return nil }
            tokens.append(rest[...end])
            rest = rest[rest.index(after: end)...]
        }
    }

    /// `<name>`, `</name>` or `<name/>` with no attributes, else nil.
    static func simpleTag(_ raw: Substring) -> (name: String, closing: Bool)? {
        var tag = raw
        guard tag.hasPrefix("<"), tag.hasSuffix(">") else { return nil }
        tag = tag.dropFirst().dropLast()
        let closing = tag.hasPrefix("/")
        if closing { tag = tag.dropFirst() }
        if tag.hasSuffix("/") { tag = tag.dropLast() }
        let name = tag.trimmingCharacters(in: .whitespaces).lowercased()
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ $0.isASCII && $0.properties.isAlphabetic }) else {
            return nil
        }
        return (name, closing)
    }

    static func isOnlyComments(_ html: some StringProtocol) -> Bool {
        var rest = Substring(html)
        while true {
            rest = rest.drop(while: \.isWhitespace)
            if rest.isEmpty { return true }
            guard rest.hasPrefix("<!--"), let end = rest.range(of: "-->") else { return false }
            rest = rest[end.upperBound...]
        }
    }
}

private extension AttributedWriter.Block {
    var isTable: Bool {
        if case .table = kind { return true }
        return false
    }

    var isList: Bool {
        switch kind {
        case .orderedList, .unorderedList: true
        default: false
        }
    }

    /// Blocks that hold text directly (each starts a paragraph).
    var isLeaf: Bool {
        switch kind {
        case .paragraph, .header, .codeBlock, .thematicBreak, .tableCell, .other: true
        default: false
        }
    }
}

extension NSAttributedString.Key {
    /// Inline code and key caps: the fill of the chip drawn behind them (see
    /// CodeChipLayoutManager).
    static let codeChip = NSAttributedString.Key("mdrdCodeChip")
}

enum CodeChip {
    static let gap: CGFloat = 3      // kerning on each side
    static let pad: CGFloat = 2.5    // how far the chip reaches into it
    static let radius: CGFloat = 4
}

/// Draws the rounded chips behind inline code (`.codeChip`), under the
/// selection and the text. Used by the reader, printing and Quick Look.
final class CodeChipLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let storage = textStorage, let container = textContainers.first {
            let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            storage.enumerateAttribute(.codeChip, in: characters) { value, range, _ in
                guard let fill = value as? NSColor else { return }
                let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: 15)
                let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                fill.setFill()
                // One rect per line the code is on.
                enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                        in: container) { rect, _ in
                    let glyph = self.glyphIndex(for: NSPoint(x: rect.midX, y: rect.midY), in: container)
                    let baseline = self.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + self.location(forGlyphAt: glyph).y
                    let chip = NSRect(x: origin.x + rect.minX - CodeChip.pad, y: origin.y + baseline - font.ascender - 1,
                                      width: rect.width + 2 * CodeChip.pad - CodeChip.gap, height: font.ascender - font.descender + 2)
                    NSBezierPath(roundedRect: chip, xRadius: CodeChip.radius, yRadius: CodeChip.radius).fill()
                }
            }
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }
}

/// A text block whose background stops at its margins and has rounded
/// corners. (TextKit 1 paints a block's background over its margins too, so
/// neighbouring blocks would merge.)
final class FilledTextBlock: NSTextBlock {
    var fill: NSColor?

    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?,
                                 characterRange: NSRange, layoutManager: NSLayoutManager) {
        if let fill {
            let rect = NSRect(
                x: frameRect.minX + width(for: .margin, edge: .minX),
                y: frameRect.minY + width(for: .margin, edge: .minY),
                width: frameRect.width - width(for: .margin, edge: .minX) - width(for: .margin, edge: .maxX),
                height: frameRect.height - width(for: .margin, edge: .minY) - width(for: .margin, edge: .maxY))
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        }
        super.drawBackground(withFrame: frameRect, in: controlView, characterRange: characterRange, layoutManager: layoutManager)
    }

    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        (copy as? FilledTextBlock)?.fill = fill
        return copy
    }
}
