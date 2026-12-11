import CoreGraphics
import Foundation

// Pure editing logic for the timeline: snapping, hit-testing zones, and
// the translation of gestures into `EditCommand`s with the same clamping
// the reducer applies, so a drag's live preview lands where the command will.

// MARK: - Snapping

/// Something a dragged edge or the blade snaps to.
struct SnapTarget: Equatable {
    enum Kind: Int, Comparable {
        case playhead = 0
        case clipEdge = 1
        case projectStart = 2
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }

        /// Distances are scaled by this before comparing: the playhead wins
        /// over a clip edge slightly nearer, as in Resolve.
        var weight: Double {
            switch self {
            case .playhead: 0.6
            case .clipEdge: 1
            case .projectStart: 1
            }
        }
    }
    var frame: Int
    var kind: Kind
}

/// The snap targets for one drag, gathered once when it starts.
struct Snapper: Equatable {
    /// How close, in points, an edge must come to snap.
    static let threshold: CGFloat = 9

    /// Sorted by frame; one per frame, the highest priority kept.
    private(set) var targets: [SnapTarget]

    init(targets: [SnapTarget]) {
        var best: [Int: SnapTarget] = [:]
        for target in targets where target.frame >= 0 {
            if let existing = best[target.frame], existing.kind <= target.kind { continue }
            best[target.frame] = target
        }
        self.targets = best.values.sorted { $0.frame < $1.frame }
    }

    /// The playhead, the project start, and every clip edge on every track
    /// except the clips being dragged.
    init(project: Project, playhead: Int?, excluding: Set<String> = []) {
        var targets = [SnapTarget(frame: 0, kind: .projectStart)]
        if let playhead { targets.append(SnapTarget(frame: playhead, kind: .playhead)) }
        for address in project.trackAddresses {
            for clip in project[track: address].clips where !excluding.contains(clip.id) {
                targets.append(SnapTarget(frame: clip.start, kind: .clipEdge))
                targets.append(SnapTarget(frame: clip.end, kind: .clipEdge))
            }
        }
        self.init(targets: targets)
    }

    /// The best target within `threshold` frames of `frame`.
    func snap(_ frame: Double, threshold: Double) -> SnapTarget? {
        // Binary search for the first target at or after frame - threshold.
        var low = 0, high = targets.count
        let lower = frame - threshold
        while low < high {
            let mid = (low + high) / 2
            if Double(targets[mid].frame) < lower { low = mid + 1 } else { high = mid }
        }
        var best: (score: Double, target: SnapTarget)?
        var index = low
        while index < targets.count, Double(targets[index].frame) <= frame + threshold {
            let target = targets[index]
            let score = abs(Double(target.frame) - frame) * target.kind.weight
            if best == nil || score < best!.score || (score == best!.score && target.kind < best!.target.kind) {
                best = (score, target)
            }
            index += 1
        }
        return best?.target
    }

    /// For edges moving together (a dragged clip's head and tail), the
    /// shift that snaps the best one, and its target.
    func snap(edges: [Int], threshold: Double) -> (delta: Int, target: SnapTarget)? {
        var best: (score: Double, delta: Int, target: SnapTarget)?
        for edge in edges {
            guard let target = snap(Double(edge), threshold: threshold) else { continue }
            let score = abs(Double(target.frame - edge)) * target.kind.weight
            if best == nil || score < best!.score { best = (score, target.frame - edge, target) }
        }
        return best.map { ($0.delta, $0.target) }
    }
}

// MARK: - Hit testing

/// Where on a clip the pointer is.
enum ClipZone: Equatable {
    case body
    case headTrim
    case tailTrim
    case fadeIn
    case fadeOut
}

/// Where on a transition band the pointer is.
enum TransitionZone: Equatable {
    case body
    case leftEdge
    case rightEdge
}

enum TimelineHitTesting {
    /// How far inside a clip its trim edges reach.
    static let edgeWidth: CGFloat = 7
    /// The fade handles' size, at the clip's top corners.
    static let fadeHandleSize: CGFloat = 10
    /// Clips narrower than this show no fade handles.
    static let minWidthForHandles: CGFloat = 30
    static let transitionEdgeWidth: CGFloat = 5
    /// A transition band is drawn at least this wide.
    static let minTransitionWidth: CGFloat = 10

