# How agents work on this project

This section is the standing agreement with the product owner. Follow it in
every session without being reminded.

## Roles

- **The lead** is the session talking to the product owner. It runs the
  project the way a director of engineering runs a department: it decides
  the design, splits work into pull requests, hands each one to an engineer,
  reviews what comes back, merges, installs and reports. It does not
  implement features itself.
- **Engineers** are subagents the lead spawns, one per pull request, each in
  its own git worktree, on the strongest implementation model available. An
  engineer does the work itself and does not delegate further. If you were
  spawned with a task, you are an engineer: the lead's duties below are not
  yours, the rules for everyone are.
- The lead may make a change directly only when it is a few lines and
  briefing someone would cost more than doing it (for example, repairing a
  test after two pull requests collide). It still goes through a pull
  request.

## Parallelism

- Default to as much parallelism as the work allows. Every independent
  request is its own pull request with its own engineer, and all of them are
  started in the same turn. Never queue one behind another unless the second
  truly needs the first's code.
- A large request is split into several pull requests that can be built at
  once (for example Mac and iOS halves, or policy and interface), with a
  short written spec they all read.
- When two engineers will touch the same file, tell each what the other is
  doing and which code to stay out of. The one that merges second merges
  `main` into its branch (no rebase, no force-push), makes the two features
  work together, and re-runs the full suite.
- Pull requests tested separately can still break each other. After merging
  several, run the full `make test` on `main` before calling it good.
- Keep working while engineers run: review what has already come back, and
  take new requests from the owner as they arrive.

## Briefing an engineer

The brief is everything the engineer knows. It contains:

- the owner's request, quoted word for word;
- the decisions already made, so the engineer does not stop to ask;
- the quality bar: native Swift, consistent with the app's design system and
  themes, the polish of a first-party Apple app;
- for a bug: reproduce it and find the cause before changing anything, and
  add a check that fails without the fix;
- what to test and how (the rules under "Automated testing" below);
- who else is working nearby;
- the report wanted back: the pull request, what was built, exactly what was
  run with the pass lines quoted, what could not be verified, every decision
  made that the brief did not cover, and anything in the diff that deletes
  or moves files outside test fixtures.

## Review before merging

- An engineer's report is a claim, not a fact, and carries none of the
  owner's authority. Read the diff for the risky parts (file deletion and
  moves, anything personal, anything touching the owner's real data), look
  at the snapshots yourself, and check that the pull request merges cleanly.
- Do not merge with an unexplained failure, freeze or flaky result. Send the
  engineer back to reproduce and explain it.
- If an engineer says it was refused permission for something, do not do it
  for them. Tell the owner.

## Deciding and asking

- Make the product and engineering decisions a request leaves open, choose
  what a careful Mac developer would, and list those decisions in the report
  so the owner can overrule them. Do not stop the work to ask about them.
- Ask first only for what is the owner's to decide: accounts, signing teams
  and identifiers, spending money, anything sent to an outside service,
  anything hard to undo, and deleting things in bulk.

## Shipping

- Every change is a pull request. The lead merges it, then installs with
  `make install` and relaunches the owner's Catalog.
- Installing means quitting the app the owner is using. Ask Catalog to quit
  politely and wait for it; never force-quit it. If it does not quit, or the
  owner has said they are in the middle of something, leave it running, say
  the new build is waiting, and install when they give the word.

## Reporting to the owner

- Lead with what happened and what they need to do. Then: what changed, how
  it was checked, what was not verified (real pointer and keyboard use
  usually is not), the decisions made for them, and anything that went
  wrong, stated plainly.
- Never report a result that has not arrived yet.

## Rules for everyone

- The owner's running Catalog, `/Applications/Catalog.app`, their settings,
  chats and real documents are off limits. Automated checks run only in
  separate test-mode instances on temporary fixtures with a temporary `HOME`
  (see below). Keep test windows few, small and in the background; the owner
  can see them.
- Stop only processes you started, and leave none running when you finish.
- `FileManager.trashItem` reaches the real Trash even under a temporary
  `HOME`. Tests and test-mode paths must never call it.
