import Foundation
import AppKit
import Network
import CryptoKit

/// MCP's OAuth sign-in for remote servers (as Krea uses): discover the
/// authorization server from the server's 401, register Catalog as a public
/// client, open the browser with PKCE, and catch the redirect on a loopback
/// port. The tokens are kept in the Keychain and sent to every provider as
/// a bearer header, so one sign-in covers Claude Code, Codex, and the API.
enum MCPOAuth {
    enum Failure: LocalizedError {
        case noAuthorization
        case noRegistration
        case denied(String)
        case timedOut
        case badResponse(String)

        var errorDescription: String? {
            switch self {
            case .noAuthorization: return "This server didn’t ask for sign-in. If it needs a token, add it as a header."
            case .noRegistration: return "This server doesn’t support automatic sign-in. Add an Authorization header with a token instead."
            case .denied(let reason): return "Sign-in was declined (\(reason))."
            case .timedOut: return "Sign-in timed out."
            case .badResponse(let detail): return "Sign-in failed: \(detail)"
            }
        }
    }

    struct Metadata {
        var authorizationEndpoint: URL
        var tokenEndpoint: URL
        var registrationEndpoint: URL?
        var resource: String?
        var scopes: [String]
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.httpAdditionalHeaders = ["User-Agent": "Catalog/1.0"]
        return URLSession(configuration: configuration)
    }()

    // MARK: Discovery

    /// The `resource_metadata` and `scope` parameters of a Bearer challenge.
    static func challenge(_ header: String) -> (resourceMetadata: URL?, scope: String?) {
        func parameter(_ name: String) -> String? {
            guard let range = header.range(of: name + #"=\"([^\"]*)\""#, options: .regularExpression) else { return nil }
            let match = header[range]
            guard let start = match.firstIndex(of: "\"") else { return nil }
            return String(match[match.index(after: start)..<match.index(before: match.endIndex)])
        }
        return (parameter("resource_metadata").flatMap(URL.init(string:)), parameter("scope"))
    }

    /// `https://host/.well-known/<suffix>` with the path appended, as RFC
    /// 8414 and RFC 9728 place metadata for URLs that have a path.
    static func wellKnown(_ suffix: String, for url: URL, keepingPath: Bool) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.path == "/" ? "" : components.path
        components.path = "/.well-known/" + suffix + (keepingPath ? path : "")
        components.query = nil
        return components.url
    }

