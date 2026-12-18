# Catalog for iPhone: architecture (v1 foundation)

A companion app for talking to agents and browsing files on the go. Two
full-screen sections you swipe between, **Agents** (chats, like Messages) and
**Files** (the picked folder, with viewers), in the Mac app's themes, fonts and
Liquid Glass. This document is the map for the engineers building on it.

## Running it

Simulator only (no signing team yet; bundle id `app.catalog.ios`, no
`DEVELOPMENT_TEAM`). With Xcode 26.2:

```sh
make ios-build                                   # builds for any iOS Simulator
make ios-test                                    # unit + UI tests on "iPhone 17 Pro, iOS 26.2"
make ios-test IOS_DESTINATION='platform=iOS Simulator,id=<udid>'   # on a simulator of your own
make core-drift                                  # CatalogCore's verbatim copies still match the Mac files
```

Open `iOS/Catalog.xcodeproj` in Xcode to run it interactively. Products go
to `.build/ios` (DerivedData). `make build` / `make test` (the Mac app) are
unchanged; `make build` now also compiles the CatalogCore library.

To run without Xcode's UI, boot a simulator headless and launch with test
flags (they're ignored without `-test-mode`):

```sh
xcrun simctl boot <udid>                          # headless; Simulator.app isn't needed
xcrun simctl install <udid> .build/ios/Build/Products/Debug-iphonesimulator/Catalog.app
xcrun simctl launch <udid> app.catalog.ios -test-mode -fixtures -stub-agent -theme dark-glass -section files
xcrun simctl io <udid> screenshot shot.png
```

| Flag | Effect |
| --- | --- |
| `-test-mode` | Isolated settings (a fresh defaults suite), chats in a temp folder, API key in memory only (never the keychain). Required for every other flag. |
| `-fixtures` | Generates a sample folder (notes with tasks and tables, an image, a CSV, a subfolder, one agent in `agent-memories/`, and `Samples/` with one file per viewer) and two staged chats, and opens it. |
| `-fixtures` | Generates a sample folder (notes with tasks and tables, an image, a CSV, a subfolder, two agents in `agent-memories/`: Lorekeeper and Storyboard) and three staged chats (one a pinned group chat with a handoff), and opens it. |
| `-stub-agent` | Chats answer through `ScriptedTransport` (no network, no key): a real `list_directory` tool call, then a streamed reply. |
| `-theme <name>` | `system`, `system-glass` (or `automatic`), `plasma`, `dark`, `dark-glass`, `light`, `light-glass`, `paper`. |
| `-section agents\|files` | The section shown first. |
| `-open <relative path>` | Pushes that file or folder in Files (e.g. `Welcome.md`, `Harbor.png`). |
| `-chat first\|<n>` | Pushes the first chat (pinned first, then newest) or the nth. |
| `-settings` | Shows the settings sheet. |
| `-draft <text>` / `-attach <path>` | Types into the pushed chat's composer / attaches a folder file to its draft. |
| `-send <text>` | Sends it in the pushed chat once it shows (repeatable; each waits until the chat is quiet). |
| `-agents` / `-agent <name>\|new` | Pushes the folder's agents list / an agent's editor (or New Agent). |
| `-stage <scene>` | With `-fixtures`: a staged quiet-chat scene (`working`, `flow`, `two`, `crowd`, `continue`, `card`, `failure`, `stopping`); `-stage-details`, `-stage-large`, `-stage-stop`, `-focus-composer`: see `docs/ios-agents.md`, "Quiet chat". |

With `-stub-agent` the fixture agents act their parts (`ScriptedTransport.demoRouter`):
`@Lorekeeper … video` makes Lorekeeper hand a clip outline to @Storyboard, who
writes it and hands back; "tidy" makes Lorekeeper ask to delete `Budget.csv`
(an approval card, the only kind left: see the policy in `docs/ios-agents.md`). See `docs/ios-agents.md`.

Live Claude API calls need a key entered in Settings; tests never make them.

## Layout

```
Package.swift                 + iOS 26 platform, CatalogCore library product (Mac target untouched)
Sources/CatalogCore/          UI-free code for iOS (and later the Mac)
  Mirrored/                   verbatim copies of Mac files (make core-drift)
  Files/                      FileScope, FileKind, CoordinatedFiles (+ FileNames)
  Markdown/                   MarkdownBlocks (reader model), TaskList (syntax), CodeHighlighter
  Tables/                     DelimitedText (CSV/TSV), ZipArchive, XLSXReader / XLSXWriter
  Agent/                      ClaudeMessages (SSE client, models), AgentTransport (+ ClaudeAPITransport loop),
                              AgentFileTools, AgentTableTools, AgentProfiles (+ AgentProfileEditing), AgentPrompts,
                              AgentRouting (mentions, turn prompts, log), AgentPermissions, FileChange, TurnLifecycle
  Chat/                       ChatRecord / JSONValue / ChatArchive / ChatSummary (the Mac's chat file format)
  Theme/                      ThemeKind, ThemePalette (the Mac's six themes), ThemeFonts
iOS/Catalog.xcodeproj         hand-written; App/, Tests/, UITests/ are file-system-synchronized groups,
                              so adding a .swift file to those folders needs no project edit
iOS/App/                      the app (SwiftUI, Swift 5 mode like the Mac target)
  CatalogApp, AppModel        entry point; settings, folder, chats, transport
  Shell/                      RootView (sections, state restoration), SectionPager, SectionIndicator
  Theme/                      AppTheme (palette → Color, fonts, Dynamic Type), Wallpaper, ThemedBackground
  Settings/                   SettingsSheet, AppSettings, APIKeyStore (Keychain)
  Files/                      FilesSection, FolderView (+ FileRow, MoveSheet), FolderStore (bookmark), FilePresenter
  Viewers/                    FileViewerRegistry (+ FileViewerHost), MarkdownViewer, MarkdownRendering, ImageViewer,
                              PDF, Video, Audio, Model (+ Model/ ported from the Mac), Spreadsheet, Document,
                              QuickLookViewer, ViewerSupport (version watcher, share menu); see docs/ios-viewers.md
  Agents/                     AgentsSection (list, NewChatSheet, AgentAvatar), ChatView, Composer (+ mic seam),
                              ChatSession, ChatStore, ScriptedTransport
                              QuickLookViewer
  Agents/                     AgentsSection (list, NewChatSheet, AgentAvatar), ChatView (cards, chips, sheets),
                              AgentEditor (+ AgentListView), Composer (+ mic seam), ChatSession (routing),
                              ChatStore, BackgroundTurns (background time, notifications), ScriptedTransport
  Support/                    LaunchOptions (test flags), Fixtures
iOS/Tests/                    Swift Testing unit tests (CatalogCore and app logic), hosted in the app
iOS/UITests/                  XCUITest smoke test
```

## App shell

- **Sections.** `SectionPager` is a `UIPageViewController` holding one
  `UIHostingController` per section, so each section's `NavigationStack` is
  a properly contained view controller. (SwiftUI's paging `ScrollView` and
  page-style `TabView` both lose the navigation bar's layout margins: large
  titles sit at x = 0.) Both sections stay alive across switches.
- **Gestures.** The pager takes horizontal swipes only while the visible
  section is at its root (it drops its data source otherwise). Deeper,
  horizontal drags belong to the screen: the system back swipe (from
  anywhere on iOS 26, which the UI test checks pops back rather than
  switching sections), sideways-scrolling tables, a zoomed image. The glass
  `SectionIndicator` shows at the roots and switches by tap too.
- **State restoration.** `@SceneStorage` keeps the section and each
  section's navigation path (`FilesRoute` by relative path, `AgentsRoute` by
  chat id); routes whose file or chat is gone are dropped on restore.
