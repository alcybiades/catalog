import Foundation

/// An sRGB color with alpha, independent of AppKit/UIKit/SwiftUI.
public struct RGBA: Equatable, Hashable, Sendable {
    public var red, green, blue, alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        (self.red, self.green, self.blue, self.alpha) = (red, green, blue, alpha)
    }

    public init(hex: UInt32, alpha: Double = 1) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, alpha: alpha)
    }

    public static let white = RGBA(hex: 0xFFFFFF)
    public static let black = RGBA(hex: 0x000000)

    public func opacity(_ alpha: Double) -> RGBA { RGBA(red: red, green: green, blue: blue, alpha: alpha) }

    public var hexString: String {
        String(format: "%02X%02X%02X", Int((red * 255).rounded()), Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }
}

/// The Mac's color themes, by the same names and values (ported from
/// `ThemeKind` and `Palette` in Sources/Catalog/Theme.swift, where colors
/// are NSColor). Plasma and the Glass themes tint a background blur; the
/// others are opaque.
public enum ThemeKind: String, CaseIterable, Codable, Sendable {
    case plasma, dark, darkGlass, light, lightGlass, paper

    public var title: String {
        switch self {
        case .darkGlass: "Dark Glass"
        case .lightGlass: "Light Glass"
        default: rawValue.capitalized
        }
    }

    /// Parses a `--theme` value, ignoring case and separators ("dark-glass").
    public init?(argument: String) {
        let name = argument.lowercased().filter(\.isLetter)
        guard let kind = Self.allCases.first(where: { $0.rawValue.lowercased() == name }) else { return nil }
        self = kind
    }

    public var palette: ThemePalette { ThemePalette.named(self) }
    /// Draws over a blurred wallpaper.
    public var isGlass: Bool { palette.blurRadius > 0 }
}

/// Every color one theme draws with (the Mac's `Palette`, minus the user's
/// per-color overrides, which iOS doesn't offer yet).
public struct ThemePalette: Equatable, Sendable {
    public var isDark: Bool
    public var background: RGBA
    /// The tint's opacity over the blur; opaque themes have no blur.
    public var backgroundOpacity: Double
    public var blurRadius: Double
    public var foreground: RGBA
    /// Subdued Markdown syntax.
    public var dim: RGBA
    /// Secondary chrome: captions, status, timestamps.
    public var secondary: RGBA
    /// Hover, selection, and field fills, always drawn at low opacity.
    public var wash: RGBA
    public var sidebarFill: RGBA
    public var code: RGBA
    public var cursor: RGBA
    public var selection: RGBA
    public var selectedText: RGBA
    public var sidebarSelection: RGBA
    public var codeBackground: RGBA
    public var codeBlockBackground: RGBA
    public var syntax: Syntax
    /// The user's turns in a chat.
    public var bubble: RGBA
    public var bubbleText: RGBA
    /// The send button and the arrow on it.
    public var send: RGBA
    public var sendGlyph: RGBA
    public var danger: RGBA
    public var diagramBase: RGBA

    public var bold: RGBA?
    public var heading: RGBA?
    public var italic: RGBA?
    public var inlineCode: RGBA?
    public var listMarker: RGBA?
    public var quote: RGBA?
    public var link: RGBA?

    public struct Syntax: Equatable, Sendable {
        public var keyword, string, comment, number, type, function: RGBA
        init(keyword: UInt32, string: UInt32, comment: UInt32, number: UInt32, type: UInt32, function: UInt32) {
            (self.keyword, self.string, self.comment) = (RGBA(hex: keyword), RGBA(hex: string), RGBA(hex: comment))
            (self.number, self.type, self.function) = (RGBA(hex: number), RGBA(hex: type), RGBA(hex: function))
        }
    }

    public static func named(_ kind: ThemeKind) -> ThemePalette {
        switch kind {
        case .plasma: plasma
        case .dark: dark
        case .darkGlass: darkGlass
        case .light: light
        case .lightGlass: lightGlass
        case .paper: paper
        }
    }

