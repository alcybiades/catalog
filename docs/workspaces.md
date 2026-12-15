# Workspaces and repositories

Catalog keeps personal and professional life apart in one app. A
**workspace** ("Personal", "Starchild") is a named, ordered list of
**repositories**, with an icon and a colour. A repository is just a folder;
it may or may not be a git repository. Agents and their memory belong to a
repository, exactly as they belonged to "the open folder" before.

Phase 1 is one person on one Mac: no accounts, sync or invites. The model
keeps stable ids so those can attach later.

## Naming (debt)

The older class `Workspace` (`Workspace.swift`) means *one open folder's
file index and watcher*. Renaming it touches most of the app, so the new
concepts use distinct names in code:

| UI          | Code                                   |
|-------------|----------------------------------------|
| Workspace   | `WorkspaceGroup` (`WorkspaceGroups.swift`) |
| Repository  | `Repository`                           |
| (none)      | `Workspace`: a repository's file index |

`EditorWindowController.workspace` is the *active repository's* index;
`spaceID` is the window's workspace. Agent code still says "workspace" for
the repository folder (`AgentSession.workspaceRoot`,
`AgentConversation.workspace`, `<folder>/agent-memories`). A later rename
could be `Workspace` → `FolderIndex` and `WorkspaceGroup` → `Workspace`.

## Model and storage

```
WorkspaceLibrary { version: 1, workspaces: [WorkspaceGroup], current: UUID? }
WorkspaceGroup   { id: UUID, name, symbol (SF Symbol), color (key), repositories: [Repository] }
Repository       { id: UUID, path, bookmark: Data?, customName: String? }
```

- Stored as JSON in the app's preferences (`workspaceGroups`), so per
  device. Test mode uses the run's isolated preferences.
- `id`s are stable across renames, moves and reorders, ready for sync
  and per-workspace invites later.
- A repository keeps its last path and a Finder bookmark. `resolve` tries
  the path, then the bookmark (which follows moves and renames on the same
  volume) and remembers the new path. A folder that can't be found is listed
  dimmed with Locate… and Remove; nothing fails.
- Removing a repository or a workspace only edits the list. Files, agents
  (`agent-memories/`) and chats stay.
- A folder may be in more than one workspace (a separate repository id in
  each). Its agents are shared, since they live in the folder.

**Migration.** On the first launch with workspaces the store builds one
"Personal" workspace from the folders open in the saved session's windows,
then folders among the recent files (existing, de-duplicated, in that
order). Until a second workspace is added nothing else changes.

## Windows

- Each window shows one workspace (`spaceID`), saved in the session
  (`"space"` per window) and restored on relaunch. New windows open in the
  workspace last used. Moving a tab to a new window keeps its workspace.
- The **active repository** is the one the window works in: the current
  tab's file's repository; else the last opened, expanded or chosen. It is
  what agents, chats, the agent picker, wiki-link resolution, the @ picker
  and the icon browser key on, exactly as the open folder was.
- Close Folder stops working in a repository (it stays listed).
- Open Folder… / a folder on the command line: if a workspace holds it the
  window switches there; otherwise it joins the window's workspace.
- **Single-file mode**: a file outside every repository opens as before,
  with no active repository and the generic assistant. A workspace without
  repositories lists `~/Documents` in the sidebar, as before.
- Switching workspace keeps the window's tabs. A tab whose file is in
  another workspace's repository stays visible to the user but is withheld
  from agents (it reads as "a tab from another workspace").

## UI

- The sidebar's switcher (badge, name, ⌃⌘-shortcut hints in its popover)
  sits under the window controls. The popover lists workspaces, then New
  Workspace…, Add Repository…, Edit Workspace… (name, icon, colour,
  Delete); a row's context menu moves it up or down or deletes it.
- Beneath it, the workspace's repositories, each expandable to its file
  tree; the active one is bold when there are several. A repository row's
  menu: Rename Repository…, Move Up/Down, Reveal in Finder, Remove from
  Workspace… (and Locate… when missing).
- Go ▸ Workspace switches (⌃⌘1…9) and has New / Edit Workspace and Add
  Repository; Go ▸ Quick Open… (⌘P) finds files by name in every repository
  of the window's workspace.

## Scoping

| Feature | Scope |
|---|---|
| Quick Open (⌘P) | every repository of the window's workspace |
| @ picker | active repository first, then the workspace's others (`Repo/path`) |
| Icon browser, wiki links | active repository |
| Agents, memory, chats, permissions, scripting sandbox | the repository folder, unchanged |
| Agent context | the `<context>` block lists the window's workspace and its repositories (paths, current marked), never another workspace's |

An agent whose repository is not in the window's workspace (a chat started
elsewhere) gets neither the workspace list nor a tab that belongs only to
other workspaces (`AgentContext.scope(toRepository:)`).

## Testing

- `make test` runs `Support/WorkspaceGroupTests` (model, persistence,
  migration, moved/renamed/missing folders) and the workspace suite's
  "workspaces" checks (switching, sidebar, Quick Open and @ scoping, agent
  context, single-file mode).
- `make test-workspaces` builds the app and drives test-mode instances with
  a temporary HOME and preferences home (`CATALOG_TEST_PROFILE` shares one
  profile across launches): two workspaces from a fixture, switching, Quick
  Open scoping, then relaunch restore. `WORKSPACES_ARGS="--snapshots dir"`
  also captures the switcher in light and dark.
- Flags (test mode, `WorkspaceScripting`): `--workspace-fixture file.json`
  (`[{"name", "symbol"?, "color"?, "repositories": [path]}]`),
  `--switch-workspace "Name"`, `--workspace-switcher` (opens the popover;
  snapshots save it as `path-child1.png`), `--quick-open "query"`,
  `--workspaces-dump file.json` (`--workspaces-dump-delay s`) and
  `--quit-after s`. `CATALOG_TEST_PROFILE=name` gives a test-mode run a
  named, reusable profile instead of a fresh one.