- **Settings** (gear on each root): folder, API key (Keychain,
  `AfterFirstUnlockThisDeviceOnly`), default model, theme.

## Theming

`ThemePalette` ports the Mac's `Palette` value for value (Plasma, Dark, Dark
Glass, Light, Light Glass, Paper; no per-color overrides yet). `AppTheme`
turns it into SwiftUI colors and fonts and is passed down as
`@Environment(\.theme)`. The picker lists **System** (Light / Dark) and
**System Glass** (Light Glass / Dark Glass, the default) first, with split
light/dark swatches; both follow the system's color scheme and resolve
through CatalogCore's `ThemeChoice`, the Mac's own file mirrored verbatim
(see [themes.md](themes.md)). Earlier builds' stored `automatic` reads as
System Glass.

Fonts: the Mac draws notes in **Hoefler Text** and chrome in **Helvetica**
(`Theme.defaultFontFamily` / `defaultInterfaceFontFamily`). Both are
**system fonts, not bundled**, on macOS and on iOS (a unit test checks they
exist on the simulator); `AppTheme.body(_:)` / `interface(_:)` use them with
`relativeTo:` so they follow Dynamic Type, falling back to the system font
if a family is missing. Code uses the system monospaced font, as on the Mac.

Glass themes (`blurRadius > 0`) draw `Wallpaper` behind everything: an
original procedural image (a mesh gradient with three broad ribbons, a dusk
palette for dark themes and a morning one for light), Gaussian-blurred by
the theme's radius and tinted with its background at its opacity, like the
Mac window over a desktop. No image asset is shipped. Controls on top use
`.glassEffect` (the section indicator, the composer) and the system's
Liquid Glass bars.

