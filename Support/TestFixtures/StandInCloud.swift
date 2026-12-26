import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// An in-memory Catalog Cloud for tests: the rules of catalog-cloud's
/// docs/sync-protocol.md, without its database, storage or real sign-in
/// (`dev:<address>` signs in, as with the server's own `catalog-dev`).
/// The real server is the authority; `CATALOG_SYNC_SERVER` runs the same
/// checks against it (docs/sync.md).
final class StandInCloud: @unchecked Sendable {
    struct Node { var id: UUID, parent: UUID?, name: String, folder: Bool, version: UUID?, conflictOf: UUID? = nil, deleted = false, change: Int64 = 0 }
    struct Version { var node: UUID, hash: String }
    final class Workspace {
        var organization: UUID, name: String, kind: String
        var nodes: [UUID: Node] = [:], versions: [UUID: Version] = [:], aliases: [UUID: UUID] = [:]
        var changes: [(number: Int64, set: UUID, device: UUID, node: Node)] = []
        var sets: [UUID: (body: NSDictionary, reply: [String: Any])] = [:]
        var chunks: [String: Data] = [:], contents: [String: (size: Int, chunks: [[String: Any]])] = [:]
        init(organization: UUID, name: String, kind: String) { self.organization = organization; self.name = name; self.kind = kind }
        var number: Int64 { changes.last?.number ?? 0 }
    }
    struct Refusal: Error { var status = 422; var code: String; var hashes: [String] = [] }

    private let lock = NSRecursiveLock()
    private var sessions: [String: (email: String, device: UUID, deviceName: String)] = [:]
    private var organizations: [(id: UUID, name: String, email: String)] = []
    private(set) var workspaces: [UUID: Workspace] = [:]
    /// Called with each request's method and path; a status it returns is
    /// answered instead, before (`.lost(…)`: after) the request is handled.
    var interfere: ((String, String) -> Interference?)?
    enum Interference { case fail(Int), loseReply, offline }
    var base = "http://stand-in.test"

    private func refuseTaken(_ name: String, _ organization: UUID, except: Workspace? = nil) throws {
        if workspaces.values.contains(where: { $0 !== except && $0.organization == organization && $0.name.lowercased() == name.lowercased() }) {
            throw Refusal(status: 422, code: "name_taken")
        }
    }

    /// Each workspace's latest change number.
    var numbers: [UUID: Int64] { lock.lock(); defer { lock.unlock() }; return workspaces.mapValues(\.number) }

