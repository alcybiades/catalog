import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// A named persona stored in the workspace, at
/// `<workspace>/agent-memories/<name>/` (see docs/multi-agent.md).
struct AgentProfile: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    /// The one-line role others see: agent.json's `tagline`, else the first
    /// sentence of the instructions (never empty if instructions exist).
    var tagline: String
    var instructions: String
    /// A local image file, inside `directory` unless an import is pending.
    var avatarURL: URL?
    /// The avatar file's modification date, so views reload a replaced picture.
    var avatarModified: Date?
    /// `<workspace>/agent-memories/<name>`.
    let directory: URL
    /// `directory/MEMORY.md`.
    var memoryIndexURL: URL

    /// The folder's name, which is the name made filesystem-safe.
    var folderName: String { directory.lastPathComponent }
}

enum AgentRosterError: LocalizedError, Equatable {
    case invalidName
    case duplicateName(String)
    case notFound

    var errorDescription: String? {
        switch self {
        case .invalidName: "Enter a name with at least one letter or number."
        case .duplicateName(let name): "There’s already an agent named “\(name)”."
        case .notFound: "That agent no longer exists."
        }
    }
}

/// The workspace's agents, loaded from `agent-memories/` and kept current
/// as anything (the agents themselves, Finder, another app) edits it.
@MainActor @Observable final class AgentRoster {
    nonisolated static let folderName = "agent-memories"

    private static var rosters: [String: AgentRoster] = [:]

    /// One roster per workspace root, cached.
    static func roster(for workspace: URL) -> AgentRoster {
        let key = Workspace.canonicalPath(workspace.standardizedFileURL)
        if let roster = rosters[key] { return roster }
        let roster = AgentRoster(workspace: workspace)
        rosters[key] = roster
        return roster
    }

    let workspace: URL
    /// Sorted by name.
    private(set) var agents: [AgentProfile] = []
    /// Bumps on every reload, so views listing files on disk (memories)
    /// refresh even when no profile changed.
    private(set) var revision = 0

    /// `<workspace>/agent-memories`.
    var folder: URL { workspace.appendingPathComponent(Self.folderName, isDirectory: true) }

    @ObservationIgnored private var watcher: AgentFolderWatcher?
    /// Avatar sources being copied in, or that failed (not retried until the field changes).
    @ObservationIgnored private var importing: Set<String> = []
    @ObservationIgnored private var failedImports: Set<String> = []

