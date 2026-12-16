import Foundation

/// One heading in the document outline.
struct OutlineItem: Identifiable, Hashable, Sendable {
    /// The heading's HTML anchor (a GitHub-style slug, so `[x](#slug)` links work).
    let id: String
    let level: Int
    let title: String
}

struct RenderedMarkdown: Sendable {
    let bodyHTML: String
    let outline: [OutlineItem]
}

/// Converts Markdown to HTML with Foundation's own parser (cmark-gfm).
///
/// Security: every piece of document text is HTML-escaped, so the only markup
/// in the output is markup written by this file. Raw HTML in the document is
/// shown as text, apart from a few attribute-less inline tags such as `<br>`
/// and `<kbd>`. Link and image URLs go through `ContentPolicy.swift`.
enum MarkdownRenderer {
    /// The id of the element holding the document. Headings get slug ids,
    /// which cannot contain ":", so they never collide with it.
    static let contentElementID = "mdrd:content"

    /// Renders `markdown`. Returns nil if the surrounding task is cancelled.
    static func render(_ markdown: String, documentURL: URL?) -> RenderedMarkdown? {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        // NSAttributedString rather than AttributedString: the Swift type stores
        // every run's full block chain, so a small deeply nested file can take
        // gigabytes. The NS form shares one parent chain per block.
        guard let parsed = try? NSAttributedString(markdown: markdown, options: options, baseURL: nil) else {
            return RenderedMarkdown(bodyHTML: "<pre>\(HTML.escape(markdown))</pre>", outline: [])
        }
        guard !Task.isCancelled else { return nil }
        var writer = HTMLWriter(documentDirectory: documentURL?.deletingLastPathComponent())
        return writer.render(parsed)
    }

    /// Wraps rendered body HTML in a complete page. The Content Security Policy
    /// allows only the inline stylesheet (by nonce) and images from `data:` or
    /// the app's own `mdrd-image:` handler: no scripts, frames, fonts, network
    /// requests or form submissions.
    ///
    /// The style values come from app constants (`ReaderStyle`), never from
    /// the document.
    static func page(body: String, stylesheet: String, style: ReaderStyle) -> String {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let zoom = String(format: "%.2f", Preferences.clampedZoom(style.zoom))
        return """
            <!DOCTYPE html>
            <html data-theme="\(style.theme.rawValue)"><head>
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data: \(ImagePolicy.scheme):; style-src 'nonce-\(nonce)'; base-uri 'none'; form-action 'none'">
            <meta charset="utf-8">
            <meta name="color-scheme" content="light dark">
            <meta name="referrer" content="no-referrer">
            <style nonce="\(nonce)">
            \(stylesheet)
            :root { zoom: \(zoom); --reader-font: \(style.font.cssFamily); }
            </style>
            </head>
            <body><main id="\(contentElementID)">\(body)</main></body>
            </html>
            """
    }

    /// The document's raw text as numbered lines, fully escaped.
    static func sourceHTML(_ markdown: String) -> String {
        // The line endings CommonMark recognises ("\r\n" is one Character).
        var lines = markdown.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        var html = "<pre class=\"source\"><code>"
        html.reserveCapacity(markdown.utf8.count + lines.count * 32)
        for line in lines {
            // Each line is a block (see reader.css), so no "\n" between them.
            html += "<span class=\"line\">\(HTML.escape(line))</span>"
        }
        return html + "</code></pre>"
    }
}

extension NSAttributedString.Key {
    /// The link attribute Foundation's Markdown parser sets (AppKit's `.link`,
    /// named here so this file needs only Foundation).
    static let markdownLink = NSAttributedString.Key("NSLink")
}

