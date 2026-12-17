import AppKit

/// `MarkdownReader --pdf <input.md> [output.pdf]`: converts a Markdown file to
/// an A4 PDF without opening a window, with the same arguments, output and
/// exit codes as the old md2pdf tool (0 done, 1 read or write error, 2 bad
/// arguments). The output defaults to the input path with a .pdf extension.
///
/// Same renderer and limits as the app: images are decoded by the system's
/// sandboxed thumbnail service, nothing contacts the network, and only web
/// and mail links are kept as links in the PDF.
@MainActor
enum PDFCommand {
    static let flag = "--pdf"

    static func run(_ arguments: [String]) -> Never {
        guard (1...2).contains(arguments.count), arguments.allSatisfy({ !$0.hasPrefix("-") }) else {
            fail("usage: MarkdownReader \(flag) <input.md> [output.pdf]")
            exit(2)
        }
        let inputPath = arguments[0]
        let outputPath = arguments.count == 2 ? arguments[1] : (inputPath as NSString).deletingPathExtension + ".pdf"
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)   // no Dock icon, no menu bar
        Task {
            exit(await convert(inputPath, to: outputPath))
        }
        dispatchMain()
    }

    /// Converts one file and reports like md2pdf; returns the exit code.
    static func convert(_ inputPath: String, to outputPath: String) async -> Int32 {
        let input = URL(fileURLWithPath: inputPath).standardizedFileURL
        let output = URL(fileURLWithPath: outputPath).standardizedFileURL
        guard input.resolvingSymlinksInPath() != output.resolvingSymlinksInPath() else {
            fail("error: the output would overwrite the input: \(inputPath)")
            return 2
        }
        let markdown: String
        do {
            markdown = try DocumentText.read(contentsOf: input)
        } catch {
            let reason = (error as? CocoaError)?.code == .fileReadTooLarge
                ? "larger than the \(DocumentText.maxBytes >> 20) MB limit" : error.localizedDescription
            fail("error: cannot read \(inputPath): \(reason)")
            return 1
        }
        let info = PrintDocument.a4()
        do {
            guard let view = await PrintDocument.makeView(markdown, fileURL: input, font: .sanFrancisco, printInfo: info)
            else { throw CocoaError(.fileWriteUnknown) }
            let (data, pages) = try PrintDocument.pdf(of: view, printInfo: info)
            try data.write(to: output, options: .atomic)
            print("wrote \(outputPath)  (\(pages) page\(pages == 1 ? "" : "s"), \(data.count) bytes)")
            return 0
        } catch {
            fail("error: cannot write \(outputPath): \(error.localizedDescription)")
            return 1
        }
    }

    private static func fail(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
