# New items and renaming in the sidebar

New Folder, New File and New Markdown never show a dialog. As in Xcode
and VS Code, the item is created at once and its name goes straight into
inline edit mode in the sidebar.

## Creating

- Entry points: the row context menu ("New Folder", "New File"; no "…"
  since no dialog follows) and the root row's hover buttons (New Folder,
  New Markdown). There are no menu-bar commands for these.
- The target folder is the clicked or selected folder, the parent of a
  selected file, or the root (`FolderSidebar.directory(for:)`, unchanged).
- Names: "untitled folder", "untitled.md" (New Markdown) and "untitled"
  (New File), numbered Finder style when taken ("untitled folder 2",
  "untitled 2.md"; `SidebarNaming.uniqueName`).
- The parent expands, the new row is inserted in its sorted place without
  reloading the tree (nothing collapses, the scroll position stays), and it
  is selected, scrolled into view and put into edit mode. A folder's whole
  name is selected; a file's base name only ("untitled" of "untitled.md").
- A new file opens in a tab (as before) only once its name is settled, so
  the tab has the final name.
- If the item can't be created (no permission, say), the sidebar beeps.

## Editing a name

- Return or clicking away commits. Escape keeps the name the item had (for
  a new item, the untitled name: it already exists, as in Xcode).
- An empty or unchanged name keeps the current one. "." and "..", names
  starting with "." (they'd hide the item) and names over 255 bytes are
  invalid: a beep, and the current name stays.
- A sibling's name, or a "/" or ":", is refused with a beep: on Return the
  field stays in edit mode so the name can be fixed; clicking away reverts.
  Never a modal. The item's own name in another case is not a clash
  ("Notes" → "notes" renames, through a temporary name).
- After a rename the row moves to its sorted place and stays selected
  (expanded, for an expanded folder).
- The field is the row's own label made editable, so the font, inset and
  colours are the row's and the text doesn't move when editing starts.
- A file-watcher report that arrives mid-edit is held and applied when the
  edit ends, so the row, its edit and the typed text stay put.
- A theme or font change, or the sidebar's repositories being re-listed,
  commits the edit first.

## Renaming existing rows

- "Rename" in a row's context menu, or Return on a selected row (Finder's
  convention; Return did nothing in the sidebar before). The root row (the
  workspace or Local folder's root) can't be renamed.
- The rename goes through the same hooks as a drop on the sidebar
  (`onWillTransfer`, `onItemsMoved`, `EditorWindowController+FileMoves.swift`):
  open notes save first, and every window's tabs on the file, or on files
  inside a renamed folder, follow the new path.

## With drops (docs/sidebar-drop.md)

- A drop, or its Undo or Redo, arriving while a name is being edited
  commits the name first (`commitNameEdit`): the rename and the row's move
  happen at once, and a drop proposed on the edited row lands in the
  renamed folder (`currentItem`). The drop then updates the tree as usual.
- Spring-loading doesn't open folders while a name is being edited.
- A drop's "keep both" names (`SidebarDrop.uniqueName`) use the same Finder
  numbering as untitled items (`SidebarNaming.uniqueName`).

## Code

- `Sources/Catalog/SidebarNaming.swift`: the pure parts (untitled names,
  numbering, validation, the selection range), tested by
  `Support/SidebarNamingTests` in `make test`.
- `Sources/Catalog/SidebarRename.swift`: `SidebarNameEditor` (the field's
  delegate: Return, Escape, ending) and the test flags below.
- `FolderSidebar`: `newItem`, `renameSelected`, `renameItem` and the tree
  updates after an edit.
- The workspace UI suite (`Support/WorkspaceTests`) drives the whole flow
  through the field editor: creation, refusals, a watcher report mid-edit,
  Escape, numbering, Return and Rename on existing rows, tabs following a
  file and a folder, a case-only rename.

## Test flags (test mode)

- `--sidebar-new folder|markdown|file` creates an untitled item in the
  sidebar's folder 1.5 s in and leaves it in edit mode.
- `--sidebar-type "Text"` types over the selected part of the name 1.5 s
  later (through the field editor, as keystrokes would; no real events).
- `--sidebar-commit` presses Return in the field 1.5 s after that.

For example, with a temporary fixture folder and HOME:

```sh
HOME=$tmp/home CATALOG_TEST_MODE=1 dist/Catalog.app/Contents/MacOS/Catalog \
  $tmp/Fixture --sidebar-new folder --sidebar-type "Drafts" --sidebar-commit \
  --frame 80,80,700,420 --snapshot $tmp/new.png --snapshot-delay 2.5 \
  --snapshot-frames 3 --snapshot-interval 1.5
```

captures the untitled folder in edit mode, the typed name, and the
committed rename.
