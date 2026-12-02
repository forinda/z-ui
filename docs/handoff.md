# Handoff

Where the project stands and how to pick it up. Written 2026-12-02 at the end of the M1 stack (#114 → #117).
Read [AGENTS.md](../AGENTS.md), [design.md](design.md) and [roadmap.md](roadmap.md) first; this file covers what
they don't: current state, open threads, and the things that bit us.

## State

M1 "Show a file" works end to end: `zig build run -- <file>` opens a Wayland window showing the file read-only with
line numbers, rendered by our own rasterizer from a TrueType font parsed by our own font engine. Idle CPU is zero;
a full 1600×1000 frame of code renders in about 3 ms.

Merged to main: Wayland connection, window, shm buffers, frame callbacks, HiDPI (#7–#13); color and linear-light
blending (#19); coverage rasterizer (#21); OpenType tables, glyf outlines, glyph rasterization, glyph cache
(#28–#31); CI on Linux, Windows, macOS (#2); UTF-8 and grapheme clusters, UAX #29 on Unicode 17 (#38).

Open stack, merge in this order (each PR's base is the one before):

| PR | Story | Branch |
|---|---|---|
| #114 | #20 draw list + software renderer | `20-draw-list` (base main) |
| #115 | #42 text measurement | `42-text-measure` |
| #116 | #46 per-frame arena | `46-frame-arena` |
| #117 | #44 frame loop, `swala <file>` | `44-frame-loop` |

All four pass CI. #117 still needs a visual check on a real desktop (the window was hidden during the agent's run).

## Layers as built

```
swala (src/editor/main.zig)       file view: gutter, tabs, theme
core/Ui.zig                       Frame (arena + draw list), render, run loop
text/   utf8, grapheme, measure   never-failing decode, UAX #29, widths, text → glyph commands
render/ DrawList, software        commands in pixels; CPU renderer with clip stack
        Rasterizer, Bitmap, color signed-area coverage; premultiplied ARGB; sRGB-correct blending
font/   Font, rasterize,          OpenType tables + glyf outlines; outline → mask; cache keyed by
        GlyphCache                (font, glyph, size/64, quarter-pixel x)
platform/wayland/                 wire, Connection, Window (Linux only)
tools/gen_grapheme.zig            regenerates text/grapheme_tables.zig from the UCD
```

Public API exported from `src/ui/root.zig`: `Ui`, `DrawList`, `Color`, `Font`, `text`, `wayland`.

## Remaining in M1

- #26 golden-image test harness (render to buffer, compare PNG). Needs a PNG encoder (zlib store-only is enough
  for writing; reading goldens needs inflate) or a simpler raw format for goldens.
- #36 bundled fonts (mono + sans, OFL). Replaces the system font search in `src/editor/main.zig`.
- #5 code style and doc-comment conventions in CONTRIBUTING.
- #82 "how it works" notes per layer.
- Refresh the layout tables in AGENTS.md and CONTRIBUTING.md once the milestone closes (done per milestone, not
  per PR, to avoid merge conflicts). Missing today: font/, text/, core/, render/DrawList, render/software, tools/.

Then M2 "Scroll and cursor": keyboard and pointer input (Wayland seat, xkb keymap parsing from scratch),
scrolling, cursor movement by grapheme (`text/grapheme.zig` is ready), hit testing (x → byte offset, not built).

## Deliberate shortcuts

Every one is marked `ponytail:` in the code with its limit and upgrade path. Find them with
`grep -rn "ponytail:" src tools`. The ones most likely to matter next:

- `core/Ui.zig` imports the Wayland window directly; becomes the platform seam with Win32/Cocoa (M6).
- `text/measure.zig` uses advances only: no kerning, no shaping.
- `font/GlyphCache.zig` clears everything when over budget; LRU if profiles show thrashing.
- `render/software.zig`: clips round to whole pixels; borders rasterize their whole rect (~1.5 ms window-sized);
  images unscaled.
- `font/Font.zig`: composite glyphs placed by point matching are put at the origin.
- `.ttc` font collections are rejected as unsupported.

## Zig 0.17 gotchas we hit

- `**` (array repeat) is gone: `"ab" ** 2` is a parse error. Write the repetition out or build it in a comptime fn.
- Locals may not shadow any file-level declaration, including functions (`mid`, `delta`, `px` all collided).
  Pick distinct helper names.
- `std.ArrayList` has no `writer()`; use `std.Io.Writer.Allocating` (`.init(gpa)`, `&out.writer`, `written()`).
- `main` takes `std.process.Init` (`gpa`, `io`, `environ_map`, `minimal.args`); files via
  `std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(n))`.
- Comptime table building needs `@setEvalBranchQuota`.
- A test that logs at `err` level fails the run; protocol errors in tests log at `warn`.

## Testing patterns

- Wayland: `Window.zig` tests run a threaded fake compositor on a socketpair that learns object ids from the
  client's requests and replies only after them.
- Fonts: `font/test_font.zig` builds a small TrueType font in memory (cmap 4/12, hmtx, glyf/loca with simple,
  composite, self-referencing and off-curve glyphs). Every parser has a truncation test that feeds every prefix.
- Renderer: draw into an 8×8 bitmap and compare rows as text (`#`, `.`, `+`).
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
