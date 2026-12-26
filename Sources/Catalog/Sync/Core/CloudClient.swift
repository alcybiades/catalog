import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Talks to the Catalog Cloud server (catalog-cloud, docs/sync-protocol.md).

struct CloudUser: Codable, Equatable {
    var id: UUID
    var name: String
    var email: String
}

/// `GET /v1/me`: the person and everything they can open.
struct CloudAccount: Codable, Equatable {
    struct Workspace: Codable, Equatable, Identifiable {
        var id: UUID
        var organizationId: UUID
        var name: String
        /// `normal`, or `home` for an organization's built-in one.
        var kind: String
        var role: String
        var latestChange: Int64
    }
    struct Organization: Codable, Equatable, Identifiable {
        var id: UUID
        var name: String
        var role: String
        var workspaces: [Workspace]
        /// The ones with a folder to sync.
        var folders: [Workspace] { workspaces.filter { $0.kind != "home" } }
    }
    var user: CloudUser
    var organizations: [Organization]

    func workspace(_ id: UUID) -> Workspace? { organizations.lazy.flatMap(\.workspaces).first { $0.id == id } }
}

struct CloudDevice: Codable, Equatable {
    var id: UUID
    var name: String
    var platform: String
}

struct CloudSession: Codable, Equatable {
    var token: String
    var user: CloudUser
}

/// Ids travel in lowercase.
private extension UUID { var wire: String { uuidString.lowercased() } }

final class CloudClient: @unchecked Sendable {
    let base: URL
    private let token: String?
    let session: URLSession

    init(base: URL, token: String?, session: URLSession = CloudClient.makeSession()) {
        self.base = base
        self.token = token
        self.session = session
    }

    static func makeSession(protocols: [AnyClass] = []) -> URLSession {
        // Nothing cached or kept in cookies: files and tokens stay out of
        // the shared caches.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 60
        configuration.httpMaximumConnectionsPerHost = 8
        if !protocols.isEmpty { configuration.protocolClasses = protocols }
        return URLSession(configuration: configuration)
    }

    // MARK: Account

    func signIn(idToken: String, device: CloudDevice) async throws -> CloudSession {
        try await call("POST", "v1/sign-in/google", [
            "idToken": idToken, "device": ["id": device.id.wire, "name": device.name, "platform": device.platform],
        ])
    }
    func signOut() async throws { _ = try await data("POST", "v1/sign-out", nil) }
    func account() async throws -> CloudAccount { try await call("GET", "v1/me", nil) }
    func createOrganization(_ id: UUID, name: String) async throws -> CloudAccount {
        try await call("PUT", "v1/organizations/\(id.wire)", ["name": name])
    }
    func createWorkspace(_ id: UUID, in organization: UUID, name: String) async throws -> CloudAccount {
        try await call("PUT", "v1/organizations/\(organization.wire)/workspaces/\(id.wire)", ["name": name])
    }

    func renameOrganization(_ id: UUID, to name: String) async throws -> CloudAccount {
        try await call("PATCH", "v1/organizations/\(id.wire)", ["name": name])
    }
    func renameWorkspace(_ id: UUID, in organization: UUID, to name: String) async throws -> CloudAccount {
        try await call("PATCH", "v1/organizations/\(organization.wire)/workspaces/\(id.wire)", ["name": name])
    }

    // MARK: Requests

    private func call<T: Decodable>(_ method: String, _ path: String, _ body: [String: Any]?) async throws -> T {
        try Self.decode(try await data(method, path, body))
    }

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw SyncError.server("unreadable reply") }
    }

    func request(_ method: String, _ path: String, _ body: [String: Any]?) throws -> URLRequest {
        // `path` may carry a query, so it's joined as text.
        guard let url = URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + path) else {
            throw SyncError.server("bad address")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    func data(_ method: String, _ path: String, _ body: [String: Any]?, timeout: TimeInterval? = nil) async throws -> Data {
        var request = try request(method, path, body)
        if let timeout { request.timeoutInterval = timeout }
        let (data, status) = try await send(request)
        guard (200..<300).contains(status) else { throw CloudFailure(status: status, body: data).error }
        return data
    }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        final class Running: @unchecked Sendable {
            private let lock = NSLock()
            private var task: URLSessionTask?, cancelled = false
            func start(_ task: URLSessionTask) {
                lock.lock(); defer { lock.unlock() }
                self.task = task
                if cancelled { task.cancel() }
                task.resume()
            }
            func cancel() { lock.lock(); defer { lock.unlock() }; cancelled = true; task?.cancel() }
        }
        let running = Running()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                running.start(session.dataTask(with: request) { data, response, error in
                    if let error { continuation.resume(throwing: Self.translate(error)); return }
                    continuation.resume(returning: (data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0))
                })
            }
        } onCancel: { running.cancel() }
    }

    static func translate(_ error: Error) -> Error {
        guard let error = error as? URLError else { return error }
        return error.code == .cancelled ? CancellationError() : SyncError.offline
    }
}

/// An error reply: `{"error": {"code", "message", "hashes"?}}`.
struct CloudFailure {
    let status: Int
    let code: String
    let hashes: [String]

