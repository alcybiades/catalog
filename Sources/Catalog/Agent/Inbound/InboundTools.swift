import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The tools a connected agent gets, all confined to the folders its
/// connection was granted (`InboundScope`). See docs/mcp-server.md.
@MainActor final class InboundTools: InboundToolHandler {
    let connectionID: UUID
    let connectionName: String
    let scope: InboundScope
    /// Called once per tool call with what to show in the activity log.
    var log: (_ tool: String, _ path: String?, _ ok: Bool, _ note: String?) -> Void = { _, _, _, _ in }

    init(connectionID: UUID, name: String, grants: [InboundGrant]) {
        self.connectionID = connectionID
        connectionName = name
        scope = InboundScope(grants: grants)
    }

    static let maxWriteBytes = 10 * 1024 * 1024
    static let maxReadBytes = 8 * 1024 * 1024
    static let maxReadCharacters = 200_000
    static let maxImageBytes = 4 * 1024 * 1024
    static let maxImageSide = 2048

    // MARK: Definitions

    static let addressing = """
    Paths are "<repo>/<path inside it>", e.g. "notes/Projects/plan.md"; "notes" alone is the repository's top folder. \
    Repository names come from repos_list. Use "/" between names; absolute paths, "." and "..", hidden names (starting \
    with ".") and agent-memories folders are refused.
    """

    static let versioning = """
    fileVersion (from files_read, files_list or a previous write) makes a change safe: if the file changed since, the \
    change is refused with the current version, so re-read and retry.
    """

    private static func schema(_ properties: [String: Any], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
    }

    private static let pathProperty: [String: Any] = ["type": "string", "description": "\"<repo>/<path>\", e.g. \"notes/Ideas.md\"."]

    static let definitions: [(name: String, description: String, schema: [String: Any], readOnly: Bool)] = [
        ("repos_list", """
         List the repositories (folders on the user's Mac) this connection may use, with each one's access: read-only \
         or read-write. Start here; every other tool takes paths that begin with one of these names.
         """, schema([:]), true),
        ("files_list", """
         List a folder: its files and folders (folders first, then by name, as in Catalog's sidebar), each with path, \
         type (file, folder or link), size and modified time. depth 1 (default) lists only the folder; up to 5 lists \
         below it too. Hidden files and agent data aren't listed. Paginated: pass nextCursor back as cursor. \(addressing)
         """, schema([
            "path": pathProperty,
            "depth": ["type": "integer", "minimum": 1, "maximum": 5, "description": "Levels to list (default 1)."],
            "cursor": ["type": "string", "description": "nextCursor from the previous page."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 1000, "description": "Entries per page (default 200)."],
         ], required: ["path"]), true),
        ("files_read", """
         Read a file. Text comes back exactly as stored (no line numbers added), from line offset (1-based) for limit \
         lines (default 2000), with its fileVersion, total line count and whether more remains. Images (PNG, JPEG, GIF, \
         WebP, HEIC…) come back as an image, scaled down if large. Other files (PDF, video, …) return their kind, size \
         and fileVersion only. A note open in Catalog is read from its tab, unsaved edits included. \(addressing)
         """, schema([
            "path": pathProperty,
            "offset": ["type": "integer", "minimum": 1, "description": "First line to return (1-based, default 1)."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 20000, "description": "Lines to return (default 2000)."],
         ], required: ["path"]), true),
        ("files_search", """
         Find files by name and text by content (plain substring, case-insensitive unless caseSensitive). Searches \
         every repository, or only under path. mode: "both" (default), "name" or "content". Returns up to limit \
         matches (default 50): {path} for a name, {path, line, text} for content. Bounded: big or binary files and \
         hidden folders are skipped, and a long search stops early with truncated: true. \(addressing)
         """, schema([
            "query": ["type": "string", "description": "Text to find."],
            "path": ["type": "string", "description": "Only under this repository or folder."],
            "mode": ["type": "string", "enum": ["both", "name", "content"]],
            "caseSensitive": ["type": "boolean"],
            "limit": ["type": "integer", "minimum": 1, "maximum": 200],
         ], required: ["query"]), true),
        ("files_write", """
         Create a text file, or replace one's whole content. Replacing needs the fileVersion you read (refused if the \
         file changed since); creating needs none, and missing folders are created. A note open in Catalog changes \
         in its tab as one undo step, keeping the user's unsaved edits elsewhere in it only if you read them first. \
         For small changes prefer files_edit. Needs read-write access. \(versioning) \(addressing)
         """, schema([
            "path": pathProperty,
            "content": ["type": "string", "description": "The whole new text (UTF-8, at most 10 MB)."],
            "fileVersion": ["type": "string", "description": "Required to replace an existing file: its fileVersion from files_read."],
         ], required: ["path", "content"]), false),
        ("files_edit", """
         Change a text file by exact-string replacement: each edit's oldText must appear exactly once (copy it from \
         files_read, whitespace included; add surrounding lines to make it unique) unless replaceAll is true. Edits \
         apply in order and atomically (all or nothing). A note open in Catalog changes in its tab as one undo step, \
         unsaved edits kept. Needs read-write access. \(versioning) \(addressing)
         """, schema([
            "path": pathProperty,
            "edits": ["type": "array", "minItems": 1, "items": [
                "type": "object",
                "properties": ["oldText": ["type": "string"], "newText": ["type": "string"], "replaceAll": ["type": "boolean"]],
                "required": ["oldText", "newText"], "additionalProperties": false,
            ] as [String: Any]],
            "fileVersion": ["type": "string", "description": "Refuse the edit if the file changed since this version."],
         ], required: ["path", "edits"]), false),
        ("files_move", """
         Move or rename a file or folder. to must not exist yet; its folder must. Works across repositories when both \
         are read-write. Open tabs follow the move. \(addressing)
         """, schema([
            "from": pathProperty,
            "to": ["type": "string", "description": "The new \"<repo>/<path>\"."],
         ], required: ["from", "to"]), false),
        ("files_delete", """
         Move a file or folder to the Trash (never deleted permanently; the user can put it back). Needs read-write \
         access; a repository's top folder can't be deleted. Pass fileVersion to refuse if a file changed since you \
         read it. \(addressing)
         """, schema([
            "path": pathProperty,
            "fileVersion": ["type": "string"],
         ], required: ["path"]), false),
        ("files_create_folder", """
         Create a folder (and any missing folders above it). Succeeds if it already exists. Needs read-write access. \
         \(addressing)
         """, schema(["path": pathProperty], required: ["path"]), false),
    ]

