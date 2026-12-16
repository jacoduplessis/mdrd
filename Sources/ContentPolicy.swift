import Foundation
import WebKit

// Every decision about which links and images a document may use lives in this
// file. Markdown files are untrusted input: a link must never run code or reach
// an unexpected app, and an image must never cause a network request or read a
// file that is not a plain image.
//
// The page never contains real file or web URLs. Links point at `mdrd-open:`
// and local images at `mdrd-image:`, two private schemes only this app
// handles. WebKit therefore never navigates to, preconnects to, or reads
// anything by itself; the app decides, using the functions below.

/// What a link in a document points to, and therefore what clicking it may do.
enum LinkTarget: Equatable, Sendable {
    /// A heading in the same document (`#some-heading`).
    case anchor(String)
    /// A web page or e-mail address, handed to the default browser / mail app.
    case external(URL)
    /// Another Markdown file, opened in this app.
    case markdown(URL)
    /// Any other local file or folder: revealed in Finder, never opened or run.
    case localFile(URL)
    /// Everything else (`javascript:`, `smb:`, custom app schemes, …): inert.
    case blocked(String)
}

enum LinkPolicy {
    /// Extensions this app is registered for (keep in sync with Info.plist).
    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"]
    static let openScheme = "mdrd-open"

    /// Classifies a link. Relative references are resolved against
    /// `documentDirectory`; with no directory they are blocked. Does not touch
    /// the file system.
    static func classify(_ url: URL, documentDirectory: URL?) -> LinkTarget {
        let raw = url.absoluteString
        if let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                guard let host = url.host(), !host.isEmpty else { return .blocked(raw) }
                return .external(url)
            case "mailto":
                return .external(url)
            case "file":
                guard isLocalHost(url) else { return .blocked(raw) }
                return local(url) ?? .blocked(raw)
            default:
                return .blocked(raw)
            }
        }
        if raw.hasPrefix("#") { return .anchor(String(raw.dropFirst())) }
        // "//host/path" would inherit a scheme from the base URL; refuse it.
        if raw.hasPrefix("//") { return .blocked(raw) }
        guard let directory = documentDirectory,
              let resolved = URL(string: raw, relativeTo: directory)?.absoluteURL,
              resolved.isFileURL
        else { return .blocked(raw) }
        return local(resolved) ?? .blocked(raw)
    }

    static func isLocalHost(_ fileURL: URL) -> Bool {
        let host = fileURL.host() ?? ""
        return host.isEmpty || host.lowercased() == "localhost"
    }

    /// The absolute path of a file URL, or nil for forms like `file:etc/hosts`
    /// that have no absolute path.
    static func absolutePath(of fileURL: URL) -> String? {
        let path = fileURL.path(percentEncoded: false)
        return path.hasPrefix("/") ? path : nil
    }

    private static func local(_ url: URL) -> LinkTarget? {
        guard let path = absolutePath(of: url) else { return nil }
        // Rebuild from the path alone (drops query, fragment and host) without
        // asking the file system whether it is a directory.
        let file = URL(filePath: path, directoryHint: .inferFromPath).standardized
        return markdownExtensions.contains(file.pathExtension.lowercased()) ? .markdown(file) : .localFile(file)
    }

    /// The `href` written into the page for a link that leaves the page.
    static func pageHref(for target: URL) -> String {
        openScheme + ":" + (target.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }

    /// Recovers the original URL from a clicked `pageHref`, or nil.
    static func target(fromPageHref url: URL) -> URL? {
        let raw = url.absoluteString
        guard url.scheme == openScheme,
              let decoded = raw.dropFirst(openScheme.count + 1).removingPercentEncoding
        else { return nil }
        return URL(string: decoded)
    }
}

/// How an image will be shown.
enum ImageReference: Equatable, Sendable {
    /// A local file, served to the page through `LocalImageHandler`.
    case local(URL)
    /// An inline `data:` image from the document itself, already validated.
    case inline(String)
    /// A remote image. It is never fetched; a placeholder links to it instead.
    case remote(URL)
    /// Forbidden or unsupported. The string explains why (shown as a tooltip).
    case unavailable(String)
}

enum ImagePolicy {
    static let scheme = "mdrd-image"
    static let maxImageBytes = 25 << 20

