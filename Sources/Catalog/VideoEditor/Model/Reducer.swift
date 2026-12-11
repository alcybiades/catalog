import Foundation

/// Why a command was refused, worded for whoever sent it (a person or an
/// agent): what was wrong, and what would be valid instead.
struct EditError: Error, LocalizedError, Equatable, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A command's outcome: the new project and what changed in it.
struct EditResult: Sendable {
    let project: Project
    let diff: ProjectDiff
    /// Ids of new media, tracks, clips and transitions, in project order.
    var created: [String] { diff.created }
    /// Ids of things that still exist but changed (moved, trimmed, re-pointed…).
    var changed: [String] { diff.changedIDs }
    /// Ids of things that no longer exist.
    var removed: [String] { diff.removedIDs }
}

/// The reducer: the only way a project changes. Pure apart from minting
/// UUIDs for new things; throws `EditError` and leaves nothing half-done.
func apply(_ command: EditCommand, to project: Project) throws -> Project {
    var editor = ProjectEditor(project)
    try editor.run(command)
    return editor.project
}

extension Project {
    /// Applies a command and reports what it created, changed and removed.
    func applying(_ command: EditCommand) throws -> EditResult {
        let new = try apply(command, to: self)
        return EditResult(project: new, diff: ProjectDiff(from: self, to: new))
    }
}

/// A project being edited by one command. Each operation checks its inputs
/// and throws before mutating; `normalize()` then restores the invariants
/// every edit relies on (sorted clips, live links, transitions that fit).
private struct ProjectEditor {
    var project: Project
    init(_ project: Project) { self.project = project }

    private var fps: FrameRate { project.settings.fps }
    private static func newID() -> String { UUID().uuidString }

    mutating func run(_ command: EditCommand) throws {
        switch command {
        case .importMedia(let media): try importMedia(media)
        case .removeMedia(let ids): try removeMedia(ids)
        case .relinkMedia(let media): try relinkMedia(media)
        case .addTrack(let kind, let at): try addTrack(kind, at: at)
        case .removeTrack(let id): try removeTrack(id)
        case .setTrack(let id, let properties): try setTrack(id, properties)
        case .insertClip(let mediaID, let track, let at, let sourceIn, let duration, let mode, let withLinkedAudio, let audioTrack):
            try insertClip(mediaID: mediaID, track: track, at: at, sourceIn: sourceIn, duration: duration,
                           mode: mode, withLinkedAudio: withLinkedAudio, audioTrack: audioTrack)
        case .moveClips(let ids, let delta, let toTrack, let mode): try moveClips(ids, delta: delta, toTrack: toTrack, mode: mode)
        case .trimClip(let id, let edge, let toFrame, let ripple): try trimClip(id, edge: edge, toFrame: toFrame, ripple: ripple)
        case .splitClips(let frame, let ids): try splitClips(at: frame, ids: ids)
        case .deleteClips(let ids, let ripple): try deleteClips(ids, ripple: ripple)
        case .duplicateClips(let ids, let at): try duplicateClips(ids, at: at)
        case .pasteClips(let clips, let at, let videoTrack, let audioTrack):
            try pasteClips(clips, at: at, videoTrack: videoTrack, audioTrack: audioTrack)
        case .setClip(let id, let properties): try setClip(id, properties)
        case .link(let ids): try link(ids)
        case .unlink(let ids): try unlink(ids)
        case .addTransition(let track, let left, let right, let kind, let duration, let withLinkedAudio):
            try addTransition(track: track, left: left, right: right, kind: kind, duration: duration, withLinkedAudio: withLinkedAudio)
        case .setTransition(let id, let kind, let duration): try setTransition(id, kind: kind, duration: duration)
        case .removeTransition(let id): try removeTransition(id)
        case .setSettings(let width, let height, let fps): try setSettings(width: width, height: height, fps: fps)
        case .batch(let commands):
            for (index, command) in commands.enumerated() {
                do { try run(command) } catch let error as EditError {
                    throw EditError("batch command \(index) (\(command.op)) failed, so none were applied: \(error.message)")
                }
            }
            return
        }
        try normalize()
    }

    // MARK: Media

    private mutating func importMedia(_ refs: [MediaRef]) throws {
        for ref in refs {
            if project.media.contains(where: { $0.path == ref.path }) { continue }
            if project.media.contains(where: { $0.id == ref.id }) {
                throw EditError("media id \(ref.id) is already in the pool for another file; give the new media its own id")
            }
            guard ref.duration >= 0, ref.kind == .image || ref.duration > 0 else {
                throw EditError("media \(ref.name) has no duration; probe it with MediaLibrary before importing")
            }
            project.media.append(ref)
        }
    }

