import AppKit

/// The editor's keys, in one place, for the timeline, the viewer and the
/// window (whichever has focus). Text fields being edited never see them:
/// their field editor takes keys first.
///
/// Plain keys (`handle`): the transport's (`TransportKeys`: Space, J/K/L,
/// ←/→ and ⇧←/⇧→, ↑/↓ cuts, Home/End, F) and the editing ones, which go
/// down the responder chain as the menu commands do, so one implementation
/// (the timeline's) runs wherever the focus is:
///
/// | Key | Action |
/// |---|---|
/// | ⌫ / ⌦ | `delete:` |
/// | ⇧⌫ / ⇧⌦ | `rippleDelete:` |
/// | A / B | Selection / Blade tool |
/// | N | snapping on or off |
/// | D | `toggleClipEnabled:` |
/// | ⇧Z | `zoomTimelineToFit:` |
///
/// ⌘-keys (`shortcuts`) that other menus take in note windows (⌘B Bold,
/// ⌘T New Note, ⌘L Search Wikipedia, ⌘= / ⌘− text size) are matched here
/// before the menus, by `VideoEditorWindow` (and the timeline harness).
@MainActor enum EditorKeys {
    static func handle(_ event: NSEvent, session: EditorSession, fullScreen: (() -> Void)?, from sender: Any?) -> Bool {
        if let transport = session.transport {
            if TransportKeys.handle(event, session: session, engine: transport, fullScreen: fullScreen) { return true }
        } else if handleHeadless(event, session: session) {
            return true
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty else { return false }
        let shift = event.modifierFlags.contains(.shift)
        if event.keyCode == 51 || event.keyCode == 117 {
            send(shift ? #selector(TimelineView.rippleDelete(_:)) : #selector(TimelineView.delete(_:)), from: sender)
            return true
        }
        switch (event.charactersIgnoringModifiers?.lowercased() ?? "", shift) {
        case ("a", false): session.tool = .selection
        case ("b", false): session.tool = .blade
        case ("n", false): session.snapping.toggle()
        case ("d", false): send(#selector(TimelineView.toggleClipEnabled(_:)), from: sender)
        case ("z", true): send(#selector(TimelineView.zoomTimelineToFit(_:)), from: sender)
        default: return false
        }
        return true
    }

    /// The ⌘-shortcuts matched ahead of the menus.
    static let shortcuts: [(key: String, modifiers: NSEvent.ModifierFlags, action: Selector)] = [
        ("b", [.command], #selector(TimelineView.splitAtPlayhead(_:))),
        ("t", [.command], #selector(TimelineView.addTransition(_:))),
        ("l", [.command], #selector(TimelineView.toggleLink(_:))),
        ("d", [.command], #selector(TimelineView.duplicate(_:))),
        ("=", [.command], #selector(TimelineView.zoomTimelineIn(_:))),
        ("+", [.command], #selector(TimelineView.zoomTimelineIn(_:))),
        ("-", [.command], #selector(TimelineView.zoomTimelineOut(_:))),
        ("e", [.command, .shift], #selector(VideoEditorWindowController.exportVideo(_:))),
        ("i", [.command, .option], #selector(VideoEditorWindowController.toggleInspector(_:))),
    ]

    /// Sends a matching ⌘-shortcut down the responder chain (beeping if no
    /// one takes it, or it's unavailable now). False if `event` isn't one.
    static func performShortcut(_ event: NSEvent, in window: NSWindow?) -> Bool {
        guard let window, !(window.firstResponder is NSText) else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard let shortcut = shortcuts.first(where: { $0.key == key && $0.modifiers == modifiers }) else { return false }
        send(shortcut.action, from: window)
        return true
    }

    /// Sends an action to the first responder that takes it, if it's enabled now.
    static func send(_ action: Selector, from sender: Any?) {
        guard let target = NSApp.target(forAction: action, to: nil, from: sender) as? NSObject else { NSSound.beep(); return }
        if let validator = target as? NSUserInterfaceValidations {
            let item = ValidationItem(action: action)
            guard validator.validateUserInterfaceItem(item) else { NSSound.beep(); return }
        }
        NSApp.sendAction(action, to: target, from: sender)
    }

    private final class ValidationItem: NSObject, NSValidatedUserInterfaceItem {
        let action: Selector?
        let tag = 0
        init(action: Selector) { self.action = action }
    }

    /// Without a transport (the timeline harness): the playhead moves directly.
    private static func handleHeadless(_ event: NSEvent, session: EditorSession) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let fps = Timecode.nominal(session.project.settings.fps)
        let shift = event.modifierFlags.contains(.shift)
        let cuts = session.project.cutPoints()
        let here = session.playhead
        let target: Int?
        switch event.keyCode {
        case 123: target = here - (shift ? fps : 1)
        case 124: target = here + (shift ? fps : 1)
        case 126: target = cuts.last { $0 < here }
        case 125: target = cuts.first { $0 > here }
        case 115: target = 0
        case 119: target = session.project.duration
        default: return false
        }
        if let target { session.playhead = max(0, min(target, session.project.duration)) }
        return true
    }
}
