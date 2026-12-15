import AppKit
import AVFoundation

/// One editor window the assistant's tools act on: its live session (the
/// timeline animates and undo works as for the user's own edits), its
/// timeline view if any, and the exports the tools started.
@MainActor final class EditorToolTarget {
    /// Routes MCP requests here: `/mcp/<id>`.
    let id: String
    private(set) weak var session: EditorSession?
    /// The window's timeline view, driven only through selectors it answers.
    weak var timeline: NSView?
    var workspace: URL?
    var exports: [String: EditorExportJob] = [:]
    /// The project right after the tools' last change, and its undo name:
    /// `editor_apply`'s undo only takes back a step the tools made.
    var agentProject: Project?
    var agentActionName: String?

    init(session: EditorSession, timeline: NSView? = nil, workspace: URL? = nil, id: String = UUID().uuidString) {
        self.id = id
        self.session = session
        self.timeline = timeline
        self.workspace = workspace
    }

    /// Where relative paths resolve: the project's folder, else the workspace, else Documents.
    var folder: URL {
        session?.fileURL?.deletingLastPathComponent() ?? workspace ?? AgentSession.defaultDirectory
    }

    /// A path the agent gave, relative to `folder` unless absolute (or `~`).
    func url(for path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded).standardizedFileURL
            : folder.appendingPathComponent(expanded).standardizedFileURL
    }

    /// A path as the agent should see it: relative to `folder` when inside it.
    func display(_ path: String) -> String {
        let base = folder.standardizedFileURL.path
        let full = URL(fileURLWithPath: path).standardizedFileURL.path
        return full.hasPrefix(base + "/") ? String(full.dropFirst(base.count + 1)) : full
    }
}

/// What a tool returns: JSON text for the agent, any JPEG frames, and a
/// short line for the transcript.
struct EditorToolResult {
    var text: String
    var images: [Data] = []
    var isError = false
    var summary: String

    static func json(_ json: OrderedJSON, summary: String, images: [Data] = []) -> EditorToolResult {
        EditorToolResult(text: json.text, images: images, summary: summary)
    }

    static func failure(_ message: String, summary: String) -> EditorToolResult {
        EditorToolResult(text: message, isError: true, summary: summary)
    }

    /// MCP `content` blocks.
    var mcpContent: [[String: Any]] {
        [["type": "text", "text": text]] + images.map { ["type": "image", "data": $0.base64EncodedString(), "mimeType": "image/jpeg"] }
    }

    /// Messages API `tool_result` content blocks.
    var apiContent: [[String: Any]] {
        [["type": "text", "text": text]] + images.map {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
        }
    }
}

/// The assistant's video editing tools, shared by the in-app MCP server
/// (Claude Code, Codex) and the Messages API loop. Every tool hops to the
/// main actor and acts on the window's live `EditorSession`.
enum EditorAgentTools {
    /// The MCP server's name in transcripts ("Used Video Editor · …").
    static let displayName = "Video Editor"
    static let names = ["editor_get", "editor_apply", "editor_media", "editor_view", "editor_playback", "editor_export", "editor_handoff"]
    /// The undo name when the agent gives none.
    static let defaultActionName = "Assistant Edit"
    /// Clips `editor_get` lists before it asks for a narrower request.
    static let defaultClipLimit = 150

    // MARK: Definitions

    static let conventions = """
    Units: timeline positions and lengths are whole frames at the project's frame rate (editor_get → project.fps); \
    frame 0 is the start, a clip covers [start, end) and end = start + duration. Timecode is HH:MM:SS:FF at the \
    nominal rate (frames counted 0…fps-1); tools that take a frame also accept a timecode string. Source positions \
    (sourceIn) are seconds into the media file. Ids are opaque strings from editor_get / editor_apply results \
    (tracks are often "V1", "A1"-like ids but always use the ids returned, never names or guesses).
    """

