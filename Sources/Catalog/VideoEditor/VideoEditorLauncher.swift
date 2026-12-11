import AppKit

/// Opens the video editor. The editor window sets `handler`; until it exists the button is hidden.
@MainActor enum VideoEditorLauncher {
    static var handler: ((_ url: URL, _ from: NSWindow?) -> Void)?
    static var isAvailable: Bool { handler != nil }
    static func open(_ url: URL, from window: NSWindow?) { handler?(url, window) }
}