    /// Formats that WebKit decodes with Lockdown Mode on, by file extension.
    /// Nothing else is read.
    static let mimeTypes: [String: String] = [
        "png": "image/png", "gif": "image/gif", "jpg": "image/jpeg", "jpeg": "image/jpeg",
        "webp": "image/webp", "svg": "image/svg+xml",
    ]
    private static let allowedMIMETypes = Set(mimeTypes.values)

    /// Decides how an image reference is shown. Does not touch the file system.
    static func reference(for url: URL, documentDirectory: URL?) -> ImageReference {
        let raw = url.absoluteString
        let fileURL: URL
        switch url.scheme?.lowercased() {
        case "http", "https":
            return .remote(url)
        case "data":
            return validatedDataURI(raw).map(ImageReference.inline) ?? .unavailable("Unsupported inline image")
        case "file":
            guard LinkPolicy.isLocalHost(url) else { return .unavailable("Blocked image source") }
            fileURL = url
        case nil:
            guard !raw.hasPrefix("//"), let directory = documentDirectory,
                  let resolved = URL(string: raw, relativeTo: directory)?.absoluteURL, resolved.isFileURL
            else { return .unavailable("Blocked image source") }
            fileURL = resolved
        default:
            return .unavailable("Blocked image source")
        }
        guard let path = LinkPolicy.absolutePath(of: fileURL) else { return .unavailable("Blocked image source") }
        let name = (path as NSString).lastPathComponent
        guard mimeTypes[(path as NSString).pathExtension.lowercased()] != nil else {
            return .unavailable("Not a supported image file: \(name)")
        }
        var components = URLComponents()
        components.scheme = scheme
        // Purely syntactic clean-up of "." and ".." (no file system access).
        components.path = URL(filePath: path, directoryHint: .notDirectory).standardized.path(percentEncoded: false)
        guard let pageURL = components.url else { return .unavailable("Blocked image source") }
        return .local(pageURL)
    }

    /// Reads an image for the page. Called when WebKit requests an
    /// `mdrd-image:` URL; re-checks everything, since this is the gate.
    static func load(_ url: URL) throws -> (data: Data, mimeType: String) {
        guard url.scheme == scheme else { throw CocoaError(.fileReadUnsupportedScheme) }
        let path = url.path(percentEncoded: false)
        guard path.hasPrefix("/"), mimeTypes[(path as NSString).pathExtension.lowercased()] != nil else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        // Resolve symlinks so the extension check applies to the real file:
        // "photo.png -> ~/.ssh/id_rsa" must not be read.
        let resolved = (path as NSString).resolvingSymlinksInPath
        guard let mime = mimeTypes[(resolved as NSString).pathExtension.lowercased()] else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        // Open without following symlinks and without blocking (a FIFO named
        // "x.png" would otherwise hang), then check what was actually opened.
        let fd = open(resolved, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        guard Int(info.st_size) <= maxImageBytes,
              let data = try handle.read(upToCount: maxImageBytes + 1), data.count <= maxImageBytes
        else { throw CocoaError(.fileReadTooLarge) }
        return (data, mime)
    }

    /// Accepts only `data:<allowed image type>;base64,<base64>`. The result
    /// contains only characters that are safe inside an HTML attribute.
    static func validatedDataURI(_ raw: String) -> String? {
        guard raw.utf8.count <= maxImageBytes / 3 * 4 + 64 else { return nil }
        let body = raw.dropFirst("data:".count)
        guard let comma = body.firstIndex(of: ",") else { return nil }
        let header = body[..<comma].lowercased()
        guard header.hasSuffix(";base64") else { return nil }
        let mime = String(header.dropLast(";base64".count))
        guard allowedMIMETypes.contains(mime) else { return nil }
        let payload = body[body.index(after: comma)...]
        let isBase64 = payload.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "/"), UInt8(ascii: "="):
                return true
            default:
                return false
            }
        }
        return isBase64 ? "data:\(mime);base64,\(payload)" : nil
    }
}

/// Serves `mdrd-image:` requests from the page, off the main thread.
struct LocalImageHandler: URLSchemeHandler {
    func reply(for request: URLRequest) -> AsyncThrowingStream<URLSchemeTaskResult, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .utility) {
                do {
                    guard let url = request.url else { throw CocoaError(.fileReadInvalidFileName) }
                    let image = try ImagePolicy.load(url)
                    continuation.yield(.response(URLResponse(
                        url: url, mimeType: image.mimeType, expectedContentLength: image.data.count,
                        textEncodingName: nil)))
                    continuation.yield(.data(image.data))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
