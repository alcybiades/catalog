# Video editor: architecture

A minimalist non-linear editor inside Catalog: the basic cutting features of
DaVinci Resolve's Edit page, with playback and scrubbing that feel as fast.
Built on AVFoundation (hardware decode, GPU compositing), with every edit
expressed as a command so the UI, undo, the project file and the assistant all
drive the same engine.

All code lives in `Sources/Catalog/VideoEditor/`. Work lands on the
`video-editor` integration branch through sub-PRs and merges to main once.

## Product shape

- **Viewer tab.** Video files open in a tab and play (they don't today), with
  an **Open in Editor** button. Thumbnails show in the icon browser.
- **Editor window.** A separate window per project:
  - top-left: the **media pool** (imported video, audio and still files);
  - top-right: the **viewer** (program monitor), with full screen;
  - bottom: the **timeline**: several video and audio tracks;
  - a toolbar (tools, snapping, zoom, export) and an **inspector** for the
    selected clip (crop, position, scale, opacity, volume, fades);
  - the assistant panel docks on the right, as in editor windows.
- **Project file.** `.cve` (Catalog Video Edit): a small JSON document that
  references media by path. Opening one opens the editor.
- **Export.** `.mp4` or `.mov` (H.264, HEVC, ProRes for mov), at project or
  chosen resolution, with progress and cancel.

## Layers

```
 Views (AppKit)        EditorWindowController · MediaPoolView · ViewerView · TimelineView · InspectorView
        │  read state, send commands
 EditorSession         project · selection · playhead · zoom · undo — the one mutable hub (@MainActor @Observable)
        │  EditCommand → Project (pure reducer)
 Model                 Project · Track · Clip · Transition · MediaRef · Time  (value types, Codable = the .cve file)
        │  Project → AVFoundation objects (pure, cached)
 Engine                MediaLibrary · CompositionBuilder · PlaybackEngine · ScrubAudioEngine · Exporter
```

Rules that keep it fast and testable:

1. **The model is a value type.** `Project` is a struct tree; undo is a stack
   of projects; saving is encoding it; the assistant's edits and the user's
   are the same `EditCommand`s through the same reducer.
2. **The reducer is pure**: `func apply(_ command: EditCommand, to project: Project) throws -> Project`.
   It validates (no overlaps on a track, ranges inside media, transitions
   have handles) and throws `EditError` with a message an agent can act on.
3. **The engine is a function of the project.** `CompositionBuilder.build(project, library)`
   returns the composition, video composition and audio mix. No view mutates
   AVFoundation objects.
4. **Nothing blocks the main thread**: asset loading, thumbnails, waveforms,
   proxies and export run off it; the timeline draws from caches and fills in.

## Time

- A project has a frame rate `fps = num/den` (24, 25, 30, 60, 24000/1001,
  30000/1001, 60000/1001). **Timeline positions and durations are integer
  frames** at that rate. Exact, and easy for people and agents to reason about.
- Source positions are rational seconds (`value/timescale`, a `CMTime`),
  because media has its own time base.
- `Time.swift` converts both ways; frame → `CMTime(value: frame * den, timescale: num)`.

## Model (`Model/`)

```swift
struct Project: Codable, Equatable {
    var version = 1
    var settings: Settings            // width, height, fps, audio sample rate (48000)
    var media: [MediaRef]             // the pool
    var videoTracks: [Track]          // index 0 = V1, the bottom layer
    var audioTracks: [Track]          // index 0 = A1
}
struct MediaRef  { id; path (relative to the project file when under its folder, else absolute);
                   kind: video|audio|image; duration (seconds); size; fps; hasVideo; hasAudio }
struct Track     { id; name; clips: [Clip] (sorted, never overlapping); transitions: [Transition];
                   muted; hidden (video); locked }
struct Clip      { id; mediaID; start (frames); duration (frames); sourceIn (rational seconds);
                   linkID? (a video clip and the audio that came with it move and trim together);
                   enabled; volume (dB, audio); fadeIn, fadeOut (frames);
                   opacity (0–1); crop (left, top, right, bottom as 0–1 fractions of the source);
                   position (x, y as fractions of the frame), scale (1 = fit), rotation (degrees) }
struct Transition{ id; kind: crossDissolve | dipToBlack; duration (frames);
                   leftClip, rightClip (ids of adjacent clips on this track; centred on their cut) }
```

- Clip fades (`fadeIn`/`fadeOut`) fade video to/from transparent (black over
  an empty background) and ramp audio. A cross dissolve between two adjacent
  clips blends them and crossfades their audio; it needs **handles** (unused
  source beyond each side of the cut) and its duration clamps to what exists.
- Speed changes, keyframes, titles and effects are out of v1. Leave no stubs
  for them beyond `version`.
- Stills are `MediaRef.kind == .image`: clips of any duration.

## Commands (`Model/EditCommand.swift`)

One enum, `Codable`, used by gestures, menus, undo names, the assistant's
tools and tests. Positions in frames; ids are UUID strings.

```
importMedia(media: [MediaRef])        removeMedia(ids)           relinkMedia(media: MediaRef)
addTrack(kind, at?)                   removeTrack(id)            setTrack(id, properties: {name?, muted?, hidden?, locked?})
insertClip(mediaID, track, at, sourceIn?, duration?, mode: overwrite|insert = overwrite,
           withLinkedAudio = true, audioTrack?)
moveClips(ids, deltaFrames, toTrack?, mode = overwrite)
trimClip(id, edge: head|tail, toFrame, ripple = false)
splitClips(atFrame, ids? (default: every clip under the frame on an unlocked track))
deleteClips(ids, ripple = false)
duplicateClips(ids, at?)              pasteClips(clips: [CopiedClip], at, videoTrack?, audioTrack?)
setClip(id, properties: {enabled?, volume?, fadeIn?, fadeOut?, opacity?, crop?, position?, scale?, rotation?})
link(ids) / unlink(ids)
addTransition(track, leftClip, rightClip, kind = crossDissolve, duration, withLinkedAudio = true)
setTransition(id, kind?, duration?)   removeTransition(id)
setSettings(width?, height?, fps?)
batch(commands: [EditCommand])        one undo step, all-or-nothing
```

As JSON each command is one flat object named by `"op"`, with the labels
above as keys (`properties` are flattened into it); optional keys may be
left out:

```json
{"op": "insertClip", "mediaID": "…", "track": "…", "at": 120, "mode": "insert"}
{"op": "setClip", "id": "…", "opacity": 0.5, "crop": {"left": 0.1}}
{"op": "batch", "commands": [{"op": "splitClips", "atFrame": 90}]}
```

`sourceIn` is `{"value": 1001, "timescale": 30000}` or a number of seconds;
`fps` is `30` or `"30000/1001"` (`29.97` is accepted). The reducer is pure,
so `importMedia` takes probed `MediaRef`s (`MediaLibrary.probe`), not paths;
`EditorSession.importMedia(urls)` and the assistant's `editor_media` probe
first. `project.applying(command)` returns an `EditResult`: the new project
and a `ProjectDiff` (ids created, changed and removed). Errors are
`EditError(message)`, worded for an agent: what was wrong and what's valid.

Semantics follow Resolve:
- **overwrite** replaces what the moved or inserted clip covers (trimming or
  splitting what it lands on; the right part of a split clip gets a new id,
  keeps the fade out and the transition after it, and stays linked to the
  right parts of its linked clips).
- **insert** and every **ripple** (ripple trim, ripple delete) move later
  clips on the edited tracks *and on every unlocked track holding a clip
  linked to one that moves*, so links never drift. A ripple that shortens
  closes only as far as every such track has room. Locked tracks never ripple.
- **linked** clips move, trim, split and delete together unless unlinked; a
  trim moves every linked clip by the same, most constrained, amount.
- **trims** clamp to the media's extent, to at least one frame and (unless
  rippling) to the neighbours. A rippled head trim keeps the clip's start
  and shifts what follows.