enum HTML {
    static func escape(_ text: some StringProtocol) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

/// Walks the parsed string's runs and streams HTML.
///
/// Each run carries a presentation intent: the innermost block it sits in,
/// linked to its parents (e.g. paragraph → list item → list), each with a
/// stable identity. The writer keeps a stack of open blocks, closes those a run
/// is no longer in and opens the new ones. This is iterative, so deep nesting
/// cannot overflow the call stack; past `maxDepth` blocks are flattened.
private struct HTMLWriter {
    static let maxDepth = 32
    static let maxInlineTags = 16
    static let maxTitleLength = 200
    static let inlineTags: Set<String> = [
        "b", "i", "u", "s", "em", "strong", "del", "ins", "mark", "small", "sub", "sup", "kbd", "code", "br",
    ]

    enum Alignment { case left, center, right }

    enum BlockKind {
        case paragraph, orderedList, unorderedList, blockQuote, thematicBreak, tableHeaderRow, tableRow, other
        case header(Int)
        case listItem(ordinal: Int)
        case codeBlock(language: String?)
        case table(columns: [Alignment])
        case tableCell(column: Int)
    }

    struct Block {
        let identity: Int
        let kind: BlockKind
        var rendered = true
        var cellsWritten = 0   // table rows: cells emitted so far
        var bodyOpen = false   // tables: <tbody> emitted

        init(_ intent: __NSPresentationIntent) {
            identity = intent.identity
            switch intent.intentKind {
            case .paragraph: kind = .paragraph
            case .header: kind = .header(intent.headerLevel)
            case .orderedList: kind = .orderedList
            case .unorderedList: kind = .unorderedList
            case .listItem: kind = .listItem(ordinal: intent.ordinal)
            case .codeBlock: kind = .codeBlock(language: intent.languageHint)
            case .blockQuote: kind = .blockQuote
            case .thematicBreak: kind = .thematicBreak
            case .table:
                kind = .table(columns: (intent.columnAlignments ?? []).map {
                    switch $0.intValue {
                    case 1: .center
                    case 2: .right
                    default: .left
                    }
                })
            case .tableHeaderRow: kind = .tableHeaderRow
            case .tableRow: kind = .tableRow
            case .tableCell: kind = .tableCell(column: intent.column)
            @unknown default: kind = .other
            }
        }

        var isTable: Bool {
            if case .table = kind { return true }
            return false
        }
    }

    /// The first run of a newly entered block, for task-list detection.
    struct FirstRun {
        let text: String
        let isPlain: Bool
    }

    let documentDirectory: URL?
    private var out = ""
    private var outline: [OutlineItem] = []
    private var usedSlugs: Set<String> = []
    private var slugCounters: [String: Int] = [:]
    private var stack: [Block] = []

    // Inline state, reset at every block boundary.
    private var heading: (level: Int, html: String, text: String)?
    private var currentLink: URL?
    private var linkCloser: String?
    private var pendingImage: (url: URL, alt: String)?
    private var openInlineTags: [String] = []
    private var pendingCheckbox: Bool?   // task item: checkbox goes inside its first paragraph
    private var stripTaskMarker = false

    init(documentDirectory: URL?) {
        self.documentDirectory = documentDirectory
    }

    mutating func render(_ document: NSAttributedString) -> RenderedMarkdown? {
        let text = document.string as NSString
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
            let link = attributes[.markdownLink] as? URL ?? (attributes[.markdownLink] as? String).flatMap { URL(string: $0) }
            let image = attributes[.imageURL] as? URL

            // Identities are unique per block, so an unchanged leaf identity
            // means an unchanged block chain: no need to walk the parents.
            if leaf?.identity != currentLeaf {
                currentLeaf = leaf?.identity
                var chain: [Block] = []
                var node = leaf
                while let intent = node {
                    chain.append(Block(intent))
                    node = intent.parent
                }
                enter(chain.reversed(), first: FirstRun(text: string, isPlain: inline.isEmpty && link == nil && image == nil))
            }
            if inline.contains(.blockHTML) {
                writeHTMLBlock(string)
            } else {
                writeInline(string, inline: inline, link: link, image: image)
            }
        }
        if cancelled { return nil }
        enter([], first: FirstRun(text: "", isPlain: false))
        return RenderedMarkdown(bodyHTML: out, outline: outline)
    }