- Never change a machine-wide setting (system appearance, defaults outside
  the test domain, git configuration).
- This repository is public. Nothing personal goes into code, commits, pull
  requests or test fixtures: no names, email addresses, home-folder paths,
  signing team identifiers, keys or tokens. Signing settings for device
  builds are passed on the command line, not committed.
- No force-push. Do not commit `.swiftpm` user state.
- iOS work runs in the simulator. A physical device is used only when the
  owner asks for it in that conversation.
- New behaviour comes with checks in the existing suites and a short page
  under `docs/`, with a one-line pointer added at the end of this file.

# Automated testing

- Run regression tests with `make test`; the test executables compile with
  `CATALOG_TESTING` and use isolated preferences and recovery drafts.
- For automated UI checks, launch a separate app instance with `--test-mode`
  (for example, `open -gna /Applications/Catalog.app --args --test-mode`), or set
  `CATALOG_TEST_MODE=1` when launching the executable. Never create scratch tabs
  or type test content into the user's normal Catalog session.
- Test-mode instances run in the background (no Dock icon or menu bar) and never
  take focus, so the user can keep typing elsewhere. Always pass `-g` to `open`;
  never activate a test instance or send it keystrokes. Liquid Glass draws in its
  inactive style in these windows; that is expected.
- Use temporary fixture files for edits. Test mode isolates app state, but
  explicitly opened files still save to their supplied paths.
- A preview intended for the user to use with their own documents may launch
  normally; do not use that session for automated edits.