    init(status: Int, body: Data) {
        struct Reply: Decodable {
            struct Detail: Decodable { let code: String; let hashes: [String]? }
            let error: Detail
        }
        self.status = status
        let detail = (try? JSONDecoder().decode(Reply.self, from: body))?.error
        code = detail?.code ?? "http_\(status)"
        hashes = detail?.hashes ?? []
    }

    var error: SyncError {
        switch status {
        case 401: .signedOut
        case 403, 404: code == "not_invited" ? .refused(code) : .noAccess
        case 409, 422, 400: .refused(code)
        default: .server(code)
        }
    }
}

/// One workspace on the server.
final class CloudWorkspace: SyncServer {
    private let client: CloudClient
    private let path: String

    static let chunkSize = 8 << 20
    /// Links last an hour, so they're asked for a few at a time.
    private static let linksAtOnce = 32

    init(client: CloudClient, id: UUID) {
        self.client = client
        path = "v1/workspaces/\(id.uuidString.lowercased())"
    }

    // MARK: Changes

    private struct Node: Decodable {
        let id: UUID, parentId: UUID?, name: String, kind: SyncNodeKind
        let versionId: UUID?, contentHash: String?, size: Int64?, deleted: Bool

        var remote: RemoteNode {
            RemoteNode(id: id, place: SyncPlace(parent: parentId, name: name), kind: kind, version: versionId,
                       content: contentHash.map { SyncContent(hash: $0, size: size ?? 0) }, deleted: deleted)
        }
    }

    func changes(after cursor: Int64) async throws -> SyncChangePage {
        if cursor == 0 { return try await tree() }
        struct Page: Decodable {
            struct Change: Decodable { let number: Int64; let node: Node }
            let more: Bool
            let changes: [Change]
        }
        let page: Page = try CloudClient.decode(try await client.data("GET", "\(path)/changes?after=\(cursor)&limit=1000", nil))
        // Only from the changes themselves, never from `latestChange`.
        return SyncChangePage(nodes: page.changes.map(\.node.remote), cursor: page.changes.last?.number ?? cursor, hasMore: page.more)
    }

    /// The whole tree as it is now, for a device that has none of it.
    private func tree() async throws -> SyncChangePage {
        struct Page: Decodable { let at: Int64; let nodes: [Node]; let next: UUID? }
        var page: Page = try CloudClient.decode(try await client.data("GET", "\(path)/tree", nil))
        let at = page.at
        var nodes = page.nodes
        while let next = page.next {
            page = try CloudClient.decode(try await client.data("GET", "\(path)/tree?at=\(at)&after=\(next.uuidString.lowercased())", nil))
            nodes += page.nodes
        }
        return SyncChangePage(nodes: nodes.map(\.remote), cursor: at, hasMore: false)
    }

    func commit(_ set: SyncChangeSet) async throws -> [SyncResult] {
        func id(_ id: UUID) -> String { id.uuidString.lowercased() }
        func placed(_ place: SyncPlace) -> [String: Any] { ["parentId": place.parent.map(id) ?? NSNull(), "name": place.name] }
        let operations: [[String: Any]] = set.operations.map { operation in
            var fields: [String: Any] = ["nodeId": id(operation.node)]
            switch operation {
            case .createFolder(_, let place):
                fields["op"] = "createFolder"
                fields.merge(placed(place)) { $1 }
            case .createFile(_, let place, let version, let content):
                fields["op"] = "createFile"
                fields.merge(placed(place)) { $1 }
                fields["versionId"] = id(version)
                fields["contentHash"] = content.hash
                fields["clientTime"] = set.clientTime
            case .save(_, let version, let base, let content):
                fields["op"] = "save"
                fields["versionId"] = id(version)
                fields["baseVersionId"] = id(base)
                fields["contentHash"] = content.hash
                fields["clientTime"] = set.clientTime
            case .move(_, let place):
                fields["op"] = "move"
                fields.merge(placed(place)) { $1 }
            case .delete:
                fields["op"] = "delete"
            }
            return fields
        }
        struct Reply: Decodable {
            struct Result: Decodable { let status: String; let nodeId: UUID; let versionId: UUID? }
            let results: [Result]
        }
        let reply: Reply = try CloudClient.decode(try await client.data("POST", "\(path)/change-sets", [
            "id": id(set.id), "basedOn": set.basedOn, "clientTime": set.clientTime, "operations": operations,
        ]))
        guard reply.results.count == set.operations.count else { throw SyncError.server("incomplete reply") }
        return reply.results.map { SyncResult(status: $0.status, node: $0.nodeId, version: $0.versionId) }
    }

    // MARK: Contents

    private struct Chunk: Codable { let hash: String; let size: Int64 }
    private struct Link: Decodable { let method: String; let url: String; let headers: [String: String]? }

