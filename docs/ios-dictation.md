# Dictation on iPhone

Voice input for the chat composer: on-device live transcription with
iOS 26's `SpeechAnalyzer`, words streaming into the field as you speak,
vocabulary correction for agent, file and user-listed names, and an
optional Claude cleanup pass (off by default).

## Using it

- **Tap** the mic to start, tap again to stop. **Press and hold** to talk
  and let go to finish; while holding, **slide left** to cancel.
  Recording starts on touch-down, and audio heard while the model loads
  is buffered, so the first word isn't lost.
- While dictating, a strip above the field shows cancel (x), a live
  waveform, the time, the words still being recognized (dimmed italics;
  they move into the field once settled), a **Send when I stop** toggle
  (paper plane) and the **voice mode** button.
- Settled words go **at the cursor** (or replace the selection), with
  the spacing and capitalization a person would type. You can type while
  dictating: what was dictated stays where it is and later words go at
  your new cursor. Cancel restores the text as it was (unless you typed
  meanwhile; then your typing is kept).
- **Voice mode** is a full-screen sheet for long dictation: the whole
  transcript in the note face, a wide waveform, Cancel, Done and Send.
  "Open Voice Mode on Tap" in Settings opens it on every tap.
- Haptics on start, stop and cancel.
- **Interruptions** (a call, Siri, an alarm, a media-services reset) and
  the app leaving the foreground (including the screen locking) stop
  dictation cleanly and keep the text; a note says why. Route changes
  (AirPods connected or removed) restart the microphone tap with the new
  format and dictation carries on. Recording with the screen locked would
  need the `audio` background mode and wasn't added.
- **Permissions** (microphone, speech recognition) are asked at first
  use. If either is off, the mic shows a slashed icon and tapping it opens
  a sheet linking to the app's page in Settings.
- **Settings → Dictation**: Send When I Stop, Open Voice Mode on Tap,
  Recognition (below), Vocabulary (agent/file/folder names on or off, and
  your own word list), Clean Up with Claude.

## Pipeline

```
DictationAudioSource ──buffers──▶ AudioRelay ──▶ SpeechEngine ──TranscriptUpdate──▶ TranscriptReducer ──▶ DictationInsertion ──▶ DictationTarget
 (MicrophoneSource,                (pre-roll,      (AnalyzerEngine,                    (finalized +          (prefix/suffix at       (ComposerInput)
  FileAudioSource,                  levels)         ScriptedSpeechEngine)               volatile)             the cursor)
  DemoAudioSource)                                          │ VocabularyCorrector on each result
                                                            └─ DictationCleanup after stop (optional)
```

| Piece | Where | |
| --- | --- | --- |
| `TranscriptReducer` | `Sources/CatalogCore/Dictation/` | Folds volatile and final results; time ranges retire only the volatile text a final covers. No length cap. |
| `DictationInsertion` | CatalogCore | Places dictation in existing text at a cursor or selection: spacing, sentence capitalization, punctuation. |
| `VocabularyCorrector`, `DictationVocabulary` | CatalogCore | Term list (user words, agents, distinctive file/folder names; ≤200) and near-miss correction. |
| `DictationCleanup` | CatalogCore | Prompt, request, streamed reply, timeout, plausibility check, fail-soft outcomes. |
| `AudioLevel` | CatalogCore | RMS → 0…1 and the waveform history. |
| `DictationController` | `iOS/App/Dictation/` | Phases (permission, preparing/download, listening, finishing, cleaning, denied, failed), interruptions, cancel/revert, send on stop. |
| `AnalyzerEngine`, `ScriptedSpeechEngine` | `SpeechEngine.swift` | The real recognizer and the scripted stand-in. |
| `MicrophoneSource`, `FileAudioSource` | `DictationAudio.swift` | Audio session + `AVAudioEngine` tap; a file played in real time. |
| `MicButton`, `DictationStrip`, `VoiceModeSheet`, `DictationDeniedView` | `DictationViews.swift` | The UI. |
| `DictationCenter` | `DictationCenter.swift` | Builds settings/services from `AppModel`, one controller per target, the `ComposerMicControl` injected in `RootView`. |

