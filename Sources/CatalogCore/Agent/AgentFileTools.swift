import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Adapted from Sources/Catalog/Agent/AgentTools.swift (file tools) and
// NoteTableTools.swift (table tools). Differences: every path goes through
// `FileScope` (no "open file outside the folder" exception), reads and
// writes go through `CoordinatedFiles` (iCloud), there are no open_file or
// Wikipedia tools, images are downscaled with ImageIO instead of AppKit, and
// the table tools act on files only (there are no open editor buffers).

/// One tool call's outcome, as returned to Claude and shown in the chat.
public struct ToolOutcome: @unchecked Sendable {
    public var content: [[String: Any]]
    public var isError = false
    /// Short line for the transcript ("Edited notes/Kyoto.md").
    public var summary: String
    /// A file worth opening from the transcript, relative to the scope.
    public var path: String?
    /// What a write, edit or move changed, for the transcript's diff and undo.
    public var change: FileChange?

    static func text(_ text: String, summary: String, path: String? = nil) -> ToolOutcome {
        ToolOutcome(content: [["type": "text", "text": text]], summary: summary, path: path)
    }

    static func failure(_ message: String, summary: String) -> ToolOutcome {
        ToolOutcome(content: [["type": "text", "text": message]], isError: true, summary: summary)
    }
}

/// The agent's tools over the picked folder. Risky calls (deleting, moving,
/// writing another agent's folder or hidden files; `AgentPermissionPolicy`)
/// run only after the user approves them through `approve`, unless a
/// remembered rule (`rules`) covers them; without an approver they fail.
public struct AgentFileTools: Sendable {
    public let scope: FileScope
    /// The asking agent's own folder, relative (`agent-memories/Name`).
    public var agentFolder: String?
    public var approve: AgentApprover?
    /// Remembered "Always allow" rules for this agent in this folder.
    public var rules: @Sendable () -> [PermissionRule]

    public init(scope: FileScope, agentFolder: String? = nil, approve: AgentApprover? = nil,
                rules: @escaping @Sendable () -> [PermissionRule] = { [] }) {
        self.scope = scope
        self.agentFolder = agentFolder
        self.approve = approve
        self.rules = rules
    }

    public static let fileToolNames = ["list_directory", "read_file", "search_files", "write_file", "edit_file", "create_folder",
                                       "move_file", "delete_file"]
    public static let tableToolNames = ["tables_list", "tables_read", "tables_edit"]

    public static var definitions: [[String: Any]] {
        [
            tool("list_directory",
                 "List files and folders. Folders end with \"/\". Hidden files are skipped.",
                 ["path": ("string", "Folder path, relative to the working directory. Defaults to \".\"."),
                  "recursive": ("boolean", "Include subfolders (up to 400 entries).")],
                 required: []),
            tool("read_file",
                 "Read a text file (Markdown, plain text, code). Images are returned as images, and PDFs as documents.",
                 ["path": ("string", "File path, relative to the working directory.")],
                 required: ["path"]),
            tool("search_files",
                 "Case-insensitive text search across text files. Returns path:line: matching line.",
                 ["query": ("string", "Text to find."),
                  "path": ("string", "Folder to search, relative to the working directory. Defaults to \".\".")],
                 required: ["query"]),
            tool("write_file",
                 "Create a file, or replace a file's entire contents. Creates missing parent folders. Prefer edit_file for changes to an existing file.",
                 ["path": ("string", "File path, relative to the working directory. New notes should end in .md."),
                  "content": ("string", "The complete file contents.")],
                 required: ["path", "content"]),
            tool("edit_file",
                 "Replace exact text in an existing file. old_text must match exactly once unless replace_all is true.",
                 ["path": ("string", "File path, relative to the working directory."),
                  "old_text": ("string", "The exact text to replace, including whitespace."),
                  "new_text": ("string", "The replacement text."),
                  "replace_all": ("boolean", "Replace every occurrence.")],
                 required: ["path", "old_text", "new_text"]),
            tool("create_folder",
                 "Create a folder (and any missing parents).",
                 ["path": ("string", "Folder path, relative to the working directory.")],
                 required: ["path"]),
            tool("move_file",
                 "Move or rename a file or folder. Fails if the destination exists.",
                 ["from": ("string", "Current path, relative to the working directory."),
                  "to": ("string", "New path, relative to the working directory.")],
                 required: ["from", "to"]),
            tool("delete_file",
                 "Move a file or folder to Recently Deleted. The user is asked to approve every deletion first; if they decline, the result says so.",
                 ["path": ("string", "Path, relative to the working directory.")],
                 required: ["path"]),
        ] + AgentTableTools.definitions.map { definition in
            ["name": definition.name, "description": definition.description, "eager_input_streaming": true,
             "input_schema": definition.schema]
        }
    }

