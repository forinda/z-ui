# Handoff

Where the project stands and how to pick it up. Updated 2026-12-03, when M1 closed.

> **2026-12-05:** swala moved to its own repository, [forinda/swala](https://github.com/forinda/swala) (#322), with
> its history and open issues; zui's plan is the zui v0.1.0 and v1.0 milestones. What this file says about swala is
> history.
Read [AGENTS.md](../AGENTS.md), [Design](https://forinda.github.io/z-ui-website/design), [Roadmap](https://forinda.github.io/z-ui-website/design/roadmap) and
[How it works](https://forinda.github.io/z-ui-website/how-it-works) first; this file covers what they don't: current state, open threads, and the
things that bit us.

## State

M1 "Show a file" is closed. `zig build run -- <file>` opens a Wayland window showing the file read-only with line
numbers, rendered by our own rasterizer from a TrueType font parsed by our own font engine. Idle CPU is zero; a full
1600×1000 frame of code renders in about 3 ms. 133 tests pass on Linux, Windows and macOS.

Since the M1 stack (#114 → #117): golden-image tests (#26), bundled JetBrains Mono + Inter (#36), system font
discovery with a VS Code style fallback list and per-character fallback (#35), code style in CONTRIBUTING (#5),
how-it-works notes per layer (#82), and two untrusted-input fixes (#126 Wayland message sizes, #127 font panics).

## Layers as built

```
swala (src/editor/main.zig)       file view: gutter, tabs, theme; config.json (font fallback list, theme, tab width)
core/Ui.zig                       Frame (arena + draw list), render, run loop
text/   utf8, grapheme, measure   never-failing decode, UAX #29, widths, text → glyph commands, font fallback
render/ DrawList, software        commands in pixels; CPU renderer with clip stack
        Rasterizer, Bitmap, color signed-area coverage; premultiplied ARGB; sRGB-correct blending
        png, golden               golden-image tests (testdata/golden/*.png)
font/   Font, names, rasterize,   OpenType tables, .ttc faces, glyf outlines; outline → mask; cache keyed by
        GlyphCache                (font, glyph, size in 1/64 px, quarter-pixel x)
        discovery, bundled        XDG font scan, setting → fallback list, load; embedded OFL fonts
platform/wayland/                 wire, Connection, Window (Linux only)
tools/gen_grapheme.zig            regenerates text/grapheme_tables.zig from the UCD
```

Public API exported from `src/ui/root.zig`: `Ui`, `DrawList`, `Color`, `Font`, `fonts` (`mono`, `sans`, `discovery`,
`names`), `text`, `wayland`.

## Next: M2 "Scroll and cursor"

Stories in the milestone: pointer (#11) and keyboard (#12, XKB keymap parsing from scratch) input, cursor shapes
(#14), input as data (#96), layout engine (#47), stable widget ids (#45), scroll containers (#48), input routing and
focus (#50), scrollbar (#57), virtualized lines (#64), hit testing (#41, x ↔ cluster: not built; `text/grapheme.zig`
is ready but unused), shaped run cache (#39), rounded rect borders (#22), dirty rectangles (#25), semantic tree
(#97), headless backend (#98), logging (#122) and debug instrumentation (#123).

Smaller open bugs found while writing the notes: #131–#136 (no milestone).

User preferences for this repo: fonts are set as an ordered fallback list (family names, paths, generics); a font
picker will list the discovery catalog; licensed fonts (e.g. Monaco) are never bundled, only loaded from the user's
system. Work is done inline; a subagent is used only to review finished work.

## Deliberate shortcuts

Every one is marked `ponytail:` in the code with its limit and upgrade path. Find them with
`grep -rn "ponytail:" src tools`. The ones most likely to matter next:

- `core/Ui.zig` imports the Wayland window directly; becomes the platform seam with Win32/Cocoa (M6).
- `text/measure.zig` uses advances only: no kerning, no shaping.
- `font/GlyphCache.zig` clears everything when over budget; LRU if profiles show thrashing.
- `font/discovery.zig` rescans fonts every start (8 ms warm, ~350 ms cold); swala skips the scan unless the setting
  names a family.
- CFF (`.otf`) outlines are not read (#34): such fonts are listed but skipped; Noto CJK is one.
- `render/software.zig`: clips round to whole pixels; borders rasterize their whole rect (~1.5 ms window-sized);
  images unscaled.
- `font/Font.zig`: composite glyphs placed by point matching are put at the origin.

## Zig 0.17 gotchas we hit

- `**` (array repeat) is gone: `"ab" ** 2` is a parse error. Write the repetition out or build it in a comptime fn.
- Locals may not shadow any file-level declaration, including functions (`mid`, `delta`, `px` all collided).
  Pick distinct helper names.
- `std.ArrayList` has no `writer()`; use `std.Io.Writer.Allocating` (`.init(gpa)`, `&out.writer`, `written()`).
- `main` takes `std.process.Init` (`gpa`, `io`, `environ_map`, `minimal.args`); files via
  `std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(n))`.
- Comptime table building needs `@setEvalBranchQuota`.
- A test that logs at `err` level fails the run; protocol errors in tests log at `warn`.
- `&`, `^` and `|` share one precedence level, left to right: `a | b & c` is `(a | b) & c`. Parenthesize.
- A function that builds a slice with `++` at comptime must be called with `comptime` from a test body (at container
  level it already is, and `comptime` there is an error).
- `Dir.walk` returns paths with the native separator (`\` on Windows); compare basenames in tests.
- Tests run with the repo root as working directory (`setCwd` in build.zig) so goldens resolve.

## Testing patterns

- Wayland: `Window.zig` tests run a threaded fake compositor on a socketpair that learns object ids from the
  client's requests and replies only after them.
- Fonts: `font/test_font.zig` builds a small TrueType font in memory (cmap 4/12, hmtx, glyf/loca with simple,
  composite, self-referencing and off-curve glyphs). Every parser has a truncation test that feeds every prefix.
- Renderer: draw into an 8×8 bitmap and compare rows as text (`#`, `.`, `+`).
- Golden images: `golden.expectMatches(bitmap, "name")`; first run writes the PNG and fails once, a mismatch writes
  `name.actual.png`. Goldens matched exactly on all three CI systems so far.
- Font discovery: `testing.tmpDir` with fonts from `TestFont` (family name and fixed pitch are fields) and
  `test_font.collection` for `.ttc` files.
- Unicode: `text/testdata/GraphemeBreakTest.txt` is checked line by line.
- Wayland tests run on Linux only (gated in `root.zig`); everything else runs on all three CI systems.
- Things CI can't check (windows on a real compositor, CPU use) are checked by hand and said so in the PR.

## Local-only material

- `.scratch/` (gitignored): `ucd/` Unicode 17 data files for `tools/gen_grapheme.zig`; research notes.
- Agent scratchpad demos (not in the repo): live-window programs for each story (shapes, text, glyph cache bench,
  draw-list scene). Recreate as needed; the PR bodies record what each measured.

## Housekeeping

- Old merged branches on GitHub were not deleted (the agent's deletion was blocked); safe to remove.
- Consider making the three `test (...)` checks required on main in branch protection.
- Workflow: one branch and PR per story (`<issue>-short-name`, body says `Closes #N`), tests first, conventional
  commits with a scope. "Stack" means branch the next story off the open PR's branch and set that PR as the base.
