# Changelog

What changed in each release of zui. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and versions follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html): before 1.0, a minor version (0.2.0)
may break the API, and a patch version (0.1.1) doesn't.

Sections are generated from the pull requests merged for each release, their change files or else their titles
(`tools/changelog.zig`, `.changes/README.md`); a note on a whole release can be written under `[Unreleased]` and goes
at the top of the next one.

## [Unreleased]

## [0.3.0] - 2026-12-07

### Added

- **render:** vector paths: fills, strokes, dashes, gradients, transforms ([#369](https://github.com/forinda/z-ui/pull/369))
- **debug:** stats: frame time percentiles, cache numbers, the app's own ([#361](https://github.com/forinda/z-ui/pull/361))
- **widgets:** menu bar and context menus from the keyboard ([#360](https://github.com/forinda/z-ui/pull/360))
- **wayland:** themed cursors where cursor-shape-v1 is missing ([#359](https://github.com/forinda/z-ui/pull/359))
- **widgets:** number field and toasts ([#358](https://github.com/forinda/z-ui/pull/358))
- **widgets:** tooltips show for keyboard focus and describe their widget ([#356](https://github.com/forinda/z-ui/pull/356))

### Changed

- **Breaking:** **Submenus:** a `MenuItem` with `items` opens them beside it, hovered or with Right/Enter; Left or Escape closes
  it. `contextMenu` now returns a `MenuPick` (`.item`, and `.sub` for a choice in the submenu) instead of the item's
  index: write `|p| ... p.item` where you wrote `|i| ... i`. `MenuChoice` gains `.sub` too. ([#357](https://github.com/forinda/z-ui/pull/357))
- 4K frames under budget: per-paragraph text area, damage from both ends, corners-only shapes ([#362](https://github.com/forinda/z-ui/pull/362))

### Fixed

- **render:** a glyph with a bad position or size, or too large, draws nothing ([#354](https://github.com/forinda/z-ui/pull/354))

## [0.2.0] - 2026-12-05

### Added

- **build:** the notices apps ship for what zui compiles in ([#351](https://github.com/forinda/z-ui/pull/351))
- **wayland:** Window.setAppId, the app's name and icon on the desktop ([#350](https://github.com/forinda/z-ui/pull/350))

## [0.1.0] - 2026-12-05

The first release: zui is usable on Linux (Wayland). Pre-1.0, so the API will change. Windows and macOS come with
v1.0.

### Added

- **Window:** `zui.Window` on Wayland, spoken over its socket with no libwayland.
  - `openFromEnv` opens on the display the environment names.
  - HiDPI with fractional scale.
  - Server-side decorations where the compositor offers them. Elsewhere (GNOME) zui draws a title bar and resize borders, or the app draws its own (`Ui.title_bar`).
  - Clipboard.
  - Input methods (`text-input-v3`).
  - Keyboard layouts from the compositor's XKB keymap, with dead keys and Compose.
  - Cursor shapes.
- **Headless window:** frames drawn into memory, input injected, a clock stepped by the test. It's how zui and its apps are tested.
- **Rendering:** a CPU renderer.
  - Linear-light blending.
  - Rounded rectangles, borders, shadows, lines, images, clipping.
  - Only changed areas are redrawn and shown (damage tracking).
- **Fonts:** an OpenType/TrueType engine.
  - Outlines: TrueType and CFF/CFF2.
  - `.ttc` collections.
  - Kerning (GPOS and `kern`).
  - Ligatures and contextual alternates (GSUB).
  - A glyph cache.
  - System font discovery with fallback.
  - JetBrains Mono and Inter bundled.
- **Text:** shaped runs; hit testing at grapheme cluster boundaries; wrapping; fuzzy matching. Unicode 17 throughout:
  - grapheme clusters (UAX #29), bidirectional text (UAX #9) and line breaking (UAX #14), each checked against Unicode's own test files
  - general categories and simple case mapping, built from the Unicode Character Database
- **UI core:** immediate mode with widget state kept by stable ids.
  - Input routing: hover, press, focus, Tab order, focus traps.
  - Layers: modal, popup, tooltip.
  - A flexbox subset for layout.
  - Themes (dark and light, WCAG contrast tested).
  - A semantic tree for accessibility and agents.
  - A debug server and `zui-mcp` for driving an app from tests and agents.
- **Widgets:**
  - **Text and images:** label, icon, image, separator.
  - **Controls:** button, checkbox, switch, radio, slider, progress bar.
  - **Text entry:** text field; multi-line text area with undo.
  - **Containers:** split, panel, tabs, status bar, virtualized list and tree.
  - **Overlays:** command palette, popup, context menu, dropdown, menu bar, dialog, tooltip.
  - **Window:** title bar and window controls.

### Changed

For apps that followed zui's main branch before this release:

- **Text modules:** `zui.run`, `zui.hit`, `zui.wrap`, `zui.utf8`, `zui.grapheme`, `zui.bidi`, `zui.linebreak`, `zui.category` and `zui.fuzzy` are now under `zui.text` (`zui.text.run`…).
- **Opening a window:** new `zui.Window.openFromEnv(gpa, init.environ_map, title)` does in one call what apps did with `wayland.Connection.socketPath`, `connect` and `wayland.Window.open`. Those three stay, for apps that connect some other way.
- **Title bar setting:** `Ui.decorations` and `Ui.Decorations` are now `Ui.title_bar` and `Ui.TitleBar`.

[Unreleased]: https://github.com/forinda/z-ui/compare/v0.3.0...HEAD
[0.3.0]: https://github.com/forinda/z-ui/releases/tag/v0.3.0
[0.2.0]: https://github.com/forinda/z-ui/releases/tag/v0.2.0
[0.1.0]: https://github.com/forinda/z-ui/releases/tag/v0.1.0
