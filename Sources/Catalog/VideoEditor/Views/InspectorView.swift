import AppKit

/// Numeric and slider editing of the selected clip (placeholder for the inspector PR).
final class InspectorView: NSView {
    let session: EditorSession

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
