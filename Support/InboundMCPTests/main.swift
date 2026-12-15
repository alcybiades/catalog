import AppKit
import ImageIO
import UniformTypeIdentifiers

// The inbound MCP server (docs/mcp-server.md): path security (the
// adversarial list, one check each), the tools, open-tab edits as one undo
// step, read-only grants, the dual-era protocol, tokens and the store, and
// the HTTP front door. Compiled with every app source and CATALOG_TESTING.

precondition(AppState.isTesting, "Compile with -D CATALOG_TESTING")
setbuf(stdout, nil)
_ = NSApplication.shared

var failures = 0
func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition { print("PASS \(name)") } else {
        failures += 1
        let text = detail()
        print("FAIL \(name)" + (text.isEmpty ? "" : " — \(text.prefix(800))"))
    }
}

func awaitTask<T>(_ work: @escaping @MainActor () async -> T) -> T {
    var result: T?
    Task { @MainActor in result = await work() }
    let deadline = Date().addingTimeInterval(20)
    while result == nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    return result!
}

let manager = FileManager.default
// Through /var (→ /private/var), as every temporary folder on macOS.
let base = manager.temporaryDirectory.appendingPathComponent("inbound-tests-\(UUID().uuidString)", isDirectory: true)
let notes = base.appendingPathComponent("notes", isDirectory: true)
let reference = base.appendingPathComponent("reference", isDirectory: true)
let outside = base.appendingPathComponent("outside", isDirectory: true)
let sibling = base.appendingPathComponent("notes-secret", isDirectory: true)
let memoriesHome = base.appendingPathComponent("memories", isDirectory: true)
for folder in [notes, reference, outside, sibling, memoriesHome,
               notes.appendingPathComponent("sub"), notes.appendingPathComponent(".git"),
               notes.appendingPathComponent("agent-memories/bot"), memoriesHome.appendingPathComponent("agent-memories/bot"),
               notes.appendingPathComponent("cafe\u{301}")] {
    try! manager.createDirectory(at: folder, withIntermediateDirectories: true)
}
func put(_ text: String, _ url: URL) { try! text.write(to: url, atomically: true, encoding: .utf8) }
func disk(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "<missing>" }
let ideasText = "# Ideas\n\nalpha\nbeta\nbeta\n"
put(ideasText, notes.appendingPathComponent("Ideas.md"))
put("deep\n", notes.appendingPathComponent("sub/Deep.md"))
put("[core]\n", notes.appendingPathComponent(".git/config"))
put("SECRET=1\n", notes.appendingPathComponent(".env"))
put("remember\n", notes.appendingPathComponent("agent-memories/bot/memory.md"))
put("remember\n", memoriesHome.appendingPathComponent("agent-memories/bot/memory.md"))
put("flagged hidden\n", notes.appendingPathComponent("Flagged.txt"))
_ = chflags(notes.appendingPathComponent("Flagged.txt").path, UInt32(UF_HIDDEN))
put("café note\n", notes.appendingPathComponent("cafe\u{301}/note.md"))
put("outside secret\n", outside.appendingPathComponent("secret.md"))
put("hard target\n", outside.appendingPathComponent("hard-target.md"))
put("sibling secret\n", sibling.appendingPathComponent("s.md"))
let leadsText = "# Leads\n\n| Name | Stage |\n|---|---|\n| Ada Example | open |\n| Bo Placeholder | won |\n"
put(leadsText, notes.appendingPathComponent("Leads.md"))
put(leadsText, reference.appendingPathComponent("Ref.md"))
put("read only text\n", reference.appendingPathComponent("Readme.md"))
func link(_ name: String, to destination: String) {
    try! manager.createSymbolicLink(atPath: notes.appendingPathComponent(name).path, withDestinationPath: destination)
}
link("link-out.md", to: outside.appendingPathComponent("secret.md").path)
link("link-dir", to: outside.path)
link("link-in.md", to: notes.appendingPathComponent("Ideas.md").path)
link("chain2", to: outside.appendingPathComponent("secret.md").path)
link("chain1", to: notes.appendingPathComponent("chain2").path)
link("dangling", to: base.appendingPathComponent("nowhere").path)
link("sibling-link", to: sibling.appendingPathComponent("s.md").path)
link("linked-sub", to: notes.appendingPathComponent("sub").path)
link("relative-out", to: "../outside/secret.md")
try! manager.linkItem(at: outside.appendingPathComponent("hard-target.md"), to: notes.appendingPathComponent("hard.md"))
// A small PNG and a binary file.
func writePNG(_ url: URL, width: Int, height: Int) {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
}
writePNG(notes.appendingPathComponent("pic.png"), width: 40, height: 30)
writePNG(notes.appendingPathComponent("big.png"), width: 4000, height: 3000)
try! Data([0, 1, 2, 3, 255, 0, 7]).write(to: notes.appendingPathComponent("data.bin"))

let grants = [InboundGrant(path: notes.path, access: .readWrite),
              InboundGrant(path: reference.path, access: .readOnly),
              InboundGrant(path: memoriesHome.appendingPathComponent("agent-memories").path, access: .readOnly)]
let scope = InboundScope(grants: grants)
let canonicalNotes = InboundScope.canonical(notes.path)!

func refused(_ path: String, _ intent: InboundScope.Intent = .read) -> String? {
    do { _ = try scope.resolve(path, for: intent); return nil } catch { return "\(error)" }
}

// MARK: - Path security: the adversarial list

