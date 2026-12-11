import AppKit

/// What the views ask of playback. The editor window's playback engine is
/// the transport; the timeline, viewer and assistant tools all drive it
/// through `EditorSession.transport`, so none of them knows about AVPlayer.
///
/// `EditorSession.playhead` stays the single source of truth for where the
/// playhead is: the transport writes it while playing and reads it when a
/// view sets it through `seek` or `scrub`.
@MainActor protocol EditorTransport: AnyObject {
    var isPlaying: Bool { get }
    /// Signed playback rate: 0 paused, 1 playing, 2/4/8 shuttling, negative in reverse.
    var rate: Double { get }

    func play()
    func pause()
    func togglePlay()
    /// J/K/L: each call steps the shuttle speed in `direction` (-1 or 1), as in Resolve.
    func shuttle(direction: Int)

    /// Jumps the playhead (a click in the ruler, a key command). Exact.
    func seek(toFrame frame: Int)
    func step(frames: Int)

    /// A scrub gesture: the pointer dragging the playhead. Between `beginScrub`
    /// and `endScrub` the transport shows frames as fast as it can and plays
    /// scrub audio; `scrub(toFrame:)` may be called at pointer rate.
    func beginScrub()
    func scrub(toFrame frame: Int)
    func endScrub()
}

/// Pasteboard types shared by the media pool (drag source) and the timeline (drop target).
enum EditorPasteboard {
    /// A JSON array of `MediaRef.id` strings from the project's pool.
    static let media = NSPasteboard.PasteboardType("com.grant.catalog.video-media")
}