- **locked** tracks reject every edit (except `setTrack`); a default split
  skips them.
- **transitions** are centred on their cut (`duration / 2` frames before
  it). A cross dissolve needs a handle on both sides and clamps to them; a
  dip to black needs none. After every command, transitions whose cut is
  gone are removed and those whose handles shrank are shortened. Splitting
  inside a transition is refused. A video dissolve also crossfades the
  clips' linked audio when that's adjacent (`withLinkedAudio`).
- **setSettings(fps:)** keeps every clip at the same time in seconds.
- Snapping is a view concern (the view computes the snapped frame, the
  command carries it).

Helpers on `Project` (`Model/ProjectQueries.swift`): `clip(id)`,
`track(id)`, `media(id)`, `transition(id)`, `address(ofClip:)`,
`clips(at: frame)`, `duration`, `cutPoints()`, `linkedClips(of:)`,
`handles(of: clip)`, `cutHandles(left:right:)` and, on `Track`,
`clipIndex(at:)`, `freeRanges(in:)`, `isFree(_:)`.

## Project file (`.cve`)

- UTF-8 JSON of `Project`, pretty-printed with sorted keys and stable array
  order so it diffs and merges well, and so an agent can read it.
- Media paths are relative to the file when the media is under its folder.
- Unknown keys are preserved on rewrite where practical; a newer `version`
  opens read-only with a notice. Validation errors name the JSON path.