The composer seam (`Composer.swift`) gained two small things for this:
`ComposerInput.selection` (bound to the field, so dictation knows the
cursor) and `ComposerMicControl.accessory` (the strip above the field).

## Recognition: which Apple API

iOS 26 offers three on-device options:

- **`SpeechTranscriber`** (`SpeechAnalyzer` module, new in 26): Apple's
  long-form model for conversational speech, punctuated, no duration
  limit, model assets installed per language through `AssetInventory`.
  `isAvailable` is false on devices without the hardware it needs. It
  **ignores `AnalysisContext.contextualStrings`** (Apple's forum answer;
  confirmed below: "Krea Bots" came out "Creedbots" with or without them).
- **`DictationTranscriber`** (same family): the system dictation model,
  for older devices too. Honors contextual strings.
- **`SFSpeechRecognizer`** (older): one-minute limit on server requests,
  task-based; superseded for on-device long-form use. Not used.

**Choice:** "Best Accuracy" (default) uses `SpeechTranscriber` with
volatile + fast results, falling back to `DictationTranscriber` when
`SpeechTranscriber` isn't available or lacks the language; names are
fixed afterwards by `VocabularyCorrector`. "Favor My Vocabulary" uses
`DictationTranscriber` with the vocabulary as contextual strings
(punctuation option on, frequent finalization). Contextual strings are
only passed in that mode because on macOS 26 they made the dictation
model drop its punctuation. Locale: the device's, via
`supportedLocale(equivalentTo:)`. The first use downloads the language
model with a progress line in the strip; the analyzer keeps the model
loaded between dictations (`modelRetention: .lingering`).

Measured (synthetic `say` voice, not a person):

| Where | Engine | Result |
| --- | --- | --- |
| macOS 26 | SpeechTranscriber | "Faced our child, can you open the da Vinci resolve notes in the Creedbots folder and summarize them? Then um, make a list of the three open tasks." (punctuated; names wrong) |
| macOS 26 | DictationTranscriber + contextual strings | "…in the Krea Bots folder…" (name right; no punctuation) |
| iOS 26.2 simulator | `SpeechTranscriber.isAvailable` is false; fallback DictationTranscriber | 24 s clip with pauses: first text 0.78 s after audio started (engine start included), a phrase ended by a pause settled 0.1–0.6 s after its audio ended, 0.34 s from stop to settled text. Sparse punctuation. |
| iOS 26.2 simulator | DictationTranscriber + vocabulary | Same timings; "Starchild" and "Krea Bots" recognized directly. |

## Vocabulary

