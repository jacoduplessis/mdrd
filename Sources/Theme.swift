import AppKit

/// Colours for one reading theme. "Automatic" and "White" use the system's
/// dynamic colours (White forces the light appearance); the others use fixed
/// palettes like Safari Reader's.
struct Palette {
    let text: NSColor
    let secondary: NSColor
    let link: NSColor
    let separator: NSColor
    /// Code blocks, table headers and key caps.
    let fill: NSColor
    /// Inline code: warm text on a matching warm chip.
    let codeText: NSColor
    let codeFill: NSColor
    let warning: NSColor
    let background: NSColor
    /// The appearance the document view should use (scroll bars, find bar,
    /// dynamic colours); nil follows the system.
    let appearanceName: NSAppearance.Name?

    init(_ theme: ReaderTheme) {
        switch theme {
        case .auto, .white:
            text = .textColor
            secondary = .secondaryLabelColor
            link = .linkColor
            separator = .separatorColor
            // Explicit colours: the system fills are meant for vibrant panels
            // and draw almost black under Quick Look's vibrant appearance.
            fill = theme == .auto ? Self.dynamic(dark: Self.white(0.07), light: Self.black(0.045)) : Self.black(0.045)
            codeText = theme == .auto ? Self.dynamic(dark: Self.rgb(0xF6B190), light: Self.rgb(0xA63D14)) : Self.rgb(0xA63D14)
            codeFill = theme == .auto ? Self.dynamic(dark: Self.rgb(0xF4A27A, alpha: 0.14), light: Self.rgb(0xE0602A, alpha: 0.10))
                : Self.rgb(0xE0602A, alpha: 0.10)
            warning = .systemRed
            background = theme == .auto ? .textBackgroundColor : .white
            appearanceName = theme == .auto ? nil : .aqua
        case .sepia:
            text = Self.rgb(0x4F321C)
            secondary = Self.rgb(0x7D6149)
            link = Self.rgb(0xA1501D)
            separator = Self.rgb(0xDCCDB2)
            fill = Self.rgb(0x785528, alpha: 0.10)
            codeText = Self.rgb(0x9C3F12)
            codeFill = Self.rgb(0xC8602A, alpha: 0.12)
            warning = Self.rgb(0xB3261E)
            background = Self.rgb(0xF8F1E3)
            appearanceName = .aqua
        case .gray:
            text = Self.rgb(0xD7D7D8)
            secondary = Self.rgb(0xA9A9AD)
            link = Self.rgb(0x93BBFF)
            separator = Self.rgb(0x66666B)
            fill = Self.rgb(0xFFFFFF, alpha: 0.08)
            codeText = Self.rgb(0xF8BC9C)
            codeFill = Self.rgb(0xF4A27A, alpha: 0.18)
            warning = Self.rgb(0xFF8A80)
            background = Self.rgb(0x4A4A4D)
            appearanceName = .darkAqua
        case .night:
            text = Self.rgb(0xB0B0B0)
            secondary = Self.rgb(0x7F7F7F)
            link = Self.rgb(0x6EA8FE)
            separator = Self.rgb(0x333333)
            fill = Self.rgb(0xFFFFFF, alpha: 0.06)
            codeText = Self.rgb(0xE09A78)
            codeFill = Self.rgb(0xF4A27A, alpha: 0.12)
            warning = Self.rgb(0xF85149)
            background = Self.rgb(0x121212)
            appearanceName = .darkAqua
        }
    }

    /// One colour for dark appearances (including Quick Look's vibrant
    /// dark) and another for light ones.
    private static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark]) {
            case .darkAqua?, .vibrantDark?: dark
            default: light
            }
        }
    }

    private static func white(_ alpha: CGFloat) -> NSColor { NSColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha) }
    private static func black(_ alpha: CGFloat) -> NSColor { NSColor(srgbRed: 0, green: 0, blue: 0, alpha: alpha) }

    private static func rgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

extension ReaderFont {
    /// The font at a size; headings ask for bold.
    func font(size: CGFloat, bold: Bool = false) -> NSFont {
        let base: NSFont
        switch self {
        case .sanFrancisco:
            return .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        case .newYork:
            let system = NSFont.systemFont(ofSize: size).fontDescriptor
            base = system.withDesign(.serif).flatMap { NSFont(descriptor: $0, size: size) } ?? .systemFont(ofSize: size)
        default:
            let descriptor = NSFontDescriptor(fontAttributes: [.family: familyName ?? ""])
            base = NSFont(descriptor: descriptor, size: size) ?? .systemFont(ofSize: size)
        }
        guard bold else { return base }
        let descriptor = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.bold))
        return NSFont(descriptor: descriptor, size: size) ?? base
    }
}

/// A text view that keeps lines a readable length: in wide windows the text
/// is centred with at most `maxTextWidth` per line. Shared by the reader and
/// the Quick Look preview.
class CenteredTextView: NSTextView {
    static let verticalMargin: CGFloat = 26

    /// nil uses the full width (the source view).
    var maxTextWidth: CGFloat? = 760 { didSet { updateInset() } }
    var margin: CGFloat = 28 { didSet { updateInset() } }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        // Set the vertical inset once, before joining a scroll view: changing it
        // afterwards makes the text view shift its own frame.
        if textContainerInset.height != Self.verticalMargin {
            textContainerInset = NSSize(width: margin, height: Self.verticalMargin)
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateInset()
    }

    /// Only the horizontal inset changes after creation.
    private func updateInset() {
        let side = maxTextWidth.map { max(margin, (bounds.width - $0) / 2) } ?? margin
        if textContainerInset.width != side {
            textContainerInset = NSSize(width: side, height: Self.verticalMargin)
        }
    }
}
