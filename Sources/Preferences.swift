import CoreText
import Foundation

/// App-wide reading settings, remembered between launches. Views read them with
/// @AppStorage, so every open window updates when one changes.
enum Preferences {
    static let zoomKey = "zoom"
    static let themeKey = "theme"
    static let fontKey = "font"

    static let defaultZoom = 1.0
    static let zoomRange = 0.5...3.0
    static let zoomStep = 0.1

    static func clampedZoom(_ value: Double) -> Double {
        min(max(value, zoomRange.lowerBound), zoomRange.upperBound)
    }

    static func stepZoom(by steps: Double) {
        let current = UserDefaults.standard.object(forKey: zoomKey) as? Double ?? defaultZoom
        let next = ((clampedZoom(current) + steps * zoomStep) * 100).rounded() / 100
        UserDefaults.standard.set(clampedZoom(next), forKey: zoomKey)
    }

    static func resetZoom() {
        UserDefaults.standard.set(defaultZoom, forKey: zoomKey)
    }
}

/// Page background, as in Safari Reader. `auto` follows light/dark mode.
enum ReaderTheme: String, CaseIterable, Identifiable, Sendable {
    case auto, white, sepia, gray, night

    var id: Self { self }

    var label: String {
        switch self {
        case .auto: "Automatic"
        case .white: "White"
        case .sepia: "Sepia"
        case .gray: "Gray"
        case .night: "Night"
        }
    }
}

/// Safari Reader's fonts (plus New York). Only installed ones are offered.
enum ReaderFont: String, CaseIterable, Identifiable, Sendable {
    case athelas, charter, georgia, iowan, newYork, palatino, sanFrancisco, seravek, timesNewRoman

    var id: Self { self }

    var label: String {
        switch self {
        case .athelas: "Athelas"
        case .charter: "Charter"
        case .georgia: "Georgia"
        case .iowan: "Iowan"
        case .newYork: "New York"
        case .palatino: "Palatino"
        case .sanFrancisco: "San Francisco"
        case .seravek: "Seravek"
        case .timesNewRoman: "Times New Roman"
        }
    }

    /// The installed family name; nil for the system fonts, which are always present.
    var familyName: String? {
        switch self {
        case .athelas: "Athelas"
        case .charter: "Charter"
        case .georgia: "Georgia"
        case .iowan: "Iowan Old Style"
        case .palatino: "Palatino"
        case .seravek: "Seravek"
        case .timesNewRoman: "Times New Roman"
        case .newYork, .sanFrancisco: nil
        }
    }

    /// CSS `font-family` value. Built only from the constants above, never
    /// from document content.
    var cssFamily: String {
        switch self {
        case .sanFrancisco: "-apple-system, BlinkMacSystemFont, sans-serif"
        case .newYork: "ui-serif, serif"
        case .seravek: "\"Seravek\", sans-serif"
        default: "\"\(familyName ?? "")\", serif"
        }
    }

    /// The fonts that can actually be shown on this Mac.
    static var installed: [ReaderFont] {
        let families = Set(CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? [])
        return allCases.filter { $0.familyName.map(families.contains) ?? true }
    }
}

/// Everything about how a page looks, applied to every window.
struct ReaderStyle: Equatable, Sendable {
    var zoom = Preferences.defaultZoom
    var theme = ReaderTheme.auto
    var font = ReaderFont.sanFrancisco
}