    /// The zone of a clip drawn in `rect` (flipped: y grows down) under
    /// `point`, or nil if the point misses it. `fadeIn`/`fadeOut` are the
    /// fades' widths in points.
    static func clipZone(at point: CGPoint, rect: CGRect, fadeIn: CGFloat, fadeOut: CGFloat) -> ClipZone? {
        guard rect.contains(point) else { return nil }
        if rect.width >= minWidthForHandles, point.y < rect.minY + fadeHandleSize + 3 {
            let half = fadeHandleSize / 2 + 2
            let inX = rect.minX + max(fadeIn, half), outX = rect.maxX - max(fadeOut, half)
            if abs(point.x - inX) <= half { return .fadeIn }
            if abs(point.x - outX) <= half { return .fadeOut }
        }
        let edge = min(edgeWidth, rect.width / 3)
        if point.x - rect.minX < edge { return .headTrim }
        if rect.maxX - point.x < edge { return .tailTrim }
        return .body
    }

    /// The band a transition draws over its cut, in a row from `top` to `bottom`.
    static func transitionRect(range: Range<Int>, scale: TimelineScale, top: CGFloat, height: CGFloat) -> CGRect {
        let x0 = CGFloat(scale.x(ofFrame: range.lowerBound)), x1 = CGFloat(scale.x(ofFrame: range.upperBound))
        var rect = CGRect(x: x0, y: top, width: x1 - x0, height: height)
        if rect.width < minTransitionWidth { rect = rect.insetBy(dx: (rect.width - minTransitionWidth) / 2, dy: 0) }
        return rect
    }

    static func transitionZone(at point: CGPoint, rect: CGRect) -> TransitionZone? {
        guard rect.insetBy(dx: -2, dy: 0).contains(point) else { return nil }
        let edge = min(transitionEdgeWidth, rect.width / 3)
        if point.x - rect.minX < edge { return .leftEdge }
        if rect.maxX - point.x < edge { return .rightEdge }
        return .body
    }
}

// MARK: - Gestures → commands

/// A drag of selected clips, planned when it starts.
struct MovePlan: Equatable {
    /// The clips named in the command: the one under the pointer first.
    var ids: [String]
    /// Those clips and every clip linked to them: what moves.
    var group: Set<String>
    /// The clip under the pointer and its track.
    var anchor: String
    var anchorTrack: TrackAddress
    /// The earliest start in the group (how far left it can go).
    var earliestStart: Int
    /// Start and end of every moving clip, for snapping.
    var edges: [Int]
    /// Track indices of the named clips on the anchor's kind of track.
    var trackIndices: [Int]

    init?(project: Project, anchor: String, selection: Set<String>) {
        guard let anchorAddress = project.address(ofClip: anchor) else { return nil }
        let named = selection.contains(anchor) ? selection : [anchor]
        let ordered = [anchor] + named.filter { $0 != anchor }.sorted()
        self.ids = ordered.filter { project.clip($0) != nil }
        self.anchor = anchor
        self.anchorTrack = anchorAddress.track
        self.group = Set(ids.flatMap { project.linkedClips(of: $0) })
        let clips = group.compactMap { project.clip($0) }
        earliestStart = clips.map(\.start).min() ?? 0
        edges = clips.flatMap { [$0.start, $0.end] }
        trackIndices = ids.compactMap { project.address(ofClip: $0) }.filter { $0.track.kind == anchorAddress.track.kind }.map(\.track.index)
    }

    /// The shift clamped so nothing goes before frame 0.
    func clampedDelta(_ requested: Int) -> Int { max(requested, -earliestStart) }

    /// The track change clamped so every named clip stays on an existing track.
    func clampedTrackOffset(_ requested: Int, project: Project) -> Int {
        guard let low = trackIndices.min(), let high = trackIndices.max() else { return 0 }
        let count = project.tracks(anchorTrack.kind).count
        return min(max(requested, -low), count - 1 - high)
    }

    /// Where a moving clip lands: its start and track.
    func destination(of clip: Clip, at address: TrackAddress, delta: Int, trackOffset: Int) -> (start: Int, track: TrackAddress) {
        var track = address
        if ids.contains(clip.id), address.kind == anchorTrack.kind { track.index += trackOffset }
        return (clip.start + delta, track)
    }

