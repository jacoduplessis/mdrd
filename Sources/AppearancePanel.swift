import SwiftUI

/// The toolbar's "Aa" button and its popover, laid out like Safari Reader's:
/// text size, background, font. Settings apply to every window.
struct AppearanceButton: View {
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Label("Appearance", systemImage: "textformat.size")
        }
        .help("Text size, background and font")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            AppearancePanel()
        }
    }
}

struct AppearancePanel: View {
    @AppStorage(Preferences.zoomKey) private var zoom = Preferences.defaultZoom
    @AppStorage(Preferences.themeKey) private var theme = ReaderTheme.auto
    @AppStorage(Preferences.fontKey) private var font = ReaderFont.sanFrancisco

    private let fonts = ReaderFont.installed

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sizeControl
            HStack(spacing: 6) {
                ForEach(ReaderTheme.allCases) { option in
                    ThemeSwatch(theme: option, isSelected: option == theme) { theme = option }
                }
            }
            .frame(maxWidth: .infinity)
            Divider()
            VStack(spacing: 2) {
                ForEach(fonts) { option in
                    FontRow(font: option, isSelected: option == font) { font = option }
                }
            }
        }
        .padding(14)
        .frame(width: 250)
    }

    private var sizeControl: some View {
        HStack(spacing: 0) {
            Button { Preferences.stepZoom(by: -1) } label: {
                Text("A").font(.system(size: 13)).frame(maxWidth: .infinity, minHeight: 30)
            }
            .help("Smaller text (⌘−)")
            .disabled(zoom <= Preferences.zoomRange.lowerBound)
            Button { Preferences.resetZoom() } label: {
                Text("\(Int((zoom * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, height: 30)
            }
            .help("Actual size (⌘0)")
            Button { Preferences.stepZoom(by: +1) } label: {
                Text("A").font(.system(size: 21)).frame(maxWidth: .infinity, minHeight: 30)
            }
            .help("Larger text (⌘+)")
            .disabled(zoom >= Preferences.zoomRange.upperBound)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ThemeSwatch: View {
    let theme: ReaderTheme
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            ZStack {
                if theme == .auto {
                    // Half light, half dark.
                    Circle().fill(Color.white)
                    Circle().fill(Color(white: 0.12)).mask {
                        Rectangle().rotation(.degrees(45)).offset(x: 12, y: 12)
                    }
                } else {
                    Circle().fill(theme.background)
                }
                Circle().strokeBorder(.secondary.opacity(0.5), lineWidth: 0.5)
            }
            .frame(width: 28, height: 28)
            .padding(3)
            .overlay {
                if isSelected { Circle().strokeBorder(Color.accentColor, lineWidth: 2) }
            }
        }
        .buttonStyle(.plain)
        .help(theme.label)
        .accessibilityLabel(theme.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct FontRow: View {
    let font: ReaderFont
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Button(action: select) {
            HStack {
                Text(font.label).font(font.preview)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension ReaderTheme {
    /// The page background, also used behind the web view so overscroll and
    /// loading match the theme.
    var background: Color {
        switch self {
        case .auto: Color(nsColor: .textBackgroundColor)
        case .white: Color(red: 1, green: 1, blue: 1)
        case .sepia: Color(red: 248 / 255, green: 241 / 255, blue: 227 / 255)
        case .gray: Color(red: 74 / 255, green: 74 / 255, blue: 77 / 255)
        case .night: Color(red: 18 / 255, green: 18 / 255, blue: 18 / 255)
        }
    }
}

extension ReaderFont {
    var preview: Font {
        switch self {
        case .sanFrancisco: .system(size: 14)
        case .newYork: .system(size: 14, design: .serif)
        default: .custom(familyName ?? "", size: 14)
        }
    }
}