    static let tableNames = ["tables_list", "tables_read", "tables_edit"]

    /// The table tools' own definitions, with path required and described for repositories.
    static var tableDefinitions: [[String: Any]] {
        NoteTableTools.mcpTools.map { tool in
            var tool = tool
            var schema = tool["inputSchema"] as? [String: Any] ?? [:]
            var properties = schema["properties"] as? [String: Any] ?? [:]
            properties["path"] = ["type": "string", "description": "The Markdown note, \"<repo>/<path>.md\"."]
            schema["properties"] = properties
            schema["required"] = Array(Set((schema["required"] as? [String] ?? []) + ["path"])).sorted()
            tool["inputSchema"] = schema
            let description = (tool["description"] as? String ?? "")
            tool["description"] = description + " Here path is required: \"<repo>/<path>.md\" (see repos_list). tables_edit needs read-write access (dryRun works read-only)."
            if tool["name"] as? String != "tables_edit" { tool["annotations"] = ["readOnlyHint": true] }
            return tool
        }
    }

    var tools: [[String: Any]] {
        Self.definitions.map { definition in
            var tool: [String: Any] = ["name": definition.name, "description": definition.description, "inputSchema": definition.schema]
            tool["annotations"] = definition.readOnly ? ["readOnlyHint": true]
                : ["readOnlyHint": false, "destructiveHint": definition.name == "files_delete" || definition.name == "files_write"]
            return tool
        } + Self.tableDefinitions
    }

    var instructions: String {
        """
        Catalog shares folders from the user's Mac as repositories. Call repos_list first; every path is \
        "<repo>/<path>". Read before you change: files_read gives a fileVersion, and files_edit / files_write / \
        tables_edit refuse a change if the file moved on since. Prefer files_edit (exact-string replacement) to \
        rewriting files, and the tables_* tools for Markdown tables. Deletes go to the Trash. Notes the user has open \
        in Catalog change in their tab as one undo step. The user sees every call in Catalog's activity log.
        """
    }

    // MARK: Calling

    func call(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool) {
        let shownPath = (arguments["path"] ?? arguments["from"]) as? String
        do {
            let outcome: Outcome
            switch name {
            case "repos_list": outcome = reposList()
            case "files_list": outcome = try await list(arguments)
            case "files_read": outcome = try read(arguments)
            case "files_search": outcome = try await search(arguments)
            case "files_write": outcome = try write(arguments)
            case "files_edit": outcome = try edit(arguments)
            case "files_move": outcome = try move(arguments)
            case "files_delete": outcome = try delete(arguments)
            case "files_create_folder": outcome = try createFolder(arguments)
            case "tables_list", "tables_read", "tables_edit": outcome = try await table(name, arguments)
            default: throw InboundRefusal("Unknown tool \(name).")
            }
            log(name, outcome.path ?? shownPath, true, outcome.note)
            return (outcome.content.map(scrub), false)
        } catch {
            let message = scrubText((error as? InboundRefusal)?.message ?? (error as? MarkdownTables.Failure)?.message ?? error.localizedDescription)
            log(name, shownPath, false, message)
            return ([["type": "text", "text": message]], true)
        }
    }

    struct Outcome {
        var content: [[String: Any]]
        /// The resolved path for the activity log.
        var path: String?
        var note: String?

        static func json(_ value: OrderedJSON, path: String? = nil, note: String? = nil) -> Outcome {
            Outcome(content: [["type": "text", "text": value.text]], path: path, note: note)
        }
    }

    /// Local absolute paths never reach the agent: a repository's folder
    /// reads as its name.
    func scrubText(_ text: String) -> String {
        var text = text
        for repo in scope.repos where repo.exists {
            text = text.replacingOccurrences(of: repo.root + "/", with: repo.name + "/")
            text = text.replacingOccurrences(of: repo.root, with: repo.name)
        }
        return text
    }