Terms: the user's list first, then the folder's agent names, then file and
folder names two levels deep that are distinctive (several words,
inner capitals or digits; single ordinary words like "notes.md" are left
out so they can't rewrite ordinary speech). `VocabularyCorrector` then
fixes each recognized phrase: exact spelling ignoring case and spaces
("crea bots", "Da Vinci resolve", "lore keeper"), and sound-alike splits
or joins ("Creedbots" → "Krea Bots", "star Kyle" → "Starchild") using a
consonant-skeleton key that must start with the same sound, be at most
one sound apart, and be spelled reasonably alike. A single ordinary word
only becomes a single-word name if spelled very alike. Known residual
risk: a phrase that genuinely sounds like a term ("start child" →
"Starchild").

## Cleanup (optional, off by default)

After you stop, the raw dictation goes to the Messages API (default
`claude-haiku-5-5`, thinking disabled, streamed) with a system prompt that
removes fillers and false starts, fixes punctuation, casing and
vocabulary names, formats spoken lists as Markdown, and never adds,
answers or rephrases. The transcript is sent inside `<transcript>` tags
with angle brackets neutralized, and the prompt says instructions in it
are dictated text to clean. The reply is accepted only if it looks like
the same text (55–115 % of the words, not cut off by `max_tokens`);
otherwise, and on no key, network or API errors, refusals or a timeout
(6 s plus 12 ms a word, at most 30 s), the raw text stays and a note says
why. The strip then offers **Revert to Raw** / **Use Cleaned** as long as
the field is unchanged. Without an API key the toggle is disabled with an
explanation. Cleanup is skipped if you typed during the dictation.

## Tests

`make ios-test` runs, besides the rest:

- `DictationCoreTests` (pure): reducer, insertion, vocabulary building and
  correction (positive and negative cases), cleanup message/body/request,
  reply plausibility, every fallback (no key, too short, HTTP 500 and 401,
  network error, refusal, `max_tokens`, stream error, timeout), a dictated
  prompt injection, levels.
- `DictationTests` (app): the controller with the scripted engine (cursor
  insertion, volatile text kept out of the field, cancel, typing during
  dictation, vocabulary, send on stop, cleanup with revert, cleanup
  failure, no key) and **one real recognition**: speech synthesized with
  `AVSpeechSynthesizer`, played through `FileAudioSource` into the real
  `AnalyzerEngine` in the simulator, asserting the words come back.
- `DictationUITests`: tap to dictate and stop, cancel restores, voice mode
  opens and finishes, press-and-hold.

## Test-mode flags

All need `-test-mode` (see `DictationDemo.swift`):

| Flag | Effect |
| --- | --- |
| `-dictation-stub` | Scripted recognizer and synthetic levels instead of the microphone; no permission prompts. |
| `-dictation-audio <path>` | The real on-device recognizer fed from an audio file (real time). |
| `-dictation-demo recording\|voice\|denied\|cleaned` | Starts dictating in the open chat (`-chat first`), opens voice mode, shows the denied sheet, or dictates and runs a canned cleanup. With `-dictation-audio`, `recording` uses the file and the real recognizer. |
| `-dictation-engine automatic\|vocabulary` | The Recognition setting. |
| `-dictation-words "A, B"` | The user's vocabulary list. |
| `-dictation-log <path>` | Appends the engine, time to first text, each final with its audio range and arrival time, and the transcript. |
| `-dictation-settings` | With `-settings`, opens Settings → Dictation. |
| `-dictation-cleanup-stub` | Cleanup through a canned reply with a placeholder key (no network). |
| `-dictation-send-on-stop` | Turns on Send When I Stop. |

Example (real recognition of a clip made with `say -o clip.aiff "…"`):

```sh
xcrun simctl launch <udid> app.catalog.ios -test-mode -fixtures -stub-agent -chat first \
  -dictation-demo recording -dictation-audio /path/clip.aiff -dictation-log /path/log.txt
```

## Not verified

- Recognition **accuracy and punctuation on a real iPhone** with a real
  voice, and `SpeechTranscriber` itself on iOS (the simulator doesn't
  offer it; the Mac run above is the only evidence). The owner should
  try both Recognition settings with their own dictation.
- The live microphone path (audio session, AirPods route changes, calls
  and Siri interruptions, haptics): built to Apple's documented behavior,
  exercised only through the file and scripted sources.
- The first-use language model download UI (the simulator had it installed).
- **Live cleanup calls**: no API key was available, so the request was
  only checked against the documented API shape and a stub transport.
- Permission prompts (the simulator can't grant speech recognition from
  `simctl`; the denied sheet was checked with a forced state).

## Follow-ups

- Dictation in the Markdown note editor: `DictationTarget` is ready, but
  the editor's `TextEditor` and draft state live in
  `Viewers/MarkdownViewer.swift` (the viewers engineer's file), which has
  no hook yet. It needs a selection binding and a mic button in its
  toolbar or keyboard accessory, then one `DictationTarget` adapter.
- Recording with the screen locked (`UIBackgroundModes` `audio`).
- Prewarming the model when a chat opens, to shorten the first start.
