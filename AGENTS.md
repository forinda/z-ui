# AGENTS.md

Guidance for AI agents (and humans) working in this repo.

## What this is

z-ui is a desktop UI framework (zui) written in Zig from the ground up. swala, the code editor that drives it, lives in
its own repository ([forinda/swala](https://github.com/forinda/swala)) and depends on zui as a package, like any app.
Everything talks directly to the OS: the Wayland wire protocol over a Unix socket (no libwayland), Win32, Cocoa via
the Objective-C runtime. Pixels come from our own software renderer; text from our own font engine.
Docs live on the website, https://forinda.github.io/z-ui-website/ (repo [forinda/z-ui-website](https://github.com/forinda/z-ui-website)):
[Design](https://forinda.github.io/z-ui-website/design). Plan: [Roadmap](https://forinda.github.io/z-ui-website/design/roadmap) and the GitHub milestones; [Features](https://forinda.github.io/z-ui-website/design/features) says
what is built.
Status: pre-alpha, nothing stable.

## Commands

Zig 0.17 only. No other tools or system libraries.

```sh
zig build test                        # all tests (zui and the examples)
zig build hello                       # run an example (examples/<name>.zig)
zig fmt src tools examples test build.zig  # format; CI checks with --check
zig build docs                        # API reference (autodoc) in zig-out/docs; published at https://forinda.github.io/z-ui/
```

Run `zig fmt --check src tools examples test build.zig` and `zig build test` before calling work done.

## Layout

| Path | What |
|---|---|
| `build.zig` | module `zui` (`src/ui/root.zig`, exported to package consumers: `.z_ui` in an app's `build.zig.zon`, `b.dependency("z_ui", ...).module("zui")`), the examples, `zui-mcp`, `docs`, the named path `licenses` (the notices apps ship) |
| `examples/` | small apps on zui, each `zig build <name>` and tested with the rest (`example_names` in `build.zig`): `hello.zig` (a label and a button counting clicks; the getting started guide shows it whole, keep the two in step), `todo.zig` (text field, Enter/button to add, a checkbox per item, status bar), `widgets.zig` (every widget: split, panels, tabs, popup menu, controls, theme switch, a file tree list, a sortable table of 10,000 rows); the website's Examples page shows them (screenshots from headless frames) |
| `src/ui/root.zig` | zui's public surface (`Window`: the system's, Wayland on Linux; `text`, `widgets`, `layout`…); its `test {}` block pulls in every file's tests |
| `src/ui/platform/wayland/wire.zig` | wire format: `Writer` (encode), `Reader` (decode), `Header`, `Fixed` |
| `src/ui/platform/wayland/Connection.zig` | socket path, connect, `request` (tuple args), `send` with fds, `receive`, `nextMessage`, `takeFd`, object ids |
| `src/ui/platform/wayland/Window.zig` | `openFromEnv` (socket from `$XDG_RUNTIME_DIR`/`$WAYLAND_DISPLAY`), registry + globals, `wl_surface` with `xdg_toplevel` role, configure/ack, ping/pong, close; `setAppId` (`xdg_toplevel.set_app_id`); events (`nextEvent`, `inject`); seat + pointer + keyboard (`wl_keyboard`, repeat deadline in `wait`) (motion, buttons, scroll gathered per `wl_pointer.frame`); cursor shapes (cursor-shape-v1, `setCursor`; without it the theme's XCursor image on a cursor surface, `wl_pointer.set_cursor`, `setCursorEnv`); `frame`/`present` (damage area), `requestFrame` via a double-buffered `wl_shm` memfd pool (ARGB8888), frame callbacks + `wait` (poll), the window frame (xdg-decoration: server-side asked before the first commit, `setDecorations`; configure `state`, `wm_capabilities`; `request`: move, resize, minimize, maximize, window menu with the press's serial), HiDPI (fractional scale + viewport, integer fallback; `width`/`height` logical, `Frame` in pixels); tests use a threaded fake compositor |
| `src/ui/platform/headless/Window.zig` | window with no screen: frames drawn into memory it keeps (`bitmap`), input from `inject`; decorated like KDE unless `offers_decorations` is off (GNOME), window requests recorded (`requests`), the app id kept (`appId`); pastes held and released (`holdPaste`, `releasePaste`) like a background read; drops from other apps (`dropFrom`, `acceptedDrag`); a clock stepped by `advance` (key repeat via `pressKey`, frame callbacks every `frame_ms`), `wait` closes when nothing more is due; same methods `Ui.run` uses (the platform seam: `run` takes `window: anytype`) |
| `src/ui/render/color.zig` | `Color` (straight sRGB `u8`, `hex`/`hexa`), sRGB ⇄ linear tables (`decode`, `encode`) |
| `src/ui/render/Bitmap.zig` | CPU pixel buffer (premultiplied ARGB8888, same layout as `Window.Frame`): `clear`, `blend` (source-over in linear light), `fillRect`, `blendMask`, `view` (clipping) |
| `src/ui/render/Rasterizer.zig` | signed-area coverage rasterizer: paths (lines, quadratics) → per-pixel coverage, non-zero or even-odd (`coverageRule`) |
| `src/ui/render/DrawList.zig` | flat list of draw commands (`rect`/`border` with per-corner `Radii`, `shadow`, `line`, `image` scaled into a rect, `path`, `glyph`, `push_clip`/`pop_clip`) in pixels; the boundary between widgets and renderers |
| `src/ui/render/path.zig` | `zui.path`: vector paths (`Path`: `Segment`s move/line/quad/cubic/close, `FillRule` non-zero/even-odd, `Stroke` width/joins/caps/dashes, `Paint` solid/linear/radial `Gradient` with spread, `Transform`); `Builder` (rect, ellipse, SVG `arcTo`); `outline` (curves flattened finer as they're scaled, strokes into same-way polygons, at most `max_points`), `bounds`, `hash`, `paintAt` |
| `src/ui/render/software.zig` | CPU renderer: `render`/`renderArea` draw a draw list into a `Bitmap` (shapes and paths via the rasterizer, paths' gradients per pixel, big rounded rects and borders filled inside with only their corners rasterized (`cornersOnly`), glyphs off the clip skipped, shadows per pixel, scaled images (bilinear, or past a 2× shrink the average of every covered pixel; mixed in linear light), glyphs via `GlyphCache`, clip stack) |
| `src/ui/render/damage.zig` | dirty rectangles: `diff` two draw lists → a damaged `Region` (up to 4 `Area`s, cheap merges; the common head skipped, the rest lined up from the end, so a command put in damages only itself), `bounds` per command; `Tracker`: per-buffer damage for double buffering, keeping each command's hash and area (images' pixels and paths' segments may be gone); `present` takes the areas |
| `src/ui/render/png.zig`, `golden.zig` | PNG writer (stored deflate, RGBA8), read back with `media/png.zig`; test-only `golden.expectMatches` against `render/testdata/golden/*.png` |
| `src/ui/font/Font.zig` | OpenType/TrueType parsing: table directory, `.ttc` faces, head/hhea/maxp/hmtx, cmap 4/12, glyf/loca outlines (simple + composite), `post` fixed pitch |
| `src/ui/font/names.zig` | family/style names from the `name` table |
| `src/ui/font/kern.zig` | kerning between two glyphs: GPOS `kern` feature pair lookups (formats 1 and 2, extensions), else the `kern` table (format 0); `measure`/`run` apply it within one face, never in fixed-pitch fonts |
| `src/ui/font/gsub.zig`, `otl.zig` | glyph substitution: GSUB lookups 1, 2, 4, 5, 6, 7, 8 (ligatures, contextual alternates, code ligatures) over a glyph buffer, default features for latn/DFLT, GDEF lookup flags, bounded; `otl.zig`: coverage and class tables shared with kerning |
| `src/ui/font/cff.zig` | CFF and CFF2 outlines (`.otf`): INDEX/DICT parsing, CID fonts (FDSelect), a Type 2 charstring interpreter (subrs, hints skipped, flex, CFF2 `blend` at the default instance), `Quadratics` splits cubics into quadratics for the rasterizer |
| `src/ui/font/rasterize.zig`, `GlyphCache.zig` | glyph outline → coverage mask; cache keyed by (font, glyph, size in 1/64 px, quarter-pixel x), cleared when over budget |
| `src/ui/font/discovery.zig` | system font scan (XDG dirs, partial reads), catalog, font setting → fallback list (`resolve`), `load` |
| `src/ui/font/bundled.zig`, `bundled/` | embedded JetBrains Mono + Inter (OFL 1.1, licenses beside them) |
| `src/ui/font/test_font.zig` | test-only: builds TrueType fonts and `.ttc` collections in memory |
| `src/ui/text/text.zig` | `zui.text`: measure.zig's `Face`, `width`, `lineMetrics`, `draw` at the top, the text files below as `run`, `hit`, `wrap`, `utf8`, `grapheme`, `bidi`, `linebreak`, `category`, `fuzzy` |
| `src/ui/text/utf8.zig`, `grapheme.zig` | never-failing UTF-8 decode; grapheme clusters (UAX #29, Unicode 17), tables in `grapheme_tables.zig`, checked against `testdata/GraphemeBreakTest.txt` |
| `src/ui/text/bidi.zig` | bidirectional text (UAX #9 rev 52, Unicode 17): `resolve` (embedding levels, a paragraph per separator (P1): explicit embeddings and isolates, weak types, paired brackets, neutrals, L1), `reorder` (L2 visual order), `mirrored` (L4); tables in `bidi_tables.zig`, checked against `testdata/BidiCharacterTest.txt.gz` |
| `src/ui/text/linebreak.zig` | line break opportunities (UAX #14 rev 55, Unicode 17, rules LB1–LB31, no tailoring): `Iterator` of `Break`s (byte offset, mandatory); tables in `linebreak_tables.zig`, checked against `testdata/LineBreakTest.txt` |
| `src/ui/text/case.zig` | `upper`/`lower`: simple case mappings (Unicode 17, all scripts), `isSmall`/`isCapital`, tables in `case_tables.zig`; keymaps use them for Caps Lock and alphabetic keys (checked against xkbcommon on real keymaps in `platform/wayland/testdata/`) |
| `src/ui/text/category.zig` | general categories (`of`, `ranges`; Unicode 17), tables in `category_tables.zig`; what a regex's `\p{..}`, `\d`, `\w` are made of |
| `src/ui/text/measure.zig` | line metrics (`lineMetricsFor`: with the fallback faces a text uses), text width, text → glyph commands with per-code-point font fallback (`Face` list), kerned (`kern`) |
| `src/ui/text/run.zig` | shaped runs: `shape` (glyphs with font, x, advance, source byte; each face's stretch through GSUB unless `Face.ligatures` is off; bidi levels per glyph, paragraph direction from the text or the caller (`base`), mirrored brackets, kerned as shown, x in visual order, `rtl`), `draw`, `drawSpan` (only glyphs within an x span), `drawColored` (each glyph in the color of the byte range holding it); `Cache` keyed by text/size/faces, dropped when a frame doesn't use them (`Frame.textRun`), each run's lines at a width kept with it (`wrapped`, `Frame.wrapped`) |
| `src/ui/text/hit.zig` | hit testing on a run: `caretX` (byte → x), `hit` (x → nearest caret byte), `selection` (span between carets); places at grapheme cluster boundaries, a ligature's width split between the clusters it covers; right-to-left clusters lead at their right edge, `carets` (two places at a direction change), `hit` gives a `Place` (byte and which edge) that `caretAt` draws, `selection` as several spans |
| `src/ui/text/fuzzy.zig` | fuzzy matching after fzy: `score` (subsequence, case-insensitive, word starts and runs score high; two DP rows, no allocation), `positions` (byte offsets of the best placement); greedy past 512 code points |
| `src/ui/text/wrap.zig` | `wrap`: a shaped run into `Line`s no wider than a width (greedy at break opportunities, trailing spaces hang, newlines end lines, emergency breaks between grapheme clusters) |
| `src/ui/platform/event.zig` | `Event` (pointer, scroll, key, text, preedit, resize, close, paste, drags from other apps and their drop; pixels; buttons carry the modifiers held), `Area` (caret for input methods) every backend produces, and the window's `Queue`; injected events use the same queue |
| `src/ui/platform/frame.zig` | the window frame every backend shares: `Decorations` (client/server), `State` (maximized, fullscreen, tiled `Edges`), `Capabilities`, `Request` (move, resize, minimize, maximize, window menu, close) |
| `src/ui/platform/app_id.zig` | app ids (`valid`: a reverse DNS name, as the Desktop Entry spec names `.desktop` files); both backends' `setAppId` check with it |
| `src/ui/platform/cursor.zig` | `Cursor`: mouse cursor shapes, CSS names (cursor-shape-v1 values) |
| `src/ui/platform/key.zig`, `keysym_table.zig` | `Key` (named keys), `Mods`; keysym names → value and code point (table generated from X11's keysymdef.h), keysym → `Key` |
| `src/ui/platform/wayland/text_input.zig` | input methods via `zwp_text_input_v3`: enable/disable at the app's caret (`Window.setTextInput`), preedit and committed text applied on `done` as `preedit`/`text` events |
| `src/ui/platform/wayland/clipboard.zig` | copy/paste and drops from other apps via `wl_data_device` (enter/motion/leave/drop as `drag_*`/`drop` events, `acceptDrag`, the dropped data read through a pipe, `dropData`): our `wl_data_source` (writes text to `send` fds without blocking, the rest as they drain; destroyed sources kept until a `wl_display.sync`), offers and the selection (`receive` into a pipe, read in the background, `paste` event when in); `Window.setClipboard`/`readClipboard` |
| `src/ui/platform/wayland/xcursor.zig`, `files.zig` | cursor themes for compositors without cursor-shape-v1: XCursor files parsed defensively (`pick`: nearest size), CSS → X11 cursor names, theme lookup (`XCURSOR_THEME`/`SIZE`/`PATH`, XDG icon dirs, `Inherits=`), `load`; `files.read`: a whole small file, never blocking (Compose too) |
| `src/ui/platform/wayland/compose.zig` | Compose key sequences from the X11 Compose file (`$XCOMPOSEFILE`, `~/.XCompose`, the locale's; `include "%L"`), `Table.lookup` a key at a time; `Window.setComposeEnv` |
| `src/ui/platform/wayland/xkb.zig`, `keyboard.zig`, `dead_keys.zig` | minimal XKB keymap text parser (keycodes, types, symbols per group/level, modifier_map); `Keyboard`: wl_keyboard events → key and text events, modifiers, focus, key repeat, dead keys (accent table from Unicode compositions) |
| `src/ui/core/Ui.zig` | per-frame arena + `Frame` (draw list, `events`, `copy`/`paste` (via `Clipboard`, the window's), `text_area` (the caret, for input methods), `faces` (widgets' fonts, `Ui.faces`), `pointer`, `cursor`, `title`, `focused`, widget `id`/`pushId`/`state`/`interact`, `focus` (give a widget the keys from code), `targets`, `textRun`, `describe`/`beginNode`, layers: `pushLayer`/`popLayer` (`Layer` z: modal, popup, tooltip; own draw list and input regions, put over the base by `end`), `content` (the window less zui's title bar), `time_ms` (`Ui.clock_ms`: the headless clock or the system's) and `redraw_in` (a frame later; `run` waits with a timeout), `window` (decorations, state, capabilities), `window_request`), render, frame loop (`run`: a frame that took input is built again without it before it's shown (`actsOn`), zui's title bar and resize borders when the window is the app's to decorate (`Ui.title_bar`: auto or app); `frames_shown`, `last_frame`: the last shown frame's build, render and present times; `frame_times`, `stats` (`Stats`: frame time percentiles, cache sizes and hits, the app's `stats_hook`)), `wake` (from other threads) |
| `src/ui/core/drag.zig` | drag and drop: `Payload` (kind, bytes), `Drop`, `Drags` (the drag in progress, kept by `Ui`: armed past `threshold`, started, dropped, cancelled by Escape; drags from other apps with their data at the drop, `accepted` for the platform); `uris` reads a `text/uri-list` (file paths percent-decoded); `Frame.dragSource`, `dropTarget`, `dragged` |
| `src/ui/core/stats.zig` | performance numbers for `stats`: `FrameTimes` (the last 240 frames, nearest rank p50/p95/p99/max), `Counting` (an allocator counting bytes in use, peak, allocations: an app's per-area memory), `Hook` (what the app adds under `app`) |
| `src/ui/core/wake.zig` | `Waker`: `Ui.wake` from any thread asks the frame loop for a frame (atomic flag + eventfd the Wayland window's `wait` polls as `wake_fd`) |
| `src/ui/core/theme.zig` | `Theme`: tokens (colors by role, `border` at 3:1, `control`/`control_hover`/`on_accent` at 4.5:1, `invalid` at 4.5:1, spacing, radii, text sizes, `syntax`: a `TokenStyle` (color, bold, italic) per `Syntax` kind of code token, at 4.5:1), `dark`/`light` presets (WCAG contrast tested), `Theme.contrast`; `Ui.theme` → `Frame.theme`; swala picks with `theme` in config.json |
| `src/ui/core/scroll.zig` | `Scroll`: scroll offset (widget state), moved by the scroll events routed to its viewport, clamped; `begin`/`end` clip; scrollbars (`bars`: drag the thumb, press a drawn track to jump; an overlay bar, its track transparent, takes presses on its thumb only; described as `scrollbar` nodes) |
| `src/ui/core/id.zig`, `store.zig` | `Id`: stable widget IDs from `@src()`, a key and the parent scope; `Store`: per-widget state across frames, dropped when a frame doesn't build the widget (table rebuilt by `hash_map.compact` as removals pile up) |
| `src/ui/widgets/` | widgets, plain functions drawing into a rect (`widgets.zig` exports them as `zui.widgets`): `label.zig` (one line with an ellipsis, or wrapped; `content` for layout), `icon.zig` (a glyph), `image.zig` (contain/cover/fill), `separator.zig` (line, `spacer` layout node), `button.zig` (button, icon button; Space/Enter), `check.zig` (checkbox, switch, radio), `slider.zig` (slider: drag, arrows/Page/Home/End; progress bar), `pane.zig` (`split`: two panes and a draggable, focusable divider; `panel`; `statusBar`), `tabs.zig` (tab strip: click, arrows/Home/End, accent underline), `list.zig` (virtualized list: only rows in view built (`beginList`, `next`, `end`), press/arrows/Page/Home/End select (`Result.pressed`), Enter activates, selection kept in view; tree rows via `Row.disclosure` (indent, chevron, toggle; Right/Left expand/collapse); a range with `Options.anchor` (Shift+click, Shift+keys); rows wider than the list scroll sideways (`content_w`); rows dragged to new places with `Options.reorder` (`Result.moved`, a line where it lands)), `table.zig` (a header of `Column`s (fixed, fit, grow; min/max) over a list's rows: edges dragged to resize, titles clicked to sort (`Sort`, the caller sorts), `Selection` ranges, `Row.cell` clipped per column, horizontal scroll with the header; a `grid` of `row`s, `columnheader`s and `gridcell`s), `palette.zig` (command palette: a field over a list in a popup; fuzzy filter and sort, matched letters highlighted (`label` `highlight`), Up/Down/Enter from the field, focus given back on close; `fieldId` for `focusAfter`), `window.zig` (the window's own frame: `titleBar`, `dragArea` (drag moves, double click maximizes, right click opens the window menu), `windowControls` (minimize, maximize/restore, close; those the system supports), `resizeBorders`; `titleBarHeight`), `menu.zig` (a menu in a popup: items with shortcuts, checks, separators, disabled, a submenu (`Item.items`, one level: hover or Right/Enter opens it beside, Left/Escape closes it; `Pick`/`Choice.sub`); Up/Down/Home/End/Enter, takes focus and gives it back unless it went elsewhere (a click on another control, Tab, which close it); `contextMenu` (right click; the Menu key or Shift+F10 below the focused widget), `dropdown` (combobox), `menuBar` (hover and Left/Right switch menus; F10 or Alt alone put the keyboard on its titles, `&` mnemonics opened by Alt+letter, underlined while Alt is held; `Options.keys` off leaves those keys to the app)), `dialog.zig` (`beginDialog`/`endDialog`: modal layer, backdrop blocks and traps focus, first control focused, Escape closes the topmost popup or innermost dialog only (`Frame.escape_taken`), focus given back), `tooltip.zig` (after a hover delay via `redraw_in`, or after Tab focuses its widget (`Input.focus_by_key`), hidden on press, blur or Escape, or by a popup over the widget; its text is the widget's node `description` (`Frame.describeBy`); takes no input), `popup.zig` (`place` next to an anchor, flipped/slid to fit; `beginPopup`/`endPopup` in a popup layer, closed by Escape or a press outside), `number.zig` (number field: typed numbers clamped to min/max, Up/Down and the wheel step, text that isn't a number kept and marked `invalid`, formatted off the keyboard; a `spinbutton` node), `toast.zig` (`Toasts`: up to 4 messages in fixed buffers, `show`/`dismiss`; `toasts` draws them over the bottom right corner in a popup layer, gone after their time (`redraw_in`) or on Escape, an action button; `status` nodes), `text_input.zig` (single-line field: wheel scrolls when asked (`Options.scroll`), its id in `Result`; caret and selection by grapheme, word moves, clipboard, preedit and `text_area` for input methods, horizontal scroll), `text_area.zig` (multi-line: each paragraph shaped and wrapped on its own, cached, laid out per frame, a right-to-left paragraph from the right edge; Up/Down keep a goal x, Page Up/Down, line and text Home/End; Enter a newline, Ctrl+Enter `submitted`; vertical `Scroll` with a bar, the caret kept in view; read-only, max length, placeholder; undo/redo through a caller's `TextHistory`), `edit.zig` (shared by both: cluster and word moves, `clean` (line breaks kept or flattened), `TextHistory`: edits removed/put with the caret before, typing joined up to a space, `seal` on moves, `clear` when the caller changes the text), `common.zig` (keys sent to a widget (`sentTo`), activation, focus ring, control height, fixed `Content`); text in `Ui.faces`; `test_ui.zig`: test-only Ui with the bundled sans |
| `src/ui/media/inflate.zig` | `zui.media.inflate`: DEFLATE (`inflate`) and zlib (`zlib`: header, Adler-32) from scratch: stored, fixed and dynamic blocks, a 9-bit lookup table then bit-by-bit for long codes; output within a caller's `limit` (`error.TooLarge`: decompression bombs), malformed input an error (`Truncated`, `Malformed`), mutation-tested |
| `src/ui/media/png.zig` | `zui.media.png`: PNG decoder (every color type and depth 1–16, PLTE/tRNS, Adam7, the five filters, gAMA to sRGB, CRCs; unknown critical chunks `Unsupported`) → premultiplied `Image`; size capped (`Options.max_pixels`) before pixels are allocated; mutation-tested, checked by hand against ffmpeg |
| `src/ui/media/jpeg.zig`, `test_jpeg.zig` | `zui.media.jpeg`: JPEG decoder (baseline and progressive Huffman, any whole-multiple sampling, restart markers, 8/16-bit DQT, libjpeg's islow IDCT and YCbCr→RGB, chroma scaled up from sample centers, Adobe/RGB ids, Exif orientation (`Options.orient`); arithmetic, 12-bit, lossless and CMYK `Unsupported`; size and scans capped) → `Image`; where entropy data runs out the scan stops (the rest left as it was, as libjpeg does); test-only `test_jpeg.zig` writes the same coefficients as baseline or progressive (libjpeg's progression), and `testdata/jpeg/` holds ffmpeg files with zune-jpeg decodes |
| `src/ui/hash_map.zig` | `compact`: rebuild a std hash map without tombstones once removals outnumber entries (store, run cache); test-only `freeSlots` |
| `src/ui/core/input.zig` | `Input`: routes events to last frame's widget regions (topmost first): hover, press/click, active (held), focus (click, Tab/Shift+Tab), scroll targets, keys/text to the widget focused when each came; a region missing a sense passes to those beneath, unless it blocks (`Sense.block`: overlays hide what's beneath); `Sense.trap` keeps focus among the regions above it (a modal's backdrop), `topTrap`; `Sense.context` takes right presses (context menus) and nothing else, not even hover |
| `src/ui/core/layout.zig` | `Layout`: flexbox subset (row/column, padding, gap, fixed/fit/grow with min/max, main/cross align); `Content` leaves (wrapped text) sized width first, then their height at that width; nodes in an arena, `solve` (Clay's passes, no recursion), `rect` rounded to whole pixels |
| `src/ui/core/semantics.zig` | semantic tree: `Role` (WAI-ARIA), `State` (incl. `multiline`, `read_only`, `invalid`, `expanded`), `Node` (label, value, description, bounds, parent, depth), `Tree`; `write` dumps one node per line; built via `Frame.describe`/`beginNode`/`endNode`, kept in `Ui.semantics` |
| `src/ui/debug/Server.zig`, `server_test.zig` | debug server: JSON-RPC 2.0 over a Unix socket (0600), `screenshot`/`tree`/`click`/`type`/`key`/`scroll`/`wait_idle`/`stats`; polled by `Ui.run` (`Ui.debug`), wakes the window via `watch_fd`; an app turns it on (swala: `-Ddebug-server`) |
| `src/ui/debug/mcp.zig`, `mcp_main.zig`, `mcp_test.zig` | `zui-mcp`: MCP server on stdio exposing the debug server's methods as tools (`initialize`, `tools/list`, `tools/call` forwarded over the socket by `Socket`) |
| `tools/gen_grapheme.zig` | regenerates `text/grapheme_tables.zig` from the Unicode Character Database (download it, e.g. into `.scratch/ucd/`) |
| `tools/gen_keysyms.zig` | regenerates `platform/keysym_table.zig` from X11's `keysymdef.h` (`/usr/include/X11/keysymdef.h`) |
| `tools/gen_case.zig` | regenerates `text/case_tables.zig` from the UCD's `UnicodeData.txt` (e.g. in `.scratch/ucd/`) |
| `tools/gen_bidi.zig` | regenerates `text/bidi_tables.zig` from the UCD's `DerivedBidiClass.txt`, `BidiBrackets.txt` and `BidiMirroring.txt` (URLs in its header) |
| `tools/gen_category.zig` | regenerates `text/category_tables.zig` from the UCD's `UnicodeData.txt` (URL in its header) |
| `tools/gen_linebreak.zig` | regenerates `text/linebreak_tables.zig` from the UCD's `LineBreak.txt`, `EastAsianWidth.txt`, `emoji-data.txt` and `UnicodeData.txt` (URLs in its header) |
| `licenses/` | notices for the third-party data zui compiles in (Unicode, X11 keysyms); `build.zig` gathers them with the fonts' as the named path `licenses` for apps to install (`README.md`) |
| `test/consumer/` | an app built against zui as a package: `check.sh` (`zig init`, `zig fetch --save` of `git archive HEAD`, the guide's `build.zig`, `examples/hello.zig`, zui's notices installed from the named path `licenses` and checked; CI job `package`) |
| `CHANGELOG.md` | what changed per release (Keep a Changelog), generated from PR titles by the release PR |
| `tools/changelog.zig` | the changelog from the commits: `next` (main's first-parent log since the last tag → the next version's section in CHANGELOG.md, the version in build.zig.zon), `notes` (a version's section: release notes); tested in `zig build test` |
| `tools/release.sh`, `.github/workflows/release.yml`, `changes.yml` | on every push to main: `publish` (tag and release the zon's version if unreleased, after `test/consumer/check.sh`), `propose` (the release PR on `release/next`, in a worktree, with the change files gathered and deleted); on PRs: `check-pr` (a `!` title brings a change file); runs for real only in CI, `RELEASE_DRY_RUN=1` elsewhere |
| `.changes/` | change files: a PR's changelog text in place of its title (`README.md` says how) |
| `docs/` | `README.md` (points to the website, where the docs live), `handoff.md` (committed), `releasing.md` (how to cut a release); `docs/superpowers/` holds local specs and plans (gitignored, never commit) |
| `.scratch/` | local research and throwaway experiments (gitignored, never commit). Research is refined into `docs/` |

Planned layers (see the [Design](https://forinda.github.io/z-ui-website/design) page): platform → software renderer + draw list → font engine → text layout → UI core →
widgets. Each lives under `src/ui/<layer>/`.

## Rules

- **From scratch.** No third-party dependencies, no libc: zui calls the OS itself. It must also work inside apps
  that link libc (swala does, for tree-sitter), so nothing in zui depends on whether libc is linked; its tests run
  without it. Linking OS-provided interfaces (syscalls, Win32, Cocoa) is fine; C libraries that do the work for us
  (libwayland, xkbcommon, FreeType, HarfBuzz, SDL) are not. Adding any dependency is a deliberate change discussed in an
  issue first.
- **A UI kit, not an editor.** zui holds what any app could use; editor features live in swala. When swala needs
  something from zui, it comes as a general piece (a widget, a text API), not editor code in the kit.
- **Seams only where backends differ.** Interfaces exist only for the platform backend and the renderer backend.
  Everything else is concrete types and plain functions. A widget is a function.
- **Draw list is the boundary.** Widgets and layout produce a flat draw list; renderers consume it. Nothing above the
  renderer touches pixels or GPU APIs.
- **Untrusted input is parsed defensively.** Font files, images, text, clipboard and drag-and-drop data, and
  compositor messages are bounds-checked: malformed input returns an error, never reads out of bounds or panics.
- **Tests first.** Write the failing test, watch it fail, then implement. Bug fixes start with a reproducing test.
  Platform behavior that can't run in CI is verified by hand on a real system and said so in the PR.
- **Docs change with the code.** The docs live in [forinda/z-ui-website](https://github.com/forinda/z-ui-website)
  ([Writing docs](https://forinda.github.io/z-ui-website/guide/writing-docs)). A change to behavior, a design decision or what is built (the Features
  page) comes with a website pull request; the two link each other.
- **Changelog.** A PR's line in the changelog is its change file (`.changes/<name>.md`, optional) or else its
  title, gathered at release (`tools/changelog.zig`). Titles are conventional commits written for app authors; one
  that breaks apps has a `!` and must add a change file saying what to write instead (CI: `changes.yml`). Nothing
  to add to `CHANGELOG.md` by hand; a note on a whole release can go under `[Unreleased]`. Releases:
  `docs/releasing.md`.
- **Explain as you go.** This codebase is also for learning: every file starts with a `//!` header saying what it does
  and linking the spec it follows (Wayland protocol, OpenType, Unicode annexes). Public declarations get `///` docs.
- **Logging.** zui logs through `std.log.scoped(.<layer>)` (`wayland`, `font`, `text`, `render`, `core`) and picks
  each message's severity; the app picks which levels are shown and where they go (swala: `SWALA_LOG`).
- **Keep it small.** Deliberate shortcuts get a `ponytail:` comment naming the limit and the upgrade path.
- **Code style:** file layout, naming, doc comments, errors and tests follow
  [CONTRIBUTING.md § Code style](CONTRIBUTING.md#code-style).

## Work tracking

Epics (label `epic`) hold stories (label `story`) as sub-issues; every story belongs to one milestone (zui v0.1.0: usable on Linux, then zui v1.0: ships on Linux, Windows and
macOS; M1–M5 are the history). Editor issues go to forinda/swala. One branch and one PR per story: `<issue>-short-name`, PR body says `Closes #<issue>`.

## Commits and PRs

Conventional commits with a scope (`feat(wayland):`, `fix(font):`, `docs:`, `test:`…). AI attribution lines
(`Co-Authored-By`, "Generated with") are fine.