## Files

- **Folder.** Picked with `.fileImporter(allowedContentTypes: [.folder])`,
  kept as a bookmark (`FolderStore`), opened with
  `startAccessingSecurityScopedResource`. Stale bookmarks are refreshed;
  a missing folder asks to pick again. No custom sync: iCloud Drive syncs.
- **Coordination.** Every read, write, create, rename, move and delete goes
  through `CatalogCore.CoordinatedFiles` (`NSFileCoordinator`). Writes can
  pass the bytes they expect on disk and are refused with
  `CoordinatedFiles.Conflict` if the file changed meanwhile (the editor
  then offers "Keep my version / Use the file's"). Screens watch their
  folder or file with `FilePresenter` (`NSFilePresenter`) and reload.
- **iCloud.** Listings carry `FileEntry.cloud` (`local`, `notDownloaded`,
  `downloading`, including legacy `.Name.icloud` placeholders). Rows show a
  cloud badge or spinner; "Download" in the context menu starts one; opening
  a file downloads it first (`FileViewerHost`, a coordinated read). A folder
  with downloads in flight re-lists every second.
- **Browsing.** Folders first, sorted by name / date / kind; search
  (`.searchable`) finds names anywhere below the current folder; pull to
  refresh; new note / new folder (+ menu), rename, move (folder picker
  sheet) and delete (confirmation; Trash or Recently Deleted when the volume
  has one) from the context menu or swipe actions.

### Viewer seam

```swift
@MainActor protocol FileViewer {
    static var identifier: String { get }
    static var kinds: Set<FileKind> { get }           // FileKind is in CatalogCore
    static func canOpen(_ file: OpenedFile) -> Bool   // optional narrower check
    static func makeView(for file: OpenedFile) -> AnyView
}
FileViewerRegistry.viewers = [MarkdownViewer.self, ImageViewer.self]   // add one line per viewer
```

The host has downloaded the file and owns the navigation bar and title.
Anything unclaimed opens in `QuickLookViewer`. Shipped viewers:
**Markdown** (reader from `MarkdownBlocks`: headings, paragraphs with inline
styling in the theme's colors, lists, task checkboxes that toggle the `[ ]`
in the file, quotes, code, tables that scroll sideways, images by relative
path inside the folder or https; plus a plain editor saving through
coordination) and **images** (`UIScrollView` zoom: pinch, double tap, pan),
then **PDF, video, audio, 3D models, spreadsheets (CSV/TSV/xlsx) and
documents** (embedded Quick Look): see `docs/ios-viewers.md`.

## Agents

- **Transport seam** (`CatalogCore/Agent/AgentTransport.swift`):
  `AgentTransport.run(AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error>`.
  The request carries model id, system prompt, the thread's API history,
  its prompt, the `FileScope`, who is speaking (`agentID`, `agentName`,
  `agentFolder`), attachments, the approver and remembered rules; events
  are text deltas, tool started / updated / changed / finished, and the
  growing history. `ClaudeAPITransport` is v1's only
  backend: the Messages API from the phone with the user's key, streaming
  over SSE (`ClaudeMessages`, adapted from the Mac's `ClaudeAgent`, with
  the HTTP layer behind `MessagesStreaming` for tests), running tools
  in-process until the turn ends. A remote transport (a Mac running Claude
  Code or Codex for the phone) would conform to the same protocol; it isn't
  built.