    private mutating func removeMedia(_ ids: [String]) throws {
        for id in ids { _ = try media(id) }
        let doomed = Set(ids)
        for address in project.trackAddresses {
            let track = project[track: address]
            if track.locked, track.clips.contains(where: { doomed.contains($0.mediaID) }) {
                throw EditError("track \(track.name) is locked and uses this media; unlock it first")
            }
            project[track: address].clips.removeAll { doomed.contains($0.mediaID) }
        }
        project.media.removeAll { doomed.contains($0.id) }
    }

    private mutating func relinkMedia(_ ref: MediaRef) throws {
        guard let index = project.media.firstIndex(where: { $0.id == ref.id }) else {
            throw EditError("no media with id \(ref.id) to relink; media ids: \(mediaIDList)")
        }
        project.media[index] = ref
    }

    // MARK: Tracks

    private mutating func addTrack(_ kind: TrackKind, at index: Int?) throws {
        let count = project.tracks(kind).count
        let index = index ?? count
        guard (0...count).contains(index) else {
            throw EditError("track index \(index) is out of range; \(kind) tracks go at 0...\(count)")
        }
        let track = Track(name: nextTrackName(kind))
        if kind == .video { project.videoTracks.insert(track, at: index) } else { project.audioTracks.insert(track, at: index) }
    }

    private func nextTrackName(_ kind: TrackKind) -> String {
        let prefix = kind == .video ? "V" : "A"
        let names = Set(project.tracks(kind).map(\.name))
        var number = project.tracks(kind).count + 1
        while names.contains("\(prefix)\(number)") { number += 1 }
        return "\(prefix)\(number)"
    }

    private mutating func removeTrack(_ id: String) throws {
        let address = try unlockedTrack(id)
        if address.kind == .video { project.videoTracks.remove(at: address.index) } else { project.audioTracks.remove(at: address.index) }
    }

