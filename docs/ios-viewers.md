# iOS file viewers

The Files section's viewers on iPhone and iPad (`iOS/App/Viewers/`). Each
is one line in `FileViewerRegistry.viewers`; anything unclaimed opens in
Quick Look. See `docs/ios.md` for the app as a whole.

| Kind | Viewer | Files | What it does |
| --- | --- | --- | --- |
| Markdown, text | `MarkdownViewer` | md, txt, json, code… | Reader and editor (foundation). Code blocks are now coloured (`CatalogCore.CodeHighlighter` → `CodeColors`). |
| Images | `ImageViewer` | anything ImageIO reads | Zoom, pan, double tap (foundation). |
| PDF | `PDFViewer` | pdf | PDFKit, continuous vertical scroll, page indicator, search (background `beginFindString`, next / previous, highlights), a Pages / Contents sheet (thumbnails rendered from a second `PDFDocument` on its own queue; the outline), locked PDFs unlock with a password, position remembered per file. |
| Video | `VideoViewer` | AVFoundation movies | Inline `AVPlayerViewController` (scrubbing, speed menu 0.5–2×, full screen, AirPlay), a line of duration, size, fps, codecs, file size. Opens paused, stops on dismiss. |
| Audio | `AudioViewer` | AVFoundation audio | Artwork and tags, a waveform (tap or drag to scrub), play / pause, ±15 s, speed, loop, format line. Stops on dismiss. |
| 3D | `ModelViewer` | obj (+mtl, textures), usd/usda/usdc/usdz, stl, ply, gltf/glb | The Mac's loader, framing and studio ported (`Viewers/Model/Model3D.swift`, `Model/GLTF.swift`): key / fill / rim lights over an environment, shadow, grid, backdrop in the theme's colours. One finger orbits, two pan, pinch zooms, double tap or ⛶ resets; wireframe, grid, turntable, Y/Z-up; counts and size line. Blender, FBX and COLLADA show a message. |
| Spreadsheets | `SpreadsheetViewer` | csv, tsv, tab, xlsx, xlsm | `CatalogCore.DelimitedText` / `XLSXReader` into a virtualised `UICollectionView` grid (custom layout: only visible cells, sticky header row and row numbers); tap a cell for its full value and Copy; sheet picker for workbooks; row × column count. |
| Documents | `DocumentViewer` | docx, doc, pages, rtf, numbers, xls, key, pptx | Quick Look embedded as a card under a header (kind, size, date, Open in…). |
| Anything else | `QuickLookViewer` | — | Quick Look, full screen. |

Every viewer gets **Share… / Open in…** from the host's navigation bar
(`FileActionsMenu`: `ShareLink` and `UIDocumentInteractionController`).
The file list shows **thumbnails** for images, movies, PDFs
(`QLThumbnailGenerator`) and models under 32 MB (the studio's offscreen
render), made lazily when a row appears, three at a time, cached in memory
by path, size and date (`Files/FileThumbnails.swift`).

## Reloading

Read-only viewers watch their file with `FileVersionWatcher`
(`ViewerSupport.swift`): `NSFilePresenter` callbacks are debounced and the
viewer reloads only when the file's modification date, size or identity
changed. Presenter callbacks also come from iCloud metadata and from
coordinated reads (including the viewer's own), which is what made the Mac
PDF view reload in a loop. Measured on a 116 MB PDF: five callbacks, two
real changes, two reloads. A PDF reload keeps the reader's place (page and
offset into it, in page points, so zoom doesn't matter; PDFKit's
`currentDestination` drifts by about a screen on a round trip, so it isn't
used).

## Performance notes

