import Foundation

/// How a clip lands on a track.
enum EditMode: String, Codable, Sendable {
    /// Replace whatever the clip covers, trimming or splitting what it lands on.
    case overwrite
    /// Push everything from the landing frame on to the right to make room.
    case insert
}

enum TrimEdge: String, Codable, Sendable {
    case head, tail
}

/// Clip properties to change; nil leaves one as it is.
struct ClipProperties: Codable, Equatable, Sendable {
    var enabled: Bool?
    var volume: Double?
    var fadeIn: Int?
    var fadeOut: Int?
    var opacity: Double?
    var crop: Crop?
    var position: Offset?
    var scale: Double?
    var rotation: Double?

    init(enabled: Bool? = nil, volume: Double? = nil, fadeIn: Int? = nil, fadeOut: Int? = nil, opacity: Double? = nil,
         crop: Crop? = nil, position: Offset? = nil, scale: Double? = nil, rotation: Double? = nil) {
        self.enabled = enabled; self.volume = volume; self.fadeIn = fadeIn; self.fadeOut = fadeOut
        self.opacity = opacity; self.crop = crop; self.position = position; self.scale = scale; self.rotation = rotation
    }
}

/// Track properties to change; nil leaves one as it is.
struct TrackProperties: Codable, Equatable, Sendable {
    var name: String?
    var muted: Bool?
    var hidden: Bool?
    var locked: Bool?

    init(name: String? = nil, muted: Bool? = nil, hidden: Bool? = nil, locked: Bool? = nil) {
        self.name = name; self.muted = muted; self.hidden = hidden; self.locked = locked
    }
}

/// A clip on the clipboard: its `start` is relative to the earliest copied
/// clip, and `trackOffset` counts tracks up from the lowest copied track of
/// its kind, so a paste keeps the clips' arrangement.
struct CopiedClip: Codable, Equatable, Sendable {
    var clip: Clip
    var kind: TrackKind
    var trackOffset: Int
}

/// Every change to a project. Gestures, menus, undo names, the assistant's
/// tools and tests all speak it, and `apply(_:to:)` is its only interpreter.
///
/// Positions and durations are timeline frames; ids are the UUID strings in
/// the project. As JSON a command is one flat object named by `"op"`, with
/// the case's labels as keys; optional keys may be left out:
///
/// ```json
/// {"op": "insertClip", "mediaID": "…", "track": "…", "at": 120, "mode": "insert"}
/// {"op": "trimClip", "id": "…", "edge": "tail", "toFrame": 300, "ripple": true}
/// {"op": "setClip", "id": "…", "opacity": 0.5, "crop": {"left": 0.1}}
/// {"op": "batch", "commands": [{"op": "splitClips", "atFrame": 90}, …]}
/// ```
///
/// Defaults: `mode` is `"overwrite"`, `ripple` is false, `withLinkedAudio`
/// is true.
enum EditCommand: Equatable, Sendable {
    /// Adds probed media to the pool. Media already in the pool (same path)
    /// is skipped. `MediaLibrary.probe` makes the refs.
    case importMedia(media: [MediaRef])
    /// Removes media from the pool, and every clip that uses it.
    case removeMedia(ids: [String])
    /// Points a pool item at a new file (same id): how offline media comes back.
    case relinkMedia(media: MediaRef)

    /// Adds an empty track named after its position (V3, A2…), at `at`
    /// (an index in that kind's list; default: on top).
    case addTrack(kind: TrackKind, at: Int? = nil)
    /// Removes a track and its clips.
    case removeTrack(id: String)
    /// Renames, mutes, hides (video) or locks a track. Works on locked tracks.
    case setTrack(id: String, properties: TrackProperties)