    /// The command for dropping the clips `delta` frames and `trackOffset`
    /// tracks from where they were; nil if that changes nothing.
    /// `duplicate` (Option-drag) copies them there instead.
    func command(project: Project, delta requestedDelta: Int, trackOffset requestedOffset: Int,
                 mode: EditMode, duplicate: Bool) -> EditCommand? {
        let delta = clampedDelta(requestedDelta)
        let offset = clampedTrackOffset(requestedOffset, project: project)
        if duplicate { return duplicateCommand(project: project, delta: delta, trackOffset: offset) }
        guard delta != 0 || offset != 0 else { return nil }
        var toTrack: String?
        if offset != 0 {
            let destination = TrackAddress(kind: anchorTrack.kind, index: anchorTrack.index + offset)
            toTrack = project[track: destination].id
        }
        return .moveClips(ids: ids, deltaFrames: delta, toTrack: toTrack, mode: mode)
    }

    /// Copies of the group at their dragged places, as a paste (which, unlike
    /// `duplicateClips`, can land on other tracks).
    private func duplicateCommand(project: Project, delta: Int, trackOffset: Int) -> EditCommand? {
        var placed: [(clip: Clip, track: TrackAddress)] = []
        for address in project.trackAddresses {
            for clip in project[track: address].clips where group.contains(clip.id) {
                let destination = destination(of: clip, at: address, delta: delta, trackOffset: trackOffset)
                var copy = clip
                copy.start = destination.start
                placed.append((copy, destination.track))
            }
        }
        guard let first = placed.map(\.clip.start).min() else { return nil }
        let lowest = Dictionary(grouping: placed, by: \.track.kind).mapValues { $0.map(\.track.index).min()! }
        let copied = placed.map { item -> CopiedClip in
            var clip = item.clip
            clip.start -= first
            return CopiedClip(clip: clip, kind: item.track.kind, trackOffset: item.track.index - lowest[item.track.kind]!)
        }
        let videoTrack = lowest[.video].map { project.videoTracks[$0].id }
        let audioTrack = lowest[.audio].map { project.audioTracks[$0].id }
        return .pasteClips(clips: copied, at: first, videoTrack: videoTrack, audioTrack: audioTrack)
    }
}

enum TimelineGestures {
    /// The frames an edge of `id` may be trimmed to, as the reducer clamps
    /// it: within the media (and its linked clips' media), at least one
    /// frame long, and (unless rippling) not over a neighbour.
    static func trimLimits(project: Project, clip id: String, edge: TrimEdge, ripple: Bool) -> ClosedRange<Int>? {
        guard let primary = project.clip(id) else { return nil }
        let groupIDs = Set(project.linkedClips(of: id))
        var lower = Int.min / 4, upper = Int.max / 4
        for address in project.trackAddresses {
            let track = project[track: address]
            for (index, clip) in track.clips.enumerated() where groupIDs.contains(clip.id) {
                let handles = project.handles(of: clip)
                let previousEnd = track.clips[..<index].last { !groupIDs.contains($0.id) }?.end ?? 0
                let nextStart = track.clips[(index + 1)...].first { !groupIDs.contains($0.id) }?.start
                switch edge {
                case .head:
                    upper = min(upper, clip.duration - 1)
                    lower = max(lower, -handles.head)
                    if !ripple { lower = max(lower, previousEnd - clip.start) }
                case .tail:
                    lower = max(lower, -(clip.duration - 1))
                    upper = min(upper, handles.tail)
                    if !ripple, let nextStart { upper = min(upper, nextStart - clip.end) }
                }
            }
        }
        let base = edge == .head ? primary.start : primary.end
        let low = base + lower, high = base + upper
        return min(low, high)...max(low, high)
    }

    /// The trim command for dragging an edge to `toFrame`, clamped; nil if
    /// the edge wouldn't move.
    static func trimCommand(project: Project, clip id: String, edge: TrimEdge, toFrame: Int, ripple: Bool) -> EditCommand? {
        guard let clip = project.clip(id), let limits = trimLimits(project: project, clip: id, edge: edge, ripple: ripple) else { return nil }
        let frame = min(max(toFrame, limits.lowerBound), limits.upperBound)
        guard frame != (edge == .head ? clip.start : clip.end) else { return nil }
        return .trimClip(id: id, edge: edge, toFrame: frame, ripple: ripple)
    }

    /// The blade's cut: `clip` (and its linked clips) at `frame`, or nil
    /// where the reducer would refuse (at an edge, inside a transition).
    static func splitCommand(project: Project, clip id: String, at frame: Int) -> EditCommand? {
        guard let address = project.address(ofClip: id) else { return nil }
        let clip = project[clip: address]
        guard clip.start < frame, frame < clip.end, !project[track: address.track].locked else { return nil }
        for transition in project[track: address.track].transitions(of: id) {
            if let range = project.range(of: transition), range.contains(frame) { return nil }
        }
        return .splitClips(atFrame: frame, ids: [id])
    }

