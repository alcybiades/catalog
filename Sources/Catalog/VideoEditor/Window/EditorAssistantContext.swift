import Foundation

/// What the assistant is told about an editor window: the project file, its
/// settings, the playhead, the selection, the pool and a compact summary of
/// each track, short enough to send with every message.
@MainActor enum EditorAssistantContext {
    /// Clips listed per track before the rest are counted.
    static let clipsPerTrack = 12

    static func context(for session: EditorSession, title: String, workspace: URL?) -> AgentContext {
        AgentContext(kind: .videoProject, title: title, fileURL: session.fileURL, text: describe(session, title: title),
                     workingDirectory: workingDirectory(for: session, workspace: workspace),
                     windowTools: EditorAgentHub.shared.windowTools(for: session))
    }

    /// The project file's folder, else the workspace the editor was opened from, else ~/Documents.
    static func workingDirectory(for session: EditorSession, workspace: URL?) -> URL {
        session.fileURL?.deletingLastPathComponent() ?? workspace ?? AgentSession.defaultDirectory
    }

    static func describe(_ session: EditorSession, title: String) -> String {
        let project = session.project
        let settings = project.settings
        let fps = settings.fps
        var lines: [String] = []
        lines.append("Project: " + (session.fileURL?.path ?? "“\(title)”, untitled (not saved yet)")
                     + (session.isReadOnly ? " (read-only: saved by a newer Catalog)" : ""))
        lines.append("Format: \(settings.width)×\(settings.height), \(fps.description) fps (\(Self.rate(fps)) per second), \(settings.sampleRate) Hz audio")
        let duration = project.duration
        lines.append("Playhead: \(Timecode.string(session.playhead, fps: fps)) (frame \(session.playhead)) of \(Timecode.string(duration, fps: fps)) (\(duration) frames)")
        lines.append("Selection: " + selection(session))
        lines.append("Media pool (\(project.media.count)):" + (project.media.isEmpty ? " empty" : ""))
        for media in project.media {
            var traits = [media.kind.rawValue]
            if media.kind != .image { traits.append(String(format: "%.2f s", media.duration)) }
            if media.size != .zero { traits.append("\(media.size.width)×\(media.size.height)") }
            if media.kind == .video { traits.append(media.hasAudio ? "with sound" : "no sound") }
            if let problem = session.offlineMedia[media.id] { traits.append("OFFLINE: \(problem)") }
            lines.append("- \(media.name) [id \(media.id)]: " + traits.joined(separator: ", "))
        }
        lines.append("Tracks (frames, [start, end)):")
        let tracks = project.videoTracks.enumerated().reversed().map { ($0.element, TrackKind.video) }
            + project.audioTracks.enumerated().map { ($0.element, TrackKind.audio) }
        for (track, kind) in tracks { lines.append(summary(of: track, kind: kind, in: project)) }
        return lines.joined(separator: "\n")
    }

    private static func rate(_ fps: FrameRate) -> String {
        fps.den == 1 ? "\(fps.num) frames" : String(format: "%.3f frames", fps.framesPerSecond)
    }

    private static func selection(_ session: EditorSession) -> String {
        let project = session.project
        guard !session.selection.isEmpty else { return "nothing" }
        var parts: [String] = []
        for id in session.selection.clips.sorted() {
            guard let address = project.address(ofClip: id) else { continue }
            let clip = project[clip: address]
            let track = project[track: address.track]
            parts.append("clip \(id) (\(project.media(clip.mediaID)?.name ?? "?") on \(track.name), [\(clip.start), \(clip.end)))")
        }
        for id in session.selection.transitions.sorted() {
            guard let (_, transition) = project.transition(id) else { continue }
            parts.append("transition \(id) (\(transition.kind.rawValue), \(transition.duration) frames)")
        }
        return parts.isEmpty ? "nothing" : parts.joined(separator: "; ")
    }

    private static func summary(of track: Track, kind: TrackKind, in project: Project) -> String {
        var flags: [String] = []
        if track.muted { flags.append("muted") }
        if track.hidden { flags.append("hidden") }
        if track.locked { flags.append("locked") }
        var line = "\(track.name)" + (flags.isEmpty ? "" : " (\(flags.joined(separator: ", ")))") + ":"
        guard !track.clips.isEmpty else { return line + " empty" }
        let shown = track.clips.prefix(clipsPerTrack).map { clip -> String in
            var text = "\(project.media(clip.mediaID)?.name ?? "?") [\(clip.start), \(clip.end))"
            if clip.sourceIn != .zero { text += String(format: " from %.2fs", clip.sourceIn.seconds) }
            var traits: [String] = []
            if !clip.enabled { traits.append("disabled") }
            if clip.fadeIn > 0 { traits.append("fade in \(clip.fadeIn)") }
            if clip.fadeOut > 0 { traits.append("fade out \(clip.fadeOut)") }
            if kind == .video {
                if clip.opacity != 1 { traits.append(String(format: "opacity %.2f", clip.opacity)) }
                if clip.scale != 1 { traits.append(String(format: "scale %.2f", clip.scale)) }
                if clip.position != .zero { traits.append(String(format: "position %.2f,%.2f", clip.position.x, clip.position.y)) }
                if clip.rotation != 0 { traits.append(String(format: "rotation %.0f°", clip.rotation)) }
                if clip.crop != .none { traits.append("cropped") }
            } else if clip.volume != 0 {
                traits.append(String(format: "%+.1f dB", clip.volume))
            }
            if clip.linkID != nil { traits.append("linked") }
            return text + (traits.isEmpty ? "" : " (\(traits.joined(separator: ", ")))")
        }
        line += " " + shown.joined(separator: "; ")
        if track.clips.count > clipsPerTrack { line += "; … \(track.clips.count - clipsPerTrack) more" }
        if !track.transitions.isEmpty {
            let kinds = Dictionary(grouping: track.transitions, by: \.kind).map { "\($0.value.count) \($0.key == .crossDissolve ? "dissolve" : "dip to black")\($0.value.count == 1 ? "" : "s")" }
            line += " | transitions: " + kinds.sorted().joined(separator: ", ")
        }
        return line
    }
}