- Missing media opens "offline" (striped clips, a Relink command).
- The editor **watches the file**: an outside change (an agent or another
  machine writing it) is validated, diffed against the open project, and
  applied as one undo step ("Assistant Edit"), like notes do. An invalid
  one sets `EditorSession.notice` and is ignored.
- Fields at their default value may be omitted and are omitted on save.
- Autosave (debounced) once the project has a file. Untitled projects that
  have been edited keep a recovery copy (`VideoRecoveryStore`, Application
  Support/VideoRecovery) until saved or discarded; Quit never prompts, and
  the next launch reopens them, as notes' drafts do.
- `ProjectFile.read/decode/encode/write`; problems are
  `ProjectFile.Problem(path, message)`. `ProjectDiff(from:to:)` lists the
  media, tracks, clips and transitions added, removed and changed.

## Engine (`Engine/`)

**MediaLibrary**: loads and caches `AVURLAsset`s and their tracks (async),
plus per-media caches in `Caches/…/Media/<content key>/`:
- **thumbnails**: frames at fixed intervals, small JPEGs, for the pool and the
  timeline filmstrip;
- **peaks**: a min/max pyramid of the audio, for waveforms at any zoom;
- **scrub audio**: decoded PCM (project sample rate, stereo, 16-bit),
  memory-mapped, for instant random access.
Still images become assets through a tiny generated movie (cached).

As built (`actor MediaLibrary`, `MediaLibrary.shared`): `static probe(url) →
MediaRef`, `load(media) → LoadedMedia` (tracks loaded for synchronous use),
`thumbnail(media, at: seconds, height:) → CGImage` (stored at 96/192/384 px,
every 0.5 s or duration/1000), `peaks(media, range:, buckets:) → [Peak]`,
`scrubAudio(media) → ScrubAudio` (mapped stereo Int16), and
`prepare(media) → AsyncThrowingStream<Double>` to fill every cache in the
background. Caches live in `Caches/com.grant.catalog/Media-v1/<key>/`
(per-run temp folder in test mode), keyed by device, inode, size and
modification time. A request shared by several tasks generates once and is
cancelled when all of them are.

**CompositionBuilder**: `CompositionBuilder.build(project, media: [id: LoadedMedia], renderSize?) → BuiltComposition`,
holding immutable copies (`AVComposition`, `AVVideoComposition?`,
`AVAudioMix`), `segments[clipID]` (composition track, time ranges, source
start), `offlineClipIDs`, and `playerItem()`. Video compositions use the
macOS 26 `Configuration` API.
- Each timeline track maps to **two** composition tracks (A/B) so adjacent
  clips can overlap for a cross dissolve; clips alternate only where needed.
- Video: one instruction per span where the set of visible clips is constant;
  layer instructions, top track first, carry transform (fit to frame, then
  crop/position/scale/rotation), crop rectangle and opacity ramps (fades,
  dissolves). Hidden tracks and disabled clips are left out.
- Audio: one input parameter set per composition audio track with volume and
  ramps (fades, crossfades). Muted tracks, like hidden ones and disabled
  clips, are left out of the composition.
- A dissolve fades the outgoing clip out over the incoming one (which stays
  opaque), so it is exact over lower tracks too; audio crossfades are
  equal-gain. Dip to black fades out before the cut and in after it.
- The built-in compositor does all of this on the GPU; no custom compositor.
- Pure and deterministic. Building must stay fast (target: 300 clips < 30 ms).

**PlaybackEngine**: an `AVPlayer` whose item is rebuilt after each edit.
- **No flash on edit**: frames reach the screen through `AVPlayerItemVideoOutput`
  into our own display layer, which holds the last frame until the new item
  delivers one. Item swaps keep the playhead and the play state.
- **Scrubbing**: chase seeking: at most one seek in flight, always to the
  newest target; exact (zero tolerance) when the pointer is slow or stopped,
  small tolerance while it moves fast.
- **Shuttle**: J/K/L with 1×, 2×, 4×, 8× forward and reverse, Space, frame
  step, loop/in-out later.
- The playhead reads the player clock on the display link, so it moves at the
  display's refresh rate.

