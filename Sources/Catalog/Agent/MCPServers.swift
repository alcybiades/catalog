import Foundation
import Security

/// An MCP server the assistant can use, configured in Settings. Header and
/// environment values (often tokens) live in the Keychain, never here.
struct MCPServer: Codable, Identifiable, Equatable {
    enum Transport: String, Codable, CaseIterable {
        /// Streamable HTTP, the current remote transport.
        case http
        /// The older HTTP + Server-Sent Events transport.
        case sse
        /// A local command speaking MCP over stdin and stdout.
        case stdio

        var title: String {
            switch self {
            case .http: return "Remote (HTTP)"
            case .sse: return "Remote (SSE)"
            case .stdio: return "Local command"
            }
        }
    }

    var id = UUID()
    var name: String
    var enabled = true
    var transport: Transport
    var url = ""
    var command = ""
    var arguments: [String] = []
    /// Names of headers (remote) and environment variables (local), in
    /// order; their values are in `MCPSecrets`.
    var headerNames: [String] = []
    var environmentNames: [String] = []

    var isRemote: Bool { transport != .stdio }

    /// Krea's hosted server: image and video generation, signed in with
    /// OAuth (or a `Authorization: Bearer` API token from krea.ai/app/api/tokens).
    static func krea() -> MCPServer {
        MCPServer(name: "Krea", transport: .http, url: "https://api.krea.ai/mcp")
    }

    /// The key the CLIs know the server by (`mcp__<key>__<tool>`): letters,
    /// digits, `-` and `_` only, unique among `servers`.
    static func configNames(_ servers: [MCPServer]) -> [UUID: String] {
        var names: [UUID: String] = [:]
        var used = Set<String>()
        for server in servers {
            var base = String(server.name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") ? $0 : "-" })
            while base.contains("--") { base = base.replacingOccurrences(of: "--", with: "-") }
            base = base.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
            if base.isEmpty { base = "server" }
            var name = base
            var suffix = 2
            while used.contains(name) { name = "\(base)-\(suffix)"; suffix += 1 }
            used.insert(name)
            names[server.id] = name
        }
        return names
    }
}

/// Header and environment values for one server, and its OAuth sign-in.
struct MCPSecrets: Codable, Equatable {
    var headers: [String: String] = [:]
    var environment: [String: String] = [:]
}

struct MCPTokens: Codable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var clientID: String
    var tokenEndpoint: String
    var resource: String?
    var redirectURI: String?

    var isExpiring: Bool { expiresAt.map { $0.timeIntervalSinceNow < 90 } ?? false }
}

/// The Keychain, or memory in test runs so automated checks never touch
/// the user's Keychain.
enum MCPKeychain {
    private static let service = "com.grant.catalog.mcp"
    nonisolated(unsafe) private static var memory: [String: Data] = [:]
    private static let lock = NSLock()

    static func read(_ account: String) -> Data? {
        if AppState.isTesting { lock.lock(); defer { lock.unlock() }; return memory[account] }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func write(_ data: Data?, _ account: String) {
        if AppState.isTesting { lock.lock(); memory[account] = data; lock.unlock(); return }
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        SecItemDelete(base as CFDictionary)
        guard let data else { return }
        var item = base
        item[kSecValueData] = data
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        item[kSecAttrLabel] = "Catalog MCP server credentials"
        SecItemAdd(item as CFDictionary, nil)
    }

    static func secrets(_ id: UUID) -> MCPSecrets {
        read(id.uuidString).flatMap { try? JSONDecoder().decode(MCPSecrets.self, from: $0) } ?? MCPSecrets()
    }

    static func setSecrets(_ secrets: MCPSecrets?, _ id: UUID) {
        let empty = secrets.map { $0.headers.isEmpty && $0.environment.isEmpty } ?? true
        write(empty ? nil : try? JSONEncoder().encode(secrets), id.uuidString)
    }

    static func tokens(_ id: UUID) -> MCPTokens? {
        read(id.uuidString + ".oauth").flatMap { try? JSONDecoder().decode(MCPTokens.self, from: $0) }
    }

    static func setTokens(_ tokens: MCPTokens?, _ id: UUID) {
        write(tokens.flatMap { try? JSONEncoder().encode($0) }, id.uuidString + ".oauth")
    }
}

/// One server ready to launch: its secrets resolved and its key chosen.
struct MCPResolvedServer {
    var server: MCPServer
    var key: String
    var headers: [(name: String, value: String)]
    var environment: [(name: String, value: String)]
}

/// What a run passes each provider, built from the enabled servers.
/// Secrets travel in the child process's environment (referenced from the
/// configuration by variable name), never in arguments or files.
struct MCPLaunch {
    var servers: [MCPResolvedServer]

