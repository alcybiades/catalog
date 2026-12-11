import AppKit
import AVFoundation
import Darwin

/// The assistant's editor tools: the command schema against the real
/// decoder, the JSON-RPC layer, the HTTP server's checks, each tool against
/// a headless session with fixture media, and which runs get the tools.
@MainActor
func runAgentToolTests(_ fixtures: [String: Fixture], library: MediaLibrary, directory: URL) async {
    print("— Agent tools")
    runSchemaTests()
    await runRPCTests()
    await runServerTests()
    await runToolTests(fixtures, library: library, directory: directory)
    await runInjectionTests(directory: directory)
}

// MARK: Schema ↔ decoder

@MainActor
private func runSchemaTests() {
    let table = EditCommandSchema.ops
    check("schema: one entry per EditCommand op", Set(table.map(\.name)) == Set(EditCommand.allOps) && table.count == EditCommand.allOps.count,
          "table \(table.map(\.name).sorted()) vs \(EditCommand.allOps.sorted())")
    var problems: [String] = []
    for op in table {
        var minimal: [String: Any] = ["op": op.name]
        for field in op.fields where field.required { minimal[field.name] = EditCommandSchema.sample(field.kind) }
        var full = minimal
        for field in op.fields { full[field.name] = EditCommandSchema.sample(field.kind) }
        func decode(_ object: [String: Any]) -> EditCommand? {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            return try? JSONDecoder().decode(EditCommand.self, from: data)
        }
        guard let fromMinimal = decode(minimal), fromMinimal.op == op.name else { problems.append("\(op.name): required keys alone don't decode"); continue }
        for field in op.fields where field.required {
            var missing = minimal
            missing[field.name] = nil
            if decode(missing) != nil { problems.append("\(op.name).\(field.name) is marked required but decodes without it") }
        }
        guard let decoded = decode(full), let data = try? JSONEncoder().encode(decoded),
              let encoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            problems.append("\(op.name): every key together doesn't decode"); continue
        }
        // Every key in the table reaches the command (it comes back out)…
        for field in op.fields {
            guard let value = encoded[field.name] else { problems.append("\(op.name).\(field.name) is ignored by the decoder"); continue }
            if !(value as AnyObject).isEqual(full[field.name]!) { problems.append("\(op.name).\(field.name) round-trips as \(value), not \(full[field.name]!)") }
        }
        // …and the table names every key the command has.
        let named = Set(op.fields.map(\.name) + ["op"])
        for key in encoded.keys where !named.contains(key) { problems.append("\(op.name) has key \(key) missing from the table") }
        // The wrapper the tool uses agrees, and explains what's missing.
        if (try? EditCommandSchema.decode(full)) == nil { problems.append("\(op.name): the tool's decoder refuses a valid command") }
        if let required = op.fields.first(where: \.required) {
            var missing = minimal
            missing[required.name] = nil
            do { _ = try EditCommandSchema.decode(missing); problems.append("\(op.name): tool decoder accepts a missing \(required.name)") } catch let error as EditError {
                if !error.message.contains("\"\(required.name)\"") { problems.append("\(op.name): missing-key error doesn't name it: \(error.message)") }
            } catch { problems.append("\(op.name): unexpected \(error)") }
        }
    }
    check("schema: every key decodes, round-trips and is required exactly when the decoder needs it", problems.isEmpty, problems.joined(separator: "; "))
    let schema = EditCommandSchema.commandSchema
    let branches = schema["anyOf"] as? [[String: Any]] ?? []
    check("schema: one JSON Schema branch per op, each pinning its op", branches.count == table.count
          && zip(branches, table).allSatisfy { (($0.0["properties"] as? [String: Any])?["op"] as? [String: Any])?["enum"] as? [String] == [$0.1.name] })
    check("schema: tool definitions are valid JSON", EditorAgentTools.mcpTools.allSatisfy(JSONSerialization.isValidJSONObject)
          && EditorAgentTools.mcpTools.map { $0["name"] as? String ?? "" } == EditorAgentTools.names)
    do { _ = try EditCommandSchema.decode(["op": "insertClip", "mediaID": "m", "track": "V1", "at": "soon"]); check("schema: wrong types are refused", false) } catch {
        check("schema: a wrong type names the key and what it should be", (error as? EditError)?.message.contains("\"at\" should be a whole number") == true, "\(error)")
    }
    do { _ = try EditCommandSchema.decode(["op": "splitClips", "atFrame": 3, "frame": 3]); check("schema: unknown keys are refused", false) } catch {
        check("schema: unknown keys are refused with the valid ones", (error as? EditError)?.message.contains("no key \"frame\"") == true, "\(error)")
    }
}

