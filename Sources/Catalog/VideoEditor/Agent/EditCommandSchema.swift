import Foundation

/// Every `EditCommand` op as one table: its keys, their types and what they
/// mean to an agent. The `editor_apply` tool's input schema is generated
/// from it, and the video tests check it against the real decoder (every
/// key decodes and round-trips; required keys are required; no key is
/// missing), so the schema can't drift from `EditCommand`'s JSON.
enum EditCommandSchema {
    struct Field {
        enum Kind: Equatable {
            /// A whole number of timeline frames (positions and lengths).
            case frames
            /// Any whole number (may be negative).
            case integer
            case string
            case strings
            case bool
            case number
            case choice([String])
            case crop
            case offset
            /// Seconds into the source, or `{value, timescale}`.
            case sourceTime
            case frameRate
            case mediaRefs
            case mediaRef
            case copiedClips
            case commands
        }

        let name: String
        let kind: Kind
        let required: Bool
        let description: String

        init(_ name: String, _ kind: Kind, required: Bool = false, _ description: String) {
            self.name = name
            self.kind = kind
            self.required = required
            self.description = description
        }
    }

    struct Op {
        let name: String
        let description: String
        let fields: [Field]
    }

    // MARK: The table

    static let ops: [Op] = [
        Op(name: "insertClip", description: """
            Place media from the pool on a track. Video with sound on a video track also places its audio, linked, \
            on audioTrack (default: the audio track with the same index, else A1). mode "overwrite" (default) replaces \
            whatever the new clip covers (trimming or splitting clips it lands on; nothing moves); mode "insert" pushes \
            everything from frame `at` onward later by the clip's length on the edited tracks and on tracks holding clips \
            linked to them (a ripple). To put a clip right after another, use at = that clip's end frame.
            """, fields: [
                Field("mediaID", .string, required: true, "Pool media id (from editor_get or editor_media), not a file name."),
                Field("track", .string, required: true, "Track id to place it on (a video track for video and stills, an audio track for sound-only media)."),
                Field("at", .frames, required: true, "Timeline frame where the clip starts."),
                Field("sourceIn", .sourceTime, "Where in the media the clip starts, in seconds of the source (default 0)."),
                Field("duration", .frames, "Length in timeline frames (default: the rest of the media after sourceIn; 5 s for a still). Clamped to what the media has."),
                Field("mode", .choice(["overwrite", "insert"]), "overwrite (default) or insert (ripple later clips to make room)."),
                Field("withLinkedAudio", .bool, "Also place the media's sound on an audio track, linked (default true)."),
                Field("audioTrack", .string, "Audio track id for the linked sound."),
            ]),
        Op(name: "moveClips", description: """
            Move clips in time and/or to another track. Linked clips (a video clip and its audio) move with them. \
            Overwrites what they land on unless mode is "insert". With toTrack, the named clips also shift up or down by \
            the distance from the first clip's track to toTrack (same kind); their linked clips only shift in time.
            """, fields: [
                Field("ids", .strings, required: true, "Clip ids to move."),
                Field("deltaFrames", .integer, "Frames to move by: positive later, negative earlier (default 0). A clip can't go before frame 0."),
                Field("toTrack", .string, "Track id the first clip should end up on (same kind: video to video, audio to audio)."),
                Field("mode", .choice(["overwrite", "insert"]), "overwrite (default) or insert."),
            ]),
        Op(name: "trimClip", description: """
            Move one edge of a clip (and of its linked clips) to a timeline frame. The head is the clip's first frame, \
            the tail one past its last. Clamped to the media's extent, to at least 1 frame and, unless ripple, to the \
            neighbouring clips. ripple: true keeps the clip's start, and later clips on its tracks (and tracks with linked \
            clips) shift to close or open the gap.
            """, fields: [
                Field("id", .string, required: true, "Clip id."),
                Field("edge", .choice(["head", "tail"]), required: true, "head (start) or tail (end)."),
                Field("toFrame", .frames, required: true, "Timeline frame for that edge: the new start (head) or the new end, exclusive (tail)."),
                Field("ripple", .bool, "Shift later clips by the change (default false)."),
            ]),
        Op(name: "splitClips", description: """
            Cut clips in two at a frame (a blade cut). The right part gets a new id (returned in "created"), keeps the \
            fade out and any transition after it, and stays linked to the right parts of linked clips. Splitting inside \
            a transition is refused.
            """, fields: [
                Field("atFrame", .frames, required: true, "Frame where the right part starts; must be strictly inside each clip."),
                Field("ids", .strings, "Clip ids to split (and their linked clips). Default: every clip under the frame on an unlocked track."),
            ]),
        Op(name: "deleteClips", description: "Remove clips and their linked clips. ripple: true closes the gap by moving later clips earlier.",
           fields: [
                Field("ids", .strings, required: true, "Clip ids."),
                Field("ripple", .bool, "Close the gap (default false: leave it empty)."),
           ]),
        Op(name: "duplicateClips", description: "Copy clips (and their linked clips) to a frame on the same tracks, overwriting what's there.",
           fields: [
                Field("ids", .strings, required: true, "Clip ids."),
                Field("at", .frames, "Frame for the earliest copy (default: right after the last of the clips)."),
           ]),
        Op(name: "setClip", description: """
            Change a clip's properties; leave out what shouldn't change. Fades and opacity act on the picture (fading \
            to/from transparent, i.e. black over an empty track) and fades also ramp the clip's own audio; a video \
            clip's linked audio clip has its own fades and volume.
            """, fields: [
                Field("id", .string, required: true, "Clip id."),
                Field("enabled", .bool, "false hides and mutes the clip without removing it."),
                Field("volume", .number, "Audio gain in dB, -96…24 (0 = unchanged). Set it on the audio clip."),
                Field("fadeIn", .frames, "Frames of fade in from the clip's start. fadeIn + fadeOut ≤ the clip's duration."),
                Field("fadeOut", .frames, "Frames of fade out to the clip's end."),
                Field("opacity", .number, "0…1."),
                Field("crop", .crop, "Crop each side by a fraction of the source frame (0.1 = 10%). The cropped picture keeps its place and size (the cropped area shows what's below, or black); raise scale to fill the frame again."),
                Field("position", .offset, "Offset of the picture's centre from the frame's centre, as fractions of the frame: x 0.5 = half a frame right, y positive = down."),
                Field("scale", .number, "1 fits the source inside the frame; 2 is twice that. More than 0, up to 100."),
                Field("rotation", .number, "Degrees clockwise."),
            ]),
        Op(name: "addTransition", description: """
            Add a transition on the cut between two adjacent clips of one track (leftClip must end exactly where \
            rightClip starts). It is centred on the cut: duration/2 frames before it and the rest after. A crossDissolve \
            blends the two clips, so it needs handles: unused source media beyond the left clip's end AND before the right \
            clip's start (at least 1 frame each side; it is shortened to what exists). If a clip already uses all its \
            media there, trim that clip's edge inward first. A dipToBlack fades out then in and needs no handles. A video \
            cross dissolve also crossfades the clips' linked audio when that's adjacent too.
            """, fields: [
                Field("track", .string, required: true, "Track id holding both clips."),
                Field("leftClip", .string, required: true, "Id of the clip before the cut."),
                Field("rightClip", .string, required: true, "Id of the clip after the cut."),
                Field("kind", .choice(TransitionKind.allCases.map(\.rawValue)), "crossDissolve (default) or dipToBlack."),
                Field("duration", .frames, required: true, "Length in frames (e.g. 30 = one second at 30 fps)."),
                Field("withLinkedAudio", .bool, "Also crossfade linked audio (default true)."),
            ]),
        Op(name: "setTransition", description: "Change a transition's kind or length (clamped to the handles available).",
           fields: [
                Field("id", .string, required: true, "Transition id."),
                Field("kind", .choice(TransitionKind.allCases.map(\.rawValue)), "crossDissolve or dipToBlack."),
                Field("duration", .frames, "Length in frames, at least 1."),
           ]),
        Op(name: "removeTransition", description: "Remove a transition (the cut becomes a hard cut).",
           fields: [Field("id", .string, required: true, "Transition id.")]),
        Op(name: "link", description: "Link clips so they move, trim, split and delete together.",
           fields: [Field("ids", .strings, required: true, "Two or more clip ids.")]),
        Op(name: "unlink", description: "Unlink clips from whatever they were linked to, so each edits alone.",
           fields: [Field("ids", .strings, required: true, "Clip ids.")]),
        Op(name: "addTrack", description: "Add an empty track named after its position (V3, A2…).",
           fields: [
                Field("kind", .choice(["video", "audio"]), required: true, "video or audio."),
                Field("at", .integer, "Index in that kind's list (0 = V1/A1; higher video tracks draw on top). Default: on top / last."),
           ]),
        Op(name: "removeTrack", description: "Remove a track and every clip on it.",
           fields: [Field("id", .string, required: true, "Track id.")]),
        Op(name: "setTrack", description: "Rename, mute, hide (video only) or lock a track. Locked tracks refuse every other edit.",
           fields: [
                Field("id", .string, required: true, "Track id."),
                Field("name", .string, "New name."),
                Field("muted", .bool, "Leave the track's sound out."),
                Field("hidden", .bool, "Leave the (video) track out of the picture."),
                Field("locked", .bool, "Refuse edits to its clips."),
           ]),
        Op(name: "setSettings", description: "Change the output format. Changing fps keeps every clip at the same time in seconds.",
           fields: [
                Field("width", .integer, "Even number of pixels, 16…16384."),
                Field("height", .integer, "Even number of pixels, 16…16384."),
                Field("fps", .frameRate, "23.976, 24, 25, 29.97, 30, 59.94 or 60 (fractional rates may also be \"30000/1001\")."),
           ]),
        Op(name: "removeMedia", description: "Remove media from the pool and every clip that uses it.",
           fields: [Field("ids", .strings, required: true, "Media ids.")]),
        Op(name: "importMedia", description: "Add already-probed media to the pool. Prefer the editor_media tool (action \"import\"), which probes files by path for you.",
           fields: [Field("media", .mediaRefs, required: true, "Probed media records.")]),
        Op(name: "relinkMedia", description: "Point a pool item (same id) at a new file, e.g. to bring offline media back. Probe the file with editor_media first.",
           fields: [Field("media", .mediaRef, required: true, "The probed record, with the existing media id.")]),
        Op(name: "pasteClips", description: "Place copied clips at a frame, overwriting, on videoTrack/audioTrack and the tracks above them. Rarely needed: use duplicateClips or insertClip.",
           fields: [
                Field("clips", .copiedClips, required: true, "Clips with starts relative to the earliest, and trackOffset counting up from the lowest copied track of its kind."),
                Field("at", .frames, required: true, "Frame for the earliest clip."),
                Field("videoTrack", .string, "Lowest video track id (default V1)."),
                Field("audioTrack", .string, "Lowest audio track id (default A1)."),
           ]),
        Op(name: "batch", description: "Run commands in order as one edit, all or none. editor_apply already does this for its list, so this is rarely needed.",
           fields: [Field("commands", .commands, required: true, "Commands.")]),
    ]

