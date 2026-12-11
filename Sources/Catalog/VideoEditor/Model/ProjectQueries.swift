import Foundation

/// Where a track sits: which list, and its index there (0 = V1 or A1).
struct TrackAddress: Hashable, Sendable {
    var kind: TrackKind
    var index: Int
}

/// Where a clip sits: its track and its index among that track's clips.
struct ClipAddress: Hashable, Sendable {
    var track: TrackAddress
    var index: Int
}

/// Unused source on either side of a clip, in timeline frames.
/// Stills have unlimited handles (`Handles.unbounded`).
struct Handles: Equatable, Sendable {
    /// Source frames available before the clip's first frame.
    var head: Int
    /// Source frames available after the clip's last frame.
    var tail: Int
    /// Stands in for a still's infinite extent without risking overflow.
    static let unbounded = 1 << 40
}

/// What a transition could use at one cut.
struct CutHandles: Equatable, Sendable {
    /// The outgoing clip's tail handle.
    var leftTail: Int
    /// The incoming clip's head handle.
    var rightHead: Int
    /// The longest cross dissolve that fits (0 when there are no handles).
    var maxCrossDissolve: Int
    /// The longest dip to black that fits (bounded only by the clips' lengths).
    var maxDipToBlack: Int

    func maxDuration(_ kind: TransitionKind) -> Int {
        kind == .crossDissolve ? maxCrossDissolve : maxDipToBlack
    }
}

extension Project {
    func tracks(_ kind: TrackKind) -> [Track] { kind == .video ? videoTracks : audioTracks }

    subscript(track address: TrackAddress) -> Track {
        get { address.kind == .video ? videoTracks[address.index] : audioTracks[address.index] }
        set {
            if address.kind == .video { videoTracks[address.index] = newValue } else { audioTracks[address.index] = newValue }
        }
    }

    subscript(clip address: ClipAddress) -> Clip {
        get { self[track: address.track].clips[address.index] }
        set { self[track: address.track].clips[address.index] = newValue }
    }

    /// Every track with its address: video bottom to top, then audio.
    var trackAddresses: [TrackAddress] {
        videoTracks.indices.map { TrackAddress(kind: .video, index: $0) }
            + audioTracks.indices.map { TrackAddress(kind: .audio, index: $0) }
    }

    // MARK: Lookup by id

    func address(ofTrack id: String) -> TrackAddress? {
        if let index = videoTracks.firstIndex(where: { $0.id == id }) { return TrackAddress(kind: .video, index: index) }
        if let index = audioTracks.firstIndex(where: { $0.id == id }) { return TrackAddress(kind: .audio, index: index) }
        return nil
    }

    func track(_ id: String) -> Track? { address(ofTrack: id).map { self[track: $0] } }

    func address(ofClip id: String) -> ClipAddress? {
        for address in trackAddresses {
            if let index = self[track: address].clips.firstIndex(where: { $0.id == id }) {
                return ClipAddress(track: address, index: index)
            }
        }
        return nil
    }

    func clip(_ id: String) -> Clip? { address(ofClip: id).map { self[clip: $0] } }

    /// The track holding a clip.
    func track(ofClip id: String) -> Track? { address(ofClip: id).map { self[track: $0.track] } }

    func media(_ id: String) -> MediaRef? { media.first { $0.id == id } }

    func transition(_ id: String) -> (track: TrackAddress, transition: Transition)? {
        for address in trackAddresses {
            if let transition = self[track: address].transitions.first(where: { $0.id == id }) {
                return (address, transition)
            }
        }
        return nil
    }

    // MARK: Timeline questions

    /// One past the last frame of any clip.
    var duration: Int {
        trackAddresses.map { self[track: $0].clips.last?.end ?? 0 }.max() ?? 0
    }

    /// The clips covering `frame`, video bottom to top, then audio.
    func clips(at frame: Int) -> [ClipAddress] {
        trackAddresses.compactMap { address in
            self[track: address].clipIndex(at: frame).map { ClipAddress(track: address, index: $0) }
        }
    }

    /// Every frame where a clip starts or ends, sorted, starting with 0:
    /// what ↑/↓ step through and what the timeline snaps to.
    func cutPoints(kinds: Set<TrackKind> = [.video, .audio]) -> [Int] {
        var points: Set<Int> = [0]
        for address in trackAddresses where kinds.contains(address.kind) {
            for clip in self[track: address].clips {
                points.insert(clip.start)
                points.insert(clip.end)
            }
        }
        return points.sorted()
    }

