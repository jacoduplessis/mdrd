// Makes an app the default for Markdown files (net.daringfireball.markdown).
// Usage: set-default </path/to/App.app>
//
// macOS asks the user to confirm this change. To avoid asking on every
// reinstall, nothing is requested when the app is already the default.

import AppKit
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: set-default </path/to/App.app>\n".utf8))
    exit(2)
}
let app = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
let markdown = UTType("net.daringfireball.markdown")!

func currentDefault() -> String? {
    NSWorkspace.shared.urlForApplication(toOpen: markdown)?.standardizedFileURL.path
}

if currentDefault() == app.path {
    print("Already the default app for Markdown files: \(app.path)")
    exit(0)
}

final class Outcome: @unchecked Sendable {
    var finished = false
    var error: (any Error)?
}
let outcome = Outcome()
print("Asking macOS to make \(app.lastPathComponent) the default for Markdown files.")
print("Confirm the prompt macOS shows to allow it…")
NSWorkspace.shared.setDefaultApplication(at: app, toOpen: markdown) { error in
    DispatchQueue.main.async {
        outcome.error = error
        outcome.finished = true
    }
}

// The answer arrives on the main run loop once the user has responded.
let deadline = Date().addingTimeInterval(300)
while !outcome.finished, Date() < deadline {
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
}

if let error = outcome.error {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
}
let now = currentDefault()
print("Default app for Markdown files: \(now ?? "none")")
if now != app.path {
    print("Not changed. You can also do it in Finder: select a .md file, press ⌘I, choose the app under \"Open with\", then \"Change All…\".")
    exit(1)
}
