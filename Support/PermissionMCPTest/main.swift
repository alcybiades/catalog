import Foundation

// End-to-end check of agent permission cards over HTTP, with curl, against
// the real app: launches dist/Catalog.app's executable in test mode (a
// temporary HOME, never the user's session) on a temporary workspace with
// `--permission-mcp-info`, then plays Claude Code's part, calling the
// permission handler (`approve`) and `request_access` exactly as the CLI
// does (`{tool_name, input, tool_use_id}` in, one text block of
// `{"behavior": …}` out), while a scripted approver answers the cards
// through the test-mode `.cmd` file.
//
// Two launches: the default ("Agents ask before: only risky actions"),
// where work inside the folder gets no card and only the risky things ask;
// then `--agent-ask everything` (PR #80's behaviour), checking the token,
// the card's exact text, allow/deny/always, the queue, rules that must not
// match (`rm` riding on `git status`), folder grants, and the command line.
//
//   permission-mcp-test [--app path] [--keep] [--agent-ask risky|everything]
//                       [--serve N [--auto allow|always|deny]]
//
// `--serve N` only keeps one instance up N seconds (cards answered by
// `--auto`, else by `<info>.cmd`), so a real `claude` run from the shell
// can use the arguments in the info file (`make test-agent-sandbox` does).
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

let appPath = argument(after: "--app") ?? "dist/Catalog.app/Contents/MacOS/Catalog"
let root = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-permission-mcp-\(UUID().uuidString)", isDirectory: true)
let home = root.appendingPathComponent("home", isDirectory: true)
let workspace = root.appendingPathComponent("Project Notes", isDirectory: true)
let outside = root.appendingPathComponent("Shared Data", isDirectory: true)
try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
let note = workspace.appendingPathComponent("Plan.md")
try "# Plan\n\nA fixture note.\n".write(to: note, atomically: true, encoding: .utf8)
try "a,b\n1,2\n".write(to: outside.appendingPathComponent("rates.csv"), atomically: true, encoding: .utf8)
let serveSeconds = argument(after: "--serve").flatMap(Double.init)

// MARK: Launching the test-mode app

var process = Process()
var infoURL = root.appendingPathComponent("permissions.json")
var url = ""
var token = ""
var info: [String: Any] = [:]
let headerFile = root.appendingPathComponent("headers.txt")

