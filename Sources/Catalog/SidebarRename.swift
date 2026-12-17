import AppKit

/// Edits one sidebar row's name in place, as Finder and Xcode do: the row's
/// own label becomes editable (same font, inset and colours, so the text
/// doesn't move), Return or clicking away commits, Escape keeps the name.
/// A clash with a sibling or a slash or colon beeps and keeps editing on
/// Return (clicking away reverts); see `SidebarNaming.validate`.
@MainActor
final class SidebarNameEditor: NSObject, NSTextFieldDelegate {
    private final class Session {
        let url: URL, isDirectory: Bool, field: NSTextField
        let then: ((URL) -> Void)?
        var reverting = false
        /// Ended from the field (Return, Escape): the row stays selected.
        var reselect = false
        init(url: URL, isDirectory: Bool, field: NSTextField, then: ((URL) -> Void)?) {
            self.url = url; self.isDirectory = isDirectory; self.field = field; self.then = then
        }
    }
    private var session: Session?
    /// Where focus goes when editing ends (the outline).
    weak var home: NSView?
    /// Renames the item on disk to a validated name; the new URL, or nil.
    var rename: ((URL, String) -> URL?)?
    /// Editing ended: the item's URL before and now, whether to keep it
    /// selected, and what was to follow (opening a new file).
    var onEnd: ((_ old: URL, _ new: URL, _ reselect: Bool, _ then: ((URL) -> Void)?) -> Void)?

    var isEditing: Bool { session.map { $0.field.currentEditor() != nil } ?? false }
    var editingURL: URL? { isEditing ? session?.url : nil }

    /// Starts editing `field`, the label of the row for `url`. False when it
    /// can't (the row isn't on screen); `then` hasn't run.
    @discardableResult
    func begin(_ field: NSTextField, url: URL, isDirectory: Bool, then: ((URL) -> Void)? = nil) -> Bool {
        if session != nil && !isEditing { session = nil }  // its row went away mid-edit
        guard session == nil, let window = field.window else { return false }
        let name = url.lastPathComponent
        field.stringValue = name
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        let session = Session(url: url, isDirectory: isDirectory, field: field, then: then)
        self.session = session
        guard window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
            self.session = nil
            restore(field)
            return false
        }
        // The row's own background shows through (no white box in dark or
        // glass themes); a thin themed outline marks the edit instead.
        editor.drawsBackground = false
        editor.insertionPointColor = Theme.cursor
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        field.layer?.borderWidth = 1
        field.layer?.borderColor = Theme.secondary.withAlphaComponent(0.55).cgColor
        editor.selectedRange = SidebarNaming.editableRange(name, isDirectory: isDirectory)
        editor.scrollRangeToVisible(editor.selectedRange)
        return true
    }

    /// Ends editing, keeping what was typed (before a reload or a new item).
    func commit() {
        guard isEditing, let session else { return }
        session.reselect = true
        end(session)
    }

    private func end(_ session: Session) {
        guard let window = session.field.window else { return }
        if !window.makeFirstResponder(home) { window.makeFirstResponder(nil) }
    }

    private func outcome(_ typed: String, _ session: Session) -> SidebarNaming.Outcome {
        let parent = session.url.deletingLastPathComponent()
        return SidebarNaming.validate(typed, current: session.url.lastPathComponent) {
            FileManager.default.fileExists(atPath: parent.appendingPathComponent($0).path)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let session, control === session.field else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            if outcome(textView.string, session) == .refused { NSSound.beep(); return true }
            session.reselect = true
            end(session)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            session.reverting = true
            session.reselect = true
            end(session)
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let session, notification.object as? NSTextField === session.field else { return }
        self.session = nil
        let typed = session.field.stringValue
        var result = session.url
        if !session.reverting {
            switch outcome(typed, session) {
            case .keep: break
            case .invalid, .refused: NSSound.beep()
            case .rename(let name):
                if let renamed = rename?(session.url, name) { result = renamed } else { NSSound.beep() }
            }
        }
        session.field.stringValue = result.lastPathComponent
        restore(session.field)
        onEnd?(session.url, result, session.reselect, session.then)
    }

    private func restore(_ field: NSTextField) {
        field.delegate = nil
        field.isEditable = false
        field.isSelectable = false
        field.layer?.borderWidth = 0
        // Resets the cell from scrolling back to truncating.
        field.lineBreakMode = .byTruncatingMiddle
    }
}

/// Test-mode flags for checking inline naming in a running instance (see
/// docs/sidebar-naming.md):
///
/// - `--sidebar-new folder|markdown|file` creates an untitled item in the
///   sidebar's folder (the selected one, else the root) 1.5 s in, leaving
///   its name in edit mode.
/// - `--sidebar-type "Text"` types the text over the selected part of the
///   name 1.5 s later, as keystrokes would, without committing.
/// - `--sidebar-commit` presses Return in the field 1.5 s after that.
///
/// The steps run in the key window (else the first), with no activation or
/// real keystrokes; `--snapshot-frames` captures each state.
@MainActor
enum SidebarScripting {
    static let valueFlags: Set<String> = ["--sidebar-new", "--sidebar-type"]

    static func run(_ args: [String], key: @escaping () -> EditorWindowController?) {
        guard AppState.isTesting, let index = args.firstIndex(of: "--sidebar-new"), args.indices.contains(index + 1) else { return }
        let kind: WorkspaceItemKind = ["markdown": .markdown, "file": .file][args[index + 1]] ?? .folder
        let typed = args.firstIndex(of: "--sidebar-type").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        func editor() -> NSTextView? {
            guard let editor = key()?.window?.firstResponder as? NSTextView, editor.isFieldEditor else { return nil }
            return editor
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            key()?.sidebar.newItem(kind)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if let typed { editor()?.insertText(typed, replacementRange: editor()?.selectedRange() ?? NSRange()) }
                guard args.contains("--sidebar-commit") else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    editor()?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                }
            }
        }
    }
}
