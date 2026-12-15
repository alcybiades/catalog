# Spreadsheets

Catalog shows CSV, TSV and Excel workbooks in its own grid, read-only, and
lets the assistant edit CSV and TSV files with the same table tools it uses
on Markdown tables. Numbers files and Excel 97–2004 workbooks open through
Quick Look, as Word and Pages documents do.

| File | Kind (`FileKind`) | Shown by |
|---|---|---|
| `.csv`, `.tsv` | `spreadsheet` | `SpreadsheetPane` (native grid) |
| `.xlsx`, `.xlsm` | `spreadsheet` | `SpreadsheetPane`; Quick Look (`DocumentPane`) when `XLSXReader` can't read it |
| `.numbers`, `.xls` | `document` (`DocumentFormat.numbers`, `.excel`) | Quick Look (`DocumentPane`), like Pages and `.doc` |

## Reading

**CSV/TSV** (`Spreadsheet.swift`):

- `DelimitedText.decode`: UTF-8 (a byte-order mark is dropped and
  remembered), UTF-16 LE/BE (with a mark, or recognised by its zero bytes),
  else Windows Latin 1. Agent writes go back in the same encoding.
- `DelimitedText.sniffDelimiter`: `.tsv` is tab-separated; a `.csv` uses
  whichever of `,` `;` tab `|` splits its first 50 lines most consistently
  (outside quotes), so European `;` files with decimal commas work.
- `DelimitedIndex`: RFC 4180 over the file's UTF-8 bytes — quoted fields
  with delimiters, `""` and line breaks; LF, CRLF and CR records; ragged
  rows; lenient with text after a closing quote and an unclosed quote. It
  stores only where each field lies (8 bytes a cell); cells are decoded when
  drawn. The first line is the header.

**XLSX** (`XLSXReader.swift`): the zip (`ZipArchive`, stored or deflated,
ZIP64), `_rels/.rels` → `workbook.xml` and its relationships (chart sheets
are left out; hidden sheets are marked), `sharedStrings.xml` (rich-text
runs joined, phonetic runs dropped, `_x000A_` escapes), `styles.xml`
(`cellXfs` → number formats), and each sheet read by a byte-level scanner
(element prefixes such as `x:c` are fine). Cell types: shared and inline
strings, numbers, booleans, errors, formula strings and ISO dates; formulas
show their cached values and are never evaluated. `SheetNumberFormat`
covers Excel's built-in formats and custom codes for dates and times
(including `[h]` elapsed and the 1904 system), percentages, currency
(`$`, `[$€-407]`), grouping, decimals, zero padding, scientific notation,
literals, and negative/zero sections; fractions and conditions fall back to
General. Column widths come from `<cols>`. Rows without cells are left out,
keeping the sheet's own row numbers. Merged cells, charts, comments and
styling beyond number formats are ignored. A workbook that can't be read
(not a zip, no workbook part, encrypted) shows through Quick Look.

## The grid (`SpreadsheetViewer.swift`)

`NSTableView`, view-based, with self-drawing cell views (`SheetCellView`)
that the table recycles, so only the visible cells exist or are decoded.

- Sticky header (column titles for CSV, letters for workbooks), numbered
  rows, resizable columns (widths estimated from the first 200 rows, or
  Excel's own), sheet tabs for workbooks, the open button (Numbers first
  for CSV/TSV, Excel first for workbooks; see `DocumentApps.choices`).
- Click a header to sort the view: numbers by value, then text in Finder's
  order, blanks last; descending reverses. The file is never changed;
  "Original Order" in the right-click menu goes back.
- Click picks a cell (←/→ move it, ↑/↓ move the row); ⌘C copies the cell,
  or the selected rows as tab-separated text; the menu copies a cell, rows
  or a column; double-click or Return shows the whole cell to select text.