    /// "Neon Noir".
    public static let plasma = ThemePalette(
        isDark: true,
        background: RGBA(hex: 0x141414), backgroundOpacity: 0.60, blurRadius: 30,
        foreground: RGBA(hex: 0x63D0FF), dim: RGBA(hex: 0x526078),
        secondary: RGBA.white.opacity(0.5), wash: .white,
        sidebarFill: RGBA.black.opacity(0.10),
        code: RGBA(hex: 0x55E6A5), cursor: RGBA(hex: 0x727272),
        selection: RGBA(hex: 0x334A7D), selectedText: RGBA(hex: 0xF8FAFC),
        sidebarSelection: RGBA(hex: 0x7186A5, alpha: 0.28),
        codeBackground: RGBA(hex: 0x2E2E2E, alpha: 0.5),
        codeBlockBackground: RGBA(hex: 0x2E2E2E, alpha: 0.5),
        syntax: .init(keyword: 0xC39BFF, string: 0xFFB86C, comment: 0x6A7A96,
                      number: 0xFF8A7A, type: 0x63D0FF, function: 0xA4BEEF),
        bubble: RGBA.black.opacity(0.25), bubbleText: RGBA.white.opacity(0.92),
        send: .white, sendGlyph: RGBA(hex: 0x141414),
        danger: RGBA(hex: 0xFF8A7A), diagramBase: RGBA(hex: 0x1C1D22),
        bold: RGBA(hex: 0xFFFFFF), heading: RGBA(hex: 0xA4BEEF), italic: RGBA(hex: 0xD7E0FF),
        inlineCode: RGBA(hex: 0xFFB86C), listMarker: RGBA(hex: 0xFFD166),
        quote: RGBA(hex: 0xBF8EE8), link: RGBA(hex: 0x7DD3FC))

    /// Neutral graphite: soft off-white text and a restrained blue.
    public static let dark = ThemePalette(
        isDark: true,
        background: RGBA(hex: 0x212121), backgroundOpacity: 1, blurRadius: 0,
        foreground: RGBA(hex: 0xE3E3E3), dim: RGBA(hex: 0x6B6B6B),
        secondary: RGBA.white.opacity(0.5), wash: .white,
        sidebarFill: RGBA.black.opacity(0.28),
        code: RGBA(hex: 0xD4D4D4), cursor: RGBA(hex: 0xECECEC),
        selection: RGBA(hex: 0x3B4F6E), selectedText: RGBA(hex: 0xFFFFFF),
        sidebarSelection: RGBA.white.opacity(0.09),
        codeBackground: RGBA.white.opacity(0.09),
        codeBlockBackground: RGBA(hex: 0x171717),
        syntax: .init(keyword: 0x8FB3E8, string: 0xD9A77F, comment: 0x7A7A7A,
                      number: 0xC4A5DE, type: 0x86C8B8, function: 0xE3D7A3),
        bubble: RGBA.white.opacity(0.08), bubbleText: RGBA(hex: 0xECECEC),
        send: RGBA(hex: 0x3D7FE0), sendGlyph: .white,
        danger: RGBA(hex: 0xF28B82), diagramBase: RGBA(hex: 0x262626),
        bold: RGBA(hex: 0xFFFFFF), heading: RGBA(hex: 0xF4F4F4), italic: RGBA(hex: 0xD0D0D0),
        inlineCode: RGBA(hex: 0xE6B98C), listMarker: RGBA(hex: 0x9B9B9B),
        quote: RGBA(hex: 0xB4B4B4), link: RGBA(hex: 0x7CB2F2))

    /// Dark's colors over Plasma's translucent blur.
    public static let darkGlass: ThemePalette = {
        var palette = dark
        palette.backgroundOpacity = plasma.backgroundOpacity
        palette.blurRadius = plasma.blurRadius
        palette.codeBlockBackground = RGBA.black.opacity(0.2)
        return palette
    }()

