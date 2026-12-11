import AppKit

/// Markdown task list items (`- [ ] to do`, `1. [x] done`). The highlighter
/// conceals each item's marker and checkbox syntax and the layout manager
/// draws a checkbox in its place; clicking the box, or ⌘Return, flips the
/// `[ ]` / `[x]` in the source as an ordinary, undoable edit.
enum TaskList {

    /// One task item's syntax on a line, in line-local coordinates.
    struct Item {
        /// Leading indentation, shown as is.
        let indent: NSRange
        /// The list marker: `-`, `*`, `+`, `1.` or `1)`.
        let marker: NSRange
        /// The character between the brackets: ` `, `x` or `X`.
        let state: NSRange
        let checked: Bool
        /// Marker through the space after `]`: the concealed syntax.
        let syntax: NSRange
        /// Where the item's text begins.
        var contentStart: Int { NSMaxRange(syntax) }
    }

    /// Any marker, at any indent, then `[ ]`, `[x]` or `[X]` and a space.
    static let pattern = try! NSRegularExpression(pattern: #"^([ \t]*)([-*+]|\d{1,9}[.)]) \[([ xX])\] "#)

    static func item(in line: String) -> Item? {
        let ns = line as NSString
        guard let m = pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let state = m.range(at: 3)
        let marker = m.range(at: 2)
        return Item(indent: m.range(at: 1), marker: marker, state: state,
                    checked: ns.substring(with: state) != " ",
                    syntax: NSRange(location: marker.location, length: NSMaxRange(m.range) - marker.location))
    }

    /// The marker the next item continues with: the same bullet, or the
    /// next number.
    static func nextMarker(after marker: String) -> String {
        guard let last = marker.last, last == "." || last == ")", let number = Int(marker.dropLast()) else { return marker }
        return "\(number + 1)\(last)"
    }

    /// `[] ` or `[ ] ` just typed at the start of a list item, or of a
    /// plain line: the source becomes a task. Returns the line's prefix
    /// (up to the caret) rewritten, or nil.
    static func expandedShorthand(_ prefix: String) -> String? {
        let ns = prefix as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let m = shorthandInList.firstMatch(in: prefix, range: range) {
            return ns.substring(with: m.range(at: 1)) + "[ ] "
        }
        if let m = shorthandAlone.firstMatch(in: prefix, range: range) {
            return ns.substring(with: m.range(at: 1)) + "- [ ] "
        }
        return nil
    }
    private static let shorthandInList = try! NSRegularExpression(pattern: #"^([ \t]*(?:[-*+]|\d{1,9}[.)]) )\[ ?\] $"#)
    private static let shorthandAlone = try! NSRegularExpression(pattern: #"^([ \t]*)\[ ?\] $"#)
}

extension NSAttributedString.Key {
    /// Carries a `TaskBox` on a task item's concealed marker and checkbox
    /// syntax; the layout manager draws the box over it.
    static let mdTask = NSAttributedString.Key("mdTask")
}

/// How one task item's checkbox draws: its state and its geometry from the
/// line's metrics, so every box on a page matches. Equal when drawn the
/// same, so a restyle that changes nothing leaves the storage equal too.
final class TaskBox: NSObject {
    let checked: Bool
    /// The box's side.
    let side: CGFloat
    /// The box's center, from the left edge of the concealed syntax: where
    /// a bullet's center would be, so boxes and bullets share a column.
    let center: CGFloat
    /// The box's center above the baseline: half the cap height.
    let lift: CGFloat
    init(checked: Bool, side: CGFloat, center: CGFloat, lift: CGFloat) {
        self.checked = checked
        self.side = side
        self.center = center
        self.lift = lift
    }
    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? TaskBox else { return false }
        return other.checked == checked && other.side == side && other.center == center && other.lift == lift
    }
    override var hash: Int { side.hashValue &* 31 &+ (checked ? 1 : 0) }

    /// Seconds a box takes to fill and draw its check.
    static let checkDuration: CFTimeInterval = 0.2

    /// Draws the box in `rect` (flipped view coordinates). `progress` runs
    /// 0→1 while a just-checked box animates in.
    static func draw(in rect: NSRect, checked: Bool, hovered: Bool, pressed: Bool, progress: CGFloat = 1) {
        guard let context = NSGraphicsContext.current else { return }
        // Whole device pixels keep the outline crisp at any scale.
        let scale = max(1, abs(context.cgContext.userSpaceToDeviceSpaceTransform.a))
        func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let box = NSRect(x: snap(rect.minX), y: snap(rect.minY), width: snap(rect.width), height: snap(rect.width))
        let accent = Theme.listMarker ?? Theme.foreground.withAlphaComponent(0.6)
        let line = max(1, snap(box.width / 11))
        let radius = (box.width * 0.27).rounded()
        let fill = checked ? min(1, progress * 2.5) : 0
        context.saveGraphicsState()
        defer { context.restoreGraphicsState() }

        let outline = NSBezierPath(roundedRect: box.insetBy(dx: line / 2, dy: line / 2),
                                   xRadius: radius - line / 2, yRadius: radius - line / 2)
        outline.lineWidth = line
        // The outline sits a little back from the bullets' ink, and steps
        // forward under the pointer.
        if fill < 1 {
            if pressed || hovered {
                accent.withAlphaComponent(pressed ? 0.24 : 0.12).setFill()
                outline.fill()
            }
            accent.withAlphaComponent(hovered || pressed ? 1 : 0.8).setStroke()
            outline.stroke()
        }
        guard fill > 0 else { return }
        let solid = NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius)
        let tone = pressed ? (accent.blended(withFraction: 0.25, of: Theme.background) ?? accent)
            : hovered ? (accent.blended(withFraction: 0.12, of: Theme.foreground) ?? accent) : accent
        tone.withAlphaComponent(tone.alphaComponent * fill).setFill()
        solid.fill()

        // The check draws on from its short stroke to its long one.
        let drawn = max(0, min(1, (progress - 0.2) / 0.8))
        guard drawn > 0 else { return }
        let w = box.width
        let points = [NSPoint(x: box.minX + w * 0.26, y: box.minY + w * 0.52),
                      NSPoint(x: box.minX + w * 0.43, y: box.minY + w * 0.69),
                      NSPoint(x: box.minX + w * 0.75, y: box.minY + w * 0.32)]
        let first = hypot(points[1].x - points[0].x, points[1].y - points[0].y)
        let second = hypot(points[2].x - points[1].x, points[2].y - points[1].y)
        var remaining = (first + second) * drawn
        let check = NSBezierPath()
        check.move(to: points[0])
        for (start, end, length) in [(points[0], points[1], first), (points[1], points[2], second)] where remaining > 0 {
            let t = min(1, remaining / length)
            check.line(to: NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            remaining -= length
        }
        check.lineWidth = max(1.2, w * 0.12)
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        Theme.background.withAlphaComponent(1).setStroke()
        check.stroke()
    }
}

/// Hover, press and check-animation state for the checkboxes, by the first
/// character of each box's syntax.
struct TaskBoxState {
    var hovered: Int?
    var pressed: Int?
    var animating: (location: Int, start: CFTimeInterval)?

    func progress(at location: Int, now: CFTimeInterval = CACurrentMediaTime()) -> CGFloat {
        guard let animating, animating.location == location else { return 1 }
        return CGFloat(min(1, max(0, (now - animating.start) / TaskBox.checkDuration)))
    }
}

extension NSLayoutManager {
    /// The concealed task syntax around `charIndex`, with its box.
    func taskSyntax(at charIndex: Int) -> (range: NSRange, box: TaskBox)? {
        guard let textStorage, charIndex >= 0, charIndex < textStorage.length else { return nil }
        var range = NSRange()
        let line = (textStorage.string as NSString).lineRange(for: NSRange(location: charIndex, length: 0))
        guard let box = textStorage.attribute(.mdTask, at: charIndex, longestEffectiveRange: &range, in: line) as? TaskBox
        else { return nil }
        return (range, box)
    }

    /// A task's checkbox in text-container coordinates, by its syntax's
    /// first character: centered where a bullet's would be, and on the
    /// first line's cap height.
    func taskBoxRect(forSyntaxAt syntaxStart: Int) -> NSRect? {
        guard let (range, box) = taskSyntax(at: syntaxStart), range.length > 1 else { return nil }
        let glyph = glyphIndexForCharacter(at: range.location)
        // The last character (the space) carries the line's real font, so
        // its baseline is the text's.
        let baselineGlyph = glyphIndexForCharacter(at: NSMaxRange(range) - 1)
        guard glyph < numberOfGlyphs, baselineGlyph < numberOfGlyphs else { return nil }
        let fragment = lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let x = fragment.minX + self.location(forGlyphAt: glyph).x
        let baseline = fragment.minY + self.location(forGlyphAt: baselineGlyph).y
        return NSRect(x: x + box.center - box.side / 2, y: baseline - box.lift - box.side / 2,
                      width: box.side, height: box.side)
    }
}

extension CodeBackgroundLayoutManager {
    /// Draws every checkbox in the glyph range.
    func drawTaskBoxes(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        guard let textStorage else { return }
        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        var drawn = Set<Int>()
        let now = CACurrentMediaTime()
        textStorage.enumerateAttribute(.mdTask, in: charRange) { value, range, _ in
            guard let box = value as? TaskBox, let (syntax, _) = self.taskSyntax(at: range.location),
                  drawn.insert(syntax.location).inserted,
                  let rect = self.taskBoxRect(forSyntaxAt: syntax.location) else { return }
            TaskBox.draw(in: rect.offsetBy(dx: origin.x, dy: origin.y), checked: box.checked,
                         hovered: self.taskState.hovered == syntax.location,
                         pressed: self.taskState.pressed == syntax.location,
                         progress: self.taskState.progress(at: syntax.location, now: now))
        }
    }
}

extension EditorTextView {
    /// The task whose checkbox is under a point in view coordinates: its
    /// concealed syntax. A little slop around the box still counts.
    func taskSyntax(atPoint viewPoint: NSPoint) -> NSRange? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return nil }
        var point = viewPoint
        point.x -= textContainerOrigin.x; point.y -= textContainerOrigin.y
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs else { return nil }
        let index = min(layoutManager.characterIndexForGlyph(at: glyph), textStorage.length - 1)
        let line = (string as NSString).lineRange(for: NSRange(location: index, length: 0))
        var found: NSRange?
        textStorage.enumerateAttribute(.mdTask, in: line) { value, range, stop in
            guard value != nil, let rect = layoutManager.taskBoxRect(forSyntaxAt: range.location),
                  rect.insetBy(dx: -4, dy: -3).contains(point) else { return }
            found = range
            stop.pointee = true
        }
        return found
    }

