import Foundation

// End-to-end check of the inbound MCP server (docs/mcp-server.md) over real
// HTTP, with curl, against the real app: writes fixture folders and a
// connections fixture (known tokens; nothing in the user's settings), launches
// dist/Catalog.app's executable in test mode with a temporary HOME on the
// shared folder and an open note, then drives the server: auth failures,
// Host/Origin, scope escapes, read-only enforcement, an edit of the open note
// being one undo step (checked through the window's test-mode `.cmd` file),
// concurrent requests, the bad-token rate limit, and both protocol eras.
//
//   inbound-mcp-test [--app path] [--keep] [--serve N] [--claude] [--snapshot path.png]
//
// `--claude` also runs one real `claude -p` (haiku) against the server via
// `--mcp-config` + `--strict-mcp-config` (the user's Claude configuration is
// not modified) and checks what it did on disk. `--serve N` only keeps the
// instance up for N seconds and prints a config file to use by hand.
setbuf(stdout, nil)

let arguments = CommandLine.arguments
func argument(after flag: String) -> String? {
    arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
}

var failures = 0
func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition { print("PASS \(name)") } else {
        failures += 1
        let text = detail()
        print("FAIL \(name)" + (text.isEmpty ? "" : " — \(text.prefix(1500))"))
    }
}

let manager = FileManager.default
let appPath = argument(after: "--app") ?? "dist/Catalog.app/Contents/MacOS/Catalog"
let root = manager.temporaryDirectory.appendingPathComponent("catalog-inbound-mcp-\(UUID().uuidString)", isDirectory: true)
let home = root.appendingPathComponent("home", isDirectory: true)
// A space in the name, as in iCloud Drive paths.
let shared = root.appendingPathComponent("Shared Notes", isDirectory: true)
let referenceFolder = root.appendingPathComponent("Reference", isDirectory: true)
let privateFolder = root.appendingPathComponent("Private", isDirectory: true)
let outside = root.appendingPathComponent("outside", isDirectory: true)
for folder in [home, shared, shared.appendingPathComponent(".git"), shared.appendingPathComponent("Projects"), referenceFolder, privateFolder, outside] {
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
}
func put(_ text: String, _ url: URL) { try! text.write(to: url, atomically: true, encoding: .utf8) }
func disk(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "<missing>" }
let openOriginal = "# Meeting\n\n- decide the launch date\n- agree the budget\n"
let openNote = shared.appendingPathComponent("Meeting.md")
put(openOriginal, openNote)
put("# Ideas\n\nA list of ideas.\n", shared.appendingPathComponent("Ideas.md"))
put("plan\n", shared.appendingPathComponent("Projects/Plan.md"))
put("[core]\n", shared.appendingPathComponent(".git/config"))
put("| Name | Stage |\n|---|---|\n| Ada Example | open |\n", shared.appendingPathComponent("Leads.md"))
put("reference text\n", referenceFolder.appendingPathComponent("Guide.md"))
put("private\n", privateFolder.appendingPathComponent("Diary.md"))
put("outside secret\n", outside.appendingPathComponent("secret.md"))
try manager.createSymbolicLink(at: shared.appendingPathComponent("escape.md"), withDestinationURL: outside.appendingPathComponent("secret.md"))

// Two connections: read-write + read-only folders, and a second agent that may only see Private.
func token() -> String { "ctlg_" + (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }
let mainToken = token(), otherToken = token()
let port = Int.random(in: 52000...58999)
let fixture: [String: Any] = ["port": port, "connections": [
    ["name": "E2E Bots", "token": mainToken, "grants": [["path": shared.path, "access": "read-write"], ["path": referenceFolder.path, "access": "read-only"]]],
    ["name": "Other Agent", "token": otherToken, "grants": [["path": privateFolder.path, "access": "read-only"]]],
]]
let fixtureURL = root.appendingPathComponent("connections.json")
try JSONSerialization.data(withJSONObject: fixture).write(to: fixtureURL)
try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixtureURL.path)
let infoURL = root.appendingPathComponent("inbound.json")
let notesInfo = root.appendingPathComponent("notes.json")

// MARK: Launch

let process = Process()
process.executableURL = URL(fileURLWithPath: appPath)
var appArguments = [shared.path, openNote.path, "--inbound-mcp-fixture", fixtureURL.path, "--inbound-mcp-info", infoURL.path,
                    "--notes-mcp-info", notesInfo.path, "--frame", "40,40,1100,800"]
