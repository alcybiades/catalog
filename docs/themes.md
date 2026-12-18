# Themes: System and System Glass

Settings (⌘,) lists **System** and **System Glass** first, then the fixed
themes (Plasma, Dark, Dark Glass, Light, Light Glass, Paper). The two new
choices have no palettes of their own: they follow the app's light or dark
appearance between existing themes.

| Choice | Light appearance | Dark appearance | Stored `theme` value |
| --- | --- | --- | --- |
| System | Light | Dark | `system` |
| System Glass | Light Glass | Dark Glass | `system-glass` |
| a fixed theme | itself | itself | its raw value (`darkGlass`, …), as before |

The default is unchanged: Plasma for a fresh Mac install (it is neither
plain Light nor Dark), and a stored theme keeps working. iOS keeps System
Glass (its former "Automatic") as its default.

## Model

- `ThemeChoice` (`Sources/Catalog/ThemeChoice.swift`, pure, mirrored
  verbatim into `Sources/CatalogCore/Mirrored/` for iOS; `make core-drift`)
  is what the user picked: `.system`, `.systemGlass` or `.fixed(ThemeKind)`,
  with `storageValue`, `init?(storageValue:)` (also parses `--theme` values
  and iOS's old `automatic`), `followsSystem` and `resolved(dark:)`.
- `ThemeChoice.current` (Mac) is the stored preference. `ThemeStore` is the
  one place it becomes a concrete theme: `ThemeStore.shared.kind` and
  `.palette` (and `ThemeKind.current`, `Theme.palette`, `WikiTheme`) are the
  resolved theme. Everything that draws, and every "is this dark / glass"
  check, reads those; nothing else reads the stored value. Semantic color
  overrides in Settings apply to the theme the follower resolves to now
  (System in dark mode edits Dark's colors).

## Following the system live

`ThemeStore.followSystemAppearance(of: NSApp)` (at launch) observes
`NSApp.effectiveAppearance` with KVO, which changes with System Settings
and its Auto schedule. When a follower's theme changes, the store
re-resolves and posts `.themeDidChange`, the same path a change in Settings
takes: editor windows (sidebar, tabs, note, docked or floating assistant),
Settings, the video editor, the Connected Agents window, and the SwiftUI
pages (which observe the store) re-theme. Popovers, sheets and panels that
take the theme's appearance (the chat list and agent pickers, agent sheets,
the spreadsheet cell popover, the export and handoff sheets) follow through
`ThemeAppearance.follow`, so ones already open switch too. A fixed theme
ignores appearance changes.

No feedback: windows get the theme's appearance one by one
(`applyThemeBackdrop`), which doesn't change the app's; nothing sets
`NSApp.appearance`, so the observed value is the system's.

Snapshots (`--snapshot`) and the `--theme` flag resolve at the time of use;
`--theme system` and `--theme system-glass` work like the others.

## Testing

`make test` (behavior suite) checks the resolution table, parsing and
storage, picker order, that only followers react to an appearance change,
that overrides land on the resolved theme, and the KVO path through the
test process's own `NSApp.appearance`. iOS's `AppTests.themeChoiceStorage`
checks the shared type and `AppSettings` storage.

To see a live switch without touching the machine's appearance, a
test-mode instance can override its own `NSApp.appearance`:

- `--appearance light|dark` sets it at launch;
- `--appearance-switch light|dark` changes it after
  `--appearance-switch-delay` seconds (default 3); with `--snapshot
  path.png` it first captures the window as `path-before.png` (and windows
  over it as `path-before-child1.png`, …) and prints
  `appearance-switch: …, theme system: light -> dark`.

```
HOME=$(mktemp -d) CATALOG_TEST_MODE=1 dist/Catalog.app/Contents/MacOS/Catalog --test-mode \
  --theme system --appearance light --appearance-switch dark --appearance-switch-delay 5 \
  --frame 60,60,900,560 --snapshot /tmp/shot.png --snapshot-delay 8 fixtures/ fixtures/Note.md --assistant-docked
```

Add `--settings` to capture the Settings window instead, or `--chat-list`
for the chat list popover (`shot-child1.png`).
