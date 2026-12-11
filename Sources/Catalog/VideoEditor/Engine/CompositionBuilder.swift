import AVFoundation
import CoreGraphics

/// A project turned into the AVFoundation objects that play, scrub and
/// export it, plus a map from timeline clips to where their media sits.
///
/// The objects are immutable copies, so a built composition can be shared
/// across tasks and no view can mutate what the engine made. (AVFoundation
/// doesn't mark `AVComposition` or `AVAudioMix` Sendable, but the immutable
/// classes are safe to read from any thread; hence `@unchecked`.)
struct BuiltComposition: @unchecked Sendable {
    /// Where one clip's media sits in the composition.
    struct Segment: Equatable, Sendable {
        let clipID: String
        let kind: TrackKind
        /// The timeline track the clip is on.
        let trackID: String
        /// The composition track carrying it (each timeline track has two or
        /// more, A/B, so clips can overlap under a cross dissolve).
        let compositionTrackID: CMPersistentTrackID
        /// The composition time its media covers, including any overlap
        /// under a cross dissolve on either side.
        let timeRange: CMTimeRange
        /// The clip's own frames on the timeline, as time.
        let clipRange: CMTimeRange
        /// The source time shown at `timeRange.start` (for stills, zero).
        let sourceStart: CMTime
    }

    let project: Project
    /// The loaded media it was built from, so it can be rebuilt at another size.
    let media: [String: LoadedMedia]
    let composition: AVComposition
    /// Nil when nothing on the timeline has a picture.
    let videoComposition: AVVideoComposition?
    let audioMix: AVAudioMix
    let renderSize: CGSize
    /// Segments by clip id. Clips left out (disabled, hidden, muted,
    /// offline) have none.
    let segments: [String: Segment]
    /// Clips whose media isn't loaded (missing, unreadable, or still loading).
    let offlineClipIDs: [String]

    var duration: CMTime { composition.duration }
    var frameDuration: CMTime { project.settings.fps.frameDuration }

    /// The same project built for another frame size (export at 1080p…).
    func resized(to size: CGSize) -> BuiltComposition {
        size == renderSize ? self : CompositionBuilder.build(project, media: media, renderSize: size)
    }

    /// A fresh player item for the composition (an item plays in one player only).
    func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = videoComposition
        item.audioMix = audioMix
        return item
    }
}

/// Builds a project's composition: pure, deterministic, and fast enough to
/// run on every edit (300 clips well under 30 ms; `make benchmark-video`).
///
/// - Each timeline track maps to composition tracks A and B (more only if
///   transitions crowd); a clip takes the first lane free at its start, so
///   clips alternate only where a cross dissolve overlaps them.
/// - Video gets one instruction per span where the set of visible clips is
///   constant. Layer instructions, top track first, carry the transform
///   (fit to frame, then position, scale and rotation about the centre),
///   the crop, and opacity ramps for opacity, fades and transitions.
/// - Audio gets one input-parameter set per composition track, with volume
///   ramps for gain, fades and crossfades.
/// - Hidden and muted tracks and disabled clips are left out; so are clips
///   whose media isn't loaded, which are reported as offline.
enum CompositionBuilder {
    static func build(_ project: Project, media: [String: LoadedMedia], renderSize: CGSize? = nil) -> BuiltComposition {
        var builder = Builder(project: project, media: media, renderSize: renderSize ?? project.settings.renderSize)
        return builder.build()
    }
}

private struct Builder {
    let project: Project
    let media: [String: LoadedMedia]
    let renderSize: CGSize
    let fps: FrameRate
    let composition = AVMutableComposition()
    var segments: [String: BuiltComposition.Segment] = [:]
    var offline: [String] = []

    init(project: Project, media: [String: LoadedMedia], renderSize: CGSize) {
        self.project = project
        self.media = media
        self.renderSize = renderSize
        fps = project.settings.fps
    }

    /// A clip as composed: its lane, its composition frames, and what shapes
    /// its opacity or gain over them.
    struct Placed {
        let clip: Clip
        let trackIndex: Int
        let loaded: LoadedMedia
        let compositionTrackID: CMPersistentTrackID
        /// Composition frames covered, including dissolve overlap.
        let frames: Range<Int>
        let envelope: Envelope
    }