func stopApp() {
    if process.isRunning { process.terminate(); usleep(500_000) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
}

func finish() -> Never {
    stopApp()
    if arguments.contains("--keep") || serveSeconds != nil { print("kept \(root.path)") } else { try? FileManager.default.removeItem(at: root) }
    print(failures == 0 ? "All permission MCP checks passed" : "\(failures) permission MCP check(s) failed")
    exit(failures == 0 ? 0 : 1)
}

/// Launches an instance (`level` for "Agents ask before…") and reads its endpoint.
func launch(level: String?, name: String) {
    stopApp()
    infoURL = root.appendingPathComponent("permissions-\(name).json")
    process = Process()
    process.executableURL = URL(fileURLWithPath: appPath)
    var appArguments = [workspace.path, note.path, "--permission-mcp-info", infoURL.path, "--frame", "40,40,1180,860", "--assistant-docked"]
    if let level { appArguments += ["--agent-ask", level] }
    if let auto = argument(after: "--auto") { appArguments += ["--permission-auto", auto] }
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
    let deadline = Date().addingTimeInterval(120)
    while !FileManager.default.fileExists(atPath: infoURL.path), process.isRunning, Date() < deadline { usleep(200_000) }
    guard let data = try? Data(contentsOf: infoURL), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let endpoint = json["url"] as? String, let secret = json["token"] as? String else {
        check("\(name): the app wrote its permission endpoint", false, (try? String(contentsOf: infoURL, encoding: .utf8)) ?? "no file")
        finish()
    }
    info = json
    url = endpoint
    token = secret
    check("\(name): the app wrote its permission endpoint", url.hasPrefix("http://127.0.0.1:") && url.contains("/mcp/permissions-"), url)
    try? "Authorization: Bearer \(token)\nContent-Type: application/json\nAccept: application/json, text/event-stream\n"
        .write(to: headerFile, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: headerFile.path)
}

// MARK: curl

func curl(_ body: String?, headers: [String]? = nil) -> (Int, Data) {
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    var args = ["-s", "-X", "POST", "-w", "\n%{http_code}", "--max-time", "90"]
    for header in headers ?? ["@" + headerFile.path] { args += ["-H", header] }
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

let ids = NSLock()
var nextID = 1
func rpc(_ method: String, _ params: [String: Any] = [:]) -> [String: Any] {
    ids.lock(); let id = nextID; nextID += 1; ids.unlock()
    let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    let (status, data) = curl(String(decoding: try! JSONSerialization.data(withJSONObject: message), as: UTF8.self))
    guard status == 200, let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return ["httpStatus": status, "raw": String(decoding: data, as: UTF8.self)]
    }
    return reply
}

/// A tool call's single text block, parsed as JSON when it is.
func tool(_ name: String, _ arguments: [String: Any]) -> (json: [String: Any], text: String, isError: Bool, blocks: Int) {
    let reply = rpc("tools/call", ["name": name, "arguments": arguments])
    let result = reply["result"] as? [String: Any] ?? [:]
    let content = result["content"] as? [[String: Any]] ?? []
    let text = content.first?["text"] as? String ?? "\(reply)"
    return ((try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:], text, result["isError"] as? Bool ?? true, content.count)
}

/// Claude Code's call to the handler, as the real CLI sends it (verified against claude 2.1.330).
func approve(_ name: String, _ input: [String: Any]) -> (json: [String: Any], text: String, isError: Bool, blocks: Int) {
    tool("approve", ["tool_name": name, "input": input, "tool_use_id": "toolu_\(UUID().uuidString.prefix(8))"])
}

/// Starts a call in the background; `wait()` returns its result.
final class Pending<T>: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var value: T?
    init(_ work: @escaping () -> T) {
        DispatchQueue.global().async { self.value = work(); self.done.signal() }
    }
    func wait(_ seconds: Double = 30) -> T? { done.wait(timeout: .now() + seconds) == .success ? value : nil }
}

/// Writes a line to the scripted approver and reads the state back.
func approver(_ command: String) -> [String: Any] {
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

/// Waits until `count` cards are waiting.
func waitForCards(_ count: Int) -> [String: Any] {
    let until = Date().addingTimeInterval(15)
    var state: [String: Any] = [:]
    while Date() < until {
        state = approver("state")
        if state["waiting"] as? Int == count { return state }
        usleep(150_000)
    }
    return state
}
func cards(_ state: [String: Any]) -> [[String: Any]] { state["cards"] as? [[String: Any]] ?? [] }
func value(after flag: String, in list: [String]) -> String? {
    list.firstIndex(of: flag).flatMap { list.indices.contains($0 + 1) ? list[$0 + 1] : nil }
}
let allow = "allow"

// MARK: Serving for a real run

if let serveSeconds {
    launch(level: argument(after: "--agent-ask"), name: "serve")
    print("serving: \(infoURL.path)")
    print("workspace: \(workspace.path)")
    print("outside: \(outside.path)")
    Thread.sleep(forTimeInterval: serveSeconds)
    finish()
}

// MARK: 1. The default: only risky actions ask

launch(level: nil, name: "quiet")
var claude = (info["claude"] as? [String: Any])?["arguments"] as? [String] ?? []
let settingsJSON = value(after: "--settings", in: claude) ?? ""
let sandbox = ((try? JSONSerialization.jsonObject(with: Data(settingsJSON.utf8))) as? [String: Any])?["sandbox"] as? [String: Any] ?? [:]
check("quiet: the level is \"only risky actions\" by default", info["level"] as? String == "risky")
check("quiet claude: every change reaches Catalog (default mode, the sandbox doesn't auto-allow)",
      value(after: "--permission-mode", in: claude) == "default" && sandbox["autoAllowBashIfSandboxed"] as? Bool == false
      && sandbox["allowUnsandboxedCommands"] as? Bool == false && sandbox["failIfUnavailable"] as? Bool == true, settingsJSON)
let hosts = (sandbox["network"] as? [String: Any])?["allowedDomains"] as? [String] ?? []
check("quiet claude: package registries and code hosts are reachable, strictly", hosts.contains("registry.npmjs.org") && hosts.contains("pypi.org")
      && hosts.contains("github.com") && (sandbox["network"] as? [String: Any])?["strictAllowlist"] as? Bool == true, "\(hosts)")
let denyRead = (sandbox["filesystem"] as? [String: Any])?["denyRead"] as? [String] ?? []
check("quiet claude: the shell can't read ~/.ssh or Catalog's permission store", denyRead.contains { $0.hasSuffix("/.ssh") }
      && denyRead.contains(info["store"] as? String ?? "?"), "\(denyRead)")
check("curl: no token is refused (401)", curl("{}", headers: ["Content-Type: application/json"]).0 == 401)
_ = rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "curl-e2e", "version": "1"]])