    private mutating func setTrack(_ id: String, _ properties: TrackProperties) throws {
        let address = try track(id)
        if let name = properties.name {
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw EditError("a track name can't be empty") }
            project[track: address].name = name
        }
        if let muted = properties.muted { project[track: address].muted = muted }
        if let hidden = properties.hidden {
            guard address.kind == .video else { throw EditError("only video tracks hide; mute audio track \(project[track: address].name) instead") }
            project[track: address].hidden = hidden
        }
        if let locked = properties.locked { project[track: address].locked = locked }
    }

    // MARK: Placing clips

    private mutating func insertClip(mediaID: String, track trackID: String, at: Int, sourceIn: RationalTime?, duration: Int?,
                                     mode: EditMode, withLinkedAudio: Bool, audioTrack: String?) throws {
        let media = try media(mediaID)
        let target = try unlockedTrack(trackID)
        guard at >= 0 else { throw EditError("frame \(at) is before the start; clips go at frame 0 or later") }
        if target.kind == .video, !media.hasVideo {
            throw EditError("\(media.name) has no picture; put it on an audio track")
        }
        if target.kind == .audio, !media.hasAudio {
            throw EditError("\(media.name) has no sound; put it on a video track")
        }
        let sourceIn = media.isUnbounded ? .zero : (sourceIn ?? .zero)
        let available = availableFrames(media, from: sourceIn)
        guard available >= 1 else {
            throw EditError("sourceIn \(sourceIn.seconds)s is at or past the end of \(media.name) (\(media.duration)s)")
        }
        let defaultStill = fps.nearestFrame(toSeconds: 5)
        let duration = duration ?? (media.isUnbounded ? defaultStill : available)
        guard duration >= 1 else { throw EditError("duration must be at least 1 frame") }
        guard duration <= available else {
            throw EditError("duration \(duration) runs past the end of \(media.name): \(available) frames remain after sourceIn")
        }

        var placements = [(target, Clip(id: Self.newID(), mediaID: mediaID, start: at, duration: duration, sourceIn: sourceIn))]
        if target.kind == .video, withLinkedAudio, media.hasAudio {
            let audio = try linkedAudioTrack(for: target, named: audioTrack)
            let link = Self.newID()
            placements[0].1.linkID = link
            placements.append((audio, Clip(id: Self.newID(), mediaID: mediaID, start: at, duration: duration, sourceIn: sourceIn, linkID: link)))
        }
        try place(placements, mode: mode)
    }

    /// The audio track that a video clip's sound goes to: the one named, or
    /// the one at the video track's index, else A1 (made if there is none).
    private mutating func linkedAudioTrack(for video: TrackAddress, named id: String?) throws -> TrackAddress {
        if let id {
            let address = try unlockedTrack(id)
            guard address.kind == .audio else { throw EditError("audioTrack must be an audio track; \(project[track: address].name) is video") }
            return address
        }
        if project.audioTracks.isEmpty { project.audioTracks.append(Track(name: nextTrackName(.audio))) }
        let address = TrackAddress(kind: .audio, index: video.index < project.audioTracks.count ? video.index : 0)
        try requireUnlocked(address)
        return address
    }

    /// Puts clips on their tracks: overwriting what they cover, or first
    /// pushing everything from the earliest of them on right by their span.
    private mutating func place(_ placements: [(TrackAddress, Clip)], mode: EditMode) throws {
        guard let first = placements.map(\.1.start).min(), let last = placements.map(\.1.end).max() else { return }
        for (address, _) in placements { try requireUnlocked(address) }
        var linkMap: [String: String] = [:]
        switch mode {
        case .overwrite:
            for (address, clip) in placements { clear(clip.range, on: address, linkMap: &linkMap) }
        case .insert:
            let tracks = rippleTracks(seed: Set(placements.map(\.0)), from: first)
            for address in tracks { splitStraddling(first, on: address, linkMap: &linkMap) }
            shift(from: first, by: last - first, on: tracks)
        }
        for (address, clip) in placements { insertSorted(clip, on: address) }
    }

    private mutating func moveClips(_ ids: [String], delta: Int, toTrack: String?, mode: EditMode) throws {
        guard let firstID = ids.first else { throw EditError("moveClips needs at least one clip id") }
        let named = Set(ids)
        let group = try linkGroup(ids)
        let firstAddress = try clip(firstID)
        var trackOffset = 0
        var offsetKind = firstAddress.track.kind
        if let toTrack {
            let destination = try unlockedTrack(toTrack)
            guard destination.kind == firstAddress.track.kind else {
                throw EditError("can't move \(firstAddress.track.kind) clips to \(destination.kind) track \(project[track: destination].name)")
            }
            trackOffset = destination.index - firstAddress.track.index
            offsetKind = destination.kind
        }
        var moving: [(from: ClipAddress, to: TrackAddress, clip: Clip)] = []
        for address in group {
            try requireUnlocked(address.track)
            var clip = project[clip: address]
            var destination = address.track
            if named.contains(clip.id), address.track.kind == offsetKind {
                destination.index += trackOffset
                guard destination.index >= 0, destination.index < project.tracks(destination.kind).count else {
                    throw EditError("moving \(trackOffset > 0 ? "up" : "down") \(abs(trackOffset)) puts clip \(clip.id) on a \(destination.kind) track that doesn't exist; add a track first")
                }
                try requireUnlocked(destination)
            }
            clip.start += delta
            guard clip.start >= 0 else {
                throw EditError("moving by \(delta) puts clip \(clip.id) before frame 0; the smallest allowed deltaFrames is \(delta - clip.start)")
            }
            moving.append((address, destination, clip))
        }
        // Transitions between two moving clips that stay together travel with them.
        let movingIDs = Set(moving.map(\.clip.id))
        let destinationOf = Dictionary(uniqueKeysWithValues: moving.map { ($0.clip.id, $0.to) })
        var carried: [(TrackAddress, Transition)] = []
        for address in project.trackAddresses {
            for transition in project[track: address].transitions
            where movingIDs.contains(transition.leftClip) && movingIDs.contains(transition.rightClip)
                && destinationOf[transition.leftClip] == destinationOf[transition.rightClip] {
                carried.append((destinationOf[transition.leftClip]!, transition))
            }
            project[track: address].clips.removeAll { movingIDs.contains($0.id) }
            project[track: address].transitions.removeAll { movingIDs.contains($0.leftClip) || movingIDs.contains($0.rightClip) }
        }
        try place(moving.map { ($0.to, $0.clip) }, mode: mode)
        for (address, transition) in carried { project[track: address].transitions.append(transition) }
    }

    private mutating func duplicateClips(_ ids: [String], at: Int?) throws {
        let group = try linkGroup(ids)
        guard let first = group.map({ project[clip: $0].start }).min(),
              let last = group.map({ project[clip: $0].end }).max() else { throw EditError("duplicateClips needs at least one clip id") }
        let at = at ?? last
        guard at >= 0 else { throw EditError("frame \(at) is before the start; duplicates go at frame 0 or later") }
        var idMap: [String: String] = [:], linkMap: [String: String] = [:]
        var placements: [(TrackAddress, Clip)] = []
        for address in group {
            var clip = project[clip: address]
            idMap[clip.id] = Self.newID()
            clip.id = idMap[clip.id]!
            clip.start += at - first
            clip.linkID = clip.linkID.map { old in linkMap[old] ?? { linkMap[old] = Self.newID(); return linkMap[old]! }() }
            placements.append((address.track, clip))
        }
        let copiedTransitions = project.trackAddresses.flatMap { address in
            project[track: address].transitions.compactMap { transition -> (TrackAddress, Transition)? in
                guard let left = idMap[transition.leftClip], let right = idMap[transition.rightClip] else { return nil }
                return (address, Transition(id: Self.newID(), kind: transition.kind, duration: transition.duration, leftClip: left, rightClip: right))
            }
        }
        try place(placements, mode: .overwrite)
        for (address, transition) in copiedTransitions { project[track: address].transitions.append(transition) }
    }

    private mutating func pasteClips(_ copied: [CopiedClip], at: Int, videoTrack: String?, audioTrack: String?) throws {
        guard !copied.isEmpty else { throw EditError("nothing to paste") }
        guard at >= 0 else { throw EditError("frame \(at) is before the start; paste at frame 0 or later") }
        let videoBase = try videoTrack.map { try trackOfKind($0, .video).index } ?? 0
        let audioBase = try audioTrack.map { try trackOfKind($0, .audio).index } ?? 0
        var linkMap: [String: String] = [:]
        var placements: [(TrackAddress, Clip)] = []
        for item in copied {
            let media = try media(item.clip.mediaID)
            var clip = item.clip
            guard clip.duration >= 1, clip.start >= 0 else { throw EditError("pasted clip \(clip.id) needs start ≥ 0 and duration ≥ 1") }
            guard media.isUnbounded || clip.duration <= availableFrames(media, from: clip.sourceIn) else {
                throw EditError("pasted clip \(clip.id) runs past the end of \(media.name)")
            }
            let index = (item.kind == .video ? videoBase : audioBase) + item.trackOffset
            while project.tracks(item.kind).count <= index {
                let track = Track(name: nextTrackName(item.kind))
                if item.kind == .video { project.videoTracks.append(track) } else { project.audioTracks.append(track) }
            }
            clip.id = Self.newID()
            clip.start += at
            clip.linkID = clip.linkID.map { old in linkMap[old] ?? { linkMap[old] = Self.newID(); return linkMap[old]! }() }
            placements.append((TrackAddress(kind: item.kind, index: index), clip))
        }
        try place(placements, mode: .overwrite)
    }

    // MARK: Trimming and splitting

    private mutating func trimClip(_ id: String, edge: TrimEdge, toFrame: Int, ripple: Bool) throws {
        let primary = project[clip: try clip(id)]
        let group = try linkGroup([id])
        for address in group { try requireUnlocked(address.track) }
        let requested = toFrame - (edge == .head ? primary.start : primary.end)
        // Every linked clip trims by the same amount, so the tightest limit wins.
        var lower = Int.min, upper = Int.max
        let groupIDs = Set(group.map { project[clip: $0].id })
        for address in group {
            let clip = project[clip: address]
            let track = project[track: address.track]
            let handles = project.handles(of: clip)
            let previousEnd = track.clips[..<address.index].last { !groupIDs.contains($0.id) }?.end ?? 0
            let nextStart = track.clips[(address.index + 1)...].first { !groupIDs.contains($0.id) }?.start ?? Int.max
            switch edge {
            case .head:
                upper = min(upper, clip.duration - 1)
                lower = max(lower, -handles.head)
                if !ripple { lower = max(lower, previousEnd - clip.start) }
            case .tail:
                lower = max(lower, -(clip.duration - 1))
                upper = min(upper, handles.tail)
                if !ripple, nextStart != Int.max { upper = min(upper, nextStart - clip.end) }
            }
        }
        var delta = min(max(requested, lower), upper)
        if ripple {
            // A rippled trim moves the clip's end, and everything after it with it.
            // Shortening pulls that material left, as far as every rippled track has room.
            let from = primary.end
            let tracks = rippleTracks(seed: Set(group.map(\.track)), from: from)
            var endDelta = edge == .head ? -delta : delta
            if endDelta < 0 { endDelta = max(endDelta, -roomToShiftLeft(from: from, on: tracks, except: groupIDs)) }
            delta = edge == .head ? -endDelta : endDelta
            shift(from: from, by: endDelta, on: tracks, except: groupIDs)
        }
        guard delta != 0 else { return }
        for address in group {
            var clip = project[clip: address]
            switch edge {
            case .head:
                clip.sourceIn = advance(clip.sourceIn, of: clip.mediaID, by: delta)
                clip.duration -= delta
                if !ripple { clip.start += delta }
            case .tail:
                clip.duration += delta
            }
            project[clip: address] = clip
        }
    }

    private mutating func splitClips(at frame: Int, ids: [String]?) throws {
        var targets: [ClipAddress]
        if let ids {
            for id in ids {
                let clip = project[clip: try clip(id)]
                guard clip.start < frame, frame < clip.end else {
                    throw EditError("frame \(frame) isn't inside clip \(id) (frames \(clip.start)..<\(clip.end)); split at a frame strictly between its first and last")
                }
            }
            targets = try linkGroup(ids).filter { project[clip: $0].start < frame && frame < project[clip: $0].end }
            for address in targets { try requireUnlocked(address.track) }
        } else {
            targets = project.clips(at: frame).filter { !project[track: $0.track].locked && project[clip: $0].start < frame }
            guard !targets.isEmpty else { throw EditError("no clip on an unlocked track spans frame \(frame), so there is nothing to split") }
        }
        for address in targets {
            let track = project[track: address.track]
            let clip = project[clip: address]
            for transition in track.transitions(of: clip.id) {
                if let range = project.range(of: transition), range.contains(frame) {
                    throw EditError("frame \(frame) is inside transition \(transition.id) (frames \(range.lowerBound)..<\(range.upperBound)) on \(track.name); split outside it or remove the transition")
                }
            }
        }
        var linkMap: [String: String] = [:]
        // Splitting adds a clip after each target; go right to left per track so addresses stay valid.
        for address in targets.sorted(by: { $0.index > $1.index }) {
            split(at: address, frame: frame, linkMap: &linkMap)
        }
    }

    private mutating func deleteClips(_ ids: [String], ripple: Bool) throws {
        let group = try linkGroup(ids)
        for address in group { try requireUnlocked(address.track) }
        let doomed = Set(group.map { project[clip: $0].id })
        let tracks = Set(group.map(\.track))
        let ranges = Self.merged(group.map { project[clip: $0].range })
        for address in project.trackAddresses { project[track: address].clips.removeAll { doomed.contains($0.id) } }
        guard ripple else { return }
        for range in ranges.reversed() {
            let rippled = rippleTracks(seed: tracks, from: range.upperBound)
            let room = roomToShiftLeft(from: range.upperBound, on: rippled, except: [])
            shift(from: range.upperBound, by: -min(range.count, room), on: rippled)
        }
    }

    // MARK: Clip properties and links

    private mutating func setClip(_ id: String, _ properties: ClipProperties) throws {
        let address = try clip(id)
        try requireUnlocked(address.track)
        var clip = project[clip: address]
        if let enabled = properties.enabled { clip.enabled = enabled }
        if let volume = properties.volume {
            guard (-96...24).contains(volume) else { throw EditError("volume \(volume) dB is out of range; use -96...24 dB (0 = unchanged)") }
            clip.volume = volume
        }
        if let fadeIn = properties.fadeIn { clip.fadeIn = fadeIn }
        if let fadeOut = properties.fadeOut { clip.fadeOut = fadeOut }
        guard clip.fadeIn >= 0, clip.fadeOut >= 0, clip.fadeIn + clip.fadeOut <= clip.duration else {
            throw EditError("fades of \(clip.fadeIn) in and \(clip.fadeOut) out don't fit clip \(id): each must be ≥ 0 and together at most its \(clip.duration) frames")
        }
        if let opacity = properties.opacity {
            guard (0...1).contains(opacity) else { throw EditError("opacity \(opacity) is out of range; use 0...1") }
            clip.opacity = opacity
        }
        if let crop = properties.crop {
            let sides = [crop.left, crop.top, crop.right, crop.bottom]
            guard sides.allSatisfy({ (0..<1).contains($0) }), crop.left + crop.right < 1, crop.top + crop.bottom < 1 else {
                throw EditError("crop \(crop) is invalid; each side is a fraction 0..<1 of the source, and left+right and top+bottom must stay below 1")
            }
            clip.crop = crop
        }
        if let position = properties.position {
            guard position.x.isFinite, position.y.isFinite, abs(position.x) <= 10, abs(position.y) <= 10 else {
                throw EditError("position must be finite fractions of the frame, within -10...10")
            }
            clip.position = position
        }
        if let scale = properties.scale {
            guard scale > 0, scale <= 100 else { throw EditError("scale \(scale) is out of range; use more than 0 and up to 100 (1 = fit)") }
            clip.scale = scale
        }
        if let rotation = properties.rotation {
            guard rotation.isFinite else { throw EditError("rotation must be a finite number of degrees") }
            clip.rotation = rotation
        }
        project[clip: address] = clip
    }

    private mutating func link(_ ids: [String]) throws {
        let group = try linkGroup(ids)
        guard group.count >= 2 else { throw EditError("link needs at least two clips") }
        for address in group { try requireUnlocked(address.track) }
        let link = Self.newID()
        for address in group { project[clip: address].linkID = link }
    }

    private mutating func unlink(_ ids: [String]) throws {
        for id in ids {
            let address = try clip(id)
            try requireUnlocked(address.track)
            project[clip: address].linkID = nil
        }
    }

    // MARK: Transitions

    private mutating func addTransition(track trackID: String, left: String, right: String, kind: TransitionKind,
                                        duration: Int, withLinkedAudio: Bool) throws {
        let address = try unlockedTrack(trackID)
        guard duration >= 1 else { throw EditError("a transition lasts at least 1 frame") }
        try addTransition(on: address, left: left, right: right, kind: kind, duration: duration)
        guard withLinkedAudio, address.kind == .video, kind == .crossDissolve,
              let leftLink = project.clip(left)?.linkID, let rightLink = project.clip(right)?.linkID else { return }
        // The sound that came with the clips crossfades with the picture, where it is adjacent too.
        for audio in project.audioTracks.indices.map({ TrackAddress(kind: .audio, index: $0) }) where !project[track: audio].locked {
            let clips = project[track: audio].clips
            guard let l = clips.first(where: { $0.linkID == leftLink }), let r = clips.first(where: { $0.linkID == rightLink }),
                  l.end == r.start, project[track: audio].transition(left: l.id, right: r.id) == nil,
                  let available = project.cutHandles(left: l.id, right: r.id)?.maxCrossDissolve, available >= 1 else { continue }
            project[track: audio].transitions.append(Transition(id: Self.newID(), kind: kind, duration: min(duration, available), leftClip: l.id, rightClip: r.id))
        }
    }

    private mutating func addTransition(on address: TrackAddress, left: String, right: String, kind: TransitionKind, duration: Int) throws {
        let track = project[track: address]
        guard let l = track.clips.first(where: { $0.id == left }), let r = track.clips.first(where: { $0.id == right }) else {
            throw EditError("leftClip and rightClip must both be clips on track \(track.name)")
        }
        guard l.end == r.start else {
            throw EditError("clips aren't adjacent: \(left) ends at \(l.end) but \(right) starts at \(r.start); a transition goes on a cut where one ends as the next starts")
        }
        if let existing = track.transition(left: left, right: right) {
            throw EditError("that cut already has transition \(existing.id); change it with setTransition")
        }
        let handles = project.cutHandles(left: left, right: right)!
        let available = handles.maxDuration(kind)
        guard available >= 1 else {
            throw EditError(kind == .crossDissolve
                ? "no handles for a cross dissolve: the outgoing clip has \(handles.leftTail) unused frames after its end and the incoming \(handles.rightHead) before its start, and it needs at least 1 on each side; trim the clips' ends inward first, or use dipToBlack"
                : "the clips are too short for a transition here")
        }
        project[track: address].transitions.append(Transition(id: Self.newID(), kind: kind, duration: min(duration, available), leftClip: left, rightClip: right))
    }

    private mutating func setTransition(_ id: String, kind: TransitionKind?, duration: Int?) throws {
        guard let (address, transition) = project.transition(id) else {
            throw EditError("no transition with id \(id)")
        }
        try requireUnlocked(address)
        var updated = transition
        if let kind { updated.kind = kind }
        if let duration {
            guard duration >= 1 else { throw EditError("a transition lasts at least 1 frame; remove it with removeTransition instead") }
            updated.duration = duration
        }
        let available = project.cutHandles(left: transition.leftClip, right: transition.rightClip)?.maxDuration(updated.kind) ?? 0
        guard available >= 1 else { throw EditError("no handles at this cut for a \(updated.kind.rawValue); trim the clips' ends inward first") }
        updated.duration = min(updated.duration, available)
        let index = project[track: address].transitions.firstIndex { $0.id == id }!
        project[track: address].transitions[index] = updated
    }

    private mutating func removeTransition(_ id: String) throws {
        guard let (address, _) = project.transition(id) else { throw EditError("no transition with id \(id)") }
        try requireUnlocked(address)
        project[track: address].transitions.removeAll { $0.id == id }
    }

    // MARK: Settings

    private mutating func setSettings(width: Int?, height: Int?, fps newFPS: FrameRate?) throws {
        for (name, value) in [("width", width), ("height", height)] {
            if let value, !(16...16384).contains(value) || value % 2 != 0 {
                throw EditError("\(name) \(value) is invalid; use an even number of pixels from 16 to 16384")
            }
        }
        if let width { project.settings.width = width }
        if let height { project.settings.height = height }
        guard let newFPS, newFPS != fps else { return }
        guard FrameRate.standard.contains(newFPS) else {
            throw EditError("frame rate \(newFPS) isn't supported; use one of \(FrameRate.standard.map(\.description).joined(separator: ", "))")
        }
        let ratio = newFPS.framesPerSecond / fps.framesPerSecond
        func convert(_ frame: Int) -> Int { Int((Double(frame) * ratio).rounded()) }
        for address in project.trackAddresses {
            project[track: address].clips = project[track: address].clips.map { clip in
                var clip = clip
                let end = convert(clip.end)
                clip.start = convert(clip.start)
                clip.duration = max(1, end - clip.start)
                clip.fadeIn = convert(clip.fadeIn)
                clip.fadeOut = convert(clip.fadeOut)
                return clip
            }
            project[track: address].transitions = project[track: address].transitions.map { transition in
                var transition = transition
                transition.duration = max(1, convert(transition.duration))
                return transition
            }
        }
        project.settings.fps = newFPS
    }

    // MARK: Invariants

    /// Restores what every edit may disturb, and refuses a broken result.
    private mutating func normalize() throws {
        var linkCounts: [String: Int] = [:]
        for address in project.trackAddresses {
            project[track: address].clips.sort { $0.start < $1.start }
            let track = project[track: address]
            for (index, clip) in track.clips.enumerated() {
                guard clip.duration >= 1, clip.start >= 0 else {
                    throw EditError("clip \(clip.id) on \(track.name) would be \(clip.duration < 1 ? "shorter than a frame" : "before frame 0")")
                }
                if index > 0, track.clips[index - 1].end > clip.start {
                    throw EditError("clips \(track.clips[index - 1].id) and \(clip.id) would overlap on \(track.name)")
                }
                if let link = clip.linkID { linkCounts[link, default: 0] += 1 }
            }
        }
        for address in project.trackAddresses {
            for index in project[track: address].clips.indices {
                var clip = project[track: address].clips[index]
                if let link = clip.linkID, linkCounts[link, default: 0] < 2 { clip.linkID = nil }
                clip.fadeIn = min(max(0, clip.fadeIn), clip.duration)
                clip.fadeOut = min(max(0, clip.fadeOut), clip.duration - clip.fadeIn)
                project[track: address].clips[index] = clip
            }
            normalizeTransitions(on: address)
        }
    }

    /// Drops transitions whose cut is gone and shortens those whose handles
    /// shrank, left to right so each sees its neighbours' final length.
    private mutating func normalizeTransitions(on address: TrackAddress) {
        let track = project[track: address]
        let position = Dictionary(uniqueKeysWithValues: track.clips.enumerated().map { ($1.id, $0) })
        var seen: Set<String> = []
        let ordered = track.transitions
            .filter { transition in
                guard let l = position[transition.leftClip], let r = position[transition.rightClip], r == l + 1,
                      track.clips[l].end == track.clips[r].start else { return false }
                return seen.insert(transition.leftClip).inserted
            }
            .sorted { position[$0.leftClip]! < position[$1.leftClip]! }
        project[track: address].transitions = []
        for var transition in ordered {
            let available = project.cutHandles(left: transition.leftClip, right: transition.rightClip)?.maxDuration(transition.kind) ?? 0
            guard available >= 1 else { continue }
            transition.duration = min(transition.duration, available)
            project[track: address].transitions.append(transition)
        }
    }

    // MARK: Building blocks

    /// Frees `range` on a track: clips inside go, clips across its edges are
    /// trimmed back, and a clip spanning it is split around it.
    private mutating func clear(_ range: Range<Int>, on address: TrackAddress, linkMap: inout [String: String]) {
        if let index = project[track: address].clipIndex(at: range.lowerBound),
           project[track: address].clips[index].start < range.lowerBound, project[track: address].clips[index].end > range.upperBound {
            split(at: ClipAddress(track: address, index: index), frame: range.upperBound, linkMap: &linkMap)
        }
        var clips: [Clip] = []
        for var clip in project[track: address].clips {
            guard clip.range.overlaps(range) else { clips.append(clip); continue }
            if clip.start < range.lowerBound {
                clip.duration = range.lowerBound - clip.start
                clips.append(clip)
            } else if clip.end > range.upperBound {
                let cut = range.upperBound - clip.start
                clip.sourceIn = advance(clip.sourceIn, of: clip.mediaID, by: cut)
                clip.start = range.upperBound
                clip.duration -= cut
                clips.append(clip)
            }
        }
        project[track: address].clips = clips
    }

    /// Splits one clip in two at `frame` (strictly inside it). The right part
    /// gets a new id, keeps the fade out and the transition after the clip,
    /// and is linked to the right parts of the clips it was linked to.
    private mutating func split(at address: ClipAddress, frame: Int, linkMap: inout [String: String]) {
        var left = project[clip: address]
        var right = left
        right.id = Self.newID()
        right.start = frame
        right.duration = left.end - frame
        right.sourceIn = advance(left.sourceIn, of: left.mediaID, by: frame - left.start)
        right.fadeIn = 0
        right.linkID = left.linkID.map { old in linkMap[old] ?? { linkMap[old] = Self.newID(); return linkMap[old]! }() }
        left.duration = frame - left.start
        left.fadeOut = 0
        project[clip: address] = left
        project[track: address.track].clips.insert(right, at: address.index + 1)
        for index in project[track: address.track].transitions.indices where project[track: address.track].transitions[index].leftClip == left.id {
            project[track: address.track].transitions[index].leftClip = right.id
        }
    }

    private mutating func splitStraddling(_ frame: Int, on address: TrackAddress, linkMap: inout [String: String]) {
        guard let index = project[track: address].clipIndex(at: frame), project[track: address].clips[index].start < frame else { return }
        split(at: ClipAddress(track: address, index: index), frame: frame, linkMap: &linkMap)
    }

    private mutating func insertSorted(_ clip: Clip, on address: TrackAddress) {
        let index = project[track: address].clips.firstIndex { $0.start >= clip.start } ?? project[track: address].clips.count
        project[track: address].clips.insert(clip, at: index)
    }

    /// The tracks a ripple from `frame` on `seed` must move to keep links in
    /// sync: the seed, plus any unlocked track holding a clip linked to one
    /// that will move, and so on. Locked tracks never ripple.
    private func rippleTracks(seed: Set<TrackAddress>, from frame: Int) -> Set<TrackAddress> {
        var partners: [String: [TrackAddress]] = [:]
        for address in project.trackAddresses {
            for clip in project[track: address].clips { if let link = clip.linkID { partners[link, default: []].append(address) } }
        }
        var result = seed.filter { !project[track: $0].locked }
        var queue = Array(result)
        while let address = queue.popLast() {
            for clip in project[track: address].clips where clip.end > frame {
                for partner in clip.linkID.flatMap({ partners[$0] }) ?? [] where !result.contains(partner) && !project[track: partner].locked {
                    result.insert(partner)
                    queue.append(partner)
                }
            }
        }
        return result
    }

    /// How far left the clips from `frame` on can move on every one of
    /// `tracks` before running into a clip that stays.
    private func roomToShiftLeft(from frame: Int, on tracks: Set<TrackAddress>, except: Set<String>) -> Int {
        var room = Int.max
        for address in tracks {
            let clips = project[track: address].clips.filter { !except.contains($0.id) }
            guard let first = clips.first(where: { $0.start >= frame }) else { continue }
            let barrier = clips.filter { $0.start < frame }.map(\.end).max() ?? 0
            room = min(room, first.start - barrier)
        }
        return room
    }

    private mutating func shift(from frame: Int, by delta: Int, on tracks: Set<TrackAddress>, except: Set<String> = []) {
        guard delta != 0 else { return }
        for address in tracks {
            for index in project[track: address].clips.indices {
                let clip = project[track: address].clips[index]
                if clip.start >= frame, !except.contains(clip.id) { project[track: address].clips[index].start += delta }
            }
        }
    }

    /// A source position moved by timeline frames; stills have no source time.
    private func advance(_ time: RationalTime, of mediaID: String, by frames: Int) -> RationalTime {
        project.media(mediaID)?.isUnbounded == true ? .zero : time.adding(frames: frames, at: fps)
    }

    /// Whole timeline frames of media after `sourceIn`.
    private func availableFrames(_ media: MediaRef, from sourceIn: RationalTime) -> Int {
        media.isUnbounded ? Handles.unbounded : fps.frame(atSeconds: media.duration - sourceIn.seconds)
    }

    static func merged(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var result: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, last.upperBound >= range.lowerBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }

    // MARK: Lookups that explain themselves

    private var mediaIDList: String { project.media.isEmpty ? "(the pool is empty)" : project.media.map { "\($0.id) (\($0.name))" }.joined(separator: ", ") }

    private func media(_ id: String) throws -> MediaRef {
        guard let media = project.media(id) else { throw EditError("no media with id \(id); media ids: \(mediaIDList)") }
        return media
    }

    private func track(_ id: String) throws -> TrackAddress {
        guard let address = project.address(ofTrack: id) else {
            let list = project.trackAddresses.map { "\(project[track: $0].name) = \(project[track: $0].id)" }.joined(separator: ", ")
            throw EditError("no track with id \(id); tracks: \(list.isEmpty ? "none" : list)")
        }
        return address
    }

    private func trackOfKind(_ id: String, _ kind: TrackKind) throws -> TrackAddress {
        let address = try track(id)
        guard address.kind == kind else { throw EditError("track \(project[track: address].name) is \(address.kind), not \(kind)") }
        return address
    }

    private func unlockedTrack(_ id: String) throws -> TrackAddress {
        let address = try track(id)
        try requireUnlocked(address)
        return address
    }

    private func requireUnlocked(_ address: TrackAddress) throws {
        let track = project[track: address]
        if track.locked { throw EditError("track \(track.name) is locked; unlock it with setTrack(locked: false) first") }
    }

    private func clip(_ id: String) throws -> ClipAddress {
        guard let address = project.address(ofClip: id) else { throw EditError("no clip with id \(id)") }
        return address
    }

    /// The clips named and every clip linked to them, each once.
    private func linkGroup(_ ids: [String]) throws -> [ClipAddress] {
        var links: Set<String> = []
        var named: Set<String> = []
        for id in ids {
            let clip = project[clip: try clip(id)]
            named.insert(clip.id)
            if let link = clip.linkID { links.insert(link) }
        }
        return project.trackAddresses.flatMap { address in
            project[track: address].clips.indices.compactMap { index -> ClipAddress? in
                let clip = project[track: address].clips[index]
                return named.contains(clip.id) || clip.linkID.map(links.contains) == true ? ClipAddress(track: address, index: index) : nil
            }
        }
    }
}