    /// The ids of the clips linked to `id`, including itself.
    func linkedClips(of id: String) -> [String] {
        guard let clip = clip(id) else { return [] }
        guard let link = clip.linkID else { return [id] }
        return trackAddresses.flatMap { self[track: $0].clips.filter { $0.linkID == link }.map(\.id) }
    }

    /// The unused source around a clip, in timeline frames.
    func handles(of clip: Clip) -> Handles {
        guard let media = media(clip.mediaID) else { return Handles(head: 0, tail: 0) }
        if media.isUnbounded { return Handles(head: Handles.unbounded, tail: Handles.unbounded) }
        let fps = settings.fps
        let head = fps.frame(atSeconds: clip.sourceIn.seconds)
        let tail = fps.frame(atSeconds: media.duration - clip.sourceOut(at: fps).seconds)
        return Handles(head: max(0, head), tail: max(0, tail))
    }

    /// What a transition between two adjacent clips of one track could use,
    /// or nil when they are not adjacent on the same track.
    ///
    /// A transition centred on the cut covers `d / 2` frames of the outgoing
    /// clip and `d - d / 2` of the incoming one. A cross dissolve plays the
    /// incoming clip's head handle under the outgoing clip's last frames and
    /// the outgoing clip's tail handle under the incoming clip's first ones.
    /// Neither may run into a transition at the clips' other ends.
    func cutHandles(left leftID: String, right rightID: String) -> CutHandles? {
        guard let leftAddress = address(ofClip: leftID), let rightAddress = address(ofClip: rightID),
              leftAddress.track == rightAddress.track else { return nil }
        let track = self[track: leftAddress.track]
        let left = track.clips[leftAddress.index], right = track.clips[rightAddress.index]
        guard left.end == right.start else { return nil }
        let leftHandles = handles(of: left), rightHandles = handles(of: right)
        // Room inside each clip, after any transition at its far end.
        let leftRoom = left.duration - (track.transitions.first { $0.rightClip == left.id }?.framesAfterCut ?? 0)
        let rightRoom = right.duration - (track.transitions.first { $0.leftClip == right.id }?.framesBeforeCut ?? 0)
        let before = min(leftRoom, rightHandles.head)
        let after = min(rightRoom, leftHandles.tail)
        // A dissolve that borrows from only one side isn't a dissolve: it needs a handle on each.
        return CutHandles(leftTail: leftHandles.tail, rightHead: rightHandles.head,
                          maxCrossDissolve: before >= 1 && after >= 1 ? Self.longestCentred(before: before, after: after) : 0,
                          maxDipToBlack: Self.longestCentred(before: leftRoom, after: rightRoom))
    }

    /// The longest `d` with `d / 2 <= before` and `d - d / 2 <= after`.
    static func longestCentred(before: Int, after: Int) -> Int {
        let before = max(0, before), after = max(0, after)
        return after >= before + 1 ? 2 * before + 1 : 2 * after
    }

    /// The timeline frames a transition covers.
    func range(of transition: Transition) -> Range<Int>? {
        guard let right = clip(transition.rightClip) else { return nil }
        return transition.range(cut: right.start)
    }
}

extension Track {
    /// The index of the clip covering `frame`.
    func clipIndex(at frame: Int) -> Int? {
        // Clips are sorted and disjoint: binary search on start.
        var low = 0, high = clips.count
        while low < high {
            let mid = (low + high) / 2
            if clips[mid].start <= frame { low = mid + 1 } else { high = mid }
        }
        guard low > 0, clips[low - 1].end > frame else { return nil }
        return low - 1
    }

    /// The gaps between clips inside `bounds`. By default that is the whole
    /// timeline, so the last range runs from the last clip's end to `Int.max`.
    func freeRanges(in bounds: Range<Int> = 0..<Int.max) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var cursor = bounds.lowerBound
        for clip in clips where clip.end > bounds.lowerBound {
            if clip.start >= bounds.upperBound { break }
            if clip.start > cursor { ranges.append(cursor..<clip.start) }
            cursor = max(cursor, clip.end)
        }
        if cursor < bounds.upperBound { ranges.append(cursor..<bounds.upperBound) }
        return ranges
    }

    /// Whether `range` is empty of clips (ignoring those in `except`).
    func isFree(_ range: Range<Int>, except: Set<String> = []) -> Bool {
        !clips.contains { !except.contains($0.id) && $0.range.overlaps(range) }
    }

    func transition(left: String, right: String) -> Transition? {
        transitions.first { $0.leftClip == left && $0.rightClip == right }
    }

    /// Transitions touching a clip at either end.
    func transitions(of clipID: String) -> [Transition] {
        transitions.filter { $0.leftClip == clipID || $0.rightClip == clipID }
    }
}
