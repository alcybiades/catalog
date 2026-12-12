import Foundation

// End-to-end check of the assistant's table tools over HTTP, with curl,
// against the real app: writes a fixture note (22 lead tables under nested
// headings, plus prose, a fenced table that isn't one and a metrics table
// without a Name column) in a temporary workspace, launches
// dist/Catalog.app's executable in test mode (a temporary HOME, never the
// user's session) on that workspace and note with `--notes-mcp-info`, then
// drives the in-app MCP server: one tables_edit call adds a Notes column to
// every table with a Name column, sets a cell by row key and sorts a table;
// the file's bytes are checked, and one undo in the open tab (through the
// test-mode `.cmd` file) must revert the whole batch.
//
//   table-mcp-test [--app path] [--keep] [--fixtures-only <folder>] [--snapshot <png>] [--theme dark|light]
precondition(AppState.isTesting, "Compile with -D CATALOG_TESTING")
setbuf(stdout, nil)

let arguments = CommandLine.arguments
func argument(after flag: String) -> String? {
    arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
}

var failures = 0
func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition { print("PASS \(name)") } else {
        failures += 1
        print("FAIL \(name)" + (detail().isEmpty ? "" : " — \(detail().prefix(1500))"))
    }
}

/// Invented placeholder people (no real names).
let first = ["Ada", "Bo", "Cy", "Di", "Ed", "Flo", "Gus", "Hal", "Ivy", "Jo", "Kit", "Lu"]
let last = ["Example", "Placeholder", "Sample", "Demo", "Fixture", "Testcase", "Mockley", "Stubbs"]

/// The fixture note: 22 tables with a Name column under Region > Tier headings.
func fixtureNote() -> String {
    var text = "---\ntitle: Leads\ntags: [fixture]\n---\n\n# Leads\n\nProspects by region and tier. A stray | pipe in prose isn't a table.\n\n"
    var person = 0
    for region in ["Western", "Eastern"] {
        text += "## \(region)\n\n"
        for tier in 1...11 {
            text += "### Tier \(tier)\n\n"
            if tier == 3 { text += "<!-- table: \(region.lowercased())-key-accounts -->\n" }
            text += "| Name | Company | Stage | Value |\n|------|---------|-------|------:|\n"
            for row in 0..<3 {
                let name = "\(first[person % first.count]) \(last[(person / first.count + row) % last.count])"
                person += 1
                let shown = row == 1 ? "**\(name)**" : (row == 2 && tier % 2 == 0 ? "[\(name)](https://example.com/\(person))" : name)
                text += "| \(shown) | Org \(region.prefix(1))\(tier) | \(["open", "won", "lost"][(tier + row) % 3]) | \((tier * 7 + row * 13) % 50 * 100) |\n"
            }
            text += "\nFollow-ups for tier \(tier) go here.\n\n"
        }
    }
    text += "## Appendix\n\n```markdown\n| Name | Not a table |\n|---|---|\n| x | y |\n```\n\n| Metric | Value |\n|---|---|\n| leads | 66 |\n| regions | 2 |\n"
    return text
}

if let folder = argument(after: "--fixtures-only") {
    let url = URL(fileURLWithPath: folder)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    let note = url.appendingPathComponent("Leads.md")
    try fixtureNote().write(to: note, atomically: true, encoding: .utf8)
    print(note.path)
    exit(0)
}

let appPath = argument(after: "--app") ?? "dist/Catalog.app/Contents/MacOS/Catalog"
let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-table-mcp-\(UUID().uuidString)", isDirectory: true)
let home = root.appendingPathComponent("home", isDirectory: true)
// A space in the workspace's name, as in iCloud Drive paths.
let workspace = root.appendingPathComponent("Lead Notes", isDirectory: true)
try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
let noteURL = workspace.appendingPathComponent("Leads.md")
let original = fixtureNote()
try original.write(to: noteURL, atomically: true, encoding: .utf8)
let infoURL = root.appendingPathComponent("notes-mcp.json")

// MARK: Launch the test-mode app

let process = Process()
process.executableURL = URL(fileURLWithPath: appPath)
let snapshotPath = argument(after: "--snapshot")
// `--settings-shot <png>`: only capture the Settings window (its scripting toggle).
let settingsShot = argument(after: "--settings-shot")
var appArguments: [String] = [workspace.path, noteURL.path, "--notes-mcp-info", infoURL.path, "--frame", "40,40,1180,860"]
if let snapshotPath { appArguments += ["--snapshot", snapshotPath, "--snapshot-delay", "14", "--scroll", "0"] }
if let settingsShot { appArguments += ["--settings", "--snapshot", settingsShot, "--snapshot-delay", "4"] }
if arguments.contains("--theme") { appArguments += ["--theme", argument(after: "--theme") ?? "dark"] }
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
    if arguments.contains("--keep") { print("kept \(root.path)") } else { try? FileManager.default.removeItem(at: root) }
    print(failures == 0 ? "All table MCP checks passed" : "\(failures) table MCP check(s) failed")
    exit(failures == 0 ? 0 : 1)
}