    static let empty = MCPLaunch(servers: [])
    var isEmpty: Bool { servers.isEmpty }

    /// Server keys to the names the user gave them, for transcript labels.
    var displayNames: [String: String] {
        Dictionary(servers.map { ($0.key, $0.server.name) }, uniquingKeysWith: { first, _ in first })
    }

    private static func variable(_ index: Int, _ kind: String, _ offset: Int) -> String {
        "CATALOG_MCP_\(index)_\(kind)\(offset)"
    }

    // MARK: Claude Code

    /// `--mcp-config` JSON (values as `${VAR}`, which Claude Code expands),
    /// the `--allowedTools` entries that let headless runs call every tool
    /// on these servers, and the environment holding the values.
    func claudeCode() -> (config: String, allowedTools: [String], environment: [String: String]) {
        var entries: [String: Any] = [:]
        var environment: [String: String] = [:]
        for (index, resolved) in servers.enumerated() {
            var entry: [String: Any]
            switch resolved.server.transport {
            case .http, .sse:
                entry = ["type": resolved.server.transport.rawValue, "url": resolved.server.url]
                var headers: [String: String] = [:]
                for (offset, header) in resolved.headers.enumerated() {
                    let name = Self.variable(index, "H", offset)
                    environment[name] = header.value
                    headers[header.name] = "${\(name)}"
                }
                if !headers.isEmpty { entry["headers"] = headers }
            case .stdio:
                entry = ["type": "stdio", "command": resolved.server.command, "args": resolved.server.arguments]
                var env: [String: String] = [:]
                for (offset, variable) in resolved.environment.enumerated() {
                    let name = Self.variable(index, "E", offset)
                    environment[name] = variable.value
                    env[variable.name] = "${\(name)}"
                }
                if !env.isEmpty { entry["env"] = env }
            }
            entries[resolved.key] = entry
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["mcpServers": entries], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        // `mcp__<server>` allows every tool the server offers.
        return (String(decoding: data, as: UTF8.self), servers.map { "mcp__" + $0.key }, environment)
    }

    // MARK: Codex

    /// `-c mcp_servers.<key>.…` overrides. Codex speaks streamable HTTP and
    /// stdio (not SSE). Header values come from `env_http_headers` and local
    /// servers' variables through `env_vars`; tools are pre-approved, since
    /// `codex exec` can't ask.
    func codex() -> (arguments: [String], environment: [String: String]) {
        var arguments: [String] = []
        var environment: [String: String] = [:]
        for (index, resolved) in servers.enumerated() where resolved.server.transport != .sse {
            let prefix = "mcp_servers.\(resolved.key)."
            func set(_ key: String, _ toml: String) { arguments += ["-c", prefix + key + "=" + toml] }
            switch resolved.server.transport {
            case .http, .sse:
                set("url", Self.toml(resolved.server.url))
                if !resolved.headers.isEmpty {
                    var pairs: [String] = []
                    for (offset, header) in resolved.headers.enumerated() {
                        let name = Self.variable(index, "H", offset)
                        environment[name] = header.value
                        pairs.append(Self.toml(header.name) + "=" + Self.toml(name))
                    }
                    set("env_http_headers", "{" + pairs.joined(separator: ",") + "}")
                }
            case .stdio:
                set("command", Self.toml(resolved.server.command))
                set("args", "[" + resolved.server.arguments.map(Self.toml).joined(separator: ",") + "]")
                if !resolved.environment.isEmpty {
                    for variable in resolved.environment { environment[variable.name] = variable.value }
                    set("env_vars", "[" + resolved.environment.map { Self.toml($0.name) }.joined(separator: ",") + "]")
                }
            }
            set("default_tools_approval_mode", Self.toml("approve"))
        }
        return (arguments, environment)
    }

    /// A TOML basic string.
    static func toml(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { out += String(format: "\\u%04X", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    // MARK: Messages API

    /// The MCP connector's `mcp_servers` and matching `mcp_toolset` tools.
    /// Anthropic connects to remote servers only, with a bearer token as
    /// the one credential it forwards.
    func messagesAPI() -> (servers: [[String: Any]], toolsets: [[String: Any]]) {
        var definitions: [[String: Any]] = []
        var toolsets: [[String: Any]] = []
        for resolved in servers where resolved.server.isRemote {
            var definition: [String: Any] = ["type": "url", "url": resolved.server.url, "name": resolved.key]
            if let auth = resolved.headers.first(where: { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame })?.value {
                let token = auth.range(of: "Bearer ", options: [.anchored, .caseInsensitive]).map { String(auth[$0.upperBound...]) } ?? auth
                definition["authorization_token"] = token.trimmingCharacters(in: .whitespaces)
            }
            definitions.append(definition)
            toolsets.append(["type": "mcp_toolset", "mcp_server_name": resolved.key])
        }
        return (definitions, toolsets)
    }
}

/// The user's MCP servers, persisted in preferences (test runs keep their
/// own), with each one's last known connection state.
@MainActor @Observable
final class MCPStore {
    static let shared = MCPStore()
    private static let key = "mcpServers"

    enum Status: Equatable {
        case unknown
        case checking
        case connected(tools: [String])
        case needsSignIn
        case signingIn
        case failed(String)

        var summary: String {
            switch self {
            case .unknown: return ""
            case .checking: return "Checking…"
            case .connected(let tools): return tools.isEmpty ? "Connected" : "Connected · \(tools.count) tool\(tools.count == 1 ? "" : "s")"
            case .needsSignIn: return "Needs sign-in"
            case .signingIn: return "Waiting for sign-in in your browser…"
            case .failed(let message): return message
            }
        }
    }

    private(set) var servers: [MCPServer] = []
    var status: [UUID: Status] = [:]
    /// Servers with an OAuth sign-in saved (read once, not per render).
    private(set) var signedIn: Set<UUID> = []

    private init() {
        if let data = AppState.defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([MCPServer].self, from: data) {
            servers = saved
        }
        signedIn = Set(servers.filter { MCPKeychain.tokens($0.id) != nil }.map(\.id))
    }

    private func save() {
        AppState.defaults.set(try? JSONEncoder().encode(servers), forKey: Self.key)
    }

    func upsert(_ server: MCPServer, secrets: MCPSecrets) {
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            // A new address needs a new sign-in.
            if servers[index].url != server.url { setTokens(nil, for: server.id) }
            servers[index] = server
        } else {
            servers.append(server)
        }
        MCPKeychain.setSecrets(secrets, server.id)
        status[server.id] = .unknown
        save()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = servers.firstIndex(where: { $0.id == id }) else { return }
        servers[index].enabled = enabled
        save()
    }

    func remove(_ id: UUID) {
        servers.removeAll { $0.id == id }
        MCPKeychain.setSecrets(nil, id)
        setTokens(nil, for: id)
        status[id] = nil
        save()
    }

    func setTokens(_ tokens: MCPTokens?, for id: UUID) {
        MCPKeychain.setTokens(tokens, id)
        if tokens == nil { signedIn.remove(id) } else { signedIn.insert(id) }
    }

    func displayName(forKey key: String) -> String? {
        let names = MCPServer.configNames(servers)
        return servers.first { names[$0.id] == key }?.name
    }

    /// The enabled servers with their secrets, refreshing OAuth tokens that
    /// are about to expire.
    func launch() async -> MCPLaunch {
        let names = MCPServer.configNames(servers)
        var resolved: [MCPResolvedServer] = []
        for server in servers where server.enabled {
            guard let key = names[server.id] else { continue }
            resolved.append(await resolve(server, key: key))
        }
        return MCPLaunch(servers: resolved)
    }

    func resolve(_ server: MCPServer, key: String? = nil) async -> MCPResolvedServer {
        let secrets = MCPKeychain.secrets(server.id)
        var headers = server.headerNames.compactMap { name in secrets.headers[name].map { (name: name, value: $0) } }
        if server.isRemote, !headers.contains(where: { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }),
           let token = await accessToken(for: server) {
            headers.append((name: "Authorization", value: "Bearer " + token))
        }
        let environment = server.environmentNames.compactMap { name in secrets.environment[name].map { (name: name, value: $0) } }
        return MCPResolvedServer(server: server, key: key ?? MCPServer.configNames(servers)[server.id] ?? "server",
                                 headers: headers, environment: environment)
    }

    /// The saved OAuth access token, refreshed first when it's expiring.
    func accessToken(for server: MCPServer) async -> String? {
        guard var tokens = MCPKeychain.tokens(server.id) else { return nil }
        if tokens.isExpiring, tokens.refreshToken != nil {
            if let refreshed = try? await MCPOAuth.refresh(tokens) {
                tokens = refreshed
                setTokens(refreshed, for: server.id)
            } else if let expiresAt = tokens.expiresAt, expiresAt < Date() {
                status[server.id] = .needsSignIn
                return nil
            }
        }
        return tokens.accessToken
    }

    /// Checks whether the server answers, and lists its tools.
    func check(_ id: UUID) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        status[id] = .checking
        Task {
            let resolved = await resolve(server)
            let result = await MCPProbe.check(resolved)
            if status[id] == .checking { status[id] = result }
        }
    }

    func checkAll() { servers.filter(\.enabled).forEach { check($0.id) } }

    /// Runs the server's OAuth sign-in in the browser.
    func signIn(_ id: UUID) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        status[id] = .signingIn
        Task {
            do {
                let tokens = try await MCPOAuth.signIn(serverURL: server.url)
                setTokens(tokens, for: id)
                status[id] = .unknown
                check(id)
            } catch is CancellationError {
                status[id] = .unknown
            } catch {
                status[id] = .failed(error.localizedDescription)
            }
        }
    }

    func signOut(_ id: UUID) {
        setTokens(nil, for: id)
        status[id] = .unknown
    }

    /// What Claude Code reported connecting to at the start of a run.
    func record(cliStatus: [String: String]) {
        let names = MCPServer.configNames(servers)
        for server in servers {
            guard let key = names[server.id], let state = cliStatus[key] else { continue }
            switch state {
            case "needs-auth": status[server.id] = .needsSignIn
            case "failed": status[server.id] = .failed("Couldn’t connect in the last run")
            default: break
            }
        }
    }

    /// Scripting (test mode only): replaces the servers with those in a JSON
    /// file (`[{"name", "transport", "url"?, "command"?, "arguments"?}]`).
    func loadFixture(_ url: URL) {
        guard AppState.isTesting, let data = try? Data(contentsOf: url),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        servers = entries.compactMap { entry in
            guard let name = entry["name"] as? String,
                  let transport = (entry["transport"] as? String).flatMap(MCPServer.Transport.init(rawValue:)) else { return nil }
            return MCPServer(name: name, enabled: entry["enabled"] as? Bool ?? true, transport: transport,
                             url: entry["url"] as? String ?? "", command: entry["command"] as? String ?? "",
                             arguments: entry["arguments"] as? [String] ?? [])
        }
        save()
    }
}