    /// Places media on a track at frame `at`. `sourceIn` defaults to the
    /// media's start, `duration` to the rest of the media (5 s for a still).
    /// On a video track, video with sound also places its audio, linked, on
    /// `audioTrack` (default: the audio track with the same index, else A1).
    case insertClip(mediaID: String, track: String, at: Int, sourceIn: RationalTime? = nil, duration: Int? = nil,
                    mode: EditMode = .overwrite, withLinkedAudio: Bool = true, audioTrack: String? = nil)
    /// Moves clips (and their linked clips) by `deltaFrames`. With `toTrack`,
    /// the named clips also move up or down by the distance from the first
    /// one's track to `toTrack` (same kind); linked clips only shift in time.
    case moveClips(ids: [String], deltaFrames: Int, toTrack: String? = nil, mode: EditMode = .overwrite)
    /// Moves one edge of a clip (and of its linked clips) to `toFrame`,
    /// clamped to the media's extent and, unless rippling, to neighbours.
    /// A rippled trim keeps the clip's start and shifts what follows.
    case trimClip(id: String, edge: TrimEdge, toFrame: Int, ripple: Bool = false)
    /// Splits clips at a frame: `ids` (and their linked clips), or every
    /// clip under the frame on an unlocked track.
    case splitClips(atFrame: Int, ids: [String]? = nil)
    /// Deletes clips and their linked clips; `ripple` closes the gap.
    case deleteClips(ids: [String], ripple: Bool = false)
    /// Copies clips (and linked clips) to frame `at` on the same tracks,
    /// overwriting; by default right after the last of them.
    case duplicateClips(ids: [String], at: Int? = nil)
    /// Places copied clips at `at`, overwriting, on `videoTrack` and
    /// `audioTrack` and the tracks above them (default V1 and A1).
    case pasteClips(clips: [CopiedClip], at: Int, videoTrack: String? = nil, audioTrack: String? = nil)
    case setClip(id: String, properties: ClipProperties)
    /// Links clips so they edit together.
    case link(ids: [String])
    /// Unlinks clips from whatever they were linked to.
    case unlink(ids: [String])

    /// Adds a transition on the cut between two adjacent clips, its length
    /// clamped to the handles available. A cross dissolve on video also
    /// crossfades the clips' linked audio when that is adjacent too.
    case addTransition(track: String, leftClip: String, rightClip: String, kind: TransitionKind = .crossDissolve,
                       duration: Int, withLinkedAudio: Bool = true)
    case setTransition(id: String, kind: TransitionKind? = nil, duration: Int? = nil)
    case removeTransition(id: String)

    /// Changing the frame rate keeps every clip at the same time in seconds.
    case setSettings(width: Int? = nil, height: Int? = nil, fps: FrameRate? = nil)

    /// Runs commands in order as one edit: all of them, or none.
    case batch(commands: [EditCommand])

    /// The JSON `"op"` and the undo menu's name.
    var op: String {
        switch self {
        case .importMedia: "importMedia"
        case .removeMedia: "removeMedia"
        case .relinkMedia: "relinkMedia"
        case .addTrack: "addTrack"
        case .removeTrack: "removeTrack"
        case .setTrack: "setTrack"
        case .insertClip: "insertClip"
        case .moveClips: "moveClips"
        case .trimClip: "trimClip"
        case .splitClips: "splitClips"
        case .deleteClips: "deleteClips"
        case .duplicateClips: "duplicateClips"
        case .pasteClips: "pasteClips"
        case .setClip: "setClip"
        case .link: "link"
        case .unlink: "unlink"
        case .addTransition: "addTransition"
        case .setTransition: "setTransition"
        case .removeTransition: "removeTransition"
        case .setSettings: "setSettings"
        case .batch: "batch"
        }
    }

    /// A name for Undo and Redo ("Undo Ripple Delete").
    var actionName: String {
        switch self {
        case .importMedia: "Import Media"
        case .removeMedia: "Remove Media"
        case .relinkMedia: "Relink Media"
        case .addTrack: "Add Track"
        case .removeTrack: "Remove Track"
        case .setTrack: "Track Change"
        case .insertClip(_, _, _, _, _, let mode, _, _): mode == .insert ? "Insert" : "Overwrite"
        case .moveClips: "Move"
        case .trimClip(_, _, _, let ripple): ripple ? "Ripple Trim" : "Trim"
        case .splitClips: "Split"
        case .deleteClips(_, let ripple): ripple ? "Ripple Delete" : "Delete"
        case .duplicateClips: "Duplicate"
        case .pasteClips: "Paste"
        case .setClip: "Clip Change"
        case .link: "Link"
        case .unlink: "Unlink"
        case .addTransition: "Add Transition"
        case .setTransition: "Transition Change"
        case .removeTransition: "Remove Transition"
        case .setSettings: "Project Settings"
        case .batch(let commands): commands.count == 1 ? commands[0].actionName : "Edit"
        }
    }
}

