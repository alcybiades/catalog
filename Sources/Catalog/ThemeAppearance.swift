import AppKit
import SwiftUI

/// Keeps popovers, sheets and panels that take the theme's appearance on
/// the current theme while they're open, so a theme change (including
/// System or System Glass following the system) reaches them as it reaches
/// windows. Each is held weakly and forgotten once released.
@MainActor
enum ThemeAppearance {
    private static let followers = NSMapTable<AnyObject, Updater>.weakToStrongObjects()
    private static var observer: NSObjectProtocol?

    private final class Updater {
        let apply: () -> Void
        init(_ apply: @escaping () -> Void) { self.apply = apply }
    }

    /// Gives `object` the theme's appearance now and after every theme
    /// change, running `update` (other themed values, such as a sheet's
    /// background) each time too.
    static func follow<Object: NSObject & NSAppearanceCustomization>(_ object: Object, update: ((Object) -> Void)? = nil) {
        let apply: () -> Void = { [weak object] in
            guard let object else { return }
            object.appearance = Theme.palette.appearance
            update?(object)
        }
        apply()
        followers.setObject(Updater(apply), forKey: object)
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: .themeDidChange, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    for case let updater as Updater in followers.objectEnumerator()?.allObjects ?? [] { updater.apply() }
                }
            }
        }
    }
}

/// SwiftUI content hosted in its own popover or sheet: its color scheme
/// follows the theme live (a `preferredColorScheme` applied once would keep
/// the scheme from when it opened).
struct ThemedColorScheme<Content: View>: View {
    let content: Content
    var body: some View { content.preferredColorScheme(WikiTheme.colorScheme) }
}
