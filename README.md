# Markdown Reader

A small, read-only Markdown viewer for macOS, built only from system
frameworks (SwiftUI, AppKit, Foundation). No dependencies, no web engine, no
network access.

- GitHub-flavored Markdown: tables, task lists, strikethrough, fenced code,
  images.
- Outline sidebar built from the headings (click to jump).
- **Aa** button with Safari Reader's choices: text size, background (Automatic,
  White, Sepia, Gray, Night) and font (Safari Reader's fonts that are installed,
  plus New York). Settings apply to every window and are remembered.
- Markdown source view with line numbers (⌘U or the toolbar switch); each view
  keeps its own scroll position.
- Live reload when the file changes on disk (including editors' atomic saves).
- Find (⌘F), zoom (⌘+ / ⌘= / ⌘− / ⌘0) and print or save as PDF (⌘P).
- **PDF from the terminal**: `MarkdownReader --pdf notes.md` writes an A4
  `notes.pdf`, with images, tables and task lists (see below).
- **Quick Look preview** (space bar in Finder, column view, Spotlight): the same
  renderer in a sandboxed extension with no network access.
- **Sublime Text plugin**: preview the file you are editing (⌘⇧M), or
  right-click Markdown files in the sidebar.

## Build and install

Requires macOS 26.4+ and Xcode (for `swiftc`). The Command Line Tools alone can
run the tests but not build the app, as they lack SwiftUI's macros.

```sh
git clone https://github.com/jacoduplessis/mdrd.git
cd mdrd
./build.sh            # build build/Markdown Reader.app
./build.sh test       # renderer/security, headless reader, printing/PDF, Quick Look
                      # and Sublime Text plugin tests
./build.sh install    # test, build, install to ~/Applications, make default for .md,
                      # register the Quick Look preview, install the Sublime Text plugin
./build.sh sublime    # install only the Sublime Text plugin
```

The first `install` asks macOS to make the app the default for Markdown files;
macOS shows a prompt to confirm it. Later installs skip this if it is already
the default. To do it by hand: select a `.md` file in Finder, press ⌘I, choose
Markdown Reader under "Open with", then "Change All…".

The Quick Look preview is registered by `install` and can be switched off in
System Settings ▸ General ▸ Login Items & Extensions ▸ Quick Look.

**On a Mac without Xcode** (same macOS, Apple silicon), copy the built app
instead of building it:

```sh
# On the Mac that built it:
ditto -c -k --keepParent "build/Markdown Reader.app" MarkdownReader.zip
# On the other Mac, once the zip is there:
ditto -x -k MarkdownReader.zip ~/Applications
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/"Markdown Reader.app"
pluginkit -a ~/Applications/"Markdown Reader.app"/Contents/PlugIns/MarkdownQuickLook.appex
```

Then make it the default for Markdown files in Finder as above. Copy the zip
with `scp`, `rsync` or similar: a file received through a browser, AirDrop or
Mail is quarantined, and macOS then blocks the ad hoc signed app until you allow
it in System Settings ▸ Privacy & Security.

## PDF from the terminal

The app's executable converts a file to an A4 PDF without opening a window:

```sh
"$HOME/Applications/Markdown Reader.app/Contents/MacOS/MarkdownReader" --pdf notes.md [out.pdf]
# wrote notes.pdf  (3 pages, 143886 bytes)
```

The output defaults to the input path with a `.pdf` extension. Exit codes: 0
done, 1 read or write error, 2 bad arguments. It uses the same renderer and
limits as the app. Pages break between lines (also inside code blocks and
tables), headings are never left alone at the bottom of a page, and only web
and mail links stay clickable in the PDF. For a shorter command, put a
wrapper on your `PATH` (a script rather than a shell alias, so that scripts
can use it too):

```sh
cat > ~/.local/bin/md2pdf <<'EOF'
#!/bin/sh
exec "$HOME/Applications/Markdown Reader.app/Contents/MacOS/MarkdownReader" --pdf "$@"
EOF
chmod +x ~/.local/bin/md2pdf
md2pdf notes.md
```

## Sublime Text

`install` also installs a small Sublime Text plugin (when Sublime Text is
present) that opens Markdown files in the reader:

- In a Markdown file: ⌘⇧M, the Command Palette ("Markdown Reader: Open
  Preview") or the context menu.
- In the sidebar: right-click one or more Markdown files, "Open in Markdown
  Reader".

The preview is the app's own window, so it updates whenever you save (unsaved
changes show after the next save) and keeps your place. Put the two windows
side by side. "Preferences: Markdown Reader Settings" has `app_path` (if the
app is installed elsewhere) and `keep_focus` (open the preview behind Sublime
Text). The plugin only asks macOS to open the file in the app; it never reads
or sends its contents.

## How it works

```
.md ──▶ NSAttributedString(markdown:)  Foundation's parser (cmark-gfm)
    ──▶ AttributedRenderer             walks the block structure, builds styled text
    ──▶ NSTextView                     native text layout (TextKit 1: tables, boxed blocks)

images ──▶ ImagePolicy ──▶ QLThumbnailGenerator   decoded by macOS's sandboxed
                                                  thumbnail extension, not by the app
```

The app, printing and the Quick Look preview share the renderer. The preview
runs it in "preview" mode (nothing clickable, no images); printing in "print"
mode (images; only web and mail links stay links).

The document view lays out only what is on screen, so long documents open,
jump and resize quickly. Your place is kept by character rather than by pixel
offset, so it survives live reloads, zoom and font changes, and images loading
above it.

Images show at their natural size (an SVG at the size it declares), scaled down
to fit the line they are on, so they follow the window width, list indents and
table cells. Each distinct image is decoded once per document and cached across
reloads.

| File | Role |
|---|---|
| `Sources/App.swift` | Entry point (windows, or `--pdf`), `DocumentGroup(viewing:)`, menu commands |
| `Sources/ReaderView.swift` | Window: outline sidebar, document view, toolbar |
| `Sources/AppearancePanel.swift` | The Aa popover |
| `Sources/ReaderModel.swift` | Rendering, live reload, settings, source view, printing, link routing |
| `Sources/DocumentTextView.swift` | The document view: link clicks, images, keeping your place, find bar, line numbers |
| `Sources/PrintDocument.swift` | Print copy for ⌘P and `--pdf`: White theme, images, pagination |
| `Sources/PDFCommand.swift` | `--pdf` in the terminal |
| `Sources/AttributedRenderer.swift` | Markdown → styled text, outline, anchors (shared with Quick Look) |
| `Sources/ContentPolicy.swift` | Which links and images are allowed (shared) |
| `Sources/ImageLoader.swift` | Images via the system thumbnail service |
| `Sources/Theme.swift` | Theme colours, fonts, centred text view (shared) |
| `Sources/Preferences.swift` | Zoom, theme and font settings (shared) |
| `Sources/DocumentText.swift` | Reading files: size limit, non-blocking, text decoding (shared) |
| `Sources/MarkdownFile.swift` | Read-only document type |
| `Sources/FileWatcher.swift` | Live reload (follows atomic saves) |
| `QuickLook/` | Quick Look extension: view controller, `Info.plist`, entitlements |
| `Sublime/` | Sublime Text plugin (installed as the package "Markdown Reader") |
| `Tools/` | Icon generator, default-app helper (used by `build.sh`) |
| `Tests/` | Renderer/security, headless reader (including printing and `--pdf`), Quick Look and Sublime Text plugin tests; fixtures (`hostile.md`, `showcase.md`) |

## Security model

Markdown files are treated as untrusted. A file must not be able to run code,
contact the network, read your files or open other apps.

- **Nothing is interpreted.** The document becomes styled text; there is no web
  engine, so no HTML, CSS or JavaScript from a file can run. Raw HTML is shown
  as text, apart from a few attribute-less formatting tags (`<br>`, `<kbd>`,
  `<sub>`, `<sup>`, …), each checked on its own.
- **No network.** No code path makes requests. Remote images are never fetched;
  they show as a placeholder that links to the address.
- **Links act only when clicked**, and are checked again when clicked. The text
  carries no real URLs, only opaque `mdrd-open:` values that only the app's
  click handler decodes. `http(s)` and `mailto` open in your browser or mail app
  (hover to see the real address; link text that names a different site than
  the link goes to is underlined in red). Links to other Markdown files open in
  the reader. Links to any other local file only reveal it in Finder; nothing
  is launched. All other schemes (`javascript:`, `smb:`, `file://host`, custom
  app schemes, …) and paths with control characters (`x.txt%00.md`) are inert.
  Copying, dragging and "Copy Link" give the real web or mail address; other
  links copy as plain text.
- **Images come only from the document's folder** (or, for a document in a Git
  repository, from the repository), so a downloaded file cannot show pictures
  from elsewhere on your Mac or make macOS ask for access to your folders on
  its behalf.
