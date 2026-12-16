import Foundation

// Replays a real `claude -p --output-format stream-json` log through the
// app's blocked-output detector (`PermissionRules.blocked` with the run's
// scope), exactly as `ClaudeCodeRunner` does for failed Bash results, and
// prints the blocked cards the chat would show (once per subject, as
// `AgentConversation.showBlocked` does) as JSON. Used by
// `Support/TableMCPTest/sandbox-proof.sh` (`make test-agent-sandbox`),
// because a test-mode app has no Claude Code sign-in to run the CLI itself.
//
//   permission-replay <log.jsonl> <root> <scratch> [granted host…]

let arguments = CommandLine.arguments
guard arguments.count >= 4, let text = try? String(contentsOfFile: arguments[1], encoding: .utf8) else {
    print("usage: permission-replay <log.jsonl> <root> <scratch> [host…]")
    exit(2)
}
let scope = PermissionScope(root: URL(fileURLWithPath: arguments[2]), scratch: URL(fileURLWithPath: arguments[3]), sandboxed: true,
                            level: .risky, hosts: PermissionRules.defaultHosts + arguments.dropFirst(4))
var commands: [String: String] = [:]
var seen = Set<String>()
var cards: [[String: String]] = []
for line in text.split(separator: "\n") {
    guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
    for block in content {
        if block["type"] as? String == "tool_use", block["name"] as? String == "Bash", let id = block["id"] as? String {
            commands[id] = (block["input"] as? [String: Any])?["command"] as? String ?? ""
        }
        guard block["type"] as? String == "tool_result",
              let id = block["tool_use_id"] as? String, let command = commands[id] else { continue }
        let output = (block["content"] as? String)
            ?? (block["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        for ask in PermissionRules.blocked(inToolResult: output, failed: block["is_error"] as? Bool == true, command: command, scope: scope) where seen.insert(ask.tool + "|" + ask.subject).inserted {
            cards.append(["title": ask.title, "subject": ask.subject, "tool": ask.tool])
        }
    }
}
let data = try JSONSerialization.data(withJSONObject: ["blocked": cards], options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
print(String(decoding: data, as: UTF8.self))
