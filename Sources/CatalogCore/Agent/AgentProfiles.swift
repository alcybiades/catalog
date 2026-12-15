import Foundation
import CryptoKit

// Adapted from Sources/Catalog/Agent/AgentRoster.swift: the workspace roster
// format (docs/multi-agent.md), reading and editing, without AppKit, the
// folder watcher or avatar import. Files are written exactly as the Mac
// writes them (agent.json pretty-printed with sorted keys, instructions.md
// trimmed with one trailing newline, the starter MEMORY.md, a square PNG
// avatar of at most 512 pixels), through file coordination, so an agent
// made or edited on either device appears on the other through the synced
// folder. iOS adds one optional agent.json key, `model` (a Claude model id
// the agent's turns run on); the Mac keeps unknown keys when it rewrites
// agent.json and ignores this one.

/// A named persona stored in the workspace, at
/// `<workspace>/agent-memories/<name>/`:
///
///     agent.json        {"id", "name", "tagline"?, "avatar"?, "created"?}
///     instructions.md   the role the user wrote (the system prompt body)
///     avatar.<ext>      optional picture
///     MEMORY.md         index of the agent's memories
///     *.md              memories
public struct AgentProfile: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    /// agent.json's `tagline`, else the first sentence of the instructions.
    public var tagline: String
    public var instructions: String
    /// A local image file inside `directory`, if any.
    public var avatarURL: URL?
    /// agent.json's `model` (iOS): the Claude model its turns use, else the chat's.
    public var model: String?
    /// `<workspace>/agent-memories/<name>`.
    public let directory: URL
    /// `directory/MEMORY.md`.
    public var memoryIndexURL: URL { directory.appendingPathComponent("MEMORY.md") }
    public var folderName: String { directory.lastPathComponent }

    public init(id: UUID, name: String, tagline: String, instructions: String, avatarURL: URL?, directory: URL, model: String? = nil) {
        self.id = id
        self.name = name
        self.tagline = tagline
        self.instructions = instructions
        self.avatarURL = avatarURL
        self.directory = directory
        self.model = model
    }
}

public enum AgentProfiles {
    public static let folderName = "agent-memories"
    public static let avatarExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif"]

    /// Every agent in `workspace`, sorted by name. Malformed folders (no
    /// readable agent.json) are skipped, as on the Mac. Files are read
    /// directly; callers on iCloud folders should make sure they're
    /// downloaded (`CoordinatedFiles.ensureDownloaded`) first.
    public static func load(workspace: URL) -> [AgentProfile] {
        let folder = workspace.appendingPathComponent(folderName, isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                   options: [.skipsHiddenFiles])) ?? []
        var seen = Set<UUID>()
        var agents: [AgentProfile] = []
        for directory in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
                  let profile = load(directory), seen.insert(profile.id).inserted else { continue }
            agents.append(profile)
        }
        return agents.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// One agent folder, or nil when it isn't one.
    public static func load(_ directory: URL) -> AgentProfile? {
        let directory = directory.standardizedFileURL
        guard let data = try? CoordinatedFiles.read(directory.appendingPathComponent("agent.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let folderName = directory.lastPathComponent
        let id = (json["id"] as? String).flatMap(UUID.init(uuidString:)) ?? stableID(for: folderName)
        let name = nonEmpty((json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? folderName
        let instructions = (try? CoordinatedFiles.readText(directory.appendingPathComponent("instructions.md"))) ?? ""
        let tagline = nonEmpty((json["tagline"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)) ?? firstSentence(of: instructions)
        var avatar: URL?
        if let field = (json["avatar"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !field.isEmpty,
           !field.contains("://"), !field.hasPrefix("/") {
            let candidate = directory.appendingPathComponent(field).standardizedFileURL
            // Only a picture inside the agent's own folder (the Mac copies others in).
            if candidate.path.hasPrefix(directory.path + "/"), FileManager.default.fileExists(atPath: candidate.path) { avatar = candidate }
        }
        if avatar == nil { avatar = existingAvatar(in: directory) }
        let model = nonEmpty((json["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
        return AgentProfile(id: id, name: name, tagline: tagline, instructions: instructions, avatarURL: avatar, directory: directory,
                            model: model)
    }

    private static func nonEmpty(_ string: String?) -> String? {
        guard let string, !string.isEmpty else { return nil }
        return string
    }

    /// A folder without an id keeps the same one across reloads (and devices:
    /// the Mac derives it the same way).
    public static func stableID(for folderName: String) -> UUID {
        var bytes = Array(Insecure.MD5.hash(data: Data(("catalog-agent:" + folderName).utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x30
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// The first sentence of the instructions, for a missing tagline: Markdown
    /// headings and emphasis dropped, at most ~140 characters.
    public static func firstSentence(of instructions: String) -> String {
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

    public static func existingAvatar(in directory: URL) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted()
            .first { ($0 as NSString).deletingPathExtension == "avatar" && avatarExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .map { directory.appendingPathComponent($0) }
    }

    /// The agent whose name (or folder name) is `name`, ignoring case and
    /// diacritics; a leading @ is ignored.
    public static func agent(named name: String, in agents: [AgentProfile]) -> AgentProfile? {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("@") { name.removeFirst() }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return agents.first { $0.name.compare(name, options: options) == .orderedSame }
            ?? agents.first { $0.folderName.compare(name, options: options) == .orderedSame }
    }
}
