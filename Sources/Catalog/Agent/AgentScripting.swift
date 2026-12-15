import Foundation

/// Sandboxed scripting for the CLI runs: `python3 -I`, `sed -i`, `awk`,
/// `perl -pi`, `sort`… run without prompts, confined by the OS to the
/// workspace (or the open note's folder) and a per-run scratch folder, with
/// no network. See `docs/agent-tables.md` for what was verified.
///
/// Claude Code: its Bash sandbox (macOS Seatbelt), configured per run with
/// `--settings <json>` (never the user's settings files): sandboxed Bash is
/// auto-approved, `dangerouslyDisableSandbox` is refused
/// (`allowUnsandboxedCommands: false`), the run fails rather than runs
/// unsandboxed if the sandbox can't start, and the network allowlist is
/// empty and strict. Writes are allowed in the working directory and the
/// `--add-dir` folders; when the working directory isn't a scripting root
/// (no workspace and no saved note), `filesystem.denyWrite` takes it away.
///
/// Codex: `workspace-write` (as before) with approvals off, network off,
/// and `/tmp` and `$TMPDIR` excluded; the scratch folder is a writable root.
enum AgentScripting {
    static let preferenceKey = "AgentScriptsInWorkspace"

    /// The Settings toggle, on unless the user turned it off.
    static var isEnabled: Bool {
        get { AppState.defaults.object(forKey: preferenceKey) as? Bool ?? true }
        set { AppState.defaults.set(newValue, forKey: preferenceKey) }
    }

    /// One run's scripting: its scratch folder, and whether the working
    /// directory itself must stay unwritable by scripts.
    struct Plan: Equatable {
        var scratch: URL
        var denyWorkingDirectory: Bool
    }

    /// A run's plan and working directory: a workspace (or an agent's) is
    /// the working directory as always; without one, a saved note's folder
    /// becomes it; with neither, scripts may write only to scratch (Claude
    /// Code denies the working directory; Codex keeps its usual sandbox).
    static func plan(for context: AgentContext, backend: AgentBackend, agent: Bool, scratch: URL) -> (plan: Plan, directory: URL) {
        var directory = context.workingDirectory
        var deny = false
        if !agent, context.workspaceRoot == nil {
            if context.kind == .note, let file = context.fileURL {
                directory = file.deletingLastPathComponent().standardizedFileURL
            } else {
                deny = !backend.isCodex
            }
        }
        return (Plan(scratch: scratch, denyWorkingDirectory: deny), directory)
    }

    /// Where runs keep scratch folders: Catalog's caches (a temporary folder in test mode).
    static var scratchParent: URL {
        let base = AppState.isTesting ? FileManager.default.temporaryDirectory
            : (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("com.grant.catalog", isDirectory: true)
        return base.appendingPathComponent("AgentScratch", isDirectory: true)
    }

    static func makeScratch() throws -> URL {
        let url = scratchParent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func removeScratch(_ url: URL) {
        guard url.standardizedFileURL.path.hasPrefix(scratchParent.standardizedFileURL.path + "/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Claude Code's `--settings` JSON for a run in `directory`; `domains`
    /// are hosts the user let this agent reach (`AgentPermissionRun`).
    static func claudeSettings(_ plan: Plan, directory: URL, domains: [String] = []) -> String {
        var sandbox: [String: Any] = [
            "enabled": true,
            "failIfUnavailable": true,
            "autoAllowBashIfSandboxed": true,
            "allowUnsandboxedCommands": false,
            "network": ["strictAllowlist": true, "allowedDomains": domains],
        ]
        if plan.denyWorkingDirectory {
            sandbox["filesystem"] = ["denyWrite": [directory.standardizedFileURL.path]]
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["sandbox": sandbox], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Codex's `-c` overrides (fresh runs also pass `--add-dir <scratch>`;
    /// `exec resume` takes neither `--sandbox` nor `--add-dir`, so the
    /// scratch folder goes in as a writable root).
    /// `writable` adds folders the user granted (on `exec resume`, as
    /// writable roots); `network` turns the network on, since Codex's
    /// sandbox can't allow single hosts.
    static func codexArguments(_ plan: Plan, resuming: Bool, writable: [String] = [], network: Bool = false) -> [String] {
        var arguments = ["-c", "approval_policy=\"never\"",
                         "-c", "sandbox_workspace_write.network_access=\(network)",
                         "-c", "sandbox_workspace_write.exclude_slash_tmp=true",
                         "-c", "sandbox_workspace_write.exclude_tmpdir_env_var=true"]
        if resuming {
            let roots = [plan.scratch.path] + writable
            arguments += ["-c", "sandbox_workspace_write.writable_roots=[" + roots.map(MCPLaunch.toml).joined(separator: ",") + "]"]
        }
        return arguments
    }

    /// What the system prompt says about scripting.
    static func instructions(_ plan: Plan?, backend: AgentBackend) -> String {
        guard backend.isCLI, let plan else { return "" }
        let scope = plan.denyWorkingDirectory ? "only in your scratch folder (\(plan.scratch.path))"
            : "in the working directory and your scratch folder (\(plan.scratch.path))"
        return """
        Sandboxed scripting: shell commands and scripts (python3 -I, sed -i '', awk, perl -pi, sort…) run without approval, \
        writing \(scope); they can't write elsewhere or reach the network. Use them for bulk text transformations the table \
        tools don't cover (e.g. a regex change across a note); put temporary scripts in the scratch folder. For tables, \
        prefer the table tools.
        """
    }
}