    // MARK: Output

    private mutating func write(_ html: String) {
        if heading != nil { heading!.html += html } else { out += html }
    }

    // MARK: Blocks

    /// Makes `target` (outermost first) the open block chain.
    private mutating func enter(_ target: [Block], first: FirstRun) {
        var common = 0
        while common < stack.count, common < target.count, stack[common].identity == target[common].identity {
            common += 1
        }
        if common == stack.count, common == target.count { return }
        finishInline()
        while stack.count > common { close(stack.removeLast()) }
        for index in common..<target.count {
            open(target[index], child: index + 1 < target.count ? target[index + 1].kind : nil, first: first)
        }
    }

    private mutating func open(_ newBlock: Block, child: BlockKind?, first: FirstRun) {
        var block = newBlock
        block.rendered = stack.count < Self.maxDepth && (stack.last?.rendered ?? true)
        stack.append(block)
        guard block.rendered else {
            write(" ")   // keep flattened blocks from running together
            return
        }

        switch block.kind {
        case .paragraph:
            write("<p>")
            if let checked = pendingCheckbox {
                pendingCheckbox = nil
                write(checked ? "<span class=\"task-box checked\" title=\"Done\"></span>"
                              : "<span class=\"task-box\" title=\"Not done\"></span>")
                stripTaskMarker = true
            }
        case .header(let level):
            heading = (min(max(level, 1), 6), "", "")
        case .orderedList:
            if case .listItem(let ordinal)? = child, ordinal != 1 {
                write("<ol start=\"\(ordinal)\">")
            } else {
                write("<ol>")
            }
        case .unorderedList:
            write("<ul>")
        case .listItem:
            // GitHub task list: "- [ ] text" arrives as literal text. Only a
            // plain-text first run counts, and only if its paragraph will be
            // rendered (below the depth cap).
            if case .paragraph? = child, first.isPlain, stack.count < Self.maxDepth,
               let checked = Self.taskMarker(first.text) {
                write("<li class=\"task\">")
                pendingCheckbox = checked
            } else {
                write("<li>")
            }
        case .codeBlock(let language):
            let token = language.map(Self.cssToken) ?? ""
            write(token.isEmpty ? "<pre><code>" : "<pre><code class=\"language-\(token)\">")
        case .blockQuote:
            write("<blockquote>")
        case .thematicBreak:
            write("<hr>")
        case .table:
            write("<div class=\"table-wrap\"><table>")
        case .tableHeaderRow:
            write("<thead><tr>")
        case .tableRow:
            if let table = stack.lastIndex(where: \.isTable), !stack[table].bodyOpen {
                stack[table].bodyOpen = true
                write("<tbody>")
            }
            write("<tr>")
        case .tableCell(let column):
            let row = stack.count - 2
            guard row >= 0 else { return }
            // Foundation omits empty cells entirely; pad to keep columns aligned.
            writeEmptyCells(row: stack[row], upTo: column)
            stack[row].cellsWritten = column + 1
            write("<\(cellTag(row: stack[row]))\(alignment(column))>")
        case .other:
            write("<div>")
        }
    }

    private mutating func close(_ block: Block) {
        guard block.rendered else { return }
        switch block.kind {
        case .paragraph:
            write("</p>")
        case .header:
            finishHeading()
        case .orderedList:
            write("</ol>")
        case .unorderedList:
            write("</ul>")
        case .listItem:
            write("</li>")
        case .codeBlock:
            if out.hasSuffix("\n") { out.removeLast() }
            write("</code></pre>")
        case .blockQuote:
            write("</blockquote>")
        case .thematicBreak:
            break
        case .table:
            write(block.bodyOpen ? "</tbody></table></div>" : "</table></div>")
        case .tableHeaderRow:
            writeEmptyCells(row: block, upTo: columnCount)
            write("</tr></thead>")
        case .tableRow:
            writeEmptyCells(row: block, upTo: columnCount)
            write("</tr>")
        case .tableCell:
            if let row = stack.last { write("</\(cellTag(row: row))>") }
        case .other:
            write("</div>")
        }
    }

