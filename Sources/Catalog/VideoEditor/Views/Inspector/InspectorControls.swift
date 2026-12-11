import AppKit

/// A number you can drag left and right to change (Shift for fine steps),
/// or click to type into, as Resolve's inspector fields work.
final class InspectorScrubField: NSView, NSTextFieldDelegate {
    var text = "" { didSet { if text != oldValue { needsDisplay = true } } }
    var isMixed = false
    var scrubbable = true
    var isEnabled = true { didSet { needsDisplay = true } }
    /// Display units per point dragged.
    var step = 1.0
    var value: Double?

    var onBegin: (() -> Void)?
    var onScrub: ((Double) -> Void)?
    var onEnd: (() -> Void)?
    /// Typed text, on Return or leaving the field.
    var onType: ((String) -> Void)?

    var textColor: NSColor = .labelColor
    var fill: NSColor = .clear
    var hoverFill: NSColor = .clear

    private var dragStart: (x: CGFloat, value: Double)?
    private var dragged = false
    private var editor: NSTextField?
    private var hovering = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityRole(.textField)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
        (hovering && isEnabled ? hoverFill : fill).setFill()
        path.fill()
        guard editor == nil else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: textColor.withAlphaComponent(isEnabled ? 1 : 0.4),
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: bounds.width - size.width - 6, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }

    override func resetCursorRects() {
        if scrubbable, isEnabled { addCursorRect(bounds, cursor: .resizeLeftRight) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        dragged = false
        dragStart = (event.locationInWindow.x, value ?? 0)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, scrubbable, let start = dragStart else { return }
        let dx = event.locationInWindow.x - start.x
        if !dragged {
            guard abs(dx) >= 2 else { return }
            dragged = true
            onBegin?()
        }
        let fine = event.modifierFlags.contains(.shift) ? 0.1 : 1
        let fast = event.modifierFlags.contains(.option) ? 10.0 : 1
        let newValue = start.value + Double(dx) * step * fine * fast
        value = newValue
        onScrub?(newValue)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        if dragged {
            onEnd?()
        } else {
            beginEditing()
        }
        dragStart = nil
        dragged = false
    }

    func beginEditing() {
        guard editor == nil else { return }
        let field = NSTextField(frame: bounds.insetBy(dx: 2, dy: (bounds.height - 17) / 2))
        field.stringValue = isMixed ? "" : text
        field.alignment = .right
        field.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = textColor
        field.delegate = self
        field.target = self
        field.action = #selector(commitEditing)
        addSubview(field)
        editor = field
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        needsDisplay = true
    }

    @objc private func commitEditing() {
        guard let editor else { return }
        let typed = editor.stringValue
        endEditing()
        onType?(typed)
    }

    private func endEditing() {
        editor?.removeFromSuperview()
        editor = nil
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(cancelOperation(_:)) { endEditing(); return true }
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if editor != nil { commitEditing() }
    }
}

/// A slider whose drag is one undo step: it reports when a drag begins and ends.
final class InspectorSlider: NSSlider {
    var onBegin: (() -> Void)?
    var onChange: ((Double) -> Void)?
    var onEnd: (() -> Void)?
    private var tracking = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        isContinuous = true
        controlSize = .mini
        target = self
        action = #selector(changed)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        tracking = true
        onBegin?()
        super.mouseDown(with: event) // Tracks until the mouse goes up.
        tracking = false
        onEnd?()
    }

    @objc private func changed() { onChange?(doubleValue) }
}

/// A small borderless button with a symbol.
final class InspectorIconButton: NSButton {
    convenience init(symbol: String, tooltip: String, target: AnyObject?, action: Selector?) {
        self.init(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
        isBordered = false
        imagePosition = .imageOnly
        toolTip = tooltip
        self.target = target
        self.action = action
        setAccessibilityLabel(tooltip)
    }
}
