import AppKit

/// Test mode: types into the open note as a person would, one character at a
/// time through the text view's own key handling, so autosave, the file
/// watcher and the table editing all run between keystrokes (see
/// docs/table-cell-editing.md).
///
///     --type "text"            types it at the caret (`--caret N` places it
///                              first), starting --type-delay seconds in
///                              (default 3)
///     --type-pauses "a,b,…"    seconds after each character, cycling
///                              (default 0.05,0.12,0.9,0.05,1.2,0.2: some
///                              pauses outlast the autosave's debounce)
///
/// With `CATALOG_TYPE_LOG=path` each step logs the selected tab, the first
/// responder, the caret and the caret's line, so a script can see the edit
/// survive (or not) every save and watcher event.
@MainActor enum TypingScripting {
    static let valueFlags: Set<String> = ["--type", "--type-delay", "--type-pauses"]

    static func run(_ args: [String], key: @escaping () -> EditorWindowController?) {
        func value(_ flag: String) -> String? {
            guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
            return args[index + 1]
        }
        guard AppState.isTesting, let text = value("--type") else { return }
        let delay = value("--type-delay").flatMap(Double.init) ?? 3
        let pauses = value("--type-pauses")?.split(separator: ",").compactMap { Double($0) } ?? [0.05, 0.12, 0.9, 0.05, 1.2, 0.2]
        let log = ProcessInfo.processInfo.environment["CATALOG_TYPE_LOG"].map { URL(fileURLWithPath: $0) }
        var lines: [String] = []
        func record(_ label: String) {
            guard let log, let controller = key(), let textView = controller.textView else { return }
            let ns = textView.string as NSString
            let caret = textView.selectedRange()
            let line = ns.substring(with: ns.lineRange(for: NSRange(location: min(caret.location, ns.length), length: 0)))
                .trimmingCharacters(in: .newlines)
            let responder = controller.window?.firstResponder === textView ? "note" : String(describing: controller.window?.firstResponder.map { type(of: $0) })
            lines.append("\(label)\ttab=\(controller.current):\(controller.currentDocument.name)\tresponder=\(responder)"
                         + "\tselection=\(NSStringFromRange(caret))\tedited=\(controller.currentDocument.edited)\tline=\(line)")
            try? (lines.joined(separator: "\n") + "\n").write(to: log, atomically: true, encoding: .utf8)
        }
        let characters = Array(text)
        func step(_ index: Int) {
            guard index < characters.count else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { record("done") }
                return
            }
            if let controller = key(), let textView = controller.textView, let window = controller.window {
                let typed = String(characters[index])
                window.makeFirstResponder(textView)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: window.windowNumber, context: nil, characters: typed,
                                                    charactersIgnoringModifiers: typed, isARepeat: false, keyCode: 0) {
                        type == .keyDown ? textView.keyDown(with: event) : textView.keyUp(with: event)
                    }
                }
                record("typed \(typed)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + pauses[index % max(1, pauses.count)]) { step(index + 1) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            record("start")
            step(0)
        }
    }
}