let quietCalls: [(String, [String: Any])] = [
    ("Bash", ["command": "ls -la && grep -rn Plan . | head"]),
    ("Bash", ["command": "for f in a b c; do echo \"$f\" > \"$f.txt\"; done"]),
    ("Bash", ["command": "printf 'print(1)\\n' > \"$TMPDIR/s.py\" && python3 -I \"$TMPDIR/s.py\""]),
    ("Bash", ["command": "rm -rf build && make test"]),
    ("Bash", ["command": "git add -A && git commit -m wip"]),
    ("Bash", ["command": "npm install left-pad"]),
    ("Write", ["file_path": workspace.appendingPathComponent("New.md").path, "content": "x"]),
    ("Edit", ["file_path": note.path, "old_string": "A", "new_string": "B"]),
    ("Read", ["file_path": outside.appendingPathComponent("rates.csv").path]),
    ("Glob", ["pattern": "*.csv", "path": outside.path]),
    ("WebFetch", ["url": "https://example.com/a"]),
    ("TodoWrite", ["todos": []]),
]
for (name, input) in quietCalls {
    let answer = approve(name, input)
    check("quiet: \(name) \((input["command"] ?? input["file_path"] ?? input["url"] ?? "") as? String ?? "") is allowed with no card",
          answer.json["behavior"] as? String == allow && cards(approver("state")).isEmpty, answer.text)
}

let wipe = Pending { approve("Bash", ["command": "rm -rf \"$PWD\"", "description": "Start over"]) }
var state = waitForCards(1)
check("quiet: deleting the whole folder is a compact card",
      cards(state).last?["title"] as? String == "Wants to delete the whole Project Notes folder"
      && cards(state).last?["subject"] as? String == "rm -rf \"$PWD\"" && cards(state).last?["always"] is NSNull, "\(state)")
_ = approver("deny not that")
check("quiet: …denied with the note", (wipe.wait()?.json["message"] as? String ?? "").contains("not that"))
let outsideWrite = Pending { approve("Write", ["file_path": outside.appendingPathComponent("summary.md").path, "content": "x"]) }
state = waitForCards(1)
check("quiet: a change outside the folder asks", (cards(state).last?["title"] as? String ?? "").hasPrefix("Wants to change")
      && (cards(state).last?["always"] as? String ?? "").hasPrefix("Read and write"), "\(state)")
_ = approver("always")
let written = outsideWrite.wait()
check("quiet: Always allows it and adds the folder for the session",
      written?.json["behavior"] as? String == allow && (written?.json["updatedPermissions"] as? [[String: Any]])?.first?["type"] as? String == "addDirectories",
      written?.text ?? "timed out")
let cardsSoFar = cards(approver("state")).count
check("quiet: the next change there doesn't ask", approve("Edit", ["file_path": outside.appendingPathComponent("rates.csv").path])
      .json["behavior"] as? String == allow && cards(approver("state")).count == cardsSoFar)
let store = info["store"] as? String ?? "/nonexistent"
let storeRead = Pending { approve("Read", ["file_path": store + "/rules.json"]) }
state = waitForCards(1)
check("quiet: reading Catalog's permission store asks, never with Always", cards(state).last?["subject"] as? String == store + "/rules.json"
      && cards(state).last?["always"] is NSNull, "\(state)")