// MARK: JSON-RPC

@MainActor private final class FakeProvider: MCPToolProvider {
    var calls: [(String, [String: Any])] = []
    var mcpTools: [[String: Any]] { [["name": "echo", "description": "Echo", "inputSchema": ["type": "object"]]] }
    var mcpInstructions: String { "Fake." }
    func callTool(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool) {
        calls.append((name, arguments))
        return ([["type": "text", "text": "echo \(arguments["text"] as? String ?? "")"]], false)
    }
}

@MainActor
private func rpc(_ object: Any, _ provider: MCPToolProvider) async -> Any? {
    let body = (object as? String).map { Data($0.utf8) } ?? (try! JSONSerialization.data(withJSONObject: object))
    guard let reply = await MCPRPC.handle(body, provider: provider) else { return nil }
    return try? JSONSerialization.jsonObject(with: reply)
}

@MainActor
private func runRPCTests() async {
    let provider = FakeProvider()
    let initialize = await rpc(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                "params": ["protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]]], provider) as? [String: Any]
    let result = initialize?["result"] as? [String: Any]
    check("rpc: initialize answers with the client's version and the tools capability",
          initialize?["id"] as? Int == 1 && result?["protocolVersion"] as? String == "2025-03-26"
          && (result?["capabilities"] as? [String: Any])?["tools"] != nil && (result?["serverInfo"] as? [String: Any])?["name"] as? String == "catalog-editor")
    let unknownVersion = await rpc(["jsonrpc": "2.0", "id": 2, "method": "initialize", "params": ["protocolVersion": "1999-01-01"]], provider) as? [String: Any]
    check("rpc: an unknown version gets the newest", (unknownVersion?["result"] as? [String: Any])?["protocolVersion"] as? String == MCPRPC.protocolVersions[0])
    check("rpc: notifications get no response", await rpc(["jsonrpc": "2.0", "method": "notifications/initialized"], provider) == nil)
    let list = await rpc(["jsonrpc": "2.0", "id": "a", "method": "tools/list"], provider) as? [String: Any]
    check("rpc: tools/list", ((list?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.first?["name"] as? String == "echo" && list?["id"] as? String == "a")
    let call = await rpc(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "echo", "arguments": ["text": "hi"]]], provider) as? [String: Any]
    let content = ((call?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first
    check("rpc: tools/call runs the tool with its arguments", content?["text"] as? String == "echo hi" && provider.calls.count == 1
          && (call?["result"] as? [String: Any])?["isError"] as? Bool == false)
    let unknownTool = await rpc(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "nope"]], provider) as? [String: Any]
    check("rpc: an unknown tool is an invalid-params error", (unknownTool?["error"] as? [String: Any])?["code"] as? Int == -32602)
    let unknownMethod = await rpc(["jsonrpc": "2.0", "id": 5, "method": "sampling/createMessage"], provider) as? [String: Any]
    check("rpc: an unknown method is method-not-found", (unknownMethod?["error"] as? [String: Any])?["code"] as? Int == -32601)
    let parse = await rpc("{not json", provider) as? [String: Any]
    check("rpc: a bad body is a parse error", (parse?["error"] as? [String: Any])?["code"] as? Int == -32700)
    let invalid = await rpc(["id": 6, "method": "ping"], provider) as? [String: Any]
    check("rpc: a message without jsonrpc 2.0 is invalid", (invalid?["error"] as? [String: Any])?["code"] as? Int == -32600)
    let batch = await rpc([["jsonrpc": "2.0", "id": 7, "method": "ping"], ["jsonrpc": "2.0", "method": "notifications/initialized"]], provider) as? [[String: Any]]
    check("rpc: a batch answers each request, not notifications", batch?.count == 1 && batch?.first?["id"] as? Int == 7)
}

// MARK: The HTTP server

/// Sends raw bytes to 127.0.0.1:port and reads until the server closes.
private func rawHTTP(port: UInt16, _ request: String, host: String = "127.0.0.1") async -> String {
    await Task.detached {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "" }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &address.sin_addr)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return "CONNECT FAILED" }
        let bytes = Array(request.utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, bytes.count) }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        return String(decoding: response, as: UTF8.self)
    }.value
}