extension EditCommand: Codable {
    private enum Keys: String, CodingKey {
        case op, media, ids, kind, at, id, name, muted, hidden, locked, mediaID, track, sourceIn, duration, mode
        case withLinkedAudio, audioTrack, deltaFrames, toTrack, edge, toFrame, ripple, atFrame, clips, videoTrack
        case leftClip, rightClip, width, height, fps, commands
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let op = try c.decode(String.self, forKey: .op)
        func value<T: Decodable>(_ key: Keys) throws -> T { try c.decode(T.self, forKey: key) }
        func optional<T: Decodable>(_ key: Keys) throws -> T? { try c.decodeIfPresent(T.self, forKey: key) }
        switch op {
        case "importMedia": self = .importMedia(media: try value(.media))
        case "removeMedia": self = .removeMedia(ids: try value(.ids))
        case "relinkMedia": self = .relinkMedia(media: try value(.media))
        case "addTrack": self = .addTrack(kind: try value(.kind), at: try optional(.at))
        case "removeTrack": self = .removeTrack(id: try value(.id))
        case "setTrack": self = .setTrack(id: try value(.id), properties: try TrackProperties(from: decoder))
        case "insertClip":
            self = .insertClip(mediaID: try value(.mediaID), track: try value(.track), at: try value(.at),
                               sourceIn: try optional(.sourceIn), duration: try optional(.duration),
                               mode: try optional(.mode) ?? .overwrite,
                               withLinkedAudio: try optional(.withLinkedAudio) ?? true, audioTrack: try optional(.audioTrack))
        case "moveClips":
            self = .moveClips(ids: try value(.ids), deltaFrames: try optional(.deltaFrames) ?? 0,
                              toTrack: try optional(.toTrack), mode: try optional(.mode) ?? .overwrite)
        case "trimClip":
            self = .trimClip(id: try value(.id), edge: try value(.edge), toFrame: try value(.toFrame),
                             ripple: try optional(.ripple) ?? false)
        case "splitClips": self = .splitClips(atFrame: try value(.atFrame), ids: try optional(.ids))
        case "deleteClips": self = .deleteClips(ids: try value(.ids), ripple: try optional(.ripple) ?? false)
        case "duplicateClips": self = .duplicateClips(ids: try value(.ids), at: try optional(.at))
        case "pasteClips":
            self = .pasteClips(clips: try value(.clips), at: try value(.at),
                               videoTrack: try optional(.videoTrack), audioTrack: try optional(.audioTrack))
        case "setClip": self = .setClip(id: try value(.id), properties: try ClipProperties(from: decoder))
        case "link": self = .link(ids: try value(.ids))
        case "unlink": self = .unlink(ids: try value(.ids))
        case "addTransition":
            self = .addTransition(track: try value(.track), leftClip: try value(.leftClip), rightClip: try value(.rightClip),
                                  kind: try optional(.kind) ?? .crossDissolve, duration: try value(.duration),
                                  withLinkedAudio: try optional(.withLinkedAudio) ?? true)
        case "setTransition":
            self = .setTransition(id: try value(.id), kind: try optional(.kind), duration: try optional(.duration))
        case "removeTransition": self = .removeTransition(id: try value(.id))
        case "setSettings":
            self = .setSettings(width: try optional(.width), height: try optional(.height), fps: try optional(.fps))
        case "batch": self = .batch(commands: try value(.commands))
        default:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription:
                "unknown op \"\(op)\"; valid ops: \(EditCommand.allOps.joined(separator: ", "))")
        }
    }

    static let allOps = ["importMedia", "removeMedia", "relinkMedia", "addTrack", "removeTrack", "setTrack",
                         "insertClip", "moveClips", "trimClip", "splitClips", "deleteClips", "duplicateClips",
                         "pasteClips", "setClip", "link", "unlink", "addTransition", "setTransition",
                         "removeTransition", "setSettings", "batch"]

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(op, forKey: .op)
        switch self {
        case .importMedia(let media):
            try c.encode(media, forKey: .media)
        case .relinkMedia(let media):
            try c.encode(media, forKey: .media)
        case .removeMedia(let ids), .link(let ids), .unlink(let ids):
            try c.encode(ids, forKey: .ids)
        case .deleteClips(let ids, let ripple):
            try c.encode(ids, forKey: .ids)
            try c.encode(ripple, forKey: .ripple)
        case .addTrack(let kind, let at):
            try c.encode(kind, forKey: .kind)
            try c.encodeIfPresent(at, forKey: .at)
        case .removeTrack(let id), .removeTransition(let id):
            try c.encode(id, forKey: .id)
        case .setTrack(let id, let properties):
            try c.encode(id, forKey: .id)
            try properties.encode(to: encoder)
        case .insertClip(let mediaID, let track, let at, let sourceIn, let duration, let mode, let withLinkedAudio, let audioTrack):
            try c.encode(mediaID, forKey: .mediaID)
            try c.encode(track, forKey: .track)
            try c.encode(at, forKey: .at)
            try c.encodeIfPresent(sourceIn, forKey: .sourceIn)
            try c.encodeIfPresent(duration, forKey: .duration)
            try c.encode(mode, forKey: .mode)
            try c.encode(withLinkedAudio, forKey: .withLinkedAudio)
            try c.encodeIfPresent(audioTrack, forKey: .audioTrack)
        case .moveClips(let ids, let deltaFrames, let toTrack, let mode):
            try c.encode(ids, forKey: .ids)
            try c.encode(deltaFrames, forKey: .deltaFrames)
            try c.encodeIfPresent(toTrack, forKey: .toTrack)
            try c.encode(mode, forKey: .mode)
        case .trimClip(let id, let edge, let toFrame, let ripple):
            try c.encode(id, forKey: .id)
            try c.encode(edge, forKey: .edge)
            try c.encode(toFrame, forKey: .toFrame)
            try c.encode(ripple, forKey: .ripple)
        case .splitClips(let atFrame, let ids):
            try c.encode(atFrame, forKey: .atFrame)
            try c.encodeIfPresent(ids, forKey: .ids)
        case .duplicateClips(let ids, let at):
            try c.encode(ids, forKey: .ids)
            try c.encodeIfPresent(at, forKey: .at)
        case .pasteClips(let clips, let at, let videoTrack, let audioTrack):
            try c.encode(clips, forKey: .clips)
            try c.encode(at, forKey: .at)
            try c.encodeIfPresent(videoTrack, forKey: .videoTrack)
            try c.encodeIfPresent(audioTrack, forKey: .audioTrack)
        case .setClip(let id, let properties):
            try c.encode(id, forKey: .id)
            try properties.encode(to: encoder)
        case .addTransition(let track, let leftClip, let rightClip, let kind, let duration, let withLinkedAudio):
            try c.encode(track, forKey: .track)
            try c.encode(leftClip, forKey: .leftClip)
            try c.encode(rightClip, forKey: .rightClip)
            try c.encode(kind, forKey: .kind)
            try c.encode(duration, forKey: .duration)
            try c.encode(withLinkedAudio, forKey: .withLinkedAudio)
        case .setTransition(let id, let kind, let duration):
            try c.encode(id, forKey: .id)
            try c.encodeIfPresent(kind, forKey: .kind)
            try c.encodeIfPresent(duration, forKey: .duration)
        case .setSettings(let width, let height, let fps):
            try c.encodeIfPresent(width, forKey: .width)
            try c.encodeIfPresent(height, forKey: .height)
            try c.encodeIfPresent(fps, forKey: .fps)
        case .batch(let commands):
            try c.encode(commands, forKey: .commands)
        }
    }
}