    /// White surfaces, near-black text, gray secondary text.
    public static let light = ThemePalette(
        isDark: false,
        background: RGBA(hex: 0xFFFFFF), backgroundOpacity: 1, blurRadius: 0,
        foreground: RGBA(hex: 0x1F1F1F), dim: RGBA(hex: 0xA8A8A8),
        secondary: RGBA.black.opacity(0.5), wash: .black,
        sidebarFill: RGBA.black.opacity(0.025),
        code: RGBA(hex: 0x2B2B2B), cursor: RGBA(hex: 0x0D0D0D),
        selection: RGBA(hex: 0xC6DCF8), selectedText: RGBA(hex: 0x0D0D0D),
        sidebarSelection: RGBA.black.opacity(0.06),
        codeBackground: RGBA.black.opacity(0.06),
        codeBlockBackground: RGBA(hex: 0xF5F5F5),
        syntax: .init(keyword: 0xCF222E, string: 0x0A3069, comment: 0x6E7781,
                      number: 0x0550AE, type: 0x953800, function: 0x8250DF),
        bubble: RGBA.black.opacity(0.05), bubbleText: RGBA(hex: 0x0D0D0D),
        send: RGBA(hex: 0x1F62D0), sendGlyph: .white,
        danger: RGBA(hex: 0xC5221F), diagramBase: RGBA(hex: 0xFFFFFF),
        bold: RGBA(hex: 0x000000), heading: RGBA(hex: 0x0D0D0D), italic: RGBA(hex: 0x3A3A3A),
        inlineCode: RGBA(hex: 0xB0412E), listMarker: RGBA(hex: 0x8F8F8F),
        quote: RGBA(hex: 0x5D5D5D), link: RGBA(hex: 0x1F62D0))

    /// Light's colors over Plasma's blur, tinted denser to stay legible.
    public static let lightGlass: ThemePalette = {
        var palette = light
        palette.backgroundOpacity = 0.72
        palette.blurRadius = plasma.blurRadius
        palette.codeBlockBackground = RGBA.black.opacity(0.04)
        return palette
    }()

    /// Cream paper, near-black ink, and muted earthy accents.
    public static let paper = ThemePalette(
        isDark: false,
        background: RGBA(hex: 0xF6EFDF), backgroundOpacity: 1, blurRadius: 0,
        foreground: RGBA(hex: 0x1F1F1F), dim: RGBA(hex: 0xB3A48C),
        secondary: RGBA.black.opacity(0.55), wash: .black,
        sidebarFill: RGBA(hex: 0x8A6A3A, alpha: 0.06),
        code: RGBA(hex: 0x5F6B2C), cursor: RGBA(hex: 0x1F1F1F),
        selection: RGBA(hex: 0xEADBB8), selectedText: RGBA(hex: 0x111111),
        sidebarSelection: RGBA(hex: 0x8A6A3A, alpha: 0.14),
        codeBackground: RGBA(hex: 0x8A6A3A, alpha: 0.10),
        codeBlockBackground: RGBA(hex: 0xEFE5D0),
        syntax: .init(keyword: 0x9A3B2E, string: 0x2F6F8F, comment: 0x9C8C70,
                      number: 0xB07D2B, type: 0x7F6A8A, function: 0x3F4A1C),
        bubble: RGBA(hex: 0x8A6A3A, alpha: 0.09), bubbleText: RGBA(hex: 0x1A1A1A),
        send: RGBA(hex: 0x1A1A1A), sendGlyph: RGBA(hex: 0xF6EFDF),
        danger: RGBA(hex: 0xB23A2E), diagramBase: RGBA(hex: 0xF6EFDF),
        bold: RGBA(hex: 0x000000), heading: RGBA(hex: 0x141414), italic: RGBA(hex: 0x3A3A3A),
        inlineCode: RGBA(hex: 0xA8473A), listMarker: RGBA(hex: 0xB07D2B),
        quote: RGBA(hex: 0x7F6A8A), link: RGBA(hex: 0x2F6F8F))
}

/// The Mac's typefaces. Both are system fonts on macOS (nothing is bundled);
/// iOS ships them too, so the app asks for them by family and falls back to
/// the system font where one is missing.
public enum ThemeFonts {
    /// Body text of notes and chat (the Mac's `Theme.defaultFontFamily`).
    public static let body = "Hoefler Text"
    /// App chrome: lists, titles, buttons (`Theme.defaultInterfaceFontFamily`).
    public static let interface = "Helvetica"
    /// The Mac's default note size, in points (`Theme.fontSize`); the iOS
    /// reader scales from the Dynamic Type body size instead.
    public static let macBodySize = 20.0
    public static let lineHeightMultiple = 1.16
}
