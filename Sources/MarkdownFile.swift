import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Declared by macOS; also imported in Info.plist in case it is missing.
    static let markdown = UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
}

/// A read-only Markdown document.
struct MarkdownFile: FileDocument {
    static let readableContentTypes: [UTType] = [.markdown]
    static let writableContentTypes: [UTType] = []
    static let maxBytes = 4 << 20   // worst-case input costs ~300 MB of parser memory per MB

    let text: String

    init(configuration: ReadConfiguration) throws {
        let size = (configuration.file.fileAttributes[FileAttributeKey.size.rawValue] as? NSNumber)?.intValue ?? 0
        guard size <= Self.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        text = Self.decode(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        throw CocoaError(.fileWriteNoPermission)
    }

    /// Reads the document again for live reload, with the same limits as
    /// opening it. Only regular files are read, without blocking.
    nonisolated static func read(contentsOf url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard Int(info.st_size) <= maxBytes,
              let data = try handle.read(upToCount: maxBytes + 1), data.count <= maxBytes
        else { throw CocoaError(.fileReadTooLarge) }
        return decode(data)
    }

    /// UTF-8 (with or without BOM) or UTF-16 with BOM; anything else is read
    /// as Windows-1252 so that a stray byte never makes a file unreadable.
    nonisolated static func decode(_ data: Data) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) {
            return text
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(decoding: data, as: UTF8.self)
    }
}
