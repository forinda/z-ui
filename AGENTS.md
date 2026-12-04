# AGENTS.md

Guidance for AI agents (and humans) working in this repo.

## What this is

z-ui is a desktop UI framework (zui) written in Zig from the ground up, plus swala, the code editor that drives it.
Everything talks directly to the OS: the Wayland wire protocol over a Unix socket (no libwayland), Win32, Cocoa via
the Objective-C runtime. Pixels come from our own software renderer; text from our own font engine.
Docs live on the website, https://forinda.github.io/z-ui-website/ (repo [forinda/z-ui-website](https://github.com/forinda/z-ui-website)):
[Design](https://forinda.github.io/z-ui-website/design). Plan: [Roadmap](https://forinda.github.io/z-ui-website/design/roadmap) and the GitHub milestones; [Features](https://forinda.github.io/z-ui-website/design/features) says
what is built.
Status: pre-alpha, nothing stable.

## Commands

Zig 0.17 only. No other tools or system libraries.

```sh
zig build test                        # all tests (zui + swala)
zig build run                         # run swala
zig build run -Ddebug-server          # swala with the debug server (https://forinda.github.io/z-ui-website/how-it-works/debug-server)
zig build hello                       # run an example (examples/<name>.zig)
zig build bench                       # benchmarks (release build): JSON lines on stdout, a table on stderr
zig fmt src tools examples build.zig  # format; CI checks with --check
zig build docs                        # API reference (autodoc) in zig-out/docs; published at https://forinda.github.io/z-ui/
```

Run `zig fmt --check src tools examples build.zig` and `zig build test` before calling work done.

## Layout

| Path | What |
|---|---|
| `build.zig` | module `zui` (`src/ui/root.zig`, exported to package consumers) and executable `swala` (`src/editor/main.zig`, with tree-sitter from `vendor/` and libc: `addTreeSitter`) |
| `examples/` | small apps on zui, each `zig build <name>` and tested with the rest (`example_names` in `build.zig`): `hello.zig` (a label and a button counting clicks; the getting started guide shows it whole, keep the two in step), `todo.zig` (text field, Enter/button to add, a checkbox per item, status bar), `widgets.zig` (every widget: split, panels, tabs, popup menu, controls, theme switch, a file tree list); the website's Examples page shows them (screenshots from headless frames) |
| `src/ui/root.zig` | zui's public surface; its `test {}` block pulls in every file's tests |
| `src/ui/platform/wayland/wire.zig` | wire format: `Writer` (encode), `Reader` (decode), `Header`, `Fixed` |
| `src/ui/platform/wayland/Connection.zig` | socket path, connect, `request` (tuple args), `send` with fds, `receive`, `nextMessage`, `takeFd`, object ids |
| `src/ui/platform/wayland/Window.zig` | registry + globals, `wl_surface` with `xdg_toplevel` role, configure/ack, ping/pong, close; events (`nextEvent`, `inject`); seat + pointer + keyboard (`wl_keyboard`, repeat deadline in `wait`) (motion, buttons, scroll gathered per `wl_pointer.frame`); cursor shapes (cursor-shape-v1, `setCursor`); `frame`/`present` (damage area), `requestFrame` via a double-buffered `wl_shm` memfd pool (ARGB8888), frame callbacks + `wait` (poll), HiDPI (fractional scale + viewport, integer fallback; `width`/`height` logical, `Frame` in pixels); tests use a threaded fake compositor |
| `src/ui/platform/headless/Window.zig` | window with no screen: frames drawn into memory it keeps (`bitmap`), input from `inject`; pastes held and released (`holdPaste`, `releasePaste`) like a background read; a clock stepped by `advance` (key repeat via `pressKey`, frame callbacks every `frame_ms`), `wait` closes when nothing more is due; same methods `Ui.run` uses (the platform seam: `run` takes `window: anytype`) |
| `src/ui/render/color.zig` | `Color` (straight sRGB `u8`, `hex`/`hexa`), sRGB ⇄ linear tables (`decode`, `encode`) |
| `src/ui/render/Bitmap.zig` | CPU pixel buffer (premultiplied ARGB8888, same layout as `Window.Frame`): `clear`, `blend` (source-over in linear light), `fillRect`, `blendMask`, `view` (clipping) |
| `src/ui/render/Rasterizer.zig` | signed-area coverage rasterizer: paths (lines, quadratics) → per-pixel coverage |
| `src/ui/render/DrawList.zig` | flat list of draw commands (`rect`/`border` with per-corner `Radii`, `shadow`, `line`, `image` scaled into a rect, `glyph`, `push_clip`/`pop_clip`) in pixels; the boundary between widgets and renderers |
| `src/ui/render/software.zig` | CPU renderer: `render`/`renderArea` draw a draw list into a `Bitmap` (shapes via the rasterizer, shadows per pixel, scaled images, glyphs via `GlyphCache`, clip stack) |
| `src/ui/render/damage.zig` | dirty rectangles: `diff` two draw lists → a damaged `Region` (up to 4 `Area`s, cheap merges), `bounds` per command; `Tracker`: per-buffer damage for double buffering; `present` takes the areas |
| `src/ui/render/png.zig`, `golden.zig` | PNG writer/reader (stored deflate, RGBA8); test-only `golden.expectMatches` against `render/testdata/golden/*.png` |
| `src/ui/font/Font.zig` | OpenType/TrueType parsing: table directory, `.ttc` faces, head/hhea/maxp/hmtx, cmap 4/12, glyf/loca outlines (simple + composite), `post` fixed pitch |
| `src/ui/font/names.zig` | family/style names from the `name` table |
| `src/ui/font/kern.zig` | kerning between two glyphs: GPOS `kern` feature pair lookups (formats 1 and 2, extensions), else the `kern` table (format 0); `measure`/`run` apply it within one face, never in fixed-pitch fonts |
| `src/ui/font/gsub.zig`, `otl.zig` | glyph substitution: GSUB lookups 1, 2, 4, 5, 6, 7, 8 (ligatures, contextual alternates, code ligatures) over a glyph buffer, default features for latn/DFLT, GDEF lookup flags, bounded; `otl.zig`: coverage and class tables shared with kerning |
| `src/ui/font/cff.zig` | CFF and CFF2 outlines (`.otf`): INDEX/DICT parsing, CID fonts (FDSelect), a Type 2 charstring interpreter (subrs, hints skipped, flex, CFF2 `blend` at the default instance), `Quadratics` splits cubics into quadratics for the rasterizer |
| `src/ui/font/rasterize.zig`, `GlyphCache.zig` | glyph outline → coverage mask; cache keyed by (font, glyph, size in 1/64 px, quarter-pixel x), cleared when over budget |
| `src/ui/font/discovery.zig` | system font scan (XDG dirs, partial reads), catalog, font setting → fallback list (`resolve`), `load` |
| `src/ui/font/bundled.zig`, `bundled/` | embedded JetBrains Mono + Inter (OFL 1.1, licenses beside them) |
| `src/ui/font/test_font.zig` | test-only: builds TrueType fonts and `.ttc` collections in memory |
| `src/ui/text/utf8.zig`, `grapheme.zig` | never-failing UTF-8 decode; grapheme clusters (UAX #29, Unicode 17), tables in `grapheme_tables.zig`, checked against `testdata/GraphemeBreakTest.txt` |
| `src/ui/text/bidi.zig` | bidirectional text (UAX #9 rev 52, Unicode 17): `resolve` (embedding levels, a paragraph per separator (P1): explicit embeddings and isolates, weak types, paired brackets, neutrals, L1), `reorder` (L2 visual order), `mirrored` (L4); tables in `bidi_tables.zig`, checked against `testdata/BidiCharacterTest.txt.gz` |
| `src/ui/text/linebreak.zig` | line break opportunities (UAX #14 rev 55, Unicode 17, rules LB1–LB31, no tailoring): `Iterator` of `Break`s (byte offset, mandatory); tables in `linebreak_tables.zig`, checked against `testdata/LineBreakTest.txt` |
| `src/ui/text/case.zig` | `upper`/`lower`: simple case mappings (Unicode 17, all scripts), `isSmall`/`isCapital`, tables in `case_tables.zig`; keymaps use them for Caps Lock and alphabetic keys (checked against xkbcommon on real keymaps in `platform/wayland/testdata/`) |
| `src/ui/text/category.zig` | general categories (`of`, `ranges`; Unicode 17), tables in `category_tables.zig`; what a regex's `\p{..}`, `\d`, `\w` are made of |
| `src/ui/text/measure.zig` | line metrics (`lineMetricsFor`: with the fallback faces a text uses), text width, text → glyph commands with per-code-point font fallback (`Face` list), kerned (`kern`) |
| `src/ui/text/run.zig` | shaped runs: `shape` (glyphs with font, x, advance, source byte; each face's stretch through GSUB unless `Face.ligatures` is off; bidi levels per glyph, paragraph direction from the text or the caller (`base`), mirrored brackets, kerned as shown, x in visual order, `rtl`), `draw`, `drawSpan` (only glyphs within an x span), `drawColored` (each glyph in the color of the byte range holding it); `Cache` keyed by text/size/faces, dropped when a frame doesn't use them (`Frame.textRun`) |
| `src/ui/text/hit.zig` | hit testing on a run: `caretX` (byte → x), `hit` (x → nearest caret byte), `selection` (span between carets); places at grapheme cluster boundaries, a ligature's width split between the clusters it covers; right-to-left clusters lead at their right edge, `carets` (two places at a direction change), `hit` gives a `Place` (byte and which edge) that `caretAt` draws, `selection` as several spans |
| `src/ui/text/fuzzy.zig` | fuzzy matching after fzy: `score` (subsequence, case-insensitive, word starts and runs score high; two DP rows, no allocation), `positions` (byte offsets of the best placement); greedy past 512 code points |
| `src/ui/text/wrap.zig` | `wrap`: a shaped run into `Line`s no wider than a width (greedy at break opportunities, trailing spaces hang, newlines end lines, emergency breaks between grapheme clusters) |
| `src/ui/platform/event.zig` | `Event` (pointer, scroll, key, text, preedit, resize, close, paste; pixels), `Area` (caret for input methods) every backend produces, and the window's `Queue`; injected events use the same queue |
| `src/ui/platform/cursor.zig` | `Cursor`: mouse cursor shapes, CSS names (cursor-shape-v1 values) |
| `src/ui/platform/key.zig`, `keysym_table.zig` | `Key` (named keys), `Mods`; keysym names → value and code point (table generated from X11's keysymdef.h), keysym → `Key` |
| `src/ui/platform/wayland/text_input.zig` | input methods via `zwp_text_input_v3`: enable/disable at the app's caret (`Window.setTextInput`), preedit and committed text applied on `done` as `preedit`/`text` events |
| `src/ui/platform/wayland/clipboard.zig` | copy/paste via `wl_data_device`: our `wl_data_source` (writes text to `send` fds without blocking, the rest as they drain; destroyed sources kept until a `wl_display.sync`), offers and the selection (`receive` into a pipe, read in the background, `paste` event when in); `Window.setClipboard`/`readClipboard` |
| `src/ui/platform/wayland/compose.zig` | Compose key sequences from the X11 Compose file (`$XCOMPOSEFILE`, `~/.XCompose`, the locale's; `include "%L"`), `Table.lookup` a key at a time; `Window.setComposeEnv` |
| `src/ui/platform/wayland/xkb.zig`, `keyboard.zig`, `dead_keys.zig` | minimal XKB keymap text parser (keycodes, types, symbols per group/level, modifier_map); `Keyboard`: wl_keyboard events → key and text events, modifiers, focus, key repeat, dead keys (accent table from Unicode compositions) |
| `src/ui/core/Ui.zig` | per-frame arena + `Frame` (draw list, `events`, `copy`/`paste` (via `Clipboard`, the window's), `text_area` (the caret, for input methods), `faces` (widgets' fonts, `Ui.faces`), `pointer`, `cursor`, `title`, `focused`, widget `id`/`pushId`/`state`/`interact`, `focus` (give a widget the keys from code), `targets`, `textRun`, `describe`/`beginNode`, layers: `pushLayer`/`popLayer` (`Layer` z: popup, tooltip; own draw list and input regions, put over the base by `end`)), render, frame loop (`run`; `frames_shown`, `last_frame`: the last shown frame's build, render and present times), `wake` (from other threads) |
| `src/ui/core/wake.zig` | `Waker`: `Ui.wake` from any thread asks the frame loop for a frame (atomic flag + eventfd the Wayland window's `wait` polls as `wake_fd`) |
| `src/ui/core/theme.zig` | `Theme`: tokens (colors by role, `border` at 3:1, `control`/`control_hover`/`on_accent` at 4.5:1, spacing, radii, text sizes, `syntax`: a `TokenStyle` (color, bold, italic) per `Syntax` kind of code token, at 4.5:1), `dark`/`light` presets (WCAG contrast tested), `Theme.contrast`; `Ui.theme` → `Frame.theme`; swala picks with `theme` in config.json |
| `src/ui/core/scroll.zig` | `Scroll`: scroll offset (widget state), moved by the scroll events routed to its viewport, clamped; `begin`/`end` clip; scrollbars (`bars`: drag the thumb, press a drawn track to jump; an overlay bar, its track transparent, takes presses on its thumb only; described as `scrollbar` nodes) |
| `src/ui/core/id.zig`, `store.zig` | `Id`: stable widget IDs from `@src()`, a key and the parent scope; `Store`: per-widget state across frames, dropped when a frame doesn't build the widget (table rebuilt by `hash_map.compact` as removals pile up) |
| `src/ui/widgets/` | widgets, plain functions drawing into a rect (`widgets.zig` exports them as `zui.widgets`): `label.zig` (one line with an ellipsis, or wrapped; `content` for layout), `icon.zig` (a glyph), `image.zig` (contain/cover/fill), `separator.zig` (line, `spacer` layout node), `button.zig` (button, icon button; Space/Enter), `check.zig` (checkbox, switch, radio), `slider.zig` (slider: drag, arrows/Page/Home/End; progress bar), `pane.zig` (`split`: two panes and a draggable, focusable divider; `panel`; `statusBar`), `tabs.zig` (tab strip: click, arrows/Home/End, accent underline), `list.zig` (virtualized list: only rows in view built (`beginList`, `next`, `end`), press/arrows/Page/Home/End select (`Result.pressed`), Enter activates, selection kept in view; tree rows via `Row.disclosure` (indent, chevron, toggle; Right/Left expand/collapse)), `palette.zig` (command palette: a field over a list in a popup; fuzzy filter and sort, matched letters highlighted (`label` `highlight`), Up/Down/Enter from the field, focus given back on close; `fieldId` for `focusAfter`), `popup.zig` (`place` next to an anchor, flipped/slid to fit; `beginPopup`/`endPopup` in a popup layer, closed by Escape or a press outside), `text_input.zig` (single-line field: caret and selection by grapheme, word moves, clipboard, preedit and `text_area` for input methods, horizontal scroll), `common.zig` (keys sent to a widget (`sentTo`), activation, focus ring, control height, fixed `Content`); text in `Ui.faces`; `test_ui.zig`: test-only Ui with the bundled sans |
| `src/ui/hash_map.zig` | `compact`: rebuild a std hash map without tombstones once removals outnumber entries (store, run cache); test-only `freeSlots` |
| `src/ui/core/input.zig` | `Input`: routes events to last frame's widget regions (topmost first): hover, press/click, active (held), focus (click, Tab/Shift+Tab), scroll targets, keys/text to the widget focused when each came; a region missing a sense passes to those beneath, unless it blocks (`Sense.block`: overlays hide what's beneath) |
| `src/ui/core/layout.zig` | `Layout`: flexbox subset (row/column, padding, gap, fixed/fit/grow with min/max, main/cross align); `Content` leaves (wrapped text) sized width first, then their height at that width; nodes in an arena, `solve` (Clay's passes, no recursion), `rect` rounded to whole pixels |
| `src/ui/core/semantics.zig` | semantic tree: `Role` (WAI-ARIA), `State`, `Node` (label, value, bounds, parent, depth), `Tree`; `write` dumps one node per line; built via `Frame.describe`/`beginNode`/`endNode`, kept in `Ui.semantics` |
| `src/ui/debug/Server.zig`, `server_test.zig` | debug server: JSON-RPC 2.0 over a Unix socket (0600), `screenshot`/`tree`/`click`/`type`/`key`/`scroll`/`wait_idle`; polled by `Ui.run` (`Ui.debug`), wakes the window via `watch_fd`; swala with `-Ddebug-server` |
| `src/ui/debug/mcp.zig`, `mcp_main.zig`, `mcp_test.zig` | `zui-mcp`: MCP server on stdio exposing the debug server's methods as tools (`initialize`, `tools/list`, `tools/call` forwarded over the socket by `Socket`) |
| `tools/gen_grapheme.zig` | regenerates `text/grapheme_tables.zig` from the Unicode Character Database (download it, e.g. into `.scratch/ucd/`) |
| `tools/gen_keysyms.zig` | regenerates `platform/keysym_table.zig` from X11's `keysymdef.h` (`/usr/include/X11/keysymdef.h`) |
| `tools/gen_case.zig` | regenerates `text/case_tables.zig` from the UCD's `UnicodeData.txt` (e.g. in `.scratch/ucd/`) |
| `tools/gen_bidi.zig` | regenerates `text/bidi_tables.zig` from the UCD's `DerivedBidiClass.txt`, `BidiBrackets.txt` and `BidiMirroring.txt` (URLs in its header) |
| `tools/gen_category.zig` | regenerates `text/category_tables.zig` from the UCD's `UnicodeData.txt` (URL in its header) |
| `tools/gen_fold.zig` | regenerates `src/editor/regex/fold_tables.zig` from the UCD's `CaseFolding.txt` (statuses C and S; URL in its header) |
| `tools/gen_linebreak.zig` | regenerates `text/linebreak_tables.zig` from the UCD's `LineBreak.txt`, `EastAsianWidth.txt`, `emoji-data.txt` and `UnicodeData.txt` (URLs in its header) |
| `src/editor/bench/`, `bench_main.zig` | `zig build bench`: `stats.zig` (median, min, max, spread as median absolute deviation; a JSON line per result), `suite.zig` (`Bench`: frames after typing and scrolling on 1 MB/100 MB/1 GB files, startup, heap per open file, find MB/s, project search over a tree, reparse after an edit; generated inputs kept in `.zig-cache/bench`; self-checks that each did its work; `tiny` scale in tests), `bench_main.zig` (the exe, always ReleaseFast: `--filter`, `--samples`, `--warmup`, `--dir`, `--tiny`) |
| `src/editor/project/` | project search: `glob.zig` (gitignore-style globs: `*`, `?`, `[..]`, `**`, linear), `ignore.zig` (`Rules`: .gitignore lines scoped to their folder, negation, last match wins), `walk.zig` (the files to search: ignore files read per folder, hidden files, `.git` and links skipped, include/exclude globs, sorted), `search.zig` (`Search`: a coordinator thread walks, workers search files (open buffers as they are), results polled per frame, capped, stopped by a newer search; each file's `Version`: the buffer's op count or the file's `Document.Disk`), `replace.zig` (`apply`: a finished search's matches replaced per file in one step through `Files`, files changed since refused, clean files saved) |
| `src/editor/regex/` | swala's regex engine, a search linear in the text (iterating every match can be quadratic: `ponytail:` in `Regex.zig`): `syntax.zig` (parser: Perl classes, `\p{..}`, groups, lazy and counted repetition, flags `imsx`; backreferences and lookaround refused with an error naming them; bounded), `class.zig` (code point sets, case closing by simple case folding, orbits in `fold_tables.zig`), `compile.zig` (Thompson program), `pike.zig` (Pike VM with captures, explicit stack), `literals.zig` (prefix prefilter, required literal), `input.zig` (haystacks in pieces: `Bytes`, `Pieces`, a rope; UTF-8 across pieces), `Regex.zig` (`compile`, `Matcher.find`/`group`/`iterator`, `Options.stop`: a flag that ends a search early, checked by the VM and every scan for literals (at least once a MiB); tests: a span table also run over 1-byte pieces, random patterns checked against a backtracking reference) |
| `src/editor/syntax/` | syntax trees: `tree_sitter.zig` (binding to the vendored C runtime: `Parser` reading any `len`/`leafAt` text in place (the rope), UTF-8 only, 4 GiB limit; `Tree`, `Node`, `Query` with a `Diagnostic`, `QueryCursor` (byte range, captures); `memory`: tree-sitter's allocator hooked to count bytes in use; grammars compiled in: JSON, Zig, Markdown (block and inline), their `highlights_*`/`injections_*`; `Parser.setIncludedRanges` for embedded languages; the raw API as `c`); `Syntax.zig`: a buffer's tree kept in step with its op log (`update`: each op as a `Tree.edit`, reparse with the edited tree, report the changed ranges and the edited text); `Background.zig`: that tree parsed on a worker thread per document (`submit` ops and a snapshot, never waiting; a newer submit cancels the parse through the progress check; `take` the published tree and changed ranges; `done` calls `Ui.wake`; limits: `max_bytes` cap and `budget_ms` per parse, after which it gives up (`gaveUp`), crash flags raised around each parse); `lexer.zig`: a per-language lexer (comments, strings, numbers, Markdown headings and code spans), one line at a time, for when tree-sitter isn't used (`Highlights.useLexer`); `crash.zig`: crash flags per language in the state dir (`crashed-<language>-<pid>`, up while parsing; a flag left by a process that's gone turns that grammar off at the next start; `Names.install`: SIGINT/SIGTERM/SIGHUP remove ours), `stateDir`; `highlight.zig`: `Highlighter` (a highlights.scm over a byte range: predicates `#eq?`/`#match?`/`#any-of?` and `#not-` forms evaluated here with our regex, others leave their pattern out; overlapping captures: the smaller node wins, then the pattern written first), captures styled by the theme (resolved once per capture: `Highlighter.styles`), `Highlights` (spans per line for the view, cached until the tree or text changes, old spans moved through edits the tree hasn't seen; injections parsed lazily for what shows, over their content's bytes, painted over the host), `Set` (each language's highlighter and parser, made on first use), `#lua-match?` translated to our regex; `languages.zig`: the grammars swala has, `detect` (extension, else a `#!` line or Emacs/Vim modeline), `byName` (injections, fenced code info strings) |
| `src/editor/` | swala (`main.zig`; `log.zig`: `SWALA_LOG` filter and log lines; `config.zig`: config.json (font, theme, `Options`: tab width and line numbers, per-language tab width, `file_types`), `set_option`; `jsonc.zig`: lenient JSON (comments, trailing commas) with line:column errors; `commands.zig`: the command registry (every command's name, description and JSON Schema of its arguments, `list_json` built at compile time from `Editor.Command`; `run` as any author; `no_args`: the commands the palette offers); `remote.zig`: `swala --remote`, JSON-RPC over a Unix socket in `$XDG_RUNTIME_DIR` (`list_commands`, `run_command`: a command's JSON result or a failure, `Reply`), served on a thread, commands run while no frame is built; `files.zig`: the files open (`Files`: each a Document with its highlighting and parse, opened once, kept; `find`, `open`), `View.show` puts one in the window; `project_panel.zig`: project search below the text (Ctrl+Shift+F: query, options, file globs, replacement with a preview per row, Replace all; results as a list, Enter opens the file at the match; `search_project`, `project_results`, `replace_project`); `watch.zig`: a thread polling a file's mtime, waking the UI on change (config.json reloads); `theme.zig`: swala's `Theme` (zui's plus a theme file's capture names), `resolve` (capture name → style by longest dotted prefix, aliases like `boolean` → constant), `load` (JSON theme files: `inherits`, `palette`, `ui`, `syntax`; read defensively), `pick` (config.json's `theme`), `themesDir`; `lines.zig`: lines of the rope by number or estimate, visible lines and columns for drawing only what shows; `rope.zig`: immutable balanced tree over owned or mapped (`mmap`) text, snapshots shared across threads (atomic counts), newlines counted in the background (a `Done` callback when finished), snapshots, `save` via temp file + rename; `mapped.zig`: file mappings that survive other programs truncating the file (SIGBUS handler maps zeros over the fault); `Buffer.zig`: edits as operations (author, replica, Lamport clock), anchors, undo/redo per author; `selection.zig`: cursors and selections, multi-cursor, moves by grapheme and column, typing as one undo step; `Editor.zig`: headless core, per-author selections, named `Command`s, JSON for agents; `find.zig`: find queries (literal, whole word, case, regex) compiled to our regex, replacement templates (`$1`, `${name}`), `Finder` (matches kept through edits, searched again on a worker thread over a rope snapshot, stopped by a newer query or edit); `find_bar.zig`: the find bar above the text (Ctrl+F, Ctrl+H: query, options, count, replace one/all; keys in its fields); `Document.zig`: an Editor over a file, save (refuses files changed on disk), modified state via `Buffer.mark`; `keymap.zig`: key strokes and chords bound to actions (commands, save, `set_option`), `Keymap.default` (Ctrl+Shift+P: `open_palette`), `shortcut` (a command's keys as text), keymap.json layered over it (`load`, `apply`: bad bindings reported and left out, reloaded on change); `view.zig`: the window's view of the Editor: lines, carets, selections, keys and clicks as commands; syntax colors from `View.syntax`; lines with right-to-left text laid out whole (one run, tab stops kept) and hit-tested with `zui.hit`); leaves for its own repo once ready |
| `vendor/` | third-party code swala builds from source (tree-sitter's runtime, grammars); `README.md` lists versions, licenses and how to update; never imported by zui |
| `docs/` | `README.md` (points to the website, where the docs live), `handoff.md` (committed); `docs/superpowers/` holds local specs and plans (gitignored, never commit) |
| `.scratch/` | local research and throwaway experiments (gitignored, never commit). Research is refined into `docs/` |

Planned layers (see the [Design](https://forinda.github.io/z-ui-website/design) page): platform → software renderer + draw list → font engine → text layout → UI core →
widgets. Each lives under `src/ui/<layer>/`.

## Rules

- **From scratch.** No third-party dependencies. The one exception is tree-sitter, for swala only (decided in #251):
  its C runtime and grammars are vendored in `vendor/` (see its README) and built by `build.zig`, which links libc
  into swala and nothing else (swala then links the system libc dynamically; zui, compiled into it, must not
  depend on whether libc is linked: its tests run without it). zui stays dependency-free and libc-free. Linking
  OS-provided interfaces (syscalls, Win32, Cocoa) is fine; C libraries that do the work for us (libwayland, xkbcommon,
  FreeType, HarfBuzz, SDL) are not. Adding any dependency is a deliberate change discussed in an issue first.
- **zui never imports swala.** Nothing under `src/ui/` imports `src/editor/`. swala moves to its own repo and depends
  on zui as a package.
- **Seams only where backends differ.** Interfaces exist only for the platform backend and the renderer backend.
  Everything else is concrete types and plain functions. A widget is a function.
- **Draw list is the boundary.** Widgets and layout produce a flat draw list; renderers consume it. Nothing above the
  renderer touches pixels or GPU APIs.
- **Untrusted input is parsed defensively.** Font files, files opened in swala, clipboard and drag-and-drop data, and
  compositor messages are bounds-checked: malformed input returns an error, never reads out of bounds or panics.
- **Editor foundations for AI and collaboration** (Design page): buffer edits are operations with an author and replica
  id, positions are anchors, every action is a named command, the editor core runs headless.
- **Tests first.** Write the failing test, watch it fail, then implement. Bug fixes start with a reproducing test.
  Platform behavior that can't run in CI is verified by hand on a real system and said so in the PR.
- **Docs change with the code.** The docs live in [forinda/z-ui-website](https://github.com/forinda/z-ui-website)
  ([Writing docs](https://forinda.github.io/z-ui-website/guide/writing-docs)). A change to behavior, a design decision or what is built (the Features
  page) comes with a website pull request; the two link each other.
- **Explain as you go.** This codebase is also for learning: every file starts with a `//!` header saying what it does
  and linking the spec it follows (Wayland protocol, OpenType, Unicode annexes). Public declarations get `///` docs.
- **Logging.** zui logs through `std.log.scoped(.<layer>)` (`wayland`, `font`, `text`, `render`, `core`) and picks
  each message's severity; the app picks which levels are shown and where they go (swala: `SWALA_LOG`,
  `SWALA_LOG_FILE`, see `src/editor/log.zig`).
- **Keep it small.** Deliberate shortcuts get a `ponytail:` comment naming the limit and the upgrade path.
- **Code style:** file layout, naming, doc comments, errors and tests follow
  [CONTRIBUTING.md § Code style](CONTRIBUTING.md#code-style).

## Work tracking

Epics (label `epic`) hold stories (label `story`) as sub-issues; every story belongs to one milestone (M1 Show a
file → M6 Cross-platform). One branch and one PR per story: `<issue>-short-name`, PR body says `Closes #<issue>`.

## Commits and PRs

Conventional commits with a scope (`feat(wayland):`, `fix(font):`, `docs:`, `test:`…). AI attribution lines
(`Co-Authored-By`, "Generated with") are fine.
