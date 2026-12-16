# The agent and Markdown tables

Catalog's assistant edits tables by stating the change ("add a Notes column
to every table with a Name column", "set Notes for Example Person") instead
of retyping rows. Three pieces make that fast:

1. **Table tools** (`tables_list`, `tables_read`, `tables_edit`) for every
   tool-capable model, backed by a pure table engine.
2. **Stable addressing**: tables by heading path, name or index (and bulk
   selectors for many at once), columns by header, rows by key.
3. **Sandboxed scripting** for Claude Code and Codex: `python3 -I`, `sed -i`,
   `awk`, `perl -pi`, `sort`… run without prompts, confined by the OS to the
   workspace and a scratch folder, with no network.

## The engine (`MarkdownTables`, `MarkdownTableEdits`)

Parsing matches what the editor renders (`MarkdownTable`): a header row and a
delimiter row with as many cells, then body rows up to a blank line or
another block (heading, list, quote, fence, thematic break, HTML comment).
Outer pipes are optional; `\|` is a pipe inside a cell, and, as in GFM, an
unescaped pipe splits cells even inside inline code. Tables inside
blockquotes keep their `>` markers; tables indented under list items count
when indented fewer than four columns (as the editor shows them). Front
matter and fenced code are skipped.

Writing is a list of minimal text edits (UTF-16 ranges, as `NSTextStorage`
takes them):