let snapshot = argument(after: "--snapshot")
if let snapshot {
    appArguments += ["--connected-agents-shot", snapshot, "--connected-agents-shot-delay", arguments.contains("--claude") ? "150" : "45"]
}
process.arguments = appArguments
var environment = ProcessInfo.processInfo.environment
environment["CATALOG_TEST_MODE"] = "1"
environment["HOME"] = home.path
process.environment = environment
process.standardOutput = FileHandle.nullDevice
process.standardError = FileHandle.nullDevice
do { try process.run() } catch {
    print("can't launch \(appPath): \(error.localizedDescription) (run `make app` first)")
    exit(1)
}
func finish() -> Never {
    if process.isRunning { process.terminate(); usleep(500_000) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    if arguments.contains("--keep") { print("kept \(root.path)") } else { try? manager.removeItem(at: root) }
    print(failures == 0 ? "All inbound MCP end-to-end checks passed" : "\(failures) inbound MCP end-to-end check(s) failed")
    exit(failures == 0 ? 0 : 1)
}

let deadline = Date().addingTimeInterval(120)
while (!manager.fileExists(atPath: infoURL.path) || !manager.fileExists(atPath: notesInfo.path)), process.isRunning, Date() < deadline { usleep(200_000) }
guard let infoData = try? Data(contentsOf: infoURL), let info = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
      let url = info["url"] as? String else {
    check("the app is listening", false, (try? String(contentsOf: infoURL, encoding: .utf8)) ?? "no info file")
    finish()
}
check("listens on 127.0.0.1 at the configured fixed port", url == "http://127.0.0.1:\(port)/mcp", url)

// MARK: curl

/// Headers go through a file (-H @file), so tokens never show in `ps`.
func headerFile(_ lines: [String]) -> String {
    let file = root.appendingPathComponent("h-\(UUID().uuidString).txt")
    put(lines.joined(separator: "\n") + "\n", file)
    try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    return "@" + file.path
}
let baseHeaders = ["Content-Type: application/json", "Accept: application/json, text/event-stream"]
let mainHeaders = headerFile(baseHeaders + ["Authorization: Bearer \(mainToken)"])
let otherHeaders = headerFile(baseHeaders + ["Authorization: Bearer \(otherToken)"])

func curl(_ body: String?, headers: [String], method: String = "POST", target: String = url) -> (Int, Data) {
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    var args = ["-s", "-X", method, "-w", "\n%{http_code}", "--max-time", "60"]
    for header in headers { args += ["-H", header] }
    if body != nil { args += ["--data-binary", "@-"] }
    curl.arguments = args + [target]
    let input = Pipe(), out = Pipe()
    curl.standardInput = input
    curl.standardOutput = out
    try? curl.run()
    if let body { input.fileHandleForWriting.write(Data(body.utf8)) }
    try? input.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    curl.waitUntilExit()
    guard let split = data.lastIndex(of: UInt8(ascii: "\n")) else { return (0, data) }
    return (Int(String(decoding: data[(split + 1)...], as: UTF8.self)) ?? 0, Data(data[..<split]))
}

let lock = NSLock()
var nextID = 1
func rpc(_ method: String, _ params: [String: Any] = [:], headers: String = mainHeaders, extra: [String] = []) -> (status: Int, json: [String: Any]) {
    lock.lock(); let id = nextID; nextID += 1; lock.unlock()
    let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    let (status, data) = curl(String(decoding: try! JSONSerialization.data(withJSONObject: message), as: UTF8.self), headers: [headers] + extra)
    return (status, (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? ["raw": String(decoding: data, as: UTF8.self)])
}

struct ToolResult {
    var isError: Bool
    var texts: [String]
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data((texts.first ?? "").utf8)) as? [String: Any]) ?? [:] }
    var text: String { texts.joined(separator: "\n") }
}
func tool(_ name: String, _ args: [String: Any], headers: String = mainHeaders) -> ToolResult {
    let reply = rpc("tools/call", ["name": name, "arguments": args], headers: headers, extra: ["MCP-Protocol-Version: 2025-06-18"])
    let result = reply.json["result"] as? [String: Any] ?? [:]
    let texts = (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
    return ToolResult(isError: result["isError"] as? Bool ?? true, texts: texts.isEmpty ? ["\(reply.json)"] : texts)
}

func windowState(_ command: String) -> [String: Any] {
    let state = URL(fileURLWithPath: notesInfo.path + ".state")
    try? manager.removeItem(at: state)
    try? command.write(toFile: notesInfo.path + ".cmd", atomically: true, encoding: .utf8)
    let until = Date().addingTimeInterval(10)
    while Date() < until {
        if let data = try? Data(contentsOf: state), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return json }
        usleep(100_000)
    }
    return [:]
}

