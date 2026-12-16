import AppKit

/// Renders Markdown as styled text for the Quick Look preview, using native
/// text layout instead of a web view: no helper processes, no network access.
///
/// Like `MarkdownRenderer`, it treats the document as untrusted. The output is
/// plain styled text: nothing is clickable (links are styled, with their
/// destination as a tooltip), no image is loaded (placeholders only), and raw
/// HTML is shown as text apart from a few formatting tags.
enum AttributedRenderer {
    static func render(_ markdown: String, documentURL: URL?) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        // NSAttributedString rather than AttributedString: see MarkdownRenderer.
        guard let parsed = try? NSAttributedString(markdown: markdown, options: options, baseURL: nil) else {
            return NSAttributedString(string: markdown, attributes: [.font: Style.code, .foregroundColor: NSColor.textColor])
        }
        var writer = AttributedWriter(documentDirectory: documentURL?.deletingLastPathComponent())
        return writer.render(parsed)
    }
}

private enum Style {
    static let bodySize: CGFloat = 15
    static let indent: CGFloat = 24
    static var body: NSFont { .systemFont(ofSize: bodySize) }
    static var code: NSFont { .monospacedSystemFont(ofSize: 13, weight: .regular) }
    static var fill: NSColor { .quaternarySystemFill }

    static func heading(_ level: Int) -> NSFont {
        let sizes: [CGFloat] = [26, 21, 18, 16, 15, 14]
        return NSFont.systemFont(ofSize: sizes[min(max(level, 1), 6) - 1], weight: .semibold)
    }

    static func adding(_ traits: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    static func monospaced(like font: NSFont) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: font.pointSize * 0.88, weight: .regular)
    }
}

/// Walks the parsed string's runs like `HTMLWriter`, but builds attributed text.
/// Each block becomes one or more paragraphs; nesting becomes indentation and
/// text blocks (quote bars, code backgrounds, table cells).
private struct AttributedWriter {
    static let maxIndentLevels = 8
    static let maxBoxedLevels = 6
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
        var cellsWritten = 0   // rows: cells emitted so far
        var rowCount = 0       // tables: rows started so far

        init(_ intent: __NSPresentationIntent) {
            identity = intent.identity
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
    }

    let documentDirectory: URL?
    private let out = NSMutableAttributedString()
    private var stack: [Block] = []
    private var paragraph: [NSAttributedString.Key: Any] = [:]   // attributes of the current paragraph
    private var paragraphStart = 0
    private var pendingMarker: (text: String, isTask: Bool)?
    private var stripTaskMarker = false
    private var openInlineTags: [String] = []
    // Text blocks must be the same object for every paragraph they span.
    private var textBlocks: [Int: NSTextBlock] = [:]
    private var tables: [Int: NSTextTable] = [:]

    init(documentDirectory: URL?) {
        self.documentDirectory = documentDirectory
    }