    func upload(_ content: SyncContent, from file: URL) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        // The chunks' hashes first, checking the file is still what was scanned.
        var chunks: [Chunk] = [], offsets: [String: UInt64] = [:], whole = SyncHasher(), size: UInt64 = 0
        while let data = try handle.read(upToCount: Self.chunkSize), !data.isEmpty {
            try Task.checkCancellation()
            whole.update(data)
            let hash = SyncHasher.hash(data)
            offsets[hash] = size
            chunks.append(Chunk(hash: hash, size: Int64(data.count)))
            size += UInt64(data.count)
        }
        guard Int64(size) == content.size, whole.finish() == content.hash else { throw SyncError.contentChanged }

        var wanted = Array(Dictionary(chunks.map { ($0.hash, $0) }, uniquingKeysWith: { first, _ in first }).values)
        wanted.sort { offsets[$0.hash]! < offsets[$1.hash]! }
        for attempt in 1... {
            for start in stride(from: 0, to: wanted.count, by: Self.linksAtOnce) {
                try await send(Array(wanted[start..<min(start + Self.linksAtOnce, wanted.count)]), from: handle, at: offsets)
            }
            let body: [String: Any] = ["size": content.size, "mediaType": Self.mediaType(file),
                                       "chunks": chunks.map { ["hash": $0.hash, "size": $0.size] as [String: Any] }]
            // The server reads everything back before it answers.
            var request = try client.request("PUT", "\(path)/contents/\(content.hash)", body)
            request.timeoutInterval = 120 + Double(size) / 50_000_000
            let (reply, status) = try await client.send(request)
            if (200..<300).contains(status) { return }
            let failure = CloudFailure(status: status, body: reply)
            guard failure.code == "missing_chunks", attempt < 3 else { throw failure.error }
            wanted = wanted.filter { failure.hashes.contains($0.hash) }
        }
    }

    private func send(_ chunks: [Chunk], from handle: FileHandle, at offsets: [String: UInt64]) async throws {
        struct Reply: Decodable {
            struct Upload: Decodable { let hash: String; let link: Link }
            let uploads: [Upload]
        }
        let reply: Reply = try CloudClient.decode(try await client.data("POST", "\(path)/uploads", [
            "chunks": chunks.map { ["hash": $0.hash, "size": $0.size] as [String: Any] },
        ]))
        let sizes = Dictionary(chunks.map { ($0.hash, $0.size) }, uniquingKeysWith: { first, _ in first })
        for upload in reply.uploads {
            guard let offset = offsets[upload.hash], let size = sizes[upload.hash] else { continue }
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: Int(size)), SyncHasher.hash(data) == upload.hash else { throw SyncError.contentChanged }
            var request = try Self.request(upload.link)
            request.httpBody = data
            request.timeoutInterval = 300
            let (_, status) = try await client.send(request)
            // 412: it's already there.
            guard (200..<300).contains(status) || status == 412 else { throw SyncError.server("upload_\(status)") }
        }
    }

    /// Links go to storage, not to the server, so they never get the token.
    private static func request(_ link: Link) throws -> URLRequest {
        guard let url = URL(string: link.url) else { throw SyncError.server("bad link") }
        var request = URLRequest(url: url)
        request.httpMethod = link.method
        for (name, value) in link.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    func download(_ content: SyncContent, to file: URL) async throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw SyncDisk.posixError(file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        guard content.size > 0 else { return }
        // A file of one chunk is that chunk.
        var chunks = [content.hash]
        if content.size > Int64(Self.chunkSize) {
            struct Reply: Decodable { let chunks: [Chunk] }
            let reply: Reply = try CloudClient.decode(try await client.data("GET", "\(path)/contents/\(content.hash)", nil))
            chunks = reply.chunks.map(\.hash)
        }
        struct Reply: Decodable {
            struct Download: Decodable { let hash: String; let link: Link }
            let downloads: [Download]
        }
        var whole = SyncHasher(), size: Int64 = 0
        for start in stride(from: 0, to: chunks.count, by: Self.linksAtOnce) {
            let part = Array(chunks[start..<min(start + Self.linksAtOnce, chunks.count)])
            let reply: Reply = try CloudClient.decode(try await client.data("POST", "\(path)/downloads", ["chunks": part]))
            guard reply.downloads.map(\.hash) == part else { throw SyncError.server("incomplete reply") }
            for download in reply.downloads {
                let (data, status) = try await client.send(try Self.request(download.link))
                guard (200..<300).contains(status) else { throw SyncError.server("download_\(status)") }
                guard SyncHasher.hash(data) == download.hash else { throw SyncError.damagedDownload }
                whole.update(data)
                size += Int64(data.count)
                try handle.write(contentsOf: data)
            }
        }
        guard size == content.size, whole.finish() == content.hash else { throw SyncError.damagedDownload }
    }

    private static func mediaType(_ file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "md", "markdown": "text/markdown"
        case "txt", "fountain": "text/plain"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "heic": "image/heic"
        case "svg": "image/svg+xml"
        case "pdf": "application/pdf"
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        case "mp3": "audio/mpeg"
        case "wav": "audio/wav"
        case "m4a": "audio/mp4"
        case "json": "application/json"
        case "csv": "text/csv"
        default: "application/octet-stream"
        }
    }
}