    private static func tool(_ name: String, _ description: String,
                             _ properties: [String: (type: String, description: String)],
                             required: [String]) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "eager_input_streaming": true,
            "input_schema": [
                "type": "object",
                "properties": properties.mapValues { ["type": $0.type, "description": $0.description] },
                "required": required,
                "additionalProperties": false,
            ] as [String: Any],
        ]
    }

    /// One-line description of a call while it runs.
    public static func describe(_ name: String, _ input: [String: Any]) -> String {
        let path = input["path"] as? String ?? "."
        switch name {
        case "list_directory": return "Listing \(path)"
        case "read_file": return "Reading \(path)"
        case "search_files": return "Searching for “\(input["query"] as? String ?? "")”"
        case "write_file": return "Writing \(path)"
        case "edit_file": return "Editing \(path)"
        case "create_folder": return "Creating \(path)/"
        case "move_file": return "Moving \(input["from"] as? String ?? "") → \(input["to"] as? String ?? "")"
        case "delete_file": return "Deleting \(path)"
        default: return AgentTableTools.label(tool: name, input: input) ?? name
        }
    }

    static func pendingLabel(_ name: String) -> String {
        describe(name, [:]).replacingOccurrences(of: " .", with: "…")
    }

    // MARK: Running

    public func run(_ name: String, input: [String: Any]) async -> ToolOutcome {
        if let ask = AgentPermissionPolicy.ask(tool: name, input: input, scope: scope, agentFolder: agentFolder),
           !AgentPermissionPolicy.covers(rules(), ask) {
            guard let approve else {
                return .failure("\(ask.title) (\(ask.subject)) needs the user's approval, and it can't be asked for here. Tell the user what you wanted to do.",
                                summary: "Not allowed: \(ask.subject)")
            }
            let answer = await approve(ask)
            if case .deny(let note) = answer {
                let note = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return .failure("The user declined: \(ask.title) (\(ask.subject))." + (note.isEmpty ? "" : " Their note: \(note)")
                                + " Don't try it another way; ask them if it's needed.",
                                summary: "Declined: \(ask.subject)")
            }
        }
        let before = changeBaseline(name, input)
        var outcome = await perform(name, input: input)
        if !outcome.isError, let before { outcome.change = before.finished(scope: scope) }
        return outcome
    }

    /// What a write, edit or move is about to change.
    private func changeBaseline(_ name: String, _ input: [String: Any]) -> FileChange.Baseline? {
        switch name {
        case "write_file", "edit_file":
            guard let raw = input["path"] as? String, let url = try? scope.resolve(raw, allowRoot: false) else { return nil }
            let path = scope.relativePath(of: url)
            guard CoordinatedFiles.exists(url) else { return FileChange.Baseline(kind: .created, path: path, before: nil) }
            guard let data = try? CoordinatedFiles.read(url), data.count <= FileChange.maxStored,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return FileChange.Baseline(kind: .edited, path: path, before: text)
        case "move_file":
            guard let from = (input["from"] as? String).flatMap({ try? scope.resolve($0, allowRoot: false) }),
                  let to = (input["to"] as? String).flatMap({ try? scope.resolve($0, allowRoot: false) }) else { return nil }
            return FileChange.Baseline(kind: .moved, path: scope.relativePath(of: to), before: nil, from: scope.relativePath(of: from))
        default:
            return nil
        }
    }

    private func perform(_ name: String, input: [String: Any]) async -> ToolOutcome {
        do {
            switch name {
            case "list_directory": return try list(input)
            case "read_file": return try read(input)
            case "search_files": return try search(input)
            case "write_file": return try write(input)
            case "edit_file": return try edit(input)
            case "create_folder": return try createFolder(input)
            case "move_file": return try move(input)
            case "delete_file": return try delete(input)
            case _ where Self.tableToolNames.contains(name):
                return AgentTableTools.call(name, input, scope: scope)
            default: return .failure("Unknown tool \(name).", summary: "Unknown tool \(name)")
            }
        } catch let error as ToolError {
            return .failure(error.message, summary: error.message)
        } catch let escape as FileScope.Escape {
            return .failure("\(escape.path) \(escape.reason) Paths are relative to the working directory.", summary: "Refused \(escape.path)")
        } catch {
            return .failure(error.localizedDescription, summary: error.localizedDescription)
        }
    }

    struct ToolError: Error { let message: String }

    private func string(_ input: [String: Any], _ key: String, allowEmpty: Bool = false) throws -> String {
        guard let value = input[key] as? String, allowEmpty || !value.isEmpty else {
            throw ToolError(message: "Missing required string \"\(key)\".")
        }
        return value
    }

    func display(_ url: URL) -> String { scope.relativePath(of: url) }

    private func list(_ input: [String: Any]) throws -> ToolOutcome {
        let folder = try scope.resolve(input["path"] as? String ?? ".")
        let recursive = input["recursive"] as? Bool ?? false
        var lines: [String] = []
        if recursive {
            let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                            options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let url = enumerator?.nextObject() as? URL, lines.count < 400 {
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                lines.append(display(url) + (isDirectory ? "/" : ""))
            }
        } else {
            for entry in FileSort.name.sorted(try CoordinatedFiles.list(folder)) {
                lines.append(display(entry.url) + (entry.isDirectory ? "/" : "") + (entry.cloud == .notDownloaded ? " (in iCloud)" : ""))
            }
        }
        let body = lines.isEmpty ? "(empty)" : lines.joined(separator: "\n") + (lines.count >= 400 ? "\n… (truncated)" : "")
        let shown = display(folder)
        return .text(body, summary: "Listed " + (shown == "." ? "the folder" : shown))
    }

    private func read(_ input: [String: Any]) throws -> ToolOutcome {
        let url = try scope.resolve(try string(input, "path"), allowRoot: false)
        switch FileKind.classify(url) {
        case .image:
            let data = try CoordinatedFiles.read(url)
            guard let jpeg = AgentImage.jpeg(data) else { throw ToolError(message: "Couldn’t read the image \(display(url)).") }
            return ToolOutcome(content: [AgentImage.block(jpeg)], summary: "Viewed \(display(url))", path: display(url))
        case .pdf:
            let data = try CoordinatedFiles.read(url)
            if let problem = AgentPDF.problem(data) { throw ToolError(message: "Couldn’t read the PDF \(display(url)): \(problem)") }
            return ToolOutcome(content: [AgentPDF.block(data, title: url.lastPathComponent)], summary: "Read \(display(url))", path: display(url))
        default:
            break
        }
        let data = try CoordinatedFiles.read(url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ToolError(message: "\(display(url)) isn’t a UTF-8 text file (\(data.count) bytes).")
        }
        let limit = 400_000
        let body = text.count > limit ? String(text.prefix(limit)) + "\n… (truncated at \(limit) characters)" : text
        return .text(body.isEmpty ? "(empty file)" : body, summary: "Read \(display(url))", path: display(url))
    }

    static let textExtensions: Set<String> = ["md", "markdown", "txt", "text", "csv", "json", "yaml", "yml",
                                              "html", "css", "js", "ts", "swift", "py", "rb", "go", "rs", "toml"]

    private func search(_ input: [String: Any]) throws -> ToolOutcome {
        let query = try string(input, "query")
        let folder = try scope.resolve(input["path"] as? String ?? ".")
        let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
        var results: [String] = []
        var scanned = 0
        while let url = enumerator?.nextObject() as? URL, results.count < 120, scanned < 4000 {
            guard Self.textExtensions.contains(url.pathExtension.lowercased()),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            scanned += 1
            if url.lastPathComponent.localizedCaseInsensitiveContains(query) { results.append(display(url) + ": (file name)") }
            for (index, line) in text.components(separatedBy: .newlines).enumerated()
            where line.localizedCaseInsensitiveContains(query) {
                results.append("\(display(url)):\(index + 1): \(line.trimmingCharacters(in: .whitespaces).prefix(200))")
                if results.count >= 120 { break }
            }
        }
        let body = results.isEmpty ? "No matches." : results.joined(separator: "\n")
        return .text(body, summary: "Searched for “\(query)” · \(results.count) match\(results.count == 1 ? "" : "es")")
    }

    private func write(_ input: [String: Any]) throws -> ToolOutcome {
        let url = try scope.resolve(try string(input, "path"), allowRoot: false)
        let content = try string(input, "content", allowEmpty: true)
        let existed = CoordinatedFiles.exists(url)
        try CoordinatedFiles.write(Data(content.utf8), to: url)
        let verb = existed ? "Rewrote" : "Created"
        return .text("\(verb) \(display(url)) (\(content.count) characters).", summary: "\(verb) \(display(url))", path: display(url))
    }

    private func edit(_ input: [String: Any]) throws -> ToolOutcome {
        let url = try scope.resolve(try string(input, "path"), allowRoot: false)
        let old = try string(input, "old_text")
        let new = try string(input, "new_text", allowEmpty: true)
        let replaceAll = input["replace_all"] as? Bool ?? false
        let data = try CoordinatedFiles.read(url)
        guard let text = String(data: data, encoding: .utf8) else { throw ToolError(message: "Couldn’t read \(display(url)) as text.") }
        let count = text.components(separatedBy: old).count - 1
        guard count > 0 else { throw ToolError(message: "old_text was not found in \(display(url)). Read the file and copy the text exactly.") }
        guard count == 1 || replaceAll else {
            throw ToolError(message: "old_text appears \(count) times in \(display(url)). Include more surrounding text, or set replace_all.")
        }
        let updated: String
        if replaceAll {
            updated = text.replacingOccurrences(of: old, with: new)
        } else {
            updated = text.replacingCharacters(in: text.range(of: old)!, with: new)
        }
        // Refuses if the file changed between the read and the write.
        try CoordinatedFiles.write(Data(updated.utf8), to: url, expected: data)
        let times = replaceAll && count > 1 ? " (\(count) places)" : ""
        return .text("Edited \(display(url))\(times).", summary: "Edited \(display(url))\(times)", path: display(url))
    }

    private func createFolder(_ input: [String: Any]) throws -> ToolOutcome {
        let url = try scope.resolve(try string(input, "path"), allowRoot: false)
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinationError) { target in
            do { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true) } catch { failure = error }
        }
        if let error = coordinationError ?? failure { throw error }
        return .text("Created \(display(url))/.", summary: "Created \(display(url))/")
    }

    private func move(_ input: [String: Any]) throws -> ToolOutcome {
        let from = try scope.resolve(try string(input, "from"), allowRoot: false)
        let to = try scope.resolve(try string(input, "to"), allowRoot: false)
        guard CoordinatedFiles.exists(from) else { throw ToolError(message: "\(display(from)) doesn’t exist.") }
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try CoordinatedFiles.move(from, to: to)
        return .text("Moved \(display(from)) to \(display(to)).", summary: "Moved \(display(from)) → \(display(to))", path: display(to))
    }

    private func delete(_ input: [String: Any]) throws -> ToolOutcome {
        let url = try scope.resolve(try string(input, "path"), allowRoot: false)
        guard CoordinatedFiles.exists(url) else { throw ToolError(message: "\(display(url)) doesn’t exist.") }
        let shown = display(url)
        try CoordinatedFiles.delete(url)
        return .text("Moved \(shown) to Recently Deleted.", summary: "Deleted \(shown)")
    }
}

/// Images sent to Claude: downscaled JPEG, base64 in an image block.
public enum AgentImage {
    public static func jpeg(_ data: Data, maxSide: Int = 1568) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    public static func block(_ jpeg: Data) -> [String: Any] {
        ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]]
    }
}

/// PDFs sent to Claude, within the Messages API's limits.
public enum AgentPDF {
    public static let maxBytes = 20 * 1024 * 1024
    public static let maxPages = 600

    public static func problem(_ data: Data) -> String? {
        if data.count > maxBytes { return "it’s over the \(maxBytes / 1024 / 1024) MB that can be attached" }
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider) else { return "it’s damaged or not a PDF" }
        if document.isEncrypted, !document.isUnlocked, !document.unlockWithPassword("") { return "it’s protected by a password" }
        if document.numberOfPages > maxPages { return "it has \(document.numberOfPages) pages, over the \(maxPages) that can be attached" }
        if document.numberOfPages == 0 { return "it has no pages" }
        return nil
    }

    public static func block(_ data: Data, title: String) -> [String: Any] {
        ["type": "document", "title": title, "source": ["type": "base64", "media_type": "application/pdf", "data": data.base64EncodedString()]]
    }
}
