import Foundation

// The pure rules behind agent permission cards (AgentPermissionRules.swift):
// shell command analysis, "Always allow" prefixes, rule matching, request
// cards, Claude Code's answer format and blocked-output detection.

var failures = 0
func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition { print("PASS \(name)") } else {
        failures += 1
        print("FAIL \(name)" + (detail().isEmpty ? "" : " — \(detail())"))
    }
}

// MARK: Shell commands

check("simple command splits into words", PermissionRules.simpleWords("git status --short") == ["git", "status", "--short"])
check("quotes are honoured", PermissionRules.simpleWords("echo 'a;b' \"c d\"") == ["echo", "a;b", "c d"])
for compound in ["git status; rm -rf ~", "git status && rm -rf ~", "git status || rm x", "git status | sh", "git status & rm x",
                 "git status $(rm -rf ~)", "git status `rm -rf ~`", "git status > ~/.zshrc", "git status < x", "FOO=1 git status",
                 "git status\nrm -rf ~", "git log \"--format=$(rm x)\"", "git status ${HOME}", "(git status)", "git add *.md",
                 "git status # comment", "git status 'unclosed", "git status \\\nrm"] {
    check("not a simple command: \(compound.debugDescription)", PermissionRules.simpleWords(compound) == nil)
}

check("prefix: git subcommand", PermissionRules.commandPrefix("git status --short") == "git status")
check("prefix: npm test", PermissionRules.commandPrefix("npm test -- --watch") == "npm test")
check("prefix: plain program", PermissionRules.commandPrefix("ls -la Notes") == "ls")
check("prefix: none for rm", PermissionRules.commandPrefix("rm -rf build") == nil)
check("prefix: none for interpreters", PermissionRules.commandPrefix("python3 tool.py") == nil)
check("prefix: none for sudo/env/xargs", ["sudo ls", "env ls", "xargs rm"].allSatisfy { PermissionRules.commandPrefix($0) == nil })
check("prefix: none for git options before the subcommand", PermissionRules.commandPrefix("git -C /tmp status") == nil)
check("prefix: none for a compound command", PermissionRules.commandPrefix("git status && rm -rf ~") == nil)

check("match: same prefix, more arguments", PermissionRules.command("git status -s", matches: "git status"))
check("match: exact", PermissionRules.command("git status", matches: "git status"))
check("no match: another subcommand", !PermissionRules.command("git stash drop", matches: "git status"))
check("no match: a longer word", !PermissionRules.command("git statusx", matches: "git status"))
check("no match: rm riding on git status", !PermissionRules.command("git status; rm -rf ~", matches: "git status"))
check("no match: rm after &&", !PermissionRules.command("git status && rm -rf ~", matches: "git status"))
check("no match: pipe to a shell", !PermissionRules.command("git status | sh", matches: "git status"))
check("no match: substitution", !PermissionRules.command("git status $(rm -rf ~)", matches: "git status"))
check("no match: git -c", !PermissionRules.command("git status -c alias.x=y", matches: "git status"))
check("no match: a program that is never remembered", !PermissionRules.command("rm -rf x", matches: "rm"))

// MARK: Rules

let workspace = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("perm-tests-\(UUID().uuidString)")
let data = workspace.appendingPathComponent("Data")
let other = workspace.appendingPathComponent("Data-other")
let outside = workspace.appendingPathComponent("Outside")
try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
try FileManager.default.createSymbolicLink(at: data.appendingPathComponent("escape"), withDestinationURL: outside)
defer { try? FileManager.default.removeItem(at: workspace) }

let readData = PermissionRule(kind: .folder, value: data.path)
let writeData = PermissionRule(kind: .folder, value: data.path, write: true)
let git = PermissionRule(kind: .command, value: "git status")
let example = PermissionRule(kind: .domain, value: "example.com")
let krea = PermissionRule(kind: .tool, value: "mcp__krea__generate")

