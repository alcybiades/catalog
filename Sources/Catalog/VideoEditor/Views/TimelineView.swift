import AppKit

/// The timeline: ruler, track headers, clips and playhead for a session (placeholder for the timeline PR).
final class TimelineView: NSView {
    let session: EditorSession

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
