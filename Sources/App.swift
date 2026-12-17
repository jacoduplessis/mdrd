import AppKit
import SwiftUI

/// Opens documents in windows, or with `--pdf` converts one to PDF in the
/// terminal (see PDFCommand) and exits.
@main
enum Main {
    @MainActor static func main() {
        let arguments = CommandLine.arguments.dropFirst()
        if arguments.first == PDFCommand.flag {
            PDFCommand.run(Array(arguments.dropFirst()))
        }
        MarkdownReaderApp.main()
    }
}

struct MarkdownReaderApp: App {
    init() {
        // The menu shows ⌘+, which AppKit only matches with Shift held. Most
        // people press ⌘= for it, so accept that too.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "="
            else { return event }
            Preferences.stepZoom(by: +1)
            return nil
        }
    }

    var body: some Scene {
        DocumentGroup(viewing: MarkdownFile.self) { file in
            ReaderView(document: file.document, fileURL: file.fileURL)
        }
        .defaultSize(width: 1040, height: 820)
        .commands {
            SidebarCommands()
            FindCommands()
            ViewCommands()
        }
    }
}

/// Actions on the frontmost document window, for the menus.
struct DocumentActions {
    let find: () -> Void
    let print: () -> Void
}

extension FocusedValues {
    @Entry var documentActions: DocumentActions?
    @Entry var showsSource: Binding<Bool>?
}

struct FindCommands: Commands {
    @FocusedValue(\.documentActions) private var actions

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("Find…") { actions?.find() }
                .keyboardShortcut("f")
                .disabled(actions == nil)
        }
        CommandGroup(replacing: .printItem) {
            Button("Print…") { actions?.print() }
                .keyboardShortcut("p")
                .disabled(actions == nil)
        }
    }
}

/// View menu: source toggle and zoom. Zoom is app-wide and remembered.
struct ViewCommands: Commands {
    @FocusedValue(\.showsSource) private var showsSource

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            Button(showsSource?.wrappedValue == true ? "Show Rendered Document" : "Show Markdown Source") {
                showsSource?.wrappedValue.toggle()
            }
            .keyboardShortcut("u")
            .disabled(showsSource == nil)
            Divider()
            Button("Actual Size") { Preferences.resetZoom() }
                .keyboardShortcut("0")
            Button("Zoom In") { Preferences.stepZoom(by: +1) }
                .keyboardShortcut("+")
            Button("Zoom Out") { Preferences.stepZoom(by: -1) }
                .keyboardShortcut("-")
            Divider()
        }
    }
}