    static var definitions: [(name: String, description: String, schema: [String: Any])] {
        [
            ("editor_get", """
             Read the open video project: format (size, fps), duration, playhead, selection, the media pool and every \
             track's clips (id, track, start/end/duration in frames and timecode, sourceIn/out in seconds, handles = unused \
             source frames before/after the clip, which cross dissolves need, linked clips, fades/opacity/crop/transform) \
             and transitions. Call it before editing, and again after other changes: ids and frames change with every edit \
             (a split makes a new id for the right part). Large projects: narrow it with tracks, from/to, clips or \
             detail "overview" (tracks only). \(conventions)
             """, [
                "type": "object",
                "properties": [
                    "detail": ["type": "string", "enum": ["overview", "clips", "full"],
                               "description": "overview: settings, pool and per-track counts only; clips (default): every clip compactly; full: also exact rational sourceIn and linked clip ids."],
                    "tracks": ["type": "array", "items": ["type": "string"], "description": "Only these tracks (ids or names like \"V1\")."],
                    "from": frameSchema("Only clips and transitions ending after this frame."),
                    "to": frameSchema("Only clips and transitions starting before this frame."),
                    "clips": ["type": "array", "items": ["type": "string"], "description": "Only these clip ids."],
                    "media": ["type": "boolean", "description": "Include the media pool (default true)."],
                    "limit": ["type": "integer", "minimum": 1, "description": "Most clips to list (default \(defaultClipLimit))."],
                ],
                "additionalProperties": false,
            ] as [String: Any]),
            ("editor_apply", """
             Edit the timeline: apply a list of EditCommand objects in order, atomically, as ONE undo step the user can \
             undo (name it with actionName, e.g. "Add B with dissolve"). All or nothing: if any command fails, nothing is \
             applied and the error names the command's index and why; fix it and resend the whole list. The edit animates \
             in the user's timeline. Returns the ids created, changed and removed, the resulting clips and transitions, \
             and the new duration. dryRun: true checks the list and reports the result without applying it (created ids \
             are then provisional). undo: true takes back the last editor_apply/editor_media change, only if the user \
             hasn't changed anything since.
             Referring to new things: give a command "as": "name"; later commands in the same list can use "$name" for \
             its new clip (for insertClip, the clip on the target track; for addTransition, the transition; for \
             addTrack, the track), "$name.audio" for the linked audio clip it created, "$name.video", \
             "$name.transition", "$name.track". E.g. [{"op":"insertClip","mediaID":"…","track":"V1","at":300,"as":"b"}, \
             {"op":"setClip","id":"$b","fadeOut":15}].
             Semantics: overwrite (default) replaces what a clip lands on; insert and ripple push later clips (on the \
             edited tracks and tracks with linked clips) to make or close room. A video clip placed with its sound gets a \
             linked audio clip: linked clips move, trim, split and delete together. A crossDissolve of d frames is \
             centred on the cut and needs unused source on both sides (handles): ≥ d/2 frames after the left clip's end \
             (its handles.tail) and ≥ d - d/2 before the right clip's start (its handles.head); it is shortened to what \
             exists, and refused with none. A clip that uses its media to the end has no tail handle: trim its tail \
             first (or start the next clip later in its source with sourceIn). Fades are per clip (fadeIn/fadeOut \
             frames); fade a video clip and its linked audio clip separately. \(conventions)
             """, [
                "type": "object",
                "properties": [
                    "commands": ["type": "array", "items": EditCommandSchema.commandSchema,
                                 "description": "EditCommand objects, applied in order. Each is a flat object named by \"op\"."],
                    "actionName": ["type": "string", "description": "The undo menu's name for this edit (\"Undo <actionName>\"). Default \"\(defaultActionName)\"."],
                    "dryRun": ["type": "boolean", "description": "Check and describe the result without applying it."],
                    "undo": ["type": "boolean", "description": "Instead of commands: undo the tools' last change (if it's still the latest)."],
                ],
                "additionalProperties": false,
            ] as [String: Any]),
            ("editor_media", """
             The media pool. action "list" (default): every pool item with its id, kind, duration, fps, size and sound. \
             "probe": read files without adding them. "import": add files to the pool (one undo step) and return their \
             media ids, which insertClip takes. Paths are relative to the project's folder, or absolute. Files already \
             in the pool are reported with their existing id. Results include duration (seconds and frames at the \
             project rate), fps, dimensions and audio (channels, sample rate).
             """, [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["list", "probe", "import"]],
                    "paths": ["type": "array", "items": ["type": "string"], "description": "Files to probe or import."],
                ],
                "additionalProperties": false,
            ] as [String: Any]),
            ("editor_view", """
             See the edit: render the composed output frame (all tracks, crops, fades and transitions, as the viewer and \
             an export show it) as a JPEG, plus a line per frame saying which clips are visible there. Default: the \
             frame under the playhead. With from/to/count, a contact sheet of count frames spread from `from` to `to` \
             (inclusive), each labelled with its frame and timecode. Use it after editing to check cuts, crops, \
             dissolves and fades land where intended.
             """, [
                "type": "object",
                "properties": [
                    "frame": frameSchema("The frame to render (default: the playhead)."),
                    "from": frameSchema("Contact sheet: first frame."),
                    "to": frameSchema("Contact sheet: last frame (default: the last frame of the timeline)."),
                    "count": ["type": "integer", "minimum": 2, "maximum": 16, "description": "Contact sheet: how many frames (2–16)."],
                    "width": ["type": "integer", "minimum": 160, "maximum": 1920, "description": "Width in pixels of the image (or of each sheet tile). Default 640 (sheet tiles 320)."],
                ],
                "additionalProperties": false,
            ] as [String: Any]),
            ("editor_playback", """
             Pilot the editor's UI: action "seek" (to frame), "play", "pause", "select" (clips and/or transitions by id; \
             add: true extends the selection, an empty list clears it), "reveal" (scroll and zoom the timeline to show \
             frames from…to), or "state" (default). Returns the playhead, whether it's playing and the selection. Only \
             play when the user asks to watch something.
             """, [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["state", "seek", "play", "pause", "select", "reveal"]],
                    "frame": frameSchema("seek: the frame to go to."),
                    "clips": ["type": "array", "items": ["type": "string"], "description": "select: clip ids."],
                    "transitions": ["type": "array", "items": ["type": "string"], "description": "select: transition ids."],
                    "add": ["type": "boolean", "description": "select: add to the selection instead of replacing it."],
                    "from": frameSchema("reveal: first frame."),
                    "to": frameSchema("reveal: last frame."),
                ],
                "additionalProperties": false,
            ] as [String: Any]),
            ("editor_export", """
             Render the timeline to a movie file, in the background. action "start" (needs path; returns an exportID), \
             "status" (progress 0–1 and state; wait: seconds to wait for it to finish, up to 120), "cancel". codec \
             h264 (default), hevc or proRes422 (mov only); container from the path's extension (.mp4/.mov) or given; \
             resolution project (default), 2160, 1080 or 720. Paths are relative to the project's folder or absolute; \
             an existing file is only replaced with overwrite: true. Only export when the user asks for a file.
             """, [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["start", "status", "cancel"]],
                    "path": ["type": "string", "description": "Destination movie file."],
                    "codec": ["type": "string", "enum": ExportPreset.Codec.allCases.map(\.rawValue)],
                    "container": ["type": "string", "enum": ExportPreset.Container.allCases.map(\.rawValue)],
                    "resolution": ["type": "string", "enum": ["project", "2160", "1080", "720"]],
                    "overwrite": ["type": "boolean"],
                    "exportID": ["type": "string", "description": "status/cancel: which export (default: the latest)."],
                    "wait": ["type": "number", "minimum": 0, "maximum": 120, "description": "status: seconds to wait for it to finish."],
                ],
                "additionalProperties": false,
            ] as [String: Any]),
            ("editor_handoff", """
             Hand the edit itself (not a rendered movie) to DaVinci Resolve or Final Cut Pro for finishing work Catalog \
             doesn't do (grading, effects, advanced transitions). action "export" (default) writes the timeline as \
             FCPXML \(FCPXMLWriter.version) (both apps import it) and, with app, hands it over: Final Cut Pro is asked to \
             open the file; Resolve can't be handed a file, so it is opened and the file shown in Finder, and the user \
             imports it with File ▸ Import ▸ Timeline (say so). "preview" returns only the report. "reveal" shows the \
             media files of the given clips (default: the selection, else every clip) in Finder. path defaults to \
             <project>.fcpxml beside the project; collectMedia copies every pool file into "<name> Media" beside it and \
             points the timeline there. The result's report lists what was written differently (approximated) or left \
             out (dropped): relay the dropped items to the user. Only hand off or open apps when the user asks.
             """, [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["export", "preview", "reveal"]],
                    "app": ["type": "string", "enum": ["resolve", "finalCutPro", "none"], "description": "export: the app to hand the file to (default none: just write it)."],
                    "path": ["type": "string", "description": "export: destination .fcpxml file (relative to the project's folder, or absolute)."],
                    "collectMedia": ["type": "boolean", "description": "export: copy the media into a folder beside the file (default false: reference it where it is)."],
                    "open": ["type": "boolean", "description": "export with app: hand the file to the app (default true); false only writes it."],
                    "overwrite": ["type": "boolean", "description": "export: replace an existing file at path."],
                    "clips": ["type": "array", "items": ["type": "string"], "description": "reveal: clip ids."],
                ],
                "additionalProperties": false,
            ] as [String: Any]),
        ]
    }

    private static func frameSchema(_ description: String) -> [String: Any] {
        ["anyOf": [["type": "integer", "minimum": 0], ["type": "string"]], "description": description + " A frame number or a timecode \"HH:MM:SS:FF\"."]
    }

    /// For MCP's `tools/list`.
    static var mcpTools: [[String: Any]] {
        definitions.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] }
    }

    /// For the Messages API.
    static var apiTools: [[String: Any]] {
        definitions.map { ["name": $0.name, "description": $0.description, "input_schema": $0.schema] }
    }

    /// How a call reads in the transcript (present tense; the panel makes it past).
    static func label(tool: String, input: [String: Any]) -> String? {
        switch tool {
        case "editor_get": return "Reading the edit"
        case "editor_apply":
            if input["undo"] as? Bool == true { return "Editing the timeline · undo" }
            let name = (input["actionName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let count = (input["commands"] as? [Any])?.count
            let dry = input["dryRun"] as? Bool == true ? " (dry run)" : ""
            return "Editing the timeline" + (name.map { " · " + $0 } ?? count.map { " · \($0) change\($0 == 1 ? "" : "s")" } ?? "") + dry
        case "editor_media":
            let action = input["action"] as? String ?? "list"
            return action == "list" ? "Reading the media pool" : "Using \(displayName) · \(action) media"
        case "editor_view":
            if input["count"] != nil { return "Using \(displayName) · contact sheet" }
            return "Using \(displayName) · view frame" + (input["frame"].map { " \($0)" } ?? "")
        case "editor_playback": return "Using \(displayName) · " + (input["action"] as? String ?? "state")
        case "editor_export": return "Using \(displayName) · export " + (input["action"] as? String ?? "")
        case "editor_handoff":
            let action = input["action"] as? String ?? "export"
            if action == "export", let app = (input["app"] as? String).flatMap(ProApp.init(name:)) { return "Using \(displayName) · open in \(app.displayName)" }
            return "Using \(displayName) · " + (action == "export" ? "export timeline" : action == "reveal" ? "reveal clips" : "handoff preview")
        default: return nil
        }
    }

    // MARK: Calling

    @MainActor
    static func call(_ name: String, _ input: [String: Any], target: EditorToolTarget) async -> EditorToolResult {
        guard let session = target.session else {
            return .failure("The editor window for this project has closed, so its tools are gone.", summary: "Editor closed")
        }
        let summary = label(tool: name, input: input) ?? name
        do {
            switch name {
            case "editor_get": return try get(input, session: session, target: target)
            case "editor_apply": return try apply(input, session: session, target: target)
            case "editor_media": return try await media(input, session: session, target: target)
            case "editor_view": return try await EditorFrameGrabber.view(input, session: session)
            case "editor_playback": return try playback(input, session: session, target: target)
            case "editor_export": return try await export(input, session: session, target: target)
            case "editor_handoff": return try await handoff(input, session: session, target: target)
            default: return .failure("Unknown tool \(name); tools: \(names.joined(separator: ", "))", summary: name)
            }
        } catch let error as EditError {
            return .failure(error.message, summary: summary)
        } catch {
            return .failure(error.localizedDescription, summary: summary)
        }
    }

    // MARK: Arguments

    /// A frame from a number or a timecode string.
    static func frame(_ value: Any?, key: String, fps: FrameRate) throws -> Int? {
        guard let value, !(value is NSNull) else { return nil }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let double = number.doubleValue
            guard double.isFinite, double == double.rounded() else { throw EditError("\(key) must be a whole frame number, not \(double)") }
            return Int(double)
        }
        if let text = value as? String {
            if let whole = Int(text.trimmingCharacters(in: .whitespaces)) { return whole }
            if let parsed = Timecode.frame(from: text, fps: fps) { return parsed }
            throw EditError("\(key) \"\(text)\" isn't a frame number or a timecode like 00:00:10:00")
        }
        throw EditError("\(key) must be a frame number or a timecode string")
    }

    static func strings(_ value: Any?, key: String) throws -> [String]? {
        guard let value, !(value is NSNull) else { return nil }
        if let single = value as? String { return [single] }
        guard let list = value as? [Any], let strings = list as? [String] else { throw EditError("\(key) must be an array of strings") }
        return strings
    }

    // MARK: Describing the project

    static func tc(_ frame: Int, _ fps: FrameRate) -> String { Timecode.string(frame, fps: fps) }

    static func fpsText(_ fps: FrameRate) -> String {
        fps.den == 1 ? "\(fps.num)" : String(format: "%.3f (%@)", fps.framesPerSecond, fps.description)
    }

    /// A clip as the agent reads it.
    static func clipJSON(_ clip: Clip, track: Track, kind: TrackKind, project: Project, full: Bool) -> OrderedJSON {
        let fps = project.settings.fps
        let media = project.media(clip.mediaID)
        let handles = project.handles(of: clip)
        func handle(_ value: Int) -> OrderedJSON { value >= Handles.unbounded ? .string("unlimited") : .int(value) }
        var pairs: [(String, OrderedJSON?)] = [
            ("id", .string(clip.id)),
            ("track", .string(track.name.isEmpty ? track.id : track.name)),
            ("trackID", track.name == track.id ? nil : .string(track.id)),
            ("media", .string(media?.name ?? "missing media")),
            ("mediaID", .string(clip.mediaID)),
            ("start", .int(clip.start)), ("end", .int(clip.end)), ("duration", .int(clip.duration)),
            ("tc", .string("\(tc(clip.start, fps))–\(tc(clip.end, fps))")),
            ("sourceIn", .number(clip.sourceIn.seconds)),
            ("sourceOut", .number(clip.sourceOut(at: fps).seconds)),
            ("handles", .obj([("head", handle(handles.head)), ("tail", handle(handles.tail))])),
            ("linkID", clip.linkID.map(OrderedJSON.string)),
        ]
        if !clip.enabled { pairs.append(("enabled", .bool(false))) }
        if clip.volume != 0 { pairs.append(("volume", .number(clip.volume))) }
        if clip.fadeIn != 0 { pairs.append(("fadeIn", .int(clip.fadeIn))) }
        if clip.fadeOut != 0 { pairs.append(("fadeOut", .int(clip.fadeOut))) }
        if kind == .video {
            if clip.opacity != 1 { pairs.append(("opacity", .number(clip.opacity))) }
            if clip.crop != .none {
                pairs.append(("crop", .obj([("left", .number(clip.crop.left)), ("top", .number(clip.crop.top)),
                                            ("right", .number(clip.crop.right)), ("bottom", .number(clip.crop.bottom))])))
            }
            if clip.position != .zero { pairs.append(("position", .obj([("x", .number(clip.position.x)), ("y", .number(clip.position.y))]))) }
            if clip.scale != 1 { pairs.append(("scale", .number(clip.scale))) }
            if clip.rotation != 0 { pairs.append(("rotation", .number(clip.rotation))) }
        }
        if full {
            pairs.append(("sourceInExact", .obj([("value", .int(Int(clip.sourceIn.value))), ("timescale", .int(Int(clip.sourceIn.timescale)))])))
            let linked = project.linkedClips(of: clip.id).filter { $0 != clip.id }
            if !linked.isEmpty { pairs.append(("linkedClips", .strings(linked))) }
        }
        return .obj(pairs)
    }

    static func transitionJSON(_ transition: Transition, track: Track, project: Project) -> OrderedJSON {
        let fps = project.settings.fps
        let range = project.range(of: transition)
        return .obj([
            ("id", .string(transition.id)),
            ("track", .string(track.name.isEmpty ? track.id : track.name)),
            ("kind", .string(transition.kind.rawValue)),
            ("duration", .int(transition.duration)),
            ("leftClip", .string(transition.leftClip)), ("rightClip", .string(transition.rightClip)),
            ("cut", project.clip(transition.rightClip).map { .int($0.start) }),
            ("from", range.map { .int($0.lowerBound) }), ("to", range.map { .int($0.upperBound) }),
            ("tc", range.map { .string("\(tc($0.lowerBound, fps))–\(tc($0.upperBound, fps))") }),
        ])
    }

    @MainActor
    static func mediaJSON(_ media: MediaRef, project: Project, target: EditorToolTarget, offline: String? = nil,
                          audio: (channels: Int, sampleRate: Double)? = nil) -> OrderedJSON {
        let fps = project.settings.fps
        let uses = project.trackAddresses.reduce(0) { $0 + project[track: $1].clips.filter { $0.mediaID == media.id }.count }
        return .obj([
            ("id", .string(media.id)),
            ("name", .string(media.name)),
            ("path", .string(target.display(media.path))),
            ("kind", .string(media.kind.rawValue)),
            ("duration", media.kind == .image ? .string("still (any length; 5 s by default)") : .number(media.duration)),
            ("frames", media.kind == .image ? nil : .int(fps.frame(atSeconds: media.duration))),
            ("fps", media.fps > 0 ? .number(media.fps) : nil),
            ("size", media.size == .zero ? nil : .string("\(media.size.width)x\(media.size.height)")),
            ("video", .bool(media.hasVideo)),
            ("audio", .bool(media.hasAudio)),
            ("audioChannels", audio.map { .int($0.channels) }),
            ("audioSampleRate", audio.map { .number($0.sampleRate) }),
            ("clips", .int(uses)),
            ("offline", offline.map(OrderedJSON.string)),
        ])
    }

    // MARK: editor_get

    @MainActor
    static func get(_ input: [String: Any], session: EditorSession, target: EditorToolTarget) throws -> EditorToolResult {
        let project = session.project
        let fps = project.settings.fps
        let detail = input["detail"] as? String ?? "clips"
        guard ["overview", "clips", "full"].contains(detail) else { throw EditError("detail must be overview, clips or full") }
        let from = try frame(input["from"], key: "from", fps: fps)
        let to = try frame(input["to"], key: "to", fps: fps)
        let onlyTracks = try strings(input["tracks"], key: "tracks").map(Set.init)
        let onlyClips = try strings(input["clips"], key: "clips").map(Set.init)
        let limit = max(1, (input["limit"] as? Int) ?? defaultClipLimit)
        var listed = 0, skipped = 0
        var tracks: [OrderedJSON] = []
        for address in project.trackAddresses {
            let track = project[track: address]
            if let onlyTracks, !onlyTracks.contains(track.id), !onlyTracks.contains(track.name) { continue }
            func inRange(_ range: Range<Int>) -> Bool { (from.map { range.upperBound > $0 } ?? true) && (to.map { range.lowerBound < $0 } ?? true) }
            var pairs: [(String, OrderedJSON?)] = [
                ("id", .string(track.id)), ("name", .string(track.name)), ("kind", .string(address.kind.rawValue)),
                ("index", .int(address.index)),
                ("muted", track.muted ? .bool(true) : nil), ("hidden", track.hidden ? .bool(true) : nil), ("locked", track.locked ? .bool(true) : nil),
                ("clipCount", .int(track.clips.count)),
                ("end", track.clips.last.map { .int($0.end) }),
            ]
            if detail != "overview" {
                var clips: [OrderedJSON] = []
                for clip in track.clips where inRange(clip.range) && (onlyClips?.contains(clip.id) ?? true) {
                    guard listed < limit else { skipped += 1; continue }
                    listed += 1
                    clips.append(clipJSON(clip, track: track, kind: address.kind, project: project, full: detail == "full"))
                }
                pairs.append(("clips", .array(clips)))
                let transitions = track.transitions.filter { transition in
                    (project.range(of: transition).map(inRange) ?? true)
                        && (onlyClips.map { $0.contains(transition.leftClip) || $0.contains(transition.rightClip) } ?? true)
                }
                if !transitions.isEmpty { pairs.append(("transitions", .array(transitions.map { transitionJSON($0, track: track, project: project) }))) }
            } else if !track.transitions.isEmpty {
                pairs.append(("transitionCount", .int(track.transitions.count)))
            }
            tracks.append(.obj(pairs))
        }
        var notes: [String] = []
        if skipped > 0 {
            notes.append("\(skipped) more clips not listed (limit \(limit)); narrow with tracks, from/to or clips, or raise limit.")
        }
        if session.isReadOnly { notes.append("The project is read-only (saved by a newer Catalog): edits will be refused.") }
        let offline = project.media.filter { session.offlineMedia[$0.id] != nil }
        if !offline.isEmpty { notes.append("Offline media (file missing or unreadable): \(offline.map(\.name).joined(separator: ", ")); its clips show as black.") }
        let duration = project.duration
        let json = OrderedJSON.obj([
            ("project", .obj([
                ("file", session.fileURL.map { .string($0.path) } ?? .null),
                ("folder", .string(target.folder.path)),
                ("width", .int(project.settings.width)), ("height", .int(project.settings.height)),
                ("fps", .string(fpsText(fps))),
                ("sampleRate", .int(project.settings.sampleRate)),
                ("duration", .int(duration)), ("durationTC", .string(tc(duration, fps))),
                ("readOnly", session.isReadOnly ? .bool(true) : nil),
            ])),
            ("playhead", .obj([("frame", .int(session.playhead)), ("tc", .string(tc(session.playhead, fps)))])),
            ("selection", .obj([("clips", .strings(session.selection.clips.sorted())), ("transitions", .strings(session.selection.transitions.sorted()))])),
            ("undo", .obj([("canUndo", .bool(session.canUndo)), ("undoName", session.undoActionName.map(OrderedJSON.string)),
                           ("redoName", session.redoActionName.map(OrderedJSON.string))])),
            ("media", input["media"] as? Bool == false ? nil : .array(project.media.map {
                mediaJSON($0, project: project, target: target, offline: session.offlineMedia[$0.id])
            })),
            ("tracks", .array(tracks)),
            ("notes", notes.isEmpty ? nil : .strings(notes)),
        ])
        return .json(json, summary: "Read the edit")
    }

    // MARK: editor_apply

    @MainActor
    static func apply(_ input: [String: Any], session: EditorSession, target: EditorToolTarget) throws -> EditorToolResult {
        if input["undo"] as? Bool == true { return try undo(session: session, target: target) }
        guard let list = input["commands"] as? [Any], !list.isEmpty else {
            throw EditError("commands must be a non-empty array of command objects, e.g. [{\"op\": \"splitClips\", \"atFrame\": 90}]")
        }
        guard !session.isReadOnly else { throw EditError("this project is from a newer version of Catalog and is open read-only") }
        let actionName = (input["actionName"] as? String).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? defaultActionName
        let dryRun = input["dryRun"] as? Bool == true
        let before = session.project
        var project = before
        var labels: [String: String] = [:]
        var notes: [String] = []
        for (index, raw) in list.enumerated() {
            guard var object = raw as? [String: Any] else {
                throw EditError("command \(index) isn't an object; each command is like {\"op\": \"splitClips\", \"atFrame\": 90}. Nothing was applied.")
            }
            let op = object["op"] as? String ?? "?"
            let label = object.removeValue(forKey: "as")
            do {
                if let label, !(label is String) { throw EditError("\"as\" must be a string label") }
                object = try resolve(object, labels: labels) as! [String: Any]
                let command = try EditCommandSchema.decode(object)
                let result = try project.applying(command)
                notes += Self.notes(for: command, result: result)
                project = result.project
                if let label = label as? String {
                    guard !label.isEmpty, !label.contains("."), !label.hasPrefix("$") else { throw EditError("\"as\" labels are plain names like \"b\" (no dots or $)") }
                    for (key, id) in Self.labels(for: command, result: result) { labels[key.isEmpty ? label : label + "." + key] = id }
                }
            } catch let error as EditError {
                let before = index > 0 ? " Commands 0–\(index - 1) were valid." : ""
                throw EditError("command \(index) (\(op)) failed: \(error.message). Nothing was applied (editor_apply is all-or-nothing); fix command \(index) and send the whole list again.\(before)")
            }
        }
        let diff = ProjectDiff(from: before, to: project)
        if !dryRun, !diff.isEmpty {
            try session.revert(to: project, actionName: actionName)
            target.agentProject = session.project
            target.agentActionName = actionName
        }
        if diff.isEmpty { notes.append("The commands changed nothing.") }
        let json = report(diff, project: project, header: [
            ("ok", .bool(true)),
            ("dryRun", dryRun ? .bool(true) : nil),
            ("applied", dryRun ? .bool(false) : .bool(!diff.isEmpty)),
            ("undoName", dryRun || diff.isEmpty ? nil : .string(actionName)),
            ("commands", .int(list.count)),
            ("labels", labels.isEmpty ? nil : .obj(labels.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })),
        ], notes: notes)
        return .json(json, summary: dryRun ? "Checked an edit" : "Edited the timeline · \(actionName)")
    }

    /// Replaces `"$label"` strings with the ids they name.
    private static func resolve(_ value: Any, labels: [String: String]) throws -> Any {
        switch value {
        case let text as String where text.hasPrefix("$") && text.count > 1:
            let key = String(text.dropFirst())
            guard let id = labels[key] else {
                let known = labels.keys.sorted().map { "$" + $0 }.joined(separator: ", ")
                throw EditError("unknown reference \"\(text)\"; " + (known.isEmpty ? "no earlier command in this list has an \"as\" label" : "labels so far: \(known)"))
            }
            return id
        case let object as [String: Any]:
            var resolved: [String: Any] = [:]
            for (key, inner) in object { resolved[key] = try resolve(inner, labels: labels) }
            return resolved
        case let array as [Any]:
            return try array.map { try resolve($0, labels: labels) }
        default:
            return value
        }
    }

    /// The ids a labelled command made: "" for its main one, then "audio", "video", "transition", "track", "media".
    private static func labels(for command: EditCommand, result: EditResult) -> [(String, String)] {
        let project = result.project
        let clips = result.diff.added(.clip)
        let video = clips.filter { project.address(ofClip: $0)?.track.kind == .video }
        let audio = clips.filter { project.address(ofClip: $0)?.track.kind == .audio }
        var main: String?
        switch command {
        case .insertClip(_, let track, let at, _, _, _, _, _):
            main = clips.first { id in project.track(ofClip: id)?.id == track && project.clip(id)?.start == at } ?? clips.first
        case .addTransition, .setTransition:
            main = result.diff.added(.transition).first
        case .addTrack:
            main = result.diff.added(.track).first
        case .importMedia:
            main = result.diff.added(.media).first
        default:
            main = clips.first ?? result.diff.added(.transition).first ?? result.diff.added(.track).first ?? result.diff.added(.media).first
        }
        var pairs: [(String, String)] = []
        if let main { pairs.append(("", main)) }
        if let first = audio.first { pairs.append(("audio", first)) }
        if let first = video.first { pairs.append(("video", first)) }
        if let first = result.diff.added(.transition).first { pairs.append(("transition", first)) }
        if let first = result.diff.added(.track).first { pairs.append(("track", first)) }
        if let first = result.diff.added(.media).first { pairs.append(("media", first)) }
        return pairs
    }

    /// Things the agent might not expect: a transition shortened to its handles.
    private static func notes(for command: EditCommand, result: EditResult) -> [String] {
        switch command {
        case .addTransition(_, _, _, let kind, let duration, _):
            guard let id = result.diff.added(.transition).first, let (_, transition) = result.project.transition(id),
                  transition.duration < duration else { return [] }
            return ["The \(kind.rawValue) was shortened from \(duration) to \(transition.duration) frames: that's all the handles at the cut allow (see the clips' handles in editor_get; trim the clips' ends inward for a longer one)."]
        case .setTransition(let id, _, let duration?):
            guard let (_, transition) = result.project.transition(id), transition.duration < duration else { return [] }
            return ["Transition \(id) was shortened to \(transition.duration) frames (requested \(duration)): that's all the handles allow."]
        default:
            return []
        }
    }

    /// The JSON describing a diff: ids by kind, then the clips and transitions as they now are.
    @MainActor
    static func report(_ diff: ProjectDiff, project: Project, header: [(String, OrderedJSON?)], notes: [String]) -> OrderedJSON {
        func ids(_ entries: [ProjectDiff.Entry]) -> OrderedJSON? {
            let kinds: [(ProjectDiff.Kind, String)] = [(.clip, "clips"), (.transition, "transitions"), (.track, "tracks"), (.media, "media")]
            let pairs: [(String, OrderedJSON?)] = kinds.map { kind, name in
                let list = entries.filter { $0.kind == kind }.map(\.id)
                return (name, list.isEmpty ? nil : .strings(list))
            }
            return entries.isEmpty ? nil : .obj(pairs)
        }
        let touched = Set(diff.added(.clip) + diff.changed(.clip))
        var clips: [OrderedJSON] = []
        var transitions: [OrderedJSON] = []
        let touchedTransitions = Set(diff.added(.transition) + diff.changed(.transition))
        for address in project.trackAddresses {
            let track = project[track: address]
            for clip in track.clips where touched.contains(clip.id) {
                clips.append(clipJSON(clip, track: track, kind: address.kind, project: project, full: false))
            }
            for transition in track.transitions where touchedTransitions.contains(transition.id) {
                transitions.append(transitionJSON(transition, track: track, project: project))
            }
        }
        let fps = project.settings.fps
        return .obj(header + [
            ("created", ids(diff.added)),
            ("changed", ids(diff.changed)),
            ("removed", ids(diff.removed)),
            ("settingsChanged", diff.settingsChanged ? .bool(true) : nil),
            ("clips", clips.isEmpty ? nil : .array(clips)),
            ("transitions", transitions.isEmpty ? nil : .array(transitions)),
            ("duration", .int(project.duration)),
            ("durationTC", .string(tc(project.duration, fps))),
            ("notes", notes.isEmpty ? nil : .strings(notes)),
        ])
    }

    @MainActor
    private static func undo(session: EditorSession, target: EditorToolTarget) throws -> EditorToolResult {
        guard let mine = target.agentProject, session.project == mine, session.canUndo else {
            let latest = session.undoActionName.map { "“\($0)”" } ?? "nothing"
            throw EditError("the latest change isn't one these tools made (the undo menu says \(latest)), so it wasn't undone; ask the user to undo, or make a new edit that reverses yours")
        }
        let before = session.project
        let name = session.undoActionName ?? target.agentActionName ?? defaultActionName
        session.undo()
        target.agentProject = nil
        let diff = ProjectDiff(from: before, to: session.project)
        let json = report(diff, project: session.project, header: [("ok", .bool(true)), ("undone", .string(name))], notes: [])
        return .json(json, summary: "Undid \(name)")
    }

    // MARK: editor_media

    @MainActor
    static func media(_ input: [String: Any], session: EditorSession, target: EditorToolTarget) async throws -> EditorToolResult {
        let action = input["action"] as? String ?? "list"
        switch action {
        case "list":
            let project = session.project
            let json = OrderedJSON.obj([
                ("folder", .string(target.folder.path)),
                ("media", .array(project.media.map { mediaJSON($0, project: project, target: target, offline: session.offlineMedia[$0.id]) })),
            ])
            return .json(json, summary: "Read the media pool")
        case "probe", "import":
            guard let paths = try strings(input["paths"], key: "paths"), !paths.isEmpty else {
                throw EditError("\(action) needs paths: files relative to \(target.folder.path) or absolute")
            }
            var entries: [OrderedJSON] = []
            var newRefs: [MediaRef] = []
            var probed: [(path: String, ref: MediaRef?, existing: String?, error: String?, audio: (Int, Double)?)] = []
            for path in paths {
                let url = target.url(for: path)
                if let existing = session.project.media.first(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == url.path }) {
                    probed.append((path, existing, existing.id, nil, await audioInfo(url)))
                    continue
                }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    probed.append((path, nil, nil, "no file at \(url.path)", nil))
                    continue
                }
                do {
                    let ref = try await MediaLibrary.probe(url)
                    probed.append((path, ref, nil, nil, await audioInfo(url)))
                    if !newRefs.contains(where: { $0.path == ref.path }) { newRefs.append(ref) }
                } catch {
                    probed.append((path, nil, nil, "can't be read as video, audio or an image: \(error.localizedDescription)", nil))
                }
            }
            var imported = false
            if action == "import", !newRefs.isEmpty {
                guard !session.isReadOnly else { throw EditError("this project is open read-only") }
                try session.apply(.importMedia(media: newRefs), actionName: "Import Media")
                target.agentProject = session.project
                target.agentActionName = "Import Media"
                imported = true
            }
            let project = session.project
            for item in probed {
                let status: String
                if item.error != nil { status = "error" } else if item.existing != nil { status = "alreadyInPool" } else { status = action == "import" ? "imported" : "probed" }
                var pairs: [(String, OrderedJSON?)] = [("path", .string(item.path)), ("status", .string(status))]
                if let error = item.error { pairs.append(("error", .string(error))) }
                if let ref = item.ref {
                    // After an import the pool's record (same path) is the one with the id to use.
                    let pooled = project.media.first { $0.path == ref.path } ?? ref
                    let info = mediaJSON(pooled, project: project, target: target, audio: item.audio.map { (channels: $0.0, sampleRate: $0.1) })
                    if case .object(var fields) = info {
                        if status == "probed" { fields.removeAll { $0.0 == "id" || $0.0 == "clips" } }
                        pairs += fields.map { ($0.0, Optional($0.1)) }
                    }
                }
                entries.append(.obj(pairs))
            }
            let json = OrderedJSON.obj([
                ("ok", .bool(probed.allSatisfy { $0.error == nil })),
                ("undoName", imported ? .string("Import Media") : nil),
                ("media", .array(entries)),
            ])
            let failed = probed.filter { $0.error != nil }.count
            var result = EditorToolResult.json(json, summary: action == "import" ? "Imported media" : "Probed media")
            if failed == probed.count { result.isError = true }
            return result
        default:
            throw EditError("action must be list, probe or import")
        }
    }

    /// Channel count and sample rate of a file's first audio track.
    static func audioInfo(_ url: URL) async -> (Int, Double)? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let formats = try? await track.load(.formatDescriptions), let format = formats.first,
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
        return (Int(description.mChannelsPerFrame), description.mSampleRate)
    }

    // MARK: editor_playback

    /// The timeline's optional reveal hook: `revealTimelineRange:` with an
    /// `NSDictionary` of `from` and `to` frames.
    static let revealSelector = NSSelectorFromString("revealTimelineRange:")

    @MainActor
    static func playback(_ input: [String: Any], session: EditorSession, target: EditorToolTarget) throws -> EditorToolResult {
        let fps = session.project.settings.fps
        let action = input["action"] as? String ?? "state"
        var notes: [String] = []
        switch action {
        case "state":
            break
        case "seek":
            guard let frame = try frame(input["frame"], key: "frame", fps: fps) else { throw EditError("seek needs frame") }
            let clamped = max(0, frame)
            if let transport = session.transport { transport.seek(toFrame: clamped) } else { session.playhead = clamped }
        case "play":
            guard let transport = session.transport else { throw EditError("this editor has no playback (no window)") }
            transport.play()
        case "pause":
            session.transport?.pause()
        case "select":
            let project = session.project
            let clips = try strings(input["clips"], key: "clips") ?? []
            let transitions = try strings(input["transitions"], key: "transitions") ?? []
            let unknownClips = clips.filter { project.clip($0) == nil }
            let unknownTransitions = transitions.filter { project.transition($0) == nil }
            guard unknownClips.isEmpty, unknownTransitions.isEmpty else {
                throw EditError("no clip or transition with id \((unknownClips + unknownTransitions).joined(separator: ", ")); get ids from editor_get")
            }
            var selection = input["add"] as? Bool == true ? session.selection : EditorSelection()
            selection.clips.formUnion(clips)
            selection.transitions.formUnion(transitions)
            session.selection = selection
        case "reveal":
            let from = try frame(input["from"], key: "from", fps: fps) ?? 0
            let to = try frame(input["to"], key: "to", fps: fps) ?? max(from + 1, session.project.duration)
            guard to > from else { throw EditError("reveal needs to > from") }
            if let timeline = target.timeline, timeline.responds(to: revealSelector) {
                timeline.perform(revealSelector, with: ["from": from, "to": to] as NSDictionary)
            } else if let timeline = target.timeline, from <= 0, to >= session.project.duration,
                      timeline.responds(to: #selector(TimelineView.zoomTimelineToFit(_:))) {
                timeline.perform(#selector(TimelineView.zoomTimelineToFit(_:)), with: nil)
            } else {
                notes.append(target.timeline == nil ? "There is no timeline view here, so nothing was revealed." :
                    "This timeline can't zoom to a range yet; the playhead moved to the range's start instead, which scrolls it into view.")
                if target.timeline != nil {
                    if let transport = session.transport { transport.seek(toFrame: from) } else { session.playhead = from }
                }
            }
        default:
            throw EditError("action must be state, seek, play, pause, select or reveal")
        }
        let playing = session.transport?.isPlaying ?? false
        let json = OrderedJSON.obj([
            ("playhead", .int(session.playhead)), ("tc", .string(tc(session.playhead, fps))),
            ("playing", .bool(playing)),
            ("duration", .int(session.project.duration)),
            ("selection", .obj([("clips", .strings(session.selection.clips.sorted())), ("transitions", .strings(session.selection.transitions.sorted()))])),
            ("notes", notes.isEmpty ? nil : .strings(notes)),
        ])
        return .json(json, summary: label(tool: "editor_playback", input: input) ?? "Playback")
    }

    // MARK: editor_export

    @MainActor
    static func export(_ input: [String: Any], session: EditorSession, target: EditorToolTarget) async throws -> EditorToolResult {
        let action = input["action"] as? String ?? (input["path"] != nil ? "start" : "status")
        switch action {
        case "start":
            guard let path = input["path"] as? String, !path.isEmpty else { throw EditError("start needs path, e.g. \"Export/cut.mp4\"") }
            var url = target.url(for: path)
            var container: ExportPreset.Container
            if let name = input["container"] as? String {
                guard let given = ExportPreset.Container(rawValue: name) else { throw EditError("container must be mp4 or mov") }
                container = given
                if url.pathExtension.isEmpty { url.appendPathExtension(given.rawValue) }
                guard url.pathExtension.lowercased() == given.rawValue else { throw EditError("the path ends .\(url.pathExtension) but container is \(name); make them match") }
            } else {
                guard let fromExtension = ExportPreset.Container(rawValue: url.pathExtension.lowercased()) else {
                    throw EditError("the path must end .mp4 or .mov (or pass container)")
                }
                container = fromExtension
            }
            let codecName = input["codec"] as? String ?? "h264"
            guard let codec = ExportPreset.Codec(rawValue: codecName) else { throw EditError("codec must be h264, hevc or proRes422") }
            let resolutionName = (input["resolution"] as? String ?? (input["resolution"] as? Int).map(String.init) ?? "project").lowercased()
            let resolutions: [String: ExportPreset.Resolution] = ["project": .project, "2160": .p2160, "p2160": .p2160, "4k": .p2160,
                                                                  "1080": .p1080, "p1080": .p1080, "720": .p720, "p720": .p720]
            guard let resolution = resolutions[resolutionName] else { throw EditError("resolution must be project, 2160, 1080 or 720") }
            let preset = ExportPreset(codec: codec, container: container, resolution: resolution)
            guard preset.isValid else { throw EditError("ProRes goes in a .mov file") }
            let destination = url.standardizedFileURL.path
            let protected = session.project.media.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path } + [session.fileURL?.standardizedFileURL.path].compactMap { $0 }
            guard !protected.contains(destination) else { throw EditError("\(path) is the project or one of its media files; export somewhere else") }
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isFolder), isFolder.boolValue else {
                throw EditError("the folder \(url.deletingLastPathComponent().path) doesn't exist")
            }
            if FileManager.default.fileExists(atPath: destination), input["overwrite"] as? Bool != true {
                throw EditError("\(destination) already exists; pass overwrite: true to replace it")
            }
            if target.exports.values.contains(where: { $0.url.path == destination && $0.state == .running }) {
                throw EditError("an export to \(destination) is already running")
            }
            guard session.project.duration > 0 else { throw EditError("the timeline is empty; there's nothing to export") }
            await session.waitForMedia()
            let built = session.composition
            let job = EditorExportJob(url: url, preset: preset)
            if !built.offlineClipIDs.isEmpty { job.notes.append("\(built.offlineClipIDs.count) clips use offline media and export as black.") }
            target.exports[job.id] = job
            target.exports = target.exports.filter { $0.value.state == .running || $0.value.started > Date().addingTimeInterval(-3600) }
            job.start(built)
            return .json(job.json(target: target), summary: "Started an export")
        case "status", "cancel":
            let job: EditorExportJob?
            if let id = input["exportID"] as? String {
                guard let found = target.exports[id] else { throw EditError("no export with id \(id)") }
                job = found
            } else {
                job = target.exports.values.max { $0.started < $1.started }
            }
            guard let job else { throw EditError("no export has been started here") }
            if action == "cancel" {
                job.cancel()
            } else if let wait = (input["wait"] as? NSNumber)?.doubleValue, wait > 0 {
                let deadline = Date().addingTimeInterval(min(wait, 120))
                while job.state == .running, Date() < deadline { try? await Task.sleep(for: .milliseconds(200)) }
            }
            return .json(job.json(target: target), summary: action == "cancel" ? "Cancelled an export" : "Checked an export")
        default:
            throw EditError("action must be start, status or cancel")
        }
    }
}