As built (`Playback/`, window PR):
- `PlaybackEngine` (the session's `EditorTransport`) keeps **two players, A
  and B**. An edit is coalesced (one rebuild per run-loop turn, none while
  a swap is in flight; the newest wins) and then either **updated in place**
  (when only clip properties carried by the video composition or audio mix
  changed: opacity, crop, transform, volume, fades, render size; the item's
  `videoComposition`/`audioMix` are replaced and the paused frame redraws)
  or **swapped**: paused, the idle player loads the new item and seeks as it
  loads, and takes over the moment its output has the frame; playing, it
  prerolls a moment ahead (the lead adapts to how long prerolling took)
  and both players switch at one host time with `setRate(_:time:atHostTime:)`.
- `FrameRenderer` runs on its own thread with a `CADisplayLink`: it pulls
  `AVPlayerItemVideoOutput` frames and sets the display layer's contents to
  their IOSurface (zero copy), holding the last frame; while a seek or swap
  waits it polls every 2 ms. A fallback timer covers windows whose display
  link idles (test windows behind others).
- `FrameChaser`: the chase only moves on once the landed seek's **frame is
  on screen** (a seek reports back before its frame is decoded, and seeking
  again then throws the decode away). Tolerance: zero below 1.5× real
  time, else a twentieth of a second's travel (2 frames to 0.5 s); exact
  again 100 ms after the pointer rests.
- Past `composition.duration` up to `project.duration` the picture is black
  and a host-time clock runs on to the project's end, then stops (or loops).
  Reverse and 4×/8× use the player's rate when the item allows
  (`canPlayReverse`, `canPlayFastForward`, `canPlayFastReverse`), muted,
  with scrub audio; otherwise host-time stepping through chase seeks.
- While playing or scrubbing a `ProcessInfo` activity keeps App Nap off.

**ScrubAudioEngine**: audio while scrubbing and in reverse shuttle, as Resolve
does. `AVAudioEngine` with a player node: each time the scrub position
changes, mix a short grain (≈ 40–80 ms, windowed) of every audible clip at
that time from the scrub-audio caches, with clip volume and track mutes, and
schedule it. Forward playback at 1×–2× uses `AVPlayer`'s own audio.
As built: an `AVAudioSourceNode` (the newest grain is picked up by the very
next render; a 256-frame I/O buffer), 48 ms grains starting a quarter
grain (12 ms) apart with Hann windows scaled by ½ (four overlap to unity),
each reading the media at the scrub's speed and direction (0.5×–4×, so
fast is higher and backwards reversed, like tape); between pointer events
the position carries on at that speed for 50 ms, then the sound stops.
`ScrubMix` is the pure mixer (volume, fades, crossfades, mutes, disabled
clips, as `CompositionBuilder`); grains are mixed on a high-priority queue
into preallocated slots that the render callback sums under an unfair lock.

**Exporter**: `AVAssetExportSession` (or reader/writer where a preset can't
express the settings) with the same composition, video composition and audio
mix as playback, so the export matches the viewer. Presets: H.264 / HEVC in
mp4 or mov, ProRes 422 in mov; resolution project or 2160/1080/720; progress,
cancel, atomic write. As built: `Exporter.export(built, preset: ExportPreset,
to: url) → AsyncThrowingStream<Double>`; another resolution rebuilds the
composition at that render size (`built.resized(to:)`).

**EditorSession** (`Session/`, `@MainActor @Observable`): `project`,
`fileURL`, `apply(command, actionName:) throws → EditResult`, `undo()`,
`redo()`, `selection` (clips, transitions), `playhead`, `snapping`, `tool`,
`targetVideoTrack`/`targetAudioTrack`, `composition` (cached
`BuiltComposition`), `changes() → AsyncStream<ProjectChange>` and
`lastChange`, `importMedia(urls)`, `save()`/`save(to:)` with autosave,
`EditorSession.open(url)` and `.untitled(with: mediaURL)`, and
`copySelection`/`cutSelection`/`paste` on a private pasteboard type.
`beginUndoGroup(name)`/`endUndoGroup()` collapse the applies between them
into one undo step (`isGroupingUndo` while open): a gesture's edits apply
live (the viewer's move/scale/crop drags, an inspector field or slider
scrubbed at pointer rate, an import followed by an insert) but undo in one
go; a group begun inside another joins it, and one that changes nothing
leaves no step. `revert(to:)` is Revert to Saved, one undoable step.