- Everything not changed keeps its exact bytes: other tables, prose, line
  endings (LF, CRLF; new lines copy the table's), untouched rows, untouched
  cells within a changed row, a missing final newline.
- **Padding policy.** A table whose pipes line up in every row (every cell
  padded, widths equal per column by display width, with CJK and emoji
  counting two) is *aligned*: after a change the whole table is re-padded so
  it stays aligned (alignment colons respected: right-aligned columns pad on
  the left, centred ones on both sides). Any other table is *compact*: rows
  stay as they are and new or changed cells are written `| value |` (or
  `|value|` when that row's cells have no padding). New tables are written
  aligned.
- Cell values are Markdown text. Unescaped pipes become `\|`, line breaks
  become `<br>`, surrounding whitespace is trimmed. Reads give a cell's
  Markdown with `\|` unescaped.

## Addressing

- **Tables**: a 1-based index (`3`, `"#3"`); the name from an HTML comment
  on the line above (`<!-- table: leads -->`, honoured when present, written
  only by `name_table`); or the heading path of its section
  (`"Western > Tier 1"`; a trailing part is enough when unique, and `" #2"`
  picks the second table in one section). Each table's `ref` in
  `tables_list` is the handle to use: its name, else its heading path, else
  `#index`.
- **Bulk selectors**: `"all"`, `{"hasColumns": ["Name"]}`,
  `{"under": "Western"}` (headings in order along the path),
  `{"headers": ["Name", "Stage"]}` (exactly), `{"tables": [...]}` or a list;
  fields in one object combine (AND).
- **Columns**: header text (case, Markdown and spacing ignored) or a 1-based
  index; a miss lists the columns, duplicates say to use the number.
- **Rows**: a key string matched against the key column's plain text
  (`**Jane Example**` and `[Jane Example](url)` both match `Jane Example`,
  ignoring case); `{"key": …, "column": "Email"}` for another column; a
  1-based body-row index (`3`, `{"index": 3}`); `{"where": {"column": …,
  "equals" | "contains": …}}` or `{"empty": true}`. **Key column rule**: the
  first column headed Name, ID, Title or Key, else the first column
  (`keyColumn` on an op overrides it). A key matching several rows is an
  error listing them; a near miss suggests the close matches. Nothing is
  guessed.
- **Versions**: each table has a `version` and the note a `fileVersion`
  (FNV-1a fingerprints). Pass `{"ref": …, "version": …}` as a table selector,
  or `fileVersion` to `tables_edit`, and a change made since the read is
  refused with "re-read and retry".

## The tools

| Tool | Arguments | Returns |
|---|---|---|
| `tables_list` | `path?`, `table?` (selector), `rows?`, `limit?` | `fileVersion`, and per table: `index`, `ref`, `name`, `heading`, `line`, `columns`, `rows` (count), `keyColumn`, `version`. With one `table` and `rows: true`, its rows too. |
| `tables_read` | `path?`, `table`, `columns?`, `rows?`, `where?`, `offset?`, `limit?` (100, max 500), `plain?` | `columns` and `rows` as `[rowIndex, cell, …]`, `matched`, `more` |
| `tables_edit` | `path?`, `ops`, `dryRun?`, `fileVersion?`, `actionName?` | `summary`, `applied`, new `fileVersion`, per-op `summary`/`tables`/`rowsChanged`/`cellsChanged`/`notes`, touched tables' new versions, and a preview of at most two hunks of three lines |

`path` is relative to the run's working directory (or absolute); omitted, it
is the note open in the window's tab when the message was sent, including an
untitled one.

Ops (applied in order; the whole list is one atomic change — any error names
the op (`ops[2] (set_cells): updates[0]: …`) and nothing is written):

- `add_column {tables, name, after|before|position, default, values: {rowKey: value}, keyColumn, align, ifExists: "error"|"skip"}`
- `rename_column {tables, column, to}`, `delete_column {tables, column}`, `move_column {tables, column, after|before|position}`
- `set_alignment {tables, column, align}`
- `fill_column {tables, column, value | copyFrom | find + replace, onlyEmpty}` (literal text only; no expressions)
- `set_cells {table, updates: [{row, column, value} | {row, values: {…}}], keyColumn}`
- `add_rows {table, rows: [{column: value} | [values…]], after|before|position}`
- `delete_rows {table, rows | where}`, `move_row {table, row, after|before|position}`
- `sort {tables, by: [{column, direction, type: auto|text|natural|number|date}]}` (stable, blanks last; `auto` picks number, then date, else natural)
- `name_table {table, name}`, `create_table {headers, rows, alignments, name, under | afterTable | atLine}`

Transcript labels come from each result's summary, e.g. "Added column Notes
to 22 tables; Set 1 cell in Leads > Eastern > Tier 4".

### Open notes

If the note is open in a tab (any window), the edit goes through that tab's
buffer, not the file:

- One undo step (named after the op, e.g. "Undo Add Column", or "Table
  Edit" for a mix) reverts the whole batch; redo works.
- Unsaved edits in the tab are kept: the change applies to the buffer as the
  user sees it, then the note saves (as Catalog already does before any
  assistant write), so the file and the tab agree. Undo takes back only the
  table change. A change on disk not yet in the tab is folded in first.
- The view keeps its scroll position and caret; changed text is highlighted
  briefly; tables re-lay out with the text.
- An untitled note is edited in its buffer (it stays unsaved, mirrored to
  the recovery store).

A note that isn't open is written atomically through `NSFileCoordinator`
(iCloud Drive), refusing if it changed since it was read; open windows and the
sidebar are told.

**Paths**: only inside the run's working directory and the open note's
folder (the same boundary as the agent's file tools), after resolving
symlinks; `..` can't escape; only Markdown/text notes — and CSV/TSV files
(edited) and Excel workbooks (read only), see `docs/spreadsheets.md`.

### Wiring

The tools live on the app's one loopback MCP server (`AgentToolServer`,
shared with the video editor's tools: 127.0.0.1 only, a per-launch bearer
token sent in the environment, Host/Origin checks). A note window lends them
to every run started from it (`AgentContext.windowTools`), whatever tab is
showing, and to workspace agents (multi-agent profiles) too:

- Claude Code: `--mcp-config` server `catalog-notes`, `mcp__catalog-notes` in
  `--allowedTools`.
- Codex: `-c mcp_servers.catalog-notes.*` with approvals pre-granted.
- Claude API: in-process, with the same definitions.
- Apple Intelligence: told plainly the tools are unavailable.

The system prompt says to use them for any table change, address rows by
key, use a bulk selector for many tables, and never retype tables.

## Sandboxed scripting (`AgentScripting`)

The sandbox is on unless the user turned off the old "Let the agent run
scripts inside the workspace" setting (now folded into Settings → assistant
→ **ask before**; see `docs/agent-permissions.md` for the permission
policy built on it, the default hosts and the private paths the shell can't
read). Off: runs are as before this sandbox (Claude Code's headless runs
ask about every non-read-only command; Codex keeps its usual sandbox).

On, per run (never in the user's `~/.claude` or `~/.codex` config):

- **Claude Code** gets `--settings` with
  `{"sandbox": {"enabled": true, "failIfUnavailable": true,
  "autoAllowBashIfSandboxed": true, "allowUnsandboxedCommands": false,
  "network": {"strictAllowlist": true, "allowedDomains": []},
  "filesystem": {"denyRead": [private places], "allowRead": […]}}}` and
  `--add-dir <scratch>`. Bash then runs in Claude Code's macOS Seatbelt
  sandbox without prompts; `dangerouslyDisableSandbox` is ignored; the run
  fails rather than runs unsandboxed if the sandbox can't start; the network
  proxy denies every host. Scripts may write the working directory and the
  `--add-dir` folders. At "ask before: Only risky actions" (the default)
  `autoAllowBashIfSandboxed` is false and the mode `default`, so Catalog's
  permission handler approves commands instead (all but the risky ones),
  and `allowedDomains` holds the default registries and code hosts.
- **Codex** keeps `--sandbox workspace-write` and adds
  `-c approval_policy="never"`, `sandbox_workspace_write.network_access=false`,
  `exclude_slash_tmp=true`, `exclude_tmpdir_env_var=true`, and the scratch
  folder (`--add-dir`, or `writable_roots` on `exec resume`).
- **Scope**: with a workspace, the workspace. Without one, a saved note's
  folder becomes the run's working directory. With neither (an untitled
  note, a Wikipedia tab), Claude Code's working directory is made unwritable
  to scripts (`sandbox.filesystem.denyWrite`), leaving only scratch.
- **Scratch**: `~/Library/Caches/com.grant.catalog/AgentScratch/<thread>`
  (a temporary folder in test mode), created for each run and removed after.

`make test-agent-sandbox` (`Support/TableMCPTest/sandbox-proof.sh`) proves it
with real haiku runs through Catalog's permission handler and checks the
disk and the cards (see `docs/agent-permissions.md` → Tests).

**Caveats** (verified or documented, not fixed):

- Claude Code's sandbox also allows writes to its own temp folder
  (`/tmp/claude-<uid>`, its `$TMPDIR` inside the sandbox) and a few of its own
  paths; reads aren't restricted (beyond its built-in credential paths).
- The sandbox covers Bash. Claude Code's Edit/Write tools stay governed by
  `acceptEdits` and the working directories, and WebFetch/WebSearch still
  reach the network, as before.
- Commands Claude Code can't analyse statically (a variable in a redirect
  target, e.g. `for f in …; do … > "$f"`) go to Catalog's permission
  handler, which allows them at "Only risky actions".
- Codex untitled runs keep the working directory writable (Codex has no
  deny list); Codex's `--json` stream doesn't show every command it ran.

## Measured (Claude Code, sonnet, the 22-table fixture note)

Runs from the shell with exactly the arguments and environment a run from
the test-mode window generates (`--notes-mcp-info`):

| Task | Tool calls | Turns | Wall | Cost |
|---|---|---|---|---|
| "Add a 'Notes' column for the leads in these tables" (table tools) | tables_list, Read, ToolSearch, one tables_edit | 5 | 14 s | $0.18 |
| "set the note for <name> to 'follow up in January'" (resumed) | one tables_edit (set_cells by key) | 2 | 7 s | $0.20* |
| Same first task without the table tools (sandboxed scripting on) | Read, Bash (denied: unanalysable heredoc), Write script to scratch, Bash python | 5 | 27 s | $0.13 |
| "change every 'Follow-ups for tier N go here.' line…" (scripting) | one Bash `perl -pi` (sandboxed, no prompt) | 2 | 5 s to the answer | $0.09 |

\* as reported by `total_cost_usd` for the resumed session. Before this
change the first task (no table tools, no scripting) fell back to the Edit
tool retyping every row. Costs are dominated by the system prompt and tool
definitions on a first, uncached turn, not by output.

## Tests

- `make test`: `Support/TableTests` (the engine: parsing edge cases,
  round trips, every op, addressing, atomicity, versions, the 22-table case)
  and `Support/WorkspaceTests` (open-tab path, one undo step, dirty buffers,
  untitled notes, confinement, MCP routing, which runs get the tools,
  `claude`/`codex` arguments with and without scripting).
- `make test-table-mcp`: the real app in test mode on a generated note with
  22 lead tables, driven over HTTP with curl (`TABLE_MCP_ARGS="--snapshot
  path.png --theme dark"` also captures the window after the batch).
- `make test-agent-sandbox`: the sandbox proof above (needs a signed-in
  `claude`; a few cents).