    static func discover(serverURL: URL) async throws -> Metadata {
        // An unauthenticated request draws the challenge naming the metadata.
        var probe = URLRequest(url: serverURL)
        probe.httpMethod = "POST"
        probe.setValue("application/json", forHTTPHeaderField: "Content-Type")
        probe.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        probe.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"Catalog","version":"1.0"}}}"#.utf8)
        let (_, response) = try await session.data(for: probe)
        let http = response as? HTTPURLResponse
        guard http?.statusCode == 401 || http?.statusCode == 403 else { throw Failure.noAuthorization }
        let (metadataURL, challengeScope) = challenge(http?.value(forHTTPHeaderField: "WWW-Authenticate") ?? "")

        var resource: String?
        var issuers: [URL] = []
        var scopes: [String] = challengeScope.map { $0.split(separator: " ").map(String.init) } ?? []
        let candidates = [metadataURL, wellKnown("oauth-protected-resource", for: serverURL, keepingPath: true),
                          wellKnown("oauth-protected-resource", for: serverURL, keepingPath: false)].compactMap { $0 }
        for candidate in candidates {
            guard let json = try? await fetchJSON(candidate) else { continue }
            resource = json["resource"] as? String
            issuers = (json["authorization_servers"] as? [String] ?? []).compactMap(URL.init(string:))
            if scopes.isEmpty { scopes = json["scopes_supported"] as? [String] ?? [] }
            break
        }
        // Servers from before protected-resource metadata host it themselves.
        if issuers.isEmpty, var origin = URLComponents(url: serverURL, resolvingAgainstBaseURL: false) {
            origin.path = ""
            origin.query = nil
            if let url = origin.url { issuers = [url] }
        }
        for issuer in issuers {
            let options = [wellKnown("oauth-authorization-server", for: issuer, keepingPath: true),
                           wellKnown("openid-configuration", for: issuer, keepingPath: true),
                           wellKnown("oauth-authorization-server", for: issuer, keepingPath: false)].compactMap { $0 }
            for option in options {
                guard let json = try? await fetchJSON(option),
                      let authorize = (json["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
                      let token = (json["token_endpoint"] as? String).flatMap(URL.init(string:)) else { continue }
                return Metadata(authorizationEndpoint: authorize, tokenEndpoint: token,
                                registrationEndpoint: (json["registration_endpoint"] as? String).flatMap(URL.init(string:)),
                                resource: resource ?? serverURL.absoluteString, scopes: scopes)
            }
        }
        throw Failure.badResponse("couldn’t find the server’s sign-in details")
    }

    private static func fetchJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.badResponse(url.host() ?? "") }
        return json
    }

    // MARK: Sign-in

    static func signIn(serverURL string: String) async throws -> MCPTokens {
        guard let serverURL = URL(string: string) else { throw Failure.badResponse("invalid URL") }
        let metadata = try await discover(serverURL: serverURL)
        guard let registration = metadata.registrationEndpoint else { throw Failure.noRegistration }

        let receiver = try LoopbackReceiver()
        defer { receiver.cancel() }
        let port = try await receiver.start()
        let redirect = "http://127.0.0.1:\(port)/callback"
        let clientID = try await register(at: registration, redirect: redirect)

        let verifier = randomString(32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomString(16)
        var components = URLComponents(url: metadata.authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var query = components.queryItems ?? []
        query += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        if !metadata.scopes.isEmpty { query.append(URLQueryItem(name: "scope", value: metadata.scopes.joined(separator: " "))) }
        if let resource = metadata.resource { query.append(URLQueryItem(name: "resource", value: resource)) }
        components.queryItems = query
        guard let authorizeURL = components.url else { throw Failure.badResponse("invalid authorization URL") }
        await MainActor.run { _ = NSWorkspace.shared.open(authorizeURL) }

        let callback = try await receiver.callback(timeout: 300)
        if let error = callback["error"] { throw Failure.denied(callback["error_description"] ?? error) }
        guard callback["state"] == state, let code = callback["code"] else { throw Failure.badResponse("the browser returned an unexpected response") }

        var form = ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
                    "client_id": clientID, "code_verifier": verifier]
        if let resource = metadata.resource { form["resource"] = resource }
        let json = try await post(form, to: metadata.tokenEndpoint)
        return try tokens(from: json, clientID: clientID, tokenEndpoint: metadata.tokenEndpoint,
                          resource: metadata.resource, redirect: redirect, previousRefresh: nil)
    }

    static func refresh(_ old: MCPTokens) async throws -> MCPTokens {
        guard let refresh = old.refreshToken, let endpoint = URL(string: old.tokenEndpoint) else { throw Failure.badResponse("no refresh token") }
        var form = ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": old.clientID]
        if let resource = old.resource { form["resource"] = resource }
        let json = try await post(form, to: endpoint)
        return try tokens(from: json, clientID: old.clientID, tokenEndpoint: endpoint, resource: old.resource,
                          redirect: old.redirectURI, previousRefresh: refresh)
    }

    /// Dynamic client registration (RFC 7591) as a public client.
    private static func register(at endpoint: URL, redirect: String) async throws -> String {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Catalog", "redirect_uris": [redirect],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
            "token_endpoint_auth_method": "none",
        ])
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let clientID = json["client_id"] as? String else { throw Failure.badResponse("client registration was refused") }
        return clientID
    }

    private static func post(_ form: [String: String], to endpoint: URL) async throws -> [String: Any] {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = Data(form.sorted { $0.key < $1.key }.map {
            "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }.joined(separator: "&").utf8)
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure.badResponse(json["error_description"] as? String ?? json["error"] as? String ?? "the token request was refused")
        }
        return json
    }

    private static func tokens(from json: [String: Any], clientID: String, tokenEndpoint: URL, resource: String?,
                               redirect: String?, previousRefresh: String?) throws -> MCPTokens {
        guard let access = json["access_token"] as? String else { throw Failure.badResponse("no access token") }
        let lifetime = (json["expires_in"] as? Double) ?? (json["expires_in"] as? String).flatMap(Double.init)
        return MCPTokens(accessToken: access, refreshToken: json["refresh_token"] as? String ?? previousRefresh,
                         expiresAt: lifetime.map { Date().addingTimeInterval($0) }, clientID: clientID,
                         tokenEndpoint: tokenEndpoint.absoluteString, resource: resource, redirectURI: redirect)
    }

    static func randomString(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return data.base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Listens on 127.0.0.1 for the browser's one redirect after sign-in.
final class LoopbackReceiver: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "catalog.oauth-loopback")
    private var result: CheckedContinuation<[String: String], Error>?
    private var pending: Result<[String: String], Error>?
    private var started: CheckedContinuation<UInt16, Error>?

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    /// Starts listening and returns the port.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            started = continuation
            // Runs on `queue`, one state at a time.
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, let started = self.started else { return }
                switch state {
                case .ready:
                    self.started = nil
                    started.resume(returning: self.listener.port?.rawValue ?? 0)
                case .failed(let error):
                    self.started = nil
                    started.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }

    func callback(timeout: TimeInterval) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    if let pending { continuation.resume(with: pending); self.pending = nil; return }
                    result = continuation
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(.failure(MCPOAuth.Failure.timedOut)) }
                }
            }
        } onCancel: { [weak self] in
            self?.queue.async { self?.finish(.failure(CancellationError())) }
        }
    }

    func cancel() { listener.cancel() }

    private func finish(_ outcome: Result<[String: String], Error>) {
        if let result { result.resume(with: outcome); self.result = nil } else if pending == nil { pending = outcome }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else { return }
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            guard target.hasPrefix("/callback"), let components = URLComponents(string: "http://127.0.0.1" + target) else {
                connection.send(content: Self.response(404, "Not found"), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            var parameters: [String: String] = [:]
            for item in components.queryItems ?? [] { parameters[item.name] = item.value ?? "" }
            let ok = parameters["code"] != nil
            let page = ok ? "Signed in. You can close this tab and return to Catalog." : "Sign-in didn’t finish. You can close this tab and try again in Catalog."
            connection.send(content: Self.response(200, page), completion: .contentProcessed { _ in connection.cancel() })
            self.finish(.success(parameters))
        }
    }

    private static func response(_ status: Int, _ message: String) -> Data {
        let body = """
        <!doctype html><meta charset="utf-8"><title>Catalog</title>
        <body style="font: 15px -apple-system, sans-serif; display: grid; place-items: center; height: 90vh; color: #333">
        <p>\(message)</p></body>
        """
        let bytes = Data(body.utf8)
        return Data("HTTP/1.1 \(status) \(status == 200 ? "OK" : "Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n".utf8) + bytes
    }
}

// MARK: - Status check

/// Connects the way an agent would (initialize, then tools/list) to show
/// whether a server works and what it offers.
enum MCPProbe {
    static func check(_ resolved: MCPResolvedServer) async -> MCPStore.Status {
        switch resolved.server.transport {
        case .http: return await checkHTTP(resolved)
        case .sse: return await checkSSE(resolved)
        case .stdio: return await checkStdio(resolved)
        }
    }

    private static let initialize: [String: Any] = [
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": ["protocolVersion": "2025-06-18", "capabilities": [String: Any](), "clientInfo": ["name": "Catalog", "version": "1.0"]],
    ]
    private static let initialized: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized"]
    private static let listTools: [String: Any] = ["jsonrpc": "2.0", "id": 2, "method": "tools/list"]

    static func toolNames(_ message: [String: Any]) -> [String] {
        ((message["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    /// A JSON-RPC reply from a plain JSON body or an SSE stream's `data:` lines.
    static func message(in data: Data, id: Int) -> [String: Any]? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return json }
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("data:") {
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any], json["id"] as? Int == id {
                return json
            }
        }
        return nil
    }

    private static func checkHTTP(_ resolved: MCPResolvedServer) async -> MCPStore.Status {
        guard let url = URL(string: resolved.server.url), url.scheme?.hasPrefix("http") == true else { return .failed("Invalid URL") }
        var sessionID: String?
        func send(_ body: [String: Any]) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
            for header in resolved.headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http)
        }
        do {
            let (data, response) = try await send(initialize)
            if response.statusCode == 401 || response.statusCode == 403 { return .needsSignIn }
            guard (200..<300).contains(response.statusCode), message(in: data, id: 1)?["result"] != nil else {
                return .failed("The server answered \(response.statusCode)")
            }
            sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id")
            _ = try? await send(initialized)
            let (toolData, _) = try await send(listTools)
            return .connected(tools: message(in: toolData, id: 2).map(toolNames) ?? [])
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// The older transport: a GET stream names an endpoint to POST to, and
    /// replies arrive on the stream.
    private static func checkSSE(_ resolved: MCPResolvedServer) async -> MCPStore.Status {
        guard let url = URL(string: resolved.server.url) else { return .failed("Invalid URL") }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        for header in resolved.headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
        let streamRequest = request
        do {
            return try await withTimeout(20) {
                let request = streamRequest
                let (bytes, response) = try await URLSession.shared.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 || status == 403 { return .needsSignIn }
                guard status == 200 else { return .failed("The server answered \(status)") }
                var event = ""
                var endpoint: URL?
                for try await line in bytes.lines {
                    if line.hasPrefix("event:") { event = line.dropFirst(6).trimmingCharacters(in: .whitespaces); continue }
                    guard line.hasPrefix("data:") else { continue }
                    let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if event == "endpoint", endpoint == nil {
                        endpoint = URL(string: payload, relativeTo: url)?.absoluteURL
                        for body in [initialize, initialized] { try await post(body, to: endpoint!, headers: resolved.headers) }
                    } else if let json = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] {
                        if json["id"] as? Int == 1, let endpoint {
                            try await post(listTools, to: endpoint, headers: resolved.headers)
                        } else if json["id"] as? Int == 2 {
                            return .connected(tools: toolNames(json))
                        }
                    }
                }
                return .failed("The server closed the connection")
            }
        } catch {
            return .failed(error is TimeoutError ? "No answer from the server" : error.localizedDescription)
        }
    }

    private static func post(_ body: [String: Any], to url: URL, headers: [(name: String, value: String)]) async throws {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for header in headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        _ = try await URLSession.shared.data(for: request)
    }

    private static func checkStdio(_ resolved: MCPResolvedServer) async -> MCPStore.Status {
        let command = resolved.server.command
        let executable = command.contains("/") ? URL(fileURLWithPath: (command as NSString).expandingTildeInPath)
            : ShellEnvironment.executable(command)
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            return .failed("Couldn’t find “\(command)”")
        }
        return await Task.detached(priority: .utility) { () -> MCPStore.Status in
            let process = Process()
            process.executableURL = executable
            process.arguments = resolved.server.arguments
            var environment = ShellEnvironment.environment
            for variable in resolved.environment { environment[variable.name] = variable.value }
            process.environment = environment
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return .failed(error.localizedDescription) }
            defer { if process.isRunning { process.terminate() } }
            func write(_ body: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
                try? input.fileHandleForWriting.write(contentsOf: data + Data("\n".utf8))
            }
            var buffer = Data()
            let deadline = Date().addingTimeInterval(20)
            func read(id: Int) -> [String: Any]? {
                let handle = output.fileHandleForReading
                while Date() < deadline {
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<newline]
                        buffer.removeSubrange(buffer.startIndex...newline)
                        if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any], json["id"] as? Int == id { return json }
                    }
                    let chunk = handle.availableData
                    if chunk.isEmpty { return nil }
                    buffer.append(chunk)
                }
                return nil
            }
            // `availableData` blocks; a watchdog ends a server that never answers.
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if process.isRunning { process.terminate() } }
            write(initialize)
            guard read(id: 1)?["result"] != nil else { return .failed("The command didn’t answer as an MCP server") }
            write(initialized)
            write(listTools)
            return .connected(tools: read(id: 2).map(toolNames) ?? [])
        }.value
    }

    struct TimeoutError: Error {}

    private static func withTimeout<T: Sendable>(_ seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw TimeoutError() }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }
}