**Proxies** (performance phase, only if measurements need it): background
all-intra, lower-resolution copies of long-GOP sources, used for scrubbing and
swapped for originals at rest and on export.

## Views

- **TimelineView** (custom AppKit, layer-backed; not SwiftUI): a ruler, track
  headers, clip layers with filmstrip thumbnails and waveforms drawn from the
  caches, the playhead, a zoom range from the whole project down to single
  frames. Only visible clips have layers.
  - Trackpad: **two-finger pan scrolls** the timeline (horizontal) and the
    tracks (vertical); pinch or ⌘-scroll zooms around the pointer;
    Option-scroll zooms as in Resolve.
  - **Dragging in the ruler or the playhead scrubs**, with video and audio.
  - Tools: Selection (A) and Blade (B). Drag clips (between tracks too), trim
    edges, marquee-select, ⌘-click multi-select, Option-drag duplicate.
  - Keys: Space, J/K/L, ←/→ frame, ↑/↓ previous/next cut, ⌘B split at
    playhead, ⌫ delete, ⇧⌫ ripple delete, ⌘C/⌘X/⌘V, ⌘D duplicate, ⌘Z/⇧⌘Z,
    N snapping, ⌘T default transition, ⌘+/⌘−/⇧Z zoom, ⌘L link.
  - Snapping to the playhead, clip edges and markers of other tracks.
  - Transitions show as a band over the cut; drag its edges to change length.
  - As built (`Views/TimelineView.swift`, `Views/Timeline/`): pure logic in
    `TimelineGeometry` (time ↔ x, zoom limits, ruler ticks, track layout,
    culling, filmstrip and waveform tiling) and `TimelineEditing` (snapping,
    hit zones, gesture → command with the reducer's clamping), tested in
    `Support/VideoTests/TimelineTests.swift`. Rendering is coalesced: input
    and observation mark parts dirty and one pass before the run loop sleeps
    lays out the visible clips (recycled `TimelineClipLayer`s, sublayers made
    on first use; narrow clips are plain coloured layers). Clip layers sit in
    anchor coordinates, so scrolling only moves their containers' bounds;
    the ruler is shape and label layers, the headers one pre-drawn view that
    scrolls. Thumbnails and waveform tiles (per media, per power-of-two zoom
    level, 256 pt of source time each, shared by clips and reused across
    trims; a coarser cached tile stands in while a finer one renders) load
    off the main thread through `TimelineMediaCache`.
  - Gestures as built: ⌘⇧-drag inserts (overwrite is the default);
    Option-drag duplicates; Option on a trim edge ripples; Control held
    during a drag suspends snapping; ⌘ while dropping inserts; dropping above
    the video tracks or below the audio ones makes a track. Snapping is to
    the playhead (preferred), clip edges on every track and the project
    start; there are no markers yet. Playback pages the view when the
    playhead nears its edge. Changes from elsewhere (undo, the assistant,
    the file, `--timeline-apply`) animate for 0.22 s; the view's own
    gestures don't, nor do a gesture's edits from elsewhere
    (`ProjectChange.gesture`: an inspector slider or viewer drag inside an
    undo group). A ripple trim previews the reducer's result live, so
    later clips (and those on linked tracks) slide as the edge moves. Clip
    names keep clear of the fade handles.
- **ViewerView**: the program monitor with transport, timecode, zoom-to-fit,
  full screen; on-screen crop and transform handles for the selected clip.
- **MediaPoolView**: grid of imported media with thumbnails and durations;
  import by button, drag from Finder, or drag from Catalog's sidebar; hover
  scrub; drag to the timeline; double-click opens it in the viewer as a source.
  As built: Fit/50/100/200 % (pixels for pixels), timecode entry
  (`HH:MM:SS:FF`, shorter forms, bare digits in pairs, `+N`/`-N`), loop, and
  full screen as a borderless window the view (and its picture layer) moves
  into, transport on hover. The handles act on the selected clip on the
  highest visible track under the playhead: drag to move (snapping to
  centre), corners to scale; the crop toggle shows the whole source dashed
  and edge handles that crop. Each drag is one undo step.
- **MediaPoolView** as built: thumbnails at a quarter of the media (at most
  1 s), skimming, duration badges, offline stripes, cache progress lines;
  the sidebar and icon browser now drag their files out as file URLs.
  Drags out carry `EditorPasteboard.media` (JSON array of ids, on the first
  item; `EditorPasteboard.mediaIDs(from:)`) plus each file URL.
- **Window** (`Window/`): `VideoEditorWindowController` (splits remembered
  as fractions in `AppState.defaults`, inspector collapsible), the toolbar
  strip, `ExportSheetController`, `VideoEditorWindows` (one window per
  project, `VideoEditorLauncher`, session restore), `EditorAssistantContext`
  (`AgentContext.Kind.videoProject`) and `EditorScripting` (test mode).
  The timeline fills the lower area under the toolbar strip; the inspector
  is the collapsible column right of the viewer (one scrolling column at
  that width).
- **Commands and keys, as integrated.** The timeline's responder actions
  are the only implementation of the clip commands: `cut:`, `copy:`,
  `paste:`, `delete:`, `rippleDelete:`, `duplicate:`, `selectAll:`,
  `splitAtPlayhead:`, `addTransition:`, `toggleLink:`, `toggleClipEnabled:`,
  `toggleSnapping:`, `selectTool:` (tag 0/1), `zoomTimelineIn:/Out:/ToFit:`
  (`TimelineView.commandActions`). When the viewer, pool or assistant has
  focus, `VideoEditorWindow.supplementalTarget` hands them to the timeline,
  so the Timeline and Edit menus, toolbar, context menus and keys act the
  same anywhere. Tool and snapping live on the session (one source for the
  toolbar, menus, keys and timeline); the toolbar's zoom buttons follow the
  timeline's limits (`onZoomChange`). Keys are `EditorKeys`: the
  transport's (`TransportKeys`: Space, J/K/L, ←/→, ⇧←/⇧→, ↑/↓ cuts,
  Home/End, F) plus ⌫ delete, ⇧⌫ ripple delete, A/B tools, N snapping, D
  enable/disable, ⇧Z fit, Esc deselect (timeline), for whichever of the
  timeline, viewer or window has focus; the pool keeps ⌫ for removing
  media. ⌘B split, ⌘T transition, ⌘L link/unlink, ⌘D duplicate, ⌘=/⌘−
  zoom, ⇧⌘E export, ⌥⌘I inspector are matched before the menus
  (`EditorKeys.shortcuts`); ⌘Z/⇧⌘Z, ⌘X/C/V, ⌘A come from the Edit menu. A
  text field being edited (inspector, assistant) takes its keys first.
