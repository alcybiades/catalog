import Foundation

/// The `.cve` (Catalog Video Edit) file: UTF-8 JSON of a `Project`,
/// pretty-printed with sorted keys so it diffs, merges and reads well.
///
/// In memory media paths are absolute; in the file a path is relative to
/// the file's folder when the media sits under it, so a project folder can
/// move. Keys this version doesn't know (from a newer Catalog, or added by
/// hand) are kept in `UnknownFields` and written back.
enum ProjectFile {
    static let fileExtension = "cve"

    /// A file as read: the project, plus what must survive a rewrite.
    struct Contents: Sendable {
        var project: Project
        var unknownFields: UnknownFields
        /// The file's version when it is newer than this build understands.
        /// Such a project opens read-only, with a notice.
        var newerVersion: Int?
        var isReadOnly: Bool { newerVersion != nil }
    }

    /// A file that can't be opened, and where in its JSON the problem is.
    struct Problem: Error, LocalizedError, Equatable, Sendable {
        /// A JSON path such as `$.videoTracks[0].clips[2].duration`.
        let path: String
        let message: String
        var errorDescription: String? { "\(path): \(message)" }
    }

    static func read(_ url: URL) throws -> Contents {
        try decode(try Data(contentsOf: url), fileURL: url)
    }

    /// Parses and validates a file's bytes. `fileURL` resolves relative paths.
    static func decode(_ data: Data, fileURL: URL?) throws -> Contents {
        let raw: JSONValue
        do { raw = try JSONDecoder().decode(JSONValue.self, from: data) } catch {
            throw Problem(path: "$", message: "not valid JSON (\(Self.describe(error)))")
        }
        guard case .object(let root) = raw else { throw Problem(path: "$", message: "expected a JSON object") }
        var newer: Int?
        switch root["version"] {
        case nil: break
        case .int(let version)?:
            guard version >= 1 else { throw Problem(path: "$.version", message: "version must be 1 or more") }
            if version > Project.currentVersion { newer = version }
        default: throw Problem(path: "$.version", message: "version must be a whole number")
        }
        var project: Project
        do { project = try JSONDecoder().decode(Project.self, from: data) } catch let error as DecodingError {
            let problem = Self.problem(from: error)
            if let newer { throw Problem(path: problem.path, message: problem.message + " (the file is version \(newer), from a newer Catalog)") }
            throw problem
        }
        for address in project.trackAddresses { project[track: address].clips.sort { $0.start < $1.start } }
        try validate(project)
        if let folder = fileURL?.deletingLastPathComponent() {
            for index in project.media.indices { project.media[index].path = absolutePath(project.media[index].path, folder: folder) }
        }
        return Contents(project: project, unknownFields: UnknownFields(root), newerVersion: newer)
    }

