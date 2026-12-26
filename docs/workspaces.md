# Local mode and workspaces

Catalog has two ways a window can work:

- **Local** (the default): no workspace. Open any folder or a single file,
  and the window works in it exactly as Catalog did before workspaces
  existed. Nothing is created or remembered beyond the session and the
  recent files.
- **A workspace**: **one root directory**, made on purpose, with a name, an
  icon and a colour, like a git repository. Later, making a workspace will
  replicate that directory to a cloud store for other devices and
  collaborators (not built yet, and not git-based). Everything inside the
  root belongs to the workspace; nothing outside it does.

Workspaces are opt-in: nobody gets one without making it.

## Local mode

- A window with `spaceID == nil` is Local; the switcher and Go ▸ Workspace
  call it "Local".
- The sidebar shows the opened folder's tree (`localFolder`), or lists
  `~/Documents` when no folder is open.
- The opened folder is where agents, chats, the agent picker, the @ picker,
  wiki links, the icon browser and Quick Open (⌘P) work. Agents'
  `<context>` lists no workspace.
- Close Folder returns the sidebar to `~/Documents`.
- Single-file mode is unchanged.
- The session saves a Local window with `"space": ""` and its folder in
  `"workspace"`; relaunching restores it.

## Workspaces

- **New Workspace…** (switcher, Go ▸ Workspace) asks for the root: choose
  an existing directory or create one with New Folder in the panel. The
  sheet then takes a name (the folder's name by default), an icon and a
  colour, and the window switches to the new workspace.
- **A directory backs at most one workspace, and roots never nest.** A
  folder that is already a root, sits inside one, or contains one is
  refused with a message naming the workspace (`WorkspaceRootError`).
  Symlinks are resolved, so an alias of a root counts as that root.
- A window in a workspace shows the **root's tree** in the sidebar (one
  root row, as a Local folder has; no repository rows). Quick Open, the @
  picker and wiki links work in the root.
- Agents' `<context>` names the workspace and its root folder (and says
  when the folder is missing). Nothing about other workspaces.
- **Agent folder.** Agents, their memory, chats and permissions still live
  in a folder's `agent-memories/`. In a workspace the window's agents are
  those of the nearest folder above the current tab's file (up to the
  root) that has `agent-memories/`; otherwise the root's
  (`EditorWindowController.agentFolder`). So a sub-project with its own
  agents keeps them, and the rest of the workspace shares the root's.
- **Missing root.** The root is resolved by path, then by its Finder
  bookmark (which follows a move or rename on the same volume; the new
  path is remembered). If neither finds it, the sidebar shows the
  workspace dimmed with **Locate…** and **Delete Workspace…**; Locate
  applies the same rules as a new root.
- Edit Workspace… changes the name, icon and colour (and shows the root).
  Deleting a workspace only forgets it: its folder, files, agents and
  chats stay. Any workspace can be deleted, the last one too; windows
  showing it go Local on the folder they were working in.
- Close Folder in a workspace window leaves the workspace (the window goes
  Local, listing `~/Documents`).

## Opening folders and files

Open Folder…, a dropped folder or file, the command line, Open Recent and a
restored session never make or change a workspace.

| What is opened | Result |
|---|---|
| a folder or file inside a workspace's root (the root itself included) | the window switches to that workspace; a folder inside the root is revealed in the sidebar |
| any other folder | the window opens it Local, in place (switching to Local if it showed a workspace); tabs stay |
| any other file | opens as before (single-file mode, or inside the Local folder) |

A file already open in another window is focused there instead, as before.

Files dropped on the sidebar's rows are different: they move (Option:
copy) into that folder, in a workspace root or a Local folder alike, with
no workspace-boundary rules (see `docs/sidebar-drop.md`).

A tab whose file is inside a workspace's root other than the window's own
(e.g. left open across a switch) stays visible but is withheld from agents
("a tab from another workspace"). With no workspaces this never applies.

## Naming (debt)

The older class `Workspace` (`Workspace.swift`) means *one open folder's
file index and watcher*. Renaming it touches most of the app, so:

| UI          | Code                                   |
|-------------|----------------------------------------|
| Local       | `spaceID == nil`, `localFolder`, `LocalMode` |
| Workspace   | `WorkspaceGroup` (`WorkspaceGroups.swift`), its `root` |
| (none)      | `Workspace`: a folder's file index     |