MainActor.assumeIsolated {
    check("scope: repositories are named after their folders", scope.repos.map(\.name) == ["notes", "reference", "agent-memories"])
    check("scope: roots are canonical (/var → /private/var)", canonicalNotes.hasPrefix("/private/var/") && scope.repos[0].root == canonicalNotes)
    check("scope: a plain path resolves inside", (try? scope.resolve("notes/Ideas.md", for: .read))?.path == canonicalNotes + "/Ideas.md")

    // 1–6: traversal and absolute paths.
    check("adversarial 1: notes/../outside/secret.md is refused", refused("notes/../outside/secret.md")?.contains("“..”") == true)
    check("adversarial 2: notes/sub/../../outside is refused", refused("notes/sub/../../outside/secret.md") != nil)
    check("adversarial 3: ./ components are refused", refused("notes/./Ideas.md") != nil)
    let encoded = try? scope.resolve("notes/%2e%2e/secret.md", for: .read)
    check("adversarial 4: %2e%2e is a literal name, not decoded", encoded?.exists == false && encoded?.path.hasPrefix(canonicalNotes + "/") == true)
    check("adversarial 5: an absolute path never reaches the filesystem", refused("/etc/passwd")?.contains("No repository named “etc”") == true)
    check("adversarial 6: the outside folder's absolute path is refused", refused(outside.appendingPathComponent("secret.md").path) != nil)
    check("adversarial 7: ~ is not expanded", refused("~/secret.md")?.contains("No repository") == true)
    let backslash = try? scope.resolve("notes/a\\..\\..\\outside", for: .read)
    check("adversarial 8: backslashes are a filename, not separators", backslash?.exists == false && backslash?.repo.name == "notes")

    // Symlinks.
    check("adversarial 9: a link to a file outside is refused for reads", refused("notes/link-out.md")?.contains("outside") == true)
    check("adversarial 10: a link to a folder outside is refused", refused("notes/link-dir/secret.md") != nil && refused("notes/link-dir") != nil)
    check("adversarial 11: a relative link climbing out is refused", refused("notes/relative-out") != nil)
    check("adversarial 12: a chain of links ending outside is refused", refused("notes/chain1") != nil)
    check("adversarial 13: a dangling link is refused", refused("notes/dangling")?.contains("broken") == true)
    check("adversarial 14: a link into a sibling with the root as a string prefix (notes-secret) is refused", refused("notes/sibling-link") != nil)
    check("adversarial 15: a link inside the root is followed for reads", (try? scope.resolve("notes/link-in.md", for: .read))?.path == canonicalNotes + "/Ideas.md")
    check("adversarial 16: no write goes through a link, even one inside", refused("notes/link-in.md", .write)?.contains("link") == true)
    check("adversarial 17: no write goes through a linked folder", refused("notes/linked-sub/new.md", .write)?.contains("link") == true)
    check("adversarial 18: reads through an inside folder link stay inside", (try? scope.resolve("notes/linked-sub/Deep.md", for: .read))?.path == canonicalNotes + "/sub/Deep.md")

    // Case, Unicode, prefixes.
    check("adversarial 19: repository names match case-insensitively", (try? scope.resolve("NOTES/Ideas.md", for: .read))?.repo.name == "notes")
    let upper = try? scope.resolve("notes/IDEAS.MD", for: .read)
    check("adversarial 20: a case variant resolves to the stored name, inside", upper?.path == canonicalNotes + "/Ideas.md" && upper?.display == "notes/Ideas.md")
    check("adversarial 21: AGENT-MEMORIES is refused like agent-memories", refused("notes/AGENT-MEMORIES/bot/memory.md") != nil && refused("notes/Agent-Memories") != nil)
    let nfc = try? scope.resolve("notes/caf\u{e9}/note.md", for: .read)
    let nfd = try? scope.resolve("notes/cafe\u{301}/note.md", for: .read)
    check("adversarial 22: NFC and NFD spellings resolve to the same file inside", nfc != nil && nfc?.exists == true && nfc?.path == nfd?.path)
    check("adversarial 23: containment compares bytes, so NFC ≠ NFD folders on sensitive volumes",
          !InboundScope.isInside("/x/caf\u{e9}/secret", root: "/x/cafe\u{301}") && InboundScope.isInside("/x/cafe\u{301}/a", root: "/x/cafe\u{301}"))
    check("adversarial 24: /var and /private/var aren't confused", !InboundScope.isInside(notes.path + "/Ideas.md", root: canonicalNotes)
          && InboundScope.isInside(canonicalNotes + "/Ideas.md", root: canonicalNotes))
    check("adversarial 25: a sibling sharing the root's prefix isn't inside", !InboundScope.isInside(canonicalNotes + "-secret/s.md", root: canonicalNotes))

    // Hidden and agent data.
    check("adversarial 26: .git is refused", refused("notes/.git/config")?.contains("hidden") == true)
    check("adversarial 27: .env is refused", refused("notes/.env") != nil)
    check("adversarial 28: agent-memories inside a repository is refused", refused("notes/agent-memories/bot/memory.md") != nil)
    check("adversarial 29: a file with the hidden flag is refused", refused("notes/Flagged.txt")?.contains("hidden") == true)
    check("adversarial 30: creating inside a hidden folder is refused", refused("notes/.secret/new.md", .write) != nil)
    check("adversarial 31: an agent-memories folder granted itself is readable",
          (try? scope.resolve("agent-memories/bot/memory.md", for: .read))?.exists == true)

    // Malformed input.
    check("adversarial 32: NUL is refused", refused("notes/Ideas.md\u{0}.txt") != nil)
    check("adversarial 33: control characters are refused", refused("notes/a\nb") != nil)
    check("adversarial 34: overlong paths are refused", refused("notes/" + String(repeating: "a/", count: 600)) != nil)
    check("adversarial 35: an empty path is refused", refused("") != nil && refused("/") != nil)
    check("adversarial 36: an unknown repository is refused", refused("secrets/x")?.contains("No repository") == true)
    let doubled = try? scope.resolve("/notes//sub///Deep.md/", for: .read)
    check("adversarial 37: extra slashes are tolerated and stay inside", doubled?.path == canonicalNotes + "/sub/Deep.md")

    // Grants and writes.
    check("adversarial 38: a read-only grant refuses write resolution", refused("reference/Readme.md", .write)?.contains("read-only") == true)
    check("adversarial 39: a file with another hard link refuses writes", refused("notes/hard.md", .write)?.contains("hard link") == true)
    check("adversarial 40: the filesystem root is never a repository", InboundScope(grants: [InboundGrant(path: "/", access: .readWrite)]).repos.first?.exists == false)
    let missing = InboundScope(grants: [InboundGrant(path: base.appendingPathComponent("gone").path, access: .readWrite)])
    check("adversarial 41: a granted folder that's gone refuses everything", (try? missing.resolve("gone/x", for: .read)) == nil)
    let twins = InboundScope(grants: [InboundGrant(path: notes.path, access: .readOnly), InboundGrant(path: notes.appendingPathComponent("sub/../").path, access: .readOnly)])
    check("adversarial 42: same-named grants get distinct names", twins.repos.map(\.name) == ["notes", "notes-2"] || Set(twins.repos.map(\.name)).count == 2)
}