if let settingsShot {
    let until = Date().addingTimeInterval(30)
    while !FileManager.default.fileExists(atPath: settingsShot), Date() < until { usleep(200_000) }
    check("Settings snapshot", FileManager.default.fileExists(atPath: settingsShot))
    finish()
}

// A cold launch on a busy machine can take a while.
let deadline = Date().addingTimeInterval(120)
while !FileManager.default.fileExists(atPath: infoURL.path), process.isRunning, Date() < deadline { usleep(200_000) }
guard let infoData = try? Data(contentsOf: infoURL), let info = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
      let url = info["url"] as? String, let token = info["token"] as? String else {
    check("the app wrote its MCP endpoint", false, (try? String(contentsOf: infoURL, encoding: .utf8)) ?? "no file")
    finish()
}
check("the app wrote its MCP endpoint", url.hasPrefix("http://127.0.0.1:") && url.contains("/mcp/"), url)

// `--serve N`: keep the test instance up for N seconds without checks, so a
// real `claude` run from the shell can use the arguments in the info file.
if let seconds = argument(after: "--serve").flatMap(Double.init) {
    print("serving: \(infoURL.path)")
    print("note: \(noteURL.path)")
    Thread.sleep(forTimeInterval: seconds)
    finish()
}
check("the run's arguments use the notes server and the sandbox",
      ((info["claude"] as? [String: Any])?["arguments"] as? [String])?.contains { $0.contains("mcp__catalog-notes") } == true
      && ((info["claude"] as? [String: Any])?["arguments"] as? [String])?.contains("--settings") == true)

// MARK: curl

let headerFile = root.appendingPathComponent("headers.txt")
try "Authorization: Bearer \(token)\nContent-Type: application/json\nAccept: application/json, text/event-stream\n".write(to: headerFile, atomically: true, encoding: .utf8)
try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: headerFile.path)

func curl(_ body: String?, headers: [String] = ["@" + headerFile.path], method: String = "POST") -> (Int, Data) {
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    var args = ["-s", "-X", method, "-w", "\n%{http_code}", "--max-time", "60"]
    for header in headers { args += ["-H", header] }
    if body != nil { args += ["--data-binary", "@-"] }
    curl.arguments = args + [url]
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

var nextID = 1
func rpc(_ method: String, _ params: [String: Any] = [:]) -> [String: Any] {
    defer { nextID += 1 }
    let message: [String: Any] = ["jsonrpc": "2.0", "id": nextID, "method": method, "params": params]
    let (status, data) = curl(String(decoding: try! JSONSerialization.data(withJSONObject: message), as: UTF8.self))
    guard status == 200, let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ["httpStatus": status, "raw": String(decoding: data, as: UTF8.self)]
    }
    return reply
}

func tool(_ name: String, _ arguments: [String: Any]) -> (json: [String: Any], text: String, isError: Bool) {
    let reply = rpc("tools/call", ["name": name, "arguments": arguments])
    let result = reply["result"] as? [String: Any] ?? [:]
    let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? "\(reply)"
    return ((try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:], text, result["isError"] as? Bool ?? true)
}

/// Sends a command to the test-mode window and reads its state back.
func windowState(_ command: String) -> [String: Any] {
    let state = URL(fileURLWithPath: infoURL.path + ".state")
    try? FileManager.default.removeItem(at: state)
    try? command.write(toFile: infoURL.path + ".cmd", atomically: true, encoding: .utf8)
    let until = Date().addingTimeInterval(10)
    while Date() < until {
        if let data = try? Data(contentsOf: state), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return json }
        usleep(100_000)
    }
    return [:]
}