    private func scrub(_ block: [String: Any]) -> [String: Any] {
        guard block["type"] as? String == "text", let text = block["text"] as? String else { return block }
        var block = block
        block["text"] = scrubText(text)
        return block
    }

    // MARK: Arguments

    private func string(_ input: [String: Any], _ key: String) throws -> String {
        guard let value = input[key] as? String, !value.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw InboundRefusal("Needs \"\(key)\".")
        }
        return value
    }

    private func int(_ input: [String: Any], _ key: String) -> Int? {
        if let value = input[key] as? Int { return value }
        if let value = input[key] as? Double { return Int(value) }
        if let value = input[key] as? String { return Int(value) }
        return nil
    }

    // MARK: Versions

    /// FNV-1a of the bytes, as the table tools' `fileVersion`.
    nonisolated static func version(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let hex = String(hash, radix: 16)
        return String((String(repeating: "0", count: max(0, 16 - hex.count)) + hex).suffix(12))
    }

    /// A file's current text and version: the open tab's buffer when it's
    /// open in Catalog (after folding in any change on disk), else the file.
    struct Current {
        var text: String?
        var data: Data
        var version: String
        var live: (doc: Document, host: NoteBufferHost)?
    }

    private func current(_ resolved: InboundScope.Resolved, needText: Bool) throws -> Current {
        if let live = NoteTableHub.shared.liveDocument(for: resolved.url) {
            live.host.prepareForAgentEdit(live.doc)
            let text = live.doc.storage.string
            let data = Data(text.utf8)
            return Current(text: text, data: data, version: Self.version(data), live: live)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        guard size <= Self.maxReadBytes || !needText else {
            throw InboundRefusal("\(resolved.display) is \(Self.bytes(size)), over the \(Self.bytes(Self.maxReadBytes)) the text tools handle.")
        }
        let data = try Self.coordinatedRead(resolved.url)
        let text = Self.text(data)
        if needText, text == nil { throw InboundRefusal("\(resolved.display) isn't UTF-8 text.") }
        return Current(text: text, data: data, version: Self.version(data), live: nil)
    }

    nonisolated static func text(_ data: Data) -> String? {
        if data.prefix(8192).contains(0) { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func coordinatedRead(_ url: URL) throws -> Data {
        var result: Result<Data, Error> = .failure(InboundRefusal("Couldn’t read the file."))
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) { readURL in
            result = Result { try Self.readNoFollow(readURL.path) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    /// Reads a file without following a link at its name (one swapped in
    /// after the path was checked fails instead of leaking its target).
    nonisolated static func readNoFollow(_ path: String) throws -> Data {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return try handle.readToEnd() ?? Data()
    }

    nonisolated static func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    nonisolated static func iso(_ date: Date?) -> OrderedJSON? {
        date.map { .string(ISO8601DateFormatter().string(from: $0)) }
    }

    // MARK: repos_list

    private func reposList() -> Outcome {
        let repos = scope.repos.map { repo in
            OrderedJSON.obj([
                ("name", .string(repo.name)),
                ("access", .string(repo.access.rawValue)),
                ("available", repo.exists ? nil : .bool(false)),
            ])
        }
        return .json(.obj([
            ("repos", .array(repos)),
            ("hint", .string(scope.repos.isEmpty ? "No folders are shared with this connection; ask the user to add some in Catalog's Settings." : "Paths are \"<repo>/<path>\", e.g. \"\(scope.repos[0].name)/\".")),
        ]), note: "\(scope.repos.count) repositories")
    }

    // MARK: files_list

    struct Entry: Sendable {
        var components: [String]
        var type: String
        var size: Int?
        var modified: Date?
    }

    /// Lists like the sidebar: no hidden files, folders first, then by name;
    /// links and packages aren't descended into.
    nonisolated static func walk(_ root: String, depth: Int, cap: Int, deadline: Date? = nil) -> (entries: [Entry], complete: Bool) {
        var entries: [Entry] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        func visit(_ path: String, _ prefix: [String], _ level: Int) -> Bool {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard let children = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return true }
            let listed: [(url: URL, name: String, folder: Bool, link: Bool, values: URLResourceValues?)] = children.compactMap { child in
                let name = child.lastPathComponent
                guard !InboundScope.isHiddenName(name) else { return nil }
                let values = try? child.resourceValues(forKeys: Set(keys))
                if values?.isHidden == true { return nil }
                let link = values?.isSymbolicLink == true
                let folder = !link && values?.isDirectory == true && values?.isPackage != true
                return (child, name, folder, link, values)
            }.sorted {
                if $0.folder != $1.folder { return $0.folder }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            for item in listed {
                if entries.count >= cap { return false }
                if let deadline, Date() > deadline { return false }
                let components = prefix + [item.name]
                entries.append(Entry(components: components, type: item.link ? "link" : (item.folder ? "folder" : "file"),
                                     size: item.folder || item.link ? nil : item.values?.fileSize, modified: item.values?.contentModificationDate))
                if item.folder, level < depth {
                    if !visit(path + "/" + item.name, components, level + 1) { return false }
                }
            }
            return true
        }
        let complete = visit(root, [], 1)
        return (entries, complete)
    }

    private func list(_ input: [String: Any]) async throws -> Outcome {
        let resolved = try scope.resolve(try string(input, "path"), for: .read)
        guard resolved.exists else { throw InboundRefusal("\(resolved.display) doesn't exist.") }
        guard resolved.isDirectory else { throw InboundRefusal("\(resolved.display) is a file; use files_read.") }
        let depth = min(max(int(input, "depth") ?? 1, 1), 5)
        let limit = min(max(int(input, "limit") ?? 200, 1), 1000)
        let offset = max(Int((input["cursor"] as? String) ?? "") ?? 0, 0)
        let cap = 20_000
        let path = resolved.path
        let walked = await Task.detached { Self.walk(path, depth: depth, cap: cap) }.value
        let page = walked.entries.dropFirst(offset).prefix(limit)
        let base = resolved.display
        let next = offset + page.count
        let more = next < walked.entries.count
        return .json(.obj([
            ("path", .string(base)),
            ("access", .string(resolved.repo.access.rawValue)),
            ("entries", .array(page.map { entry in
                .obj([
                    ("path", .string(([base] + entry.components).joined(separator: "/"))),
                    ("type", .string(entry.type)),
                    ("size", entry.size.map(OrderedJSON.int)),
                    ("modified", Self.iso(entry.modified)),
                ])
            })),
            ("total", walked.complete ? .int(walked.entries.count) : nil),
            ("nextCursor", more ? .string(String(next)) : nil),
            ("note", walked.complete ? nil : .string("Stopped after \(cap) entries; list a subfolder or lower depth.")),
        ]), path: base, note: "\(page.count) entries")
    }

    // MARK: files_read

    private func read(_ input: [String: Any]) throws -> Outcome {
        let resolved = try scope.resolve(try string(input, "path"), for: .read)
        guard resolved.exists else { throw InboundRefusal("\(resolved.display) doesn't exist.") }
        guard !resolved.isDirectory else { throw InboundRefusal("\(resolved.display) is a folder; use files_list.") }
        let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let modified = attributes?[.modificationDate] as? Date
        let type = UTType(filenameExtension: resolved.url.pathExtension)

        if let type, type.conforms(to: .image), NoteTableHub.shared.liveDocument(for: resolved.url) == nil {
            if let image = try image(resolved, size: size, type: type) { return image }
        }
        if size > Self.maxReadBytes, NoteTableHub.shared.liveDocument(for: resolved.url) == nil {
            return metadata(resolved, size: size, modified: modified, type: type, version: nil,
                            note: "Too large to read as text (over \(Self.bytes(Self.maxReadBytes))); use files_search to find lines in it.")
        }
        let current = try current(resolved, needText: false)
        guard let text = current.text else {
            return metadata(resolved, size: size, modified: modified, type: type, version: current.version, note: nil)
        }
        let offset = max(int(input, "offset") ?? 1, 1)
        let limit = min(max(int(input, "limit") ?? 2000, 1), 20000)
        let lines = Self.lineRanges(text)
        let total = lines.count
        let nsText = text as NSString
        var end = min(offset - 1 + limit, total)
        var chunk = ""
        if offset <= total {
            let start = lines[offset - 1].location
            var stop = NSMaxRange(lines[end - 1])
            // Keep a reply bounded: stop at a line boundary.
            while stop - start > Self.maxReadCharacters, end > offset {
                end = max(offset, offset + (end - offset) / 2)
                stop = NSMaxRange(lines[end - 1])
            }
            chunk = nsText.substring(with: NSRange(location: start, length: stop - start))
        }
        let header = OrderedJSON.obj([
            ("path", .string(resolved.display)),
            ("fileVersion", .string(current.version)),
            ("lines", .int(total)),
            ("from", .int(offset <= total ? offset : total)),
            ("to", .int(offset <= total ? end : total)),
            ("more", end < total ? .string("\(total - end) more lines: use offset \(end + 1)") : nil),
            ("openTab", current.live != nil ? .bool(true) : nil),
            ("unsavedEdits", current.live?.doc.edited == true ? .bool(true) : nil),
            ("access", .string(resolved.repo.access.rawValue)),
        ])
        return Outcome(content: [["type": "text", "text": header.text], ["type": "text", "text": chunk]], path: resolved.display,
                       note: "lines \(offset)–\(end) of \(total)")
    }

    /// Lines with their endings, in UTF-16 ranges.
    nonisolated static func lineRanges(_ text: String) -> [NSRange] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        var location = 0
        while location < ns.length {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            ranges.append(line)
            location = NSMaxRange(line)
        }
        return ranges
    }

    private func metadata(_ resolved: InboundScope.Resolved, size: Int, modified: Date?, type: UTType?, version: String?, note: String?) -> Outcome {
        let version = version ?? ((try? Self.coordinatedRead(resolved.url)).map(Self.version))
        return .json(.obj([
            ("path", .string(resolved.display)),
            ("kind", .string(Self.kindName(resolved.url))),
            ("mimeType", type?.preferredMIMEType.map(OrderedJSON.string)),
            ("size", .int(size)),
            ("modified", Self.iso(modified)),
            ("fileVersion", version.map(OrderedJSON.string)),
            ("note", .string(note ?? "Binary file: its contents can't be shown as text.")),
        ]), path: resolved.display, note: "metadata")
    }

    static func kindName(_ url: URL) -> String {
        switch FileKind.classify(url) {
        case .markdown: "text"
        case .image: "image"
        case .pdf: "pdf"
        case .video: "video"
        case .audio: "audio"
        case .model: "3d-model"
        case .document: "document"
        case .videoProject: "video-project"
        case .folder: "folder"
        default: "file"
        }
    }

    /// An image as MCP image content: as stored when small and a common
    /// format, else scaled to fit `maxImageSide` as JPEG (PNG with alpha).
    private func image(_ resolved: InboundScope.Resolved, size: Int, type: UTType) throws -> Outcome? {
        let passthrough: [UTType] = [.png, .jpeg, .gif, .webP]
        var data: Data
        var mime: String
        var note: String
        var dimensions = ""
        guard let source = CGImageSourceCreateWithURL(resolved.url as CFURL, nil) else { return nil }
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int {
            dimensions = "\(width)×\(height)"
            if size <= Self.maxImageBytes, passthrough.contains(where: { type.conforms(to: $0) }), max(width, height) <= Self.maxImageSide {
                data = try Self.coordinatedRead(resolved.url)
                mime = type.preferredMIMEType ?? "image/png"
                note = "\(dimensions), as stored"
                return Outcome(content: [
                    ["type": "text", "text": OrderedJSON.obj([("path", .string(resolved.display)), ("fileVersion", .string(Self.version(data))),
                                                               ("image", .string(note)), ("size", .int(size))]).text],
                    ["type": "image", "data": data.base64EncodedString(), "mimeType": mime],
                ], path: resolved.display, note: "image \(note)")
            }
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: Self.maxImageSide]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let alpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(thumbnail.alphaInfo)
        let output = NSMutableData()
        let outputType = alpha ? UTType.png : UTType.jpeg
        guard let destination = CGImageDestinationCreateWithData(output, outputType.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        data = output as Data
        guard data.count <= Self.maxImageBytes else {
            throw InboundRefusal("\(resolved.display) is too large to send as an image even scaled down.")
        }
        mime = outputType.preferredMIMEType ?? "image/jpeg"
        note = "\(dimensions) scaled to \(thumbnail.width)×\(thumbnail.height)"
        let version = (try? Self.coordinatedRead(resolved.url)).map(Self.version) ?? ""
        return Outcome(content: [
            ["type": "text", "text": OrderedJSON.obj([("path", .string(resolved.display)), ("fileVersion", .string(version)),
                                                       ("image", .string(note)), ("size", .int(size))]).text],
            ["type": "image", "data": data.base64EncodedString(), "mimeType": mime],
        ], path: resolved.display, note: "image \(note)")
    }

    // MARK: files_search

    struct Match: Sendable {
        var components: [String]
        var line: Int?
        var text: String?
    }

    nonisolated static func search(root: String, query: String, names: Bool, content: Bool, caseSensitive: Bool, limit: Int,
                                   deadline: Date) -> (matches: [Match], truncated: Bool) {
        let walked = walk(root, depth: 64, cap: 50_000, deadline: deadline)
        var matches: [Match] = []
        var truncated = !walked.complete
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        for entry in walked.entries {
            if matches.count >= limit { truncated = true; break }
            if Date() > deadline { truncated = true; break }
            if names, entry.components.last?.range(of: query, options: options) != nil {
                matches.append(Match(components: entry.components))
            }
            guard content, entry.type == "file", (entry.size ?? 0) <= 1_000_000 else { continue }
            let url = URL(fileURLWithPath: root + "/" + entry.components.joined(separator: "/"))
            guard let data = try? readNoFollow(url.path), let text = text(data) else { continue }
            var perFile = 0
            var lineNumber = 0
            text.enumerateLines { line, stop in
                lineNumber += 1
                if line.range(of: query, options: options) != nil {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    matches.append(Match(components: entry.components, line: lineNumber, text: String(trimmed.prefix(240))))
                    perFile += 1
                    if perFile >= 20 || matches.count >= limit { stop = true }
                }
            }
        }
        return (Array(matches.prefix(limit)), truncated)
    }

    private func search(_ input: [String: Any]) async throws -> Outcome {
        let query = try string(input, "query")
        guard query.count <= 500 else { throw InboundRefusal("The query is too long (500 characters at most).") }
        let mode = input["mode"] as? String ?? "both"
        guard ["both", "name", "content"].contains(mode) else { throw InboundRefusal("mode is \"both\", \"name\" or \"content\".") }
        let limit = min(max(int(input, "limit") ?? 50, 1), 200)
        let caseSensitive = input["caseSensitive"] as? Bool == true
        var places: [(base: String, root: String)] = []
        if let path = input["path"] as? String, !path.trimmingCharacters(in: .whitespaces).isEmpty {
            let resolved = try scope.resolve(path, for: .read)
            guard resolved.exists, resolved.isDirectory else { throw InboundRefusal("\(resolved.display) isn't a folder.") }
            places = [(resolved.display, resolved.path)]
        } else {
            places = scope.repos.filter(\.exists).map { ($0.name, $0.root) }
        }
        let deadline = Date().addingTimeInterval(5)
        var all: [(String, Match)] = []
        var truncated = false
        for place in places {
            let remaining = limit - all.count
            guard remaining > 0 else { truncated = true; break }
            let root = place.root
            let found = await Task.detached {
                Self.search(root: root, query: query, names: mode != "content", content: mode != "name",
                            caseSensitive: caseSensitive, limit: remaining, deadline: deadline)
            }.value
            all += found.matches.map { (place.base, $0) }
            truncated = truncated || found.truncated
        }
        return .json(.obj([
            ("query", .string(query)),
            ("matches", .array(all.map { base, match in
                .obj([
                    ("path", .string(([base] + match.components).joined(separator: "/"))),
                    ("line", match.line.map(OrderedJSON.int)),
                    ("text", match.text.map(OrderedJSON.string)),
                ])
            })),
            ("truncated", truncated ? .bool(true) : nil),
        ]), path: places.count == 1 ? places[0].base : nil, note: "“\(query.prefix(60))”: \(all.count) matches")
    }

    // MARK: Writing

    /// The Undo menu's name for an agent's change in an open tab.
    var actionName: String { "Edit by \(connectionName)" }

    /// Writes `text` over `current` (checked unchanged), through the open
    /// tab as one undo step, else atomically to the file.
    private func commit(_ text: String, over current: Current?, to resolved: InboundScope.Resolved) throws -> (version: String, openTab: Bool) {
        if let live = current?.live, let old = current?.text {
            guard live.doc.storage.string == old else { throw InboundRefusal("\(resolved.display) changed in its tab while the change was being made. Re-read it and retry.") }
            let edits = TextDiff.edits(from: old, to: text)
            guard live.host.applyAgentTableEdit(live.doc, edits: edits, actionName: actionName) else {
                throw InboundRefusal("The open tab couldn’t take the change. Re-read \(resolved.display) and retry.")
            }
            return (Self.version(Data(live.doc.storage.string.utf8)), true)
        }
        let data = Data(text.utf8)
        try writeFile(data, expected: current?.data, to: resolved)
        return (Self.version(data), false)
    }

    private func writeFile(_ data: Data, expected: Data?, to resolved: InboundScope.Resolved) throws {
        try createParents(of: resolved)
        try scope.revalidateParent(of: resolved)
        var failure: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: resolved.url, options: [], error: &coordinationError) { url in
            do {
                if let expected {
                    var info = stat()
                    guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
                        failure = InboundRefusal("\(resolved.display) changed on disk while the change was being made. Re-read it and retry.")
                        return
                    }
                    guard try Self.readNoFollow(url.path) == expected else {
                        failure = InboundRefusal("\(resolved.display) changed on disk while the change was being made. Re-read it and retry.")
                        return
                    }
                    // Atomic: a temporary file renamed over the name (a link
                    // swapped in meanwhile is replaced, never followed).
                    try data.write(to: url, options: .atomic)
                } else {
                    try data.write(to: url, options: .withoutOverwriting)
                }
            } catch {
                failure = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let failure {
            if (failure as NSError).code == NSFileWriteFileExistsError { throw InboundRefusal("\(resolved.display) appeared while it was being created. Read it and retry.") }
            throw failure
        }
        NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: ["urls": [resolved.url]])
    }

    /// Creates missing folders between the deepest existing one and the target's parent.
    private func createParents(of resolved: InboundScope.Resolved) throws {
        let parent = resolved.parentPath
        var info = stat()
        if lstat(parent, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR else { throw InboundRefusal("The folder for \(resolved.display) is a file.") }
            return
        }
        let ancestor = InboundScope.deepestExisting(parent)
        guard InboundScope.canonical(ancestor) == ancestor, InboundScope.isInside(ancestor, root: resolved.repo.root) else {
            throw InboundRefusal("The folder for \(resolved.display) changed. Try again.")
        }
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    }

    private func checkVersion(_ input: [String: Any], _ current: Current, _ resolved: InboundScope.Resolved) throws {
        if let expected = input["fileVersion"] as? String, !expected.isEmpty, expected != current.version {
            throw InboundRefusal("\(resolved.display) changed since you read it (fileVersion \(expected), now \(current.version)). Re-read it with files_read and retry.")
        }
    }

    // MARK: files_write

    private func write(_ input: [String: Any]) throws -> Outcome {
        let resolved = try scope.resolve(try string(input, "path"), for: .write)
        guard let content = input["content"] as? String else { throw InboundRefusal("Needs \"content\" (the whole new text).") }
        guard content.utf8.count <= Self.maxWriteBytes else { throw InboundRefusal("content is over \(Self.bytes(Self.maxWriteBytes)).") }
        guard !resolved.isRoot else { throw InboundRefusal("Give a file path inside the repository.") }
        if resolved.exists {
            guard !resolved.isDirectory else { throw InboundRefusal("\(resolved.display) is a folder.") }
            let current = try current(resolved, needText: false)
            guard let expected = input["fileVersion"] as? String, !expected.isEmpty else {
                throw InboundRefusal("\(resolved.display) already exists (fileVersion \(current.version)). To replace it, pass that fileVersion after reading it; for a small change use files_edit.")
            }
            try checkVersion(input, current, resolved)
            guard current.live == nil || current.text != nil else { throw InboundRefusal("\(resolved.display) isn't text.") }
            let result = try commit(content, over: current, to: resolved)
            return .json(.obj([
                ("path", .string(resolved.display)), ("created", .bool(false)), ("fileVersion", .string(result.version)),
                ("bytes", .int(content.utf8.count)),
                ("openTab", result.openTab ? .string("applied to the open tab as one undo step (“Undo \(actionName)”)") : nil),
            ]), path: resolved.display, note: "replaced, \(Self.bytes(content.utf8.count))")
        }
        if let expected = input["fileVersion"] as? String, !expected.isEmpty {
            throw InboundRefusal("\(resolved.display) doesn't exist any more (it was read at fileVersion \(expected)). Check with files_list.")
        }
        let result = try commit(content, over: nil, to: resolved)
        return .json(.obj([
            ("path", .string(resolved.display)), ("created", .bool(true)), ("fileVersion", .string(result.version)),
            ("bytes", .int(content.utf8.count)),
        ]), path: resolved.display, note: "created, \(Self.bytes(content.utf8.count))")
    }

    // MARK: files_edit

    private func edit(_ input: [String: Any]) throws -> Outcome {
        let resolved = try scope.resolve(try string(input, "path"), for: .write)
        guard let edits = input["edits"] as? [[String: Any]], !edits.isEmpty else {
            throw InboundRefusal("Needs \"edits\": [{\"oldText\": …, \"newText\": …}].")
        }
        guard resolved.exists, !resolved.isDirectory else { throw InboundRefusal("\(resolved.display) doesn't exist (create it with files_write).") }
        let current = try current(resolved, needText: true)
        try checkVersion(input, current, resolved)
        var text = current.text ?? ""
        var replaced = 0
        for (index, edit) in edits.enumerated() {
            guard let old = edit["oldText"] as? String, !old.isEmpty else { throw InboundRefusal("edits[\(index)]: oldText is required and can't be empty.") }
            guard let new = edit["newText"] as? String else { throw InboundRefusal("edits[\(index)]: newText is required (\"\" deletes).") }
            let all = edit["replaceAll"] as? Bool == true
            let ns = text as NSString
            var ranges: [NSRange] = []
            var search = NSRange(location: 0, length: ns.length)
            while search.length > 0 {
                let found = ns.range(of: old, options: [.literal], range: search)
                guard found.location != NSNotFound else { break }
                ranges.append(found)
                let next = NSMaxRange(found)
                search = NSRange(location: next, length: ns.length - next)
            }
            if ranges.isEmpty {
                throw InboundRefusal("edits[\(index)]: oldText wasn't found in \(resolved.display)\(index > 0 ? " (after the earlier edits)" : ""). Copy it exactly from files_read, whitespace and line breaks included. Nothing was changed.")
            }
            if ranges.count > 1, !all {
                let lines = ranges.prefix(6).map { ns.substring(to: $0.location).components(separatedBy: "\n").count }
                throw InboundRefusal("edits[\(index)]: oldText appears \(ranges.count) times (lines \(lines.map(String.init).joined(separator: ", "))\(ranges.count > 6 ? ", …" : "")). Add surrounding text to make it unique, or set replaceAll. Nothing was changed.")
            }
            let mutable = NSMutableString(string: text)
            for range in ranges.reversed() { mutable.replaceCharacters(in: range, with: new) }
            text = mutable as String
            replaced += ranges.count
        }
        guard text.utf8.count <= Self.maxWriteBytes else { throw InboundRefusal("The result would be over \(Self.bytes(Self.maxWriteBytes)).") }
        if text == current.text {
            return .json(.obj([("path", .string(resolved.display)), ("changed", .bool(false)), ("fileVersion", .string(current.version))]),
                         path: resolved.display, note: "no change")
        }
        let result = try commit(text, over: current, to: resolved)
        return .json(.obj([
            ("path", .string(resolved.display)), ("changed", .bool(true)), ("replacements", .int(replaced)),
            ("fileVersion", .string(result.version)),
            ("openTab", result.openTab ? .string("applied to the open tab as one undo step (“Undo \(actionName)”)") : nil),
        ]), path: resolved.display, note: "\(replaced) replacement\(replaced == 1 ? "" : "s")")
    }

    // MARK: files_move / files_delete / files_create_folder

    private func move(_ input: [String: Any]) throws -> Outcome {
        let from = try scope.resolve(try string(input, "from"), for: .write)
        let to = try scope.resolve(try string(input, "to"), for: .write)
        guard from.exists else { throw InboundRefusal("\(from.display) doesn't exist.") }
        guard !from.isRoot else { throw InboundRefusal("A repository's top folder can't be moved.") }
        guard !to.isRoot else { throw InboundRefusal("Give the new path inside the repository, including the name.") }
        guard !to.exists else { throw InboundRefusal("\(to.display) already exists; pick another name or delete it first.") }
        guard !InboundScope.isInside(to.path, root: from.path) else { throw InboundRefusal("A folder can't move into itself.") }
        var info = stat()
        guard lstat(to.parentPath, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw InboundRefusal("The folder for \(to.display) doesn't exist; create it with files_create_folder first.")
        }
        try scope.revalidateParent(of: from)
        try scope.revalidateParent(of: to)
        NotificationCenter.default.post(name: .agentWillModifyFile, object: nil, userInfo: ["url": from.url])
        try FileManager.default.moveItem(atPath: from.path, toPath: to.path)
        NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: ["urls": [from.url, to.url], "from": from.url, "to": to.url])
        return .json(.obj([("from", .string(from.display)), ("to", .string(to.display)), ("moved", .bool(true))]),
                      path: from.display, note: "→ \(to.display)")
    }

    private func delete(_ input: [String: Any]) throws -> Outcome {
        let resolved = try scope.resolve(try string(input, "path"), for: .write)
        guard resolved.exists else { throw InboundRefusal("\(resolved.display) doesn't exist.") }
        guard !resolved.isRoot else { throw InboundRefusal("A repository's top folder can't be deleted.") }
        if !resolved.isDirectory, let expected = input["fileVersion"] as? String, !expected.isEmpty {
            let current = try current(resolved, needText: false)
            try checkVersion(input, current, resolved)
            _ = expected
        }
        try scope.revalidateParent(of: resolved)
        NotificationCenter.default.post(name: .agentWillModifyFile, object: nil, userInfo: ["url": resolved.url])
        try Self.trash(resolved.url)
        NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: ["urls": [resolved.url]])
        return .json(.obj([("path", .string(resolved.display)), ("trashed", .bool(true)),
                           ("note", .string("Moved to the Trash; the user can put it back."))]), path: resolved.display, note: "to Trash")
    }

    private func createFolder(_ input: [String: Any]) throws -> Outcome {
        let resolved = try scope.resolve(try string(input, "path"), for: .write)
        if resolved.exists {
            guard resolved.isDirectory else { throw InboundRefusal("\(resolved.display) is a file.") }
            return .json(.obj([("path", .string(resolved.display)), ("created", .bool(false))]), path: resolved.display, note: "exists")
        }
        let ancestor = InboundScope.deepestExisting(resolved.path)
        guard InboundScope.canonical(ancestor) == ancestor, InboundScope.isInside(ancestor, root: resolved.repo.root) else {
            throw InboundRefusal("The folder above \(resolved.display) changed. Try again.")
        }
        try FileManager.default.createDirectory(atPath: resolved.path, withIntermediateDirectories: true)
        NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: ["urls": [resolved.url]])
        return .json(.obj([("path", .string(resolved.display)), ("created", .bool(true))]), path: resolved.display, note: "created")
    }

    /// Moves an item to the Trash. Test runs use a per-run folder instead,
    /// so fixtures never land in the user's Trash.
    static func trash(_ url: URL) throws {
        if AppState.isTesting {
            let bin = AppState.supportDirectory.appendingPathComponent("Trash", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(url.lastPathComponent))
            return
        }
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
    }

    // MARK: tables_*

    /// The note tools, on a note resolved inside a repository.
    private func table(_ name: String, _ input: [String: Any]) async throws -> Outcome {
        let writes = name == "tables_edit" && input["dryRun"] as? Bool != true
        let resolved = try scope.resolve(try string(input, "path"), for: writes ? .write : .read)
        guard resolved.exists, !resolved.isDirectory else { throw InboundRefusal("\(resolved.display) doesn't exist.") }
        let target = NoteToolTarget(host: Self.detachedHost)
        target.roots = [URL(fileURLWithPath: resolved.repo.root, isDirectory: true)]
        var arguments = input
        arguments["path"] = resolved.path
        let result = await NoteTableTools.call(name, arguments, target: target)
        // The note tools show paths relative to the root; agents use repo paths.
        let relative = resolved.components.joined(separator: "/")
        let text = result.text.replacingOccurrences(of: "\"path\":" + OrderedJSON.string(relative).text,
                                                    with: "\"path\":" + OrderedJSON.string(resolved.display).text)
        if result.isError { throw InboundRefusal(text) }
        return Outcome(content: [["type": "text", "text": text]], path: resolved.display, note: result.summary)
    }

    /// The note tools need a host for their target; the inbound tools find
    /// open notes through `NoteTableHub` instead.
    private final class DetachedHost: NoteBufferHost {
        var noteDocuments: [Document] { [] }
        func applyAgentTableEdit(_ doc: Document, edits: [TextEdit], actionName: String) -> Bool { false }
        func prepareForAgentEdit(_ doc: Document) {}
    }
    private static let detachedHost = DetachedHost()
}