func covers(_ rule: PermissionRule, _ tool: String, _ input: [String: Any]) -> Bool {
    PermissionRules.covers(rule, tool: tool, input: input, root: workspace)
}
check("folder read rule covers Read inside", covers(readData, "Read", ["file_path": data.appendingPathComponent("a.csv").path]))
check("folder read rule covers Grep inside", covers(readData, "Grep", ["pattern": "x", "path": data.path]))
check("folder read rule doesn't cover Write", !covers(readData, "Write", ["file_path": data.appendingPathComponent("a.csv").path]))
check("folder write rule covers Edit", covers(writeData, "Edit", ["file_path": data.appendingPathComponent("a.csv").path]))
check("folder rule doesn't cover a sibling with the same prefix", !covers(readData, "Read", ["file_path": other.appendingPathComponent("a").path]))
check("folder rule doesn't cover .. out of it", !covers(readData, "Read", ["file_path": data.path + "/../Outside/a"]))
check("folder rule doesn't follow a symlink out", !covers(readData, "Read", ["file_path": data.appendingPathComponent("escape/a").path]))
check("relative paths resolve against the root", covers(readData, "Read", ["file_path": "Data/a.csv"]))
check("command rule covers its prefix", covers(git, "Bash", ["command": "git status --short"]))
check("command rule doesn't cover a chained rm", !covers(git, "Bash", ["command": "git status && rm -rf ~"]))
check("domain rule covers its host", covers(example, "WebFetch", ["url": "https://example.com/page"]))
check("domain rule is case-insensitive", covers(example, "WebFetch", ["url": "https://EXAMPLE.com/"]))
check("domain rule doesn't cover a subdomain", !covers(example, "WebFetch", ["url": "https://evil.example.com/"]))
check("domain rule doesn't cover a lookalike", !covers(example, "WebFetch", ["url": "https://example.com.evil.org/"]))
check("domain rule doesn't cover userinfo tricks", !covers(example, "WebFetch", ["url": "https://example.com@evil.org/"]))
check("tool rule covers the tool", covers(krea, "mcp__krea__generate", ["prompt": "fox"]))
check("tool rule never covers Bash", !covers(PermissionRule(kind: .tool, value: "Bash"), "Bash", ["command": "rm -rf ~"]))
check("allows: any rule", PermissionRules.allows([readData, git], tool: "Bash", input: ["command": "git status"], root: workspace))

// MARK: Suggestions and cards

check("suggest: Bash prefix", PermissionRules.suggestion(tool: "Bash", input: ["command": "git status"], root: workspace) == git)
check("suggest: nothing for a compound command", PermissionRules.suggestion(tool: "Bash", input: ["command": "cd x && make"], root: workspace) == nil)
check("suggest: WebFetch host", PermissionRules.suggestion(tool: "WebFetch", input: ["url": "https://example.com/a"], root: workspace) == example)
check("suggest: a file's folder, read", PermissionRules.suggestion(tool: "Read", input: ["file_path": data.appendingPathComponent("a.csv").path], root: workspace) == readData)
check("suggest: a file's folder, write", PermissionRules.suggestion(tool: "Write", input: ["file_path": data.appendingPathComponent("a.csv").path], root: workspace) == writeData)
check("suggest: never / itself", PermissionRules.suggestion(tool: "Read", input: ["file_path": "/etc"], root: workspace) == nil)
check("suggest: an MCP tool by name", PermissionRules.suggestion(tool: "mcp__krea__generate", input: [:], root: workspace) == krea)

let longCommand = "echo start\n" + String(repeating: "echo line\n", count: 40) + "rm -rf ~/Documents"
let bashCard = PermissionRules.ask(tool: "Bash", input: ["command": longCommand, "description": "Clean up"], root: workspace)
check("card: shows the whole command, tail included", bashCard.subject == longCommand && bashCard.subject.hasSuffix("rm -rf ~/Documents"))
check("card: says what the agent said", bashCard.reason.contains("Clean up"))
check("card: no Always for a multi-line command", bashCard.suggestion == nil)
let fetchCard = PermissionRules.ask(tool: "WebFetch", input: ["url": "https://example.com/a?b=c"], root: workspace)
check("card: a fetch shows its URL", fetchCard.subject == "https://example.com/a?b=c" && fetchCard.suggestion == example)
let mcpCard = PermissionRules.ask(tool: "mcp__krea__generate", input: ["prompt": "fox"], root: workspace, serverNames: ["krea": "Krea"])
check("card: an MCP tool names its server", mcpCard.title == "Use Krea · generate" && mcpCard.subject.contains("fox"))

