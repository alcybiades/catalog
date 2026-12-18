# Editing table cells

Markdown tables in notes are edited in place (`EditorTableEditing.swift`):
the pipes and padding are concealed, the caret lives in cells, and every
edit is an ordinary text change, so autosave, undo and the file watcher see
plain Markdown. CSV, TSV and Excel files show in the read-only grid
(`docs/spreadsheets.md`); their cells aren't edited by hand.

## What holds while typing in a cell

- **Spaces at a cell's end.** In the source, spaces after a cell's text are
  its padding (`| Ada |`), so a space typed at the end of a cell used to be
  concealed at once: the keystroke showed nothing, the caret stayed put and
  then jumped when the next word began, Backspace couldn't delete it, and a
  `|` typed after it split the cell into a new column. Spaces typed there
  are now tracked (`EditorTextView.typedCellPadding`) and shown
  (`MarkdownHighlighter.shownCellPadding`) as the cell's text while the
  caret is after them, so they show, delete, and a `|` after them is
  escaped. Once the caret leaves, they're padding again (the file keeps
  them, as before).
- **Wide tables follow the caret.** A table wider than the page scrolls
  sideways within its frame (`TableScrolling.swift`). The caret was brought
  into view when the selection moved, which happens before the keystroke's
  text is styled and the columns are measured again, so typing at the end
  of a cell ran the caret and the new text out of the frame. The caret is
  now revealed again after the edit is laid out (`EditorTextView.didChangeText`).
- **The spreadsheet grid** keeps the picked cell's row selected when the
  file changes on disk and the grid reloads.

## Checking it

- `make test`: the behavior suite's table section (spaces typed at a cell's
  end show, move the caret, delete, keep a typed `|` escaped; typing at the
  end of a wide table's last cell keeps the caret in its frame) and the
  workspace suite (`cells:`: typing a sentence into a cell of one of three
  open notes, at a person's pace, with autosave, the file watcher and an
  outside change to another line in between, never changes the tab, the
  focus, the cell's text or the caret; `grid:`: the picked cell survives a
  reload).
- Test mode: `--type "text"` types into the open note one character at a
  time through the text view's key handling, starting `--type-delay`
  seconds in (default 3) with `--type-pauses "a,b,…"` seconds between keys
  (cycling; some outlast the autosave's 0.8 s debounce). Put the caret first
  with `--caret N`. With `CATALOG_TYPE_LOG=path`, each step logs the tab,
  the first responder, the selection, the edited flag and the caret's line.
  For example, a note with a table and two other notes open, typing at the
  end of a cell:

      CATALOG_TEST_MODE=1 HOME=$tmp/home CATALOG_TYPE_LOG=$tmp/type.log \
        .build/release/Catalog --test-mode $tmp/Notes $tmp/Notes/Other.md \
        $tmp/Notes/Table.md --caret 61 --type " Lovelace" &
