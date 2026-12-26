import AppKit

/// Select All in the assistant's panel, floating or docked. Each message is
/// its own text view, so ⌘A in one would stop at that message; here it
/// selects the whole conversation, and ⌘C copies it. In an input with text
/// ⌘A stays the field's own (see docs/multi-agent.md, "Select All").
@MainActor
final class ConversationSelection {
    private unowned let session: AgentSession
    private var monitor: Any?

    init(session: AgentSession) { self.session = session }

    /// Offered each key equivalent the panel's hosting view gets; true if taken.
    func performKeyEquivalent(_ event: NSEvent, in host: NSView) -> Bool {
        guard event.type == .keyDown, let key = Self.commandKey(event), let window = host.window,
              let focus = window.firstResponder as? NSView, focus.isDescendant(of: host) else { return false }
        switch key {
        case "a":
            let text = focus as? NSTextView
            if let text, text.isEditable, !text.string.isEmpty { return false }
            guard !messages.isEmpty else { return false }
            // The message clicked into gives up its own selection.
            if let text, !text.isEditable { text.setSelectedRange(NSRange(location: 0, length: 0)) }
            session.conversationSelected = true
            watch(window)
            return true
        case "c":
            guard session.conversationSelected else { return false }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return true
        default: return false
        }
    }

    /// After a click in the window: one in the panel that focused none of
    /// its text brings the keyboard to its input, so ⌘A and typing don't
    /// still go to the page.
    func takeFocus(after click: NSEvent, in host: NSView) {
        guard session.activeStyle != nil, let window = host.window, let content = window.contentView,
              let hit = content.hitTest(content.superview?.convert(click.locationInWindow, from: nil) ?? click.locationInWindow),
              hit.isDescendant(of: host) else { return }
        if let focus = window.firstResponder as? NSView, focus.isDescendant(of: host) { return }
        window.makeFirstResponder(host)
        session.requestFocus()
    }

    /// The messages on show, in order: no tool steps or working notes.
    private var messages: [AgentConversation.Item] {
        AgentTranscript.rows(session.items, live: session.current.liveStatuses).compactMap {
            guard case .item(let item) = $0.row, item.kind == .user || item.kind == .assistant else { return nil }
            return item
        }
    }

    /// What Copy puts on the clipboard: each message under its writer's name.
    var text: String {
        messages.map { item in
            let name = item.kind == .user ? "You" : item.author.map(session.current.name(of:)) ?? "Assistant"
            return "\(name):\n\(item.text.trimmingCharacters(in: .whitespacesAndNewlines))"
        }.joined(separator: "\n\n")
    }

    /// The plain ⌘ shortcut an event is, if any.
    private static func commandKey(_ event: NSEvent) -> String? {
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else { return nil }
        return event.charactersIgnoringModifiers?.lowercased()
    }

    /// A click or a key other than ⌘A and ⌘C ends the selection. Escape does
    /// only that; the rest go on to do what they do.
    private func watch(_ window: NSWindow) {
        stopWatching()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self, weak window] event in
            let swallow = MainActor.assumeIsolated { () -> Bool in
                guard let self, event.window === window else { return false }
                if event.type == .keyDown, let key = Self.commandKey(event), key == "a" || key == "c" { return false }
                self.session.conversationSelected = false
                return event.type == .keyDown && event.keyCode == 53
            }
            return swallow ? nil : event
        }
    }

    func stopWatching() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