    /// The checkbox for a task's syntax, in view coordinates.
    func taskBoxViewRect(forSyntaxAt location: Int) -> NSRect? {
        guard let rect = layoutManager?.taskBoxRect(forSyntaxAt: location) else { return nil }
        return rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// Every task line the selection touches (the caret's line, with none):
    /// each one's syntax and whether it's checked.
    func selectedTasks() -> [(syntax: NSRange, checked: Bool)] {
        highlightEdits()
        guard let layoutManager else { return [] }
        let ns = string as NSString
        var selection = selectedRange()
        // A selection ending at a line's start doesn't take in that line.
        if selection.length > 0, ns.character(at: NSMaxRange(selection) - 1) == 0x0A { selection.length -= 1 }
        let lines = ns.lineRange(for: selection)
        var tasks: [(NSRange, Bool)] = []
        var location = lines.location
        while location < NSMaxRange(lines) {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            if let item = TaskList.item(in: ns.substring(with: line)),
               let (range, box) = layoutManager.taskSyntax(at: line.location + item.syntax.location) {
                tasks.append((range, box.checked))
            }
            guard NSMaxRange(line) > location else { break }
            location = NSMaxRange(line)
        }
        return tasks
    }

    /// Checks or unchecks tasks, by their syntax, as one undoable edit that
    /// leaves the caret and selection where they were.
    func setTasks(_ syntaxes: [NSRange], checked: Bool) {
        guard let textStorage else { return }
        let ns = string as NSString
        let mark = checked ? "x" : " "
        let edits: [NSRange] = syntaxes.compactMap { syntax in
            guard NSMaxRange(syntax) <= ns.length,
                  let item = TaskList.item(in: ns.substring(with: ns.lineRange(for: NSRange(location: syntax.location, length: 0)))),
                  item.checked != checked else { return nil }
            let lineStart = ns.lineRange(for: NSRange(location: syntax.location, length: 0)).location
            return NSRange(location: lineStart + item.state.location, length: 1)
        }.sorted { $0.location < $1.location }
        guard !edits.isEmpty else { return }
        let selection = selectedRanges
        breakUndoCoalescing()
        guard shouldChangeText(inRanges: edits.map { NSValue(range: $0) },
                               replacementStrings: Array(repeating: mark, count: edits.count)) else { return }
        textStorage.beginEditing()
        for range in edits.reversed() { textStorage.replaceCharacters(in: range, with: mark) }
        textStorage.endEditing()
        didChangeText()
        undoManager?.setActionName(checked ? "Check Item" : "Uncheck Item")
        breakUndoCoalescing()
        selectedRanges = selection
    }

    /// Flips one task, as a click on its box does.
    func toggleTask(syntaxAt location: Int) {
        guard let (range, box) = layoutManager?.taskSyntax(at: location) else { return }
        setTasks([range], checked: !box.checked)
        if !box.checked { animateCheck(at: range.location) }
    }

    /// ⌘Return: flips the tasks on the selected lines (checking them all
    /// unless all are checked already). Lines with no task become tasks.
    @objc func toggleTaskMD(_ sender: Any?) {
        let tasks = selectedTasks()
        if !tasks.isEmpty {
            let check = tasks.contains { !$0.checked }
            setTasks(tasks.map(\.syntax), checked: check)
            if check, tasks.count == 1 { animateCheck(at: tasks[0].syntax.location) }
            return
        }
        makeTasks()
    }

    /// Turns the selected lines into unchecked tasks: list items gain a
    /// checkbox, other lines become `- [ ] ` items. Blank lines are skipped.
    private func makeTasks() {
        let ns = string as NSString
        var selection = selectedRange()
        if selection.length > 0, ns.character(at: NSMaxRange(selection) - 1) == 0x0A { selection.length -= 1 }
        let lines = ns.lineRange(for: selection)
        var insertions: [(location: Int, text: String)] = []
        var location = lines.location
        repeat {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            let text = ns.substring(with: line)
            let local = NSRange(location: 0, length: (text as NSString).length)
            // Code, tables and headings stay as they are.
            let styled = line.location < (textStorage?.length ?? 0)
                && (textStorage?.attribute(.mdCodeBlock, at: line.location, effectiveRange: nil) != nil
                    || textStorage?.attribute(.mdTable, at: line.location, effectiveRange: nil) != nil)
            if styled || MarkdownHighlighter.fence.firstMatch(in: text, range: local) != nil
                || Self.headingPrefix.firstMatch(in: text, range: local) != nil {
                // Skipped.
            } else if let m = Self.listItemPrefix.firstMatch(in: text, range: local) {
                insertions.append((line.location + NSMaxRange(m.range), "[ ] "))
            } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selection.length == 0 {
                let indent = (text as NSString).range(of: #"^[ \t]*"#, options: .regularExpression)
                insertions.append((line.location + indent.length, "- [ ] "))
            }
            guard NSMaxRange(line) > location else { break }
            location = NSMaxRange(line)
        } while location < NSMaxRange(lines)
        guard !insertions.isEmpty else { return }
        let ranges = insertions.map { NSValue(range: NSRange(location: $0.location, length: 0)) }
        breakUndoCoalescing()
        guard shouldChangeText(inRanges: ranges, replacementStrings: insertions.map(\.text)) else { return }
        let caret = selectedRange()
        textStorage?.beginEditing()
        for insertion in insertions.reversed() {
            textStorage?.replaceCharacters(in: NSRange(location: insertion.location, length: 0), with: insertion.text)
        }
        textStorage?.endEditing()
        didChangeText()
        undoManager?.setActionName("Make Task")
        breakUndoCoalescing()
        // The selection keeps its text, shifted past what went in before it.
        func shifted(_ index: Int) -> Int {
            index + insertions.filter { $0.location <= index }.reduce(0) { $0 + ($1.text as NSString).length }
        }
        let start = shifted(caret.location)
        setSelectedRange(NSRange(location: start, length: caret.length == 0 ? 0 : shifted(NSMaxRange(caret)) - start))
    }
    private static let listItemPrefix = try! NSRegularExpression(pattern: #"^[ \t]*(?:[-*+]|\d{1,9}[.)]) "#)
    private static let headingPrefix = try! NSRegularExpression(pattern: #"^#{1,6}[ \t]|^\s*>"#)
}
