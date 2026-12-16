import SwiftUI
import WebKit

struct ReaderView: View {
    let document: MarkdownFile
    let fileURL: URL?

    // Created once, on appear: SwiftUI may re-create this view struct many
    // times, and a model per init would build a throwaway web view each time.
    @State private var model: ReaderModel?

    var body: some View {
        if let model {
            ReaderContent(model: model, document: document, fileURL: fileURL)
        } else {
            Color(nsColor: .textBackgroundColor)
                .onAppear { model = ReaderModel() }
        }
    }
}

private struct ReaderContent: View {
    let model: ReaderModel
    let document: MarkdownFile
    let fileURL: URL?

    @State private var isFinding = false
    @AppStorage(Preferences.zoomKey) private var zoom = Preferences.defaultZoom
    @AppStorage(Preferences.themeKey) private var theme = ReaderTheme.auto
    @AppStorage(Preferences.fontKey) private var font = ReaderFont.sanFrancisco

    private var style: ReaderStyle {
        ReaderStyle(zoom: Preferences.clampedZoom(zoom), theme: theme, font: font)
    }

    private var showsSource: Binding<Bool> {
        Binding(get: { model.mode == .source }, set: { model.setMode($0 ? .source : .rendered) })
    }

    var body: some View {
        NavigationSplitView {
            OutlineSidebar(items: model.outline, select: model.reveal)
                .navigationSplitViewColumnWidth(min: 160, ideal: 230, max: 400)
        } detail: {
            WebView(model.page)
                .webViewLinkPreviews(.disabled)
                .webViewBackForwardNavigationGestures(.disabled)
                .webViewContentBackground(.hidden)
                .findNavigator(isPresented: $isFinding)
                .background(theme.background)
        }
        .toolbar {
            ToolbarItem {
                Picker("View", selection: showsSource) {
                    Label("Rendered", systemImage: "doc.richtext").tag(false)
                    Label("Source", systemImage: "chevron.left.forwardslash.chevron.right").tag(true)
                }
                .pickerStyle(.segmented)
                .help("Show the rendered document or its Markdown source (⌘U)")
            }
            ToolbarItem {
                AppearanceButton()
            }
        }
        .focusedSceneValue(\.findNavigatorPresented, $isFinding)
        .focusedSceneValue(\.showsSource, showsSource)
        .onChange(of: document.text, initial: true) {
            model.show(document.text, fileURL: fileURL, style: style)
        }
        .onChange(of: fileURL) { model.documentMoved(to: fileURL) }
        .onChange(of: style) { model.setStyle(style) }
    }
}

struct OutlineSidebar: View {
    let items: [OutlineItem]
    let select: (OutlineItem) -> Void

    var body: some View {
        if items.isEmpty {
            ContentUnavailableView("No Headings", systemImage: "list.bullet.indent")
        } else {
            let topLevel = items.map(\.level).min() ?? 1
            List(items) { item in
                let depth = min(item.level - topLevel, 4)
                Button { select(item) } label: {
                    Text(item.title.isEmpty ? "Untitled" : item.title)
                        .lineLimit(2)
                        .fontWeight(depth == 0 ? .semibold : .regular)
                        .foregroundStyle(depth >= 2 ? .secondary : .primary)
                        .padding(.leading, CGFloat(depth) * 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.title)
            }
            .listStyle(.sidebar)
        }
    }
}