- **InspectorView**: numeric and slider editing of the selected clip.
  As built: project settings (resolution, frame rate with a confirmation
  when clips would be re-timed) with nothing selected; position, zoom,
  rotation, crop, opacity, fades, volume (dB) and enabled for clips (shared
  values across several, "—" where they differ, each with a reset); kind
  and length for a transition. Fields drag to scrub (Shift fine, Option
  coarse) or take typed values; a drag or slider is one undo step (an undo
  group), applied at pointer rate through the engine's in-place update.
  Sections flow into columns when the view is wide and short, else stack
  in one column that scrolls under the title.
- Styled with `WikiTheme` like the rest of the app, in every theme.

## Assistant (agents drive the editor)

- The editor window hosts the same assistant panel; its context block names
  the project file, the playhead, the selection and a compact summary of the
  timeline (`EditorAssistantContext`).
- Because the project is a JSON file, an agent without the tools (another
  machine, a different CLI) can still edit the file; the watcher applies it
  as one "Assistant Edit" step.

### Assistant tools (as built, `VideoEditor/Agent/`)

Catalog runs one **MCP server per app** in-process (`EditorAgentHub`,
`LoopbackHTTPServer`, `MCPRPC`), started the first time an editor run needs
it. Streamable-HTTP transport: JSON-RPC 2.0 over POST, answered with plain
`application/json` (no SSE stream; GET is 405, DELETE 200, notifications
202); `initialize`, `ping`, `tools/list`, `tools/call` (and empty
`resources/list`, `prompts/list`). Network.framework only.

- **Security.** Bound to `127.0.0.1` on an ephemeral port (`acceptLocalOnly`,
  non-loopback peers dropped); a 32-byte bearer token made per app launch is
  required on every request (constant-time compare); `Host` must be
  `127.0.0.1:<port>` or `localhost:<port>` and any `Origin` must be that same
  loopback origin (DNS-rebinding and cross-origin pages get 403 before the
  token is looked at); headers ≤ 32 KB, bodies ≤ 16 MB, ≤ 64 connections.
  The token reaches the CLIs through the environment (`MCPLaunch`'s
  `${VAR}` / `env_http_headers`), never their arguments.
- **Routing.** Each editor window registers its session
  (`EditorAgentHub.register`, from `VideoEditorWindowController`); runs from
  it get `http://127.0.0.1:<port>/mcp/<window id>`. Tool calls hop to the
  main actor and act on that live `EditorSession`, so edits animate in the
  timeline and undo like the user's own. A closed window's id is 404.
