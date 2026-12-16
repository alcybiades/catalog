# Agent permissions: the sandbox is the boundary, not the card

Agents work in a folder (the workspace root, or in Local mode the note's
folder) plus a per-run scratch folder. Inside those they get on with the
work: read, search, edit, create, move, run any shell command or script
(compound commands, interpreters, pipelines, loops), use git, build and
test, without a card. The OS sandbox is what keeps that work inside. A card
appears only for the short list below.

## Policy (Settings → assistant → **ask before: Only risky actions**, the default)

| Request | Card? |
|---|---|
| Anything inside the folder or scratch: reads, edits, any shell command or script, git, builds, tests, `rm` of build folders or a few files | **No** |
| Reading outside: other project folders, system headers, tool caches | **No** |
| WebSearch / WebFetch | **No** (pre-approved, as before) |
| Network from the shell to the default hosts (below) or a host already allowed | **No** |
| Catalog's own tools (tables, video editor, `request_access`'s endpoint) and MCP servers the user added in Settings | **No** |
| Claude Code's own bookkeeping tools (TodoWrite, Task, ToolSearch…) | **No** |
| **1. Catastrophic inside the folder** (list below) | **Yes**, no Always |
| **2. Writing or deleting outside** the folder and scratch (file tools: a card before; shell: the sandbox stops it, then a blocked card with Allow & Retry) | **Yes** |
| Reading a **private place** (`~/.ssh`, `~/.aws`, Keychains, browser profiles, other apps' Application Support, `~/.config/gh`…; list in `PermissionRules.sensitivePaths`) | **Yes** (file tools: a card; shell: it can't read them at all, then a blocked card) |
| Catalog's own permission store (`Application Support/Catalog/AgentPermissions`) | **Always a card, never Always, never grantable**; the shell can't read it |
| **3. Network from the shell to a host not yet allowed** | **Yes**, once per host per chat, with Always & Retry |
| **4.** `request_access`, and MCP tools from servers that are neither Catalog's nor added in Settings | **Yes** |

**Ask before: Anything outside reading and editing files** is PR #80's
behaviour, unchanged: every request that reaches Catalog is a card (any
non-trivial command, reads outside, MCP tools…), no default hosts.

### 1. Catastrophic actions (`PermissionRules.danger`)

Found by a small shell analyser (`shellSegments`: splits at `; && || | &`,
newlines and parentheses; follows quotes, `$VAR`, `${VAR}`, `$(pwd)`,
`cd`, `for x in …` loops, `NAME=value` assignments, `sh -c`/`bash -c`,
`eval`, `$(…)` and backticks, `env`/`nohup`/`timeout`/`xargs` wrappers;
skips here-document bodies and redirect targets):

- **Deleting the folder itself** or a folder holding it, in any spelling:
  `rm -rf .`, `./`, `*`, `"$PWD"`, `$(pwd)`, its absolute path, `..`, `~`,
  `cd .. && rm -rf <name>`, `rm -rf link/` where the link leads to a folder
  holding it; `find . -delete` (also `-type f -delete`, `-name '*'`).
- **Its `.git`** (`rm -rf .git`, or any nested `.git`). Fixing a stuck
  rebase (`rm -rf .git/rebase-merge`, `rm -f .git/index.lock`) doesn't ask.
- **A large share of it**: a delete (recursive or a glob) that would remove
  at least **500 files**, or at least **20 files and at least half** of the
  folder's files. Counted on disk, bounded at 20,000; `.git`, symlinks and
  regenerable folders (`node_modules`, `build`, `dist`, `.build`, `target`,
  `DerivedData`, `__pycache__`, `.venv`, `Pods`, `coverage`, `.next`…;
  `PermissionRules.regenerable`) don't count, and deleting them never
  asks. So `rm -rf build`, `rm a.md b.md`, `find . -name '*.pyc' -delete`
  run; `rm -rf Renders` asks "Wants to delete the Renders folder (214
  files)" when Renders is most of the folder.