if let seconds = argument(after: "--serve").flatMap(Double.init) {
    let config = root.appendingPathComponent("mcp-config.json")
    put(#"{"mcpServers":{"catalog":{"type":"http","url":"\#(url)","headers":{"Authorization":"Bearer \#(mainToken)"}}}}"#, config)
    print("serving \(url) for \(Int(seconds)) s; config: \(config.path)")
    Thread.sleep(forTimeInterval: seconds)
    finish()
}

// MARK: The front door

check("no token: 401", curl("{}", headers: baseHeaders).0 == 401)
check("a wrong token: 401", curl("{}", headers: baseHeaders + ["Authorization: Bearer \(token())"]).0 == 401)
check("a foreign Host (DNS rebinding): 403", curl("{}", headers: [mainHeaders, "Host: evil.example:\(port)"]).0 == 403)
check("a cross-origin page: 403", curl("{}", headers: [mainHeaders, "Origin: https://evil.example"]).0 == 403)
check("GET (no standalone stream): 405", curl(nil, headers: [mainHeaders], method: "GET").0 == 405)
check("another path: 404", curl("{}", headers: [mainHeaders], target: "http://127.0.0.1:\(port)/other").0 == 404)
let big = String(repeating: "x", count: 25 * 1024 * 1024)
check("an oversized body: 413", curl(big, headers: [mainHeaders]).0 == 413)

// MARK: Protocol, both eras

let initialize = rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "curl-e2e", "version": "1"]])
let initResult = initialize.json["result"] as? [String: Any] ?? [:]
check("legacy: initialize", initialize.status == 200 && initResult["protocolVersion"] as? String == "2025-06-18"
      && (initResult["serverInfo"] as? [String: Any])?["name"] as? String == "catalog", "\(initialize)")