- **Injection.** The window's `AgentContext.windowTools` (`AgentWindowTools`)
  carries the tools; only editor windows set it, so runs from notes,
  articles or other windows never get them. `DefaultAgentTurnRunner` adds the
  server to the user's MCP servers for **Claude Code** (`--mcp-config` entry
  `catalog-editor`, `mcp__catalog-editor` in `--allowedTools`) and **Codex**
  (`-c mcp_servers.catalog-editor.url=…`, `env_http_headers`,
  `default_tools_approval_mode`, the mechanism the user's servers already
  use). The **Claude API** loop calls the same tools in-process (same
  definitions). **Apple Intelligence** has no tools; its prompt says they are
  unavailable. The system prompt (also workspace agents' profiles in the
  editor panel) gets `EditorAgentHub.instructions(for:)`: use `editor_get`
  before editing, `editor_apply` rather than editing the `.cve` by hand,
  `editor_view` to check. Transcript rows show only the frames the tools
  return, not paths inside their JSON.

Tools (all positions are frames at the project fps; any frame argument also
takes timecode `HH:MM:SS:FF`; results are compact JSON with keys in a fixed
order):

- `editor_get {detail?: overview|clips|full, tracks?, from?, to?, clips?, media?, limit?}`
  → project (file, size, fps, duration in frames and timecode), playhead,
  selection, undo names, the pool (id, path relative to the project folder,
  kind, duration in seconds and frames, fps, size, sound, uses, offline) and
  each track's clips (id, track, media, start/end/duration, timecode,
  sourceIn/out seconds, **handles** head/tail in frames, link, fades,
  opacity, crop, transform; `full` adds the exact rational sourceIn and the
  linked clip ids) and transitions (kind, duration, clips, cut, frame range).
  At most 150 clips by default, with a note saying how to narrow.
- `editor_apply {commands, actionName?, dryRun?, undo?}` → applies the list
  in order **atomically as one undo step** named `actionName` (default
  "Assistant Edit"): every command is first run on a copy, so a failure
  applies nothing and says "command N (op) failed: <EditError>"; the result
  is committed with `EditorSession.revert(to:actionName:)`. A command may
  carry `"as": "name"`; later commands use `"$name"` (the clip on the target
  track for `insertClip`, the transition, the track…) and `"$name.audio"`,
  `.video`, `.transition`, `.track`, `.media`. Returns the labels, created /
  changed / removed ids by kind, the affected clips and transitions as they
  now are, the duration, and notes (a dissolve shortened to its handles).
  `undo: true` undoes the tools' last change only if it is still the latest.
- `editor_media {action: list|probe|import, paths?}` → pool items; probe
  reads files without adding them; import adds them as one "Import Media"
  step. Paths are relative to the project's folder (else the workspace) or
  absolute. Each result has its id, status (imported, alreadyInPool, probed,
  error), duration, frames, fps, size, audio channels and sample rate.
- `editor_view {frame? | from, to, count (2–16), width?}` → a JPEG of the
  composed frame (default: the playhead; 640 px wide), or a labelled contact
  sheet, rendered with `AVAssetImageGenerator` at zero tolerance from the
  session's composition, plus which clips (frame in clip, source time,
  fades) and transitions (progress) are visible there. Past the end: black.
- `editor_playback {action: state|seek|play|pause|select|reveal, …}` → the
  playhead, play state and selection. `reveal` sends
  `revealTimelineRange:` (an `NSDictionary` of `from`/`to`) to the timeline
  if it responds, else `zoomTimelineToFit:` for the whole project, else moves
  the playhead to the range's start and says so; the tools never depend on
  the timeline's type. `TimelineView` implements it (`TimelineZoom.reveal`:
  the range plus a twentieth each side, at least two frames, within the
  zoom limits). Tool edits arrive on `session.changes()` like any outside
  change, so they animate into the timeline.
- `editor_export {action: start|status|cancel, path, codec?, container?, resolution?, overwrite?, exportID?, wait?}`
  → background `Exporter` jobs with progress; refuses to overwrite without
  `overwrite`, and never writes over the project or its media.

`EditCommandSchema` is the one table of every op's keys, types and
LLM-facing descriptions: `editor_apply`'s input schema (`anyOf`, one branch
per op) is generated from it and its decoding errors name keys and expected
types; the video tests check it against `EditCommand`'s decoder (every key
decodes and round-trips through the encoder, required keys are exactly the
ones the decoder requires, no key is missing from the table).