    static func reply(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    /// Nil when the connection should drop.
    func handle(_ method: String, _ url: URL, token: String?, body: Data) -> (Int, Data)? {
        lock.lock(); defer { lock.unlock() }
        let interference = interfere?(method, url.path)
        if case .offline = interference { return nil }
        if case .fail(let status) = interference { return (status, Self.reply(["error": ["code": "internal", "message": ""]])) }
        var answer: (Int, Data)
        do { answer = try route(method, url, token, body) } catch let refusal as Refusal {
            answer = (refusal.status, Self.reply(["error": ["code": refusal.code, "message": refusal.code, "hashes": refusal.hashes] as [String: Any]]))
        } catch { answer = (500, Data()) }
        if case .loseReply = interference { return nil }
        return answer
    }

    private func route(_ method: String, _ url: URL, _ token: String?, _ body: Data) throws -> (Int, Data) {
        let parts = url.path.split(separator: "/").map(String.init)
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { $1 })
        if parts.first == "contents", parts.count == 3, let workspace = UUID(uuidString: parts[1]).flatMap({ workspaces[$0] }) {
            if method == "GET" { return workspace.chunks[parts[2]].map { (200, $0) } ?? (404, Data()) }
            guard workspace.chunks[parts[2]] == nil else { return (412, Data()) }
            guard SyncHasher.hash(body) == parts[2] else { return (400, Data()) }
            workspace.chunks[parts[2]] = body
            return (200, Data())
        }
        guard parts.first == "v1" else { throw Refusal(status: 404, code: "not_found") }
        let json = body.isEmpty ? [:] : (try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:])
        if parts == ["v1", "sign-in", "google"] {
            guard let id = json["idToken"] as? String, id.hasPrefix("dev:"), let device = json["device"] as? [String: Any],
                  let deviceID = (device["id"] as? String).flatMap(UUID.init) else { throw Refusal(status: 401, code: "bad_token") }
            let email = String(id.dropFirst(4)), new = UUID().uuidString
            if email.hasPrefix("stranger") { throw Refusal(status: 403, code: "not_invited") }
            sessions[new] = (email, deviceID, device["name"] as? String ?? "")
            return (200, Self.reply(["token": new, "user": Self.user(email), "actorId": UUID().uuidString.lowercased()]))
        }
        guard let token, let session = sessions[token] else { throw Refusal(status: 401, code: "signed_out") }
        switch (method, parts.count, parts[1]) {
        case ("POST", 2, "sign-out"): sessions[token] = nil; return (204, Data())
        case ("GET", 2, "me"): return (200, me(session.email))
        case ("PUT", 3, "organizations"):
            guard let id = UUID(uuidString: parts[2]), let name = json["name"] as? String, !name.isEmpty else { throw Refusal(code: "invalid_request") }
            if !organizations.contains(where: { $0.id == id }) {
                organizations.append((id, name, session.email))
                workspaces[UUID()] = Workspace(organization: id, name: name, kind: "home")
            }
            return (200, me(session.email))
        case ("PATCH", 3, "organizations"):
            guard let index = organizations.firstIndex(where: { $0.id == UUID(uuidString: parts[2]) }), let name = json["name"] as? String else { throw Refusal(status: 404, code: "not_found") }
            organizations[index].name = name
            return (200, me(session.email))
        case ("PATCH", 5, "organizations"):
            guard let workspace = UUID(uuidString: parts[4]).flatMap({ workspaces[$0] }), let name = json["name"] as? String else { throw Refusal(status: 404, code: "not_found") }
            try refuseTaken(name, workspace.organization, except: workspace)
            workspace.name = name
            return (200, me(session.email))
        case ("PUT", 5, "organizations"):
            guard let organization = UUID(uuidString: parts[2]), organizations.contains(where: { $0.id == organization && $0.email == session.email }),
                  let id = UUID(uuidString: parts[4]), let name = json["name"] as? String else { throw Refusal(status: 404, code: "not_found") }
            if workspaces[id] == nil {
                try refuseTaken(name, organization)
                workspaces[id] = Workspace(organization: organization, name: name, kind: "normal")
            }
            return (200, me(session.email))
        default: break
        }
        guard parts.count >= 4, parts[1] == "workspaces", let id = UUID(uuidString: parts[2]), let workspace = workspaces[id],
              organizations.contains(where: { $0.id == workspace.organization && $0.email == session.email }) else {
            throw Refusal(status: 404, code: "not_found")
        }
        func link(_ method: String, _ hash: String) -> [String: Any] { ["method": method, "url": "\(base)/contents/\(parts[2])/\(hash)"] }
        switch (method, parts[3]) {
        case ("GET", "tree"):
            return (200, Self.reply(["at": workspace.number, "nodes": workspace.nodes.values.filter { !$0.deleted }.map { describe($0, workspace) }]))
        case ("GET", "changes"):
            let after = Int64(query["after"] ?? "") ?? 0, limit = min(Int(query["limit"] ?? "") ?? 1000, 1000)
            let rest = workspace.changes.filter { $0.number > after }
            return (200, Self.reply(["latestChange": workspace.number, "more": rest.count > limit, "changes": rest.prefix(limit).map { change in
                ["number": change.number, "changeSetId": change.set.uuidString.lowercased(), "deviceId": change.device.uuidString.lowercased(),
                 "node": describe(change.node, workspace)] as [String: Any]
            }]))
        case ("POST", "uploads"):
            let hashes = (json["chunks"] as? [[String: Any]] ?? []).compactMap { $0["hash"] as? String }
            return (200, Self.reply(["uploads": hashes.filter { workspace.chunks[$0] == nil }.map { ["hash": $0, "link": link("PUT", $0)] }]))
        case ("POST", "downloads"):
            let hashes = json["chunks"] as? [String] ?? []
            let missing = hashes.filter { workspace.chunks[$0] == nil }
            guard missing.isEmpty else { throw Refusal(code: "missing_chunks", hashes: missing) }
            return (200, Self.reply(["downloads": hashes.map { ["hash": $0, "size": workspace.chunks[$0]!.count, "link": link("GET", $0)] as [String: Any] }]))
        case ("PUT", "contents"):
            let chunks = json["chunks"] as? [[String: Any]] ?? []
            let hashes = chunks.compactMap { $0["hash"] as? String }
            let missing = hashes.filter { workspace.chunks[$0] == nil }
            guard missing.isEmpty else { throw Refusal(code: "missing_chunks", hashes: missing) }
            var hasher = SyncHasher()
            for hash in hashes { hasher.update(workspace.chunks[hash]!) }
            guard hasher.finish() == parts[4] else { throw Refusal(code: "wrong_hash") }
            workspace.contents[parts[4]] = (json["size"] as? Int ?? 0, chunks)
            return (204, Data())
        case ("GET", "contents"):
            guard let content = workspace.contents[parts[4]] else { throw Refusal(code: "missing_content", hashes: [parts[4]]) }
            return (200, Self.reply(["hash": parts[4], "size": content.size, "chunks": content.chunks]))
        case ("POST", "change-sets"):
            return (200, Self.reply(try commit(json, to: workspace, session.device, session.deviceName)))
        default: throw Refusal(status: 404, code: "not_found")
        }
    }

    private static func user(_ email: String) -> [String: Any] {
        ["id": "00000000-0000-7000-8000-000000000001", "name": String(email.prefix { $0 != "@" }).capitalized, "email": email]
    }

    private func me(_ email: String) -> Data {
        Self.reply(["user": Self.user(email), "agents": [Any](), "organizations": organizations.filter { $0.email == email }.map { organization in
            ["id": organization.id.uuidString.lowercased(), "name": organization.name, "role": "owner",
             "workspaces": workspaces.filter { $0.value.organization == organization.id }.sorted { $0.key.uuidString < $1.key.uuidString }.map { id, workspace in
                ["id": id.uuidString.lowercased(), "organizationId": organization.id.uuidString.lowercased(), "name": workspace.name,
                 "kind": workspace.kind, "role": "manager", "latestChange": workspace.number] as [String: Any]
            }] as [String: Any]
        }])
    }

    private func describe(_ node: Node, _ workspace: Workspace) -> [String: Any] {
        var result: [String: Any] = ["id": node.id.uuidString.lowercased(), "parentId": node.parent?.uuidString.lowercased() ?? NSNull(),
                                     "name": node.name, "kind": node.folder ? "folder" : "file", "deleted": node.deleted, "change": node.change]
        if let id = node.version, let version = workspace.versions[id] {
            result["versionId"] = id.uuidString.lowercased()
            result["contentHash"] = version.hash
            result["size"] = workspace.contents[version.hash]?.size ?? 0
        }
        return result
    }

    // MARK: Change sets

    private func commit(_ json: [String: Any], to workspace: Workspace, _ device: UUID, _ deviceName: String) throws -> [String: Any] {
        guard let set = (json["id"] as? String).flatMap(UUID.init), let operations = json["operations"] as? [[String: Any]],
              (1...500).contains(operations.count) else { throw Refusal(code: "invalid_change_set") }
        if let done = workspace.sets[set] {
            guard done.body.isEqual(to: json) else { throw Refusal(status: 409, code: "id_reused") }
            return done.reply
        }
        let basedOn = (json["basedOn"] as? NSNumber)?.int64Value ?? -1
        guard (0...workspace.number).contains(basedOn) else { throw Refusal(code: "invalid_change_set") }
        // One transaction: put everything back if an operation is refused.
        let before = (workspace.nodes, workspace.versions, workspace.aliases, workspace.changes)
        do {
            let change = Change(workspace: workspace, set: set, device: device, deviceName: deviceName, basedOn: basedOn)
            let results = try operations.map(change.apply)
            let reply: [String: Any] = ["latestChange": workspace.number, "results": results]
            workspace.sets[set] = (json as NSDictionary, reply)
            return reply
        } catch {
            (workspace.nodes, workspace.versions, workspace.aliases, workspace.changes) = before
            throw error
        }
    }

    private struct Change {
        let workspace: Workspace, set: UUID, device: UUID, deviceName: String, basedOn: Int64

        func record(_ node: Node) {
            var node = node
            node.change = workspace.number + 1
            workspace.nodes[node.id] = node
            workspace.changes.append((node.change, set, device, node))
        }
        func node(_ id: UUID) throws -> Node {
            guard let node = workspace.nodes[workspace.aliases[id] ?? id] else { throw Refusal(code: "unknown_node") }
            return node
        }
        func child(_ parent: UUID?, _ name: String) -> Node? {
            workspace.nodes.values.first { !$0.deleted && $0.parent == parent && SyncNames.comparison($0.name) == SyncNames.comparison(name) }
        }
        func free(_ parent: UUID?, _ name: String, _ own: UUID? = nil) -> String {
            var number = 1
            while true {
                let candidate = number == 1 ? name : SyncNames.suffixed(name, " \(number)")
                guard let there = child(parent, candidate), there.id != own else { return candidate }
                number += 1
            }
        }
        func liveParent(_ id: UUID?) throws -> UUID? {
            guard let id else { return nil }
            let folder = try node(id)
            guard folder.folder else { throw Refusal(code: "invalid_operation") }
            if !folder.deleted { return folder.id }
            if let twin = child(try liveParent(folder.parent), folder.name), twin.folder { return twin.id }
            let back = try revived(folder)
            record(back)
            return back.id
        }
        func revived(_ node: Node) throws -> Node {
            var node = node
            node.parent = try liveParent(node.parent)
            node.name = free(node.parent, node.name, node.id)
            node.deleted = false
            return node
        }
        func text(_ hash: String) -> String? {
            guard let content = workspace.contents[hash] else { return nil }
            return String(data: content.chunks.reduce(Data()) { $0 + workspace.chunks[$1["hash"] as! String]! }, encoding: .utf8)
        }

        func apply(_ operation: [String: Any]) throws -> [String: Any] {
            func id(_ key: String) -> UUID? { (operation[key] as? String).flatMap(UUID.init) }
            func result(_ status: String, _ node: Node) -> [String: Any] {
                var result: [String: Any] = ["status": status, "nodeId": node.id.uuidString.lowercased(), "name": node.name]
                if let version = node.version { result["versionId"] = version.uuidString.lowercased() }
                return result
            }
            guard let nodeID = id("nodeId"), let op = operation["op"] as? String else { throw Refusal(code: "invalid_operation") }
            let hash = operation["contentHash"] as? String
            if op == "createFile" || op == "save", hash.flatMap({ workspace.contents[$0] }) == nil {
                throw Refusal(code: "missing_content", hashes: [hash ?? ""])
            }
            switch op {
            case "createFolder", "createFile":
                guard let name = operation["name"] as? String, !name.isEmpty, !name.contains("/") else { throw Refusal(code: "invalid_name") }
                guard workspace.nodes[nodeID] == nil, workspace.aliases[nodeID] == nil else { throw Refusal(code: "id_in_use") }
                let folder = op == "createFolder", parent = try liveParent(id("parentId")), taken = child(parent, name)
                if var taken, taken.folder == folder, folder || workspace.versions[taken.version!]!.hash == hash {
                    workspace.aliases[nodeID] = taken.id
                    if !folder {
                        workspace.versions[id("versionId")!] = Version(node: taken.id, hash: hash!)
                        taken.version = id("versionId")
                        record(taken)
                    }
                    return result("matched", taken)
                }
                if !folder { workspace.versions[id("versionId")!] = Version(node: nodeID, hash: hash!) }
                let node = Node(id: nodeID, parent: parent, name: free(parent, name), folder: folder, version: folder ? nil : id("versionId"))
                record(node)
                return result(taken == nil ? "applied" : "renamed", node)
            case "save":
                var node = try node(nodeID)
                guard let version = id("versionId"), workspace.versions[version] == nil, let baseID = id("baseVersionId"),
                      let base = workspace.versions[baseID] else { throw Refusal(code: "unknown_version") }
                if base.node != node.id {
                    let copy = try self.node(base.node)
                    guard copy.conflictOf == node.id else { throw Refusal(code: "invalid_operation") }
                    node = copy
                }
                let current = workspace.versions[node.version!]!
                var status = "applied"
                if node.version != baseID, current.hash != hash {
                    let kinds = ["md", "markdown", "txt", "fountain"]
                    guard kinds.contains((node.name as NSString).pathExtension.lowercased()), let mine = text(hash!), let theirs = text(current.hash),
                          let old = text(base.hash), let merged = TextDiff.merge(base: old, mine: mine, theirs: theirs) else {
                        let parent = try liveParent(node.parent)
                        let copy = Node(id: UUID(), parent: parent, name: free(parent, SyncNames.suffixed(node.name, " (conflict from \(deviceName) 2026-01-01)")),
                                        folder: false, version: version, conflictOf: node.id)
                        workspace.versions[version] = Version(node: copy.id, hash: hash!)
                        record(copy)
                        return result("conflictCopy", copy)
                    }
                    let data = Data(merged.utf8), mergedHash = SyncHasher.hash(data)
                    workspace.chunks[mergedHash] = data
                    workspace.contents[mergedHash] = (data.count, [["hash": mergedHash, "size": data.count]])
                    workspace.versions[version] = Version(node: node.id, hash: hash!)
                    node.version = UUID()
                    workspace.versions[node.version!] = Version(node: node.id, hash: mergedHash)
                    status = "merged"
                } else {
                    workspace.versions[version] = Version(node: node.id, hash: hash!)
                    node.version = version
                }
                if node.deleted { node = try revived(node) }
                record(node)
                return result(status, workspace.nodes[node.id]!)
            case "move", "rename":
                var node = try node(nodeID)
                if node.deleted { return result("rejected", node).merging(["reason": "deleted"]) { $1 } }
                var above = op == "move" ? id("parentId") : nil
                while let next = above {
                    let folder = try self.node(next)
                    if folder.id == node.id { return result("rejected", node).merging(["reason": "insideItself"]) { $1 } }
                    above = folder.parent
                }
                if op == "move" { node.parent = try liveParent(id("parentId")) }
                let asked = operation["name"] as? String ?? node.name
                node.name = free(node.parent, asked, node.id)
                record(node)
                return result(node.name == asked ? "applied" : "renamed", node)
            case "delete":
                let top = try node(nodeID)
                if top.deleted { return result("unchanged", top) }
                /// Whether anything under `node` had to stay.
                func remove(_ node: Node) -> Bool {
                    var kept = false
                    for child in workspace.nodes.values.filter({ $0.parent == node.id && !$0.deleted }) where remove(child) { kept = true }
                    if !node.folder, workspace.changes.contains(where: { $0.node.id == node.id && $0.number > basedOn && $0.device != device }) { kept = true }
                    if !kept { var gone = node; gone.deleted = true; record(gone) }
                    return kept
                }
                return result(remove(top) ? "kept" : "applied", top)
            default: throw Refusal(code: "invalid_operation")
            }
        }
    }
}

/// Answers a `URLSession`'s requests from a `StandInCloud`, without a socket.
final class StandInProtocol: URLProtocol {
    nonisolated(unsafe) static var cloud: StandInCloud?

    override class func canInit(with request: URLRequest) -> Bool { cloud != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let token = request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
        guard let (status, data) = Self.cloud?.handle(request.httpMethod ?? "GET", request.url!, token: token, body: body) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
