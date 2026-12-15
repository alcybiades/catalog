# Local mode, workspaces and repositories

Catalog has two ways a window can work:

- **Local** (the default): no workspace. Open any folder, or a single
  file, and the window works in it exactly as Catalog did before
  workspaces existed. Nothing is created, migrated or remembered beyond
  the session and the recent files.
- **A workspace**: a named, ordered list of **repositories** (folders) with
  an icon and a colour, for shared, collaborative file systems. Today a
  workspace is local and per device; later one may be bound to a
  cloud-managed store. Workspaces are opt-in: nobody gets one without
  making it.

A repository is just a folder; it may or may not be a git repository.
Agents and their memory belong to the folder (`<folder>/agent-memories`),
whether the window shows it Local or as a workspace's repository.

## Local mode

- A window with `spaceID == nil` is Local. The switcher and Go ▸ Workspace
  call it "Local".
- The sidebar shows the opened folder's tree (`localFolder`), or lists
  `~/Documents` when no folder is open, as before workspaces.
- The opened folder is the **active repository**: agents, chats, the agent
  picker, the @ picker, wiki links and the icon browser work in it.
- Quick Open (⌘P) searches that folder.
- Agents' `<context>` block lists no workspace.
- Close Folder returns the sidebar to `~/Documents`.
- Single-file mode is unchanged: a file outside the window's folder opens
  with no change to the sidebar or the active repository; with no folder
  open it has no active repository and the generic assistant.
- The session saves a Local window with `"space": ""` and its folder in
  `"workspace"`; relaunching restores it Local on that folder.

## Opening a folder

Open Folder…, a dropped folder, a folder on the command line, Open Recent
and a restored session all go through `showFolder`. **Opening a folder
never adds it to a workspace.**

| The window shows | The folder | Result |
|---|---|---|
| Local | any | opens Local in this window (replacing its folder) |
| a workspace | is one of its repositories | that repository becomes active |
| a workspace | anything else (even another workspace's repository) | the window switches to Local, in place, on the folder; tabs stay |

Switching in place (rather than opening a new window) is what Open Folder
did before workspaces: it replaced the window's folder. The window doesn't
jump to another workspace that holds the folder; switch there explicitly.
The switch makes Local where new windows open, like any switch.

A folder joins a workspace only through **Add Repository…** (Go ▸
Workspace, or the switcher), which needs a workspace window.

## Naming (debt)

The older class `Workspace` (`Workspace.swift`) means *one open folder's
file index and watcher*. Renaming it touches most of the app, so the
newer concepts use distinct names in code:

| UI          | Code                                   |
|-------------|----------------------------------------|
| Local       | `spaceID == nil`, `localFolder`, `LocalMode` |
| Workspace   | `WorkspaceGroup` (`WorkspaceGroups.swift`) |
| Repository  | `Repository`                           |
| (none)      | `Workspace`: a folder's file index     |

`EditorWindowController.workspace` is the *active repository's* index (in a
Local window, the open folder's); `spaceID` is the window's workspace, nil
for Local; `searchRoots` is what the window searches (the workspace's
repositories found on disk, or the Local folder). Agent code still says
"workspace" for the repository folder (`AgentSession.workspaceRoot`,
`AgentConversation.workspace`). A later rename could be `Workspace` →
`FolderIndex` and `WorkspaceGroup` → `Workspace`.

## Model and storage

```
WorkspaceLibrary { version: 2, workspaces: [WorkspaceGroup], current: UUID? }   // current nil: Local
WorkspaceGroup   { id: UUID, name, symbol (SF Symbol), color (key), repositories: [Repository] }
Repository       { id: UUID, path, bookmark: Data?, customName: String? }
```

- Stored as JSON in the app's preferences (`workspaceGroups`), so per
  device. Test mode uses the run's isolated preferences. With no
  workspaces made, nothing is stored.
- `id`s are stable across renames, moves and reorders, ready for sync and
  per-workspace invites later. Decoding ignores fields it doesn't know, so
  a later version can add, say, a remote binding to `WorkspaceGroup`
  without breaking this one. A cloud-backed workspace would likely make
  `Repository.path` a local mirror or cache rather than the source; nothing
  else in the model assumes a workspace lives on this disk.
- A repository keeps its last path and a Finder bookmark. `resolve` tries
  the path, then the bookmark (which follows moves and renames on the same
  volume) and remembers the new path. A folder that can't be found is
  listed dimmed with Locate… and Remove; nothing fails.
- Removing a repository or a workspace only edits the list. Files, agents
  (`agent-memories/`) and chats stay. Any workspace can be deleted, the
  last one too; windows showing it go Local on the folder they were
  working in.
- A folder may be in more than one workspace (a separate repository id in
  each), and may be opened Local at the same time. Its agents are shared,
  since they live in the folder.

**Migration (version 1 → 2).** Version 1 (the first workspaces release)
made a "Personal" workspace on first launch from the session's and recent
files' folders, and Open Folder added folders to it. Version 2 makes no
workspace on first launch. When it reads a version 1 library:

- If it holds exactly one workspace and that looks like the untouched
  auto-migration (named "Personal", symbol `house`, colour `blue`), it is
  dissolved: the library becomes empty, windows that showed it restore
  Local on the folder they had active (their saved `space` no longer
  resolves), and its repositories' folders are appended to the recent
  files (after the existing ones, without duplicates), so Open Recent still
  reaches them.
- Any other library (renamed, recoloured or re-iconed Personal, or more
  than one workspace) is kept unchanged, and its windows keep their
  workspace. A kept library without a current workspace keeps opening its
  first, as version 1 did.
- Files, agents and chats are never touched.

## Windows

- Each window shows Local or one workspace (`spaceID`), saved in the
  session (`"space"` per window, empty for Local) and restored on
  relaunch. A saved workspace that no longer exists restores Local. New
  windows open in whatever was used last (`current`, nil for Local).
  Moving a tab to a new window keeps its workspace (or Local folder).
- In a workspace, the **active repository** is the one the window works
  in: the current tab's file's repository; else the last opened, expanded
  or chosen. It is what agents, chats, the agent picker, wiki-link
  resolution, the @ picker and the icon browser key on, exactly as the
  open folder was (and is, Local).
- Close Folder stops working in a repository (it stays listed); Local, it
  closes the folder.
- A workspace without repositories lists `~/Documents` in the sidebar.
- Switching keeps the window's tabs. Each workspace remembers the
  repository the window last used there; Local remembers its folder.
- A tab whose file is in a workspace's repository, and in none of the
  window's own (its workspace's repositories, or its Local folder), stays
  visible but is withheld from agents (it reads as "a tab from another
  workspace"). With no workspaces at all this never applies.

## UI

- The sidebar's switcher (badge, name, chevron) sits under the window
  controls. **With no workspaces it is hidden** and the sidebar is exactly
  as before workspaces; New Workspace… stays in Go ▸ Workspace. Once a
  workspace exists the switcher shows, reading "Local" (grey laptop badge)
  in a Local window.
- The popover lists Local first (always there, its folder's name beneath,
  ⌃⌘0, no context menu), then "Workspaces" (⌃⌘1…9 hints, a row's context
  menu edits, moves or deletes it), then New Workspace…, and in a
  workspace window Add Repository… and Edit Workspace….
- Beneath it, the workspace's repositories, each expandable to its file
  tree; the active one is bold when there are several. A repository row's
  menu: Rename Repository…, Move Up/Down, Reveal in Finder, Remove from
  Workspace… (and Locate… when missing). A Local folder's row has none.
- Go ▸ Workspace: Local (⌃⌘0), the workspaces (⌃⌘1…9), the window's one
  checked; New Workspace…; Edit Workspace… and Add Repository… (disabled
  in a Local window). Go ▸ Quick Open… (⌘P).

## Scoping

| Feature | Local window | Workspace window |
|---|---|---|
| Quick Open (⌘P) | the open folder | every repository of the workspace |
| @ picker | the open folder | active repository first, then the workspace's others (`Repo/path`) |
| Icon browser, wiki links | the open folder | active repository |
| Agents, memory, chats, permissions, scripting sandbox | the folder | the repository folder |
| Agent context | lists no workspace | lists the window's workspace and its repositories (paths, current marked), never another's |

An agent whose repository is not in the window's workspace (a chat started
elsewhere) gets neither the workspace list nor a tab that belongs only to
other workspaces (`AgentContext.scope(toRepository:)`).

