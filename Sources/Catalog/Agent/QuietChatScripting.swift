import Foundation

/// Test-mode flags for the quiet chat (docs/multi-agent.md, "Quiet chat").
/// `--chat-details <Agent name|assistant|crowd>` opens that agent's work
/// details once the transcript is up: its status row's while it works (or
/// the crowd row's), else its latest message's. Snapshots save the popover
/// as `path-child1.png`.
@MainActor enum QuietChatScripting {
    static let valueFlags: Set<String> = ["--chat-details"]

    static func run(args: [String], session: @escaping () -> AgentSession?) {
        guard AppState.isTesting, let index = args.firstIndex(of: "--chat-details"), index + 1 < args.count else { return }
        let target = args[index + 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { session()?.requestWorkDetails(target) }
    }
}
