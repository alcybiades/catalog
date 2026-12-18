/// The theme the user picked, as stored: one of the fixed themes, or System
/// or System Glass, which follow the system's light or dark appearance.
/// Everything that draws reads the concrete `ThemeKind` this resolves to;
/// only the preference itself keeps the choice.
///
/// Mirrored verbatim in `Sources/CatalogCore/Mirrored/ThemeChoice.swift`
/// (`make core-drift`), so the Mac and iOS resolve the same way.
public enum ThemeChoice: Hashable {
    /// Light in a light appearance, Dark in a dark one.
    case system
    /// Light Glass in a light appearance, Dark Glass in a dark one.
    case systemGlass
    case fixed(ThemeKind)

    /// The picker's order: the followers first, then the fixed themes.
    public static var allCases: [ThemeChoice] { [.system, .systemGlass] + ThemeKind.allCases.map(ThemeChoice.fixed) }

    public var title: String {
        switch self {
        case .system: return "System"
        case .systemGlass: return "System Glass"
        case .fixed(let kind): return kind.title
        }
    }

    /// The preference's stored value: "system", "system-glass", or the
    /// fixed theme's raw value ("darkGlass"), as before.
    public var storageValue: String {
        switch self {
        case .system: return "system"
        case .systemGlass: return "system-glass"
        case .fixed(let kind): return kind.rawValue
        }
    }

    /// Parses a stored value or a `--theme` argument, ignoring case and
    /// separators ("system-glass", "System Glass", "dark-glass"). iOS's
    /// earlier "automatic" was System Glass.
    public init?(storageValue: String) {
        switch storageValue.lowercased().filter(\.isLetter) {
        case "system": self = .system
        case "systemglass", "automatic": self = .systemGlass
        default:
            guard let kind = ThemeKind(rawValue: storageValue) ?? ThemeKind(argument: storageValue) else { return nil }
            self = .fixed(kind)
        }
    }

    /// Whether this choice changes with the system's appearance.
    public var followsSystem: Bool {
        if case .fixed = self { return false }
        return true
    }

    /// The concrete theme for a light (`dark == false`) or dark appearance.
    public func resolved(dark: Bool) -> ThemeKind {
        switch self {
        case .system: return dark ? .dark : .light
        case .systemGlass: return dark ? .darkGlass : .lightGlass
        case .fixed(let kind): return kind
        }
    }

    /// The two themes a follower switches between (light first), for a
    /// split preview; a fixed theme is both.
    public var pair: (light: ThemeKind, dark: ThemeKind) { (resolved(dark: false), resolved(dark: true)) }
}
