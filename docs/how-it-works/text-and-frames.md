# How it works: text and frames

This note follows text from bytes in a file to glyph commands in a draw list, then follows one frame from the app's
build function to pixels on screen. Read it next to the code:

| File | What |
|---|---|
| `src/ui/text/utf8.zig` | UTF-8 decoding that never fails |
| `src/ui/text/grapheme.zig` | grapheme cluster segmentation (UAX #29) |
| `src/ui/text/grapheme_tables.zig` | generated Unicode property ranges |
| `tools/gen_grapheme.zig` | the generator for those tables |
| `src/ui/text/measure.zig` | line metrics, text width, glyph commands, font fallback |
| `src/ui/core/Ui.zig` | per-frame arena, `Frame`, the frame loop |
| `src/editor/main.zig`, `view.zig` | swala, the worked example of an app |

Fonts, the glyph cache and the software renderer have their own code under `src/ui/font/` and `src/ui/render/`. This
note only touches them where text and frames meet them.

## Bytes to code points: `utf8.zig`

A file opened in the editor can hold any bytes. It may be Latin-1, it may be truncated in the middle of a character,
it may be a binary. The editor still has to show it, so decoding must never fail.

`utf8.decode(bytes)` returns a `Decoded`: a code point `cp` and the number of bytes it used, `len` (1 to 4). `bytes`
must not be empty. Invalid input decodes to `utf8.replacement`, U+FFFD, and `len` is set so that decoding always moves
forward by at least one byte.

How much invalid input one U+FFFD covers follows the Unicode Standard's "maximal subpart" rule (chapter 3.9, "U+FFFD
Substitution of Maximal Subparts"): one replacement for the longest prefix that could still have started a valid
sequence. Browsers do the same.

The `switch (b0)` on the first byte encodes Table 3-7 (well-formed byte sequences). For each lead byte it gives the
number of continuation bytes and the allowed range of the *second* byte. That narrow range is what rejects overlong
encodings (`E0` needs `A0..BF`), UTF-16 surrogates (`ED` needs `80..9F`) and code points above U+10FFFF (`F4` needs
`80..8F`). Later continuation bytes must be `80..BF`.

What invalid bytes become, from the tests:

- A lone continuation byte (`80`), or a lead byte that is never valid (`C0`, `C1`, `F5..FF`): one U+FFFD per byte.
- An overlong `C0 AF`: `C0` can never start a sequence and `AF` is then a lone continuation, so two U+FFFD.
- A surrogate `ED A0 80`, or `F4 90 80 80` (above U+10FFFF): one U+FFFD per byte, because the second byte is already
  out of range for its lead byte.
- A truncated sequence such as `E2 82` followed by `a`: one U+FFFD for the valid prefix, then `a`.
- Unicode's own example from Table 3-8 is checked byte for byte.

A fuzz-style test decodes 2000 random 64-byte buffers and checks the lengths add up exactly to the buffer, so `decode`
never reads past the end.

`utf8.Iterator` wraps `decode`: `next()` returns code points until the end, and `i` is the byte offset of the next
one.

## Code points to grapheme clusters: `grapheme.zig`

A code point is not what a user calls a character. "é" can be `e` followed by U+0301 COMBINING ACUTE ACCENT. A flag is
two regional indicator symbols. A family emoji is several emoji joined by U+200D ZERO WIDTH JOINER. The Devanagari
conjunct क्ष is three code points. A *grapheme cluster* is the unit a user sees as one character.

An editor needs clusters for the cursor: pressing the right arrow or Backspace must step over a whole cluster, never
leave half a flag or a bare accent behind. The module header states this ("The cursor moves and deletes by clusters").
swala has no cursor yet (that is milestone M2), so today `grapheme.zig` is used only by its tests; it is not exported
from `src/ui/root.zig`.

The rules are those of [UAX #29, Unicode Text Segmentation](https://www.unicode.org/reports/tr29/), extended grapheme
clusters, rules GB3 to GB999.

### The iterator

`grapheme.Iterator.next()` returns the next cluster as a slice of the input, or null at the end. It decodes with
`utf8.decode`, so it never fails either. For each code point it looks up its properties with `props(cp)`, then asks
`isBoundary(prev, p, state)` whether a cluster ends between the previous code point and this one.

### Properties

`props` binary-searches `tables.ranges` for the range that holds `cp` and unpacks one byte into a `Props`:

- bits 0-3: `Gcb`, the Grapheme_Cluster_Break value (`cr`, `lf`, `control`, `extend`, `zwj`, `regional_indicator`,
  `prepend`, `spacing_mark`, and the Hangul syllable types `l`, `v`, `t`, `lv`, `lvt`);
- bit 4: `pictographic`, the Extended_Pictographic emoji property;
- bits 5-6: `Incb`, the Indic_Conjunct_Break value (`linker`, `consonant`, `extend`).

Code points not in any range have all three at their default (`other`, false, `none`).

### The rules

`isBoundary` is a direct transcription of the rule list, in order, each line tagged with its rule number. Most rules
look only at the two code points either side of the position: CR LF stays together (GB3), controls break on both sides
(GB4, GB5), Hangul jamo sequences join (GB6-GB8), nothing breaks before Extend, ZWJ or SpacingMark, or after Prepend
(GB9, GB9a, GB9b).

Three rules need to know what came earlier in the cluster. `State` carries that, updated by `State.add` for every code
point taken into the cluster:

- `ri_count`: regional indicators in a row. Two of them make a flag, so a third starts a new cluster. GB12 and GB13
  come down to "no break if the count before this position is odd".
- `emoji`: GB11 joins `pictographic Extend* ZWJ` to a following pictographic code point. The state is 1 after a
  pictographic code point (and any Extend after it) and 2 once a ZWJ follows.
- `conjunct`: GB9c joins Indic consonants across a virama. The state is 1 after an InCB consonant and 2 once a linker
  has been seen, so a following consonant stays in the cluster.

Anything that no rule keeps together breaks (GB999).

### Tests

The `common clusters` test covers the cases above by hand. `invalid UTF-8 still splits, byte by byte` checks that bad
bytes do not swallow their neighbours.

The conformance test embeds Unicode's own
[GraphemeBreakTest.txt](https://www.unicode.org/Public/17.0.0/ucd/auxiliary/GraphemeBreakTest.txt)
(`src/ui/text/testdata/`, version 17.0.0). Each line lists code points with `÷` (break) or `×` (no break) between
them. The test encodes the code points to UTF-8, records the byte offsets where `÷` says clusters end, runs the
iterator, and compares the offsets. It fails unless more than 700 lines were checked, so an empty or truncated data file
cannot pass silently.

### Generated tables

`grapheme_tables.zig` is generated; do not edit it. `tools/gen_grapheme.zig` reads three files from one version of the
Unicode Character Database:

- `GraphemeBreakProperty.txt` for Grapheme_Cluster_Break,
- `emoji-data.txt` for Extended_Pictographic,
- `DerivedCoreProperties.txt` for the `InCB` lines.

It fills one byte per code point (0 to U+10FFFF) with the bit layout above, then writes each run of equal non-zero
bytes as one `Range{ lo, hi, props }`. The ranges come out sorted and non-overlapping, which is what the binary search
in `props` relies on. The command is in the generator's header:

```sh
zig run tools/gen_grapheme.zig -- <ucd dir> 17.0.0 > src/ui/text/grapheme_tables.zig
```

The `Gcb` and `Incb` enums in `grapheme.zig` must list their values in the same order as `gcb_names` and `incb_names`
in the generator ("in generator order").

## Code points to pixels: `measure.zig`

`measure.zig` is exported as `zui.text`. It works on code points from `utf8.Iterator`, not on clusters.

### Font units to pixels

Font files store all lengths in *font units*, on a grid of `units_per_em` units per em (often 1000 or 2048). Text set
at `size` pixels uses `scale = size / units_per_em` (`scale` in the file). Everything below is a font unit value times
that scale.

`lineMetrics(font, size)` reads the [`hhea` table](https://learn.microsoft.com/typography/opentype/spec/hhea) values
the font parser keeps (`ascender`, `descender`, `line_gap`) and returns a `LineMetrics` in pixels:

- `ascent`: baseline to the top of the tallest glyphs;
- `descent`: baseline to the bottom of the deepest glyphs, made positive (`hhea` stores it negative);
- `height`: baseline to baseline, `ascent + descent + line_gap`.

With the test font (1000 units per em, ascender 800, descender -200, line gap 90) at 10 px: ascent 8, descent 2,
height 10.9.

`lineMetricsFor(faces, text, size)` is the same for a line of text set with a fallback chain: the tallest ascent and
deepest descent of the primary and of every fallback face the text draws from, and the larger line gap, so glyphs
from a taller fallback (emoji, CJK, symbols) fit in the line. swala keeps the primary's `lineMetrics` on purpose:
one height for every line keeps line positions simple arithmetic, and a taller fallback glyph may reach into the
next line, as in other code editors.

The horizontal step from one glyph to the next is its advance width from the [`hmtx`
table](https://learn.microsoft.com/typography/opentype/spec/hmtx), `Font.hMetric(glyph).advance`, scaled the same way
(`advance` in the file).

### Font fallback

No single font covers every script and emoji, so text takes a list of faces, `[]const Face`, primary first. A `Face`
pairs a parsed `Font` with the id it was registered under in the glyph cache (`GlyphCache.addFont`).

`pick(faces, cp)` walks the list and returns the first face whose `cmap` maps `cp` (`Font.glyphIndex` returns
non-zero), with that glyph. If none does, it returns the primary face and glyph 0, `.notdef`: the font's "missing
character" box. Fallback is per code point, so one line can mix glyphs from several fonts. `faces` must not be empty.

### Width and glyph commands

`width(faces, text, size)` adds up the advances of every code point, each from the face `pick` chose. Unmapped and
invalid input still has a width: it is `.notdef` unless some face maps it (the test font does not map U+FFFD, so bad
bytes measure as `.notdef` there).

`draw(list, gpa, faces, text, x, y, size, color)` does the same walk, but for each code point appends one `glyph`
command to the draw list:

```zig
.glyph = .{ .font = f.id, .glyph = g, .size = size, .x = pen, .y = y, .color = color }
```

`x` and `y` are the pen position on the baseline, in pixels, and are not rounded. `draw` returns the pen position
after the last glyph, so a caller can continue a run where the last one stopped (swala does this for tabs).

The text layer stops there. The software renderer (`src/ui/render/software.zig`) turns each glyph command into pixels:
it asks the `GlyphCache` for the rasterized glyph by font id, glyph, size and x (quantized to a quarter pixel) and
blends its coverage mask at the baseline.

## Shaped runs: `run.zig`

`measure.draw` looks every code point up again each time: decode it, find the first face that has it, read its
advance. An editor draws mostly the same lines frame after frame, so `run.shape` does that once and keeps the result,
a `Run`: for each glyph its font id, glyph id, x from the run's start, advance, and the byte of the text it came from;
plus the run's width. `run.draw` turns a run into glyph commands at a pen position; `run.drawSpan` only those whose
glyph box reaches into an x span (swala: the visible part of a long line). The byte offsets are what hit
testing reads (x to a place in the text, carets, selections).

`run.Cache` keeps runs keyed by text, size and the faces' ids. It copies the text, so the key is the cache's own and a
caller can reuse its buffer. Like widget state, a run that a frame didn't ask for is dropped when the next frame
begins (`beginFrame`, called by `Ui.begin`). `Frame.textRun(faces, text, size)` gets a run from the frame's cache;
it stays valid until the next frame.

## Hit testing: `hit.zig`

A caret sits between grapheme clusters, never inside one: between "e" and its combining accent there is no place
to type. So places in a run are byte offsets at cluster boundaries (`grapheme.Iterator`), and each cluster spans from
its first glyph's x to the next cluster's (the last one to the run's width).

- `caretX(run, text, at)`: the x of the caret before byte `at`. A byte inside a cluster moves back to the cluster's
  start; past the end, the run's width.
- `hit(run, text, x)`: the place a click at `x` lands on. Left of a cluster's middle is its start, right of it its
  end; left of everything is 0, right of everything the end.
- `selection(run, text, a, b)`: the span between two carets, in either order.

A glyph's x is found by binary search on its byte (glyphs are in text order). Text that doesn't match the run can't
read out of bounds: a byte no glyph starts at takes the next glyph's x, or the width. Left to right only for now:
bidirectional text gives one byte two caret positions and a selection several spans (`ponytail:` in hit.zig).

## A frame: `Ui.zig`

zui is immediate mode: every frame, the app describes its whole UI again into a fresh draw list. There are no widget
objects that live between frames yet (state kept by stable ID is planned, see `docs/design.md`).

### The per-frame arena

Building a UI allocates many small, short-lived things: draw commands, formatted labels, scratch for layout. `Ui`
holds one `std.heap.ArenaAllocator`. `Ui.begin(width, height, scale)` resets it with `.retain_capacity` and returns a
`Frame`. Everything the frame allocates is dropped at once at the next `begin`, and the memory the arena already holds
is reused. After a few frames the arena is big enough, and building a frame allocates nothing from the system. The
test `steady-state frames allocate nothing` checks this with a counting allocator over 50 frames.

### `Frame`

A `Frame` has:

- `arena`: the per-frame allocator;
- `list`: the `DrawList` being built, backed by the arena;
- `width`, `height`: the window size in pixels;
- `scale`: pixels per logical unit (1.5 on a 150% display);
- `redraw`: set it to true to get another frame after this one, for animation.

`Frame.add(command)` appends to `list`. Anything from the frame, including the draw list, is valid only until the next
`begin`.

### The loop

`Ui.run(window, ctx, build)` runs until the user closes the window:

1. If the window's size or scale changed since the last frame, mark it dirty.
2. If dirty and `window.canDraw()`: get a free buffer with `window.frame()`, `begin` a frame at its pixel size and
   scale, and call `build(ctx, &frame)`. Then ask the damage tracker (`render/damage.zig`) what changed for this
   buffer: only that area is rendered, and `window.present` reports only it to the compositor. A frame that changed
   nothing renders and presents nothing (with `frame.redraw` set, `window.requestFrame` still waits for the next
   refresh). The next dirty flag is whatever the app left in `frame.redraw`.
3. `window.wait(null)`: sleep in `poll(2)` until the compositor sends something, and handle it.

`canDraw` is the frame callback. `present` asks the compositor for a `wl_surface.frame` callback and commits;
`canDraw` stays false until the compositor fires it, which it does when it is a good time to draw the next frame
(vsync, and never while the window is hidden). So the loop draws at most once per display refresh and never draws
frames nobody sees.

Things that cause a new frame today: the first frame, a resize, a scale change, and `frame.redraw`. When none of these
happen, the loop is blocked in `poll` and the app uses no CPU. Input events do not cause redraws yet, because there is
no input yet.

### Without a screen: the headless window

`window` in `Ui.run` is `anytype`: any type with the methods above works, checked at compile time. That is the
platform seam. Besides Wayland's there is `platform/headless/Window.zig` (`zui.headless.Window`): frames are drawn
into memory it owns, input comes only from `inject`, `canDraw` is always true and `present` just counts. It keeps one
buffer, so damage tracking repaints only what changed, as on screen. When its input runs out, `wait` queues `close`:
`run` builds the frames the injected events call for, builds the closing frame, and returns. Then `bitmap()` holds
what the app last showed.

```zig
var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
defer w.close();
w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
try ui.run(io, &w, &view, View.build);
const px = w.bitmap().get(10, 10);
```

swala's test "swala runs headless" does this: the whole editor, a file, a scroll, no compositor.

Time passes in a headless window only when the caller gives it: `w.advance(ms)`. `wait` then jumps the clock to the
next thing due within that time and makes it happen: a held key's next repeat (`pressKey`/`releaseKey`, at
`repeat_rate` after `repeat_delay`, as a compositor's keyboard would), or the frame callback `frame_ms` (16) after a
present. So an animating app (`frame.redraw`) gets one frame per 16 ms given, and a test of a held key sees exactly
the repeats that fit. When nothing more is due, the clock moves to the end of the time given and the window closes;
the next `run` carries on from there. The same input and steps always give the same frames.

### What the UI means: the semantic tree

The draw list says how the UI looks; nothing in it says that a rectangle with text on it is a button. So while
building, widgets also say what they are: `f.describe(.{ .id, .role, .label, .value, .bounds })` adds a node (`core/semantics.zig`),
and `f.beginNode(...)` / `f.endNode()` put the nodes described between them under it. Roles are WAI-ARIA's (`window`,
`group`, `button`, `document`, `scrollbar`, ...), the names every platform accessibility API maps from. State comes
from input routing by the widget's id: hovered, pressed (held), focused; `disabled` from the widget.

Nodes are stored flat in build order, each with its parent's index and depth, in the frame arena like the draw list.
After `run` builds a frame, `ui.semantics` is its tree, until the next frame begins. `semantics.write` prints it one
node per line, for tests and agents; labels and values are quoted and escaped, so a file name can't break a line:

```
window "swala" @0,0 300x120
  group "line numbers" @0,0 40x120
  document "text" = "lines 18-24 of 100" [hovered] @40,0 260x120
    scrollbar "vertical" = "16%" @290,0 10x120
```

zui's own widgets describe themselves: `Scroll.bars` adds a `scrollbar` node per bar it draws, its value how far
along the view is, its state from its own input (held while dragged). swala describes the rest; with the headless window, a test reads which lines the editor shows without looking at a
pixel. Screen readers (E12), the inspector and the debug server will read the same tree.

`Ui.render` draws a built frame into a `Bitmap` with the software renderer, using the `GlyphCache` in `ui.glyphs` (16
MiB budget) and a scratch `Rasterizer` created on first use.

## Boxes: `layout.zig`

Layout is a subset of CSS flexbox, computed the way [Clay](https://github.com/nicbarker/clay) does it. A frame builds a
tree of nodes in its arena, solves it, then draws each node at its rect:

```zig
var l: zui.layout.Layout = .init(f.arena);
const window = try l.node(.none, .{ .width = .grow, .height = .grow });
const gutter = try l.node(window, .{ .width = .fixed(gutter_w), .height = .grow });
const text = try l.node(window, .{ .width = .grow, .height = .grow });
l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
// draw at l.rect(gutter), l.rect(text)
```

A node lays out its children in a `row` (side by side) or a `column`, with `padding` inside its edges and a `gap`
between children. On each axis its size is `fixed`, `fit` (its children, gaps and padding; a leaf is just its padding)
or `grow` (its fit size plus whatever its parent has left), between a `min` and a `max`. Without a `min`, a node
shrinks no further than its children can (CSS's `min-width: auto`), so its background stays under them: a box around
two fixed buttons keeps their width. Setting `min` lets it shrink below that, and its children overflow.

`solve` works one axis at a time, in two passes, then places everything:

1. **Fit, children up.** Along a row a node's content is its children's widths plus the gaps; across it, the widest
   child. Padding is added and the result clamped. The same walk works out each node's minimum from its children's.
2. **Grow and shrink, parents down.** Along the direction, space left over goes to the growing children, smallest
   first, so they even out (water filling): with 240 to share between children at 150 and 0, the second grows to 90
   and the first stays. When the children don't fit, the ones that aren't `fixed` give space back, largest first,
   down to their minimum; what still doesn't fit overflows at the end. Across the direction, a growing child takes
   the whole inside of its parent and a `fit` child too big for it shrinks, again no further than its minimum.
3. **Place, parents down.** Children follow one another from the padding, offset by `main_align` (start, center, end)
   in the free space; across, each is aligned on its own (`cross_align`). With no free space they start at the
   start, so overflow stays reachable by scrolling.

Nodes are kept in the order they were made, and a parent always exists before its children, so "children up" is a
walk of the list backwards and "parents down" a walk forwards: no recursion, no stack depth to worry about.

Sizes are pixels, like the draw list. `rect` rounds each edge to a whole pixel, so three children growing into 100
pixels get 33, 34 and 33, flush against each other.

## The worked example: swala

`src/editor/view.zig` draws a file with line numbers (milestone M1); since #191 it also edits it (see
[editor core](editor-core.md#the-view)).

### Fonts

The font setting is the environment variable `SWALA_FONT`, default `monospace`: comma-separated entries tried left to
right, each a family name, a `.ttf`/`.ttc` path or a generic name. `zui.fonts.discovery` turns it into a list:

- `wantsCatalog(setting)` says whether any entry is a family name. Only then does swala scan system font directories
  (`linuxDirs`, `scan`), unless `SWALA_FONT_DISCOVERY=off`.
- `resolve` maps each entry to a `Source`, skips unknown ones, and appends the bundled mono font at the end unless an
  entry (such as `monospace`) already put it in the list.
- `load` reads and parses each source, skipping files that are missing, malformed or have no TrueType outlines.

Each loaded font is added to `ui.glyphs`, and the resulting `Face` list is the fallback chain passed to every
`zui.text` call. Because the bundled font is always somewhere in it, the list is never empty.

### Building a frame

`View.build` runs every frame:

- Sizes are logical, so the pixel size is `font_size * f.scale` (14 logical pixels).
- Line metrics come from the primary face only, on purpose (one line height; see `lineMetricsFor`). The line step is `@ceil(m.height)`, so baselines stay on whole pixels.
- `digit` is the width of `"0"`. It is the column width for the gutter and for tabs, which assumes a monospace primary
  font.
- The gutter is `digits + 2` columns wide, where `digits` is the number of digits of the last line number. Line
  numbers are right-aligned one column before the gutter's edge; text starts one column after it.
- Two `rect` commands paint the background and the gutter, then each visible line adds glyph commands for its number
  and its text. Lines come from the file's rope through `lines.Lines` (line endings left out); only the visible lines
  are read, each only up to the last visible column. Until a big file's lines are counted, line positions are
  estimated and the gutter stays empty (see [editor core](editor-core.md#drawing-a-big-file)).

`View.drawLine` expands tabs. It draws the text up to a tab with `zui.text.draw`, then moves the pen to the next
multiple of `tab_width * column_w` (4 columns), measured from the start of the text.

Finally `main` maps the file (`Rope.fromFile`), opens a Wayland window titled `<file> - swala` and calls
`ui.run(&window, &view, View.build)`. swala sets `redraw` only while lines are being counted, so the numbers show
once known; otherwise it redraws on input, resize or scale change.

## Deliberate limits

These are marked with `ponytail:` comments in the code:

- No kerning and no shaping (`measure.width`): advances only, no `kern`, `GPOS` or `GSUB`. Fine for monospace code;
  ligatures and kerning come with the shaping story (E3, M4).
- Fallback walks the face list for every code point (`measure.pick`). A per-run cache from code point to face is the
  upgrade if profiles show it.
- `Ui` imports the Wayland `Window` directly. It becomes the platform seam when Win32 and Cocoa arrive (M6).
- `Window.wait` polls only the Wayland socket. An eventfd lets other threads wake the loop later (E5 redraw requests).
- swala reads its font setting from environment variables until it has a settings file.
- Layout has no wrapping (children onto a next line), no percentages, and no text that reflows to its width (heights
  don't depend on widths). Floating layers are separate roots placed at the bounds' corner (`layout.zig`).

Limits that follow from the code without a `ponytail:` comment:

- Text is measured and drawn per code point, not per grapheme cluster. A combining mark gets its own glyph command at
  the pen, using its own advance.
- Each line is one run on one baseline. There is no line breaking, wrapping, bidirectional text or hit testing.

## What comes next

Layout is solved by whoever builds the frame, then drawn: widgets don't yet lay themselves out into a shared tree.
The [roadmap](../roadmap.md) lists what follows: in E4 (text layout) shaped run caches, line breaking per UAX #14,
and hit testing from x to cluster for the caret; in E6, widgets built on the layout engine.

## Specs

- Unicode Standard, chapter 3.9, Table 3-7 and "U+FFFD Substitution of Maximal Subparts":
  <https://www.unicode.org/versions/latest/core-spec/chapter-3/>
- UAX #29, Unicode Text Segmentation: <https://www.unicode.org/reports/tr29/>
- Unicode Character Database: <https://www.unicode.org/ucd/>
- OpenType `hhea`: <https://learn.microsoft.com/typography/opentype/spec/hhea>
- OpenType `hmtx`: <https://learn.microsoft.com/typography/opentype/spec/hmtx>
- Wayland `wl_surface.frame`: <https://wayland.app/protocols/wayland#wl_surface:request:frame>