/// An export the tools started.
@MainActor final class EditorExportJob {
    enum State: String { case running, finished, failed, cancelled }

    let id = "export-" + UUID().uuidString.prefix(8).lowercased()
    let url: URL
    let preset: ExportPreset
    let started = Date()
    private(set) var finished: Date?
    private(set) var state = State.running
    private(set) var progress = 0.0
    private(set) var error: String?
    var notes: [String] = []
    private var task: Task<Void, Never>?

    init(url: URL, preset: ExportPreset) {
        self.url = url
        self.preset = preset
    }

    func start(_ built: BuiltComposition) {
        let url = url, preset = preset
        task = Task { [weak self] in
            do {
                for try await fraction in Exporter.export(built, preset: preset, to: url) { self?.progress = fraction }
                self?.finish(.finished)
            } catch is CancellationError {
                self?.finish(.cancelled)
            } catch {
                self?.error = error.localizedDescription
                self?.finish(Task.isCancelled ? .cancelled : .failed)
            }
        }
    }

    func cancel() {
        guard state == .running else { return }
        task?.cancel()
        finish(.cancelled)
    }

    private func finish(_ state: State) {
        guard self.state == .running else { return }
        self.state = state
        if state == .finished { progress = 1 }
        finished = Date()
    }

    func json(target: EditorToolTarget) -> OrderedJSON {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        return .obj([
            ("exportID", .string(id)),
            ("state", .string(state.rawValue)),
            ("progress", .number(progress, places: 2)),
            ("path", .string(url.path)),
            ("codec", .string(preset.codec.rawValue)), ("container", .string(preset.container.rawValue)),
            ("resolution", .string(preset.resolution.rawValue)),
            ("seconds", .number((finished ?? Date()).timeIntervalSince(started), places: 1)),
            ("bytes", state == .finished ? size.map(OrderedJSON.int) : nil),
            ("error", error.map(OrderedJSON.string)),
            ("notes", notes.isEmpty ? nil : .strings(notes)),
        ])
    }
}