    init(workspace: URL) {
        self.workspace = workspace.standardizedFileURL
        reload()
        watcher = AgentFolderWatcher(root: self.workspace) { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    // MARK: Loading

    /// Rereads every agent folder. Malformed folders are skipped.
    func reload() {
        var loaded: [AgentProfile] = []
        var seen = Set<UUID>()
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                   options: [.skipsHiddenFiles])) ?? []
        for directory in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let (profile, avatarSource) = Self.load(directory, workspace: workspace),
                  seen.insert(profile.id).inserted else { continue }
            loaded.append(profile)
            if let avatarSource { importAvatar(avatarSource, for: profile) }
        }
        loaded.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if loaded != agents { agents = loaded }
        revision += 1
    }

    /// One agent folder, or nil when it isn't one; plus an avatar to import
    /// when agent.json points outside the folder.
    nonisolated static func load(_ directory: URL, workspace: URL) -> (AgentProfile, AvatarSource?)? {
        let directory = directory.standardizedFileURL
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("agent.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let folderName = directory.lastPathComponent
        let id = (json["id"] as? String).flatMap(UUID.init(uuidString:)) ?? stableID(for: folderName)
        let name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? folderName
        let instructions = (try? String(contentsOf: directory.appendingPathComponent("instructions.md"), encoding: .utf8)) ?? ""
        let tagline = (json["tagline"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? firstSentence(of: instructions)
        var avatarURL: URL?
        var source: AvatarSource?
        switch avatarReference(json["avatar"] as? String, directory: directory, workspace: workspace) {
        case .local(let url): avatarURL = url
        case .outside(let pending): source = pending
        case .none: break
        }
        // Until an import lands (or when the field is missing), any avatar.* in the folder.
        if avatarURL == nil { avatarURL = existingAvatar(in: directory) }
        let modified = avatarURL.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        let profile = AgentProfile(id: id, name: name, tagline: tagline, instructions: instructions, avatarURL: avatarURL,
                                   avatarModified: modified, directory: directory,
                                   memoryIndexURL: directory.appendingPathComponent("MEMORY.md"))
        return (profile, source)
    }

    /// A folder without an id keeps the same one across reloads.
    nonisolated static func stableID(for folderName: String) -> UUID {
        var bytes = Array(Insecure.MD5.hash(data: Data(("catalog-agent:" + folderName).utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x30
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The first sentence of the instructions, for a missing tagline: Markdown
    /// headings and emphasis dropped, at most ~140 characters.
    nonisolated static func firstSentence(of instructions: String) -> String {
        let lines = instructions.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let paragraph = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") && $0 != "---" }) else { return "" }
        var text = paragraph.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
        if text.hasPrefix("- ") || text.hasPrefix("* ") || text.hasPrefix("> ") { text.removeFirst(2) }
        var sentence = text
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            if ".!?".contains(text[index]), next == text.endIndex || text[next] == " " {
                sentence = String(text[...index])
                break
            }
            index = next
        }
        let limit = 140
        guard sentence.count > limit else { return sentence }
        let cut = sentence.prefix(limit)
        let trimmed = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return trimmed.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    // MARK: Names

    /// The display name made filesystem-safe: case and spaces kept; `/`,
    /// `:`, control characters and leading dots removed.
    nonisolated static func sanitizedName(_ name: String) -> String {
        var cleaned = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" }
            .map(Character.init))
        cleaned = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while cleaned.hasPrefix(".") || cleaned.hasPrefix(" ") { cleaned.removeFirst() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        guard cleaned.contains(where: { $0.isLetter || $0.isNumber }) else { return "" }
        return String(cleaned.prefix(64)).trimmingCharacters(in: .whitespaces)
    }

    /// Why `name` can't name a new agent, or nil when it can.
    func nameProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a name." }
        let safe = Self.sanitizedName(trimmed)
        if safe.isEmpty { return AgentRosterError.invalidName.errorDescription }
        if let taken = conflict(for: safe) { return AgentRosterError.duplicateName(taken).errorDescription }
        return nil
    }

    /// An existing agent or folder the name collides with, ignoring case.
    private func conflict(for safe: String) -> String? {
        if let agent = agents.first(where: { $0.name.caseInsensitiveCompare(safe) == .orderedSame
                                              || $0.folderName.caseInsensitiveCompare(safe) == .orderedSame }) {
            return agent.name
        }
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return folders.first { $0.caseInsensitiveCompare(safe) == .orderedSame }
    }

    /// Case-insensitive, for @mentions (a leading @ is ignored).
    func agent(named name: String) -> AgentProfile? {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("@") { name.removeFirst() }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return agents.first { $0.name.compare(name, options: options) == .orderedSame }
            ?? agents.first { $0.folderName.compare(name, options: options) == .orderedSame }
    }

    func agent(id: UUID) -> AgentProfile? { agents.first { $0.id == id } }

    // MARK: Editing

    @discardableResult
    func create(name: String, instructions: String, avatar: NSImage?) throws -> AgentProfile {
        let safe = Self.sanitizedName(name.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !safe.isEmpty else { throw AgentRosterError.invalidName }
        if let taken = conflict(for: safe) { throw AgentRosterError.duplicateName(taken) }
        let directory = folder.appendingPathComponent(safe, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        var json: [String: Any] = ["id": id.uuidString, "name": safe,
                                   "created": ISO8601DateFormatter().string(from: Date())]
        do {
            if let avatar, let png = AgentAvatarImage.pngData(from: avatar) {
                try png.write(to: directory.appendingPathComponent("avatar.png"), options: .atomic)
                json["avatar"] = "avatar.png"
            }
            try Self.writeJSON(json, to: directory)
            try Self.normalized(instructions).write(to: directory.appendingPathComponent("instructions.md"), atomically: true, encoding: .utf8)
            try Self.starterMemoryIndex.write(to: directory.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        } catch {
            try? manager.removeItem(at: directory)
            throw error
        }
        reload()
        guard let profile = agent(id: id) else { throw AgentRosterError.notFound }
        return profile
    }

    /// Changes what's given; an empty tagline goes back to the instructions' first sentence.
    func update(_ id: UUID, instructions: String?, tagline: String?, avatar: NSImage?) throws {
        guard let profile = agent(id: id) else { throw AgentRosterError.notFound }
        let directory = profile.directory
        if let instructions {
            try Self.normalized(instructions).write(to: directory.appendingPathComponent("instructions.md"), atomically: true, encoding: .utf8)
        }
        if tagline != nil || avatar != nil {
            var json = Self.readJSON(in: directory) ?? ["id": id.uuidString, "name": profile.name]
            if let tagline {
                let trimmed = tagline.trimmingCharacters(in: .whitespacesAndNewlines)
                json["tagline"] = trimmed.isEmpty ? nil : trimmed
            }
            if let avatar {
                guard let png = AgentAvatarImage.pngData(from: avatar) else { throw CocoaError(.fileWriteUnknown) }
                try Self.replaceAvatar(in: directory, data: png, ext: "png")
                json["avatar"] = "avatar.png"
            }
            try Self.writeJSON(json, to: directory)
        }
        reload()
    }

    /// Moves the agent's folder, memories and all, to the Trash, and
    /// returns where it went.
    @discardableResult
    func delete(_ id: UUID) throws -> URL? {
        guard let profile = agent(id: id) else { throw AgentRosterError.notFound }
        var trashed: NSURL?
        try FileManager.default.trashItem(at: profile.directory, resultingItemURL: &trashed)
        reload()
        return trashed as URL?
    }

    /// The agent's Markdown files other than instructions.md (subfolders
    /// included): MEMORY.md first, then the most recently modified.
    func memories(of id: UUID) -> [URL] {
        guard let profile = agent(id: id) else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: profile.directory, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files: [(url: URL, modified: Date)] = []
        var index: URL?
        let base = Workspace.canonicalPath(profile.directory)
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "md" {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            let atTop = Workspace.canonicalPath(url.deletingLastPathComponent()) == base
            if atTop && url.lastPathComponent == "instructions.md" { continue }
            if atTop && url.lastPathComponent == "MEMORY.md" { index = url; continue }
            files.append((url, values?.contentModificationDate ?? .distantPast))
        }
        files.sort { $0.modified != $1.modified ? $0.modified > $1.modified
                     : $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
        return (index.map { [$0] } ?? []) + files.map(\.url)
    }

    // MARK: Files

    nonisolated static let starterMemoryIndex = """
    # Memory index: one line per memory file in this folder, as - [Title](file.md): what it holds.

    """

    private static func normalized(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "" : trimmed + "\n"
    }

    nonisolated static func readJSON(in directory: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("agent.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    nonisolated static func writeJSON(_ json: [String: Any], to directory: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try (data + Data("\n".utf8)).write(to: directory.appendingPathComponent("agent.json"), options: .atomic)
    }

    nonisolated static let avatarExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif"]

    nonisolated static func existingAvatar(in directory: URL) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted()
            .first { ($0 as NSString).deletingPathExtension == "avatar" && avatarExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .map { directory.appendingPathComponent($0) }
    }

    /// Writes `avatar.<ext>`, then removes other avatar.* files.
    nonisolated static func replaceAvatar(in directory: URL, data: Data, ext: String) throws {
        let target = directory.appendingPathComponent("avatar.\(ext)")
        try data.write(to: target, options: .atomic)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where (name as NSString).deletingPathExtension == "avatar" && name != target.lastPathComponent
            && avatarExtensions.contains((name as NSString).pathExtension.lowercased()) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: Avatar import

    /// Where agent.json's `avatar` points when it isn't a file in the folder.
    struct AvatarSource: Equatable, Sendable {
        /// The field as written, to rewrite it only if unchanged.
        let field: String
        /// An https URL or a local file.
        let url: URL
    }

    enum AvatarReference: Equatable {
        case local(URL)
        case outside(AvatarSource)
    }

    /// `avatar` may name a file in the agent's folder, a workspace-relative
    /// or absolute path, or an https URL.
    nonisolated static func avatarReference(_ field: String?, directory: URL, workspace: URL) -> AvatarReference? {
        guard let field = field?.trimmingCharacters(in: .whitespacesAndNewlines), !field.isEmpty else { return nil }
        if let url = URL(string: field), let scheme = url.scheme?.lowercased(), scheme.count > 1 {
            if scheme == "https" { return .outside(AvatarSource(field: field, url: url)) }
            if scheme == "file" { return localReference(url.standardizedFileURL, field: field, directory: directory) }
            return nil
        }
        let path = (field as NSString).expandingTildeInPath
        let candidates = path.hasPrefix("/") ? [URL(fileURLWithPath: path)]
            : [directory.appendingPathComponent(path), workspace.appendingPathComponent(path)]
        guard let file = candidates.map(\.standardizedFileURL).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        return localReference(file, field: field, directory: directory)
    }

    private nonisolated static func localReference(_ file: URL, field: String, directory: URL) -> AvatarReference? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let inside = Workspace.canonicalPath(file).hasPrefix(Workspace.canonicalPath(directory) + "/")
        return inside ? .local(file) : .outside(AvatarSource(field: field, url: file))
    }

    /// Copies or downloads the picture into the folder as avatar.<ext> and
    /// points agent.json at it, off the main thread. On failure the old
    /// avatar stays.
    private func importAvatar(_ source: AvatarSource, for profile: AgentProfile) {
        let key = profile.directory.path + "\n" + source.field
        guard !importing.contains(key), !failedImports.contains(key) else { return }
        importing.insert(key)
        let directory = profile.directory
        Task { [weak self] in
            let ok = await Task.detached(priority: .utility) { await Self.performImport(source, into: directory) }.value
            guard let self else { return }
            importing.remove(key)
            if ok { reload() } else { failedImports.insert(key) }
        }
    }

    /// With `CATALOG_MEDIA_LOG` in test runs, says how it went.
    nonisolated static func performImport(_ source: AvatarSource, into directory: URL) async -> Bool {
        let result = await importResult(source, into: directory)
        AgentMediaLoader.log("avatar import \(directory.lastPathComponent) \(source.field): \(result ?? "ok")")
        return result == nil
    }

    /// nil on success, else why not.
    private nonisolated static func importResult(_ source: AvatarSource, into directory: URL) async -> String? {
        let data: Data
        if source.url.isFileURL {
            guard let local = try? Data(contentsOf: source.url) else { return "unreadable" }
            data = local
        } else {
            var request = URLRequest(url: source.url, timeoutInterval: 20)
            // Wikimedia, a likely source, asks for a descriptive User-Agent.
            request.setValue(WikipediaClient.userAgent, forHTTPHeaderField: "User-Agent")
            let remote: Data, response: URLResponse
            do { (remote, response) = try await URLSession.shared.data(for: request) } catch { return error.localizedDescription }
            if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) { return "HTTP \(status)" }
            data = remote
        }
        guard data.count < 30_000_000, let image = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(image) > 0, let type = CGImageSourceGetType(image) as String?,
              var ext = UTType(type)?.preferredFilenameExtension?.lowercased() else { return "not an image" }
        if ext == "jpeg" { ext = "jpg" }
        guard avatarExtensions.contains(ext) else { return "unsupported type \(ext)" }
        // Only if agent.json still points there (someone may have changed it meanwhile).
        guard var json = readJSON(in: directory),
              (json["avatar"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == source.field else { return "agent.json changed" }
        do {
            try replaceAvatar(in: directory, data: data, ext: ext)
            json["avatar"] = "avatar.\(ext)"
            try writeJSON(json, to: directory)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

/// Avatars are stored square, at most 512 pixels, as PNG.
enum AgentAvatarImage {
    static let maxPixels = 512

    /// Center-crops to a square and scales down to at most 512 pixels.
    static func squared(_ image: NSImage, maxPixels: Int = maxPixels) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        let side = min(cg.width, cg.height)
        guard side > 0, let cropped = cg.cropping(to: CGRect(x: (cg.width - side) / 2, y: (cg.height - side) / 2, width: side, height: side))
        else { return nil }
        let target = min(side, maxPixels)
        guard let context = CGContext(data: nil, width: target, height: target, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: target, height: target))
        return context.makeImage()
    }

    static func pngData(from image: NSImage) -> Data? {
        guard let square = squared(image) else { return nil }
        return NSBitmapImageRep(cgImage: square).representation(using: .png, properties: [:])
    }
}

/// FSEvents on the workspace, filtered to `agent-memories/`, so edits
/// inside agent folders (memories, profile files) reach the roster.
final class AgentFolderWatcher: @unchecked Sendable {
    private let prefix: String
    private let onChange: () -> Void
    private let queue = DispatchQueue(label: "Catalog.AgentRoster", qos: .utility)
    private var stream: FSEventStreamRef?
    private var pending = false

    private final class Weak {
        weak var watcher: AgentFolderWatcher?
        init(_ watcher: AgentFolderWatcher) { self.watcher = watcher }
    }

    /// `onChange` runs on the main queue, at most every ~0.2s.
    init(root: URL, onChange: @escaping () -> Void) {
        let canonicalRoot = Workspace.canonicalPath(root)
        prefix = canonicalRoot + "/" + AgentRoster.folderName
        self.onChange = onChange
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passRetained(Weak(self)).toOpaque(), retain: nil,
                                           release: { Unmanaged<Weak>.fromOpaque($0!).release() }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info, let watcher = Unmanaged<Weak>.fromOpaque(info).takeUnretainedValue().watcher,
                  let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
            watcher.changed(paths)
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [canonicalRoot] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes))
        else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    deinit {
        guard let stream else { return }
        queue.async { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
    }

    /// Runs on `queue`.
    private func changed(_ paths: [String]) {
        // The folder itself, anything in it, or a parent replaced wholesale.
        guard paths.contains(where: { $0 == prefix || $0.hasPrefix(prefix + "/") || prefix.hasPrefix($0 + "/") }), !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            queue.sync { self.pending = false }
            onChange()
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
