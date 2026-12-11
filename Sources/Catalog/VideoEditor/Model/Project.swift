import CoreGraphics
import Foundation

/// A video edit: the media pool and the tracks that arrange it in time.
///
/// A value type all the way down, so undo is a stack of projects, saving is
/// encoding one, and every edit (the user's or an agent's) is a pure
/// `EditCommand` applied to it. Timeline positions and durations are whole
/// frames at `settings.fps`; source positions are exact `RationalTime`s.
///
/// Codable is the `.cve` file format. Fields at their default value may be
/// left out of a hand-written file, and are left out when saving.
struct Project: Equatable, Sendable {
    /// The newest file version this build reads and writes.
    static let currentVersion = 1

    var version = Project.currentVersion
    var settings: Settings
    /// The media pool.
    var media: [MediaRef] = []
    /// Index 0 is V1, the bottom layer; later tracks draw over earlier ones.
    var videoTracks: [Track] = []
    /// Index 0 is A1.
    var audioTracks: [Track] = []

    init(settings: Settings = Settings(), media: [MediaRef] = [], videoTracks: [Track]? = nil, audioTracks: [Track]? = nil) {
        self.settings = settings
        self.media = media
        self.videoTracks = videoTracks ?? [Track(name: "V1")]
        self.audioTracks = audioTracks ?? [Track(name: "A1")]
    }
}

/// The output format every track is conformed to.
struct Settings: Equatable, Sendable {
    var width = 1920
    var height = 1080
    var fps = FrameRate.fps30
    var sampleRate = 48_000

    var renderSize: CGSize { CGSize(width: width, height: height) }
}

enum MediaKind: String, Codable, Sendable, CaseIterable {
    case video, audio, image
}

/// Pixel dimensions, as displayed (after any rotation in the file).
struct PixelSize: Codable, Hashable, Sendable {
    var width: Int
    var height: Int
    static let zero = PixelSize(width: 0, height: 0)
    var cgSize: CGSize { CGSize(width: width, height: height) }
}

/// One file in the media pool, as probed when it was imported.
struct MediaRef: Equatable, Sendable, Identifiable {
    var id: String
    /// Absolute in memory. The file stores it relative to the project file
    /// when the media sits under the project's folder (see `ProjectFile`).
    var path: String
    var kind: MediaKind
    /// Seconds. Zero for stills, which have no length of their own.
    var duration: Double = 0
    /// Display size, with the file's rotation applied (portrait phone video
    /// is taller than wide). Zero for audio.
    var size: PixelSize = .zero
    /// Nominal frames per second (an average for variable-frame-rate video).
    /// Zero for audio and stills.
    var fps: Double = 0
    var hasVideo: Bool
    var hasAudio: Bool

    init(id: String = UUID().uuidString, path: String, kind: MediaKind, duration: Double = 0,
         size: PixelSize = .zero, fps: Double = 0, hasVideo: Bool? = nil, hasAudio: Bool? = nil) {
        self.id = id
        self.path = path
        self.kind = kind
        self.duration = duration
        self.size = size
        self.fps = fps
        self.hasVideo = hasVideo ?? (kind != .audio)
        self.hasAudio = hasAudio ?? (kind != .image)
    }

    var url: URL { URL(fileURLWithPath: path) }
    var name: String { url.lastPathComponent }
    /// A still can be held for any duration: it has no source extent.
    var isUnbounded: Bool { kind == .image }
}

enum TrackKind: String, Codable, Sendable {
    case video, audio
}

/// A timeline track. Its clips are sorted by start and never overlap.
struct Track: Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var clips: [Clip] = []
    /// Transitions on cuts between adjacent clips of this track.
    var transitions: [Transition] = []
    var muted = false
    /// Video only: a hidden track is left out of the picture.
    var hidden = false
    /// A locked track rejects every edit to its clips.
    var locked = false

    init(id: String = UUID().uuidString, name: String, clips: [Clip] = [], transitions: [Transition] = [],
         muted: Bool = false, hidden: Bool = false, locked: Bool = false) {
        self.id = id
        self.name = name
        self.clips = clips
        self.transitions = transitions
        self.muted = muted
        self.hidden = hidden
        self.locked = locked
    }
}

/// Crop insets, each a 0–1 fraction of the (displayed) source frame.
struct Crop: Codable, Hashable, Sendable {
    var left = 0.0
    var top = 0.0
    var right = 0.0
    var bottom = 0.0
    static let none = Crop()