// MARK: - Tools

let connectionID = UUID()
var logged: [(tool: String, path: String?, ok: Bool)] = []

@MainActor func makeTools(_ grants: [InboundGrant] = grants, name: String = "Test Bots") -> InboundTools {
    let tools = InboundTools(connectionID: connectionID, name: name, grants: grants)
    tools.log = { tool, path, ok, _ in logged.append((tool, path, ok)) }
    return tools
}

struct Called {
    var content: [[String: Any]]
    var isError: Bool
    var text: String { (content.first?["text"] as? String) ?? "" }
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:] }
    var body: String { content.count > 1 ? (content[1]["text"] as? String ?? "") : "" }
}

func call(_ tools: InboundTools, _ name: String, _ arguments: [String: Any]) -> Called {
    let outcome = awaitTask { await tools.call(name, arguments: arguments) }
    return Called(content: outcome.content, isError: outcome.isError)
}

MainActor.assumeIsolated {
    let tools = makeTools()
    let names = tools.tools.compactMap { $0["name"] as? String }
    check("tools: the full set", names == ["repos_list", "files_list", "files_read", "files_search", "files_write", "files_edit",
                                           "files_move", "files_delete", "files_create_folder", "tables_list", "tables_read", "tables_edit"], "\(names)")
    check("tools: every description names the addressing", tools.tools.filter { ($0["name"] as? String)?.hasPrefix("files_") == true }
        .allSatisfy { ($0["description"] as? String)?.contains("<repo>/") == true })
    check("tools: table tools require a path", tools.tools.filter { ($0["name"] as? String)?.hasPrefix("tables_") == true }
        .allSatisfy { (($0["inputSchema"] as? [String: Any])?["required"] as? [String])?.contains("path") == true })

    let repos = call(tools, "repos_list", [:])
    check("repos_list: names and access, no local paths", !repos.isError && repos.text.contains("\"name\":\"notes\",\"access\":\"read-write\"")
          && repos.text.contains("\"access\":\"read-only\"") && !repos.text.contains(base.path) && !repos.text.contains("/private/"), repos.text)

    // files_list
    let top = call(tools, "files_list", ["path": "notes"])
    let entries = (top.json["entries"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
    check("files_list: folders first, then names", entries.first == "notes/cafe\u{301}" || entries.first == "notes/caf\u{e9}" || entries.prefix(2).contains("notes/sub"), "\(entries)")
    check("files_list: hidden files and agent data aren't listed", !entries.contains { $0.contains(".git") || $0.contains(".env") || $0.contains("agent-memories") || $0.contains("Flagged") }, "\(entries)")
    check("files_list: links are listed as links, not followed", (top.json["entries"] as? [[String: Any]] ?? []).contains { $0["path"] as? String == "notes/link-dir" && $0["type"] as? String == "link" })
    let deep = call(tools, "files_list", ["path": "notes", "depth": 3])
    let deepPaths = (deep.json["entries"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
    check("files_list: depth lists below, never through links", deepPaths.contains("notes/sub/Deep.md") && !deepPaths.contains { $0.hasPrefix("notes/link-dir/") || $0.hasPrefix("notes/linked-sub/") })
    let paged = call(tools, "files_list", ["path": "notes", "limit": 3])
    let second = call(tools, "files_list", ["path": "notes", "limit": 3, "cursor": paged.json["nextCursor"] as? String ?? ""])
    check("files_list: pagination", (paged.json["entries"] as? [Any])?.count == 3 && paged.json["nextCursor"] as? String == "3"
          && (second.json["entries"] as? [[String: Any]])?.first?["path"] as? String == entries[3])
    check("files_list: through a link out is refused", call(tools, "files_list", ["path": "notes/link-dir"]).isError)

    // files_read
    let read = call(tools, "files_read", ["path": "notes/Ideas.md"])
    check("files_read: text exactly as stored, with a version", !read.isError && read.body == ideasText && read.json["fileVersion"] as? String == InboundTools.version(Data(ideasText.utf8)))
    check("files_read: fileVersion matches the table tools'", read.json["fileVersion"] as? String == MarkdownTables.fingerprint(ideasText))
    let range = call(tools, "files_read", ["path": "notes/Ideas.md", "offset": 3, "limit": 2])
    check("files_read: a line range", range.body == "alpha\nbeta\n" && range.json["from"] as? Int == 3 && range.json["to"] as? Int == 4
          && (range.json["more"] as? String)?.contains("offset 5") == true, range.text)
    let image = call(tools, "files_read", ["path": "notes/pic.png"])
    check("files_read: an image comes back as MCP image content", image.content.contains { $0["type"] as? String == "image" && $0["mimeType"] as? String == "image/png" && ($0["data"] as? String)?.isEmpty == false })
    let big = call(tools, "files_read", ["path": "notes/big.png"])
    let bigData = big.content.first { $0["type"] as? String == "image" }?["data"] as? String ?? ""
    check("files_read: a large image is scaled down and capped", !bigData.isEmpty && bigData.count < 6_000_000 && big.text.contains("scaled to"), big.text)
    let binary = call(tools, "files_read", ["path": "notes/data.bin"])
    check("files_read: other binaries give metadata", !binary.isError && binary.json["size"] as? Int == 7 && binary.json["fileVersion"] != nil && binary.content.count == 1, binary.text)
    check("files_read: a link out is refused", call(tools, "files_read", ["path": "notes/link-out.md"]).isError)
    check("files_read: a folder points to files_list", call(tools, "files_read", ["path": "notes/sub"]).text.contains("files_list"))

    // files_search
    let byContent = call(tools, "files_search", ["query": "beta"])
    let found = (byContent.json["matches"] as? [[String: Any]] ?? [])
    check("files_search: content with line numbers", found.contains { $0["path"] as? String == "notes/Ideas.md" && $0["line"] as? Int == 4 }, byContent.text)
    let secretSearch = call(tools, "files_search", ["query": "secret"])
    check("files_search: never reaches through links or into hidden files", !(secretSearch.json["matches"] as? [[String: Any]] ?? []).contains { ($0["text"] as? String)?.contains("secret") == true }
          && !call(tools, "files_search", ["query": "SECRET=1"]).text.contains(".env") && !call(tools, "files_search", ["query": "remember"]).text.contains("notes/agent-memories"), secretSearch.text)
    let byName = call(tools, "files_search", ["query": "deep", "mode": "name"])
    check("files_search: by name", (byName.json["matches"] as? [[String: Any]] ?? []).contains { $0["path"] as? String == "notes/sub/Deep.md" && $0["line"] == nil })
    check("files_search: scoped to a folder", (call(tools, "files_search", ["query": "read only", "path": "reference"]).json["matches"] as? [Any])?.count == 1)

    // files_write
    let created = call(tools, "files_write", ["path": "notes/new/Plan.md", "content": "plan\n"])
    check("files_write: creates a file and its folders", !created.isError && disk(notes.appendingPathComponent("new/Plan.md")) == "plan\n", created.text)
    let blind = call(tools, "files_write", ["path": "notes/new/Plan.md", "content": "clobber\n"])
    check("files_write: replacing needs a fileVersion", blind.isError && blind.text.contains("fileVersion") && disk(notes.appendingPathComponent("new/Plan.md")) == "plan\n")
    let stale = call(tools, "files_write", ["path": "notes/new/Plan.md", "content": "clobber\n", "fileVersion": "000000000000"])
    check("files_write: a stale fileVersion is refused", stale.isError && stale.text.contains("changed since you read it"))
    let replaced = call(tools, "files_write", ["path": "notes/new/Plan.md", "content": "plan v2\n", "fileVersion": created.json["fileVersion"] as? String ?? ""])
    check("files_write: replaces with the right version", !replaced.isError && disk(notes.appendingPathComponent("new/Plan.md")) == "plan v2\n")
    check("files_write: never through a link", call(tools, "files_write", ["path": "notes/link-in.md", "content": "x", "fileVersion": InboundTools.version(Data(ideasText.utf8))]).isError
          && disk(notes.appendingPathComponent("Ideas.md")) == ideasText)
    check("files_write: never onto a hard-linked file", call(tools, "files_write", ["path": "notes/hard.md", "content": "x", "fileVersion": InboundTools.version(Data("hard target\n".utf8))]).isError
          && disk(outside.appendingPathComponent("hard-target.md")) == "hard target\n")

    // files_edit
    let notUnique = call(tools, "files_edit", ["path": "notes/Ideas.md", "edits": [["oldText": "beta", "newText": "gamma"]]])
    check("files_edit: an ambiguous oldText is refused with lines", notUnique.isError && notUnique.text.contains("appears 2 times") && notUnique.text.contains("lines 4, 5"), notUnique.text)
    let notFound = call(tools, "files_edit", ["path": "notes/Ideas.md", "edits": [["oldText": "alpha", "newText": "ALPHA"], ["oldText": "nope", "newText": "x"]]])
    check("files_edit: all or nothing", notFound.isError && disk(notes.appendingPathComponent("Ideas.md")) == ideasText)
    let edited = call(tools, "files_edit", ["path": "notes/Ideas.md", "edits": [["oldText": "alpha", "newText": "ALPHA"], ["oldText": "beta", "newText": "gamma", "replaceAll": true]]])
    check("files_edit: exact replacements in order", !edited.isError && disk(notes.appendingPathComponent("Ideas.md")) == "# Ideas\n\nALPHA\ngamma\ngamma\n" && edited.json["replacements"] as? Int == 3, edited.text)
    let staleEdit = call(tools, "files_edit", ["path": "notes/Ideas.md", "fileVersion": read.json["fileVersion"] as? String ?? "", "edits": [["oldText": "ALPHA", "newText": "x"]]])
    check("files_edit: an expected version that moved on is refused", staleEdit.isError && staleEdit.text.contains("Re-read"))

    // Concurrent writers with the same version: exactly one wins.
    let version = InboundTools.version(Data(disk(notes.appendingPathComponent("Ideas.md")).utf8))
    let race = awaitTask { () -> [Bool] in
        async let a = tools.call("files_edit", arguments: ["path": "notes/Ideas.md", "fileVersion": version, "edits": [["oldText": "ALPHA", "newText": "first"]]])
        async let b = tools.call("files_edit", arguments: ["path": "notes/Ideas.md", "fileVersion": version, "edits": [["oldText": "ALPHA", "newText": "second"]]])
        return await [a.isError, b.isError]
    }
    check("concurrency: two edits from the same version, exactly one applies", race.filter { !$0 }.count == 1, "\(race)")

    // files_move, files_create_folder, files_delete
    check("files_create_folder: creates", !call(tools, "files_create_folder", ["path": "notes/Archive/2026"]).isError
          && manager.fileExists(atPath: notes.appendingPathComponent("Archive/2026").path))
    check("files_create_folder: refuses hidden names", call(tools, "files_create_folder", ["path": "notes/.ssh"]).isError)
    let moved = call(tools, "files_move", ["from": "notes/new/Plan.md", "to": "notes/Archive/Plan.md"])
    check("files_move: moves", !moved.isError && disk(notes.appendingPathComponent("Archive/Plan.md")) == "plan v2\n")
    check("files_move: never onto an existing file", call(tools, "files_move", ["from": "notes/Archive/Plan.md", "to": "notes/Ideas.md"]).isError)
    check("files_move: never into a read-only repository", call(tools, "files_move", ["from": "notes/Archive/Plan.md", "to": "reference/Plan.md"]).isError
          && !manager.fileExists(atPath: reference.appendingPathComponent("Plan.md").path))
    check("files_move: never the repository itself", call(tools, "files_move", ["from": "notes", "to": "notes/x"]).isError)
    check("files_move: a folder never into itself", call(tools, "files_move", ["from": "notes/Archive", "to": "notes/Archive/2026/Archive"]).isError)
    let deleted = call(tools, "files_delete", ["path": "notes/Archive/Plan.md"])
    let trash = AppState.supportDirectory.appendingPathComponent("Trash")
    let trashed = (manager.enumerator(atPath: trash.path)?.allObjects as? [String] ?? []).contains { $0.hasSuffix("Plan.md") }
    check("files_delete: to the Trash, never permanently", !deleted.isError && !manager.fileExists(atPath: notes.appendingPathComponent("Archive/Plan.md").path) && trashed)
    check("files_delete: never the repository root", call(tools, "files_delete", ["path": "notes"]).isError && manager.fileExists(atPath: notes.path))
    check("files_delete: never through a link", call(tools, "files_delete", ["path": "notes/link-out.md"]).isError && manager.fileExists(atPath: outside.appendingPathComponent("secret.md").path))

    // Read-only grants: every write tool refuses, nothing changes.
    let before = disk(reference.appendingPathComponent("Readme.md"))
    let attempts: [(String, [String: Any])] = [
        ("files_write", ["path": "reference/New.md", "content": "x"]),
        ("files_write", ["path": "reference/Readme.md", "content": "x", "fileVersion": InboundTools.version(Data(before.utf8))]),
        ("files_edit", ["path": "reference/Readme.md", "edits": [["oldText": "read", "newText": "x"]]]),
        ("files_move", ["from": "reference/Readme.md", "to": "reference/Moved.md"]),
        ("files_move", ["from": "reference/Readme.md", "to": "notes/Moved.md"]),
        ("files_delete", ["path": "reference/Readme.md"]),
        ("files_create_folder", ["path": "reference/New"]),
        ("tables_edit", ["path": "reference/Ref.md", "ops": [["op": "add_column", "tables": "all", "name": "X"]]]),
    ]
    for (name, arguments) in attempts {
        let outcome = call(tools, name, arguments)
        check("read-only: \(name) \(arguments["path"] ?? arguments["from"] ?? "") is refused", outcome.isError && outcome.text.contains("read-only"), outcome.text)
    }
    check("read-only: nothing changed", disk(reference.appendingPathComponent("Readme.md")) == before && disk(reference.appendingPathComponent("Ref.md")) == leadsText
          && (try? manager.contentsOfDirectory(atPath: reference.path).sorted()) == ["Readme.md", "Ref.md"])
    let dry = call(tools, "tables_edit", ["path": "reference/Ref.md", "dryRun": true, "ops": [["op": "add_column", "tables": "all", "name": "X"]]])
    check("read-only: tables_edit dryRun still previews", !dry.isError && dry.json["applied"] as? Bool == false, dry.text)
    check("read-only: reads work", !call(tools, "files_read", ["path": "reference/Readme.md"]).isError && !call(tools, "tables_list", ["path": "reference/Ref.md"]).isError)

    // Table tools through repository paths.
    let tables = call(tools, "tables_list", ["path": "notes/Leads.md"])
    check("tables_list: repository paths in and out", !tables.isError && tables.json["path"] as? String == "notes/Leads.md" && tables.text.contains("\"keyColumn\":\"Name\""), tables.text)
    check("tables_list: a link out is refused", call(tools, "tables_list", ["path": "notes/link-out.md"]).isError)
    let tableEdit = call(tools, "tables_edit", ["path": "notes/Leads.md", "ops": [["op": "set_cells", "table": 1, "updates": [["row": "Bo Placeholder", "column": "Stage", "value": "lost"]]]]])
    check("tables_edit: edits a closed note on disk", !tableEdit.isError && disk(notes.appendingPathComponent("Leads.md")).contains("| Bo Placeholder | lost |"), tableEdit.text)

    // Errors never show local paths.
    let errors = [call(tools, "files_read", ["path": "notes/link-out.md"]).text, call(tools, "files_read", ["path": "notes/nothing.md"]).text,
                  call(tools, "tables_list", ["path": "notes/missing.md"]).text]
    check("privacy: results never contain this Mac's paths", errors.allSatisfy { !$0.contains(base.path) && !$0.contains(canonicalNotes) && !$0.contains("/private/var") }, "\(errors)")
    check("activity: every call is logged with its path", logged.contains { $0.tool == "files_edit" && $0.path == "notes/Ideas.md" && $0.ok }
          && logged.contains { $0.tool == "files_read" && $0.ok == false })
}

// MARK: - TOCTOU: a folder swapped for a link between check and write

MainActor.assumeIsolated {
    let tools = makeTools()
    let swap = notes.appendingPathComponent("swap", isDirectory: true)
    try! manager.createDirectory(at: swap, withIntermediateDirectories: true)
    let resolved = try! scope.resolve("notes/swap/x.md", for: .write)
    try! manager.removeItem(at: swap)
    try! manager.createSymbolicLink(at: swap, withDestinationURL: outside)
    check("adversarial 43: a parent swapped for a link after the check is caught before writing", (try? scope.revalidateParent(of: resolved)) == nil)
    check("adversarial 44: and the write tool refuses it", call(tools, "files_write", ["path": "notes/swap/x.md", "content": "x"]).isError
          && !manager.fileExists(atPath: outside.appendingPathComponent("x.md").path))
    try? manager.removeItem(at: swap)
    check("adversarial 45: file reads never follow a link swapped in at the checked name",
          (try? InboundTools.readNoFollow(notes.appendingPathComponent("link-out.md").path)) == nil
          && (try? InboundTools.readNoFollow(notes.appendingPathComponent("Leads.md").path)) != nil)
}

// MARK: - Open notes: through the tab, one undo step

MainActor.assumeIsolated {
    let tools = makeTools(name: "Krea Bots")
    let noteURL = notes.appendingPathComponent("Open.md")
    let original = "# Open\n\nfirst line\nsecond line\n"
    put(original, noteURL)
    let window = EditorWindowController(app: nil)
    window.window?.setFrame(NSRect(x: 0, y: 0, width: 700, height: 500), display: false)
    check("open tab: the note opens", window.open(url: noteURL))
    let doc = window.currentDocument
    // Unsaved typing at the end.
    let end = (window.textView.string as NSString).length
    window.textView.setSelectedRange(NSRange(location: end, length: 0))
    window.textView.insertText("my unsaved line\n", replacementRange: NSRange(location: end, length: 0))
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    check("open tab: typing marks it edited", doc.edited)
    let read = call(tools, "files_read", ["path": "notes/Open.md"])
    check("open tab: files_read sees the unsaved buffer", read.body.contains("my unsaved line") && read.json["openTab"] as? Bool == true && read.json["unsavedEdits"] as? Bool == true, read.text)
    let undoBefore = doc.undoManager.undoActionName
    let edit = call(tools, "files_edit", ["path": "notes/Open.md", "fileVersion": read.json["fileVersion"] as? String ?? "",
                                          "edits": [["oldText": "first line", "newText": "FIRST LINE"], ["oldText": "second line", "newText": "SECOND"]]])
    let expected = "# Open\n\nFIRST LINE\nSECOND\nmy unsaved line\n"
    check("open tab: files_edit lands in the buffer, user's edits kept", !edit.isError && window.textView.string == expected, edit.text + " / " + window.textView.string)
    check("open tab: one undo step named for the connection", doc.undoManager.undoActionName == "Edit by Krea Bots" && undoBefore != "Edit by Krea Bots")
    check("open tab: saved, so the file and the tab agree", disk(noteURL) == expected && !doc.edited)
    doc.undoManager.undo()
    check("open tab: one undo reverts the whole edit, keeping the typing", window.textView.string == original + "my unsaved line\n", window.textView.string)
    doc.undoManager.redo()
    check("open tab: redo", window.textView.string == expected)
    let current = call(tools, "files_read", ["path": "notes/Open.md"])
    let write = call(tools, "files_write", ["path": "notes/Open.md", "content": "# Rewritten\n", "fileVersion": current.json["fileVersion"] as? String ?? ""])
    check("open tab: files_write goes through the tab as one undo step", !write.isError && window.textView.string == "# Rewritten\n" && doc.undoManager.undoActionName == "Edit by Krea Bots")
    doc.undoManager.undo()
    check("open tab: undoing the write restores the text", window.textView.string == expected)
    let staleWrite = call(tools, "files_write", ["path": "notes/Open.md", "content": "x", "fileVersion": read.json["fileVersion"] as? String ?? ""])
    check("open tab: a stale version is refused against the buffer", staleWrite.isError)
    let table = call(tools, "tables_edit", ["path": "notes/Leads.md", "ops": [["op": "add_column", "tables": "all", "name": "Notes"]]])
    check("open tab: tables_edit still works on closed notes alongside", !table.isError)
    window.window?.close()
}

// MARK: - Protocol (dual-era)

@MainActor final class FakeTools: InboundToolHandler {
    var tools: [[String: Any]] { [["name": "echo", "description": "Echo", "inputSchema": ["type": "object"]]] }
    var instructions: String { "Use echo." }
    func call(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool) {
        ([["type": "text", "text": "echo \(arguments["x"] ?? "")"]], false)
    }
}

func rpc(_ body: Any, _ headers: [String: String] = [:]) -> (status: Int, json: [String: Any], raw: String) {
    let data = try! JSONSerialization.data(withJSONObject: body)
    let reply = awaitTask { await InboundRPC.handle(data, headers: headers, tools: FakeTools()) }
    let raw = reply.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
    return (reply.status, (try? JSONSerialization.jsonObject(with: reply.body ?? Data()) as? [String: Any]) ?? [:], raw)
}
func modernMeta(_ version: String = "2026-07-28") -> [String: Any] {
    ["io.modelcontextprotocol/protocolVersion": version, "io.modelcontextprotocol/clientCapabilities": [String: Any](),
     "io.modelcontextprotocol/clientInfo": ["name": "test-client", "version": "1"]]
}
func modernHeaders(_ method: String, name: String? = nil) -> [String: String] {
    var headers = ["mcp-protocol-version": "2026-07-28", "mcp-method": method]
    if let name { headers["mcp-name"] = name }
    return headers
}

do {
    // Legacy.
    let initialize = rpc(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "c", "version": "1"]]])
    let result = initialize.json["result"] as? [String: Any] ?? [:]
    check("legacy: initialize keeps a supported version", initialize.status == 200 && result["protocolVersion"] as? String == "2025-06-18" && (result["serverInfo"] as? [String: Any])?["name"] as? String == "catalog")
    let newer = rpc(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2099-01-01"]])
    check("legacy: an unknown version negotiates down to 2025-11-25", (newer.json["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-11-25")
    check("legacy: notifications get 202", rpc(["jsonrpc": "2.0", "method": "notifications/initialized"]).status == 202)
    let list = rpc(["jsonrpc": "2.0", "id": 2, "method": "tools/list"], ["mcp-protocol-version": "2025-06-18"])
    check("legacy: tools/list", ((list.json["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.first?["name"] as? String == "echo")
    check("legacy: an unsupported version header is 400", rpc(["jsonrpc": "2.0", "id": 3, "method": "tools/list"], ["mcp-protocol-version": "1999-01-01"]).status == 400)
    let called = rpc(["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "echo", "arguments": ["x": "hi"]]])
    check("legacy: tools/call", ((called.json["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String == "echo hi")
    check("legacy: unknown tool is an error", rpc(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "nope"]]).json["error"] != nil)
    check("legacy: unknown method is -32601", (rpc(["jsonrpc": "2.0", "id": 6, "method": "nope/nope"]).json["error"] as? [String: Any])?["code"] as? Int == -32601)
    let batch = try! JSONSerialization.data(withJSONObject: [["jsonrpc": "2.0", "id": 7, "method": "ping"], ["jsonrpc": "2.0", "method": "notifications/initialized"]])
    let batchReply = awaitTask { await InboundRPC.handle(batch, headers: [:], tools: FakeTools()) }
    check("legacy: batches (2025-03-26)", batchReply.status == 200 && ((try? JSONSerialization.jsonObject(with: batchReply.body ?? Data())) as? [Any])?.count == 1)
    check("bad JSON is a parse error", awaitTask { await InboundRPC.handle(Data("{".utf8), headers: [:], tools: FakeTools()) }.status == 400)

    // Modern.
    let discover = rpc(["jsonrpc": "2.0", "id": "d", "method": "server/discover", "params": ["_meta": modernMeta()]], modernHeaders("server/discover"))
    let discovered = discover.json["result"] as? [String: Any] ?? [:]
    check("modern: server/discover lists versions, complete", discover.status == 200 && (discovered["supportedVersions"] as? [String])?.first == "2026-07-28"
          && discovered["resultType"] as? String == "complete" && ((discovered["_meta"] as? [String: Any])?["io.modelcontextprotocol/serverInfo"] as? [String: Any])?["name"] as? String == "catalog", discover.raw)
    let mList = rpc(["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": ["_meta": modernMeta()]], modernHeaders("tools/list"))
    check("modern: tools/list", mList.status == 200 && (mList.json["result"] as? [String: Any])?["resultType"] as? String == "complete")
    let mCall = rpc(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "echo", "arguments": ["x": "yo"], "_meta": modernMeta()]], modernHeaders("tools/call", name: "echo"))
    check("modern: tools/call", ((mCall.json["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String == "echo yo", mCall.raw)
    let b64 = rpc(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "echo", "_meta": modernMeta()]], modernHeaders("tools/call", name: "=?base64?" + Data("echo".utf8).base64EncodedString() + "?="))
    check("modern: a base64 Mcp-Name is decoded", b64.status == 200, b64.raw)
    func code(_ reply: (status: Int, json: [String: Any], raw: String)) -> Int? { (reply.json["error"] as? [String: Any])?["code"] as? Int }
    let noHeader = rpc(["jsonrpc": "2.0", "id": 4, "method": "tools/list", "params": ["_meta": modernMeta()]], ["mcp-method": "tools/list"])
    check("modern: a missing MCP-Protocol-Version header is 400 HeaderMismatch", noHeader.status == 400 && code(noHeader) == -32020)
    let wrongMethod = rpc(["jsonrpc": "2.0", "id": 5, "method": "tools/list", "params": ["_meta": modernMeta()]], modernHeaders("tools/call"))
    check("modern: Mcp-Method must match the body", wrongMethod.status == 400 && code(wrongMethod) == -32020)
    let wrongName = rpc(["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "echo", "_meta": modernMeta()]], modernHeaders("tools/call", name: "files_delete"))
    check("modern: Mcp-Name must match the body", wrongName.status == 400 && code(wrongName) == -32020)
    let noName = rpc(["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "echo", "_meta": modernMeta()]], modernHeaders("tools/call"))
    check("modern: Mcp-Name is required for tools/call", noName.status == 400 && code(noName) == -32020)
    let unsupported = rpc(["jsonrpc": "2.0", "id": 7, "method": "tools/list", "params": ["_meta": modernMeta("2030-01-01")]], ["mcp-protocol-version": "2030-01-01", "mcp-method": "tools/list"])
    check("modern: an unsupported version is 400 -32022 listing supported ones", unsupported.status == 400 && code(unsupported) == -32022
          && (((unsupported.json["error"] as? [String: Any])?["data"] as? [String: Any])?["supported"] as? [String])?.contains("2025-11-25") == true)
    var noCaps = modernMeta(); noCaps["io.modelcontextprotocol/clientCapabilities"] = nil
    let missingCaps = rpc(["jsonrpc": "2.0", "id": 8, "method": "tools/list", "params": ["_meta": noCaps]], modernHeaders("tools/list"))
    check("modern: missing clientCapabilities is 400 -32602", missingCaps.status == 400 && code(missingCaps) == -32602)
    let unknown = rpc(["jsonrpc": "2.0", "id": 9, "method": "nope/nope", "params": ["_meta": modernMeta()]], modernHeaders("nope/nope"))
    check("modern: an unknown method is 404 -32601", unknown.status == 404 && code(unknown) == -32601)
}

// MARK: - Store: tokens hashed, revocable

MainActor.assumeIsolated {
    let folder = base.appendingPathComponent("store", isDirectory: true)
    let store = InboundStore(directory: folder)
    check("store: off by default", !store.enabled && store.port == InboundStore.defaultPort)
    let made = store.create(name: "  Krea Bots ", grants: [InboundGrant(path: notes.path, access: .readOnly)])
    check("store: tokens are ctlg_ + 32 random bytes", made.token.hasPrefix("ctlg_") && made.token.count == 69)
    check("store: names are trimmed", made.connection.name == "Krea Bots")
    let file = (try? String(contentsOf: folder.appendingPathComponent("connections.json"), encoding: .utf8)) ?? ""
    check("store: the token is never written, only its SHA-256", !file.isEmpty && !file.contains(made.token) && file.contains(InboundStore.hash(made.token)))
    let attributes = try? manager.attributesOfItem(atPath: folder.appendingPathComponent("connections.json").path)
    check("store: the file is owner-only", (attributes?[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    check("store: the token authenticates", store.authenticate(made.token)?.id == made.connection.id)
    check("store: a wrong or empty token doesn't", store.authenticate(made.token + "0") == nil && store.authenticate("") == nil && store.authenticate(String(made.token.dropLast())) == nil)
    let fresh = store.regenerateToken(made.connection.id)!
    check("store: a new token replaces the old at once", store.authenticate(made.token) == nil && store.authenticate(fresh)?.id == made.connection.id)
    for index in 0..<(InboundStore.activityLimit + 5) { store.record(made.connection.id, tool: "files_read", path: "notes/\(index).md", ok: true) }
    check("store: activity is capped, newest first", store.activity[made.connection.id]?.count == InboundStore.activityLimit
          && store.activity[made.connection.id]?.first?.path == "notes/\(InboundStore.activityLimit + 4).md")
    check("store: last used is recorded", store.connection(made.connection.id)?.lastUsed != nil)
    store.flush()
    let reloaded = InboundStore(directory: folder)
    check("store: survives a relaunch", reloaded.connections.count == 1 && reloaded.authenticate(fresh) != nil && reloaded.activity[made.connection.id]?.count == InboundStore.activityLimit)
    store.revoke(made.connection.id)
    check("store: revoking removes it", store.authenticate(fresh) == nil && store.connections.isEmpty)
    check("store: ports are clamped to 1024–65535", { store.setPort(80); return store.port == InboundStore.defaultPort }())
    let snippets = InboundMCPServer.snippets(endpoint: "http://127.0.0.1:47100/mcp", token: "ctlg_x")
    check("snippets: Claude Code", snippets.claudeCode == "claude mcp add --transport http catalog http://127.0.0.1:47100/mcp --header \"Authorization: Bearer ctlg_x\"")
    check("snippets: mcp.json parses", ((try? JSONSerialization.jsonObject(with: Data(snippets.mcpJSON.utf8))) as? [String: Any])?["mcpServers"] != nil)
    check("snippets: Codex reads the token from the environment", snippets.codex.contains("--bearer-token-env-var CATALOG_MCP_TOKEN"))
}

// MARK: - The front door: Host, Origin, token, method, rate limit

MainActor.assumeIsolated {
    let store = InboundStore(directory: base.appendingPathComponent("door", isDirectory: true))
    let made = store.create(name: "Door", grants: [InboundGrant(path: notes.path, access: .readOnly)])
    let server = InboundMCPServer(store: store)
    let listener = InboundListener(binding: .loopback(port: 0)) { _ in .empty(200) }
    let port = awaitTask { (try? await listener.start()) ?? 0 }
    check("listener: binds loopback on an ephemeral port in tests", port > 0)
    func request(_ headers: [String: String], method: String = "POST", path: String = "/mcp", body: String = "{}") -> HTTPRequest {
        var all = ["host": "127.0.0.1:\(port)", "content-type": "application/json"]
        for (key, value) in headers { all[key] = value }
        return HTTPRequest(method: method, path: path, headers: all, body: Data(body.utf8))
    }
    check("listener: a foreign Host is 403 (DNS rebinding)", listener.check(request(["host": "evil.example:\(port)"]))?.status == 403)
    check("listener: the wrong port in Host is 403", listener.check(request(["host": "127.0.0.1:1"]))?.status == 403)
    check("listener: a cross-origin page is 403", listener.check(request(["origin": "https://evil.example"]))?.status == 403)
    check("listener: localhost and same origin pass", listener.check(request(["host": "localhost:\(port)", "origin": "http://localhost:\(port)"])) == nil)
    listener.stop()
    // The real listener's address, for the server's checks.
    let auth = ["authorization": "Bearer \(made.token)"]
    let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"door-test","version":"1"}}}"#
    check("server: no token is 401", awaitTask { await server.handle(request([:], body: initialize)) }.status == 401)
    check("server: a wrong token is 401", awaitTask { await server.handle(request(["authorization": "Bearer ctlg_nope"], body: initialize)) }.status == 401)
    check("server: a non-bearer scheme is 401", awaitTask { await server.handle(request(["authorization": "Basic \(made.token)"], body: initialize)) }.status == 401)
    check("server: the right token works", awaitTask { await server.handle(request(auth, body: initialize)) }.status == 200)
    check("server: the client is remembered for the UI", store.connection(made.connection.id)?.lastClient == "door-test 1 · MCP 2025-06-18")
    check("server: GET is 405 (no standalone stream)", awaitTask { await server.handle(request(auth, method: "GET")) }.status == 405)
    check("server: DELETE is 405 (no sessions)", awaitTask { await server.handle(request(auth, method: "DELETE")) }.status == 405)
    check("server: other paths are 404", awaitTask { await server.handle(request(auth, path: "/other")) }.status == 404)
    check("server: non-JSON bodies are 415", awaitTask { await server.handle(request(auth.merging(["content-type": "text/plain"]) { $1 })) }.status == 415)
    var statuses: [Int] = []
    for _ in 0..<(InboundMCPServer.badTokenLimit + 2) { statuses.append(awaitTask { await server.handle(request(["authorization": "Bearer wrong"])) }.status) }
    check("server: repeated wrong tokens are rate limited (429)", statuses.last == 429, "\(statuses)")
    check("server: a good token still works while bad ones are limited", awaitTask { await server.handle(request(auth, body: initialize)) }.status == 200)
    check("server: refusals are counted for the UI", store.refusedRequests >= InboundMCPServer.badTokenLimit)
}

try? manager.removeItem(at: base)
print(failures == 0 ? "All inbound MCP tests passed" : "\(failures) inbound MCP test(s) failed")
exit(failures == 0 ? 0 : 1)
