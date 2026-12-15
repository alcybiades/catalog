import SwiftUI
import UIKit
import CatalogCore

extension Color {
    init(_ rgba: RGBA) {
        self.init(.sRGB, red: rgba.red, green: rgba.green, blue: rgba.blue, opacity: rgba.alpha)
    }
}

/// The user's theme choice: one of the Mac's themes, or Automatic, which
/// follows the system between Light Glass and Dark Glass.
enum ThemeChoice: Hashable, Codable, CaseIterable, Identifiable {
    case automatic
    case fixed(ThemeKind)

    static var allCases: [ThemeChoice] { [.automatic] + ThemeKind.allCases.map(ThemeChoice.fixed) }

    var id: String { storageValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .fixed(let kind): kind.title
        }
    }

    var storageValue: String {
        switch self {
        case .automatic: "automatic"
        case .fixed(let kind): kind.rawValue
        }
    }

    init(storageValue: String?) {
        if let value = storageValue, let kind = ThemeKind(rawValue: value) ?? ThemeKind(argument: value) {
            self = .fixed(kind)
        } else {
            self = .automatic
        }
    }

    func resolved(for scheme: ColorScheme) -> ThemeKind {
        switch self {
        case .automatic: scheme == .dark ? .darkGlass : .lightGlass
        case .fixed(let kind): kind
        }
    }
}

/// The current theme as SwiftUI values: colors from the Mac palette and the
/// Mac's typefaces, scaled with Dynamic Type.
struct AppTheme: Equatable {
    var kind: ThemeKind
    var palette: ThemePalette { kind.palette }

    var isGlass: Bool { kind.isGlass }
    var colorScheme: ColorScheme { palette.isDark ? .dark : .light }

    var foreground: Color { Color(palette.foreground) }
    var secondary: Color { Color(palette.secondary) }
    var dim: Color { Color(palette.dim) }
    var wash: Color { Color(palette.wash) }
    var background: Color { Color(palette.background) }
    var accent: Color { Color(palette.link ?? palette.send) }
    var heading: Color { Color(palette.heading ?? palette.foreground) }
    var bold: Color { Color(palette.bold ?? palette.foreground) }
    var italic: Color { Color(palette.italic ?? palette.foreground) }
    var inlineCode: Color { Color(palette.inlineCode ?? palette.code) }
    var code: Color { Color(palette.code) }
    var codeBlockBackground: Color { Color(palette.codeBlockBackground) }
    var codeBackground: Color { Color(palette.codeBackground) }
    var listMarker: Color { Color(palette.listMarker ?? palette.dim) }
    var quote: Color { Color(palette.quote ?? palette.secondary) }
    var bubble: Color { Color(palette.bubble) }
    var bubbleText: Color { Color(palette.bubbleText) }
    var send: Color { Color(palette.send) }
    var sendGlyph: Color { Color(palette.sendGlyph) }
    var danger: Color { Color(palette.danger) }
    /// Row and card fills: the theme's wash at low opacity.
    var fill: Color { Color(palette.wash.opacity(palette.isDark ? 0.07 : 0.045)) }
    var hairline: Color { Color(palette.wash.opacity(palette.isDark ? 0.17 : 0.15)) }
    var tableHeaderFill: Color { Color(palette.wash.opacity(palette.isDark ? 0.05 : 0.035)) }

    // MARK: Fonts

    /// Note and chat text: the Mac's body face (Hoefler Text), following Dynamic Type.
    func body(_ style: Font.TextStyle = .body, weight: Font.Weight = .regular) -> Font {
        Self.font(ThemeFonts.body, size: Self.bodySize(style), relativeTo: style).weight(weight)
    }

    /// Chrome: lists, titles, buttons (the Mac's Helvetica).
    func interface(_ style: Font.TextStyle = .body, weight: Font.Weight = .regular) -> Font {
        Self.font(ThemeFonts.interface, size: Self.interfaceSize(style), relativeTo: style).weight(weight)
    }

    func mono(_ style: Font.TextStyle = .callout) -> Font { .system(style, design: .monospaced) }

    static func font(_ family: String, size: CGFloat, relativeTo style: Font.TextStyle) -> Font {
        isAvailable(family) ? .custom(family, size: size, relativeTo: style) : .system(style)
    }

    static func isAvailable(_ family: String) -> Bool { !UIFont.fontNames(forFamilyName: family).isEmpty }

    /// Sizes at the default Dynamic Type setting. The reader's body is a
    /// little larger than the system's, as the Mac's 20 pt is on a desktop.
    static func bodySize(_ style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 34
        case .title: 28
        case .title2: 24
        case .title3: 21
        case .headline: 19
        case .body: 19
        case .callout: 17
        case .subheadline: 16
        case .footnote: 14
        case .caption, .caption2: 13
        default: 19
        }
    }

    static func interfaceSize(_ style: Font.TextStyle) -> CGFloat {
        switch style {
        case .largeTitle: 34
        case .title: 28
        case .title2: 22
        case .title3: 20
        case .headline: 17
        case .body: 17
        case .callout: 16
        case .subheadline: 15
        case .footnote: 13
        case .caption: 12
        case .caption2: 11
        default: 17
        }
    }

    /// Navigation bar titles in the interface face (Helvetica, scaled
    /// with Dynamic Type). Bars stay transparent so the theme shows through.
    static func applyNavigationBarFonts() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        if let bold = UIFont(name: "Helvetica-Bold", size: 34) {
            appearance.largeTitleTextAttributes = [.font: UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: bold)]
        }
        if let bold = UIFont(name: "Helvetica-Bold", size: 17) {
            appearance.titleTextAttributes = [.font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: bold)]
        }
        let proxy = UINavigationBar.appearance()
        proxy.standardAppearance = appearance
        proxy.scrollEdgeAppearance = appearance
        proxy.compactAppearance = appearance
    }
}

extension EnvironmentValues {
    @Entry var theme = AppTheme(kind: .plasma)
}
