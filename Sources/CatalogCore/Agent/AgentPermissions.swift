import Foundation
import CryptoKit

// Visible permissions for the phone's agents. Vocabulary and saved shapes
// follow the Mac's (PR #80, `AgentPermissionRules.swift`): a request is a
// `PermissionAsk` shown as a card, answered Allow once / Always allow (a
// narrow `PermissionRule`) / Deny with a note, and saved on the chat item
// (`ChatRecord.Item.permission`, kind "permission"). The phone's tools are
// all in process and scoped to the picked folder, so the policy is small:
// ordinary reads and writes in the folder are pre-approved; deleting,
// moving, and writing where an agent isn't expected to (another agent's
// folder, hidden folders) ask first. Nothing is ever denied silently: a
// refusal reaches the model as a tool error saying the user declined.

/// A remembered "Always allow", for one agent (or the plain assistant) in
/// one folder. The phone uses `folder` (a path relative to the picked
/// folder; read-write) and `tool`; `command` and `domain` exist for the
/// Mac's format.
public struct PermissionRule: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case command, domain, folder, tool }
    public var kind: Kind
    public var value: String
    /// Folders: writes too.
    public var write: Bool
    public var created: Date

    public var id: String { "\(kind.rawValue)|\(value)|\(write)" }

    public init(kind: Kind, value: String, write: Bool = false, created: Date = Date()) {
        self.kind = kind
        self.value = value
        self.write = write
        self.created = created
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        value = try container.decode(String.self, forKey: .value)
        write = try container.decodeIfPresent(Bool.self, forKey: .write) ?? false
        created = (try? container.decodeIfPresent(Date.self, forKey: .created)) ?? Date(timeIntervalSince1970: 0)
    }

    public static func == (lhs: PermissionRule, rhs: PermissionRule) -> Bool { lhs.id == rhs.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// How the rule reads in lists and under the Always button.
    public var label: String {
        switch kind {
        case .command: "Commands starting with `\(value)`"
        case .domain: "Network access to \(value)"
        case .folder: (write ? "Changes in " : "Reading ") + (value == "." ? "the whole folder" : value + "/")
        case .tool: "The tool \(value)"
        }
    }
}

/// What an agent asks for, as its card shows it. `subject` is the complete
/// path or input: never shortened.
public struct PermissionAsk: Equatable, Sendable, Codable {
    public enum Kind: String, Equatable, Sendable, Codable {
        /// A tool call waiting for the answer (the only kind on the phone).
        case tool
        /// The agent's `request_access` call (Mac).
        case access
        /// Something already failed (Mac: sandbox, Codex).
        case blocked
    }
    public var kind: Kind
    /// The tool's name (`delete_file`, `move_file`, …).
    public var tool: String
    /// "Delete a file".
    public var title: String
    /// The exact path or paths.
    public var subject: String
    /// Why it needs approval.
    public var reason: String
    /// The whole request (pretty JSON), shown on expand.
    public var full: String
    /// The "Always allow" rule offered; nil when no narrow rule is safe.
    public var suggestion: PermissionRule?
    /// Phone: the folder-relative paths the call touches, for rule matching.
    public var paths: [String]?

    public init(kind: Kind = .tool, tool: String, title: String, subject: String, reason: String, full: String,
                suggestion: PermissionRule?, paths: [String]? = nil) {
        self.kind = kind
        self.tool = tool
        self.title = title
        self.subject = subject
        self.reason = reason
        self.full = full
        self.suggestion = suggestion
        self.paths = paths
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        tool = try container.decodeIfPresent(String.self, forKey: .tool) ?? ""
        title = try container.decode(String.self, forKey: .title)
        subject = try container.decode(String.self, forKey: .subject)
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        full = try container.decodeIfPresent(String.self, forKey: .full) ?? subject
        suggestion = try container.decodeIfPresent(PermissionRule.self, forKey: .suggestion)
        paths = try container.decodeIfPresent([String].self, forKey: .paths)
    }
}

/// How the user answered a card.
public enum PermissionAnswer: Equatable, Sendable {
    case allowOnce
    /// Remember `rule` for this agent in this folder.
    case always(PermissionRule)
    case deny(note: String?)

    public var allows: Bool { if case .deny = self { false } else { true } }

    /// The card's outcome line, as the Mac words it.
    public var detail: String {
        switch self {
        case .allowOnce: "Allowed once"
        case .always(let rule): "Always allowed: \(rule.label)"
        case .deny(let note):
            if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty { "Denied · “\(note)”" } else { "Denied" }
        }
    }
}

/// Asks the user about a tool call and waits for the answer. A transport
/// calls it before a risky tool runs; the app shows a card in the chat.
/// A remote transport would forward the same ask over its connection.
public typealias AgentApprover = @Sendable (PermissionAsk) async -> PermissionAnswer