    private mutating func finishHeading() {
        guard let finished = heading else { return }
        heading = nil
        let title = String(finished.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxTitleLength))
        let id = uniqueSlug(for: title)
        outline.append(OutlineItem(id: id, level: finished.level, title: title))
        write("<h\(finished.level) id=\"\(HTML.escape(id))\">\(finished.html)</h\(finished.level)>")
    }

    /// Embedded HTML is shown as source text, never interpreted. Blocks that
    /// are only comments are hidden, as on GitHub.
    private mutating func writeHTMLBlock(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.isOnlyComments(trimmed) else { return }
        write("<pre class=\"raw-html\" title=\"Embedded HTML is shown as text\">\(HTML.escape(trimmed))</pre>")
    }

    // MARK: Tables

    private var columnCount: Int {
        guard let table = stack.last(where: \.isTable), case .table(let columns) = table.kind else { return 0 }
        return columns.count
    }

    private func cellTag(row: Block) -> String {
        if case .tableHeaderRow = row.kind { return "th" }
        return "td"
    }

    private func alignment(_ column: Int) -> String {
        guard let table = stack.last(where: \.isTable), case .table(let columns) = table.kind,
              columns.indices.contains(column)
        else { return "" }
        switch columns[column] {
        case .center: return " class=\"align-center\""
        case .right: return " class=\"align-right\""
        case .left: return ""
        }
    }

    private mutating func writeEmptyCells(row: Block, upTo column: Int) {
        guard row.cellsWritten < column else { return }
        let tag = cellTag(row: row)
        for index in row.cellsWritten..<column {
            write("<\(tag)\(alignment(index))></\(tag)>")
        }
    }

    // MARK: Inline content

    private mutating func writeInline(_ text: String, inline: InlinePresentationIntent, link: URL?, image: URL?) {
        if let leaf = stack.last, leaf.rendered {
            if case .thematicBreak = leaf.kind { return }
            if case .codeBlock = leaf.kind {
                write(HTML.escape(text))
                return
            }
        }
        var text = text
        if stripTaskMarker {
            stripTaskMarker = false
            text = String(text.dropFirst(4))
        }
        if link != currentLink { setLink(link) }
        if let image {
            if pendingImage?.url == image {
                pendingImage!.alt += text
            } else {
                flushImage()
                pendingImage = (image, text)
            }
            return
        }
        flushImage()

        if inline.contains(.softBreak) {
            write("\n")
            heading?.text += " "
            return
        }
        if inline.contains(.lineBreak) {
            write("<br>")
            return
        }
        if inline.contains(.inlineHTML) {
            writeInlineHTML(text)
            return
        }
        heading?.text += text
        var html = HTML.escape(text)
        if inline.contains(.code) { html = "<code>\(html)</code>" }
        if inline.contains(.strikethrough) { html = "<del>\(html)</del>" }
        if inline.contains(.emphasized) { html = "<em>\(html)</em>" }
        if inline.contains(.stronglyEmphasized) { html = "<strong>\(html)</strong>" }
        write(html)
    }

    private mutating func setLink(_ url: URL?) {
        flushImage()
        if let closer = linkCloser {
            write(closer)
            linkCloser = nil
        }
        currentLink = url
        guard let url else { return }
        switch LinkPolicy.classify(url, documentDirectory: documentDirectory) {
        case .anchor(let fragment):
            write("<a href=\"#\(HTML.escape(fragment))\">")
            linkCloser = "</a>"
        case .external(let target):
            write("<a href=\"\(HTML.escape(LinkPolicy.pageHref(for: target)))\" title=\"\(HTML.escape(target.absoluteString))\">")
            linkCloser = "</a>"
        case .markdown(let file), .localFile(let file):
            write("<a href=\"\(HTML.escape(LinkPolicy.pageHref(for: file)))\" title=\"\(HTML.escape(file.path(percentEncoded: false)))\">")
            linkCloser = "</a>"
        case .blocked(let raw):
            write("<span class=\"blocked-link\" title=\"Blocked link: \(HTML.escape(raw))\">")
            linkCloser = "</span>"
        }
    }

    private mutating func flushImage() {
        guard let (url, rawAlt) = pendingImage else { return }
        pendingImage = nil
        // An empty alt text arrives as U+FFFC (object replacement character).
        let alt = rawAlt.replacingOccurrences(of: "\u{FFFC}", with: "")
        let label = HTML.escape(alt.isEmpty ? "image" : alt)
        switch ImagePolicy.reference(for: url, documentDirectory: documentDirectory) {
        case .local(let pageURL):
            write("<img src=\"\(HTML.escape(pageURL.absoluteString))\" alt=\"\(HTML.escape(alt))\" loading=\"lazy\">")
        case .inline(let dataURI):
            // Validated: only base64 characters, safe inside the attribute as is.
            write("<img src=\"\(dataURI)\" alt=\"\(HTML.escape(alt))\">")
        case .remote(let remote):
            let title = "Remote image not loaded: \(HTML.escape(remote.absoluteString))"
            // Inside a link the placeholder must not be a nested <a>.
            if currentLink == nil {
                write("<a class=\"image-placeholder\" href=\"\(HTML.escape(LinkPolicy.pageHref(for: remote)))\" title=\"\(title)\">\(label)</a>")
            } else {
                write("<span class=\"image-placeholder\" title=\"\(title)\">\(label)</span>")
            }
        case .unavailable(let reason):
            write("<span class=\"image-placeholder\" title=\"\(HTML.escape(reason))\">\(label)</span>")
        }
    }

    /// Allows a handful of attribute-less inline tags (`<br>`, `<kbd>`,
    /// `<sub>`, …); anything else is shown as text. Foundation merges
    /// neighbouring tags into one run ("<b><i>"), so each tag is checked alone.
    private mutating func writeInlineHTML(_ raw: String) {
        if Self.isOnlyComments(raw) { return }
        guard let tags = Self.tagTokens(raw) else {
            write("<span class=\"raw-html\">\(HTML.escape(raw))</span>")
            return
        }
        for tag in tags {
            guard let (name, closing) = Self.simpleTag(tag), Self.inlineTags.contains(name) else {
                if !Self.isOnlyComments(tag) { write("<span class=\"raw-html\">\(HTML.escape(tag))</span>") }
                continue
            }
            if name == "br" {
                write("<br>")
            } else if closing {
                guard let index = openInlineTags.lastIndex(of: name) else { continue }
                while openInlineTags.count > index { write("</\(openInlineTags.removeLast())>") }
            } else if openInlineTags.count < Self.maxInlineTags {
                openInlineTags.append(name)
                write("<\(name)>")
            }
        }
    }

    /// Closes everything still open at the end of a block.
    private mutating func finishInline() {
        setLink(nil)
        while let tag = openInlineTags.popLast() { write("</\(tag)>") }
        stripTaskMarker = false
        pendingCheckbox = nil
    }

    // MARK: Helpers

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
        while usedSlugs.contains(candidate) {
            counter += 1
            candidate = "\(base)-\(counter)"
        }
        slugCounters[base] = counter + 1
        usedSlugs.insert(candidate)
        return candidate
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

    /// Keeps a code block's language hint safe for use in a class attribute.
    static func cssToken(_ language: String) -> String {
        String(language.unicodeScalars.filter {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "-_+#.".unicodeScalars.contains($0))
        }.prefix(32).map(Character.init))
    }
}