    mutating func build() -> BuiltComposition {
        var videoLayers: [Placed] = []
        for (index, track) in project.videoTracks.enumerated() where !track.hidden {
            videoLayers += place(track, index: index, kind: .video)
        }
        var audioLayers: [Placed] = []
        for (index, track) in project.audioTracks.enumerated() where !track.muted {
            audioLayers += place(track, index: index, kind: .audio)
        }
        let videoComposition = videoLayers.isEmpty ? nil : makeVideoComposition(videoLayers)
        let audioMix = makeAudioMix(audioLayers)
        return BuiltComposition(project: project, media: media, composition: composition.copy() as! AVComposition,
                                videoComposition: videoComposition, audioMix: audioMix, renderSize: renderSize,
                                segments: segments, offlineClipIDs: offline)
    }

    // MARK: Tracks

    /// Inserts a track's clips into lanes and returns them as placed.
    private mutating func place(_ track: Track, index: Int, kind: TrackKind) -> [Placed] {
        let mediaType: AVMediaType = kind == .video ? .video : .audio
        var composed: [Clip] = []
        for clip in track.clips where clip.enabled {
            guard let loaded = media[clip.mediaID] else { offline.append(clip.id); continue }
            if (kind == .video ? loaded.videoTrack : loaded.audioTrack) != nil { composed.append(clip) }
        }
        let composedIDs = Set(composed.map(\.id))
        // Only a transition whose both clips are composed shapes them.
        let transitions = track.transitions.filter { composedIDs.contains($0.leftClip) && composedIDs.contains($0.rightClip) }
        let incoming = Dictionary(transitions.map { ($0.rightClip, $0) }, uniquingKeysWith: { first, _ in first })
        let outgoing = Dictionary(transitions.map { ($0.leftClip, $0) }, uniquingKeysWith: { first, _ in first })

        var lanes: [(track: AVMutableCompositionTrack, end: Int)] = []
        var placed: [Placed] = []
        for clip in composed {
            let loaded = media[clip.mediaID]!
            let head = incoming[clip.id], tail = outgoing[clip.id]
            let before = head?.kind == .crossDissolve ? head!.framesBeforeCut : 0
            let after = tail?.kind == .crossDissolve ? tail!.framesAfterCut : 0
            let frames = (clip.start - before)..<(clip.end + after)
            let lane: Int
            if let free = lanes.firstIndex(where: { $0.end <= frames.lowerBound }) {
                lane = free
            } else {
                guard let track = composition.addMutableTrack(withMediaType: mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                lanes.append((track, 0))
                lane = lanes.count - 1
            }
            guard let sourceStart = insert(clip, loaded: loaded, frames: frames, headOverlap: before, into: lanes[lane].track, kind: kind) else {
                offline.append(clip.id)
                continue
            }
            lanes[lane].end = frames.upperBound
            let envelope = Envelope(clip: clip, frames: frames, kind: kind, head: head, tail: tail)
            placed.append(Placed(clip: clip, trackIndex: index, loaded: loaded, compositionTrackID: lanes[lane].track.trackID,
                                 frames: frames, envelope: envelope))
            segments[clip.id] = BuiltComposition.Segment(
                clipID: clip.id, kind: kind, trackID: track.id, compositionTrackID: lanes[lane].track.trackID,
                timeRange: timeRange(frames), clipRange: timeRange(clip.range), sourceStart: sourceStart)
        }
        return placed
    }

    /// Puts a clip's media into a composition track; returns the source
    /// time at the start of what was inserted, or nil if nothing could be.
    private func insert(_ clip: Clip, loaded: LoadedMedia, frames: Range<Int>, headOverlap: Int,
                        into track: AVMutableCompositionTrack, kind: TrackKind) -> CMTime? {
        guard let source = kind == .video ? loaded.videoTrack : loaded.audioTrack else { return nil }
        let at = fps.time(ofFrame: frames.lowerBound)
        let length = fps.time(ofFrame: frames.count)
        if loaded.isStill {
            // One frame held for the clip: insert the still's movie, then stretch it.
            let still = CMTimeRange(start: .zero, duration: loaded.videoTimeRange.duration)
            guard (try? track.insertTimeRange(still, of: source, at: at)) != nil else { return nil }
            track.scaleTimeRange(CMTimeRange(start: at, duration: still.duration), toDuration: length)
            return .zero
        }
        let wanted = CMTimeRange(start: CMTimeSubtract(clip.sourceIn.cmTime, fps.time(ofFrame: headOverlap)), duration: length)
        let available = kind == .video ? loaded.videoTimeRange : loaded.audioTimeRange
        let range = wanted.intersection(available)
        guard range.duration > .zero else { return nil }
        // Media that starts late in its file, or ends early, leaves a gap rather than shifting the clip.
        let offset = CMTimeSubtract(range.start, wanted.start)
        guard (try? track.insertTimeRange(range, of: source, at: CMTimeAdd(at, offset))) != nil else { return nil }
        return range.start
    }

    private func timeRange(_ frames: Range<Int>) -> CMTimeRange {
        CMTimeRange(start: fps.time(ofFrame: frames.lowerBound), duration: fps.time(ofFrame: frames.count))
    }

    // MARK: Video

    private func makeVideoComposition(_ layers: [Placed]) -> AVVideoComposition {
        // Spans where the visible set is constant: cut wherever a layer starts or ends.
        var boundaries = Set(layers.flatMap { [$0.frames.lowerBound, $0.frames.upperBound] })
        boundaries.insert(0)
        let end = composition.duration
        let cuts = boundaries.sorted().filter { CMTimeCompare(fps.time(ofFrame: $0), end) < 0 }
        let transforms = layers.map { transform(for: $0.clip, loaded: $0.loaded) }
        let crops = layers.map { cropRectangle(for: $0.clip, loaded: $0.loaded) }
        // Top track first; within a track the outgoing clip of a dissolve sits over the incoming one.
        let order = layers.indices.sorted {
            (layers[$0].trackIndex, -layers[$0].frames.lowerBound) > (layers[$1].trackIndex, -layers[$1].frames.lowerBound)
        }
        var rank = [Int](repeating: 0, count: layers.count)
        for (position, layer) in order.enumerated() { rank[layer] = position }
        var instructions: [AVVideoCompositionInstruction] = []
        var active: [Int] = []
        var next = 0
        let byStart = layers.indices.sorted { layers[$0].frames.lowerBound < layers[$1].frames.lowerBound }
        for (index, start) in cuts.enumerated() {
            let startTime = fps.time(ofFrame: start)
            let endTime = index + 1 < cuts.count ? fps.time(ofFrame: cuts[index + 1]) : end
            let stop = index + 1 < cuts.count ? cuts[index + 1] : Int.max
            active.removeAll { layers[$0].frames.upperBound <= start }
            while next < byStart.count, layers[byStart[next]].frames.lowerBound <= start {
                if layers[byStart[next]].frames.upperBound > start { active.append(byStart[next]) }
                next += 1
            }
            let visible = active.sorted { rank[$0] < rank[$1] }
            let layerInstructions = visible.map { layer -> AVVideoCompositionLayerInstruction in
                var configuration = AVVideoCompositionLayerInstruction.Configuration(trackID: layers[layer].compositionTrackID)
                configuration.setTransform(transforms[layer], at: startTime)
                if let crop = crops[layer] { configuration.setCropRectangle(crop, at: startTime) }
                for piece in layers[layer].envelope.pieces(in: start..<stop) {
                    let at = fps.time(ofFrame: piece.frames.lowerBound)
                    if piece.start == piece.end {
                        configuration.setOpacity(Float(piece.start), at: at)
                    } else {
                        configuration.addOpacityRamp(.init(timeRange: timeRange(piece.frames), start: Float(piece.start), end: Float(piece.end)))
                    }
                }
                return AVVideoCompositionLayerInstruction(configuration: configuration)
            }
            instructions.append(AVVideoCompositionInstruction(configuration: .init(
                backgroundColor: CGColor(gray: 0, alpha: 1), layerInstructions: layerInstructions,
                timeRange: CMTimeRange(start: startTime, end: endTime))))
        }
        return AVVideoComposition(configuration: .init(frameDuration: fps.frameDuration, instructions: instructions, renderSize: renderSize))
    }

    /// Source pixels to frame pixels: upright the source, fit it inside the
    /// frame, then scale and rotate about the frame's centre and offset it.
    func transform(for clip: Clip, loaded: LoadedMedia) -> CGAffineTransform {
        let (upright, display) = uprighting(loaded)
        let fit = min(renderSize.width / max(display.width, 1), renderSize.height / max(display.height, 1))
        let centre = CGPoint(x: renderSize.width / 2, y: renderSize.height / 2)
        return upright
            .concatenating(CGAffineTransform(scaleX: fit, y: fit))
            .concatenating(CGAffineTransform(translationX: (renderSize.width - display.width * fit) / 2,
                                             y: (renderSize.height - display.height * fit) / 2))
            .concatenating(CGAffineTransform(translationX: -centre.x, y: -centre.y))
            .concatenating(CGAffineTransform(scaleX: clip.scale, y: clip.scale))
            .concatenating(CGAffineTransform(rotationAngle: clip.rotation * .pi / 180))
            .concatenating(CGAffineTransform(translationX: centre.x + clip.position.x * renderSize.width,
                                             y: centre.y + clip.position.y * renderSize.height))
    }

    /// The crop as a rectangle in the source's stored (unrotated) pixels,
    /// which is where the compositor applies it; nil when uncropped.
    func cropRectangle(for clip: Clip, loaded: LoadedMedia) -> CGRect? {
        guard clip.crop != .none else { return nil }
        let (upright, display) = uprighting(loaded)
        let crop = clip.crop
        let shown = CGRect(x: crop.left * display.width, y: crop.top * display.height,
                           width: (1 - crop.left - crop.right) * display.width, height: (1 - crop.top - crop.bottom) * display.height)
        return shown.applying(upright.inverted())
    }

    /// The file's orientation as a transform landing the frame at the
    /// origin, and the upright frame's size.
    private func uprighting(_ loaded: LoadedMedia) -> (CGAffineTransform, CGSize) {
        let bounds = CGRect(origin: .zero, size: loaded.naturalSize).applying(loaded.preferredTransform)
        let transform = loaded.preferredTransform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        return (transform, bounds.size)
    }

    // MARK: Audio

    private func makeAudioMix(_ layers: [Placed]) -> AVAudioMix {
        // The mixer treats ramps as keyframes: it glides from one ramp's end to
        // the next and ignores where a later ramp says it starts. So each lane's
        // gain becomes a list of (time, level) keyframes, with a jump between
        // touching pieces made a millisecond long, and flat runs collapsed: a
        // lane at unity gain needs no ramps at all.
        let jump = CMTime(value: 1, timescale: 1000)
        var lanes: [CMPersistentTrackID: [Keyframe]] = [:]
        for layer in layers {
            var keyframes = lanes[layer.compositionTrackID, default: []]
            for piece in layer.envelope.pieces(in: layer.frames) {
                let start = fps.time(ofFrame: piece.frames.lowerBound)
                if let last = keyframes.last, last.time == start, last.level != piece.start {
                    keyframes[keyframes.count - 1].time = CMTimeSubtract(start, jump)
                }
                Keyframe.append(Keyframe(time: start, level: piece.start), to: &keyframes)
                Keyframe.append(Keyframe(time: fps.time(ofFrame: piece.frames.upperBound), level: piece.end), to: &keyframes)
            }
            lanes[layer.compositionTrackID] = keyframes
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = composition.tracks(withMediaType: .audio).map { track in
            let input = AVMutableAudioMixInputParameters(track: track)
            let keyframes = lanes[track.trackID] ?? []
            if keyframes.contains(where: { $0.level != 1 }) {
                // Latest first: each ramp added after the ones before it costs a scan
                // of them all (300 clips took 100 ms in time order, 4 ms reversed).
                for (from, to) in zip(keyframes, keyframes.dropFirst()).reversed() {
                    input.setVolumeRamp(fromStartVolume: Float(from.level), toEndVolume: Float(to.level),
                                        timeRange: CMTimeRange(start: from.time, end: to.time))
                }
            }
            return input
        }
        return mix.copy() as! AVAudioMix
    }

    struct Keyframe {
        var time: CMTime
        var level: Double

        /// Adds a keyframe, folding it into a flat run that's already there.
        static func append(_ keyframe: Keyframe, to keyframes: inout [Keyframe]) {
            if let last = keyframes.last, last.level == keyframe.level {
                if last.time == keyframe.time { return }
                if keyframes.count >= 2, keyframes[keyframes.count - 2].level == last.level {
                    keyframes[keyframes.count - 1].time = keyframe.time
                    return
                }
            }
            keyframes.append(keyframe)
        }
    }
}

/// A clip's opacity (video) or gain (audio) over its composition frames:
/// the product of its level and each fade or transition ramp, as linear
/// pieces between the frames where any of them changes slope.
struct Envelope {
    /// A factor that is `from` until frame `start`, `to` from frame `end`,
    /// and linear between.
    struct Ramp {
        let start: Int, end: Int
        let from: Double, to: Double
        func value(at frame: Int) -> Double {
            if frame <= start { return from }
            if frame >= end { return to }
            return from + (to - from) * Double(frame - start) / Double(end - start)
        }
    }

    struct Piece: Equatable {
        let frames: Range<Int>
        let start: Double
        let end: Double
    }

    let frames: Range<Int>
    let level: Double
    let ramps: [Ramp]

    /// Video fades to and from transparent and a dissolve fades the
    /// outgoing clip out over the incoming one (which stays opaque). Audio
    /// crossfades both sides. A dip to black fades out before the cut and
    /// in after it.
    init(clip: Clip, frames: Range<Int>, kind: TrackKind, head: Transition?, tail: Transition?) {
        self.frames = frames
        level = kind == .video ? clip.opacity : pow(10, clip.volume / 20)
        var ramps: [Ramp] = []
        if clip.fadeIn > 0 { ramps.append(Ramp(start: clip.start, end: clip.start + clip.fadeIn, from: 0, to: 1)) }
        if clip.fadeOut > 0 { ramps.append(Ramp(start: clip.end - clip.fadeOut, end: clip.end, from: 1, to: 0)) }
        if let tail {
            let range = tail.range(cut: clip.end)
            switch tail.kind {
            case .crossDissolve: ramps.append(Ramp(start: range.lowerBound, end: range.upperBound, from: 1, to: 0))
            case .dipToBlack: ramps.append(Ramp(start: range.lowerBound, end: clip.end, from: 1, to: 0))
            }
        }
        if let head {
            let range = head.range(cut: clip.start)
            switch head.kind {
            case .crossDissolve where kind == .audio: ramps.append(Ramp(start: range.lowerBound, end: range.upperBound, from: 0, to: 1))
            case .crossDissolve: break
            case .dipToBlack: ramps.append(Ramp(start: clip.start, end: range.upperBound, from: 0, to: 1))
            }
        }
        self.ramps = ramps.filter { $0.end > $0.start }
    }

    func value(at frame: Int) -> Double { ramps.reduce(level) { $0 * $1.value(at: frame) } }

    /// The envelope within `window`, as constant or linear pieces.
    func pieces(in window: Range<Int>) -> [Piece] {
        let lower = max(window.lowerBound, frames.lowerBound), upper = min(window.upperBound, frames.upperBound)
        guard lower < upper else { return [] }
        var points = Set([lower, upper])
        for ramp in ramps {
            for point in [ramp.start, ramp.end] where point > lower && point < upper { points.insert(point) }
        }
        let sorted = points.sorted()
        return zip(sorted, sorted.dropFirst()).map { a, b in Piece(frames: a..<b, start: value(at: a), end: value(at: b)) }
    }
}