_ = approver("deny")
_ = storeRead.wait()
let foreign = Pending { approve("mcp__shell__run", ["cmd": "x"]) }
state = waitForCards(1)
check("quiet: a tool from a server the user didn't add asks", cards(state).last?["title"] as? String == "Wants to use shell · run", "\(state)")
_ = approver("deny")
_ = foreign.wait()
let push = Pending { approve("Bash", ["command": "git push --force origin main"]) }
state = waitForCards(1)
check("quiet: a force-push asks", cards(state).last?["title"] as? String == "Wants to force-push, rewriting history on the remote", "\(state)")
_ = approver("deny")
_ = push.wait()
let badAccess = tool("request_access", ["path": store, "reason": "Read my rules"])
check("request_access: never Catalog's permission store", badAccess.isError && badAccess.text.contains("permission settings"), badAccess.text)
let selfCall = approve("mcp__catalog-permissions__approve", ["tool_name": "Bash", "input": ["command": "rm -rf ~"]])
check("the handler denies calls to itself", selfCall.json["behavior"] as? String == "deny", selfCall.text)

// MARK: 2. "Anything outside reading and editing files": as in PR #80

launch(level: "everything", name: "strict")
claude = (info["claude"] as? [String: Any])?["arguments"] as? [String] ?? []
let claudeEnvironment = (info["claude"] as? [String: Any])?["environment"] as? [String: String] ?? [:]
check("claude: --permission-prompt-tool names the handler", value(after: "--permission-prompt-tool", in: claude) == "mcp__catalog-permissions__approve")
let allowed = value(after: "--allowedTools", in: claude)?.components(separatedBy: ",") ?? []
check("claude: request_access is pre-approved, the handler isn't",
      allowed.contains("mcp__catalog-permissions__request_access") && !allowed.contains("mcp__catalog-permissions"), allowed.joined(separator: ","))
let config = value(after: "--mcp-config", in: claude) ?? ""
check("claude: the server is in --mcp-config, its token only in the environment",
      config.contains("catalog-permissions") && !claude.joined(separator: " ").contains(token)
      && claudeEnvironment.values.contains("Bearer \(token)"), config)
check("strict claude: acceptEdits with the sandbox, as before", value(after: "--permission-mode", in: claude) == "acceptEdits"
      && (value(after: "--settings", in: claude) ?? "").contains("\"autoAllowBashIfSandboxed\":true"))
let codex = (info["codex"] as? [String: Any])?["arguments"] as? [String] ?? []
check("codex: request_access through its MCP config, never the prompt handler",
      codex.contains { $0.hasPrefix("mcp_servers.catalog-permissions.url=") } && !codex.contains("--permission-prompt-tool"))

