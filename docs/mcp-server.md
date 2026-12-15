# Connected agents: Catalog's MCP server

Catalog can run an MCP server of its own so that agents outside the app
(Claude Code, Codex, Claude Desktop, Cursor, any MCP client) can browse
the folders you choose, read them, and, where you allow it, change them. A
"repository" is simply a folder you share with a connection.

It is **off by default**. In this build it listens on **127.0.0.1 only**:
apps on this Mac can connect, nothing else can (see "Beyond this Mac").

It is separate from `AgentToolServer`, the per-run server Catalog's own
assistant uses (random port, per-launch token, one window's tools). The
code is in `Sources/Catalog/Agent/Inbound/`.

## Using it

Settings → **connected agents** → Manage… opens the Connected Agents window:

1. Turn on **Let agents connect to Catalog**. The port is fixed (default
   47100, any 1024–65535) so agents' configurations survive a relaunch. If
   another app holds the port, the status line says so.
2. **New Connection…**: a name ("Krea Bots"), and folders: the ones open in
   Catalog, or any via Choose Folder…. Each folder is **read only** (the
   default) or **read & write**.
3. Catalog shows the connection's token **once**, with configurations to
   paste:
   - Claude Code: `claude mcp add --transport http catalog http://127.0.0.1:47100/mcp --header "Authorization: Bearer ctlg_…"`
   - `mcp.json` (Claude Desktop, Cursor and others): `{"mcpServers": {"catalog": {"type": "http", "url": "…", "headers": {"Authorization": "Bearer ctlg_…"}}}}`
   - Codex: `export CATALOG_MCP_TOKEN=ctlg_…` and `codex mcp add catalog --url … --bearer-token-env-var CATALOG_MCP_TOKEN`
4. Each connection shows when it was last used, by which client and
   protocol version ("claude-code 2.1.330 · MCP 2026-07-28"), and its recent
   activity: every tool call with its path, time and outcome (the last 200;
   hover for the error or summary). Its ⋯ menu edits the name and folders
   (effective on the next request), makes a new token (the old one stops at
   once), clears the log, or revokes the connection.

Grants are plain folders, so a future grouping (workspaces) maps onto a list
of them.

## Tools

Paths are `"<repo>/<path inside it>"`, e.g. `notes/Projects/plan.md`; the
repository name is the folder's name (made unique with `-2`, …). Absolute
paths, `.`/`..`, hidden names and `agent-memories` are refused. Local
absolute paths never appear in results (a repository's folder reads as its
name).

| Tool | What it does |
|---|---|
| `repos_list` | The connection's repositories and their access. |
| `files_list` | A folder's entries (folders first, then by name, as in the sidebar), with type (`file`, `folder`, `link`), size and modified time; `depth` 1–5; paginated by `cursor`/`limit`. Hidden files (dot names and the hidden flag) and agent data aren't listed; links and packages aren't descended into. |
| `files_read` | Text exactly as stored from line `offset` for `limit` lines (default 2000; replies capped at 200,000 characters), with `fileVersion`, line count and `more`. Images come back as MCP image content (as stored when PNG/JPEG/GIF/WebP up to 4 MB and 2048 px, else scaled to 2048 px as JPEG, or PNG with alpha). Other binaries: kind, MIME type, size, version. An open note is read from its tab, unsaved edits included (`openTab`, `unsavedEdits`). |
| `files_search` | Name and/or content (`mode`), substring, case-insensitive by default, across every repository or under `path`. Bounded: 50 results by default (200 max), files over 1 MB and binaries skipped, 50,000 entries and 5 seconds at most (`truncated: true`). |
| `files_write` | Create a text file (missing folders created), or replace one, which **requires** its `fileVersion`. Up to 10 MB. |
| `files_edit` | Exact-string replacements (`oldText` must occur once unless `replaceAll`), in order, atomically; optional `fileVersion`. Ambiguity and misses are errors listing lines; nothing is written. |
| `files_move` | Move or rename; the destination mustn't exist; across repositories when both are read-write. Open tabs follow. |
| `files_delete` | To the Trash, never permanent; never a repository's top folder. |
| `files_create_folder` | Creates it and any missing parents; fine if it exists. |
| `tables_list`, `tables_read`, `tables_edit` | The note table tools of `docs/agent-tables.md`, with `path` required as a repository path. `tables_edit` needs read-write (its `dryRun` works read-only). |

**Versions.** `fileVersion` is a 12-hex-digit FNV-1a fingerprint of the
file's bytes (of the tab's text for an open note): the same value the table
tools call `fileVersion`. A change made against an older version is refused
with the current one ("re-read and retry"). Checks and writes run on the
main actor with nothing in between, so of several concurrent writers from
the same version exactly one wins.

**Open notes.** A write to a note open in a Catalog tab goes through the
tab's buffer, exactly as `tables_edit` does: one undo step named "Edit by
<connection>", the user's unsaved edits kept (the agent's version covers
them, since it read the buffer), then the note saves. A change on disk not
yet in the tab is folded in first. Moves and deletes save unsaved edits
first, so they go with the file.

