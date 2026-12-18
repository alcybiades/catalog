import AppKit

/// Test mode: stands in for a change of the system's light/dark appearance
/// inside this instance only, by overriding the app's own `NSApp.appearance`
/// (never the machine's setting). System and System Glass follow it as they
/// follow the system's, through the same `effectiveAppearance` observation.
///
///     --appearance light|dark          the app's appearance from launch
///     --appearance-switch light|dark   changes it later, after
///                                      --appearance-switch-delay seconds (default 3);
///                                      with --snapshot path.png it first
///                                      captures the window as path-before.png
///                                      (windows over it as path-before-child1.png, …)
@MainActor enum AppearanceScripting {
    static let valueFlags: Set<String> = ["--appearance", "--appearance-switch", "--appearance-switch-delay"]

    private static func appearance(after flag: String, in args: [String]) -> NSAppearance? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        switch args[index + 1].lowercased() {
        case "dark": return NSAppearance(named: .darkAqua)
        case "light": return NSAppearance(named: .aqua)
        default: return nil
        }
    }

    /// The launch appearance, before any window opens.
    static func prepare(_ args: [String]) {
        guard AppState.isTesting, let appearance = appearance(after: "--appearance", in: args) else { return }
        NSApp.appearance = appearance
    }

    /// The later switch; `window` is the one `--snapshot` captures.
    static func run(_ args: [String], window: @escaping () -> NSWindow?) {
        guard AppState.isTesting, let target = appearance(after: "--appearance-switch", in: args) else { return }
        let delay = args.firstIndex(of: "--appearance-switch-delay").flatMap { args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil } ?? 3
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            if let index = args.firstIndex(of: "--snapshot"), args.indices.contains(index + 1),
               let window = window(), let image = AppDelegate.windowImage(window) {
                let base = (args[index + 1] as NSString).deletingPathExtension + "-before"
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: base + ".png"))
                // Popovers and other windows over it, as --snapshot saves them: path-before-child1.png, …
                for (offset, child) in (window.childWindows ?? []).enumerated() {
                    guard let image = AppDelegate.windowImage(child) else { continue }
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: base + "-child\(offset + 1).png"))
                }
            }
            let before = ThemeStore.shared.kind
            NSApp.appearance = target
            print("appearance-switch: \(target.name.rawValue), theme \(ThemeStore.shared.choice.storageValue): \(before.rawValue) -> \(ThemeStore.shared.kind.rawValue)")
            fflush(stdout)
        }
    }
}