switch PermissionRules.accessAsk(["path": data.path, "access": "read-write", "reason": "Import the CSVs"]) {
case .success(let ask): check("request_access: a folder", ask.kind == .access && ask.subject == data.path && ask.suggestion == writeData)
case .failure(let error): check("request_access: a folder", false, error.message)
}
switch PermissionRules.accessAsk(["domain": "https://API.Example.com/v1", "reason": "Fetch rates"]) {
case .success(let ask): check("request_access: a domain from a URL", ask.subject == "api.example.com")
case .failure(let error): check("request_access: a domain from a URL", false, error.message)
}
check("request_access: needs a reason", (try? PermissionRules.accessAsk(["path": data.path]).get()) == nil)
check("request_access: needs an absolute path", (try? PermissionRules.accessAsk(["path": "Data", "reason": "x"]).get()) == nil)
check("request_access: not the whole disk", (try? PermissionRules.accessAsk(["path": "/", "reason": "x"]).get()) == nil)
check("request_access: a real host name", (try? PermissionRules.accessAsk(["domain": "not a host", "reason": "x"]).get()) == nil)

// MARK: Claude Code's answer format (verified against claude 2.1.330)

func json(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}
check("reply: allow is {\"behavior\":\"allow\"}", PermissionRules.reply(.allowOnce) == "{\"behavior\":\"allow\"}")
let withFolder = json(PermissionRules.reply(.always(writeData), addDirectory: data.path))
let update = (withFolder["updatedPermissions"] as? [[String: Any]])?.first
check("reply: a folder grant adds the directory for the session",
      withFolder["behavior"] as? String == "allow" && update?["type"] as? String == "addDirectories"
      && update?["destination"] as? String == "session" && (update?["directories"] as? [String]) == [data.path])
let denied = json(PermissionRules.reply(.deny(note: "use the copy in Data")))
check("reply: deny carries the user's note", denied["behavior"] as? String == "deny" && (denied["message"] as? String ?? "").contains("use the copy in Data"))

// MARK: Blocked output

let sandboxOutput = "Exit code 56\nHTTP/1.1 403 host is not on the allow list\n<sandbox_violations>\ndeny network-outbound example.com:443 (host is not on the allow list)\n</sandbox_violations>"
let network = PermissionRules.blocked(inOutput: sandboxOutput, command: "curl -sI https://example.com")
check("blocked: Claude Code's sandbox network denial", network.count == 1 && network.first?.subject == "example.com"
      && network.first?.suggestion == example && network.first?.kind == .blocked)
let write = PermissionRules.blocked(inOutput: "Exit code 1\n(eval):1: operation not permitted: \(outside.path)/b.txt", command: "echo x > \(outside.path)/b.txt")
check("blocked: a write outside the sandbox", write.first?.subject == outside.path && write.first?.suggestion?.write == true,
      String(describing: write.first))
let codexDNS = PermissionRules.blocked(inOutput: "curl: (6) Could not resolve host: example.com\n", command: "curl -sS https://example.com")
check("blocked: Codex's network-off sandbox", codexDNS.first?.subject == "example.com")
check("blocked: an ordinary failure isn't a block", PermissionRules.blocked(inOutput: "error: no such file\n", command: "cat x").isEmpty)
let deniedCard = PermissionRules.denied(tool: "Bash", input: ["command": "git push"], root: workspace)
check("denied: a CLI denial becomes a blocked card", deniedCard.kind == .blocked && deniedCard.subject == "git push"
      && deniedCard.suggestion?.value == "git push")

// MARK: Saving

let decoded = try? JSONDecoder().decode(PermissionAsk.self, from: JSONEncoder().encode(bashCard))
check("card round-trips through JSON", decoded == bashCard)
let minimal = try? JSONDecoder().decode(PermissionAsk.self, from: Data(#"{"kind":"tool","title":"Run a shell command","subject":"make"}"#.utf8))
check("a fixture may leave out the optional parts", minimal?.full == "make" && minimal?.suggestion == nil)
let rule = try? JSONDecoder().decode(PermissionRule.self, from: Data(#"{"kind":"folder","value":"/tmp/x"}"#.utf8))
check("a rule may leave out write and created", rule?.write == false)

print(failures == 0 ? "All permission checks passed" : "\(failures) permission check(s) failed")
exit(failures == 0 ? 0 : 1)