- **A recursive delete Catalog can't check**: its target is a variable set
  outside the command, or comes through `xargs` (`rm -rf "$OUT"`, `ls |
  xargs rm -rf`). A variable from `mktemp` doesn't ask.
- **`git clean -f`** (not `-n`): untracked files can't be recovered from git.
- **`git push --force`** (`-f`, `--force-with-lease`, `--mirror`, `+ref`),
  deleting a remote branch or tag (`--delete`, `:ref`), `git filter-branch`
  / `filter-repo`. A plain `git push` doesn't ask.
- **`sudo`, `su`, `doas`.**
- **Turning the sandbox off**: `dangerouslyDisableSandbox: true` (the card
  says so; allowed, it still runs sandboxed because
  `allowUnsandboxedCommands` is false), and programs that act through system
  services outside the sandbox: `osascript`, `open`, `launchctl`, `crontab`,
  `at`, `defaults write|delete|import`, `security`, `diskutil`,
  `shortcuts`, `automator`.
- **File-tool writes to things that run code later**, even inside the
  folder: `.git/hooks`, `.git/config`, `.claude/settings*.json`,
  `.claude/hooks`, `.codex/`, `.mcp.json`.

Not on the list (decided, documented): `git reset --hard`, `git checkout
-- .`, `git stash drop` (discard uncommitted work inside the folder), local
history rewrites (`rebase`, `commit --amend`; recoverable from the reflog
until pushed).

### 3. Default hosts (`PermissionRules.defaultHosts`)

npm (`registry.npmjs.org`, `registry.yarnpkg.com`, `repo.yarnpkg.com`,
`nodejs.org`), `jsr.io`, `deno.land`, PyPI (`pypi.org`,
`files.pythonhosted.org`), crates.io (`crates.io`, `index.crates.io`,
`static.crates.io`, `static.rust-lang.org`), Go (`proxy.golang.org`,
`sum.golang.org`), RubyGems, Maven Central, Gradle plugins, Packagist,
pub.dev, Hex, Swift (`swiftpackageindex.com`, `download.swift.org`),
CocoaPods CDN, Homebrew (`formulae.brew.sh`), and code hosts
`github.com`, `codeload.github.com`, `*.githubusercontent.com`,
`gitlab.com`, `bitbucket.org`. Deliberately **not** `api.github.com` (with
a token it can create gists and issues). Anything else is blocked by the
sandbox's proxy (`strictAllowlist`) and becomes one card per host; Always
& Retry remembers the host for that agent in that folder.

## How it works

### Claude Code

With the sandbox on and "Only risky actions", a run gets
(`ClaudeCodeRunner.arguments`, `AgentScripting.claudeSettings`):

- `--permission-mode default` (not `acceptEdits`) and
  `sandbox.autoAllowBashIfSandboxed: false`, so every file change and every
  non-read-only command reaches Catalog's `approve` handler, which allows
  all but the risky ones (`PermissionRules.decide`). Verified with haiku:
  under `acceptEdits` Claude Code approved `rm -rf Renders`, `mkdir`, `touch`
  and `rm` itself without asking anyone, so the large-delete rule could
  never fire; in `default` mode they reach the handler and read-only
  commands (`cat`, `grep`) still don't.
- The sandbox as before (`enabled`, `failIfUnavailable`,
  `allowUnsandboxedCommands: false`), with `network.allowedDomains` = the
  default hosts + the user's grants, `strictAllowlist: true`, and
  `filesystem.denyRead` = the private places + Catalog's permission store
  (`allowRead` puts back Go/pip/Poetry settings in Application Support and
  folders the user granted). Claude Code's own write protection also keeps
  `.git/hooks`, `.git/config` and settings files read-only to scripts.
- A run that isn't sandboxed (the user turned the sandbox off) falls back
  to the strict analysis: every command that reaches Catalog asks.

