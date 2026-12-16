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

    let text: String

    init(configuration: ReadConfiguration) throws {
        let size = (configuration.file.fileAttributes[FileAttributeKey.size.rawValue] as? NSNumber)?.intValue ?? 0
        guard size <= DocumentText.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        guard data.count <= DocumentText.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        text = DocumentText.decode(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        throw CocoaError(.fileWriteNoPermission)
    }
}
