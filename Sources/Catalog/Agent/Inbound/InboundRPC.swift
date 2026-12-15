import Foundation

/// What the inbound server serves to one authenticated connection.
@MainActor protocol InboundToolHandler: AnyObject {
    var tools: [[String: Any]] { get }
    var instructions: String { get }
    func call(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool)
}

/// MCP over Streamable HTTP for the inbound server, dual-era (see
/// docs/mcp-server.md, "Protocol"):
///
/// - **Modern** (2026-07-28): stateless. Every request carries
///   `_meta["io.modelcontextprotocol/protocolVersion"]` and
///   `clientCapabilities`, mirrored in the `MCP-Protocol-Version`,
///   `Mcp-Method` and (for `tools/call`) `Mcp-Name` headers, which must match
///   the body (400, `-32020` HeaderMismatch); an unknown version is 400
///   `-32022` listing the supported ones; an unknown method is 404 `-32601`.
///   `server/discover` is served; results carry `resultType: "complete"`
///   and the server's info in `_meta`.
/// - **Legacy** (2025-11-25, 2025-06-18, 2025-03-26): an `initialize`
///   handshake negotiates the version; no session id is minted (optional in
///   those revisions), so nothing ties requests together and none expires.
///   `MCP-Protocol-Version`, when sent, must be one of them; absent, it's
///   taken as 2025-03-26 as the spec allows. Batches (2025-03-26) work.
///
/// Every response is one JSON object (no SSE: no tool here streams).
@MainActor enum InboundRPC {
    static let modernVersions = ["2026-07-28"]
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    static var allVersions: [String] { modernVersions + legacyVersions }
    static let serverName = "catalog"
    static let serverTitle = "Catalog"
    static let serverVersion = "1.0"

    static let metaVersion = "io.modelcontextprotocol/protocolVersion"
    static let metaCapabilities = "io.modelcontextprotocol/clientCapabilities"
    static let metaClientInfo = "io.modelcontextprotocol/clientInfo"

    struct Reply {
        var status: Int
        var body: Data?
        /// The protocol version the request used, and who sent it, for the UI.
        var version: String?
        var client: String?

        var http: HTTPResponse {
            guard let body else { return .empty(status) }
            return .json(body, status: status)
        }
    }

    /// Handles one POSTed body. `headers` are lowercased.
    static func handle(_ body: Data, headers: [String: String], tools: InboundToolHandler) async -> Reply {
        guard let json = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) else {
            return Reply(status: 400, body: encode(error(id: nil, code: -32700, message: "Parse error: the body isn't JSON")))
        }
        if let batch = json as? [Any] {
            // Only 2025-03-26 allowed batches; serve them with legacy rules.
            guard !batch.isEmpty else { return Reply(status: 400, body: encode(error(id: nil, code: -32600, message: "Invalid Request: empty batch"))) }
            var replies: [[String: Any]] = []
            var client: String?
            for message in batch {
                guard let object = message as? [String: Any] else {
                    replies.append(error(id: nil, code: -32600, message: "Invalid Request: expected a JSON-RPC 2.0 object"))
                    continue
                }
                let outcome = await legacy(object, headers: headers, tools: tools)
                if let reply = outcome.message { replies.append(reply) }
                client = client ?? outcome.client
            }
            return Reply(status: replies.isEmpty ? 202 : 200, body: replies.isEmpty ? nil : encode(replies), version: "2025-03-26", client: client)
        }
        guard let object = json as? [String: Any], object["jsonrpc"] as? String == "2.0" else {
            return Reply(status: 400, body: encode(error(id: nil, code: -32600, message: "Invalid Request: expected a JSON-RPC 2.0 object")))
        }
        let params = object["params"] as? [String: Any] ?? [:]
        let meta = params["_meta"] as? [String: Any] ?? [:]
        let method = object["method"] as? String
        let headerVersion = headers["mcp-protocol-version"]
        let isModern = meta[metaVersion] != nil || method == "server/discover"
            || (headerVersion.map { modernVersions.contains($0) } ?? false && method != "initialize")
        if isModern { return await modern(object, params: params, meta: meta, headers: headers, tools: tools) }

