import Foundation

// Every decision about which links and images a document may use lives in this
// file. Markdown files are untrusted input: a link must never run code or reach
// an unexpected app, and an image must never cause a network request or read a
// file that is not a plain image.
//
// Rendered text never carries a real URL: a link's value is an opaque
// `mdrd-open:` URL that only the app's click handler decodes and re-checks.
// Images are never decoded by the app; `ImageLoader` hands checked files to
// macOS's sandboxed thumbnail service.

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
    /// that have no absolute path, and for paths with control characters: an
    /// encoded NUL (`secret.txt%00.png`) would make the path that is checked
    /// differ from the one the system opens.
    static func absolutePath(of fileURL: URL) -> String? {
        let path = fileURL.path(percentEncoded: false)
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return nil }
        return path
    }

    private static func local(_ url: URL) -> LinkTarget? {
        guard let path = absolutePath(of: url) else { return nil }
        // Rebuild from the path alone (drops query, fragment and host) without
        // asking the file system whether it is a directory.
        let file = URL(filePath: path, directoryHint: .inferFromPath).standardized
        return markdownExtensions.contains(file.pathExtension.lowercased()) ? .markdown(file) : .localFile(file)
    }

    /// The opaque `.link` value the reader stores for a link: only the app's
    /// click handler decodes it (see `target(fromOpaqueLink:)`).
    static func opaqueLink(for target: URL) -> String {
        openScheme + ":" + (target.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
    }

    /// Recovers the original URL from an `opaqueLink` value, or nil.
    static func target(fromOpaqueLink url: URL) -> URL? {
        let raw = url.absoluteString
        guard url.scheme == openScheme,
              let decoded = raw.dropFirst(openScheme.count + 1).removingPercentEncoding
        else { return nil }
        return URL(string: decoded)
    }
}

/// How an image will be shown.
enum ImageReference: Hashable, Sendable {
    /// A local image file (not yet checked on disk; see `ImagePolicy.checkedFile`).
    case local(URL)
    /// An inline `data:` image from the document itself, already validated.
    case inline(String)
    /// A remote image. It is never fetched; a placeholder links to it instead.
    case remote(URL)
    /// Forbidden or unsupported. The string explains why (shown as a tooltip).
    case unavailable(String)
}

enum ImagePolicy {
    static let maxImageBytes = 25 << 20

    /// Image formats shown, by file extension (all decoded by macOS's
    /// sandboxed thumbnail service). Nothing else is used.
    static let extensions: Set<String> = [
        "png", "gif", "jpg", "jpeg", "webp", "svg", "heic", "heif", "tif", "tiff", "bmp",
    ]
    /// Inline `data:` image types and the file extension each is decoded as.
    static let dataTypes: [String: String] = [
        "image/png": "png", "image/gif": "gif", "image/jpeg": "jpg", "image/webp": "webp",
        "image/svg+xml": "svg", "image/heic": "heic", "image/tiff": "tiff", "image/bmp": "bmp",
    ]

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
        let file = URL(filePath: path, directoryHint: .notDirectory).standardized   // syntactic only
        guard extensions.contains(file.pathExtension.lowercased()) else {
            return .unavailable("Not a supported image file: \(file.lastPathComponent)")
        }
        return .local(file)
    }

    /// The folder a document's images must be in (resolved): the Git
    /// repository it belongs to, so that `../images/x.png` works from a docs
    /// folder, or else the document's own folder. A downloaded file cannot
    /// show pictures from elsewhere on the Mac, or make macOS ask for access
    /// to Documents or Desktop on its behalf.
    static func imageRoot(for documentURL: URL) -> String? {
        guard let resolved = realpath(documentURL.deletingLastPathComponent().path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        let folder = String(cString: resolved)
        var candidate = folder
        while candidate != "/", !candidate.isEmpty {
            var info = stat()
            if lstat(candidate + "/.git", &info) == 0 { return candidate }
            candidate = (candidate as NSString).deletingLastPathComponent
        }
        return folder
    }

    /// Checks a local image right before it is handed to the thumbnail
    /// service: the real file (after resolving symlinks) must be inside
    /// `root` (see `imageRoot`), have an image extension, be a regular file
    /// and not be too large. Never reads it.
    ///
    /// The path is resolved with `realpath` and every check runs on that exact
    /// C string, which also becomes the returned URL: what is checked is what
    /// is opened.
    static func checkedFile(_ url: URL, within root: String?) throws -> URL {
        guard let path = LinkPolicy.absolutePath(of: url),
              extensions.contains((path as NSString).pathExtension.lowercased())
        else { throw CocoaError(.fileReadUnsupportedScheme) }
        // "photo.png -> ~/.ssh/id_rsa" must not be used.
        guard let resolved = realpath(path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { free(resolved) }
        let resolvedPath = String(cString: resolved)
        guard let root, resolvedPath.hasPrefix(root == "/" ? "/" : root + "/") else { throw CocoaError(.fileReadNoPermission) }
        guard extensions.contains((resolvedPath as NSString).pathExtension.lowercased()) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        var info = stat()
        guard lstat(resolved, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        guard Int(info.st_size) <= maxImageBytes else { throw CocoaError(.fileReadTooLarge) }
        return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: false, relativeTo: nil)
    }

    /// Accepts only `data:<allowed image type>;base64,<base64>`.
    static func validatedDataURI(_ raw: String) -> String? {
        guard raw.utf8.count <= maxImageBytes / 3 * 4 + 64 else { return nil }
        let body = raw.dropFirst("data:".count)
        guard let comma = body.firstIndex(of: ",") else { return nil }
        let header = body[..<comma].lowercased()
        guard header.hasSuffix(";base64") else { return nil }
        let mime = String(header.dropLast(";base64".count))
        guard dataTypes[mime] != nil else { return nil }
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

    /// The bytes and file extension of a validated data URI (not decoded as an image).
    static func inlineData(_ dataURI: String) -> (data: Data, fileExtension: String)? {
        guard let comma = dataURI.firstIndex(of: ",") else { return nil }
        let mime = String(dataURI.dropFirst("data:".count)[..<comma].dropLast(";base64".count)).lowercased()
        guard let fileExtension = dataTypes[mime],
              let data = Data(base64Encoded: String(dataURI[dataURI.index(after: comma)...]))
        else { return nil }
        return (data, fileExtension)
    }
}