    /// A fade handle dragged to `frames`, clamped so both fades fit.
    static func fadeCommand(clip: Clip, fadeIn: Bool, frames: Int) -> EditCommand? {
        let other = fadeIn ? clip.fadeOut : clip.fadeIn
        let value = min(max(0, frames), clip.duration - other)
        guard value != (fadeIn ? clip.fadeIn : clip.fadeOut) else { return nil }
        return .setClip(id: clip.id, properties: fadeIn ? ClipProperties(fadeIn: value) : ClipProperties(fadeOut: value))
    }

    /// A transition's length clamped to what its cut allows (at least 2 frames).
    static func clampedTransitionDuration(project: Project, transition id: String, requested: Int) -> Int? {
        guard let (_, transition) = project.transition(id),
              let handles = project.cutHandles(left: transition.leftClip, right: transition.rightClip) else { return nil }
        let maximum = max(1, handles.maxDuration(transition.kind))
        return min(max(2, requested), maximum)
    }

    /// Dragging one edge of a transition band by `deltaFrames` (positive is
    /// right): the band stays centred on its cut, so its length changes twice as much.
    static func transitionCommand(project: Project, transition id: String, edge: TransitionZone, deltaFrames: Int) -> EditCommand? {
        guard let (_, transition) = project.transition(id) else { return nil }
        let change = edge == .leftEdge ? -2 * deltaFrames : 2 * deltaFrames
        guard let duration = clampedTransitionDuration(project: project, transition: id, requested: transition.duration + change),
              duration != transition.duration else { return nil }
        return .setTransition(id: id, duration: duration)
    }

    /// How long media lands on the timeline: all of it (5 s for a still).
    static func defaultDuration(of media: MediaRef, fps: FrameRate) -> Int {
        media.isUnbounded ? fps.nearestFrame(toSeconds: 5) : max(1, fps.frame(atSeconds: media.duration))
    }

    /// Whether media can go on a kind of track.
    static func accepts(_ kind: TrackKind, media: MediaRef) -> Bool {
        kind == .video ? media.hasVideo : media.hasAudio
    }

    /// Media dropped on `track` at `frame`: one clip after another, with
    /// linked audio for video with sound. `insert` pushes later clips right.
    static func dropCommand(project: Project, media ids: [String], track trackID: String, at frame: Int, insert: Bool) -> EditCommand? {
        guard let address = project.address(ofTrack: trackID) else { return nil }
        var commands: [EditCommand] = []
        var at = max(0, frame)
        for id in ids {
            guard let media = project.media(id), accepts(address.kind, media: media) else { continue }
            let duration = defaultDuration(of: media, fps: project.settings.fps)
            var audioTrack: String?
            if address.kind == .video, media.hasAudio, !project.audioTracks.isEmpty {
                audioTrack = project.audioTracks[min(address.index, project.audioTracks.count - 1)].id
            }
            commands.append(.insertClip(mediaID: id, track: trackID, at: at, duration: duration, mode: insert ? .insert : .overwrite,
                                        audioTrack: audioTrack))
            at += duration
        }
        guard !commands.isEmpty else { return nil }
        return commands.count == 1 ? commands[0] : .batch(commands: commands)
    }

    /// The previous or next frame where a clip starts or ends.
    static func adjacentCut(project: Project, from frame: Int, forward: Bool) -> Int? {
        let cuts = project.cutPoints()
        return forward ? cuts.first { $0 > frame } : cuts.last { $0 < frame }
    }

    /// A cut between two adjacent clips of one track.
    struct Cut: Equatable {
        var track: String
        var left: String
        var right: String
        var frame: Int
    }

    /// Every cut on a track: adjacent clips with no gap between them.
    static func cuts(on track: Track) -> [Cut] {
        zip(track.clips, track.clips.dropFirst()).compactMap { left, right in
            left.end == right.start ? Cut(track: track.id, left: left.id, right: right.id, frame: left.end) : nil
        }
    }