- ⌘F finds in every cell (ignoring case and accents) in the view's order:
  the first match is picked at once, the rest arrive in batches; ↩ / ⇧↩
  step through them.
- Numbers are right-aligned; line breaks in a cell show as spaces.
- Themed from `Theme` (foreground, secondary, table rules and header fill,
  selection) and redrawn when the theme changes.
- Large files: the first 2,000 rows show while the rest are indexed, then
  the grid fills in place; sorting waits for the whole file. Files over
  2 GB aren't read. At most 1,000 columns are shown.
- Live: the file is watched and shown again only when its version
  (`DocumentFile.Version`: inode, date, size) changes, keeping the sheet,
  sort and scroll position — reading the file (Quick Look, thumbnails, the
  agent) never reloads it.

Measured on an M-series Mac (`make test`, a generated 100,000 × 20 CSV,
15 MB): first rows 58 ms, whole file 193 ms; a scroll step (layout and
draw of a new screen) p50 3.3 ms, p95 4.3 ms, max 5.1 ms; sort by a text
column 176 ms; find through 2 million cells 0.6 s (ASCII queries skip
rows by their bytes first). The parser alone indexes it in ~16 ms.

## The assistant

The table tools (`docs/agent-tables.md`) take a `.csv` or `.tsv` path (or
the spreadsheet open in the tab when `path` is omitted):

- `tables_list`: one table (`ref` is the file name; `table` may be left
  out), its columns, row count, key column, `fileVersion`, delimiter and
  encoding.
- `tables_read`: the same `columns`, `rows` (keys, indexes, filters),
  `where`, `offset`, `limit` as for notes.
- `tables_edit`: `set_cells`, `add_rows`, `delete_rows`, `move_row`,
  `sort`, `add_column`, `rename_column`, `delete_column`, `move_column`,
  `fill_column` (`DelimitedTables`); `set_alignment`, `name_table` and
  `create_table` are refused by name. Atomic, with `dryRun` and
  `fileVersion`. Cells are plain text (no Markdown, no `<br>`); keys match
  ignoring case and runs of spaces. Untouched records keep their bytes and
  line breaks; changed records keep their untouched fields' quoting; new
  fields are quoted only when needed (or always, when the file quotes every
  field). Written atomically through `NSFileCoordinator`, refusing a change
  made on disk since the read; the open grid reloads.

Excel workbooks are read-only: `tables_list` lists each sheet as a table
(`readOnly: true`), `tables_read` reads one (its first row the header),
`tables_edit` refuses. The assistant's `read_file` returns a workbook's
sheets as tab-separated text. The open tab's context gives the sheet's
shape and first 30 rows.

## Testing

- `make test` → `Support/SpreadsheetTests` (pure: CSV edge cases,
  encodings, delimiter sniffing, number parsing, number formats, a
  generated workbook — deflated and stored zips — the CSV operations, and
  timings) and `Support/WorkspaceTests` (kinds, open buttons, the grid in a
  window: loading, sorting, copying, finding, reload-once, TSV, workbook
  sheets, the Quick Look fallback, the 100k-row timings, and the table tools
  on CSV/TSV/XLSX files). Fixtures are generated
  (`Support/TestFixtures/SpreadsheetFixtures.swift`); nothing binary is
  committed.
- Test-mode flags for snapshots, applied once the first spreadsheet loads:
  `--sheet-select N`, `--sheet-sort "column[,desc]"` (number or title),
  `--sheet-pick "row,column"`, `--sheet-find "text"`; `--document-apps
  numbers,excel` stands in for the installed apps. With
  `CATALOG_MEDIA_LOG=path` each load logs `spreadsheet <name> <rows>x<cols>
  in <ms>ms` (and fallbacks, finds).

## Not yet

- Editing cells by hand in the grid (agents edit CSV/TSV through the tools).
- Formula evaluation, charts, merged cells, cell styling, `.xlsb`, `.ods`.
- A frozen row-number column when scrolling sideways.