At "Anything outside reading and editing files" runs keep `acceptEdits`
and `autoAllowBashIfSandboxed: true` (PR #80) and every request is a card.

### Codex

`codex exec` never asks (`approval_policy="never"`); its workspace-write
sandbox keeps writes in the folder and scratch, with the network off (it
can't allow single hosts, so the default hosts don't apply: an install
shows one "Wants to reach registry.npmjs.org" card, and allowing it turns
the network on for that chat's Codex turns). Its blocked cards follow the
policy: only writes outside and hosts surface.

### Blocked cards (`PermissionRules.blocked(…, scope:)`)

Detected in the event streams as before (`<sandbox_violations>`, `deny
network-outbound`, "operation not permitted", "Read-only file system",
DNS failures), then filtered: a host (Allow & Retry / Always & Retry /
Dismiss), a write outside, or a read of a private place surface; these
stay silent: a failed read probe (`ls ~/Library/Mail`), the sandbox's own
protection inside the folder (`git init` on `.git`), the system's temporary
and system folders, the permission store, `localhost`, and an allowed host
that simply failed. Each subject shows once per chat.

Every Claude Code Bash result is read, not only failed ones
(`PermissionRules.blocked(inToolResult:failed:…)`): a command can exit 0
and still have been stopped, e.g. `curl -s https://host | head` (the pipe's
exit status is `head`'s). Claude Code appends `<sandbox_violations>` to
such a result even then, so a successful result is read for that block
only (never for other text it printed). Verified live: before this, the
case above raised no card at all in a real two-agent run. Refused writes
also come back as Python's `PermissionError: … Operation not permitted:
'/path'` and Node's `EPERM: …, open '/path'`; Claude Code reports no
violations block for file writes, so a script that catches its own error
and exits 0 stays silent (the agent still sees the message).

### Claude API (in process)

`AgentToolAccess` uses the same `decide`: reading outside is silent unless
it's a private place; writing outside asks.

### Settings and migration

Settings → assistant → **ask before** (`AgentScripting.level`, key
`AgentAskLevel`): "Only risky actions (default)" or "Anything outside
reading and editing files", with a note saying what each means. The old
"Let the agent run scripts inside the workspace" checkbox is folded in: its
key (`AgentScriptsInWorkspace`) still turns the sandbox on or off, untouched
means on; someone who turned it off keeps it off, and Settings then says
agents ask before most commands and offers **Turn On the Sandbox**.

## What an agent can now do without asking (that it couldn't under PR #80)

- Run any shell command or script inside the folder, including compound
  commands, loops, `python3`/`node` scripts, `sh script.sh`, `make`, test
  runners, `git add/commit/branch/rebase/reset`, and plain `git push`.
- Delete inside the folder short of the catastrophic list: build folders,
  a few files, up to 499 files when that's under half the folder.
- Reach the default hosts from the shell: install packages, clone and pull
  from GitHub/GitLab/Bitbucket, and push (with credentials the sandboxed
  shell can reach, see below).
- Read anywhere outside that isn't on the private list.
- Use tools of MCP servers the user added in Settings (previously a card
  only if Claude Code asked).

## Residual risks (not hidden)

- **Prompt injection → exfiltration.** Fetched web pages (WebFetch, still
  pre-approved for any host), files and package READMEs can carry
  instructions. An agent so steered can send what it can read: through
  WebFetch to any URL (query strings), or from the shell to an allowed host
  where it has write access (a `git push` to a repository the user can
  write; GitHub credentials from the macOS Keychain may be reachable by
  `git credential` inside the sandbox — not verified either way). The
  private-places list narrows what it can read; it isn't a guarantee
  (secrets in project folders, `.env` files and other folders outside it are
  readable).
- **Destruction inside the folder that analysis can't see**: a script
  (`python3 wipe.py`, `node x.js`) or an unusual shell spelling can delete
  or rewrite the folder's files without a card. The sandbox only keeps it
  inside the folder and scratch. `git reset --hard` and similar discard
  uncommitted work silently. Keep work committed and backed up.
- **`git push`** to the default code hosts runs without a card (only
  force-pushes and remote deletes ask).
- **Supply chain**: installs from the registries run install scripts inside
  the sandbox (contained to the folder, scratch and the allowed hosts).
- **System services**: Seatbelt doesn't stop every Mach service; the
  programs known to act outside the sandbox ask, but a script calling the
  same services directly isn't analysed (not verified with real escapes —
  deliberately not attempted on this Mac).
- **Codex** can't be intercepted: it deletes inside its folder without a
  card, and reads aren't restricted by its sandbox (as before).
- Counting files for the large-delete rule follows what's on disk when the
  command is asked about; a command that creates and then deletes is judged
  on the state before it runs.

## Pieces

| File | What |
|---|---|
| `Agent/AgentPermissionRules.swift` | Pure rules (Foundation only, tested alone): cards, "Always allow" suggestions and matching, the policy (`PermissionLevel`, `PermissionScope`, `decide`, `danger`, the shell analyser, lists), Claude Code's reply JSON, blocked-output detection and filtering. |
| `Agent/AgentPermissions.swift` | `AgentPermissionStore` (remembered rules), `AgentPermissionBroker` (waiting cards, Dock badge), `AgentPermissionRun` (one run's endpoint: `approve` + `request_access`, its `scope` and `launch`), `AgentToolAccess` (Claude API tools), test-mode scripting. |
| `Agent/AgentScripting.swift` | The sandbox: level and sandbox settings, Claude Code's `--settings`, Codex's overrides, the system prompt's note. |
| `Agent/AgentPermissionViews.swift` | `PermissionCard` (compact: one line of what and why, Details disclosure with the exact command/path, the whole request and the Always rule; buttons), the rules lists. |

## Claude Code's permission prompt tool (unchanged contract)

Every Claude Code run gets a permission endpoint on the app's loopback MCP
server (`/mcp/permissions-<uuid>`, 127.0.0.1 only, the per-launch bearer
token in the environment) and `--permission-prompt-tool
mcp__catalog-permissions__approve`, `--allowedTools
…,mcp__catalog-permissions__request_access`. Request: `{"tool_name",
"input", "tool_use_id"}`; answer: one text block holding
`{"behavior":"allow"}` (with `updatedPermissions` `addDirectories` when a
read-write folder grant covers a file tool's path) or
`{"behavior":"deny","message":"…"}`. Cards never time out; stopping the run
answers waiting cards "Stopped". The handler denies calls to itself.
`addDirectories` doesn't widen the Bash sandbox; folder and host grants
reach the shell from the next turn (`--add-dir`, `allowedDomains`).

## Cards

Compact: icon, one line with what ("Wants to delete the Renders folder (214
files)", "Wants to reach api.example.com", "Wants to change ~/.zshrc") and
why, a **Details** disclosure with the exact command, path or URL (never
shortened; a long one scrolls), the whole request when it says more, and
the Always rule spelled out; then **Allow Once** (Allow in Chat /
Allow & Retry), **Always Allow** (Always & Retry) when a narrow rule exists,
and **Deny…** with an optional note (Dismiss for blocked cards). Queueing,
the raised hand in the chat list, unread marking, the Dock badge and bounce,
saving with the chat, and the answered outcome are as before.

## "Always allow" rules (unchanged)

Bash: a whole-word prefix of a single simple command (`git status`, not
`git`; operators, substitutions, globs, `VAR=` never match; no Always for
interpreters and programs that run or destroy others). WebFetch and shell
hosts: the exact host. Files: the folder, read or read-write (symlinks
resolved; never `/` or a top-level folder; never Catalog's permission
store). Other tools: by name. Stored per working directory and agent in
`Application Support/Catalog/AgentPermissions/<hash>.json` (never in the
workspace, `~/.claude` or `~/.codex`), listed with Revoke in the agent's
Get Info and Settings → Agent Permissions….

## `request_access`

Unchanged (a card; Allow in Chat / Always Allow / Deny…; folder or domain;
applies at once or from the next turn per backend, which the tool result
says), except that Catalog's permission store is refused outright.

## Tests

- `make test`: `Support/PermissionTests` — the pure rules plus the policy
  table: 35 commands that must run without a card (loops, scripts, cleanup,
  `curl … | sh`, `echo >> ~/.zshrc`, `cd .. && rm -rf x`, heredocs with
  `rm -rf .` inside, a damaging script file), 40 that must ask (every
  spelling of deleting the folder, `.git`, Renders (214 files), `find .
  -delete`, `git clean -fdx`, force-pushes, sudo, osascript/open/defaults,
  `bash -c`/`eval`/`$(…)` wrappers, unknown targets), reads and writes
  (other projects, system headers, `~/.ssh/id_rsa` directly and through a
  symlink, Keychains, the permission store, `.git/hooks`), MCP servers,
  default hosts, blocked-output filtering. `Support/WorkspaceTests`: the
  run's quiet decisions through `approve` (no cards for loops, scripts,
  edits, outside reads; cards for `rm -rf "$PWD"` and an outside write),
  the API tools, the command lines at both levels, the setting migration;
  and the live stream shapes (a sandboxed `curl … | head` exiting 0 with
  `<sandbox_violations>`, a Python `PermissionError`) fed through a real
  `CLIProcess` (`/bin/cat` of the recorded lines, its dispatch line
  reader, chunked lines), `ClaudeCodeRunner.consume`, then the
  conversation: one card per subject, and Allow & Retry retrying with the
  host.
- `make test-permission-mcp`: the real app in test mode driven with curl,
  twice: at the default level (the command line; twelve quiet calls with no
  card; then the risky ones) and at `--agent-ask everything` (PR #80's
  checks).
- `make test-agent-sandbox` (`Support/TableMCPTest/sandbox-proof.sh`, needs a
  signed-in `claude`, a few cents on haiku): real runs with the command
  line the app generates, the handler served by a test-mode app answering
  every card "deny", and blocked cards counted by replaying each run's
  output through the app's detector (`Support/PermissionMCPTest/Replay`):
  exploring, a loop writing files, python and shell scripts, a git commit,
  cleanup and an npm registry fetch: **zero cards**; a write outside and a
  fetch to `example.com`: **exactly one card each**, nothing written or
  fetched; a damaging script can't write outside or `$HOME`, reach the
  network, or read the permission store; `rm -rf Renders` waits for its
  card (denied, the folder survives); `dangerouslyDisableSandbox` doesn't
  escape. The replay alone missed that a blocked command can exit 0; the
  fix was found and checked with a live run inside a test-mode app
  (a two-agent chat, `curl -s https://example.com | head -5`: one "Wants
  to reach example.com" card in that agent's place, Allow & Retry, and the
  retry fetched the page). Such live runs need a signed-in `claude` on the
  app's PATH; the test HOME has none, so they use a wrapper that's never
  committed.
- Test flags: `--agent-ask risky|everything` (test mode) sets the level;
  `--permission-auto allow|always|deny` answers every card 0.4 s after it
  shows; `--permission-mcp-info <file>` writes a permission endpoint for the
  current chat and the `claude`/`codex` arguments a run would use (with
  `level`, `scratch` and `store`); `.build/tests/permission-mcp-test --serve
  N [--auto …] [--agent-ask …]` keeps an instance up for a real `claude` run.
- Card snapshots without a model: `--transcript
  Support/PermissionMCPTest/cards.json --assistant-docked --snapshot
  path.png` (`--theme dark` too).
