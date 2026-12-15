# Audio viewer

Audio files (`FileKind.audio`: whatever AVFoundation opens — mp3, m4a, aac,
wav, aiff, caf, flac, ogg/opus, …) open in `AudioPane`
(`Sources/Catalog/AudioViewer.swift`), not the video player.

## What it shows

- **Header**: cover art when the file has it, the title tag (else the file
  name), "Artist — Album", and the format: codec (PCM with its bit depth),
  sample rate, channels, bitrate and file size.
- **Waveform**: the whole file as a min/max envelope, what has played drawn
  brighter, a playhead, and the time under the pointer. Click or drag to
  seek; dragging while it plays keeps playing, so you hear where you are.
- **Transport**: the video player's glass bar (play, time, timeline,
  duration, loop, mute, volume) plus a speed menu (0.5×–2×, pitch kept).
  Volume, mute and loop are shared with the video player.
- **Status line**: name · duration · format · size.

Keys: Space plays and pauses, ←/→ seek 5 s (⇧ for 1 s), Home goes to the
start, J/K/L shuttle, ↑/↓ volume, M mute. Playback stops when the tab closes
or another tab takes its place, and each file's position is remembered for
the session.

## Waveform

`AudioWaveform.swift`. `WaveformReducer` is the pure arithmetic (frames to
buckets, folding interleaved samples into min/max buckets, folding buckets
into one column per device pixel, the drawing gain); `WaveformLoader`
decodes with `AVAssetReader` off the main thread:

- A fixed 8,192 buckets per file (the video editor's `Peak` type).
- Long files decode at a lower rate (8 kHz past 20 minutes) and in up to
  eight time ranges at once; what has been read reaches the view a few times
  a second, so a long recording fills in progressively.
- Finished waveforms are cached in memory and on disk
  (`Caches/com.grant.catalog/Waveforms-v1/<ContentKey>.wave`, 64 KB each;
  a per-run folder in tests), keyed like the editor's media caches by the
  file's identity, size and date, so an edited file gets a new one.

The video editor's own peaks (`MediaLibrary`/`PeakPyramid`) weren't reused
directly: they come with a full-rate PCM cache for scrubbing (about 1.4 GB
for two hours at 48 kHz) and appear only when complete. The viewer reuses
their `Peak` type and `ContentKey`.

## Files on disk

The pane watches its file and reloads in place only when
`DocumentFile.Version` changes (inode, size, date): reading the file for the
player and the waveform touches its access time, which the watcher reports,
and reloading on that would loop (see PR #77 for the PDF case).

## Agents

- The open audio tab's context line is followed by its details
  (`AgentContext.details`): duration, format, size, tags, whether it has
  cover art, and the player's position, speed and loop.
- Audio the agent mentions (paths, links, MCP `audio` blocks, `audio/*`
  resources) shows as a tile with its cover art or waveform and a play
  badge; the lightbox plays it.

Transcription is not included (a natural follow-up: Speech framework, with
the text given to the agent as the tab's text).

## Testing

`Support/WorkspaceTests/AudioTests.swift` (part of `make test`'s workspace
suite) generates sine-tone fixtures with `AVAudioFile` (including a tagged
AAC `.m4a` with cover art, and a two-hour 8 kHz WAV, deleted afterwards)
and checks the reducer, the loader (cache, progressive updates, main-thread
gaps), the pane (duration, seeking, keys, speed, a drawn waveform that
isn't flat, reloads), tabs stopping playback, and the agent media.
With `CATALOG_MEDIA_LOG=path` the pane logs `audio reload …` and
`audio waveform <name> ready in <ms>`.