Testing: `Support/VideoTests/AgentToolTests.swift` (schema, JSON-RPC, the
server's checks over raw sockets, each tool on a headless session with
fixtures, which runs get the tools); `make test-editor-mcp` builds the app,
launches it in test mode with `--editor-mcp-info` on generated 1080p
fixtures and drives it with curl (import, an insert/split/move/dissolve/
crop/fade batch, frames read back by their burned-in numbers and colours,
one undo reverting the batch, the autosaved file).

## Performance budgets (measured by `make benchmark-video` on fixtures)

| | Budget |
|---|---|
| Playback, 1080p30 H.264, two video layers + dissolve | no dropped frames |
| Scrub, 1080p H.264: pointer move → frame on screen | p50 < 25 ms, p95 < 60 ms |
| Edit → viewer shows the new frame | < 50 ms |
| Composition build, 300 clips | < 30 ms |
| Timeline scroll/zoom | display refresh rate, no main-thread work > 8 ms |
| Scrub audio latency | < 30 ms |

Measured by `make benchmark-editor` (the test-mode app on a generated
project: 1080p30 H.264 ×2 with 1 s GOPs, a 30-frame dissolve and a second
layer over it, then 4K30 HEVC with 2 s GOPs; M3 Max, the window behind
others on a 60 Hz display, latencies to the vsync that shows the frame):

| | Budget | Measured |
|---|---|---|
| Playback, two 1080p layers + dissolve | none dropped | 0 of 594 dropped (4K HEVC: 0 of 294) |
| Scrub 1080p H.264, pointer → frame | p50 < 25, p95 < 60 ms | p50 9.6, p95 17.4 ms (4K HEVC long GOP: p50 11.5, p95 43 ms) |
| Edit → frame, in place (opacity, crop…) | < 50 ms | p50 23, max 26 ms |
| Edit → frame, new item (move a clip), paused | < 50 ms | p50 46 ms, max 103 ms (the first edit after opening) |
| Edit while playing | no hitch | 0 dropped; the new frame shows ~130 ms later, at the prerolled switch |
| Scrub audio, position → sound | < 30 ms | p50 17, p95 22 ms (incl. output latency) |
| Main thread > 8 ms | none | none while playing; one 31 ms stall while scrubbing, when the scrub first enters the 4K HEVC clip (the player sets up its decoder inside `seek`) |

Long-GOP 4K scrubbing met the 1080p budget on this machine, so the proxy
path below wasn't needed yet; fixture content is simple (solid colour), so
real camera footage will decode slower, and proxies remain the next step
if it misses.

## Testing

- **Fixtures are generated**, never committed: `FixtureMedia` writes short
  movies with a **burned-in frame number** and colour per clip, plus a tone or
  click track, in several frame rates and codecs.
- Reducer tests for every command and its edge cases (overwrite splitting a
  clip, ripple, links, locks, handle clamping, batch atomicity).
- **Frame-accuracy tests**: build a project, render frames through the same
  video composition, read the burned-in numbers and colours back, and check
  cuts, layers, crops, fades and dissolves land on the exact frames. Audio
  mix tests check levels at fade and crossfade points.
- Export tests: duration, frame count, codec, and spot-checked frames.
- File tests: round trip, relative paths, unknown keys, bad files.
- As built: `Support/VideoTests/` is its own executable in `make test`.
  Fixtures carry a row of 16 blocks across the top sixth (white marker,
  14-bit frame number, black marker) that `FixtureMedia.frameNumber(in:)`
  reads back, the digits for people, and a plain corner for colour. Tests
  compare colours against each movie's own decoded frame, since encoding
  shifts saturated colours.
- `make benchmark-video` (M-series, release build): composition build
  0.7 ms for 50 clips, 4 ms for 300, 15 ms for 1000 (each with linked
  audio, dissolves on most cuts); scrub audio + peaks ≈165× real time;
  thumbnails ≈80/s.
- UI checks in `--test-mode` instances with scripting flags, per AGENTS.md.

## Build order

1. (parallel) **Viewer playback** for video files; **the core**: model,
   commands, file format, media library, composition builder, exporter,
   fixtures and tests, and a headless `EditorSession`.
2. (parallel) **Editor window**: playback engine, scrub audio, viewer, media
   pool, documents, export UI; **timeline and inspector**.
3. **Assistant tools** (MCP server, context, end-to-end agent run);
   **performance pass** against the budgets; documentation.