- **Request options** per model (`ClaudeModel`): adaptive thinking, effort
  `medium`, `max_tokens` 64000, prompt caching, `eager_input_streaming`
  on every tool (inputs parsed strictly; invalid JSON becomes an error tool
  result, as on the Mac), and the server-side refusal fallback
  (`fallbacks: "default"`, beta `server-side-fallback-2026-07-01`) for
  Opus 5.5, Sonnet 5.5 and Fable 5.2; Haiku 5.5 has no server-side fallback,
  so it's sent without. Default model `claude-opus-5-5`; Settings offers
  `claude-sonnet-5-5`, `claude-haiku-5-5`, `claude-fable-5-2`, and each chat
  can switch from its avatar menu.
- **Tools** (`AgentFileTools`): `list_directory`, `read_file` (images as
  downscaled JPEG, PDFs as documents), `search_files`, `write_file`,
  `edit_file` (refuses if the file changed between its read and write),
  `create_folder`, `move_file`, `delete_file` (to Recently Deleted, only
  ever after an approval card), and the table tools `tables_list`,
  `tables_read`, `tables_edit` over the Mac's table engine.
  Every path goes through **`FileScope`**: relative to the folder, `..`
  normalized lexically, then symlinks resolved through the deepest existing
  ancestor (dangling links refused), so `../`, `a/../../`, absolute paths
  outside, `~`, `file://` URLs, sibling folders sharing a prefix and links
  pointing out are all refused (unit-tested).
- **Chats.** `ChatSession` runs the Mac's group-chat routing (ported from
  `AgentConversation`): any number of the folder's agents, each with its
  own thread (history, cursor, inbox), @mentions, handoffs between agents,
  the hop budget, `[[pass]]`. It saves as the Mac's `ChatRecord` JSON
  through `ChatArchive` in the app's Application Support (test mode: a temp
  folder). The transcript is the quiet chat (`docs/ios-agents.md`): only
  messages, in Messages-style bubbles with avatars, one small status
  indicator per working agent, and each agent's steps, file changes (diff
  and undo) and exact tool inputs in a details sheet behind its avatar.
- **Multi-agent, profiles, attachments, approval cards, background turns,
  chat list**: see **`docs/ios-agents.md`**.
- **Composer seam.** See "Dictation" below.

### What syncs through the folder, and what doesn't