Tool descriptions carry the addressing and versioning rules; `initialize`
and `server/discover` return short instructions (start with `repos_list`,
read before changing, prefer `files_edit` and the table tools).

## Path security

All of it is in `InboundScope.resolve`, which every tool calls:

- The path is NFC-normalised and split on `/`; NUL and control characters,
  `.` and `..` components and paths over 1024 bytes are refused, never
  interpreted. A leading `/` is ignored, so nothing is read as an absolute
  path; `~` isn't expanded; `%2e%2e` and backslashes are literal names.
- The first component picks a repository (case-insensitively). Hidden names
  (leading `.`, e.g. `.git`, `.env`, `.claude`) and `agent-memories`
  (case-insensitive) are refused, both as given and as stored on disk;
  files with the hidden flag are refused. Granting such a folder itself
  makes it a repository.
- The path is walked one component at a time from the repository's
  **canonical root** (`realpath`: `/var` → `/private/var`, real case,
  stored Unicode form). A symlink is followed **for reads only**, and only
  if its canonical target is still inside the root; containment compares
  canonical paths **byte for byte** with a `/` boundary, so `notes-secret`
  isn't inside `notes`, and NFC/NFD twins on a normalisation-sensitive
  volume aren't confused (Swift's `==` and `hasPrefix` would). Writes refuse
  every link along the path, even one pointing inside.
- Writes need a read-write grant (checked in the resolver, so every write
  tool and `tables_edit` share it), never touch the repository root, and
  refuse files with more than one hard link (it may be the same file as one
  outside). Right before writing, the parent folder is re-checked (no link
  swapped in since); file writes are atomic renames, which replace a name
  rather than follow it; new files are created exclusively (`O_EXCL`); file
  reads open with `O_NOFOLLOW`.
- Moving the filesystem root into a grant is impossible (`/` is never a
  repository); a granted folder that has gone missing refuses everything.

The adversarial list, each a check in `Support/InboundMCPTests` (numbered
"adversarial N"): `..` in several positions, `./`, `%2e%2e`, absolute
paths, `~`, backslashes; links to a file and a folder outside, a relative
link climbing out, a chain ending outside, a dangling link, a link into a
sibling sharing the root's prefix; inside links followed for reads but not
writes (file and folder); case variants of repository and file names,
`AGENT-MEMORIES`; NFC vs NFD names; `/var` vs `/private/var`; `.git`,
`.env`, `agent-memories`, the hidden flag, creating inside a hidden folder,
a granted `agent-memories`; NUL, control characters, overlong and empty
paths, unknown repositories, extra slashes; read-only grants, hard links,
`/` as a grant, a missing grant, duplicate names; a parent swapped for a
link after the check (caught before writing); a link swapped in at a file's
name (the read fails). Plus every write tool on a read-only repository,
listing and search never reaching through links or into hidden files, and
results never containing local paths.

**Not covered** (documented risks): a process running as you can already
change these folders, swap links in a narrow race while missing
intermediate folders are created, or squat the fixed port while Catalog is
off and collect the token a client sends it (use a port only Catalog uses,
and revoke a token you think leaked). Tokens are plain bearer tokens: anyone
who has one can use its connection while the server is on.

## The front door

`InboundListener` (Network framework, HTTP/1.1, sharing `HTTPParser` with the
per-run server) and `InboundMCPServer.handle`:

- Listens on 127.0.0.1 at the fixed port; refuses non-loopback peers, more
  than 32 connections, connections idle for 2 minutes, headers over 32 KB
  and bodies over 24 MB (413).
- **Host** must be `127.0.0.1:<port>` or `localhost:<port>` and **Origin**,
  if sent, `http://` one of those (403), before anything else, so a web page
  using DNS rebinding learns nothing.
- `POST /mcp` only (404 elsewhere; GET and DELETE are 405: no standalone
  stream, no sessions); `application/json` (415).
- `Authorization: Bearer <token>` (401 with `WWW-Authenticate: Bearer`
  otherwise). Tokens are `ctlg_` + 32 random bytes as hex; the presented
  token's SHA-256 is compared in constant time with every stored hash. Each
  wrong token waits 200 ms, and more than 10 in a minute get 429 with
  `Retry-After: 60` (a right token still works meanwhile). Refusals are
  counted in the window's status line.

### Token storage: hashed, in Application Support

Tokens are never stored; `Connected Agents/connections.json` (owner-only,
0600, in a 0700 folder) holds each one's SHA-256 and last four characters.
A hash of 256 random bits can't be reversed or brute-forced, so it needs no
salt or slow KDF and is harmless if read. The Keychain would add nothing
for a hash, and the app is ad-hoc signed: its Keychain items ask for
permission again after every rebuild. The cost: a lost token can't be shown
again, only replaced (New Token…).

## Protocol

MCP Streamable HTTP, dual-era (`InboundRPC`), answering every request with
one JSON object (no tool streams):

