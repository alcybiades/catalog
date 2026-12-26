import Foundation

// Sync end to end between simulated devices: each is a temporary folder with
// its own engine and saved state, all talking to one workspace through the
// real client. The server is a stand-in in memory, or the one at
// CATALOG_SYNC_SERVER (catalog-cloud's `catalog-dev`). See docs/sync.md.

let live = ProcessInfo.processInfo.environment["CATALOG_SYNC_SERVER"].flatMap(URL.init)
let cloud = StandInCloud()
StandInProtocol.cloud = live == nil ? cloud : nil
let session = CloudClient.makeSession(protocols: live == nil ? [StandInProtocol.self] : [])
let base = live ?? URL(string: cloud.base)!
let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogSyncTests-\(UUID().uuidString)")
let manager = FileManager.default
let email = "sync-\(UUID().uuidString.prefix(8).lowercased())@example.com"

func check(_ condition: Bool, _ message: String, line: UInt = #line) {
    guard !condition else { return }
    print("FAILED (line \(line)): \(message)")
    try? manager.removeItem(at: scratch)
    exit(1)
}

func signIn(_ name: String) async throws -> CloudClient {
    let device = CloudDevice(id: UUID(), name: name, platform: "macos")
    let token = try await CloudClient(base: base, token: nil, session: session).signIn(idToken: "dev:\(email)", device: device).token
    return CloudClient(base: base, token: token, session: session)
}

/// A device: a folder that syncs.
final class Device {
    let folder: URL, engine: SyncEngine, removed: URL, state: URL, server: CloudWorkspace

    init(_ name: String, _ workspace: UUID, client: CloudClient) throws {
        let home = scratch.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6))")
        folder = home.appendingPathComponent("Bible"); removed = home.appendingPathComponent("Removed"); state = home.appendingPathComponent("State")
        for url in [folder, removed] { try manager.createDirectory(at: url, withIntermediateDirectories: true) }
        server = CloudWorkspace(client: client, id: workspace)
        engine = try Device.engine(folder, removed, state, server)
    }
    static func engine(_ folder: URL, _ removed: URL, _ state: URL, _ server: CloudWorkspace) throws -> SyncEngine {
        let disk = SyncDisk(root: folder) { url in
            try manager.moveItem(at: url, to: removed.appendingPathComponent(UUID().uuidString + " " + url.lastPathComponent))
        }
        return SyncEngine(disk: disk, store: try SyncStateStore(directory: state), server: server)
    }
    /// The same device after quitting and opening again.
    func relaunched() throws -> SyncEngine { try Device.engine(folder, removed, state, server) }

    func url(_ path: String) -> URL { folder.appendingPathComponent(path) }
    func write(_ path: String, _ text: String) throws {
        try manager.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url(path), options: .atomic)
    }
    func read(_ path: String) -> String? { (try? Data(contentsOf: url(path))).flatMap { String(data: $0, encoding: .utf8) } }
    func move(_ from: String, _ to: String) throws { try manager.moveItem(at: url(from), to: url(to)) }
    func remove(_ path: String) throws { try manager.removeItem(at: url(path)) }
    @discardableResult func sync() async throws -> SyncEngine.Outcome { try await engine.sync() }
    /// Every file and folder, with contents.
    var tree: [String: String] {
        var result: [String: String] = [:]
        for case let path as String in manager.enumerator(atPath: folder.path)! {
            var isFolder: ObjCBool = false
            manager.fileExists(atPath: url(path).path, isDirectory: &isFolder)
            if !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { result[path] = isFolder.boolValue ? "/" : read(path) ?? "?" }
        }
        return result
    }
}

let first = try await signIn("Laptop"), second = try await signIn("Studio")
let organization = UUID.timeOrdered()
_ = try await first.createOrganization(organization, name: "Test Studio")

/// Two devices on a new workspace.
func pair() async throws -> (Device, Device) {
    let id = UUID.timeOrdered()
    let account = try await first.createWorkspace(id, in: organization, name: "Bible \(id)")
    check(account.workspace(id)?.name == "Bible \(id)", "the new workspace is listed")
    return (try Device("a", id, client: first), try Device("b", id, client: second))
}
func settle(_ devices: Device...) async throws { for _ in 0..<3 { for device in devices { try await device.sync() } } }

let seed = ProcessInfo.processInfo.environment["CATALOG_SYNC_SEED"].flatMap(UInt64.init)
func test(_ name: String, seeded: Bool = false, _ body: () async throws -> Void) async {
    if seed != nil, !seeded { return }
    do { try await body(); print("ok  \(name)") } catch { check(false, "\(name): \(error)") }
}

