# Markdown Reader

A small, read-only Markdown viewer for macOS, built only from system
frameworks (SwiftUI, WebKit, Foundation). No dependencies, no network access.

- GitHub-flavored Markdown: tables, task lists, strikethrough, fenced code.
- Outline sidebar built from the headings (click to jump).
- **Aa** button with Safari Reader's choices: text size, background (Automatic,
  White, Sepia, Gray, Night) and font (Safari Reader's fonts that are installed,
  plus New York). Settings apply to every window and are remembered.
- Markdown source view with line numbers (⌘U or the toolbar switch); each view
  keeps its own scroll position.
- Live reload when the file changes on disk (including editors' atomic saves).
- Find (⌘F) and zoom (⌘+ / ⌘= / ⌘− / ⌘0).
- **Quick Look preview** (space bar in Finder, column view, Spotlight): a
  native, sandboxed preview with no web view and no network access.

## Build and install

Requires macOS 26.4+ and Xcode (for `swiftc`).

```sh
git clone https://github.com/jacoduplessis/mdrd.git
cd mdrd
./build.sh            # build build/Markdown Reader.app
./build.sh test       # renderer/security, headless WebKit and Quick Look tests
./build.sh install    # test, build, install to ~/Applications, make default for .md,
                      # register the Quick Look preview
```

The first `install` asks macOS to make the app the default for Markdown files;
macOS shows a prompt to confirm it. Later installs skip this if it is already
the default. To do it by hand: select a `.md` file in Finder, press ⌘I, choose
Markdown Reader under "Open with", then "Change All…".

The Quick Look preview is registered by `install` and can be switched off in
System Settings ▸ General ▸ Login Items & Extensions ▸ Quick Look.

## How it works

```
App:         .md ──▶ NSAttributedString(markdown:)  Foundation's parser (cmark-gfm)
                 ──▶ MarkdownRenderer               walks the block structure, writes escaped HTML
                 ──▶ WebPage / WebView              locked-down WebKit view

Quick Look:  .md ──▶ NSAttributedString(markdown:)  the same parser
                 ──▶ AttributedRenderer             walks the same structure, builds styled text
                 ──▶ NSTextView                     native text layout (TextKit 1)
```

| File | Role |
|---|---|
| `Sources/App.swift` | `DocumentGroup(viewing:)`, menu commands |
| `Sources/Preferences.swift` | Zoom, theme and font settings |
| `Sources/MarkdownFile.swift` | Read-only document type |
| `Sources/DocumentText.swift` | Reading files: size limit, non-blocking, text decoding (shared with Quick Look) |
| `Sources/ReaderView.swift` | Window: outline sidebar, web view, toolbar |
| `Sources/AppearancePanel.swift` | The Aa popover |
| `Sources/ReaderModel.swift` | Web view configuration, rendering, navigation guard, link routing |
| `Sources/MarkdownRenderer.swift` | Markdown → HTML, outline, source view, page template with CSP |
| `Sources/ContentPolicy.swift` | Which links and images are allowed (shared with Quick Look) |
| `Sources/LocalImageHandler.swift` | Serves `mdrd-image:` requests to the web view |
| `Sources/FileWatcher.swift` | Live reload (follows atomic saves) |
| `Resources/reader.css` | Stylesheet and themes |
| `QuickLook/` | Quick Look extension: native renderer, view controller, `Info.plist`, entitlements |
| `Tools/` | Icon generator, default-app helper (used by `build.sh`) |
| `Tests/` | Renderer/security, headless WebKit and Quick Look tests; fixtures (`hostile.md`, `showcase.md`) |

## Security model

Markdown files are treated as untrusted. A file must not be able to run code,
contact the network, read your files or open other apps.

- **No HTML from the document.** All text is escaped. Raw HTML is shown as
  source text, except a few attribute-less inline tags (`<br>`, `<kbd>`,
  `<sub>`, `<sup>`, …), each checked on its own.
- **No scripts.** JavaScript from page content is disabled and the Content
  Security Policy allows no scripts. The app's own small scripts (content swap,
  style, scroll, jump to heading) run in an isolated content world.
- **WebKit Lockdown Mode** is on for the web view (verified by the tests: e.g.
  WebAssembly is unavailable).
- **No network.** The page never contains a real URL. Links point at
  `mdrd-open:` and local images at `mdrd-image:`, private schemes only the app
  handles, so WebKit never navigates, preconnects or fetches by itself (the
  tests check this against a local listener). CSP:
  `default-src 'none'; img-src data: mdrd-image:`. Remote images are never
  fetched; they show as a placeholder that links to the address. Link previews
  are off and the web view uses a non-persistent data store.
- **Links act only when clicked**, and are re-checked when clicked. `http(s)`
  and `mailto` open in your browser or mail app (hover to see the real address).
  Links to other Markdown files open in the reader. Links to any other local
  file only reveal it in Finder; nothing is launched. All other schemes
  (`javascript:`, `smb:`, `file://host`, custom app schemes, …) are inert.
- **Local images** are served by the app's `mdrd-image:` handler only if they
  are regular files with a PNG, JPEG, GIF, WebP or SVG extension (checked again
  after resolving symlinks), under 25 MB, read without blocking. Rendering
  itself never touches the file system. Decoding happens in WebKit's sandboxed
  process.
- **Hostile input is bounded**: 4 MB file limit (worst-case input costs about
  300 MB of parser memory per MB), nesting depth limit, one render at a time
  per window, renders cancelled when superseded.

The app is not App Sandboxed (so images next to a document just work); it is
signed ad hoc with the hardened runtime. Foundation's Markdown parser runs in
the app process.

**Quick Look preview.** A preview renders as soon as a file is selected in
Finder, so it is locked down further than the app:

- It runs in its own **App Sandbox** process with read access only to the file
  being previewed and **no network entitlement**: it cannot open connections.
- It uses **no web engine**: the same parser output is laid out as native text.
  No helper processes are started (about 26 MB in total).
- **Nothing is clickable** (links are styled and show their destination as a
  tooltip; open the file in the app to follow them) and **no image is loaded**
  (placeholders only). Raw HTML is shown as text; the same few formatting tags
  are allowed. The same 4 MB limit applies.

## Known limits

- Footnotes are not rendered (Foundation's parser does not support them);
  raw HTML blocks are shown as text by design.
- Images inside links (e.g. README badges) show as text links.
- `- \[x\] text` (escaped brackets) still shows a checkbox: Foundation gives
  no way to tell it from `- [x] text`.
- Two identical adjacent images (`![a](x.png)![b](x.png)`) merge into one.
- Only installed fonts are offered; Athelas, Iowan and Seravek appear once
  installed (they are optional macOS downloads, e.g. via Font Book).
- The Quick Look preview follows light/dark mode but not the Aa settings, and
  shows image placeholders instead of images.