    static func op(_ name: String) -> Op? { ops.first { $0.name == name } }

    // MARK: JSON Schema

    /// The schema of one command in `editor_apply`'s `commands` list: one
    /// object per op, keyed by `"op"`, plus the tool's own `"as"` label.
    static var commandSchema: [String: Any] {
        ["anyOf": ops.map(schema(of:))]
    }

    static func schema(of op: Op) -> [String: Any] {
        var properties: [String: Any] = ["op": ["type": "string", "enum": [op.name]]]
        for field in op.fields {
            var property = schema(of: field.kind)
            property["description"] = field.description
            properties[field.name] = property
        }
        properties["as"] = ["type": "string", "description": "Optional label for what this command creates, so later commands in the same call can name it as \"$label\" (see editor_apply)."]
        return ["type": "object", "description": "\(op.name): \(op.description)", "properties": properties,
                "required": ["op"] + op.fields.filter(\.required).map(\.name)]
    }

    static func schema(of kind: Field.Kind) -> [String: Any] {
        switch kind {
        case .frames: return ["type": "integer", "minimum": 0]
        case .integer: return ["type": "integer"]
        case .string: return ["type": "string"]
        case .strings: return ["type": "array", "items": ["type": "string"]]
        case .bool: return ["type": "boolean"]
        case .number: return ["type": "number"]
        case .choice(let values): return ["type": "string", "enum": values]
        case .crop:
            return ["type": "object", "properties": ["left": ["type": "number"], "top": ["type": "number"], "right": ["type": "number"], "bottom": ["type": "number"]],
                    "description": "Each side a fraction 0…1 of the source; sides left out are 0 (uncropped)."]
        case .offset:
            return ["type": "object", "properties": ["x": ["type": "number"], "y": ["type": "number"]]]
        case .sourceTime:
            return ["anyOf": [["type": "number", "minimum": 0],
                              ["type": "object", "properties": ["value": ["type": "integer"], "timescale": ["type": "integer"]], "required": ["value", "timescale"]]]]
        case .frameRate:
            return ["anyOf": [["type": "number"], ["type": "string"]]]
        case .mediaRef:
            return mediaRefSchema
        case .mediaRefs:
            return ["type": "array", "items": mediaRefSchema]
        case .copiedClips:
            return ["type": "array", "items": ["type": "object", "properties": [
                "clip": ["type": "object", "description": "A clip as editor_get shows it in detail \"full\": id, mediaID, start, duration, sourceIn, …"],
                "kind": ["type": "string", "enum": ["video", "audio"]],
                "trackOffset": ["type": "integer", "minimum": 0],
            ], "required": ["clip", "kind", "trackOffset"]]]
        case .commands:
            return ["type": "array", "items": ["type": "object", "description": "A command object with \"op\"."]]
        }
    }

