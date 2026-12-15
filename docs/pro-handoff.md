# Handing an edit to DaVinci Resolve or Final Cut Pro

Catalog's editor does cutting, not finishing. When a project needs grading,
effects or transitions Catalog doesn't have, **Open in DaVinci Resolve** /
**Open in Final Cut Pro** hand over the edit itself (not a rendered movie)
as an FCPXML timeline.

Code: `Sources/Catalog/VideoEditor/Interchange/` (`FCPXMLWriter`, `ExactTime`,
`InterchangeReport`, `ProHandoff`), the sheet in `Window/HandoffSheet.swift`,
the agent tool in `Agent/EditorHandoffTool.swift`, tests in
`Support/VideoTests/InterchangeTests.swift`.

## Where it is

- File menu: Open in DaVinci Resolve…, Open in Final Cut Pro…, Export
  Timeline (FCPXML)…, Reveal Clips in Finder (the selection's media, or
  every clip's). `VideoEditorWindowController` answers the selectors.
- The toolbar strip's ↗ button (left of Export…) pops the same menu; the
  export sheet has an "Open in…" menu; a clip's context menu has Reveal in
  Finder.
- The sheet: target app (or file only), destination (default
  `<project>.fcpxml` beside the `.cve`), **Collect media** (copy every pool
  file into `<name> Media` beside it and point the timeline there; reuses
  copies already there; renames clashes `name 2.mov`), and the report of
  what won't carry over, before and after writing.
- Agent: `editor_handoff {action: export|preview|reveal, app?, path?,
  collectMedia?, open?, overwrite?, clips?}` returns the file, what was
  handed over, the next step and the report (`dropped`, `approximated`,
  `notes`).

## How each app gets it (honestly)

- **Final Cut Pro** registers `.fcpxml`: Catalog asks it to open the file
  (`NSWorkspace.open(_:withApplicationAt:)`) and FCP imports it, asking which
  library.
- **DaVinci Resolve** registers no timeline types with Launch Services, so it
  can't be handed a file. Its scripting API (`MediaPool.ImportTimelineFromFile`)
  can import one, but only from **Resolve Studio** with external scripting
  turned on, Resolve already running with a project open, and it writes into
  whatever project is open; too fragile to rely on. So Catalog opens Resolve,
  shows the file in Finder and says: *File ▸ Import ▸ Timeline… and pick it*.
- Not installed: the file is shown in Finder. Apps are found by bundle id
  (`com.blackmagic-design.DaVinciResolve`, `…DaVinciResolveLite`,
  `com.apple.FinalCut`, `com.apple.FinalCutTrial`).

## Format: FCPXML 1.10

Final Cut Pro 10.6+ imports 1.10 (and writes it); Resolve 18+ imports and
exports 1.10 (its scripting API lists `EXPORT_FCPXML_1_10` as its newest).
1.11 would add nothing Catalog uses and older Resolve builds refuse it. A
plain `.fcpxml` file, not a `.fcpxmld` bundle.

No second format: OpenTimelineIO only helps Resolve (FCP doesn't read it)
and would duplicate the whole mapping; a CMX3600 EDL holds one video track
and no levels, fades or transforms. Revisit OTIO if Resolve's FCPXML import
turns out to mangle something OTIO keeps.

## Mapping

- Times are exact rationals (`ExactTime`): sequence times over the project
  timescale (`1001/30000s` steps at 29.97), source times on the media's
  clock. No floats anywhere in the time path.
- **V1** is the primary storyline: clips at their frames, gaps between, and
  a trailing gap to the project's end so every frame has a parent.
- **V2…** are connected clips on lanes 1…, **A1…** on lanes −1…, attached to
  the V1 clip or gap under their first frame, with offsets in the parent's
  source time (`parent.start + (t − parent.offset)`; gaps use start = offset).
  Clips joined by cross dissolves form a connected storyline
  (`<spine lane=… offset=…>`), whose items count from **its own** zero, as
  Final Cut Pro writes them.
- **Linked picture and sound** become one clip when they match exactly
  (one video + one audio clip in the link group, same media, frames,
  source, enabled state, and dissolves with merged partners); otherwise
  `srcEnable="video"` + `srcEnable="audio"` clips, reported.
- **Cross dissolves**: `transition` centred on the cut (as in Catalog) with
  Final Cut's Cross Dissolve (`FxPlug:4731E73A-…`) and Audio Crossfade
  (`FFAudioTransition`) as the clips carry picture and/or sound.
- **Dip to black**: no shared dip transition exists, so it becomes fades on
  both sides (opacity keyframes; audio fade handles). Reported.
- **Opacity and video fades**: `adjust-blend` with linear keyframes from
  the same envelope the compositor uses. **Volume and audio fades**:
  `adjust-volume amount="…dB"` with `fadeIn`/`fadeOut` (linear).
- **Crop**: `adjust-crop mode="trim"`, percentages of the source height.
  **Position / scale / rotation**: `adjust-transform`, position in percent of
  the frame height with y up, rotation counter-clockwise.
- **Disabled clips**: `enabled="0"`; hidden video and muted audio tracks
  write their clips disabled (reported). Track names and locks aren't
  representable (reported).
- **Stills**: `<video>` on a `FFVideoFormatRateUndefined` format, duration
  `0s` asset. **Audio-only** media: assets without format.
- **Assets**: absolute `file://` URLs (`media-rep`), duration on the media's
  own rate (never shorter than what clips use), audio channels and rate
  probed, and the **timecode start** read from the file's timecode track
  (a camera's 01:00:00:00), which source times then count from.
- Catalog has no speed changes, markers or notes yet, so none are written.

## Testing

`InterchangeTests.swift` (in `make test`'s video suite): exact-time
properties; golden XML for three timelines (merged A/V with dissolve, gaps,
transformed still, music; 29.97 with camera timecode, dip, crop, unmerged
links, connected storyline, hidden/locked/renamed/muted tracks; 23.976 with
25 fps media, a dissolve at the head, sound on the trailing gap); validation
against `FCPXMLv1_10.dtd` from Final Cut Pro or iMovie when installed
(structure only otherwise); a round trip over 150 random reducer-built
projects that re-derives every clip's lane, frames and source and every
dissolve's position from the XML; the handoff's files (collecting, clashes,
overwrite and media protection, missing media, timecode probe on a
generated movie, which app gets what) and `editor_handoff`.

**Not verified**: real import into Resolve or Final Cut Pro. Driving their UI
is off limits here and neither offers a non-UI validator (Resolve's
scripting needs Studio, a running app and would write into the user's
project). The DTD check proves the files are valid FCPXML 1.10, not that
each app interprets every element as intended (opacity keyframes, trims,
`srcEnable`, connected storylines in Resolve especially).

Test mode: `--handoff-apps resolve,fcp|none` says which apps are installed
(handing off only logs to `CATALOG_EDITOR_LOG`; test runs never launch or
reveal anything), `--editor-handoff-sheet resolve|fcp|file` shows the sheet.

Follow-up: importing FCPXML back into Catalog (out of scope here).