- PDFs open off the main thread (`PDFDocument(url:)` and each page's
  bounds). On a 116 MB, 14-page PDF of 2600 px noise images (iPhone 17
  Pro simulator) the document opened in 10–40 ms off main; assigning it
  to `PDFView` costs ~100–120 ms on the main thread (PDFKit's first page),
  and each reload ~90 ms. Nothing else blocks.
- CSV: 100,000 rows × 3 columns parse well under a second (unit test bound
  5 s on the simulator); the grid only lays out visible cells, columns are
  measured from the first 300 rows.
- Waveforms decode at 8 kHz mono off main and are cached in
  `Caches/Waveforms-v1` (600 peaks per file, keyed by path, size, date).

## CatalogCore (pure, tested, Mac-ready)

- `Tables/DelimitedText.swift`: RFC 4180 CSV/TSV on bytes: quotes, doubled
  quotes, delimiters and line breaks in quotes, CRLF/LF/CR, UTF-8 and
  UTF-16 BOMs, Windows-1252 fallback, delimiter sniffing (`,` tab `;` `|`
  counted outside quotes over the first 30 lines), row limit; `TableGrid`
  with column names (A…Z, AA…); `format` writes RFC 4180.
- `Tables/ZipArchive.swift`: zip reader (central directory, Zip64, stored
  and deflated via the Compression framework) and a small writer.
- `Tables/XLSXReader.swift`: workbook sheets (with relationships), shared
  and inline strings, booleans, errors, numbers shown like a spreadsheet
  (15 significant digits), dates and times by number format (built-in ids
  and custom codes, 1900 leap-year bug, 1904 dates), percentages. Cached
  formula values; no formula evaluation, styles or merged cells.
- `Tables/XLSXWriter.swift`: small workbooks for fixtures and tests.
- `Markdown/CodeHighlighter.swift`: keywords, strings, comments, numbers.

None of these import UIKit, so the Mac's planned spreadsheet viewer can
use them as they are once the Mac target depends on CatalogCore.

## Testing

- Unit (`iOS/Tests/SpreadsheetTests.swift`, `ViewerTests.swift`): the CSV
  parser's cases, zip round trips and garbage, workbook values and number
  formats, the highlighter, the waveform reducer and a decoded tone, the
  watcher (no reload on callbacks without a change, one per change), PDF
  outline, PDF position kept across a reload and remembered on reopen,
  column measuring, the torus loading through the ported loader, video
  metadata from a generated movie.
- UI (`iOS/UITests/ViewerSmokeTests.swift`): opens each fixture in
  `Samples/` (PDF: contents sheet → chapter, search; CSV: a sideways swipe
  stays in the grid, a cell shows its value; workbook: switches sheet; 3D:
  a drag orbits rather than going back; Word; audio plays; video's
  metadata).
- Fixtures (`Support/ViewerFixtures.swift`, written into `Samples/` by
  `-fixtures`): a 12-page PDF with an outline, a 2 s H.264 movie, a 3 s
  AAC chime, a torus OBJ + MTL, a 400-row CSV with quotes and line breaks,
  a two-sheet workbook, a Word letter.
- Test-mode environment (via `SIMCTL_CHILD_…` with `simctl launch`):
  `CATALOG_EXTRA_FIXTURES=/folder` copies that folder's files into
  `Samples/` (e.g. a 100 MB PDF); `CATALOG_STALL_LOG=1` logs main-thread
  stalls over 50 ms, PDF open timings and watcher callbacks to
  `tmp/viewer-stalls.log` in the app's container.

## Not done / limits

- Picture in Picture: allowed on the player, but iOS only offers it to
  apps with the `audio` background mode, which isn't added (it's a product
  and review decision). Audio stops when the viewer closes, as asked.
- The PDF, 3D and grid views stop above the home indicator although they
  ask to ignore the bottom safe area; the strip shows the theme's
  background. The cause looks like it's in the shell (the pager's hosting
  controllers), which isn't this change's to alter; not investigated
  further.
- PDF: no annotations, no text selection menu beyond PDFKit's own; search
  results count only shows once matches arrive.
- 3D: a model's material and texture files aren't watched (only the model
  file); no animation playback controls (animated files play).
- xlsx: no formulas evaluated, no styles, merged cells or charts;
  `.xls` and `.numbers` go to Quick Look.
- Quick Look's own rendering of Word/Pages isn't themeable (white page).