    private static let mediaRefSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "id": ["type": "string"], "path": ["type": "string"], "kind": ["type": "string", "enum": MediaKind.allCases.map(\.rawValue)],
            "duration": ["type": "number"], "size": ["type": "object", "properties": ["width": ["type": "integer"], "height": ["type": "integer"]]],
            "fps": ["type": "number"], "hasVideo": ["type": "boolean"], "hasAudio": ["type": "boolean"],
        ],
        "required": ["id", "path", "kind"],
    ]

    // MARK: Samples (tests and error help)

    /// A valid value for a field, as the JSON decoder would read it.
    static func sample(_ kind: Field.Kind) -> Any {
        switch kind {
        case .frames: return 12
        case .integer: return -3
        case .string: return "sample-id"
        case .strings: return ["sample-a", "sample-b"]
        case .bool: return true
        case .number: return 0.5
        case .choice(let values): return values.last ?? ""
        case .crop: return ["left": 0.1, "top": 0.05, "right": 0.1, "bottom": 0.0]
        case .offset: return ["x": 0.25, "y": -0.5]
        case .sourceTime: return ["value": 1001, "timescale": 30000]
        case .frameRate: return "30000/1001"
        case .mediaRef: return sampleMedia
        case .mediaRefs: return [sampleMedia]
        case .copiedClips:
            return [["clip": ["id": "c1", "mediaID": "m1", "start": 0, "duration": 10, "sourceIn": ["value": 0, "timescale": 1]] as [String: Any],
                     "kind": "video", "trackOffset": 0] as [String: Any]]
        case .commands: return [["op": "splitClips", "atFrame": 5] as [String: Any]]
        }
    }

    private static let sampleMedia: [String: Any] = ["id": "m1", "path": "/tmp/m1.mov", "kind": "video", "duration": 1.5, "hasVideo": true, "hasAudio": true]

    /// What a field expects, in words, for error messages.
    static func expectation(_ kind: Field.Kind) -> String {
        switch kind {
        case .frames: return "a whole number of frames, 0 or more"
        case .integer: return "a whole number"
        case .string: return "a string id"
        case .strings: return "an array of string ids"
        case .bool: return "true or false"
        case .number: return "a number"
        case .choice(let values): return "one of " + values.map { "\"\($0)\"" }.joined(separator: ", ")
        case .crop: return "an object like {\"left\": 0.1, \"right\": 0.1}"
        case .offset: return "an object like {\"x\": 0.25, \"y\": 0}"
        case .sourceTime: return "seconds (e.g. 1.5) or {\"value\": 1001, \"timescale\": 30000}"
        case .frameRate: return "30 or \"30000/1001\""
        case .mediaRef, .mediaRefs: return "probed media (use editor_media instead)"
        case .copiedClips: return "copied clips"
        case .commands: return "an array of commands"
        }
    }

    // MARK: Decoding with errors an agent can act on

    /// Decodes one command object, explaining failures by key.
    static func decode(_ object: [String: Any]) throws -> EditCommand {
        guard let opName = object["op"] as? String else {
            throw EditError("missing \"op\"; every command is an object like {\"op\": \"insertClip\", …}. Ops: \(EditCommand.allOps.joined(separator: ", "))")
        }
        guard let op = op(opName) else {
            throw EditError("unknown op \"\(opName)\"; valid ops: \(EditCommand.allOps.joined(separator: ", "))")
        }
        let missing = op.fields.filter { $0.required && object[$0.name] == nil }.map(\.name)
        if !missing.isEmpty {
            throw EditError("\(opName) is missing \(missing.map { "\"\($0)\"" }.joined(separator: ", ")); it needs "
                            + op.fields.filter(\.required).map { "\($0.name) (\(expectation($0.kind)))" }.joined(separator: ", "))
        }
        let known = Set(op.fields.map(\.name) + ["op"])
        let unknown = object.keys.filter { !known.contains($0) }.sorted()
        if !unknown.isEmpty {
            throw EditError("\(opName) has no key \(unknown.map { "\"\($0)\"" }.joined(separator: ", ")); its keys are "
                            + op.fields.map(\.name).joined(separator: ", "))
        }
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object) else {
            throw EditError("\(opName) isn't valid JSON")
        }
        do {
            return try JSONDecoder().decode(EditCommand.self, from: data)
        } catch let error as DecodingError {
            throw EditError("\(opName): " + explain(error, op: op))
        }
    }

    private static func explain(_ error: DecodingError, op: Op) -> String {
        func field(_ path: [CodingKey]) -> Field? { path.first.flatMap { key in op.fields.first { $0.name == key.stringValue } } }
        func name(_ path: [CodingKey]) -> String { path.map(\.stringValue).joined(separator: ".") }
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            let key = name(context.codingPath)
            if let field = field(context.codingPath) { return "\"\(key)\" should be \(expectation(field.kind))" }
            return "\"\(key)\" has the wrong type: \(context.debugDescription)"
        case .keyNotFound(let key, let context):
            return "missing \"\(name(context.codingPath + [key]))\""
        case .dataCorrupted(let context):
            let key = name(context.codingPath)
            let detail = context.debugDescription
            if let field = field(context.codingPath) {
                return "\"\(key)\" is invalid (\(detail)); it should be \(expectation(field.kind))"
            }
            return key.isEmpty ? detail : "\"\(key)\": \(detail)"
        @unknown default:
            return error.localizedDescription
        }
    }
}