    mutating func render(_ document: NSAttributedString) -> NSAttributedString {
        let text = document.string as NSString
        var currentLeaf: Int?
        document.enumerateAttributes(in: NSRange(location: 0, length: document.length)) { attributes, range, _ in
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
        while let block = stack.popLast() { close(block) }   // e.g. pads the last table row
        return out
    }

    // MARK: Blocks

    private mutating func enter(_ target: [Block], firstText: String?, isHTMLBlock: Bool) {
        var common = 0
        while common < stack.count, common < target.count, stack[common].identity == target[common].identity {
            common += 1
        }
        openInlineTags.removeAll()
        stripTaskMarker = false
        while stack.count > common { close(stack.removeLast()) }
        for index in common..<target.count {
            let child = index + 1 < target.count ? target[index + 1].kind : nil
            open(target[index], child: child, firstText: firstText)
        }
        // Every run with a new leaf (or an HTML block) starts a paragraph.
        if let leaf = stack.last, leaf.isLeaf || isHTMLBlock {
            startParagraph(isHTMLBlock: isHTMLBlock)
        } else if stack.isEmpty, isHTMLBlock {
            startParagraph(isHTMLBlock: true)
        }
    }

    private mutating func open(_ block: Block, child: BlockKind?, firstText: String?) {
        if case .tableCell(let column) = block.kind, let row = stack.indices.last {
            // Foundation omits empty cells entirely; pad to keep columns aligned.
            let missing = stack[row].cellsWritten..<max(column, stack[row].cellsWritten)
            stack[row].cellsWritten = column + 1
            for index in missing { emptyCell(column: index) }
        }
        stack.append(block)
        switch block.kind {
        case .listItem(let ordinal):
            let listDepth = stack.filter(\.isList).count
            if case .paragraph? = child, let text = firstText, let checked = Self.taskMarker(text) {
                pendingMarker = (checked ? "☑" : "☐", true)
            } else if let parent = stack.dropLast().last, case .orderedList = parent.kind {
                pendingMarker = ("\(ordinal).", false)
            } else {
                pendingMarker = (["•", "◦", "▪"][(listDepth - 1) % 3], false)
            }
        case .table(let columns):
            let table = NSTextTable()
            table.setValue(100, type: .percentageValueType, for: .width)
            table.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
            table.setWidth(14, type: .absoluteValueType, for: .margin, edge: .maxY)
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
        case .tableHeaderRow, .tableRow:
            stack.append(block)   // pad remaining cells while the row is still "open"
            if let table = stack.last(where: \.isTable), case .table(let columns) = table.kind {
                for column in block.cellsWritten..<max(columns.count, block.cellsWritten) { emptyCell(column: column) }
            }
            stack.removeLast()
        case .table:
            tables[block.identity] = nil
        case .blockQuote, .codeBlock:
            textBlocks[block.identity] = nil
        case .orderedList, .unorderedList:
            // Space after a list, before whatever follows (items are tight).
            setSpacingAfterCurrentParagraph(10)
        default:
            break
        }
    }

    private mutating func setSpacingAfterCurrentParagraph(_ spacing: CGFloat) {
        guard let current = paragraph[.paragraphStyle] as? NSParagraphStyle, current.paragraphSpacing < spacing,
              let style = current.mutableCopy() as? NSMutableParagraphStyle
        else { return }
        style.paragraphSpacing = spacing
        paragraph[.paragraphStyle] = style
        let range = NSRange(location: paragraphStart, length: out.length - paragraphStart)
        if range.length > 0 { out.addAttribute(.paragraphStyle, value: style, range: range) }
    }

    private mutating func emptyCell(column: Int) {
        stack.append(Block(syntheticCell: column))
        startParagraph(isHTMLBlock: false)
        // A character to carry the cell's attributes, even at the end of the text.
        out.append(NSAttributedString(string: "\u{00A0}", attributes: paragraph))
        stack.removeLast()
    }

    /// Ends the previous paragraph and sets up the attributes of a new one
    /// from the open block chain.
    private mutating func startParagraph(isHTMLBlock: Bool) {
        if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: paragraph)) }

        var font = Style.body
        var color = NSColor.textColor
        var blocks: [NSTextBlock] = []
        var listDepth = 0
        var quoteDepth = 0
        var spacingBefore: CGFloat = 0
        var spacingAfter: CGFloat = 10
        var alignment = NSTextAlignment.natural
        var isBreak = false

        for (index, block) in stack.enumerated() {
            switch block.kind {
            case .blockQuote:
                quoteDepth += 1
                color = .secondaryLabelColor
                if quoteDepth <= Self.maxBoxedLevels { blocks.append(quoteBlock(block.identity)) }
            case .listItem:
                listDepth += 1
                spacingAfter = 4
            case .codeBlock:
                font = Style.code
                spacingAfter = 0
                if blocks.count < Self.maxBoxedLevels + 1 { blocks.append(codeBlock(block.identity)) }
            case .header(let level):
                font = Style.heading(level)
                color = level == 6 ? .secondaryLabelColor : .labelColor
                spacingBefore = level <= 2 ? 16 : 10
                spacingAfter = 6
            case .tableHeaderRow:
                font = Style.adding(.bold, to: font)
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
            font = Style.code
            color = .secondaryLabelColor
        }
        if isBreak {
            let rule = NSTextBlock()
            rule.setValue(100, type: .percentageValueType, for: .width)
            rule.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
            rule.setBorderColor(.separatorColor, for: .maxY)
            rule.setWidth(8, type: .absoluteValueType, for: .margin, edge: .minY)
            rule.setWidth(14, type: .absoluteValueType, for: .margin, edge: .maxY)
            blocks.append(rule)
            font = NSFont.systemFont(ofSize: 2)
        }

        let style = NSMutableParagraphStyle()
        let indent = CGFloat(min(listDepth, Self.maxIndentLevels)) * Style.indent
        style.headIndent = indent
        style.firstLineHeadIndent = indent
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        style.lineHeightMultiple = font == Style.code ? 1.1 : 1.2
        style.alignment = alignment
        style.textBlocks = blocks
        if let marker = pendingMarker {
            // Hanging marker: it sits left of the indent; the text starts at a tab stop.
            style.firstLineHeadIndent = max(indent - Style.indent, 0)
            style.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            stripTaskMarker = marker.isTask
        }
        paragraph = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        paragraphStart = out.length
        if let marker = pendingMarker {
            pendingMarker = nil
            var markerAttributes = paragraph
            markerAttributes[.foregroundColor] = marker.isTask ? NSColor.controlAccentColor : NSColor.secondaryLabelColor
            out.append(NSAttributedString(string: marker.text + "\t", attributes: markerAttributes))
        }
    }

    private mutating func quoteBlock(_ identity: Int) -> NSTextBlock {
        if let block = textBlocks[identity] { return block }
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
        block.setBorderColor(.separatorColor, for: .minX)
        block.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(10, type: .absoluteValueType, for: .margin, edge: .maxY)
        textBlocks[identity] = block
        return block
    }

    private mutating func codeBlock(_ identity: Int) -> NSTextBlock {
        if let block = textBlocks[identity] { return block }
        let block = FilledTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        block.fill = Style.fill
        block.setWidth(10, type: .absoluteValueType, for: .padding)
        block.setWidth(4, type: .absoluteValueType, for: .margin, edge: .minY)
        block.setWidth(12, type: .absoluteValueType, for: .margin, edge: .maxY)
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
        cell.setBorderColor(.separatorColor)
        cell.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
        cell.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
        cell.setWidth(4, type: .absoluteValueType, for: .padding, edge: .minY)
        cell.setWidth(4, type: .absoluteValueType, for: .padding, edge: .maxY)
        if row == 0 { cell.backgroundColor = Style.fill }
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

        var attributes = paragraph
        var font = attributes[.font] as? NSFont ?? Style.body
        if let image {
            // Images are never loaded in the preview.
            let alt = text.replacingOccurrences(of: "\u{FFFC}", with: "")
            text = "🖼 " + (alt.isEmpty ? "image" : alt)
            attributes[.foregroundColor] = NSColor.secondaryLabelColor
            attributes[.toolTip] = image.scheme?.hasPrefix("http") == true
                ? "Remote image (not loaded): \(image.absoluteString)"
                : "Images are not shown in Quick Look: \(image.absoluteString)"
        }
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
            font = Style.monospaced(like: font)
            attributes[.backgroundColor] = Style.fill
        }
        if !traits.isEmpty { font = Style.adding(traits, to: font) }
        if scale != 1 { font = NSFont(descriptor: font.fontDescriptor, size: font.pointSize * scale) ?? font }
        attributes[.font] = font
        if strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if underline { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if highlight { attributes[.backgroundColor] = NSColor.systemYellow.withAlphaComponent(0.35) }
        if baseline != 0 { attributes[.baselineOffset] = baseline }
        if let link, image == nil { styleLink(link, in: &attributes) }

        out.append(NSAttributedString(string: text, attributes: attributes))
    }

    /// Links look like links and show where they go, but are not clickable.
    private func styleLink(_ url: URL, in attributes: inout [NSAttributedString.Key: Any]) {
        switch LinkPolicy.classify(url, documentDirectory: documentDirectory) {
        case .external(let target):
            attributes[.foregroundColor] = NSColor.linkColor
            attributes[.toolTip] = target.absoluteString
        case .markdown(let file), .localFile(let file):
            attributes[.foregroundColor] = NSColor.linkColor
            attributes[.toolTip] = file.path(percentEncoded: false)
        case .anchor(let fragment):
            attributes[.foregroundColor] = NSColor.linkColor
            attributes[.toolTip] = "#" + fragment
        case .blocked(let raw):
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
            attributes[.underlineColor] = NSColor.systemRed
            attributes[.toolTip] = "Blocked link: \(raw)"
        }
    }

    /// The same attribute-less tags the app allows, as formatting; anything
    /// else is shown as text.
    private mutating func appendInlineHTML(_ raw: String) {
        if Self.isOnlyComments(raw) { return }
        for token in Self.tagTokens(raw) ?? [Substring(raw)] {
            guard let (name, closing) = Self.simpleTag(token), Self.inlineTags.contains(name) else {
                if !Self.isOnlyComments(token) {
                    var attributes = paragraph
                    attributes[.font] = Style.monospaced(like: paragraph[.font] as? NSFont ?? Style.body)
                    attributes[.foregroundColor] = NSColor.secondaryLabelColor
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

    // MARK: Helpers (same rules as HTMLWriter)

    static func taskMarker(_ text: String) -> Bool? {
        for (marker, checked) in [("[ ]", false), ("[x]", true), ("[X]", true)]
        where text == marker || text.hasPrefix(marker + " ") {
            return checked
        }
        return nil
    }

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

/// A text block whose background stops at its margins. (TextKit 1 paints a
/// block's background over its margins too, so neighbouring blocks merge.)
private final class FilledTextBlock: NSTextBlock {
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

private extension AttributedWriter.Block {
    init(syntheticCell column: Int) {
        self.init(identity: -1, kind: .tableCell(column: column))
    }

    init(identity: Int, kind: AttributedWriter.BlockKind) {
        self.identity = identity
        self.kind = kind
    }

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