    init(left: Double = 0, top: Double = 0, right: Double = 0, bottom: Double = 0) {
        (self.left, self.top, self.right, self.bottom) = (left, top, right, bottom)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        left = try c.decodeIfPresent(Double.self, forKey: .left) ?? 0
        top = try c.decodeIfPresent(Double.self, forKey: .top) ?? 0
        right = try c.decodeIfPresent(Double.self, forKey: .right) ?? 0
        bottom = try c.decodeIfPresent(Double.self, forKey: .bottom) ?? 0
    }
}

/// An offset from the frame's centre, as fractions of the frame: `x: 0.5`
/// moves a clip right by half the frame width. Positive `y` is down.
struct Offset: Codable, Hashable, Sendable {
    var x = 0.0
    var y = 0.0
    static let zero = Offset()

    init(x: Double = 0, y: Double = 0) { (self.x, self.y) = (x, y) }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        x = try c.decodeIfPresent(Double.self, forKey: .x) ?? 0
        y = try c.decodeIfPresent(Double.self, forKey: .y) ?? 0
    }
}

/// A piece of media placed on a track.
struct Clip: Equatable, Sendable, Identifiable {
    var id: String
    var mediaID: String
    /// First timeline frame.
    var start: Int
    /// Length in timeline frames (at least 1).
    var duration: Int
    /// Where in the media the clip starts. Plays at normal speed from there.
    var sourceIn: RationalTime = .zero
    /// Clips sharing a link id (a video clip and the audio that came with
    /// it) move, trim, split and delete together.
    var linkID: String?
    var enabled = true
    /// Audio gain in dB (0 = unchanged).
    var volume = 0.0
    /// Frames of fade from (and to) transparent video and silent audio.
    var fadeIn = 0
    var fadeOut = 0
    /// 0–1.
    var opacity = 1.0
    var crop = Crop.none
    var position = Offset.zero
    /// 1 fits the source inside the frame; 2 is twice that.
    var scale = 1.0
    /// Degrees, clockwise.
    var rotation = 0.0

    init(id: String = UUID().uuidString, mediaID: String, start: Int, duration: Int,
         sourceIn: RationalTime = .zero, linkID: String? = nil) {
        self.id = id
        self.mediaID = mediaID
        self.start = start
        self.duration = duration
        self.sourceIn = sourceIn
        self.linkID = linkID
    }

    /// One past the last frame.
    var end: Int { start + duration }
    var range: Range<Int> { start..<end }
    /// Where in the media the clip ends, at project rate `fps`.
    func sourceOut(at fps: FrameRate) -> RationalTime { sourceIn.adding(frames: duration, at: fps) }
}

enum TransitionKind: String, Codable, Sendable, CaseIterable {
    /// Blends the outgoing clip into the incoming one (and crossfades audio).
    /// Needs handles: source beyond each side of the cut.
    case crossDissolve
    /// Fades the outgoing clip out, then the incoming clip in. Needs no handles.
    case dipToBlack
}

/// A transition on the cut between two adjacent clips of one track,
/// centred on the cut: the first `duration / 2` frames come before it.
struct Transition: Equatable, Sendable, Identifiable, Codable {
    var id: String
    var kind: TransitionKind
    var duration: Int
    var leftClip: String
    var rightClip: String

    init(id: String = UUID().uuidString, kind: TransitionKind = .crossDissolve, duration: Int, leftClip: String, rightClip: String) {
        self.id = id
        self.kind = kind
        self.duration = duration
        self.leftClip = leftClip
        self.rightClip = rightClip
    }

    /// Frames before the cut.
    var framesBeforeCut: Int { duration / 2 }
    /// Frames from the cut on.
    var framesAfterCut: Int { duration - duration / 2 }
    /// The timeline frames it covers, for a cut at `cut`.
    func range(cut: Int) -> Range<Int> { (cut - framesBeforeCut)..<(cut + framesAfterCut) }
}

// MARK: - Codable with defaults

extension Project: Codable {
    private enum CodingKeys: String, CodingKey { case version, settings, media, videoTracks, audioTracks }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Project.currentVersion
        settings = try c.decodeIfPresent(Settings.self, forKey: .settings) ?? Settings()
        media = try c.decodeIfPresent([MediaRef].self, forKey: .media) ?? []
        videoTracks = try c.decodeIfPresent([Track].self, forKey: .videoTracks) ?? []
        audioTracks = try c.decodeIfPresent([Track].self, forKey: .audioTracks) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(settings, forKey: .settings)
        try c.encode(media, forKey: .media)
        try c.encode(videoTracks, forKey: .videoTracks)
        try c.encode(audioTracks, forKey: .audioTracks)
    }
}

