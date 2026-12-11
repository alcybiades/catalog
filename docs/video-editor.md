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
importMedia(paths)                    removeMedia(ids)
addTrack(kind, at?)                   removeTrack(id)            setTrack(id, name?/muted?/hidden?/locked?)
insertClip(mediaID, track, at, sourceIn?, duration?, mode: overwrite|insert, withLinkedAudio: Bool)
moveClips(ids, deltaFrames, toTrack?, mode: overwrite|insert)
trimClip(id, edge: head|tail, toFrame, ripple: Bool)
splitClips(atFrame, ids? (default: every unlocked clip under the frame))
deleteClips(ids, ripple: Bool)
duplicateClips(ids, at?)              pasteClips(clips, at, track)   (copy is a view concern: it serialises clips)
setClip(id, enabled?/volume?/fadeIn?/fadeOut?/opacity?/crop?/position?/scale?/rotation?)
link(ids) / unlink(ids)
addTransition(track, leftClip, rightClip, kind, duration)   setTransition(id, kind?/duration?)   removeTransition(id)
setSettings(width?/height?/fps?)
batch([EditCommand])                  one undo step, all-or-nothing
```

Semantics follow Resolve: **overwrite** replaces what the moved or inserted
clip covers (trimming or splitting what it lands on); **insert** ripples later
clips on that track right; linked clips move, trim, split and delete together
unless unlinked; locked tracks reject edits; snapping is a view concern (the
view computes the snapped frame, the command carries it).

## Project file (`.cve`)

- UTF-8 JSON of `Project`, pretty-printed with sorted keys and stable array
  order so it diffs and merges well, and so an agent can read it.
- Media paths are relative to the file when the media is under its folder.
- Unknown keys are preserved on rewrite where practical; a newer `version`
  opens read-only with a notice. Validation errors name the JSON path.
- Missing media opens "offline" (striped clips, a Relink command).
- The editor **watches the file**: an outside change (an agent or another
  machine writing it) is validated, diffed against the open project, and
  applied as one undo step ("Assistant Edit"), like notes do.
- Autosave (debounced) once the project has a file; untitled projects keep a
  recovery copy like untitled notes.

## Engine (`Engine/`)

**MediaLibrary**: loads and caches `AVURLAsset`s and their tracks (async),
plus per-media caches in `Caches/…/Media/<content key>/`:
- **thumbnails**: frames at fixed intervals, small JPEGs, for the pool and the
  timeline filmstrip;
- **peaks**: a min/max pyramid of the audio, for waveforms at any zoom;
- **scrub audio**: decoded PCM (project sample rate, stereo, 16-bit),
  memory-mapped, for instant random access.
Still images become assets through a tiny generated movie (cached).

**CompositionBuilder**: `Project → AVMutableComposition + AVMutableVideoComposition + AVMutableAudioMix`.
- Each timeline track maps to **two** composition tracks (A/B) so adjacent
  clips can overlap for a cross dissolve; clips alternate only where needed.
- Video: one instruction per span where the set of visible clips is constant;
  layer instructions, top track first, carry transform (fit to frame, then
  crop/position/scale/rotation), crop rectangle and opacity ramps (fades,
  dissolves). Hidden tracks and disabled clips are left out.
- Audio: one input parameter set per composition audio track with volume and
  ramps (fades, crossfades, mutes).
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

**ScrubAudioEngine**: audio while scrubbing and in reverse shuttle, as Resolve
does. `AVAudioEngine` with a player node: each time the scrub position
changes, mix a short grain (≈ 40–80 ms, windowed) of every audible clip at
that time from the scrub-audio caches, with clip volume and track mutes, and
schedule it. Forward playback at 1×–2× uses `AVPlayer`'s own audio.

**Exporter**: `AVAssetExportSession` (or reader/writer where a preset can't
express the settings) with the same composition, video composition and audio
mix as playback, so the export matches the viewer. Presets: H.264 / HEVC in
mp4 or mov, ProRes 422 in mov; resolution project or 2160/1080/720; progress,
cancel, atomic write.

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
- **ViewerView**: the program monitor with transport, timecode, zoom-to-fit,
  full screen; on-screen crop and transform handles for the selected clip.
- **MediaPoolView**: grid of imported media with thumbnails and durations;
  import by button, drag from Finder, or drag from Catalog's sidebar; hover
  scrub; drag to the timeline; double-click opens it in the viewer as a source.
- **InspectorView**: numeric and slider editing of the selected clip.
- Styled with `WikiTheme` like the rest of the app, in every theme.

## Assistant (agents drive the editor)

- The editor window hosts the same assistant panel; its context block names
  the project file, the playhead, the selection and a compact summary of the
  timeline.
- Catalog runs a small **MCP server on localhost** (in-process, random port,
  per-launch bearer token) and gives it to every assistant run started from
  an editor window. Tools:
  - `editor_get` → the project (same JSON as the file), playhead, selection;
  - `editor_apply(commands)` → runs `EditCommand`s as one undo step
    ("Assistant Edit"); returns the changed ids or the `EditError`;
  - `editor_media(import paths | list)`;
  - `editor_view(frame?)` → a JPEG of the composed frame, so the agent can
    **see** the edit; `editor_view_source(media, seconds)` for source frames;
  - `editor_playback(seek | play | pause | select)` to pilot the UI;
  - `editor_export(path, preset)` → progress, then the file.
- Edits made this way animate in the timeline and are undoable by the user.
- Because the project is a JSON file, an agent without the tools (another
  machine, a different CLI) can still edit the file; the watcher applies it.

## Performance budgets (measured by `make benchmark-video` on fixtures)

| | Budget |
|---|---|
| Playback, 1080p30 H.264, two video layers + dissolve | no dropped frames |
| Scrub, 1080p H.264: pointer move → frame on screen | p50 < 25 ms, p95 < 60 ms |
| Edit → viewer shows the new frame | < 50 ms |
| Composition build, 300 clips | < 30 ms |
| Timeline scroll/zoom | display refresh rate, no main-thread work > 8 ms |
| Scrub audio latency | < 30 ms |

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
- UI checks in `--test-mode` instances with scripting flags, per AGENTS.md.

## Build order

1. (parallel) **Viewer playback** for video files; **the core**: model,
   commands, file format, media library, composition builder, exporter,
   fixtures and tests, and a headless `EditorSession`.
2. (parallel) **Editor window**: playback engine, scrub audio, viewer, media
   pool, documents, export UI; **timeline and inspector**.
3. **Assistant tools** (MCP server, context, end-to-end agent run);
   **performance pass** against the budgets; documentation.