## Testing

- `make test` runs `Support/WorkspaceGroupTests` (model, persistence, no
  workspace on first launch, the version 1 → 2 upgrade in each case,
  moved/renamed/missing folders, deleting the last workspace) and the
  workspace suite's "local", "open folder", "menu" and "workspaces"
  checks (a Local window's sidebar, Quick Open, @ picker and agent
  context; Open Folder never changing a workspace; switching; scoping;
  single-file mode; deleting the window's workspace).
- `make test-workspaces` builds the app and drives test-mode instances with
  a temporary HOME and preferences home (`CATALOG_TEST_PROFILE` shares one
  profile across launches): two workspaces from a fixture, switching,
  Quick Open scoping and relaunch restore; a command-line folder opening
  Local with no workspace gaining it, and its restore; the version 1
  upgrade, dissolving an untouched Personal (window restored Local, other
  folder in the recent files) and keeping a renamed one, each in its own
  profile. `WORKSPACES_ARGS="--snapshots dir"` also captures the switcher
  (Local and two workspaces) in light and dark, and a Local window with no
  workspaces.
- Flags (test mode, `WorkspaceScripting`): `--workspace-fixture file.json`
  (`[{"name", "symbol"?, "color"?, "repositories": [path]}]`, the first
  current), `--workspace-library-version N` (marks the saved library as
  version N before it loads, to exercise the upgrade), `--switch-workspace
  "Name"` (`Local` for none), `--workspace-switcher` (opens the popover;
  snapshots save it as `path-child1.png`), `--quick-open "query"`,
  `--workspaces-dump file.json` (`--workspaces-dump-delay s`; workspaces,
  library version, recent files, and per window its workspace or Local,
  Local folder, switcher shown, active repository, sidebar rows, Quick
  Open results and agent context line) and `--quit-after s`.
  `CATALOG_TEST_PROFILE=name` gives a test-mode run a named, reusable
  profile instead of a fresh one.