        if let headerVersion, !legacyVersions.contains(headerVersion), method != "initialize" {
            return Reply(status: 400, body: encode(error(id: object["id"], code: -32600,
                message: "Unsupported MCP-Protocol-Version \(headerVersion); this server speaks \(allVersions.joined(separator: ", "))")))
        }
        let outcome = await legacy(object, headers: headers, tools: tools)
        guard let message = outcome.message else { return Reply(status: 202, body: nil, version: outcome.version, client: outcome.client) }
        return Reply(status: 200, body: encode(message), version: outcome.version ?? headerVersion ?? "2025-03-26", client: outcome.client)
    }

    // MARK: Modern (2026-07-28)

    private static func modern(_ object: [String: Any], params: [String: Any], meta: [String: Any], headers: [String: String],
                               tools: InboundToolHandler) async -> Reply {
        let id = object["id"]
        guard let method = object["method"] as? String else {
            // Clients don't send responses in this revision.
            return Reply(status: 400, body: encode(error(id: id, code: -32600, message: "Invalid Request: no method")))
        }
        guard let version = meta[metaVersion] as? String else {
            return Reply(status: 400, body: encode(error(id: id, code: -32602,
                message: "Invalid params: _meta[\"\(metaVersion)\"] is required (supported: \(allVersions.joined(separator: ", ")))")))
        }
        guard modernVersions.contains(version) else {
            return Reply(status: 400, body: encode(error(id: id, code: -32022, message: "Unsupported protocol version",
                                                         data: ["supported": allVersions, "requested": version])))
        }
        // Headers mirror the body and must match it.
        guard let headerVersion = headers["mcp-protocol-version"] else {
            return mismatch(id, "the MCP-Protocol-Version header is missing")
        }
        guard headerVersion == version else {
            return mismatch(id, "MCP-Protocol-Version header value '\(headerVersion)' does not match body value '\(version)'")
        }
        guard let headerMethod = headers["mcp-method"] else { return mismatch(id, "the Mcp-Method header is missing") }
        guard headerMethod == method else {
            return mismatch(id, "Mcp-Method header value '\(headerMethod)' does not match body value '\(method)'")
        }
        if method == "tools/call" || method == "resources/read" || method == "prompts/get" {
            let bodyName = (params["name"] ?? params["uri"]) as? String
            guard let raw = headers["mcp-name"] else { return mismatch(id, "the Mcp-Name header is missing") }
            guard let headerName = decodeHeaderValue(raw) else { return mismatch(id, "the Mcp-Name header is malformed") }
            guard headerName == bodyName else {
                return mismatch(id, "Mcp-Name header value '\(headerName)' does not match body value '\(bodyName ?? "")'")
            }
        }
        guard meta[metaCapabilities] is [String: Any] else {
            return Reply(status: 400, body: encode(error(id: id, code: -32602,
                message: "Invalid params: _meta[\"\(metaCapabilities)\"] is required")))
        }
        let client = clientLabel(meta[metaClientInfo], version: version)
        // A notification: nothing defined for this transport; accept it.
        guard let id, !(id is NSNull) else { return Reply(status: 202, body: nil, version: version, client: client) }

        func complete(_ result: [String: Any]) -> Reply {
            var result = result
            result["resultType"] = "complete"
            result["_meta"] = ["io.modelcontextprotocol/serverInfo": ["name": serverName, "title": serverTitle, "version": serverVersion]]
            return Reply(status: 200, body: encode(Self.result(id: id, result)), version: version, client: client)
        }
        switch method {
        case "server/discover":
            return complete([
                "supportedVersions": allVersions,
                "capabilities": ["tools": [String: Any]()],
                "instructions": tools.instructions,
            ])
        case "ping":
            return complete([:])
        case "tools/list":
            return complete(["tools": tools.tools])
        case "tools/call":
            switch await callTool(params, tools: tools) {
            case .success(let result): return complete(result)
            case .failure(let failure): return Reply(status: 200, body: encode(error(id: id, code: -32602, message: failure.message)), version: version, client: client)
            }
        case "resources/list":
            return complete(["resources": [Any]()])
        case "prompts/list":
            return complete(["prompts": [Any]()])
        default:
            return Reply(status: 404, body: encode(error(id: id, code: -32601, message: "Method not found: \(method)")), version: version, client: client)
        }
    }

    private static func mismatch(_ id: Any?, _ message: String) -> Reply {
        Reply(status: 400, body: encode(error(id: id, code: -32020, message: "Header mismatch: " + message)))
    }

    /// `=?base64?…?=` values decoded; plain ASCII as is.
    static func decodeHeaderValue(_ value: String) -> String? {
        if value.hasPrefix("=?base64?"), value.hasSuffix("?="), value.count >= 11 {
            let inner = String(value.dropFirst(9).dropLast(2))
            guard let data = Data(base64Encoded: inner) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        return value
    }

    // MARK: Legacy (initialize-based)

    private static func legacy(_ object: [String: Any], headers: [String: String], tools: InboundToolHandler) async
        -> (message: [String: Any]?, version: String?, client: String?) {
        guard object["jsonrpc"] as? String == "2.0" else {
            return (error(id: nil, code: -32600, message: "Invalid Request: expected a JSON-RPC 2.0 object"), nil, nil)
        }
        let id = object["id"]
        guard let method = object["method"] as? String else {
            // A response to something never asked: nothing to say.
            return (id == nil ? error(id: nil, code: -32600, message: "Invalid Request: no method") : nil, nil, nil)
        }
        guard let id, !(id is NSNull) else { return (nil, nil, nil) }
        let params = object["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let version = requested.flatMap { legacyVersions.contains($0) ? $0 : nil } ?? legacyVersions[0]
            return (result(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": serverName, "title": serverTitle, "version": serverVersion],
                "instructions": tools.instructions,
            ]), version, clientLabel(params["clientInfo"], version: version))
        case "ping":
            return (result(id: id, [:]), nil, nil)
        case "tools/list":
            return (result(id: id, ["tools": tools.tools]), nil, nil)
        case "tools/call":
            switch await callTool(params, tools: tools) {
            case .success(let outcome): return (result(id: id, outcome), nil, nil)
            case .failure(let failure): return (error(id: id, code: -32602, message: failure.message), nil, nil)
            }
        case "resources/list":
            return (result(id: id, ["resources": [Any]()]), nil, nil)
        case "prompts/list":
            return (result(id: id, ["prompts": [Any]()]), nil, nil)
        default:
            return (error(id: id, code: -32601, message: "Method not found: \(method)"), nil, nil)
        }
    }

    // MARK: Shared

    private static func callTool(_ params: [String: Any], tools: InboundToolHandler) async -> Result<[String: Any], InboundRefusal> {
        guard let name = params["name"] as? String else {
            return .failure(InboundRefusal("Invalid params: tools/call needs a tool \"name\""))
        }
        guard tools.tools.contains(where: { $0["name"] as? String == name }) else {
            let names = tools.tools.compactMap { $0["name"] as? String }.joined(separator: ", ")
            return .failure(InboundRefusal("Unknown tool \"\(name)\"; tools: \(names)"))
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        let outcome = await tools.call(name, arguments: arguments)
        return .success(["content": outcome.content, "isError": outcome.isError])
    }

    static func clientLabel(_ info: Any?, version: String) -> String? {
        guard let info = info as? [String: Any], let name = info["name"] as? String else { return "MCP \(version)" }
        let shortVersion = (info["version"] as? String).map { " " + String($0.prefix(16)) } ?? ""
        return String((name.prefix(40) + shortVersion + " · MCP \(version)"))
    }

    static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: Any?, code: Int, message: String, data: [String: Any]? = nil) -> [String: Any] {
        var error: [String: Any] = ["code": code, "message": message]
        if let data { error["data"] = data }
        var object: [String: Any] = ["jsonrpc": "2.0", "error": error]
        if let id, !(id is NSNull) { object["id"] = id }
        return object
    }

    static func encode(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data()
    }
}