    /// The file's bytes for a project. `fileURL` makes paths under its folder relative.
    static func encode(_ project: Project, fileURL: URL?, unknownFields: UnknownFields = UnknownFields()) throws -> Data {
        var project = project
        if let folder = fileURL?.deletingLastPathComponent() {
            for index in project.media.indices { project.media[index].path = relativePath(project.media[index].path, folder: folder) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(project)
        if !unknownFields.isEmpty {
            let merged = unknownFields.merged(into: try JSONDecoder().decode(JSONValue.self, from: data))
            data = try encoder.encode(merged)
        }
        data.append(0x0A)
        return data
    }

    /// Writes atomically, so a watcher never sees half a file.
    static func write(_ project: Project, to url: URL, unknownFields: UnknownFields = UnknownFields()) throws {
        try encode(project, fileURL: url, unknownFields: unknownFields).write(to: url, options: .atomic)
    }

    // MARK: Paths

    static func absolutePath(_ path: String, folder: URL) -> String {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL.path }
        return folder.appendingPathComponent(path).standardizedFileURL.path
    }

    static func relativePath(_ path: String, folder: URL) -> String {
        let base = folder.standardizedFileURL.path
        let full = URL(fileURLWithPath: path).standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return full.hasPrefix(prefix) ? String(full.dropFirst(prefix.count)) : full
    }

    // MARK: Validation

    /// Checks what decoding can't: references, ranges and overlaps.
    static func validate(_ project: Project) throws {
        let s = project.settings
        guard (16...16384).contains(s.width), s.width % 2 == 0 else { throw Problem(path: "$.settings.width", message: "must be an even number from 16 to 16384") }
        guard (16...16384).contains(s.height), s.height % 2 == 0 else { throw Problem(path: "$.settings.height", message: "must be an even number from 16 to 16384") }
        guard (8000...192_000).contains(s.sampleRate) else { throw Problem(path: "$.settings.sampleRate", message: "must be from 8000 to 192000") }

        var mediaByID: [String: MediaRef] = [:]
        for (index, media) in project.media.enumerated() {
            let path = "$.media[\(index)]"
            guard mediaByID[media.id] == nil else { throw Problem(path: "\(path).id", message: "duplicate media id \(media.id)") }
            guard !media.path.isEmpty else { throw Problem(path: "\(path).path", message: "must not be empty") }
            guard media.duration.isFinite, media.duration >= 0, media.kind == .image || media.duration > 0 else {
                throw Problem(path: "\(path).duration", message: "must be more than 0 seconds (0 only for stills)")
            }
            mediaByID[media.id] = media
        }

        var trackIDs: Set<String> = [], clipIDs: Set<String> = [], transitionIDs: Set<String> = []
        let fps = s.fps
        for address in project.trackAddresses {
            let track = project[track: address]
            let path = "$.\(address.kind == .video ? "videoTracks" : "audioTracks")[\(address.index)]"
            guard trackIDs.insert(track.id).inserted else { throw Problem(path: "\(path).id", message: "duplicate track id \(track.id)") }
            for (index, clip) in track.clips.enumerated() {
                let clipPath = "\(path).clips[\(index)]"
                guard clipIDs.insert(clip.id).inserted else { throw Problem(path: "\(clipPath).id", message: "duplicate clip id \(clip.id)") }
                guard let media = mediaByID[clip.mediaID] else {
                    throw Problem(path: "\(clipPath).mediaID", message: "no media with id \(clip.mediaID) in $.media")
                }
                guard clip.start >= 0 else { throw Problem(path: "\(clipPath).start", message: "must be 0 or more") }
                guard clip.duration >= 1 else { throw Problem(path: "\(clipPath).duration", message: "must be at least 1 frame") }
                if index > 0, track.clips[index - 1].end > clip.start {
                    throw Problem(path: clipPath, message: "overlaps clip \(track.clips[index - 1].id), which runs to frame \(track.clips[index - 1].end)")
                }
                guard clip.sourceIn.value >= 0 else { throw Problem(path: "\(clipPath).sourceIn", message: "must be 0 or more seconds") }
                // A frame's worth of slack absorbs rounding from a frame-rate change.
                if !media.isUnbounded, clip.sourceOut(at: fps).seconds > media.duration + fps.seconds(ofFrame: 1) {
                    throw Problem(path: "\(clipPath).duration", message: "runs past the end of the media (\(media.duration)s)")
                }
                guard clip.fadeIn >= 0, clip.fadeOut >= 0, clip.fadeIn + clip.fadeOut <= clip.duration else {
                    throw Problem(path: "\(clipPath).fadeIn", message: "fades must be 0 or more and fit in the clip together")
                }
                guard (0...1).contains(clip.opacity) else { throw Problem(path: "\(clipPath).opacity", message: "must be 0...1") }
                guard (-96...24).contains(clip.volume) else { throw Problem(path: "\(clipPath).volume", message: "must be -96...24 dB") }
                guard clip.scale > 0 else { throw Problem(path: "\(clipPath).scale", message: "must be more than 0") }
                let crop = clip.crop
                guard [crop.left, crop.top, crop.right, crop.bottom].allSatisfy({ (0..<1).contains($0) }),
                      crop.left + crop.right < 1, crop.top + crop.bottom < 1 else {
                    throw Problem(path: "\(clipPath).crop", message: "sides must be 0..<1 and opposite sides must sum below 1")
                }
            }
            for (index, transition) in track.transitions.enumerated() {
                let transitionPath = "\(path).transitions[\(index)]"
                guard transitionIDs.insert(transition.id).inserted else { throw Problem(path: "\(transitionPath).id", message: "duplicate transition id \(transition.id)") }
                guard transition.duration >= 1 else { throw Problem(path: "\(transitionPath).duration", message: "must be at least 1 frame") }
                guard let left = track.clips.first(where: { $0.id == transition.leftClip }),
                      let right = track.clips.first(where: { $0.id == transition.rightClip }), left.end == right.start else {
                    throw Problem(path: transitionPath, message: "leftClip and rightClip must be adjacent clips on this track")
                }
                let available = project.cutHandles(left: left.id, right: right.id)?.maxDuration(transition.kind) ?? 0
                guard transition.duration <= available else {
                    throw Problem(path: "\(transitionPath).duration", message: "\(transition.duration) frames is more than the \(available) the clips' handles allow")
                }
            }
        }
    }

    private static func problem(from error: DecodingError) -> Problem {
        switch error {
        case .keyNotFound(let key, let context):
            return Problem(path: jsonPath(context.codingPath), message: "missing \"\(key.stringValue)\"")
        case .typeMismatch(let type, let context):
            return Problem(path: jsonPath(context.codingPath), message: "expected \(Self.name(of: type))")
        case .valueNotFound(let type, let context):
            return Problem(path: jsonPath(context.codingPath), message: "expected \(Self.name(of: type)), found null")
        case .dataCorrupted(let context):
            return Problem(path: jsonPath(context.codingPath), message: context.debugDescription)
        @unknown default:
            return Problem(path: "$", message: error.localizedDescription)
        }
    }

    private static func name(of type: Any.Type) -> String {
        switch type {
        case is Int.Type, is Int32.Type, is Int64.Type: "a whole number"
        case is Double.Type: "a number"
        case is String.Type: "a string"
        case is Bool.Type: "true or false"
        default: "\(type)".hasPrefix("Array") ? "an array" : "an object"
        }
    }

    static func jsonPath(_ codingPath: [CodingKey]) -> String {
        codingPath.reduce("$") { path, key in
            key.intValue.map { "\(path)[\($0)]" } ?? "\(path).\(key.stringValue)"
        }
    }

    private static func describe(_ error: Error) -> String {
        ((error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String) ?? error.localizedDescription
    }
}

/// Keys a `.cve` file had that `Project` doesn't model, by the entity they
/// sat on (the root, settings, or a media item, track, clip or transition
/// by id), so rewriting a file from a newer Catalog or a hand edit keeps them.
/// Keys on an entity that the edit removed go with it.
struct UnknownFields: Equatable, Sendable {
    private(set) var fields: [String: [String: JSONValue]] = [:]
    var isEmpty: Bool { fields.isEmpty }

    init() {}

    private static let known: [String: Set<String>] = [
        "root": ["version", "settings", "media", "videoTracks", "audioTracks"],
        "settings": ["width", "height", "fps", "sampleRate"],
        "media": ["id", "path", "kind", "duration", "size", "fps", "hasVideo", "hasAudio"],
        "track": ["id", "name", "clips", "transitions", "muted", "hidden", "locked"],
        "clip": ["id", "mediaID", "start", "duration", "sourceIn", "linkID", "enabled", "volume", "fadeIn", "fadeOut",
                 "opacity", "crop", "position", "scale", "rotation"],
        "transition": ["id", "kind", "duration", "leftClip", "rightClip"],
    ]

    /// Collects the unknown keys of a decoded file's JSON.
    init(_ root: [String: JSONValue]) {
        collect(root, kind: "root", key: "root")
        if case .object(let settings)? = root["settings"] { collect(settings, kind: "settings", key: "settings") }
        for item in Self.objects(root["media"]) { collect(item, kind: "media") }
        for track in Self.objects(root["videoTracks"]) + Self.objects(root["audioTracks"]) {
            collect(track, kind: "track")
            for clip in Self.objects(track["clips"]) { collect(clip, kind: "clip") }
            for transition in Self.objects(track["transitions"]) { collect(transition, kind: "transition") }
        }
    }

    private mutating func collect(_ object: [String: JSONValue], kind: String, key: String? = nil) {
        let unknown = object.filter { !Self.known[kind, default: []].contains($0.key) }
        guard !unknown.isEmpty else { return }
        guard let key = key ?? object["id"].flatMap({ if case .string(let id) = $0 { "\(kind)/\(id)" } else { nil } }) else { return }
        fields[key] = unknown
    }

    private static func objects(_ value: JSONValue?) -> [[String: JSONValue]] {
        guard case .array(let items)? = value else { return [] }
        return items.compactMap { if case .object(let object) = $0 { object } else { nil } }
    }

    /// The encoded project's JSON with the unknown keys put back.
    func merged(into value: JSONValue) -> JSONValue {
        guard case .object(var root) = value else { return value }
        root.merge(fields["root"] ?? [:]) { known, _ in known }
        if case .object(var settings)? = root["settings"] {
            settings.merge(fields["settings"] ?? [:]) { known, _ in known }
            root["settings"] = .object(settings)
        }
        root["media"] = mergeEach(root["media"], kind: "media")
        for key in ["videoTracks", "audioTracks"] {
            guard case .array(let tracks)? = root[key] else { continue }
            root[key] = .array(tracks.map { track in
                guard case .object(var object) = mergeOne(track, kind: "track") else { return track }
                object["clips"] = mergeEach(object["clips"], kind: "clip")
                if object["transitions"] != nil { object["transitions"] = mergeEach(object["transitions"], kind: "transition") }
                return .object(object)
            })
        }
        return .object(root)
    }

    private func mergeEach(_ value: JSONValue?, kind: String) -> JSONValue? {
        guard case .array(let items)? = value else { return value }
        return .array(items.map { mergeOne($0, kind: kind) })
    }

    private func mergeOne(_ value: JSONValue, kind: String) -> JSONValue {
        guard case .object(var object) = value, case .string(let id)? = object["id"],
              let extra = fields["\(kind)/\(id)"] else { return value }
        object.merge(extra) { known, _ in known }
        return .object(object)
    }
}
