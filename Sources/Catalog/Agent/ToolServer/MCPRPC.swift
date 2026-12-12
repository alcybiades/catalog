import Foundation

/// What an MCP endpoint serves: its tools and how to call them.
@MainActor protocol MCPToolProvider: AnyObject {
    /// MCP tool definitions: `name`, `description`, `inputSchema`.
    var mcpTools: [[String: Any]] { get }
    /// Short instructions returned from `initialize`.
    var mcpInstructions: String { get }
    /// The server's name and title in `initialize`.
    var mcpServerInfo: (name: String, title: String) { get }
    /// MCP `content` blocks and whether the call failed.
    func callTool(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool)
}

extension MCPToolProvider {
    var mcpServerInfo: (name: String, title: String) { ("catalog-editor", "Catalog video editor") }
}

/// MCP's JSON-RPC 2.0 methods over the streamable-HTTP transport, answered
/// with plain JSON (no SSE stream: every call returns one response).
@MainActor enum MCPRPC {
    /// Protocol versions this server speaks; a client asking for another gets the newest.
    static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// The HTTP response body for a POSTed message (or batch); nil when it
    /// held only notifications or responses, which get 202 Accepted.
    static func handle(_ body: Data, provider: MCPToolProvider) async -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) else {
            return encode(error(id: NSNull(), code: -32700, message: "Parse error: the body isn't JSON"))
        }
        if let batch = json as? [Any] {
            guard !batch.isEmpty else { return encode(error(id: NSNull(), code: -32600, message: "Invalid Request: empty batch")) }
            var replies: [[String: Any]] = []
            for message in batch {
                if let reply = await handle(message: message, provider: provider) { replies.append(reply) }
            }
            return replies.isEmpty ? nil : encode(replies)
        }
        return await handle(message: json, provider: provider).map(encode)
    }

    private static func handle(message: Any, provider: MCPToolProvider) async -> [String: Any]? {
        guard let object = message as? [String: Any], object["jsonrpc"] as? String == "2.0" else {
            return error(id: NSNull(), code: -32600, message: "Invalid Request: expected a JSON-RPC 2.0 object")
        }
        let id = object["id"]
        guard let method = object["method"] as? String else {
            // A response to something we never asked: nothing to say.
            return id == nil ? error(id: NSNull(), code: -32600, message: "Invalid Request: no method") : nil
        }
        // Notifications (no id) get no response.
        guard let id, !(id is NSNull) else { return nil }
        let params = object["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let version = requested.flatMap { protocolVersions.contains($0) ? $0 : nil } ?? protocolVersions[0]
            return result(id: id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": provider.mcpServerInfo.name, "title": provider.mcpServerInfo.title, "version": "1.0"],
                "instructions": provider.mcpInstructions,
            ])
        case "ping":
            return result(id: id, [:])
        case "tools/list":
            return result(id: id, ["tools": provider.mcpTools])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return error(id: id, code: -32602, message: "Invalid params: tools/call needs a tool \"name\"")
            }
            guard provider.mcpTools.contains(where: { $0["name"] as? String == name }) else {
                let names = provider.mcpTools.compactMap { $0["name"] as? String }.joined(separator: ", ")
                return error(id: id, code: -32602, message: "Unknown tool \"\(name)\"; tools: \(names)")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let outcome = await provider.callTool(name, arguments: arguments)
            return result(id: id, ["content": outcome.content, "isError": outcome.isError])
        case "resources/list":
            return result(id: id, ["resources": [Any]()])
        case "prompts/list":
            return result(id: id, ["prompts": [Any]()])
        default:
            return error(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    static func result(id: Any, _ result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func encode(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data()
    }
}