| Mac data | Where the Mac keeps it | On the phone |
| --- | --- | --- |
| Agent profiles: `agent.json`, `instructions.md`, avatar | `<folder>/agent-memories/<name>/` | **Shared, both ways.** Read and written by `AgentProfiles` in the Mac's exact format (same ids, including the MD5-derived id for folders without one), through file coordination. The phone adds one optional `agent.json` key, `model`, which the Mac ignores and keeps. |
| Agent memories: `MEMORY.md` and memory files | same folder | **Shared.** The phone's agents get the same system prompt sections and read/write their memory with the file tools. |
| Avatar given as a URL or outside path | Mac copies it in as `avatar.<ext>` | Only a picture inside the agent's folder shows; the import step is Mac-only. |
| Chats (`ChatRecord` JSON) | `~/Library/Application Support/Catalog/Chats/` | **Not shared**: chats are app state on both sides. The phone writes the same format to its own Application Support, so moving chats into the folder later (e.g. `<folder>/.catalog/chats/`) is a storage change, not a format change. That's a product decision (chats would sync to every device with the folder, and concurrent writes need a merge rule). |
| Claude Code / Codex sessions | the CLIs' own stores | Not usable: the phone runs only the Messages API. Only `claude-api` thread histories are portable. |
| Settings, API key, MCP servers, scripting sandbox | Mac preferences / Keychain | Not shared. |
| "Always allow" permission rules | Mac: `Application Support/Catalog/AgentPermissions/` (PR #80) | Not shared, by design (never in the folder, where an agent could grant itself access). The phone keeps its own in its Application Support, same shape. |

## Tests

`make ios-test` runs, on the simulator:

- **Unit (Swift Testing, `iOS/Tests/`)**: `FileScopeTests` (escapes:
  parent, nested, absolute, home, URLs, prefix siblings, symlinks out,
  dangling links, NUL); `AgentToolTests` (file and table tools inside the
  scope and refusing escapes, the tool loop over recorded SSE streams:
  tool execution, events, history, request body per model, error mapping);
  `CoreTests` (Markdown blocks, task toggling with CRLF, a Mac chat file
  decoding, archive round trip, agent folders, theme values, file kinds,
  coordinated file management, conflicts, iCloud placeholders); `AppTests`
  (viewer registry, fonts present, theme choice, a chat running a tool and
  saving/restoring, composer input); `AgentCoreTests` (permission policy and
  rules, the rule store, tools never deleting unapproved, the Mac's card
  shape, profile round trip against a Mac-format fixture, create/delete,
  the turn lifecycle, file-change diff and undo, prompt merging);
  `AgentChatTests` (handoff routing, everyone/pass, hop budget, user
  interrupts, approval cards: deny with note, always, stop; suspension and
  continue, connection loss in the background, retry, missing key,
  attachments, undo, an agent made on the phone).
- **UI (`iOS/UITests/SmokeTests`)**: swipe and tap between sections, open a
  note, toggle a task, back-swipe from a note, open an image, create a note,
  chat with the fixture agent through the scripted transport; a group chat
  where Lorekeeper hands work to Storyboard and gets it back, an approval
  card allowed once, and a new agent made in the editor.

Not covered by tests: live Claude API calls (no key in CI), real iCloud
Drive download behavior (the simulator folder is local), the document
picker UI, and physical devices.

## Who builds what next

**Viewers** (PDF, video, audio, 3D, spreadsheets, Word/Pages):
`iOS/App/Viewers/FileViewerRegistry.swift` (`FileViewer`, `OpenedFile`,
`FileViewerRegistry.viewers`), `CatalogCore.FileKind` (has `spreadsheet`,
`document`, `model`, …), `CoordinatedFiles`, `FilePresenter`,
`ImageLoading`. `MarkdownViewer` is the pattern for viewers that write.
Built: see `docs/ios-viewers.md` (and its "Not done" list).

**Agents** (multi-agent handoffs, attachments, background, notifications):
`CatalogCore.AgentTransport` / `AgentTurnRequest` / `AgentEvent`,
`ClaudeAPITransport`, `AgentFileTools`, `AgentPrompts`, `AgentProfiles`,
`ChatRecord` (already has `participants`, per-agent `threads`, `author`,
`seq`); in the app `ChatSession` (send, event mapping, record), `ChatStore`,
`AppModel.transport` / `turnContext(for:)`, and `ScriptedTransport` for
tests. Built: see `docs/ios-agents.md`.

**Dictation** (built; see `docs/ios-dictation.md`): `iOS/App/Agents/Composer.swift`. `ComposerInput` is the
draft (`insert`, `replaceDraft` for streaming partials, `submit`);
`ComposerMicControl` is the slot, injected at the root with
`.environment(\.composerMicControl, ComposerMicControl { input in AnyView(MicButton(input: input)) })`.
The slot sits left of the field at its height and may grow it. Add
`INFOPLIST_KEY_NSMicrophoneUsageDescription` (and
`NSSpeechRecognitionUsageDescription` if using Speech) to the app target's
build settings in `project.pbxproj`.

## CatalogCore and the Mac target

The Mac target doesn't depend on CatalogCore yet (seven PRs are editing it).
What was copied:

| CatalogCore file | From the Mac | How |
| --- | --- | --- |
| `Mirrored/MarkdownTables.swift` | `MarkdownTables.swift` | verbatim |
| `Mirrored/MarkdownTableEdits.swift` | `MarkdownTableEdits.swift` | verbatim |
| `Mirrored/TextDiff.swift` | `TextDiff.swift` | verbatim |
| `Mirrored/OrderedJSON.swift` | `Agent/ToolServer/OrderedJSON.swift` | verbatim |
| `Mirrored/ThemeChoice.swift` | `ThemeChoice.swift` | verbatim |
| `Markdown/TaskList.swift` | `TaskList.swift` | syntax half only (no AppKit drawing), plus `toggled` |
| `Chat/ChatArchive.swift` | `Agent/ChatArchive.swift` | format identical; public; optional `model` added; no `standard` path or CLI helpers; `preview(of:)` takes records |
| `Agent/AgentProfiles.swift` | `Agent/AgentRoster.swift` | reading (`load`, `stableID`, `firstSentence`, `existingAvatar`, name lookup), plus optional `model` |
| `Agent/AgentProfileEditing.swift` | `Agent/AgentRoster.swift` (`create`, `update`, `delete`, `memories`, `sanitizedName`, `nameProblem`, `writeJSON`, `replaceAvatar`), `AgentAvatarImage` | same files and formats; coordinated I/O; avatars from image data; `model` |
| `Agent/AgentRouting.swift` | `Agent/AgentThread.swift` (`AgentMentions`, `AgentTurnPrompt`), `AgentConversation.numbered` | verbatim logic, public; `Reason.note` added (as PR #80 adds for follow-ups) |
| `Agent/AgentPermissions.swift` | PR #80 `AgentPermissionRules.swift` (`PermissionRule`, `PermissionAsk`, `PermissionAnswer`) | same names, fields and Codable shape; `PermissionAsk.paths` added; the phone's own small policy; no shell rules |
| app `ChatSession` | `Agent/AgentConversation.swift`, `AgentThread` (routing, seal, finishTurn, record) | same rules; no CLIs, Apple or window context; adds approval cards, suspension, retry |
| `Agent/AgentPrompts.swift` | `Agent/AgentPrompt.swift`, `ClaudeAgent.swift` (`AgentPrompt.system`) | same sections; host text describes the phone (and its approval cards) |
| `Agent/ClaudeMessages.swift` | `Agent/ClaudeAgent.swift` | model parameter, per-model fallback, `MessagesStreaming` seam, no MCP |
| `Agent/AgentTransport.swift` | `Agent/AgentThread.swift` (`ClaudeAPITurn`) | same loop as a transport; no MCP or window tools |
| `Agent/AgentFileTools.swift` | `Agent/AgentTools.swift` | `FileScope`, coordination, ImageIO; no open_file / Wikipedia tools |
| `Agent/AgentTableTools.swift` | `Agent/NoteTableTools.swift` | file-only (no open buffers), path required |
| `Theme/ThemePalette.swift` | `Theme.swift` (`ThemeKind`, `Palette`) | values identical, `RGBA` instead of `NSColor` |
| `Files/FileKind.swift` | `Workspace.swift` (`FileKind`) | by extension/UTType only; adds `spreadsheet`, `text` |
| `Files/CoordinatedFiles.swift` | `Workspace.swift` (`WorkspaceItemKind`) name rules | plus coordinated I/O (new) |

New in CatalogCore: `FileScope`, `CoordinatedFiles`, `MarkdownBlocks`,
`FileChange`, `TurnLifecycle`, `PermissionStore`, `AgentAttachment`.
`ChatRecord` gained optional fields (`pinned`, `title`, `Item.change`,
`Item.permission` as in PR #80, `Thread.suspended`); the Mac's decoder
ignores the ones it doesn't know.

Follow-up, once the in-flight PRs land:

1. Make the mirrored types `public`, add `CatalogCore` to the Mac target's
   dependencies, delete the four Mac copies and `import CatalogCore` where
   they're used. The Makefile's `swiftc` test builds compile file lists
   into one module, so they need the CatalogCore sources added (or a
   CatalogCore module built first) in the same change.
2. Move the Mac onto the shared format types: `ChatRecord` / `JSONValue` /
   `ChatArchive`, `AgentProfiles` (as `AgentRoster`'s loader),
   `ThemePalette` (Mac `Palette` maps `RGBA` → `NSColor`), `TaskList`'s
   syntax, `FileKind` (Mac keeps its content-sniffing `classify` as an
   extension).
3. Put the Mac's API turn on `ClaudeAPITransport` (MCP connector and window
   tools added as options) and the file tools on `AgentFileTools` +
   `FileScope`, which also gives the Mac the symlink-safe scope check.
4. Run `make core-drift` in CI until step 1 removes the copies.

Risks of the duplication meanwhile: a fix to the Mac's table engine or
`TextDiff` that isn't copied (`make core-drift` catches it but is not part
of `make test`, so nothing fails by itself); the adapted files (prompts,
tool definitions, chat format) drifting from the Mac with no check at all;
a Mac PR adding a `ChatRecord` field that the phone would drop when
re-saving a shared chat (harmless while chats aren't shared); two
`FileKind`s that disagree (the Mac sniffs contents, iOS reads extensions).