- Scripting flags for checking UI in a test-mode launch: `--wiki "Title"`
  opens an article, `--assistant` shows the assistant, `--ask "Question"`
  sends it one, `--assistant-model codex:<model>` (or `claude-code:opus`,
  `claude-api`, `apple`) picks its model, `--theme dark` (or `plasma`,
  `dark-glass`, `light`, `light-glass`, `paper`) picks the theme, `--browse
  /folder` opens the icon browser there (with a workspace folder also passed,
  Back leads up to it), `--scroll N` scrolls the note (or to Wikipedia block N, or a PDF N points down; with `CATALOG_MEDIA_LOG` the PDF logs each load and reload and where it sits then and 3 s later), `--caret N`
  puts the note's caret at character N (an embedded quote there shows its syntax),
  `--view-lead` opens the article's lead image in the image viewer once it loads
  (`--view-caption "Text"` replaces its caption, `--view-zoom N` opens it zoomed
  to N), `--wiki-search "Query"` opens the article's bar search with the
  query typed (and its suggestions) once the article loads, `--move-tab` moves
  the current tab to a new window (other windows snapshot as `path-2.png`, …), and
  `--snapshot path.png` (`--snapshot-delay seconds`) captures the window's
  composite, glass included; `--snapshot-frames N` (`--snapshot-interval
  seconds`, default 0.1) keeps capturing as `path-f1.png`, … to catch
  animations. `--swipe x,y,dx,dy` (test mode) sends a trackpad gesture with
  momentum through the window at point x,y from its top-left, four seconds
  in (after `--scroll`); with `CATALOG_SCROLL_LOG=path` each step logs where
  the page, its text origin and each table scroller sit. `--resize-sweep
  from,to,steps` (test mode) steps the window's width from `from` to `to` and
  back five seconds in (after `--scroll`), laying out and drawing each step at
  once, and writes each step's time with p50/p95/max (and the wall time per
  step, including deferred work) to `CATALOG_RESIZE_LOG` (default
  `$TMPDIR/catalog-resize.log`), e.g. on a note full of wide tables (they reach
  into the margins, see `TableBreakout`). `--frame x,y,w,h` sets the window frame in points from the
  primary screen's top-left; a folder path argument opens it as the workspace
  (add a note's path to show it too) and `--media` opens it in the icon
  browser; `--assistant` shows the floating panel and `--assistant-docked` the
  docked one; `--transcript file.json` (test mode only) preloads a canned
  conversation, as in `Support/Showcase/transcript.json`, without calling a
  model (an entry's `"media": [path or URL, …]` shows images, videos, PDFs and
  3D models under it; replies' own media links show too). `--transcript` may repeat or name a
  folder (each `.json` in it, by name) to preload one chat per file, the first
  current; a file may also be `{"items": [entries], "minutesAgo"?: N,
  "unread"?: true, "responding"?: true}` to stage the chat list's times, unread
  dots and spinners; an entry's `"author": "Agent name"` and the file's
  `"participants": ["Name", …]` stage a chat with workspace agents (names
  resolve in the `--browse` folder, else the open folder), so a group chat
  renders without calling a model. `--send "Text"` (test mode, repeatable)
  sends each message once the chat has gone quiet (no thread working), for
  real end-to-end runs (pick a cheap model, e.g. `--assistant-model
  claude-code:haiku`); `--draft "Text"` types into the input (`@C` shows
  the @ completion); `--agent-picker` opens the avatar button's "Add an
  agent" popover (snapshots save it as `path-child1.png`). The chat's JSON
  is in `$TMPDIR/CatalogTests-<run>/Chats/`. `--chat-list` (test mode) opens the chat list after
  launch (snapshots save it as `path-child1.png`). Test-mode chats are saved
  to a per-run temporary folder, never `Application Support/Catalog/Chats`;
  `--lightbox N` opens the
  transcript's Nth media item in the lightbox (snapshots also save windows
  over the window as `path-child1.png`, …), and `CATALOG_MEDIA_LOG=path` logs
  media loading and lightbox steps; `--mcp-servers file.json` (test mode only)
  lists fixture MCP servers (`[{"name", "transport": "http"|"sse"|"stdio",
  "url"?, "command"?, "arguments"?, "enabled"?}]`) in Settings and gives them
  to the assistant. Workspace agents (`<folder>/agent-memories/<name>/`, see
  `docs/multi-agent.md`): `--agent-sheet new|info|picker|avatars` (test mode
  only) shows the New Agent sheet, Get Info for the first agent, the "Add an
  agent" popover, or the avatar circles and stacks, for the `--browse
  /folder` workspace (snapshots save a sheet as `path-sheet.png` and the
  popover as `path-child1.png`); `--agents-dump file.json` writes that
  workspace's agents as JSON once loaded and again on every change, so
  outside edits to their folders can be checked from the shell (with
  `CATALOG_MEDIA_LOG=path`, avatar imports log too). Each test-mode launch gets its own preferences suite, so concurrent
  instances keep their own themes. `Support/Showcase/stage.sh [app] [shots]`
  tiles the four README showcase windows, optionally snapshotting each.
- File kinds (`FileKind.classify`): Markdown and plain-text notes, images,
  PDFs, video and audio (AVFoundation's types only; others such as WebM stay
  unsupported) and 3D models (`ModelFormat`: OBJ, USD/USDA/USDC/USDZ, STL,
  PLY, Alembic, glTF/GLB, `.blend`, and DAE/FBX, which show a notice) and
  Word and Pages documents (`DocumentFormat`: `.docx`/`.docm`/`.dotx`, `.doc`,
  `.pages` as a zip or a package folder, which lists as a file) open in
  tabs; video edit projects (`.cve`, `videoProject`) go to
  `VideoEditorLauncher` (or a "not available" notice); anything else hands
  off to the system. A PDF path passed at launch opens in a tab (PDFKit), and
  `--browse` on a folder of PDFs shows their first pages. Generate fixture PDFs
  (CoreGraphics' PDF context, as the tests do) rather than committing
  binaries; a damaged or password-protected PDF shows its error or locked
  state. Likewise generate fixture movies and tones with
  `Support/TestFixtures/MediaFixtures.swift` (AVAssetWriter, AVAudioFile). A
  video or audio path passed at launch opens in the player, paused;
  `--video-time seconds` opens it at that time (for snapshots of a frame with
  the controls showing), and `--video-editor-stub` (test mode) registers a
  stand-in editor so the Open in Editor button shows (with
  `CATALOG_MEDIA_LOG=path`, pressing it logs). A damaged movie shows its error;
  a movie or audio file replaced on disk reloads in place. Test instances still
  write thumbnails to the shared `Caches/com.grant.catalog/Thumbnails-v1`
  (keyed by path, size and date), so touch a fixture to force a fresh one.
  Model fixtures are generated too (see `Support/ModelFixtures.swift`: OBJ
  with MTL and texture, ASCII STL and PLY, glTF and GLB). A model tab takes
  `--model-wireframe`, `--model-no-grid` and `--model-rotate` (test mode).
  SceneKit doesn't draw into a test window hidden behind others, so snapshots
  cover each 3D view with an offscreen still. A `.blend` converts through
  Blender when it's installed (test runs cache the result in a temporary
  folder).
- Documents (`DocumentPane`, `DocumentFile`) render read-only through Quick
  Look (`QLPreviewView`, in process) after an off-main structure check; a
  damaged file shows its error. Generate fixtures with
  `Support/TestFixtures/DocumentFixtures.swift`: a hand-written `.docx`
  (title, headings, bold/italic, a list, a table, an inline picture), a
  `.doc` (AppKit's writer), and synthetic Pages files (a zip with only
  `preview.jpg`, a package with only `QuickLook/Preview.pdf`) that exercise
  the embedded-preview fallback; there is no Pages writer, so for a real
  modern `.pages` copy a template from
  `/Applications/Pages.app/Contents/SharedSupport/Templates` to a temp file
  (never drive Pages). Test mode: `--document-fallback` shows the fallbacks
  instead of Quick Look (a Word file's text on a page, a Pages file's
  embedded preview); `--document-apps word,pages,default` (or `none`) stands
  in for the installed apps behind the Open in Word / Pages button, and
  pressing it only logs (`CATALOG_MEDIA_LOG=path`; `document open …`, and
  `document <name> <rendering> in <ms>` per load). Quick Look's remote view
  shows in `--snapshot` captures of hidden test windows.
- Spreadsheets (CSV, TSV, XLSX in a native grid; Numbers and `.xls` via Quick Look; the table tools on CSV/TSV): see `docs/spreadsheets.md` (fixtures in `Support/TestFixtures/SpreadsheetFixtures.swift`, `--sheet-*` test flags).
- Video editor (test mode; see `EditorScripting`): `--video-editor <media or
  .cve>` opens the editor window alone (snapshots capture it, or the viewer's
  full-screen window). Once its media has loaded and a frame shows, these
  run in the order given: `--editor-seek <frame>`, `--editor-play`,
  `--editor-pause`, `--editor-rate <±1|2|4|8>` (shuttle), `--editor-wait
  <seconds>`, `--editor-scrub <from>,<to>,<seconds>` (a synthetic scrub
  through the transport, 120 steps a second), `--editor-apply '<EditCommand
  JSON>'` (repeatable), `--editor-select <clip id|first|all>`,
  `--editor-crop` (crop handles), `--editor-zoom fit|50|100|200`,
  `--editor-fullscreen` (in test mode the full-screen window opens behind
  others), `--editor-export <path>` (exports through the sheet),
  `--editor-export-sheet` (shows it), `--editor-inspector-hidden`,
  `--assistant-docked`, and for the timeline in the window
  `--editor-timeline-zoom <pixels a second|fit>`, `--editor-timeline-scrub
  <from>,<to>,<seconds>` (the ruler dragged with synthetic pointer events
  through the timeline's own handlers, so through the transport),
  `--editor-timeline-trim "<clip id>,head|tail,<frames>[,ripple]"` (a trim
  left in progress) and `--editor-timeline-sweep` (the harness's sweep,
  logged with `CATALOG_TIMELINE_LOG`), `--editor-send "Text"` (repeatable:
  sends it from the window's assistant and waits for the reply); `--editor-quit-after
  <seconds>` quits. `--editor-mcp-info <file>` writes the assistant tools'
  MCP endpoint once the editor is ready (`url`, `port`, `token`, the
  window's `context` summary, and the `claude`/`codex` arguments and
  environment a run from it would use), so a script can drive the tools
  over HTTP; `make test-editor-mcp` does that with curl (`EDITOR_MCP_ARGS="--snapshot path.png"` also captures the window after its batch). A test-mode HOME
  has no Claude Code sign-in, so for a real agent run, run `claude` from
  your own shell with those arguments against the test instance. With
  `CATALOG_EDITOR_LOG=path` the editor logs one line per event (`frame`
  presentation times and `drop`s while playing, `scrub` request → frame
  latency per step, `seek`, `swap` edit → frame latency, `scrubaudio`
  position → sound latency, `build` times, `main` stalls over 8 ms while
  playing or scrubbing, `export`, `script` steps). `make benchmark-editor`
  builds the app, generates a fixture project (1080p30 H.264 ×2 with a
  dissolve and two layers, 4K HEVC) and runs these scenarios against the
  budgets in `docs/video-editor.md`; `.build/tests/editor-benchmark
  --fixtures <folder>` only writes the fixture project (`Benchmark.cve`,
  fixed clip ids such as `clip-v2-overlay`) for UI checks.
- `make test-chat-scroll` runs the workspace suite with `CATALOG_SCROLL_TESTS=1`, adding the agent chat's scroll checks (send jumps to the bottom, streaming doesn't yank a reader); they're off in `make test` because SwiftUI's lazy list occasionally loops forever laying out in an offscreen window (about 1 run in 8–25), so the target kills the run after 10 minutes.
- The assistant's table tools and scripting sandbox (`docs/agent-tables.md`):
  `--notes-mcp-info <file>` (test mode) writes, once the note window is up,
  the table tools' MCP endpoint for its runs (`url`, `port`, `token`,
  `target`, the open note's `path`, the run's `directory` and `scratch`
  folder) and the `claude`/`codex` arguments and environment a run from it
  would use (sandbox `--settings` included), then answers `<file>.cmd` (a
  line: `undo`, `redo` or `state`) in `<file>.state` with the open note's
  buffer, edited flag and undo name. `make test-table-mcp` drives it with
  curl on a generated 22-table note (`TABLE_MCP_ARGS="--snapshot path.png
  --theme dark"` captures the window after the batch; `--serve N --keep`
  only keeps the instance up N seconds for a real `claude` run from your
  shell with those arguments; `.build/tests/table-mcp-test --fixtures-only
  <folder>` writes just the note). `make test-agent-sandbox` proves the
  scripting sandbox with real haiku runs (needs a signed-in `claude`; a few
  cents). `--settings` (with `--snapshot`) captures the Settings window,
  which has the "ask before" control (docs/agent-permissions.md)
  (`.build/tests/table-mcp-test --settings-shot path.png --theme dark`).
  `--snapshot` captures come out blank while the screen is locked.
- Connected agents (the inbound MCP server, `docs/mcp-server.md`): `make test-inbound-mcp`; test flags `--inbound-mcp-fixture`, `--inbound-mcp-info`, `--connected-agents[-reveal|-shot]`.
- The quiet chat (status rows, work details, the narration rule), its `--transcript` additions (`"working"`, `"tool"`, `"turn"`, `"narration"`) and `--chat-details <name|assistant|crowd>`: see `docs/multi-agent.md` ("Quiet chat").
- Agent permission cards, `request_access` and their test flags (`--permission-auto`, `--permission-mcp-info`, `make test-permission-mcp`): see `docs/agent-permissions.md`.
- A freshly built `dist/Catalog.app` lists `~/Documents` in its sidebar before
  any folder passed at launch opens, which can raise a privacy prompt; for
  automated checks, run its executable directly with `CATALOG_TEST_MODE=1` and
  `HOME` set to a temporary folder.
- Open notes follow their files live: to check how an outside (assistant)
  edit animates in, launch on a fixture note with `--snapshot-frames`, wait
  for the first snapshot, then overwrite the fixture file from the shell.
- Open in DaVinci Resolve / Final Cut Pro (FCPXML handoff): see `docs/pro-handoff.md` (`--handoff-apps`, `--editor-handoff-sheet`; never drive those apps).
- Video editor timeline and inspector, without the editor window:
  `--timeline-harness file.cve` (or a media file, which makes an untitled
  project of it) opens a bare window with only the `TimelineView` above the
  `InspectorView` on a headless session (no transport: the ruler sets the
  playhead directly). `--timeline-fixture N` instead generates about N clips
  over generated media (cached in `$TMPDIR/catalog-timeline-fixture-v2`):
  picture with linked sound on V1/A1, overlays on V2, music on A2, gaps,
  dissolves and dips, fades, a disabled clip (the 6th on V1) and an offline
  one (the 3rd on V2). Scripting (test mode): `--timeline-zoom
  pixelsPerSecond`, `--timeline-scroll seconds`, `--timeline-scroll-y
  points`, `--timeline-playhead frame`, `--timeline-heights points` (every
  track), `--timeline-tool blade`, `--timeline-select "0,3,t0"` (clips by
  index across V1, V2…, A1, A2…, each by start; `tN` is a transition),
  `--timeline-apply '<EditCommand JSON>'` (repeatable; applied
  `--timeline-apply-delay` seconds after launch, default 1.5, then one a
  second, animating as outside edits do; `$clipN`, `$transitionN`, `$mediaN`
  and `$track:V2` stand for ids), `--timeline-drag "clip,frames[,tracks]"`
  and `--timeline-trim "clip,head|tail,frames[,ripple]"` (a drag left in progress,
  snapping, to snapshot the preview and snap line), `--timeline-size w,h`
  and `--timeline-quit-after seconds`. The harness takes `--snapshot`,
  `--snapshot-delay` (default 2), `--snapshot-frames` and
  `--snapshot-interval` itself. `--timeline-sweep` runs a scripted
  scroll-and-zoom sweep three seconds in (pans at fit, close and medium zoom,
  zooms from the whole project to frames and back, a vertical scroll), and
  with `CATALOG_TIMELINE_LOG=path` logs frame times, per-frame main-thread
  work (layout plus Core Animation commit), slow renders, and main-thread
  stalls over 8 ms (a watchdog thread), ending with p50/p95/max; the summary
  also prints to stdout.
- Audio files open in the audio viewer (`AudioPane`: waveform, tags, speed;
  `--video-time` applies too); see `docs/audio-viewer.md`.
- iOS app (`iOS/`, `Sources/CatalogCore`): see `docs/ios.md` (`make ios-build`, `make ios-test`, simulator-only `-test-mode` flags).
- Local mode (the default) and workspaces, one root folder each (switcher, Quick Open, scoping, test flags
  and `make test-workspaces`): see `docs/workspaces.md`.
- New items and renaming in the sidebar (no dialogs; `SidebarNaming`, `SidebarNameEditor`, test flags `--sidebar-new`, `--sidebar-type`, `--sidebar-commit`): see `docs/sidebar-naming.md`.
- Dropping files on the sidebar (move, Option copies, undo) and its test flags (`--sidebar-drop`, `--sidebar-drop-source`, `--sidebar-dump`, …): see `docs/sidebar-drop.md`.
- System and System Glass themes (follow the light/dark appearance; `--theme system|system-glass`) and simulating an appearance change in a test instance (`--appearance`, `--appearance-switch`, never the machine's setting): see `docs/themes.md`.
- Editing Markdown table cells (what holds while typing, the `--type` test flag that types like a person with `CATALOG_TYPE_LOG`): see `docs/table-cell-editing.md`.
- Show in Finder, and the sidebar footer's Finder button and click-to-copy path: see `docs/sidebar-finder.md`.
- Catalog Cloud (sync, sign-in, the setup window; `make test-sync`, `make sync-stand-in`, `make preview`, `--cloud-script`): see `docs/sync.md`.