extension Settings: Codable {
    private enum CodingKeys: String, CodingKey { case width, height, fps, sampleRate }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = Settings()
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? defaults.width
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? defaults.height
        fps = try c.decodeIfPresent(FrameRate.self, forKey: .fps) ?? defaults.fps
        sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate) ?? defaults.sampleRate
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(fps, forKey: .fps)
        try c.encode(sampleRate, forKey: .sampleRate)
    }
}

extension MediaRef: Codable {
    private enum CodingKeys: String, CodingKey { case id, path, kind, duration, size, fps, hasVideo, hasAudio }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(MediaKind.self, forKey: .kind)
        self.init(id: try c.decode(String.self, forKey: .id),
                  path: try c.decode(String.self, forKey: .path),
                  kind: kind,
                  duration: try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0,
                  size: try c.decodeIfPresent(PixelSize.self, forKey: .size) ?? .zero,
                  fps: try c.decodeIfPresent(Double.self, forKey: .fps) ?? 0,
                  hasVideo: try c.decodeIfPresent(Bool.self, forKey: .hasVideo),
                  hasAudio: try c.decodeIfPresent(Bool.self, forKey: .hasAudio))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(path, forKey: .path)
        try c.encode(kind, forKey: .kind)
        try c.encode(duration, forKey: .duration)
        if size != .zero { try c.encode(size, forKey: .size) }
        if fps != 0 { try c.encode(fps, forKey: .fps) }
        try c.encode(hasVideo, forKey: .hasVideo)
        try c.encode(hasAudio, forKey: .hasAudio)
    }
}

extension Track: Codable {
    private enum CodingKeys: String, CodingKey { case id, name, clips, transitions, muted, hidden, locked }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  name: try c.decodeIfPresent(String.self, forKey: .name) ?? "",
                  clips: try c.decodeIfPresent([Clip].self, forKey: .clips) ?? [],
                  transitions: try c.decodeIfPresent([Transition].self, forKey: .transitions) ?? [],
                  muted: try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false,
                  hidden: try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false,
                  locked: try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(clips, forKey: .clips)
        if !transitions.isEmpty { try c.encode(transitions, forKey: .transitions) }
        if muted { try c.encode(muted, forKey: .muted) }
        if hidden { try c.encode(hidden, forKey: .hidden) }
        if locked { try c.encode(locked, forKey: .locked) }
    }
}

extension Clip: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, mediaID, start, duration, sourceIn, linkID, enabled, volume, fadeIn, fadeOut
        case opacity, crop, position, scale, rotation
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id),
                  mediaID: try c.decode(String.self, forKey: .mediaID),
                  start: try c.decode(Int.self, forKey: .start),
                  duration: try c.decode(Int.self, forKey: .duration),
                  sourceIn: try c.decodeIfPresent(RationalTime.self, forKey: .sourceIn) ?? .zero,
                  linkID: try c.decodeIfPresent(String.self, forKey: .linkID))
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        volume = try c.decodeIfPresent(Double.self, forKey: .volume) ?? 0
        fadeIn = try c.decodeIfPresent(Int.self, forKey: .fadeIn) ?? 0
        fadeOut = try c.decodeIfPresent(Int.self, forKey: .fadeOut) ?? 0
        opacity = try c.decodeIfPresent(Double.self, forKey: .opacity) ?? 1
        crop = try c.decodeIfPresent(Crop.self, forKey: .crop) ?? .none
        position = try c.decodeIfPresent(Offset.self, forKey: .position) ?? .zero
        scale = try c.decodeIfPresent(Double.self, forKey: .scale) ?? 1
        rotation = try c.decodeIfPresent(Double.self, forKey: .rotation) ?? 0
    }

    /// Writes only what differs from a fresh clip, so a file stays short
    /// enough for a person or an agent to read.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(mediaID, forKey: .mediaID)
        try c.encode(start, forKey: .start)
        try c.encode(duration, forKey: .duration)
        try c.encode(sourceIn, forKey: .sourceIn)
        try c.encodeIfPresent(linkID, forKey: .linkID)
        if !enabled { try c.encode(enabled, forKey: .enabled) }
        if volume != 0 { try c.encode(volume, forKey: .volume) }
        if fadeIn != 0 { try c.encode(fadeIn, forKey: .fadeIn) }
        if fadeOut != 0 { try c.encode(fadeOut, forKey: .fadeOut) }
        if opacity != 1 { try c.encode(opacity, forKey: .opacity) }
        if crop != .none { try c.encode(crop, forKey: .crop) }
        if position != .zero { try c.encode(position, forKey: .position) }
        if scale != 1 { try c.encode(scale, forKey: .scale) }
        if rotation != 0 { try c.encode(rotation, forKey: .rotation) }
    }
}
