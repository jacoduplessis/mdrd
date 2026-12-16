import Foundation

// Renderer and content-policy tests. Run with `./build.sh test`.
//
// Besides targeted cases, every rendered fixture is checked against the
// properties the security model relies on: only allow-listed tags and
// attributes appear, every link goes to an in-page anchor or the app's own
// `mdrd-open:` scheme, and every image is a validated data: URI or the app's
// own `mdrd-image:` scheme.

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

        testEscaping()
        testInlineTags()
        testLinks(in: scratch)
        try testImages(in: scratch)
        testStructure()
        testRobustness()
        testPage()
        testSource()
        for name in ["hostile.md", "showcase.md"] {
            let url = fixtures.appending(path: name)
            let markdown = try String(contentsOf: url, encoding: .utf8)
            assertSafe(render(markdown, at: url), name)
            assertSafe(MarkdownRenderer.sourceHTML(markdown), "\(name) source view")
        }

        print(failures == 0 ? "\nAll renderer tests passed." : "\n\(failures) renderer test(s) FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Cases

    static func testEscaping() {
        let html = render("""
            <script>alert(1)</script>

            Text <img src=x onerror=alert(1)> and <span onclick="x()">span</span>.

            <b>bold</b> <KBD>K</KBD> a<br>b <b onclick=x>attr</b> <sub>unclosed

            ```html
            </code></pre><script>alert(1)</script>
            ```

            `<script>` and <!-- hidden comment -->

            <!-- block comment -->
            """)
        check(!html.contains("<script"), "script tags are escaped")
        check(!html.contains("<img src=x"), "inline <img> is escaped")
        check(!html.contains("<span onclick"), "attributes in inline HTML are escaped")
        check(html.contains("<b>bold</b>") && html.contains("<kbd>K</kbd>") && html.contains("a<br>b"),
              "attribute-less inline tags are allowed")
        check(html.contains("&lt;b onclick=x&gt;"), "allowed tag with attributes is escaped")
        check(html.contains("<sub>unclosed</sub></p>"), "unclosed inline tag is closed at end of block")
        check(html.contains("&lt;/code&gt;&lt;/pre&gt;&lt;script&gt;"), "code block content is escaped")
        check(!html.contains("hidden comment") && !html.contains("block comment"), "HTML comments are hidden")
    }

    static func testInlineTags() {
        check(render("x <br><br> y").contains("x <br><br> y"), "adjacent <br><br> both allowed")
        let keys = render("<kbd><kbd>Ctrl</kbd>+<kbd>C</kbd></kbd> then text")
        check(keys.contains("<kbd><kbd>Ctrl</kbd>+<kbd>C</kbd></kbd> then text</p>"), "nested <kbd> stays balanced")
        check(render("H<sub><i>2</i></sub>O").contains("H<sub><i>2</i></sub>O"), "adjacent <sub><i> allowed")
        let mixed = render("a <b><img src=x> b")
        check(mixed.contains("&lt;img src=x&gt;") && !mixed.contains("<img"), "a bad tag next to a good one is escaped")
    }

    static func testLinks(in directory: URL) {
        let document = directory.appending(path: "doc.md")
        let directoryURL = document.deletingLastPathComponent()
        func target(_ raw: String) -> LinkTarget {
            LinkPolicy.classify(URL(string: raw)!, documentDirectory: directoryURL)
        }
        check(target("https://example.com/a") == .external(URL(string: "https://example.com/a")!), "https is external")
        check(target("HTTP://example.com") == .external(URL(string: "HTTP://example.com")!), "scheme check is case-insensitive")
        check(target("mailto:a@example.com") == .external(URL(string: "mailto:a@example.com")!), "mailto is external")
        check(target("#intro") == .anchor("intro"), "fragment is an in-page anchor")
        check(target("other.md#part") == .markdown(URL(filePath: directoryURL.path + "/other.md")), "relative .md opens in reader")
        check(target("../up/notes.markdown") == .markdown(URL(filePath: directoryURL.deletingLastPathComponent().path + "/up/notes.markdown").standardized),
              "parent-relative .markdown resolves")
        check(target("file:///System/Applications/Calculator.app") == .localFile(URL(filePath: "/System/Applications/Calculator.app")),
              "app bundle link is reveal-only")
        check(target("run.command") == .localFile(URL(filePath: directoryURL.path + "/run.command")), "script link is reveal-only")
        for blocked in ["javascript:alert(1)", "JaVaScRiPt:alert(1)", "data:text/html;base64,PHA+", "vbscript:x",
                        "smb://host/share", "afp://host/share", "ssh://host", "x-apple.systempreferences:x",
                        "file://evil.example.com/share/x.md", "//evil.example.com/x", "about:blank", "https:///nohost",
                        "file:etc/hosts", "mdrd-open:x", "mdrd-image:/etc/passwd"] {
            if case .blocked = target(blocked) { check(true, "blocked: \(blocked)") } else { check(false, "blocked: \(blocked)") }
        }
        check(LinkPolicy.classify(URL(string: "other.md")!, documentDirectory: nil) == .blocked("other.md"),
              "relative link without a document is blocked")

        let original = URL(string: "https://example.com/a b?q=\"x\"&y=<1>#frag")!
        let href = LinkPolicy.pageHref(for: original)
        check(href.hasPrefix("mdrd-open:") && href.dropFirst(10).allSatisfy { $0.isLetter || $0.isNumber || $0 == "%" },
              "page href is opaque and attribute-safe")
        check(LinkPolicy.target(fromPageHref: URL(string: href)!) == original, "page href round-trips")
        check(LinkPolicy.target(fromPageHref: URL(string: "https://example.com")!) == nil, "only mdrd-open: hrefs are decoded")

        let html = render("[a](javascript:alert(1)) [b](https://example.com/\"x) [c](other.md) [d](#top)", at: document)
        check(!html.contains("href=\"javascript") && html.contains("title=\"Blocked link: javascript:alert(1)\""),
              "javascript link has no href; tooltip shows what was blocked")
        check(html.contains("class=\"blocked-link\""), "blocked link rendered inert")
        check(!html.contains("href=\"https:") && !html.contains("href=\"file:"), "no real URLs in hrefs")
        check(html.contains("title=\"\(directoryURL.path)/other.md\""), "local link shows its path on hover")
        check(html.contains("href=\"#top\""), "anchor link kept")
    }

    static func testImages(in directory: URL) throws {
        let fm = FileManager.default
        // 1×1 transparent PNG.
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!
        try png.write(to: directory.appending(path: "dot.png"))
        try Data("secret".utf8).write(to: directory.appending(path: "secret.txt"))
        try? fm.removeItem(at: directory.appending(path: "link.png"))
        try fm.createSymbolicLink(at: directory.appending(path: "link.png"), withDestinationURL: directory.appending(path: "secret.txt"))
        try? fm.removeItem(at: directory.appending(path: "good-link.png"))
        try fm.createSymbolicLink(at: directory.appending(path: "good-link.png"), withDestinationURL: directory.appending(path: "dot.png"))
        check(mkfifo(directory.appending(path: "pipe.png").path, 0o600) == 0, "test setup: create FIFO")
        try fm.createDirectory(at: directory.appending(path: "folder.png"), withIntermediateDirectories: true)

        let document = directory.appending(path: "doc.md")
        func reference(_ raw: String) -> ImageReference {
            ImagePolicy.reference(for: URL(string: raw)!, documentDirectory: directoryURL(document))
        }
        func loads(_ name: String) -> Bool {
            guard case .local(let url) = reference(name) else { return false }
            return (try? ImagePolicy.load(url)) != nil
        }

        // Rendering never reads files; the scheme handler does, with all checks.
        check(render("![alt](dot.png)", at: document).contains("<img src=\"mdrd-image:\(directory.path)/dot.png\" alt=\"alt\" loading=\"lazy\">"),
              "local image becomes an mdrd-image: URL")
        check(loads("dot.png"), "local PNG loads")
        check((try? ImagePolicy.load(URL(string: "mdrd-image:\(directory.path)/dot.png")!))?.mimeType == "image/png", "PNG MIME type")
        check(loads("good-link.png"), "symlink to an image loads")
        check(!loads("link.png"), "symlink to a non-image is refused")
        if case .unavailable = reference("secret.txt") { check(true, "non-image extension is refused") } else { check(false, "non-image extension is refused") }
        if case .unavailable = reference("/etc/passwd") { check(true, "/etc/passwd is refused") } else { check(false, "/etc/passwd is refused") }
        let start = Date()
        check(!loads("pipe.png"), "FIFO is refused")
        check(Date().timeIntervalSince(start) < 1, "FIFO does not block")
        check(!loads("folder.png"), "directory is refused")
        check(!loads("missing.png"), "missing image is refused")
        check((try? ImagePolicy.load(URL(string: "https://example.com/x.png")!)) == nil, "handler refuses other schemes")
        if case .unavailable = reference("x.heic") { check(true, "formats Lockdown Mode cannot decode are refused") } else { check(false, "formats Lockdown Mode cannot decode are refused") }

        let repeated = render(String(repeating: "![a](/System/Library/CoreServices/DefaultDesktop.heic) ![b](big.png)\n", count: 20), at: document)
        check(repeated.utf8.count < 8_000, "repeated image references stay small (\(repeated.utf8.count) bytes)")

        let remote = render("![alt](https://example.com/pixel.gif)", at: document)
        check(!remote.contains("<img") && remote.contains("class=\"image-placeholder\" href=\"mdrd-open:"),
              "remote image becomes a placeholder link")
        check(render("![](x.png) ![](https://example.com/y.png)", at: document).contains(">image</a>")
              && !render("![](https://example.com/y.png)", at: document).contains("\u{FFFC}"), "empty alt text shows \"image\"")
        let badge = render("[![build](https://example.com/badge.svg)](https://example.com/ci)", at: document)
        check(!badge.contains("<a class=\"image-placeholder\""), "placeholder inside a link is not a nested <a>")

        check(render("![alt](data:image/png;base64,\(png.base64EncodedString()))").contains("<img src=\"data:image/png;base64,"),
              "inline PNG data URI is allowed")
        check(!render("![alt](data:text/html;base64,PHNjcmlwdD4=)").contains("<img"), "data:text/html is refused")
        check(!render("![alt](data:image/svg+xml,<svg onload=alert(1)>)").contains("<img"), "non-base64 data URI is refused")
        check(!render("![alt](javascript:alert(1))").contains("<img"), "javascript: image is refused")
    }

    static func testStructure() {
        let html = render("""
            # Hello, World!
            # Hello, World!
            ## Ünïcode *Title*
            ### hello-world-1
            # Content

            3. three
            4. four

            - [ ] open task
            - [x] done task
            - plain
            - `[x] code span`

            | a | b | c |
            |:--|:-:|--:|
            | 1 |   | 3 |
            |   | 5 |

            line one\\
            line two
            """)
        check(html.contains("<h1 id=\"hello-world\">") && html.contains("<h1 id=\"hello-world-1\">"), "duplicate headings get unique ids")
        check(html.contains("<h2 id=\"ünïcode-title\">"), "unicode slug")
        check(html.contains("<h3 id=\"hello-world-1-1\">"), "slug collision with literal heading text")
        check(html.contains("<h1 id=\"content\">") && MarkdownRenderer.contentElementID != "content",
              "heading ids cannot collide with the content element")
        check(html.contains("<ol start=\"3\">"), "ordered list keeps its start number")
        check(html.contains("<li class=\"task\"><p><span class=\"task-box\" title=\"Not done\"></span>open task</p>"), "open task")
        check(html.contains("<span class=\"task-box checked\" title=\"Done\"></span>done task"), "done task")
        check(html.contains("<li><p><code>[x] code span</code></p></li>"), "code span starting with [x] is not a task")
        check(html.matches(of: /<th[ >]/).count == 3, "three header cells")
        check(html.matches(of: /<td[ >]/).count == 6, "empty cells are padded")
        check(html.contains("<th class=\"align-center\">b</th>") && html.contains("<td class=\"align-right\">3</td>"), "column alignment")
        check(html.contains("line one<br>"), "hard line break")

        let outline = MarkdownRenderer.render("# A\n\ntext\n\n## B `code`\n\n### C\n\n# \(String(repeating: "x", count: 500))", documentURL: nil)!.outline
        check(outline.prefix(3).map(\.title) == ["A", "B code", "C"] && outline.prefix(3).map(\.level) == [1, 2, 3], "outline titles and levels")
        check(outline.last?.title.count == 200, "outline titles are truncated")
    }

    static func testRobustness() {
        var start = Date()
        let quotes = render(String(repeating: "> ", count: 20_000) + "deep")
        check(quotes.contains("deep") && Date().timeIntervalSince(start) < 5, "20k nested quotes render without crashing")

        // Review finding: deep nesting × many runs used to take gigabytes.
        start = Date()
        let lazy = render(String(repeating: "> ", count: 5_000) + "x\n" + String(repeating: "a\n", count: 20_000))
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let seconds = Date().timeIntervalSince(start)
        check(lazy.contains("x\na\na") && seconds < 3 && usage.ru_maxrss < 1 << 30,
              "deep nesting with many lines stays cheap (\(String(format: "%.2f", seconds)) s, peak \(usage.ru_maxrss >> 20) MB)")

        var nested = ""
        for depth in 0..<500 { nested += String(repeating: "  ", count: depth) + "- item \(depth)\n" }
        let lists = render(nested)
        check(lists.contains("item 499"), "500 nested lists render")
        check(lists.components(separatedBy: "<ul>").count - 1 <= 32, "nesting depth is capped")
        check(lists.contains(/item 40\s+item 41/), "flattened blocks stay separated")

        var deepTask = ""
        for depth in 0..<40 { deepTask += String(repeating: "  ", count: depth) + "- level \(depth)\n" }
        deepTask += String(repeating: "  ", count: 40) + "- [x] deep task\n\nHello world paragraph\n"
        check(render(deepTask).contains("<p>Hello world paragraph</p>"), "task state does not leak past the depth cap")

        start = Date()
        var big = ""
        for index in 0..<4_000 {
            big += "## Section \(index)\n\nSome **bold** text with a [link](https://example.com/\(index)) and `code`.\n\n"
            big += "- item\n- item\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n```swift\nlet x = \(index)\n```\n\n"
        }
        let bigHTML = render(big)
        check(bigHTML.contains("Section 3999"),
              "large document (\(big.utf8.count / 1024) KB) renders in \(String(format: "%.2f", Date().timeIntervalSince(start))) s")
    }

    static func testPage() {
        let style = ReaderStyle(zoom: 1.25, theme: .sepia, font: .georgia)
        let page = MarkdownRenderer.page(body: "<p>x</p>", stylesheet: "body{}", style: style)
        check(page.hasPrefix("<!DOCTYPE html>"), "page has doctype")
        check(page.contains("default-src 'none'; img-src data: mdrd-image:; style-src 'nonce-"), "page has strict CSP")
        let cspIndex = page.range(of: "Content-Security-Policy")!.lowerBound
        let styleIndex = page.range(of: "<style")!.lowerBound
        check(cspIndex < styleIndex, "CSP comes before any content")
        check(page.contains(":root { zoom: 1.25; --reader-font: \"Georgia\", serif; }"), "zoom and font are applied")
        check(page.contains("<html data-theme=\"sepia\">"), "theme is applied")
        check(page.contains("<main id=\"\(MarkdownRenderer.contentElementID)\">"), "content element present")
        check(MarkdownRenderer.page(body: "", stylesheet: "", style: ReaderStyle(zoom: 99)).contains("zoom: 3.00;"), "zoom is clamped")
        for font in ReaderFont.allCases {
            check(!font.cssFamily.contains(";") && !font.cssFamily.contains("}") && !font.cssFamily.contains("<"),
                  "font \(font.label) is a plain font-family value")
        }
    }

    static func testSource() {
        let html = MarkdownRenderer.sourceHTML("# Title\r\n<script>alert(1)</script>\n\n  indented & \"quoted\"\n")
        check(html == "<pre class=\"source\"><code><span class=\"line\"># Title</span>"
              + "<span class=\"line\">&lt;script&gt;alert(1)&lt;/script&gt;</span><span class=\"line\"></span>"
              + "<span class=\"line\">  indented &amp; &quot;quoted&quot;</span></code></pre>",
              "source view escapes every line, keeps blank lines, drops the final newline")
        check(MarkdownRenderer.sourceHTML("").contains("<span class=\"line\"></span>"), "empty file shows one empty line")
        check(MarkdownRenderer.sourceHTML("no newline").hasSuffix("<span class=\"line\">no newline</span></code></pre>"),
              "last line without newline is kept")
    }

    // MARK: Safety properties

    static let allowedTags: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "li", "pre", "code", "blockquote", "hr",
        "div", "table", "thead", "tbody", "tr", "th", "td", "a", "span", "img", "br", "em", "strong", "del",
        "b", "i", "u", "s", "ins", "mark", "small", "sub", "sup", "kbd",
    ]
    static let allowedAttributes: Set<String> = ["href", "title", "class", "id", "src", "alt", "start", "loading"]

    static func assertSafe(_ html: String, _ name: String) {
        let tagPattern = /<(\/?)([a-zA-Z][a-zA-Z0-9]*)([^<>]*)>/
        let attributePattern = /\s([a-zA-Z-]+)="([^"<>]*)"/
        var problems: [String] = []
        var tagCount = 0
        for match in html.matches(of: tagPattern) {
            tagCount += 1
            let tag = match.2.lowercased()
            if !allowedTags.contains(tag) { problems.append("tag <\(tag)>") }
            var rest = String(match.3)
            for attribute in rest.matches(of: attributePattern) {
                let attributeName = attribute.1.lowercased()
                let value = String(attribute.2)
                if !allowedAttributes.contains(attributeName) { problems.append("attribute \(attributeName)") }
                if attributeName == "href", !(value.hasPrefix("#") || value.hasPrefix("mdrd-open:")) {
                    problems.append("href \(value.prefix(60))")
                }
                if attributeName == "src", !(value.hasPrefix("data:image/") || value.hasPrefix("mdrd-image:")) {
                    problems.append("src \(value.prefix(60))")
                }
                if attributeName == "loading", value != "lazy" { problems.append("loading \(value)") }
            }
            rest = rest.replacing(attributePattern, with: "")
            for word in rest.split(whereSeparator: \.isWhitespace) {
                problems.append("unexpected markup in <\(tag)>: \(word.prefix(40))")
            }
        }
        let rawAngles = html.filter { $0 == "<" }.count
        if rawAngles != tagCount { problems.append("\(rawAngles - tagCount) unmatched '<'") }
        check(problems.isEmpty, "\(name): output contains only allow-listed markup" + (problems.isEmpty ? "" : " — \(problems.prefix(8))"))
    }

    // MARK: Helpers

    static func directoryURL(_ document: URL) -> URL { document.deletingLastPathComponent() }

    static func render(_ markdown: String, at url: URL? = nil) -> String {
        MarkdownRenderer.render(markdown, documentURL: url)?.bodyHTML ?? "<cancelled>"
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
