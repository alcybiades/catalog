# Dropping files on the sidebar

Files and folders dragged from Finder (or any app that drags file URLs)
onto the file sidebar **move** into the folder they are dropped on. Rows
dragged within the sidebar take the same path, so the tree can be
reorganised in place. Local folders, `~/Documents` and workspace roots all
behave the same; there are no workspace-boundary rules.

## Where a drop lands

| Dropped on | Lands in |
|---|---|
| a folder row | that folder |
| a file row | the file's folder |
| the gap between rows | the folder those rows are in |
| empty space below the rows | the shown root folder |

The outline's standard drop highlight marks the destination folder's row
(a file row or gap retargets to its folder). Hovering on a collapsed
folder opens it after the system's spring-loading delay (System Settings ▸
Accessibility ▸ Pointer Control; half a second by default, off when
spring-loading is off), as Finder and Xcode do.

## Move or copy

- A drop **moves** by default, including from another volume: the item is
  copied, and the original is removed only after the whole copy
  succeeded (and only if the original didn't change meanwhile). A copy
  that fails partway is cleaned up and the original kept.
- Holding **Option** copies instead; the cursor shows the copy badge.
- A drag source that doesn't allow moving (its operation mask lacks move
  and generic) is copied from.
- Nothing is ever overwritten. A name that is taken gets Finder's
  "keep both" number: `Name 2.md`, `Name 3.md`; folders `Name 2`. A
  trailing number already in the name is left alone (`Budget 2024.md`
  becomes `Budget 2024 2.md`).

## Refused drops (no highlight)

- A folder onto itself or a folder inside it (one such item refuses the
  whole drop).
- Items onto the folder they are already in. When only some of the items
  are already there, the others move.
- A destination that isn't writable, or a missing workspace root's row.

## After a drop

- The tree updates in place: expansion and scroll position are kept.
- The destination opens and the first moved item is selected and scrolled
  into view (the sidebar selects one row at a time), and the sidebar takes
  focus so ⌘Z reaches it.
- Tabs in any window whose file moved, or sits inside a moved folder,
  follow it to the new path (the same update a title rename does: the
  tab's URL, Open Recent, the file watcher, the agent context). Open notes
  save to their old path before anything moves.
- Failures show one alert sheet naming each item and why; what succeeded
  stays done.
- **Undo.** The move or copy registers with the window's undo manager as
  "Undo Move" / "Undo Copy" (Edit ▸ Undo while the sidebar has focus;
  the editor keeps its own note undo stack). Undo Move puts items back
  where they were, never over something that has since taken their place;
  Undo Copy sends the copies to the Trash. Redo repeats the move or copy.

## Code

- `SidebarDrop.swift`: the pure parts, Foundation only. `SidebarDrop`
  resolves the destination and operation, validates, picks unique names
  and plans the steps; `relocated(_:by:)` maps open files to their new
  paths. `SidebarTransfer` performs steps (rename on one volume, copy then
  remove across volumes), undoes copies into the Trash, and reverses
  moves.
- `FolderSidebar+Drop.swift`: the outline's `validateDrop` /
  `acceptDrop`, spring loading, the in-place tree update, selection, the
  alert, undo and redo. Copies and cross-volume moves run off the main
  thread; same-volume moves are renames and run at once.
- `EditorWindowController+FileMoves.swift`: saves open notes before a
  transfer and points tabs at moved files.

## Tests

- `make test` runs `Support/SidebarDropTests` (the `sidebar-drop` suite):
  targets, operations, refusals, naming, plans, moves and copies on
  temporary fixtures (a forced copy-then-remove stands in for a second
  volume; an unreadable file makes a copy fail partway), undo, and tabs
  following moved files.
- Test mode drops without a pointer, through the same resolution and
  transfer as a real drop:

  ```
  CATALOG_TEST_MODE=1 HOME=$tmp/home .build/release/Catalog --test-mode \
    $tmp/root $tmp/root/Projects/plan.md \
    --sidebar-expand $tmp/root/Projects --sidebar-scroll 40 \
    --sidebar-drop $tmp/root/Archive \
    --sidebar-drop-source $tmp/root/Projects --sidebar-drop-source $tmp/outside/ext.md \
    --sidebar-drop-undo --sidebar-drop-redo \
    --sidebar-dump $tmp/drop.json --quit-after 14
  ```

  `--sidebar-drop <row path>` drops on that row (`""` for empty space)
  after `--sidebar-drop-delay` seconds (default 1.5); `--sidebar-drop-source`
  repeats; `--sidebar-drop-copy` holds Option; `--sidebar-drop-mask
  copy|move` limits what the source allows; `--sidebar-expand` (repeatable)
  and `--sidebar-scroll` set the tree up first; `--sidebar-drop-undo` and
  `--sidebar-drop-redo` then choose Undo and Redo. `--sidebar-dump` writes
  the validation (`move`, `copy` or `refused: …`), whether a hovered
  collapsed folder spring-loaded, the undo and redo menu titles, and a
  snapshot before, after the drop and after each undo step (rows with
  expansion, selection, scroll position, sidebar focus, tabs, failures).
  In test mode Undo Copy moves copies to the run's folder
  (`$TMPDIR/CatalogTests-<run>/Trash`), never the user's Trash.
- Not covered automatically: real pointer drags (the drop highlight, the
  cursor badge, Option toggled mid-drag, spring loading under a real
  pointer) and a real second volume.