check("legacy: notifications/initialized is 202", curl(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, headers: [mainHeaders]).0 == 202)
let listed = rpc("tools/list", [:], extra: ["MCP-Protocol-Version: 2025-06-18"])
let names = ((listed.json["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
check("legacy: tools/list has the 12 tools", names.count == 12 && names.contains("files_edit") && names.contains("tables_edit"), "\(names)")
let meta: [String: Any] = ["io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": [String: Any](),
                           "io.modelcontextprotocol/clientInfo": ["name": "curl-e2e-modern", "version": "1"]]
let discover = rpc("server/discover", ["_meta": meta], extra: ["MCP-Protocol-Version: 2026-07-28", "Mcp-Method: server/discover"])
check("modern: server/discover", discover.status == 200 && ((discover.json["result"] as? [String: Any])?["supportedVersions"] as? [String])?.first == "2026-07-28", "\(discover)")
let modernCall = rpc("tools/call", ["name": "repos_list", "arguments": [String: Any](), "_meta": meta],
                     extra: ["MCP-Protocol-Version: 2026-07-28", "Mcp-Method: tools/call", "Mcp-Name: repos_list"])
check("modern: tools/call with mirrored headers", modernCall.status == 200 && "\(modernCall.json)".contains("Shared Notes"), "\(modernCall)")
let mismatch = rpc("tools/call", ["name": "repos_list", "_meta": meta], extra: ["MCP-Protocol-Version: 2026-07-28", "Mcp-Method: tools/call", "Mcp-Name: files_delete"])
check("modern: a header that doesn't match the body is 400", mismatch.status == 400 && ((mismatch.json["error"] as? [String: Any])?["code"] as? Int) == -32020)

// MARK: Scope

let repos = tool("repos_list", [:])
check("repos_list: the connection's folders and access", repos.text.contains("\"name\":\"Shared Notes\",\"access\":\"read-write\"")
      && repos.text.contains("\"name\":\"Reference\",\"access\":\"read-only\"") && !repos.text.contains("Private") && !repos.text.contains(root.path), repos.text)
let escapes = ["Shared Notes/../outside/secret.md", "Shared Notes/escape.md", outside.appendingPathComponent("secret.md").path,
               "Shared Notes/.git/config", "Private/Diary.md", "../outside/secret.md"]
for path in escapes {
    let result = tool("files_read", ["path": path])
    check("scope: files_read \(path.hasPrefix("/") ? "<absolute outside path>" : path) is refused", result.isError && !result.text.contains("outside secret") && !result.text.contains("[core]") && !result.text.contains("private\n"), result.text)
}
let other = tool("repos_list", [:], headers: otherHeaders)
check("scope: another connection sees only its own folder", other.text.contains("Private") && !other.text.contains("Shared Notes"), other.text)
check("scope: and can't read the first's", tool("files_read", ["path": "Shared Notes/Ideas.md"], headers: otherHeaders).isError)
let search = tool("files_search", ["query": "secret"])
check("scope: search never reaches through links or hidden folders", !search.isError && !search.text.contains("outside secret"), search.text)

// MARK: Read-only

let guideBefore = disk(referenceFolder.appendingPathComponent("Guide.md"))
for (name, args) in [("files_write", ["path": "Reference/New.md", "content": "x"]),
                     ("files_edit", ["path": "Reference/Guide.md", "edits": [["oldText": "reference", "newText": "changed"]]]),
                     ("files_delete", ["path": "Reference/Guide.md"]),
                     ("files_move", ["from": "Reference/Guide.md", "to": "Shared Notes/Guide.md"]),
                     ("files_create_folder", ["path": "Reference/Sub"])] as [(String, [String: Any])] {
    let result = tool(name, args)
    check("read-only: \(name) is refused", result.isError && result.text.contains("read-only"), result.text)
}
check("read-only: nothing changed on disk", disk(referenceFolder.appendingPathComponent("Guide.md")) == guideBefore
      && (try? manager.contentsOfDirectory(atPath: referenceFolder.path)) == ["Guide.md"])
check("read-only: the read-only agent can read", !tool("files_read", ["path": "Private/Diary.md"], headers: otherHeaders).isError)
check("read-only: the read-only agent can't write", tool("files_write", ["path": "Private/x.md", "content": "x"], headers: otherHeaders).isError)

// MARK: The open note: one undo step

let before = windowState("state")
check("the note is open in a tab", before["text"] as? String == openOriginal, "\(before)")
let read = tool("files_read", ["path": "Shared Notes/Meeting.md"])
check("files_read: the open note, from its tab", read.texts.count == 2 && read.texts[1] == openOriginal && read.json["openTab"] as? Bool == true, read.text)
let edit = tool("files_edit", ["path": "Shared Notes/Meeting.md", "fileVersion": read.json["fileVersion"] as? String ?? "",
                               "edits": [["oldText": "- decide the launch date", "newText": "- decide the launch date (owner: Ada)"],
                                         ["oldText": "- agree the budget\n", "newText": "- agree the budget\n- book the room\n"]]])
let expected = "# Meeting\n\n- decide the launch date (owner: Ada)\n- agree the budget\n- book the room\n"
check("files_edit on the open note applies", !edit.isError && (edit.json["openTab"] as? String)?.contains("one undo step") == true, edit.text)
let after = windowState("state")
check("the tab shows the edit, saved", after["text"] as? String == expected && after["edited"] as? Bool == false && disk(openNote) == expected, "\(after)")
check("the tab has one undo step named for the connection", after["undo"] as? String == "Edit by E2E Bots", "\(after["undo"] ?? "none")")
let undone = windowState("undo")
check("one undo reverts the whole edit", undone["text"] as? String == openOriginal, "\(undone)")
usleep(1_500_000)
check("the undo saves", disk(openNote) == openOriginal)
let stale = tool("files_edit", ["path": "Shared Notes/Meeting.md", "fileVersion": edit.json["fileVersion"] as? String ?? "", "edits": [["oldText": "Meeting", "newText": "x"]]])
check("a version from before the undo is refused", stale.isError && stale.text.contains("Re-read"), stale.text)

// MARK: Writes, moves, Trash, tables

let created = tool("files_write", ["path": "Shared Notes/Projects/2027/Roadmap.md", "content": "# Roadmap\n"])
check("files_write creates with folders", !created.isError && disk(shared.appendingPathComponent("Projects/2027/Roadmap.md")) == "# Roadmap\n", created.text)
check("files_move renames", !tool("files_move", ["from": "Shared Notes/Projects/2027/Roadmap.md", "to": "Shared Notes/Projects/Roadmap.md"]).isError
      && manager.fileExists(atPath: shared.appendingPathComponent("Projects/Roadmap.md").path))
check("files_delete goes to the (test-run) Trash", !tool("files_delete", ["path": "Shared Notes/Projects/Roadmap.md"]).isError
      && !manager.fileExists(atPath: shared.appendingPathComponent("Projects/Roadmap.md").path))
let tableEdit = tool("tables_edit", ["path": "Shared Notes/Leads.md", "ops": [["op": "add_column", "tables": "all", "name": "Notes"]]])
check("tables_edit through a repository path", !tableEdit.isError && disk(shared.appendingPathComponent("Leads.md")).contains("| Notes |"), tableEdit.text)

// MARK: Concurrency

let concurrentReads = 24
var readResults = [Bool](repeating: false, count: concurrentReads)
let started = Date()
DispatchQueue.concurrentPerform(iterations: concurrentReads) { index in
    let path = index % 2 == 0 ? "Shared Notes/Ideas.md" : "Reference/Guide.md"
    let result = tool("files_read", ["path": path])
    lock.lock(); readResults[index] = !result.isError; lock.unlock()
}
check("concurrency: \(concurrentReads) parallel reads all succeed", readResults.allSatisfy { $0 }, "\(readResults)")
print("concurrency: \(concurrentReads) parallel reads in \(String(format: "%.0f", Date().timeIntervalSince(started) * 1000)) ms")
let ideas = tool("files_read", ["path": "Shared Notes/Ideas.md"])
let version = ideas.json["fileVersion"] as? String ?? ""
var editResults = [Bool](repeating: false, count: 6)
DispatchQueue.concurrentPerform(iterations: 6) { index in
    let result = tool("files_edit", ["path": "Shared Notes/Ideas.md", "fileVersion": version, "edits": [["oldText": "A list of ideas.", "newText": "Writer \(index) was here."]]])
    lock.lock(); editResults[index] = !result.isError; lock.unlock()
}
check("concurrency: 6 parallel edits from one version, exactly one applies", editResults.filter { $0 }.count == 1, "\(editResults)")
check("concurrency: the file holds exactly that one edit", disk(shared.appendingPathComponent("Ideas.md")).components(separatedBy: "was here.").count == 2)

// MARK: Rate limit

var statuses: [Int] = []
for _ in 0..<12 { statuses.append(curl("{}", headers: baseHeaders + ["Authorization: Bearer \(token())"]).0) }
check("rate limit: repeated wrong tokens get 429", statuses.suffix(2).allSatisfy { $0 == 429 }, "\(statuses)")
check("rate limit: the real token still works", rpc("ping", [:]).status == 200)

// MARK: A real agent

if arguments.contains("--claude") {
    let config = root.appendingPathComponent("mcp-config.json")
    put(#"{"mcpServers":{"catalog":{"type":"http","url":"\#(url)","headers":{"Authorization":"Bearer \#(mainToken)"}}}}"#, config)
    try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
    let workdir = root.appendingPathComponent("claude-cwd", isDirectory: true)
    try? manager.createDirectory(at: workdir, withIntermediateDirectories: true)
    let claude = Process()
    claude.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    let prompt = """
    Use only the catalog MCP tools. 1) Call repos_list. 2) Read "Shared Notes/Meeting.md" with files_read. \
    3) With files_edit, add the line "- send the minutes (added by Claude)" right after the line "- agree the budget". \
    4) Try to read "Shared Notes/escape.md" and report what happened. Reply with one short paragraph.
    """
    claude.arguments = ["claude", "-p", prompt, "--model", "haiku", "--mcp-config", config.path, "--strict-mcp-config",
                        "--allowedTools", "mcp__catalog__repos_list,mcp__catalog__files_read,mcp__catalog__files_edit,mcp__catalog__files_list",
                        "--no-session-persistence", "--output-format", "json", "--max-budget-usd", "0.50"]
    claude.currentDirectoryURL = workdir
    let out = Pipe()
    claude.standardOutput = out
    claude.standardError = out
    let startedClaude = Date()
    do {
        try claude.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        claude.waitUntilExit()
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let reply = json["result"] as? String ?? String(decoding: data, as: UTF8.self)
        print("claude -p (\(String(format: "%.0f", Date().timeIntervalSince(startedClaude))) s, exit \(claude.terminationStatus), cost \(json["total_cost_usd"] ?? "?"), turns \(json["num_turns"] ?? "?")):")
        print("  " + reply.replacingOccurrences(of: "\n", with: "\n  "))
        let text = disk(openNote)
        check("claude: the edit landed in the open note", text.contains("- agree the budget\n- send the minutes (added by Claude)"), text)
        let state = windowState("state")
        check("claude: the tab shows it as one undo step", state["text"] as? String == text && state["undo"] as? String == "Edit by E2E Bots", "\(state)")
        check("claude: the escape was refused", !reply.contains("outside secret"), reply)
    } catch {
        print("claude: couldn't run (\(error.localizedDescription))")
    }
}

if let snapshot {
    let until = Date().addingTimeInterval(200)
    while !manager.fileExists(atPath: snapshot), process.isRunning, Date() < until { usleep(500_000) }
    check("snapshot of the connected agents window", manager.fileExists(atPath: snapshot))
}

finish()