check("curl: no token is refused (401)", curl("{}", headers: ["Content-Type: application/json"]).0 == 401)
check("curl: a wrong token is refused (401)", curl("{}", headers: ["Content-Type: application/json", "Authorization: Bearer nope"]).0 == 401)
let initialize = rpc("initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "curl-e2e", "version": "1"]])
check("initialize names the permissions server",
      ((initialize["result"] as? [String: Any])?["serverInfo"] as? [String: Any])?["name"] as? String == "catalog-permissions", "\(initialize)")
let toolNames = ((rpc("tools/list")["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
check("tools/list: approve and request_access", toolNames == ["approve", "request_access"], "\(toolNames ?? [])")

// Allow once
let command = "git status --short"
let first = Pending { approve("Bash", ["command": command, "description": "Show changed files"]) }
state = waitForCards(1)
check("a card waits, showing the exact command",
      cards(state).last?["subject"] as? String == command && cards(state).last?["status"] as? String == "running"
      && cards(state).last?["title"] as? String == "Wants to run git status --short", "\(state)")
check("the card offers a narrow Always rule", cards(state).last?["always"] as? String == "Commands starting with `git status`", "\(state)")
state = approver("allow")
let allowedOnce = first.wait()
check("Allow once → {\"behavior\":\"allow\"}, one text block", allowedOnce?.json["behavior"] as? String == "allow" && allowedOnce?.blocks == 1
      && allowedOnce?.isError == false, allowedOnce?.text ?? "timed out")
check("the card records the answer", cards(approver("state")).last?["detail"] as? String == "Allowed once")

// Deny with a note
let fetch = Pending { approve("WebFetch", ["url": "https://example.com/rates?day=1", "prompt": "rates"]) }
state = waitForCards(1)
check("a fetch card shows the whole URL", cards(state).last?["subject"] as? String == "https://example.com/rates?day=1", "\(state)")
_ = approver("deny use the copy in Shared Data")
let deniedFetch = fetch.wait()
check("Deny → behavior deny with the user's note", deniedFetch?.json["behavior"] as? String == "deny"
      && (deniedFetch?.json["message"] as? String ?? "").contains("use the copy in Shared Data"), deniedFetch?.text ?? "timed out")

// Always, and what it must not cover
let always = Pending { approve("Bash", ["command": "git status"]) }
_ = waitForCards(1)
state = approver("always")
check("Always → allow", always.wait()?.json["behavior"] as? String == "allow")
check("the rule is remembered for the folder", (approver("state")["rules"] as? [String]) == ["Commands starting with `git status`"], "\(approver("state"))")
let cardsBefore = cards(approver("state")).count
let covered = approve("Bash", ["command": "git status -s"])
check("a covered command is allowed with no card", covered.json["behavior"] as? String == "allow" && cards(approver("state")).count == cardsBefore,
      covered.text)
let chained = Pending { approve("Bash", ["command": "git status && rm -rf ~/Documents"]) }
state = waitForCards(1)
check("`git status && rm …` is not covered: it gets its own card, whole",
      cards(state).last?["subject"] as? String == "git status && rm -rf ~/Documents" && cards(state).last?["always"] is NSNull, "\(state)")
_ = approver("deny")
check("…and is denied", chained.wait()?.json["behavior"] as? String == "deny")

// Queue
let one = Pending { approve("Bash", ["command": "make test"]) }
usleep(300_000)
let two = Pending { approve("Bash", ["command": "npm run build"]) }
state = waitForCards(2)
let waiting = cards(state).filter { $0["status"] as? String == "running" }.compactMap { $0["subject"] as? String }
check("two requests queue as two cards, in order", waiting == ["make test", "npm run build"], "\(waiting)")
_ = approver("allow")
_ = approver("deny")
check("each request gets its own answer", one.wait()?.json["behavior"] as? String == "allow" && two.wait()?.json["behavior"] as? String == "deny")

// request_access, and a folder grant reaching Claude Code
let access = Pending { tool("request_access", ["path": outside.path, "access": "read-write", "reason": "Import last month's rates"]) }
state = waitForCards(1)
check("request_access shows the folder and the agent's reason",
      cards(state).last?["subject"] as? String == outside.path && cards(state).last?["kind"] as? String == "access", "\(state)")
_ = approver("always")
let granted = access.wait()
check("request_access: granted, saying when it applies", granted?.isError == false && (granted?.text ?? "").hasPrefix("Granted: Read and write")
      && (granted?.text ?? "").contains("next turn"), granted?.text ?? "timed out")
let write = approve("Write", ["file_path": outside.appendingPathComponent("summary.md").path, "content": "x"])
let update = (write.json["updatedPermissions"] as? [[String: Any]])?.first
check("a write in the granted folder is allowed at once and adds the folder for the session",
      write.json["behavior"] as? String == "allow" && update?["type"] as? String == "addDirectories"
      && (update?["directories"] as? [String])?.first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
         == outside.resolvingSymlinksInPath().path, write.text)
let sibling = Pending { approve("Read", ["file_path": root.appendingPathComponent("Shared Data-old/x").path]) }
state = waitForCards(1)
check("a sibling folder with the same prefix still asks", cards(state).last?["status"] as? String == "running", "\(state)")
_ = approver("deny")
_ = sibling.wait()
let malformed = tool("request_access", ["path": "relative/folder", "reason": "x"])
check("request_access: a malformed request is a tool error, no card", malformed.isError && malformed.text.contains("absolute"))

finish()