    /// Where ⌘T adds transitions: the cuts at either end of the selected
    /// clips, else the cut nearest the playhead (on the target video track,
    /// then any video track, then audio). Cuts that already have a
    /// transition are skipped; linked audio follows through the command.
    static func transitionCuts(project: Project, selection: Set<String>, playhead: Int, targetVideoTrack: String?) -> [Cut] {
        var result: [Cut] = []
        if !selection.isEmpty {
            for address in project.trackAddresses {
                let track = project[track: address]
                for cut in cuts(on: track) where selection.contains(cut.left) || selection.contains(cut.right) {
                    if track.transition(left: cut.left, right: cut.right) == nil, !result.contains(cut) { result.append(cut) }
                }
            }
            // A linked audio cut follows its video's, so don't add it twice.
            let videoLinks = Set(result.compactMap { project.clip($0.left)?.linkID })
            return result.filter { cut in
                guard project.address(ofTrack: cut.track)?.kind == .audio, let link = project.clip(cut.left)?.linkID else { return true }
                return !videoLinks.contains(link)
            }
        }
        var tracks = project.videoTracks
        if let target = targetVideoTrack, let index = tracks.firstIndex(where: { $0.id == target }) {
            tracks.insert(tracks.remove(at: index), at: 0)
        }
        for track in tracks + project.audioTracks where !track.locked {
            let free = cuts(on: track).filter { track.transition(left: $0.left, right: $0.right) == nil }
            if let nearest = free.min(by: { abs($0.frame - playhead) < abs($1.frame - playhead) }) { return [nearest] }
        }
        return []
    }

    /// The default transition (a one-second cross dissolve, or what the cut's
    /// handles allow; a dip to black where there are none) at each cut.
    static func addTransitionCommand(project: Project, cuts: [Cut], kind: TransitionKind? = nil, seconds: Double = 1) -> EditCommand? {
        let wanted = max(2, project.settings.fps.nearestFrame(toSeconds: seconds))
        var commands: [EditCommand] = []
        for cut in cuts {
            guard let handles = project.cutHandles(left: cut.left, right: cut.right) else { continue }
            var chosen = kind ?? .crossDissolve
            if kind == nil, handles.maxCrossDissolve < 2 { chosen = .dipToBlack }
            let duration = min(wanted, handles.maxDuration(chosen))
            guard duration >= 1 else { continue }
            commands.append(.addTransition(track: cut.track, leftClip: cut.left, rightClip: cut.right, kind: chosen, duration: duration))
        }
        guard !commands.isEmpty else { return nil }
        return commands.count == 1 ? commands[0] : .batch(commands: commands)
    }

    /// ⌘L: unlink when any selected clip is linked, else link the selection.
    static func linkCommand(project: Project, selection: Set<String>) -> EditCommand? {
        let ids = selection.sorted().filter { project.clip($0) != nil }
        guard !ids.isEmpty else { return nil }
        if ids.contains(where: { project.clip($0)?.linkID != nil }) { return .unlink(ids: ids) }
        return ids.count >= 2 ? .link(ids: ids) : nil
    }

    /// Enable or disable the selected clips: all disabled when any is enabled.
    static func toggleEnabledCommand(project: Project, selection: Set<String>) -> EditCommand? {
        let clips = selection.sorted().compactMap { project.clip($0) }
        guard !clips.isEmpty else { return nil }
        let enable = clips.allSatisfy { !$0.enabled }
        let commands = clips.map { EditCommand.setClip(id: $0.id, properties: ClipProperties(enabled: enable)) }
        return commands.count == 1 ? commands[0] : .batch(commands: commands)
    }

    /// The clips whose drawn rects meet a marquee spanning `frames` and rows `tracks`.
    static func marqueeSelection(project: Project, frames: Range<Int>, tracks: Set<String>) -> Set<String> {
        var result = Set<String>()
        for address in project.trackAddresses {
            let track = project[track: address]
            guard tracks.contains(track.id) else { continue }
            for index in TimelineCulling.visibleRange(of: track.clips, in: frames) { result.insert(track.clips[index].id) }
        }
        return result
    }

    /// ⇧-click: every clip on the tracks spanned by the anchor and the
    /// clicked clip, between them in time.
    static func rangeSelection(project: Project, from anchor: String, to clicked: String) -> Set<String> {
        guard let a = project.address(ofClip: anchor), let b = project.address(ofClip: clicked) else { return [clicked] }
        let first = project[clip: a], second = project[clip: b]
        let frames = min(first.start, second.start)..<max(first.end, second.end)
        let layoutOrder = project.videoTracks.reversed().map(\.id) + project.audioTracks.map(\.id)
        let ia = layoutOrder.firstIndex(of: project[track: a.track].id)!, ib = layoutOrder.firstIndex(of: project[track: b.track].id)!
        let tracks = Set(layoutOrder[min(ia, ib)...max(ia, ib)])
        return marqueeSelection(project: project, frames: frames, tracks: tracks)
    }
}