check("curl: no token is refused (401)", curl("{}", headers: ["Content-Type: application/json"]).0 == 401)
let initialize = rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "curl-e2e", "version": "1"]])
check("initialize names the notes server", ((initialize["result"] as? [String: Any])?["serverInfo"] as? [String: Any])?["name"] as? String == "catalog-notes", "\(initialize)")
let toolNames = ((rpc("tools/list")["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
check("tools/list has the three tools", toolNames == ["tables_list", "tables_read", "tables_edit"], "\(toolNames ?? [])")

// MARK: Read

let listed = tool("tables_list", [:])
let tables = listed.json["tables"] as? [[String: Any]] ?? []
check("tables_list (the open note, no path): 23 tables", !listed.isError && tables.count == 23, listed.text)
check("tables_list: heading refs and the named table",
      tables.first?["ref"] as? String == "Leads > Western > Tier 1" && tables.contains { $0["ref"] as? String == "western-key-accounts" }, listed.text)
check("tables_list stays compact (no cell text)", listed.text.count < 6000 && !listed.text.contains("Org W1"), "\(listed.text.count) characters")
let read = tool("tables_read", ["path": "Leads.md", "table": "Eastern > Tier 4", "plain": true])
check("tables_read by heading path, Markdown stripped", !read.isError && read.text.contains("\"columns\":[\"Name\",\"Company\",\"Stage\",\"Value\"]"), read.text)
let target = ((read.json["rows"] as? [[Any]])?[1][1] as? String) ?? ""
check("the row to set has a bold name in the source", !target.isEmpty && original.contains("**\(target)**"), target)

// MARK: One batch

let started = Date()
let edit = tool("tables_edit", ["ops": [
    ["op": "add_column", "tables": ["hasColumns": ["Name"]], "name": "Notes"],
    ["op": "set_cells", "table": "Eastern > Tier 4", "updates": [["row": target, "column": "Notes", "value": "follow up in January"]]],
    ["op": "sort", "table": "western-key-accounts", "by": [["column": "Value", "direction": "desc"]]],
]])
let elapsed = Date().timeIntervalSince(started)
check("tables_edit: one call, three ops", !edit.isError && edit.json["applied"] as? Bool == true, edit.text)
check("tables_edit: the summary", (edit.json["summary"] as? String)?.hasPrefix("Added column Notes to 22 tables; Set 1 cell in Leads > Eastern > Tier 4; Sorted western-key-accounts by Value (descending)") == true,
      edit.json["summary"] as? String ?? "")
check("tables_edit: the reply is short", edit.text.count < 4000, "\(edit.text.count) characters")
print("tables_edit round trip: \(String(format: "%.0f", elapsed * 1000)) ms")

// The expected bytes, from the engine on the original text (the same ops).
let expected = try MarkdownTables.apply([
    ["op": "add_column", "tables": ["hasColumns": ["Name"]], "name": "Notes"],
    ["op": "set_cells", "table": "Eastern > Tier 4", "updates": [["row": target, "column": "Notes", "value": "follow up in January"]]],
    ["op": "sort", "table": "western-key-accounts", "by": [["column": "Value", "direction": "desc"]]],
], to: original).text
usleep(500_000)
let onDisk = (try? String(contentsOf: noteURL, encoding: .utf8)) ?? ""
check("the file holds the edit", onDisk == expected)
check("the cell was set by key", onDisk.contains("| **\(target)** | Org E4 |") && onDisk.contains("| follow up in January |"))
func outsideTables(_ text: String) -> [String] {
    text.components(separatedBy: "\n").filter { !$0.hasPrefix("|") || $0.contains("Not a table") || $0 == "| x | y |" || $0.contains("Metric") || $0.contains("| leads |") || $0.contains("| regions |") || $0 == "|---|---|" }
}
check("prose, front matter, the fenced table and the metrics table are byte-identical", outsideTables(onDisk) == outsideTables(original))
let after = windowState("state")
check("the open tab shows the edit, saved", after["text"] as? String == expected && after["edited"] as? Bool == false, "\(after["edited"] ?? "?")")
check("the open tab has one undo step for it", after["undo"] as? String == "Table Edit", "\(after["undo"] ?? "none")")

if let snapshotPath {
    let until = Date().addingTimeInterval(30)
    while !FileManager.default.fileExists(atPath: snapshotPath), Date() < until { usleep(200_000) }
    check("snapshot taken after the edit", FileManager.default.fileExists(atPath: snapshotPath))
}

let undone = windowState("undo")
check("one undo reverts the whole batch", undone["text"] as? String == original)
usleep(1_500_000)
check("the undo saves like typing", (try? String(contentsOf: noteURL, encoding: .utf8)) == original)

// Errors come back as tool errors the agent can act on.
let ambiguous = tool("tables_edit", ["ops": [["op": "set_cells", "table": "Tier 1", "updates": [["row": 1, "column": "Stage", "value": "x"]]]]])
check("an ambiguous table is a tool error listing candidates", ambiguous.isError && ambiguous.text.contains("matches 2 tables"), ambiguous.text)
check("errors leave the file alone", (try? String(contentsOf: noteURL, encoding: .utf8)) == original)

finish()