- **Images are never decoded by the app.** A local image is used only if the
  real file (resolved with `realpath`, every check on exactly the path that is
  opened) is a regular file with an image extension and under 25 MB; it is then
  handed to `QLThumbnailGenerator`, which decodes it in macOS's sandboxed
  thumbnail extension (no network entitlements) and returns a bitmap. A file
  that the service cannot decode as an image shows its alt text. Rendering
  itself never touches the file system.
- **Hostile input is bounded**: 4 MB file limit (worst-case input costs about
  300 MB of parser memory per MB), nesting depth limits, a layout budget for
  tables (a tiny file can declare a 1000 × 1000 table; over-budget tables are
  shown as plain rows), at most 500 images and 1 GB of decoded image memory per
  document, 4 images loading at a time, one render at a time, renders cancelled
  when superseded or when the window closes.

The app is not App Sandboxed (so images next to a document, or elsewhere in its
repository, just work); it is signed ad hoc with the hardened runtime.
Foundation's Markdown parser runs in the app process, one document at a time.

**Quick Look preview.** A preview renders as soon as a file is selected in
Finder, so it is locked down further: it runs in its own **App Sandbox**
process with read access only to the file being previewed and **no network
entitlement**; nothing in it is clickable and no image is loaded. About 26 MB.

## Known limits

- Footnotes are not rendered (Foundation's parser does not support them);
  raw HTML blocks are shown as text by design.
- Wide tables and long code lines wrap rather than scroll sideways. Tables with
  more than 40 columns, or very large ones (rows × columns² over 100,000, or
  300,000 for a whole document), are shown as plain monospaced rows.
- Animated GIFs show their first frame. Images inside links (e.g. README
  badges) show as text links.
- `- \[x\] text` (escaped brackets) still shows a checkbox: Foundation gives
  no way to tell it from `- [x] text`.
- Two identical adjacent images (`![a](x.png)![b](x.png)`) merge into one.
- Images outside the document's folder (or its Git repository) show their alt
  text. So do images past 1 GB of decoded image memory in one document.
- The text's context menu offers only Copy, Copy Link and Select All.
- Only installed fonts are offered; Athelas, Iowan and Seravek appear once
  installed (they are optional macOS downloads, e.g. via Font Book).
- The Quick Look preview follows light/dark mode but not the Aa settings, and
  shows image placeholders instead of images.