- **2026-07-28** (stateless): each request's `_meta` carries
  `io.modelcontextprotocol/protocolVersion` and `clientCapabilities`
  (missing: 400, `-32602`), mirrored in `MCP-Protocol-Version`, `Mcp-Method`
  and, for `tools/call`, `Mcp-Name` (base64 sentinel form decoded); a
  missing or mismatched header is 400 `-32020` HeaderMismatch. An
  unsupported version is 400 `-32022` with `supported` and `requested`. An
  unknown method is 404 `-32601`. `server/discover` is served; results
  carry `resultType: "complete"` and `_meta` serverInfo.
- **2025-11-25, 2025-06-18, 2025-03-26** (legacy): `initialize` negotiates
  (an unknown version gets 2025-11-25); no `Mcp-Session-Id` is minted (it's
  optional there), so nothing expires and nothing ties requests together;
  `MCP-Protocol-Version`, when present, must be one of these (400), and
  absent means 2025-03-26; batches work; notifications get 202.
- `tools/list`, `tools/call`, `ping`, and empty `resources/list` /
  `prompts/list`. Tool annotations mark read-only and destructive tools.

Claude Code 2.1.330 uses 2026-07-28 against it (seen in the window).

## Beyond this Mac (pending decision)

Nothing here listens beyond loopback. `InboundBinding` has one case,
`.loopback(port:)`; another would bring its own address, Host/Origin
allow-list and transport security, and the rest of the server stays as it
is. The options, for the owner to choose between:

| Option | How | Risks and costs |
|---|---|---|
| **Tailscale** (tailnet only) | Bind to the Mac's tailnet address (or `tailscale serve` to the loopback port, which adds HTTPS); agents on other tailnet devices connect. | Exposure limited to your tailnet and its ACLs; a cloud agent must itself be on the tailnet (ephemeral auth keys), which most hosted agents can't be. Plain HTTP on the tailnet is encrypted by WireGuard, but Host checks must allow the tailnet name. |
| **Cloudflare Tunnel** (`cloudflared`) | An outbound tunnel publishes `https://<name>.example.com` → `127.0.0.1:<port>`; no inbound port opened. | The endpoint is on the public internet: the bearer token becomes the only lock unless Cloudflare Access (service tokens or OAuth) is put in front. Needs a Cloudflare account and domain; Cloudflare sees traffic (TLS ends there). The Host allow-list must include the public name, and rate limiting/lockout matter far more. |
| **Hosted relay** (a Catalog service) | The app keeps an outbound WebSocket to a relay; cloud agents connect to the relay with per-connection credentials; the relay forwards MCP messages. | Most convenient for cloud agents, and works behind any NAT; but it's a service to build, run and secure, it sees (or must end-to-end encrypt) file contents, and it needs real auth (OAuth per MCP's authorization spec) rather than static bearer tokens. |
| **LAN** (bind 0.0.0.0) | Listen on all interfaces. | Anyone on the network (cafés, offices) can reach it; plain HTTP exposes tokens and files to the network. Not recommended without TLS and an allow-list. |

Whichever is chosen, before enabling it: TLS (or a tunnel that provides
it), short-lived or OAuth credentials instead of long-lived bearer tokens,
per-connection rate limits, an in-app approval or notification for writes,
and an obvious "exposed" indicator.

## Tests

- `make test` runs `Support/InboundMCPTests` (pure logic plus an
  `EditorWindowController` for the open-note cases): the adversarial path
  list, every tool, read-only enforcement for every write tool, open-tab
  edits as one undo step (unsaved edits kept, undo/redo, stale versions),
  concurrent writers, the protocol in both eras, the store (hashing, 0600,
  revocation, relaunch, activity cap), snippets, and the front door.
- `make test-inbound-mcp` builds the app, launches it in test mode
  (temporary HOME, `--inbound-mcp-fixture` connections with known tokens,
  never your settings) on a shared folder with a note open, and drives it
  with curl: auth failures, Host/Origin, 404/405/413, both eras, scope
  escapes, a second connection's isolation, read-only enforcement, an edit
  of the open note as one undo step (through `--notes-mcp-info`'s `.cmd`
  file), writes/moves/Trash/tables, 24 parallel reads and 6 racing edits, and
  the rate limit. `INBOUND_MCP_ARGS="--claude"` adds a real `claude -p`
  (haiku) run through `--mcp-config` + `--strict-mcp-config` (your Claude
  configuration isn't changed) and checks its edit and that its escape
  attempt was refused; `--snapshot path.png` captures the Connected Agents
  window with the run's activity; `--serve N --keep` keeps the instance up
  for manual use.
- Test-mode flags: `--inbound-mcp-fixture file.json` (`{"port", "connections":
  [{"name", "token", "grants": [{"path", "access"}]}]}`, turns the server
  on; port 0 picks a free one), `--inbound-mcp-info file` (`{"url", "port"}`
  once listening), `--connected-agents` (opens the window),
  `--connected-agents-reveal` (a demo connection and its token sheet),
  `--connected-agents-shot path.png` (`--connected-agents-shot-delay` s,
  default 3; a sheet saves as `path-sheet.png`). In test mode deletions go
  to a per-run folder, not your Trash.
