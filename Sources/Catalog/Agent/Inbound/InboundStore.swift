import Foundation
import CryptoKit
import Observation
import Security

/// The connected agents the inbound MCP server accepts, the server's
/// on/off switch and port, and each connection's recent activity.
///
/// Stored in `<Application Support>/Catalog/Connected Agents/` (a per-run
/// temporary folder in test mode) as JSON, owner-only. Tokens are never
/// stored: only their SHA-256. A token is 32 random bytes, so its hash can't
/// be reversed or guessed, needs no salt or slow hash, and is useless to
/// whoever reads the file. That keeps tokens out of the Keychain, whose items
/// ask for permission again after every rebuild of the ad-hoc-signed app.
/// See docs/mcp-server.md.
@MainActor @Observable final class InboundStore {
    static let shared = InboundStore(directory: AppState.supportDirectory.appendingPathComponent("Connected Agents", isDirectory: true))

    struct Connection: Codable, Identifiable, Equatable {
        var id = UUID()
        var name: String
        /// Hex SHA-256 of the token.
        var tokenHash: String
        /// The token's last four characters, to tell tokens apart.
        var tokenHint: String
        var created = Date()
        var lastUsed: Date?
        /// The last client that used it ("claude-code 2.1 · MCP 2026-07-28").
        var lastClient: String?
        var grants: [InboundGrant]
    }

    struct Activity: Codable, Equatable, Identifiable {
        var id = UUID()
        var time: Date
        var tool: String
        var path: String?
        var ok: Bool
        var note: String?
    }

    static let defaultPort = 47100
    static let activityLimit = 200

    private(set) var enabled = false
    private(set) var port = InboundStore.defaultPort
    private(set) var connections: [Connection] = []
    private(set) var activity: [UUID: [Activity]] = [:]
    /// Requests refused for a missing or wrong token since launch.
    var refusedRequests = 0
    /// Called when the switch or port changes, so the server follows.
    @ObservationIgnored var onServerSettingsChange: (() -> Void)?

    let directory: URL
    private var settingsURL: URL { directory.appendingPathComponent("connections.json") }
    private var activityURL: URL { directory.appendingPathComponent("activity.json") }
    @ObservationIgnored private var activitySave: DispatchWorkItem?

    init(directory: URL) {
        self.directory = directory
        load()
    }

    // MARK: Server settings

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        save()
        onServerSettingsChange?()
    }

    func setPort(_ value: Int) {
        guard (1024...65535).contains(value), value != port else { return }
        port = value
        save()
        onServerSettingsChange?()
    }

    // MARK: Connections

    /// A new connection and its token, which is shown once and never stored.
    @discardableResult
    func create(name: String, grants: [InboundGrant]) -> (connection: Connection, token: String) {
        let token = Self.makeToken()
        let connection = Connection(name: Self.cleanName(name), tokenHash: Self.hash(token), tokenHint: String(token.suffix(4)), grants: grants)
        connections.append(connection)
        save()
        return (connection, token)
    }

    func update(_ id: UUID, name: String? = nil, grants: [InboundGrant]? = nil) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        if let name { connections[index].name = Self.cleanName(name) }
        if let grants { connections[index].grants = grants }
        save()
    }

    /// A fresh token; the old one stops working at once.
    func regenerateToken(_ id: UUID) -> String? {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return nil }
        let token = Self.makeToken()
        connections[index].tokenHash = Self.hash(token)
        connections[index].tokenHint = String(token.suffix(4))
        save()
        return token
    }

    func revoke(_ id: UUID) {
        connections.removeAll { $0.id == id }
        activity[id] = nil
        save()
        saveActivitySoon()
    }

    func connection(_ id: UUID) -> Connection? { connections.first { $0.id == id } }

    /// The connection a bearer token belongs to. Every stored hash is
    /// compared, in constant time, whichever matches.
    func authenticate(_ token: String) -> Connection? {
        guard !token.isEmpty, token.utf8.count <= 256 else { return nil }
        let presented = Self.hash(token)
        var match: Connection?
        for connection in connections where Self.constantTimeEqual(presented, connection.tokenHash) { match = connection }
        return match
    }

    // MARK: Activity

    func touch(_ id: UUID, client: String?) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[index].lastUsed = Date()
        if let client { connections[index].lastClient = client }
        saveSoon()
    }

    func record(_ id: UUID, tool: String, path: String?, ok: Bool, note: String? = nil) {
        guard connections.contains(where: { $0.id == id }) else { return }
        var list = activity[id] ?? []
        list.insert(Activity(time: Date(), tool: tool, path: path, ok: ok, note: note.map { String($0.prefix(200)) }), at: 0)
        if list.count > Self.activityLimit { list.removeLast(list.count - Self.activityLimit) }
        activity[id] = list
        touch(id, client: nil)
        saveActivitySoon()
    }

    func clearActivity(_ id: UUID) {
        activity[id] = nil
        saveActivitySoon()
    }

    // MARK: Test fixtures

    /// `--inbound-mcp-fixture file.json` (test mode): connections with known
    /// tokens, `{"port": 0, "connections": [{"name", "token", "grants":
    /// [{"path", "access": "read-only"|"read-write"}]}]}`; turns the server on.
    func loadFixture(_ url: URL) throws {
        guard AppState.isTesting else { return }
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        connections = (json["connections"] as? [[String: Any]] ?? []).map { entry in
            let token = entry["token"] as? String ?? Self.makeToken()
            let grants = (entry["grants"] as? [[String: Any]] ?? []).map { grant in
                InboundGrant(path: grant["path"] as? String ?? "", access: InboundGrant.Access(rawValue: grant["access"] as? String ?? "") ?? .readOnly)
            }
            return Connection(name: entry["name"] as? String ?? "Fixture", tokenHash: Self.hash(token), tokenHint: String(token.suffix(4)), grants: grants)
        }
        // 0: an ephemeral port (the test reads it from the info file).
        port = json["port"] as? Int ?? Self.defaultPort
        enabled = true
        save()
    }

    // MARK: Tokens

    /// `ctlg_` and 32 random bytes as hex (the prefix makes leaked tokens
    /// easy to recognise and to scan for).
    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            fatalError("No secure random bytes for a connection token")
        }
        return "ctlg_" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    static func cleanName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Agent" : String(trimmed.prefix(60))
    }

    // MARK: Persistence

    private struct Saved: Codable {
        var version = 1
        var enabled: Bool
        var port: Int
        var connections: [Connection]
    }

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: settingsURL), let saved = try? decoder.decode(Saved.self, from: data) {
            enabled = saved.enabled
            port = saved.port
            connections = saved.connections
        }
        if let data = try? Data(contentsOf: activityURL), let saved = try? decoder.decode([String: [Activity]].self, from: data) {
            activity = Dictionary(uniqueKeysWithValues: saved.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
        }
    }

    private func write(_ data: Data, to url: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: url, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    func save() {
        guard let data = try? encoder().encode(Saved(enabled: enabled, port: port, connections: connections)) else { return }
        write(data, to: settingsURL)
    }

    @ObservationIgnored private var pendingSave: DispatchWorkItem?

    private func saveSoon() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.save() } }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func saveActivitySoon() {
        activitySave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let keyed = Dictionary(uniqueKeysWithValues: self.activity.map { ($0.key.uuidString, $0.value) })
                if let data = try? self.encoder().encode(keyed) { self.write(data, to: self.activityURL) }
            }
        }
        activitySave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// Writes pending changes now (quitting, tests).
    func flush() {
        pendingSave?.perform()
        activitySave?.perform()
    }
}