check(SyncHasher.hash(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256")
for size in [0, 55, 56, 64, 1000] {
    var portable = PortableSHA256()
    portable.update([UInt8](repeating: 7, count: size))
    check(portable.finish() == SyncHasher.hash(Data(repeating: 7, count: size)), "both SHA-256s agree at \(size)")
}

await test("files, folders, edits, moves and deletions reach the other device") {
    let (a, b) = try await pair()
    try a.write("Characters/Mara.md", "Mara\n"); try a.write("Characters/Sketches/one.txt", "1"); try a.write("empty.md", "")
    try manager.createDirectory(at: a.url("Drafts"), withIntermediateDirectories: true)
    try a.write(".hidden", "stays"); try a.write("Characters/.DS_Store", "stays")
    try await settle(a, b)
    check(a.tree == b.tree && b.tree.count == 6, "first sync: \(b.tree)")
    check(b.read(".hidden") == nil, "hidden files stay")
    try b.write("Characters/Mara.md", "Mara, 17\n"); try b.move("Characters", "Cast"); try b.remove("empty.md")
    try await settle(b, a)
    check(a.tree == b.tree && a.read("Cast/Mara.md") == "Mara, 17\n" && a.tree["empty.md"] == nil && a.tree["Characters"] == nil, "changes: \(a.tree)")
    // What a removed folder held that never synced goes with it, to the Trash.
    check(try await a.sync() == SyncEngine.Outcome(), "nothing more to do")
    // Two names swapped, and only the case of one changed.
    try a.write("x.md", "x"); try a.write("y.md", "y")
    try await settle(a, b)
    try a.move("x.md", "t"); try a.move("y.md", "x.md"); try a.move("t", "y.md"); try a.move("Drafts", "drafts")
    try await settle(a, b)
    check(b.read("x.md") == "y" && b.read("y.md") == "x" && b.tree["drafts"] == "/" && a.tree == b.tree, "swap: \(b.tree)")
}

await test("a file edited on both devices is merged, or both are kept") {
    let (a, b) = try await pair()
    try a.write("Script.md", "one\n\ntwo\n\nthree\n"); try a.write("art.bin", "v0")
    try await settle(a, b)
    try a.write("Script.md", "ONE\n\ntwo\n\nthree\n"); try a.write("art.bin", "from a")
    try b.write("Script.md", "one\n\ntwo\n\nTHREE\n"); try b.write("art.bin", "from b")
    try await settle(a, b)
    check(a.read("Script.md") == "ONE\n\ntwo\n\nTHREE\n" && a.tree == b.tree, "merged: \(a.tree) \(b.tree)")
    check(Set(a.tree.values).isSuperset(of: ["from a", "from b"]) && a.tree.count == 3, "both pictures: \(a.tree)")
}

await test("an edit beats a deletion, whichever side it's on") {
    let (a, b) = try await pair()
    try a.write("F/keep.md", "1"); try a.write("F/go.md", "1"); try a.write("G/keep.md", "1"); try a.write("G/go.md", "1")
    try await settle(a, b)
    try a.remove("F"); try b.write("F/keep.md", "2"); try b.remove("G"); try a.write("G/new.md", "n")
    try await settle(a, b)
    check(a.tree == b.tree && a.read("F/keep.md") == "2" && a.read("G/new.md") == "n", "edits kept: \(a.tree)")
    check(a.tree["F/go.md"] == nil && a.tree["G/go.md"] == nil, "the rest is gone: \(a.tree)")
}

await test("turning sync on for a folder two devices already have doesn't duplicate it") {
    let (a, b) = try await pair()
    for device in [a, b] { try device.write("Same/one.md", "same"); try device.write("two.md", "same") }
    try a.write("differs.md", "a"); try b.write("differs.md", "b")
    try await settle(a, b)
    check(a.tree == b.tree && a.tree.count == 5 && Set([a.read("differs.md"), a.read("differs 2.md")]) == ["a", "b"], "joined: \(a.tree)")
}

await test("folders moved into each other, and one name taken twice, settle") {
    let (a, b) = try await pair()
    try a.write("P/p.md", "p"); try a.write("Q/q.md", "q")
    try await settle(a, b)
    try a.move("P", "Q/P"); try b.move("Q", "P/Q"); try a.write("New.md", "a"); try b.write("new.md", "b")
    try await settle(a, b)
    check(a.tree == b.tree && Set(a.tree.values).isSuperset(of: ["p", "q", "a", "b"]), "settled: \(a.tree) \(b.tree)")
}

await test("emptying a folder asks first, and can be undone") {
    let (a, b) = try await pair()
    for index in 0..<8 { try a.write("n\(index).md", "\(index)") }
    try await settle(a, b)
    let full = a.tree
    for index in 0..<8 { try a.remove("n\(index).md") }
    do { try await a.sync(); check(false, "should ask") } catch SyncError.manyDeletions(let count) { check(count == 8, "counted") }
    try await b.sync()
    check(b.tree == full, "the other device keeps everything meanwhile")
    try await a.engine.restoreDeletions()
    try await a.sync()
    check(a.tree == full, "restored: \(a.tree)")
    for index in 0..<8 { try a.remove("n\(index).md") }
    await a.engine.approveDeletions(8)
    try await settle(a, b)
    check(b.tree.isEmpty, "removed everywhere once confirmed")
    check(try manager.contentsOfDirectory(atPath: b.removed.path).count == 8, "removed files went to the Trash")
    try manager.moveItem(at: a.folder, to: a.folder.appendingPathExtension("away"))
    do { try await a.sync(); check(false, "should stop") } catch SyncError.folderMissing {}
}

await test("a large file goes up in pieces and arrives whole") {
    let (a, b) = try await pair()
    var data = Data(count: 0)
    for index in 0..<3 { data += Data(repeating: UInt8(index), count: CloudWorkspace.chunkSize) }
    data += Data("tail".utf8)
    try data.write(to: a.url("reel.mov"))
    try await settle(a, b)
    check(try Data(contentsOf: b.url("reel.mov")) == data, "same bytes")
}

if live == nil {
    await test("a lost reply, a crash or a failure anywhere never duplicates or loses anything") {
        // Every request in turn fails, or succeeds without the client hearing.
        for lost in [false, true] {
            for step in 0..<40 {
                let (a, b) = try await pair()
                try a.write("S/one.md", "1\n\n2\n"); try a.write("pic.bin", "0")
                try await settle(a, b)
                try b.write("S/one.md", "1\n\n2b\n"); try b.write("pic.bin", "b"); try await b.sync()
                try a.write("S/one.md", "1a\n\n2\n"); try a.write("pic.bin", "a"); try a.write("S/new.md", "n")
                var count = 0
                cloud.interfere = { _, _ in count += 1; return count == step + 1 ? (lost ? .loseReply : .fail(503)) : nil }
                _ = try? await a.sync()
                cloud.interfere = nil
                if count <= step { break }
                let engine = try a.relaunched() // as if it had quit there
                for _ in 0..<3 { _ = try await engine.sync(); try await b.sync() }
                check(a.tree == b.tree && a.tree.count == 5 && a.read("S/one.md") == "1a\n\n2b\n"
                      && Set(a.tree.values) == ["/", "1a\n\n2b\n", "n", "a", "b"], "step \(step), lost \(lost): \(a.tree) \(b.tree)")
            }
        }
    }
}

await test("devices changing things at random always end up the same", seeded: true) {
    /// SplitMix64; CATALOG_SYNC_SEED repeats a failed run's choices (only this test runs).
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
    let seed = seed ?? .random(in: 0...UInt64.max)
    var random = Seeded(state: seed)
    for round in 0..<(live == nil ? 60 : 8) {
        let (a, b) = try await pair()
        for turn in 0..<12 {
            let device = Bool.random(using: &random) ? a : b
            for _ in 0..<4 {
                let tree = device.tree
                let files = tree.filter { $0.value != "/" }.keys.sorted(), folders = [""] + tree.filter { $0.value == "/" }.keys.sorted().map { $0 + "/" }
                let into = folders.randomElement(using: &random)! + ["a", "b", "c", "A"].randomElement(using: &random)!
                func exists(_ path: String) -> Bool { manager.fileExists(atPath: device.url(path).path) }
                switch Int.random(in: 0..<10, using: &random) {
                case 0..<4: if !exists(into + ".bin") { let text = "\(round)-\(turn)-\(UUID())"; try device.write(into + ".bin", text) }
                case 4: if !exists(into) { try manager.createDirectory(at: device.url(into), withIntermediateDirectories: false) }
                case 5: if let file = files.randomElement(using: &random) { let text = "\(round)-\(turn)-\(UUID())"; try device.write(file, text) }
                case 6..<8: if let from = files.randomElement(using: &random), !exists(into + ".bin") { try device.move(from, into + ".bin") }
                case 8: if let from = folders.randomElement(using: &random), from != "", !into.hasPrefix(from), !exists(into) { try? device.move(String(from.dropLast()), into) }
                default: if let file = files.randomElement(using: &random) { try device.remove(file) }
                }
            }
            if Bool.random(using: &random) { await device.engine.approveDeletions(1000); try await device.sync() }
        }
        for device in [a, b, a, b, a, b] { await device.engine.approveDeletions(1000); try await device.sync() }
        check(a.tree == b.tree, "seed \(seed), round \(round) differs:\n\(a.tree.keys.sorted())\n\(b.tree.keys.sorted())")
        check(try await a.sync() == SyncEngine.Outcome(), "seed \(seed), round \(round) is quiet")
    }
}

try? manager.removeItem(at: scratch)
print("sync: all passed\(live == nil ? "" : " against \(base)")")