/// Which of the phone's tool calls need the user's approval.
public enum AgentPermissionPolicy {
    /// The card for `name` with `input`, or nil when the call is pre-approved.
    /// `agentFolder` is the asking agent's own folder (relative), if any.
    public static func ask(tool name: String, input: [String: Any], scope: FileScope, agentFolder: String?) -> PermissionAsk? {
        func relative(_ key: String) -> String? {
            guard let raw = input[key] as? String, let url = try? scope.resolve(raw, allowRoot: false) else { return nil }
            return scope.relativePath(of: url)
        }
        let full = (try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        switch name {
        case "delete_file":
            // Escapes are refused by the tool itself; nothing to ask.
            guard let path = relative("path") else { return nil }
            return PermissionAsk(tool: name, title: "Delete a file", subject: path,
                                 reason: "Agents never delete without asking. It goes to Recently Deleted, where you can restore it.",
                                 full: full, suggestion: folderRule(parentOf: path), paths: [path])
        case "move_file":
            guard let from = relative("from"), let to = relative("to") else { return nil }
            let fromParent = parent(of: from), toParent = parent(of: to)
            let rename = fromParent == toParent
            return PermissionAsk(tool: name, title: rename ? "Rename a file" : "Move a file", subject: "\(from) → \(to)",
                                 reason: "Moving or renaming changes where you (and links in your notes) find it.",
                                 full: full, suggestion: rename ? folderRule(parentOf: from) : nil, paths: [from, to])
        case "write_file", "edit_file", "create_folder":
            guard let path = relative("path") else { return nil }
            if let other = otherAgentFolder(path, own: agentFolder) {
                return PermissionAsk(tool: name, title: "Change another agent's files", subject: path,
                                     reason: "\(other.split(separator: "/").last.map(String.init) ?? other)'s folder holds its profile and memories; only that agent changes it on its own.",
                                     full: full, suggestion: PermissionRule(kind: .folder, value: other, write: true), paths: [path])
            }
            if path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                return PermissionAsk(tool: name, title: "Change a hidden file", subject: path,
                                     reason: "Hidden files usually hold settings for apps, not notes.",
                                     full: full, suggestion: folderRule(parentOf: path), paths: [path])
            }
            return nil
        default:
            return nil
        }
    }

    /// Whether a remembered rule answers `ask` without a card.
    public static func covers(_ rules: [PermissionRule], _ ask: PermissionAsk) -> Bool {
        let paths = ask.paths ?? []
        if rules.contains(where: { $0.kind == .tool && $0.value == ask.tool }) { return true }
        guard !paths.isEmpty else { return false }
        return paths.allSatisfy { path in
            rules.contains { $0.kind == .folder && $0.write && inside(path, $0.value) }
        }
    }

    /// `path` is `folder` or inside it ("." covers everything).
    static func inside(_ path: String, _ folder: String) -> Bool {
        folder == "." || path == folder || path.hasPrefix(folder + "/")
    }

    static func parent(of path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "." : parent
    }

    /// The file's folder, never the picked folder's root (as the Mac never
    /// offers `/` or a top-level folder).
    static func folderRule(parentOf path: String) -> PermissionRule? {
        let folder = parent(of: path)
        return folder == "." ? nil : PermissionRule(kind: .folder, value: folder, write: true)
    }

    /// `agent-memories/<name>` when `path` is inside an agent's folder that isn't `own`.
    static func otherAgentFolder(_ path: String, own: String?) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == AgentProfiles.folderName else { return nil }
        let folder = parts[0] + "/" + parts[1]
        if let own, own.compare(folder, options: .caseInsensitive) == .orderedSame { return nil }
        return folder
    }
}

/// Remembered "Always allow" rules, per folder and per agent, in the app's
/// own storage (not in the folder: agents write their folders with ordinary
/// tools, so a rule file there would let an agent grant itself access).
public final class PermissionStore: @unchecked Sendable {
    public static let assistantKey = "assistant"
    public let directory: URL
    private let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    private struct File: Codable {
        var folder: String
        var agents: [String: [PermissionRule]]
    }

    private func url(for folder: URL) -> URL {
        let key = folder.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }

    private func read(_ folder: URL) -> File {
        guard let data = try? Data(contentsOf: url(for: folder)), let file = try? JSONDecoder().decode(File.self, from: data) else {
            return File(folder: folder.standardizedFileURL.path, agents: [:])
        }
        return file
    }

    private func write(_ file: File, folder: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(file) { try? data.write(to: url(for: folder), options: .atomic) }
    }

    public static func key(for agent: UUID?) -> String { agent?.uuidString ?? assistantKey }

    public func rules(folder: URL, agent: UUID?) -> [PermissionRule] {
        lock.lock(); defer { lock.unlock() }
        return read(folder).agents[Self.key(for: agent)] ?? []
    }

    public func add(_ rule: PermissionRule, folder: URL, agent: UUID?) {
        lock.lock(); defer { lock.unlock() }
        var file = read(folder)
        var rules = file.agents[Self.key(for: agent)] ?? []
        guard !rules.contains(rule) else { return }
        rules.append(rule)
        file.agents[Self.key(for: agent)] = rules
        write(file, folder: folder)
    }

    public func remove(_ rule: PermissionRule, folder: URL, agent: UUID?) {
        lock.lock(); defer { lock.unlock() }
        var file = read(folder)
        file.agents[Self.key(for: agent)]?.removeAll { $0 == rule }
        write(file, folder: folder)
    }
}
