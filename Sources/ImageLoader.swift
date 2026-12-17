import AppKit
import CryptoKit
import QuickLookThumbnailing

/// A decoded image and the size it is shown at, in points.
struct LoadedImage: @unchecked Sendable {   // CGImage is immutable
    let image: CGImage
    let size: CGSize
    var bytes: Int { image.bytesPerRow * image.height }
}

/// Loads document images without decoding them in this process: each checked
/// file goes to macOS's thumbnail service, which decodes it in a separate,
/// sandboxed extension (no network, no file access beyond the image) and
/// returns a bitmap. Inline `data:` images are written to a private temporary
/// file first.
enum ImageLoader {
    /// Largest size requested, in points: as wide as a wide text column, and
    /// at most three times as tall. (At 2x the service gives up somewhere above
    /// 32 MB per bitmap; a failed request is retried at 1x.)
    static let maxWidth: CGFloat = 1000
    static let maxHeight: CGFloat = 3000
    /// Decoded pixels one document may hold; images past it show their alt text.
    static let maxDocumentBytes = 1 << 30

    // NSCache is thread-safe. Failures are cached too, so that a reload does
    // not ask the service again for an image it could not decode.
    nonisolated(unsafe) private static let cache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        cache.totalCostLimit = 256 << 20
        return cache
    }()

    /// The image, or nil if it is not allowed (local files must be inside
    /// `root`), not an image, or cannot be read.
    static func bitmap(for source: ImageReference, root: String?, scale: CGFloat) async -> LoadedImage? {
        switch source {
        case .local(let url):
            guard let file = try? ImagePolicy.checkedFile(url, within: root) else { return nil }
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let key = "\(file.path)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)|\(scale)"
            return await cached(key) {
                let intrinsic = file.pathExtension.lowercased() == "svg" ? svgSize(prefix(of: file)) : nil
                return await thumbnail(of: file, intrinsicSize: intrinsic, scale: scale)
            }
        case .inline(let dataURI):
            guard let (data, fileExtension) = ImagePolicy.inlineData(dataURI) else { return nil }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return await cached("data|\(digest)|\(scale)") {
                let directory = FileManager.default.temporaryDirectory.appending(path: "inline-images", directoryHint: .isDirectory)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appending(path: "\(UUID().uuidString).\(fileExtension)")
                guard (try? data.write(to: file, options: .atomic)) != nil else { return nil }
                defer { try? FileManager.default.removeItem(at: file) }
                let intrinsic = fileExtension == "svg" ? svgSize(data) : nil
                return await thumbnail(of: file, intrinsicSize: intrinsic, scale: scale)
            }
        case .remote, .unavailable:
            return nil
        }
    }

    private static func cached(_ key: String, load: () async -> LoadedImage?) async -> LoadedImage? {
        if let entry = cache.object(forKey: key as NSString) { return entry.image }
        let image = await load()
        if image != nil || !Task.isCancelled {   // a cancelled load is not a failure
            cache.setObject(CacheEntry(image), forKey: key as NSString, cost: image?.bytes ?? 64)
        }
        return image
    }

    /// Bitmaps are shown at their natural size (1 pixel = 1 point, like a
    /// browser); an SVG at the size it declares, or the column width if it
    /// declares none.
    private static func thumbnail(of file: URL, intrinsicSize: CGSize?, scale: CGFloat) async -> LoadedImage? {
        var box = CGSize(width: maxWidth, height: maxHeight)
        if let intrinsic = intrinsicSize {
            let fit = min(1, maxWidth / intrinsic.width, maxHeight / intrinsic.height)
            box = CGSize(width: max(intrinsic.width * fit, 1), height: max(intrinsic.height * fit, 1))
        }
        for attempt in scale > 1 ? [scale, 1] : [scale] {
            let request = QLThumbnailGenerator.Request(fileAt: file, size: box, scale: attempt,
                                                       representationTypes: .thumbnail)   // the image itself; never an icon
            guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
            else { continue }
            let pixels = CGSize(width: image.width, height: image.height)
            let size = intrinsicSize == nil ? pixels : CGSize(width: pixels.width / attempt, height: pixels.height / attempt)
            return LoadedImage(image: image, size: size)
        }
        return nil
    }

    /// The first 16 KB of a (checked, regular) file, without blocking.
    private static func prefix(of file: URL) -> Data {
        let fd = open(file.path(percentEncoded: false), O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return Data() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        return (try? handle.read(upToCount: 16 << 10)) ?? Data()
    }

    /// The size an SVG declares on its root element (width and height in px,
    /// or its viewBox), in points; nil if it declares none.
    static func svgSize(_ data: Data) -> CGSize? {
        let text = String(decoding: data.prefix(16 << 10), as: UTF8.self)
        guard let open = text.range(of: "<svg"), let close = text[open.upperBound...].firstIndex(of: ">") else { return nil }
        let tag = text[open.upperBound..<close]
        func attribute(_ name: String) -> String? {
            guard let regex = try? Regex("(?:^|\\s)\(name)\\s*=\\s*[\"']([^\"']*)[\"']"),
                  let match = tag.firstMatch(of: regex), let value = match.output[1].substring
            else { return nil }
            return String(value)
        }
        func length(_ value: String?) -> CGFloat? {
            guard var value = value?.trimmingCharacters(in: .whitespaces) else { return nil }
            if value.hasSuffix("px") { value.removeLast(2) }
            guard let number = Double(value), number.isFinite, number > 0 else { return nil }   // %, em, … are not sizes
            return CGFloat(number)
        }
        let width = length(attribute("width")), height = length(attribute("height"))
        let box = attribute("viewBox")?.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
        let boxSize = box.flatMap { $0.count == 4 && $0[2] > 0 && $0[3] > 0 && $0[2].isFinite && $0[3].isFinite
            ? CGSize(width: $0[2], height: $0[3]) : nil }
        switch (width, height) {
        case let (width?, height?): return CGSize(width: width, height: height)
        case let (width?, nil): return boxSize.map { CGSize(width: width, height: width * $0.height / $0.width) }
        case let (nil, height?): return boxSize.map { CGSize(width: height * $0.width / $0.height, height: height) }
        case (nil, nil): return boxSize
        }
    }

    /// Loads the images a few at a time, in document order, each distinct
    /// image once, handing each slot its result on the main actor (nil if it
    /// could not be loaded, or the document's image memory is used up). Stops
    /// early if the calling task is cancelled.
    @MainActor
    static func load(_ slots: [ImageSlot], root: String?, scale: CGFloat, budget: Int = maxDocumentBytes,
                     place: (ImageSlot, LoadedImage?) -> Void) async {
        var order: [ImageReference] = []
        var slotsBySource: [ImageReference: [ImageSlot]] = [:]
        for slot in slots {
            if slotsBySource[slot.source] == nil { order.append(slot.source) }
            slotsBySource[slot.source, default: []].append(slot)
        }
        var remaining = budget
        await withTaskGroup(of: (ImageReference, LoadedImage?).self) { group in
            var pending = order[...]
            for _ in 0..<min(4, pending.count) {
                let source = pending.removeFirst()
                group.addTask { (source, await bitmap(for: source, root: root, scale: scale)) }
            }
            for await (source, image) in group {
                guard !Task.isCancelled else { break }
                var shown = image
                if let image {
                    if image.bytes <= remaining { remaining -= image.bytes } else { shown = nil }
                }
                for slot in slotsBySource[source] ?? [] { place(slot, shown) }
                if let next = pending.popFirst() {
                    group.addTask { (next, await bitmap(for: next, root: root, scale: scale)) }
                }
            }
        }
    }

    /// The attachment for a loaded image (it scales down to fit the line it
    /// is on), or for a missing one: its alt text in `font` and `color`.
    @MainActor
    static func attachment(for loaded: LoadedImage?, alt: String, font: NSFont, color: NSColor) -> NSTextAttachment {
        if let loaded {
            return FittingImageAttachment(image: NSImage(cgImage: loaded.image, size: loaded.size), size: loaded.size)
        }
        let attachment = NSTextAttachment()
        let label = placeholder(alt: alt, font: font, color: color)
        attachment.image = label
        attachment.bounds = CGRect(x: 0, y: font.descender, width: label.size.width, height: label.size.height)
        return attachment
    }

    /// Shown in place of an image that could not be loaded.
    static func placeholder(alt: String, font: NSFont, color: NSColor) -> NSImage {
        let label = NSAttributedString(string: "🖼 " + (alt.isEmpty ? "image" : alt), attributes: [
            .font: font, .foregroundColor: color,
        ])
        let size = label.size()
        return NSImage(size: NSSize(width: ceil(size.width), height: ceil(size.height)), flipped: false) { rect in
            label.draw(in: rect)
            return true
        }
    }
}

/// An image shown at its natural size, scaled down to fit the line it is on:
/// it follows the window width, list indentation and table cells.
final class FittingImageAttachment: NSTextAttachment {
    let naturalSize: CGSize

    init(image: NSImage, size: CGSize) {
        naturalSize = size
        super.init(data: nil, ofType: nil)
        self.image = image
    }

    required init?(coder: NSCoder) { nil }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
                                   glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        let available = max(lineFrag.width - position.x - 2 * (textContainer?.lineFragmentPadding ?? 0), 16)
        let width = min(naturalSize.width, available)
        return CGRect(x: 0, y: 0, width: width, height: naturalSize.height * width / max(naturalSize.width, 1))
    }
}

private final class CacheEntry {
    let image: LoadedImage?
    init(_ image: LoadedImage?) { self.image = image }
}
