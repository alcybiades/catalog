import SwiftUI
import CatalogCore

/// An original, generic desktop-style wallpaper drawn in code (no image
/// asset): a mesh of soft color with a few broad ribbons across it, in a
/// dusk palette for dark themes and a morning one for light themes. The
/// Glass themes blur it and tint it like the Mac's window over a desktop.
struct Wallpaper: View {
    var dark: Bool

    var body: some View {
        ZStack {
            MeshGradient(width: 3, height: 3, points: [
                [0, 0], [0.55, 0], [1, 0],
                [0, 0.45], [0.42, 0.52], [1, 0.38],
                [0, 1], [0.6, 1], [1, 1],
            ], colors: dark ? Self.duskMesh : Self.morningMesh)
            Canvas { context, size in
                for (index, ribbon) in (dark ? Self.duskRibbons : Self.morningRibbons).enumerated() {
                    let path = Self.ribbon(in: size, phase: CGFloat(index))
                    context.fill(path, with: .linearGradient(Gradient(colors: ribbon),
                                                             startPoint: CGPoint(x: 0, y: size.height * 0.3),
                                                             endPoint: CGPoint(x: size.width, y: size.height * 0.8)))
                }
            }
        }
        .drawingGroup()
        .accessibilityHidden(true)
    }

    /// A broad wave from the left edge to the right, lower for each phase.
    static func ribbon(in size: CGSize, phase: CGFloat) -> Path {
        let w = size.width, h = size.height
        let top = h * (0.42 + phase * 0.13)
        let thickness = h * (0.16 - phase * 0.03)
        var path = Path()
        path.move(to: CGPoint(x: -w * 0.1, y: top + thickness * 0.4))
        path.addCurve(to: CGPoint(x: w * 1.1, y: top - h * 0.08 * (phase + 1)),
                      control1: CGPoint(x: w * 0.3, y: top - h * 0.22),
                      control2: CGPoint(x: w * 0.65, y: top + h * 0.12))
        path.addLine(to: CGPoint(x: w * 1.1, y: top - h * 0.08 * (phase + 1) + thickness))
        path.addCurve(to: CGPoint(x: -w * 0.1, y: top + thickness * 1.4),
                      control1: CGPoint(x: w * 0.65, y: top + h * 0.12 + thickness),
                      control2: CGPoint(x: w * 0.3, y: top - h * 0.22 + thickness * 1.2))
        path.closeSubpath()
        return path
    }

    static let duskMesh: [Color] = [
        Color(RGBA(hex: 0x0E1B3D)), Color(RGBA(hex: 0x23215A)), Color(RGBA(hex: 0x3A1F4F)),
        Color(RGBA(hex: 0x0F3A5C)), Color(RGBA(hex: 0x2B3F86)), Color(RGBA(hex: 0x7A2E63)),
        Color(RGBA(hex: 0x071A2B)), Color(RGBA(hex: 0x1D5A72)), Color(RGBA(hex: 0xC2577A)),
    ]
    static let duskRibbons: [[Color]] = [
        [Color(RGBA(hex: 0x3FA7C9, alpha: 0.55)), Color(RGBA(hex: 0x7C5CE0, alpha: 0.45))],
        [Color(RGBA(hex: 0xF08A6C, alpha: 0.45)), Color(RGBA(hex: 0xC34E8E, alpha: 0.5))],
        [Color(RGBA(hex: 0x1E6F8C, alpha: 0.6)), Color(RGBA(hex: 0x22305E, alpha: 0.5))],
    ]
    static let morningMesh: [Color] = [
        Color(RGBA(hex: 0xBFD8F5)), Color(RGBA(hex: 0xD9D4F7)), Color(RGBA(hex: 0xF6D9E4)),
        Color(RGBA(hex: 0x9FC9EE)), Color(RGBA(hex: 0xC8E2F2)), Color(RGBA(hex: 0xF9E2C8)),
        Color(RGBA(hex: 0x7FB3D9)), Color(RGBA(hex: 0xA8D5D0)), Color(RGBA(hex: 0xF6C9A8)),
    ]
    static let morningRibbons: [[Color]] = [
        [Color(RGBA(hex: 0xFFFFFF, alpha: 0.55)), Color(RGBA(hex: 0xB9C8FF, alpha: 0.45))],
        [Color(RGBA(hex: 0xFFB08A, alpha: 0.45)), Color(RGBA(hex: 0xF7A1C4, alpha: 0.45))],
        [Color(RGBA(hex: 0x6FB6D9, alpha: 0.5)), Color(RGBA(hex: 0x8C9DEB, alpha: 0.45))],
    ]
}

/// What sits behind every screen: the theme's opaque color, or for Glass
/// themes the wallpaper under a Gaussian blur and the theme's tint.
struct ThemedBackground: View {
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            if theme.isGlass {
                Wallpaper(dark: theme.palette.isDark)
                    .blur(radius: theme.palette.blurRadius, opaque: true)
                theme.background.opacity(theme.palette.backgroundOpacity)
            } else {
                theme.background
            }
        }
        .ignoresSafeArea()
    }
}