`EditorWindowController.workspace` is the index of the folder the window
works in (its workspace's root, or its Local folder); `spaceRoot` is the
workspace's root found on disk; `searchRoots` what Quick Open searches.
Some internals still say "repository" (`SidebarRepository`,
`repositoryIndex`, `AgentContext.workspaceRepositories`, which now holds
the root); agent code says "workspace" for its folder
(`AgentSession.workspaceRoot`).

## Model and storage

```
WorkspaceLibrary { version: 3, workspaces: [WorkspaceGroup], current: UUID? }   // current nil: Local
WorkspaceGroup   { id: UUID, name, symbol (SF Symbol), color (key), root: path, rootBookmark: Data? }
```

- Stored as JSON in the app's preferences (`workspaceGroups`), so per
  device. Test mode uses the run's isolated preferences. With no workspace
  made, nothing is stored.
- `id`s are stable across renames and moves. Decoding ignores fields it
  doesn't know, so a remote binding can be added to `WorkspaceGroup`
  later without breaking this version.

**Migration.** Versions 1 and 2 stored workspaces as lists of
repositories (`LegacyWorkspaceLibrary`); they are read once, upgraded and
saved as version 3. Files, agents and chats are never touched.

- Version 1: a library holding only the untouched auto-made "Personal"
  (name "Personal", `house`, `blue`) is dissolved. A kept version 1
  library without a current workspace keeps opening its first.
- Version 2 (and what is left of version 1): a workspace with exactly one
  repository keeps it as its root, with its id, name, icon and colour. One
  with no repositories or several can't be one directory and is
  dissolved, and so is one whose folder is, holds or sits inside the root
  of an earlier workspace in the list.
- Dissolving: the workspace is dropped; its folders are appended to the
  recent files (after the existing ones, without duplicates) so Open
  Recent still reaches them; windows that showed it restore Local on the
  folder they had active (their saved `space` no longer resolves); if it
  was current, new windows open Local.

## UI

- The sidebar's switcher (badge, name, chevron) sits under the window
  controls. With no workspaces it is hidden and the sidebar is exactly as
  before workspaces; New Workspace… stays in Go ▸ Workspace.
- The popover lists Local first (always there, its folder's name beneath,
  ⌃⌘0, no context menu), then "Workspaces" (each with its root beneath and
  ⌃⌘1…9; a row's context menu edits, moves or deletes it), then New
  Workspace…, and in a workspace window Edit Workspace….
- Go ▸ Workspace: Local (⌃⌘0), the workspaces (⌃⌘1…9), the window's one
  checked; New Workspace…; Edit Workspace… (disabled in a Local window).
  Go ▸ Quick Open… (⌘P).

## Scoping

| Feature | Local window | Workspace window |
|---|---|---|
| Sidebar | the open folder (or `~/Documents`) | the root's tree |
| Quick Open (⌘P), @ picker, wiki links, icon browser | the open folder | the root |
| Agents, memory, chats, permissions, scripting sandbox | the open folder | the nearest folder with `agent-memories/` above the tab's file, else the root |
| Agent context | lists no workspace | names the workspace and its root, never another |

An agent living in a folder outside the window's workspace (a chat started
elsewhere) gets neither the workspace line nor a tab inside a workspace
its folder isn't in (`AgentContext.scope(toRepository:)`).

## Testing

- `make test` runs `Support/WorkspaceGroupTests` (no workspace on first
  launch; creating, naming, refusing a taken, nested or containing root or
  a file; moved, renamed, missing and located roots; the version 1 and 2
  upgrades in each case; deleting the last workspace) and the workspace
  suite's "local", "workspace", "open", "agents", "missing" and "delete"
  checks (a Local window; a workspace window's sidebar, Quick Open, @
  picker, agent context and agent folder; opening into workspaces; a
  missing root's row; single-file mode).
- `make test-workspaces` builds the app and drives test-mode instances with
  a temporary HOME and preferences home (`CATALOG_TEST_PROFILE` shares one
  profile across launches): two workspaces from a fixture, switching,
  scoping and relaunch restore; a folder in no workspace opening Local and
  its restore; a file inside a root bringing the window into its
  workspace; a version 2 library upgraded against a saved session (own
  profile). `WORKSPACES_ARGS="--snapshots dir"` also captures the switcher
  and a workspace window in light and dark.
- Flags (test mode, `WorkspaceScripting`): `--workspace-fixture file.json`
  (`[{"name", "symbol"?, "color"?, "root": path}]`, the first current; the
  older `"repositories": [path]` with one path is read as the root),
  `--workspace-library-json file.json` (stores that JSON as the saved
  library before it loads, to exercise an upgrade), `--switch-workspace
  "Name"` (`Local` for none), `--workspace-switcher` (opens the popover;
  snapshots save it as `path-child1.png`), `--quick-open "query"`,
  `--workspaces-dump file.json` (`--workspaces-dump-delay s`; workspaces
  with root and missing flag, library version, recent files, and per
  window its workspace or Local, Local folder, folder, agent folder,
  switcher shown, sidebar rows, tabs, Quick Open results and agent context
  line) and `--quit-after s`. `CATALOG_TEST_PROFILE=name` gives a
  test-mode run a named, reusable profile instead of a fresh one.

A workspace can also be kept the same on several devices: see `docs/sync.md`.