/// A non-loopback IPv4 address of this Mac, if it has one.
private func externalIPv4() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
        guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        let text = String(cString: host)
        if !text.hasPrefix("127.") { return text }
    }
    return nil
}

@MainActor
private func runServerTests() async {
    let server = LoopbackHTTPServer { request in
        .json(Data("{\"method\":\"\(request.method)\",\"path\":\"\(request.path)\",\"bytes\":\(request.body.count)}".utf8))
    }
    guard let port = try? await server.start(), port > 0 else { check("server: starts on an ephemeral port", false); return }
    defer { server.stop() }
    check("server: starts on an ephemeral port", true)
    check("server: tokens are long and random", server.token.count == 64 && server.token != LoopbackHTTPServer.makeToken())
    func request(_ headers: [String], body: String = "{}", method: String = "POST") -> String {
        var lines = ["\(method) /mcp/x HTTP/1.1"] + headers + ["Content-Length: \(body.utf8.count)", "Connection: close", "", body]
        if body.isEmpty { lines[lines.count - 1] = "" }
        return lines.joined(separator: "\r\n")
    }
    let host = "Host: 127.0.0.1:\(port)", auth = "Authorization: Bearer \(server.token)"
    let ok = await rawHTTP(port: port, request([host, auth]))
    check("server: an authorized loopback request reaches the handler", ok.hasPrefix("HTTP/1.1 200") && ok.contains("\"path\":\"/mcp/x\""), ok)
    let localhost = await rawHTTP(port: port, request(["Host: localhost:\(port)", auth]))
    check("server: Host localhost is accepted too", localhost.hasPrefix("HTTP/1.1 200"), localhost)
    let none = await rawHTTP(port: port, request([host]))
    check("server: no token is 401", none.hasPrefix("HTTP/1.1 401") && !none.contains("\"path\""), none)
    let wrong = await rawHTTP(port: port, request([host, "Authorization: Bearer \(String(server.token.reversed()))"]))
    check("server: a wrong token is 401", wrong.hasPrefix("HTTP/1.1 401"), wrong)
    let basic = await rawHTTP(port: port, request([host, "Authorization: Basic \(server.token)"]))
    check("server: a non-bearer scheme is 401", basic.hasPrefix("HTTP/1.1 401"), basic)
    let rebinding = await rawHTTP(port: port, request(["Host: evil.example:\(port)", auth]))
    check("server: a foreign Host (DNS rebinding) is 403", rebinding.hasPrefix("HTTP/1.1 403"), rebinding)
    let otherPort = await rawHTTP(port: port, request(["Host: 127.0.0.1:1", auth]))
    check("server: a Host with another port is 403", otherPort.hasPrefix("HTTP/1.1 403"), otherPort)
    let origin = await rawHTTP(port: port, request([host, auth, "Origin: https://evil.example"]))
    check("server: a foreign Origin is 403 even with the token", origin.hasPrefix("HTTP/1.1 403"), origin)
    let sameOrigin = await rawHTTP(port: port, request([host, auth, "Origin: http://127.0.0.1:\(port)"]))
    check("server: the loopback Origin is accepted", sameOrigin.hasPrefix("HTTP/1.1 200"), sameOrigin)
    let chunked = await rawHTTP(port: port, "POST /mcp/x HTTP/1.1\r\n\(host)\r\n\(auth)\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\nabcd\r\n3\r\nefg\r\n0\r\n\r\n")
    check("server: chunked bodies are read", chunked.contains("\"bytes\":7"), chunked)
    let huge = await rawHTTP(port: port, "POST /mcp/x HTTP/1.1\r\n\(host)\r\n\(auth)\r\nContent-Length: \(LoopbackHTTPServer.maxBodyBytes + 1)\r\n\r\n")
    check("server: oversized bodies are refused", huge.hasPrefix("HTTP/1.1 413"), huge)
    let pipelined = await rawHTTP(port: port, request([host, auth]).replacingOccurrences(of: "Connection: close", with: "Connection: keep-alive")
                                  + request([host, auth], method: "PUT"))
    check("server: a kept-alive connection serves the next request", pipelined.components(separatedBy: "HTTP/1.1 200").count == 3
          && pipelined.contains("\"method\":\"PUT\""), pipelined)
    if let external = externalIPv4() {
        let outside = await rawHTTP(port: port, request(["Host: \(external):\(port)", auth]), host: external)
        check("server: listens on loopback only (\(external) can't connect)", outside == "CONNECT FAILED" || outside.isEmpty, outside)
    }

    // The hub routes /mcp/<window id> to that window, POST only.
    let hub = EditorAgentHub(token: "test-token")
    let session = EditorSession(project: testProject())
    let target = hub.register(session)
    func hubRequest(_ path: String, method: String = "POST", body: Any? = nil) async -> HTTPResponse {
        let data = body.map { try! JSONSerialization.data(withJSONObject: $0) } ?? Data()
        return await hub.handle(HTTPRequest(method: method, path: path, headers: ["content-type": "application/json"], body: data))
    }
    let listed = await hubRequest("/mcp/\(target.id)", body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
    let tools = ((try? JSONSerialization.jsonObject(with: listed.body) as? [String: Any])?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
    check("hub: tools/list over a window's path lists the six editor tools", listed.status == 200 && tools?.compactMap { $0["name"] as? String } == EditorAgentTools.names)
    check("hub: an unknown window is 404", await hubRequest("/mcp/nobody", body: [:]).status == 404)
    check("hub: GET (a server stream) is 405", await hubRequest("/mcp/\(target.id)", method: "GET").status == 405)
    check("hub: a notification is 202 with no body", await hubRequest("/mcp/\(target.id)", body: ["jsonrpc": "2.0", "method": "notifications/initialized"]).status == 202)
    session.close()
}

// MARK: The tools

@MainActor
private func call(_ name: String, _ input: [String: Any], _ target: EditorToolTarget) async -> (json: [String: Any], result: EditorToolResult) {
    let result = await EditorAgentTools.call(name, input, target: target)
    let json = (try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any]) ?? [:]
    return (json, result)
}

@MainActor
private func image(_ result: EditorToolResult) -> CGImage? {
    guard let data = result.images.first, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

@MainActor
private func runToolTests(_ fixtures: [String: Fixture], library: MediaLibrary, directory: URL) async {
    do {
        let red = try await ref(fixtures["red"]!), green = try await ref(fixtures["green"]!)
        let session = EditorSession(project: testProject(media: [red, green]), library: library)
        defer { session.close() }
        let target = EditorToolTarget(session: session, workspace: fixtures["red"]!.url.deletingLastPathComponent())

        // editor_get
        let got = await call("editor_get", [:], target)
        let tracks = got.json["tracks"] as? [[String: Any]] ?? []
        check("editor_get: settings, tracks and the pool", (got.json["project"] as? [String: Any])?["fps"] as? String == "30"
              && tracks.map { $0["id"] as? String ?? "" } == ["V1", "V2", "A1", "A2"] && (got.json["media"] as? [Any])?.count == 2, got.result.text)

        // editor_apply: a whole edit as one undo step, naming new clips with labels.
        let undoDepth = session.undoStack.count
        let edit: [[String: Any]] = [
            ["op": "insertClip", "mediaID": "red", "track": "V1", "at": 0, "duration": 75, "as": "a"],
            ["op": "insertClip", "mediaID": "green", "track": "V1", "at": 75, "sourceIn": 0.5, "duration": 60, "as": "b"],
            ["op": "addTransition", "track": "V1", "leftClip": "$a", "rightClip": "$b", "duration": 20],
            ["op": "setClip", "id": "$b", "crop": ["left": 0.1, "right": 0.1]],
            ["op": "setClip", "id": "$b", "fadeOut": 10],
            ["op": "setClip", "id": "$b.audio", "fadeOut": 10],
        ]
        let applied = await call("editor_apply", ["commands": edit, "actionName": "Build the cut"], target)
        let labels = applied.json["labels"] as? [String: String] ?? [:]
        let a = labels["a"] ?? "", b = labels["b"] ?? ""
        check("editor_apply: applies the list as one named undo step", !applied.result.isError && session.undoStack.count == undoDepth + 1
              && session.undoActionName == "Build the cut", applied.result.text)
        check("editor_apply: labels resolve to the new clips", session.project.clip(a)?.mediaID == "red" && session.project.clip(b)?.start == 75
              && session.project.clip(labels["b.audio"] ?? "")?.fadeOut == 10 && session.project.track("A1")?.clips.count == 2)
        check("editor_apply: reports what it created with the resulting clips",
              ((applied.json["created"] as? [String: Any])?["clips"] as? [String])?.count == 4
              && ((applied.json["created"] as? [String: Any])?["transitions"] as? [String])?.count == 2
              && (applied.json["clips"] as? [[String: Any]])?.contains { $0["id"] as? String == b && $0["fadeOut"] as? Int == 10 } == true
              && applied.json["duration"] as? Int == 135, applied.result.text)
        check("editor_apply: the dissolve got its full length, and crossfades the linked audio",
              session.project.track("V1")?.transitions.first?.duration == 20 && session.project.track("A1")?.transitions.count == 1)
        let afterEdit = session.project

        // All or nothing.
        let failing: [[String: Any]] = [
            ["op": "setClip", "id": a, "opacity": 0.5],
            ["op": "moveClips", "ids": [b], "deltaFrames": 10],
            ["op": "trimClip", "id": "no-such-clip", "edge": "tail", "toFrame": 50],
        ]
        let failed = await call("editor_apply", ["commands": failing], target)
        check("editor_apply: a failing command applies nothing and names its index and reason",
              failed.result.isError && failed.result.text.contains("command 2 (trimClip) failed: no clip with id no-such-clip")
              && failed.result.text.contains("Nothing was applied") && session.project == afterEdit && session.undoStack.count == undoDepth + 1, failed.result.text)
        let missing = await call("editor_apply", ["commands": [["op": "insertClip", "mediaID": "red", "track": "V2"]]], target)
        check("editor_apply: a missing key is explained", missing.result.isError && missing.result.text.contains("missing \"at\""), missing.result.text)
        let badReference = await call("editor_apply", ["commands": [["op": "setClip", "id": "$nope", "opacity": 0.5]]], target)
        check("editor_apply: an unknown $label is explained", badReference.result.isError && badReference.result.text.contains("unknown reference \"$nope\""))
        let noHandles = await call("editor_apply", ["commands": [
            ["op": "insertClip", "mediaID": "red", "track": "V2", "at": 200, "as": "x"],
            ["op": "insertClip", "mediaID": "green", "track": "V2", "at": 290, "as": "y"],
            ["op": "addTransition", "track": "V2", "leftClip": "$x", "rightClip": "$y", "duration": 30],
        ]], target)
        check("editor_apply: a dissolve without handles is refused with what to do", noHandles.result.isError
              && noHandles.result.text.contains("command 2 (addTransition)") && noHandles.result.text.contains("trim") && session.project == afterEdit, noHandles.result.text)

        // Dry runs change nothing.
        let dry = await call("editor_apply", ["commands": [["op": "deleteClips", "ids": [a], "ripple": true]], "dryRun": true], target)
        check("editor_apply: dryRun reports without applying", !dry.result.isError && dry.json["dryRun"] as? Bool == true
              && ((dry.json["removed"] as? [String: Any])?["clips"] as? [String])?.contains(a) == true && session.project == afterEdit, dry.result.text)

        // editor_view: the burned-in frame number and colours the edit implies.
        let redFrame = await call("editor_view", ["frame": 10, "width": 640], target)
        let redImage = image(redFrame.result)
        check("editor_view: renders the frame as a JPEG", redImage?.width == 640 && redFrame.json["frame"] as? Int == 10, redFrame.result.text)
        check("editor_view: shows source frame 10 of the first clip", redImage.flatMap { FixtureMedia.frameNumber(in: $0) } == 10)
        // b runs [75,135) from source frame 15; at 100 it shows its frame 40, cropped 10% each side.
        let greenFrame = await call("editor_view", ["frame": "00:00:03:10"], target)
        if let picture = image(greenFrame.result) {
            let pixels = Pixels(picture)
            let middle = pixels.color(x: picture.width / 2, y: picture.height * 9 / 10)
            let edge = pixels.color(x: picture.width * 3 / 100, y: picture.height * 9 / 10)
            check("editor_view: takes timecode, and shows the cropped second clip", greenFrame.json["frame"] as? Int == 100
                  && middle.g > 120 && middle.r < 120 && edge.isClose(to: .black, tolerance: 30), "middle \(middle), edge \(edge)")
        } else {
            check("editor_view: second clip renders", false)
        }
        let layers = greenFrame.json["video"] as? [[String: Any]]
        check("editor_view: says which clip is visible", layers?.first?["clip"] as? String == b && layers?.first?["frameInClip"] as? Int == 25, greenFrame.result.text)
        let sheet = await call("editor_view", ["from": 0, "to": 134, "count": 4], target)
        check("editor_view: a contact sheet of the range", image(sheet.result) != nil && (sheet.json["frames"] as? [Any])?.count == 4, sheet.result.text)
        let past = await call("editor_view", ["frame": 500], target)
        check("editor_view: past the end is black, and says so", past.json["pastEnd"] as? Bool == true && image(past.result) != nil)

        // Undo takes back the whole batch; the tools only undo their own step.
        session.selection.clips = [a]
        let undone = await call("editor_apply", ["undo": true], target)
        check("editor_apply: undo reverts the whole batch", !undone.result.isError && session.project.duration == 0 && session.project.media.count == 2
              && undone.json["undone"] as? String == "Build the cut", undone.result.text)
        session.redo()
        try session.apply(.setClip(id: a, properties: ClipProperties(opacity: 0.8)), actionName: "Opacity")
        let refused = await call("editor_apply", ["undo": true], target)
        check("editor_apply: undo refuses to take back the user's edit", refused.result.isError && session.undoActionName == "Opacity", refused.result.text)

        // editor_media
        let listed = await call("editor_media", [:], target)
        check("editor_media: lists the pool with usage", ((listed.json["media"] as? [[String: Any]])?.first { $0["id"] as? String == "red" }?["clips"] as? Int) == 2, listed.result.text)
        let probed = await call("editor_media", ["action": "probe", "paths": ["blue.mp4"]], target)
        let blue = (probed.json["media"] as? [[String: Any]])?.first
        check("editor_media: probes a relative path without importing", blue?["status"] as? String == "probed" && blue?["fps"] as? Int == 25
              && blue?["size"] as? String == "480x270" && blue?["audioChannels"] != nil && session.project.media.count == 2, probed.result.text)
        let depth = session.undoStack.count
        let imported = await call("editor_media", ["action": "import", "paths": ["blue.mp4", fixtures["red"]!.url.path, "missing.mov"]], target)
        let entries = imported.json["media"] as? [[String: Any]] ?? []
        check("editor_media: imports new files in one step, reports pooled and missing ones",
              entries.map { $0["status"] as? String ?? "" } == ["imported", "alreadyInPool", "error"] && entries[1]["id"] as? String == "red"
              && session.project.media.count == 3 && session.undoStack.count == depth + 1 && (entries[0]["id"] as? String).flatMap(session.project.media) != nil,
              imported.result.text)

        // editor_playback (headless: no transport)
        let seek = await call("editor_playback", ["action": "seek", "frame": "1:00"], target)
        check("editor_playback: seek moves the playhead (timecode too)", session.playhead == 30 && seek.json["playhead"] as? Int == 30, seek.result.text)
        let select = await call("editor_playback", ["action": "select", "clips": [b]], target)
        check("editor_playback: select", session.selection.clips == [b] && (select.json["selection"] as? [String: Any])?["clips"] as? [String] == [b])
        let badSelect = await call("editor_playback", ["action": "select", "clips": ["ghost"]], target)
        check("editor_playback: selecting unknown ids is refused", badSelect.result.isError && session.selection.clips == [b])
        let reveal = await call("editor_playback", ["action": "reveal", "from": 0, "to": 60], target)
        check("editor_playback: reveal without a timeline says so", !reveal.result.isError && (reveal.json["notes"] as? [String])?.isEmpty == false)

        // editor_export
        let exportFolder = directory.appendingPathComponent("AgentExport", isDirectory: true)
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        let started = await call("editor_export", ["action": "start", "path": exportFolder.appendingPathComponent("cut.mp4").path], target)
        let id = started.json["exportID"] as? String ?? ""
        let finished = await call("editor_export", ["action": "status", "exportID": id, "wait": 60], target)
        check("editor_export: exports in the background and reports when done", finished.json["state"] as? String == "finished"
              && FileManager.default.fileExists(atPath: exportFolder.appendingPathComponent("cut.mp4").path), finished.result.text)
        let again = await call("editor_export", ["action": "start", "path": exportFolder.appendingPathComponent("cut.mp4").path], target)
        check("editor_export: won't replace a file without overwrite", again.result.isError && again.result.text.contains("overwrite"))
        let ontoMedia = await call("editor_export", ["action": "start", "path": fixtures["red"]!.url.path, "overwrite": true], target)
        check("editor_export: won't write over the project's media", ontoMedia.result.isError, ontoMedia.result.text)

        // A closed window's tools say so.
        let orphan = EditorToolTarget(session: EditorSession(project: testProject()))
        let gone = await EditorAgentTools.call("editor_get", [:], target: orphan)
        check("tools: a closed window's tools report it", gone.isError && gone.text.contains("closed"))
    } catch {
        check("agent tool tests ran", false, "\(error)")
    }
}

// MARK: Which runs get the tools

/// Records each turn's request and ends it at once.
@MainActor private final class RecordingRunner: AgentTurnRunner {
    var requests: [AgentTurnRequest] = []
    func run(_ request: AgentTurnRequest, onEvent: @MainActor (AgentStreamEvent) -> Void) async throws {
        requests.append(request)
        onEvent(.text(key: "r", delta: "ok"))
    }
}

@MainActor
private func runInjectionTests(directory: URL) async {
    let hub = EditorAgentHub(token: "token-for-tests")
    let session = EditorSession(project: testProject())
    defer { session.close() }
    let target = hub.register(session)
    guard let server = try? await hub.resolvedServer(for: target) else { check("injection: the hub starts its server", false); return }
    let launch = MCPLaunch(servers: [server])
    let claude = ClaudeCodeRunner.arguments(model: "sonnet", sessionID: nil, extraDirectory: nil, mcp: launch)
    let arguments = claude.arguments
    let config = arguments.firstIndex(of: "--mcp-config").map { arguments[$0 + 1] } ?? ""
    let allowed = arguments.firstIndex(of: "--allowedTools").map { arguments[$0 + 1] } ?? ""
    check("injection: Claude Code gets the editor server in --mcp-config and its tools allowed",
          config.contains("\"catalog-editor\"") && config.contains("http://127.0.0.1:\(hub.port ?? 0)/mcp/\(target.id)")
          && allowed.split(separator: ",").contains("mcp__catalog-editor"), "\(config) | \(allowed)")
    check("injection: the token travels in the environment, not the arguments",
          !arguments.joined(separator: " ").contains("token-for-tests") && claude.environment.values.contains("Bearer token-for-tests"))
    let allowedIndex = arguments.firstIndex(of: "--allowedTools") ?? 0
    check("injection: --allowedTools is followed by a flag, not a positional", arguments.indices.contains(allowedIndex + 2) && arguments[allowedIndex + 2].hasPrefix("--"))
    let codex = launch.codex()
    check("injection: Codex gets the server through -c overrides, the token by variable",
          codex.arguments.contains("mcp_servers.catalog-editor.url=\"http://127.0.0.1:\(hub.port ?? 0)/mcp/\(target.id)\"")
          && codex.arguments.contains { $0.hasPrefix("mcp_servers.catalog-editor.env_http_headers=") && !$0.contains("token-for-tests") }
          && codex.environment.values.contains("Bearer token-for-tests"), "\(codex.arguments)")

    // An editor window's context carries the tools; a note's doesn't.
    let editorContext = EditorAssistantContext.context(for: session, title: "Cut", workspace: directory)
    let noteContext = AgentContext(kind: .note, title: "Note", fileURL: directory.appendingPathComponent("n.md"), workingDirectory: directory)
    check("injection: only the editor's context has window tools", editorContext.windowTools != nil && noteContext.windowTools == nil)
    let runner = RecordingRunner()
    for backend in [AgentBackend.claudeCode(model: "haiku"), .codex(model: "gpt-5"), .claudeAPI] {
        let chat = AgentConversation(backend: backend)
        chat.runner = runner
        chat.send("Trim the first clip", context: editorContext)
        await waitUntil("editor turn (\(backend))") { runner.requests.count >= 1 && !chat.isResponding }
        let editorRequest = runner.requests.last
        chat.send("And the note?", context: noteContext)
        await waitUntil("note turn (\(backend))") { runner.requests.count >= 2 && !chat.isResponding }
        let noteRequest = runner.requests.last
        let prompt = backend.isCodex ? (editorRequest?.prompt ?? "") : (editorRequest?.systemPrompt ?? "")
        check("injection (\(backend.label)): a run from the editor gets the tools and is told to use them",
              editorRequest?.windowTools != nil && prompt.contains("editor_apply") && prompt.contains("editor_view"), prompt)
        check("injection (\(backend.label)): a run from a note window doesn't", noteRequest?.windowTools == nil
              && !(noteRequest?.systemPrompt ?? "").contains("editor_apply"))
        runner.requests.removeAll()
    }
    let apple = EditorAgentHub.instructions(for: .apple)
    check("injection: a backend without tools is told plainly they're unavailable", apple.contains("unavailable"))

    // Workspace agents (multi-agent profiles) in the editor get them too.
    let workspace = directory.appendingPathComponent("EditorAgents", isDirectory: true)
    try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    if let editor = try? AgentRoster.roster(for: workspace).create(name: "Cutter", instructions: "Edits video.", avatar: nil) {
        let chat = AgentConversation(backend: .claudeCode(model: "haiku"))
        chat.runner = runner
        chat.addParticipant(editor.id, workspace: workspace)
        chat.send("@Cutter tighten it", context: editorContext)
        await waitUntil("agent turn") { runner.requests.count >= 1 && !chat.isResponding }
        let request = runner.requests.last
        check("injection: a workspace agent in the editor panel keeps its profile and gets the tools",
              request?.windowTools != nil && request?.systemPrompt.contains("Cutter") == true && request?.systemPrompt.contains("editor_get") == true
              && request?.directory.standardizedFileURL == workspace.standardizedFileURL)
    } else {
        check("injection: workspace agent", false)
    }
}
