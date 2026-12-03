# How the software renderer works

This note follows a frame from the draw list to the pixels a window shows. Read it next to the code in
[`src/ui/render/`](../../src/ui/render/):

| File | What it does |
|---|---|
| [`DrawList.zig`](../../src/ui/render/DrawList.zig) | The commands widgets produce: rects, borders, lines, images, glyphs, clips |
| [`software.zig`](../../src/ui/render/software.zig) | `render`: walks the commands and draws each one into a `Bitmap` |
| [`Rasterizer.zig`](../../src/ui/render/Rasterizer.zig) | Turns a closed outline into per-pixel coverage |
| [`Bitmap.zig`](../../src/ui/render/Bitmap.zig) | The pixel buffer, blending, and views used for clipping |
| [`color.zig`](../../src/ui/render/color.zig) | `Color`, and the sRGB to linear tables |
| [`png.zig`](../../src/ui/render/png.zig), [`golden.zig`](../../src/ui/render/golden.zig) | Golden-image tests |

## The draw list is the boundary

`DrawList` is a flat `std.ArrayList(Command)`. Widgets and layout append commands with `add`; a renderer consumes
them. Nothing above the renderer touches pixels, so a GPU renderer can later consume the same list
([design.md](../design.md), "Draw list is the boundary" in [AGENTS.md](../../AGENTS.md)).

The rules of the list, from the `//!` header:

- Coordinates are `f32` pixels, y pointing down, origin at the window's top-left.
- Commands draw in order, each over the ones before (painter's order). There is no depth sorting.

The commands are a tagged union, `Command`:

- `rect`: filled rectangle, its corners rounded by `radius` (a `Radii`: each corner on its own, or `.all(r)`).
- `border`: an outline `width` pixels wide, drawn inside `rect`.
- `shadow`: a blurred, optionally rounded rect (CSS `box-shadow`: `blur`, `spread`); draw it before its box.
- `line`: a straight line of a given `width`.
- `image`: premultiplied pixels scaled into `rect` (`linear` or `nearest` filter). The slice is borrowed and must
  outlive rendering.
- `glyph`: one glyph of a font, with the pen at `x` on the baseline `y`.
- `push_clip` / `pop_clip`: restrict later commands to a rectangle.

`clear` empties the list but keeps its memory, so a steady UI stops allocating. The UI core
([`core/Ui.zig`](../../src/ui/core/Ui.zig)) builds a fresh list each frame and calls `software.render` on a `Bitmap`
that wraps the window's frame buffer.

## Pixels: premultiplied ARGB8888

A `Bitmap` is `pixels: []u32`, `width`, `height`, and `stride` (distance between rows, in pixels, at least `width`).
Each pixel is one `u32` laid out as `0xAARRGGBB`. This is what Wayland's `ARGB8888`, Win32 DIBs and CoreGraphics take
directly, so a window frame wraps into a `Bitmap` without copying.

The color channels are *premultiplied*: the stored red is the color's red times alpha (`Bitmap.pack` does this with
`mul`, `a × b / 255` rounded). Half-transparent red `Color.hexa(0xff000080)` is stored as `0x80800000`, not
`0x80ff0000`. That is the test `"clear stores premultiplied pixels"`.

Why premultiplied:

- It is the format the OS compositors expect for windows with transparency, so the buffer is presented as is.
- A fully transparent pixel is always `0`, whatever its "color" was.
- Source-over compositing becomes `src + dst × (1 − src_alpha)`, with no division.

Note that the premultiplication is done on sRGB-encoded values (the doc says "stored value = sRGB value × alpha").
Blending, below, has to undo it before mixing.

## Colors: sRGB and linear light

`Color` is what callers give: sRGB channels as `u8`, with straight (not premultiplied) alpha. `Color.hex(0xRRGGBB)`
and `Color.hexa(0xRRGGBBAA)` read the forms themes use.

sRGB values are not proportional to light. The encoding spends more codes on dark tones because eyes are more
sensitive there. sRGB 128 is not half the light of 255; it is about 21.6% (`decode(128) == 14146` out of 65535 in
the test `"transfer function anchors"`).

Mixing two colors is a physical question: how much light comes from each. So the renderer mixes in *linear light*:
decode both colors to linear intensity, take the weighted average, and encode the result back to sRGB.

`color.zig` does this with two tables built at compile time from the sRGB transfer function
([IEC 61966-2-1](https://en.wikipedia.org/wiki/SRGB#Transfer_function_(%22gamma%22))):

- `decode(v: u8) Linear`: a 256-entry table. `Linear` is `u16` (0..65535), because 8 bits would merge dark sRGB values
  that are closer together than 1/255 in linear light.
- `encode(l: Linear) u8`: a 4096-entry table indexed by the top 12 bits of `l` (`encode_shift = 4`). Each entry is
  computed at the middle of the range of linear values that share the index. The test `"sRGB decode and encode round
  trip every value"` checks `encode(decode(v)) == v` for all 256 values.

### The 188, not 128, example

Draw white at 50% over black. Mixing the encoded bytes gives `(255 + 0) / 2 ≈ 128`, which looks too dark: anti-aliased
edges and text get thin and heavy at the same time. Mixing in linear light:

1. `Bitmap.blend(x, y, white, 128)` computes the effective alpha `mul(255, 128) = 128`.
2. `over` takes the opaque-destination path and calls `mix(255, 0, 128, 127)`:
   `(65535 × 128 + 0 × 127 + 127) / 255 = 32896`, about 50.2% linear light.
3. `encode(32896)` looks up index `32896 >> 4 = 2056`. That entry is the sRGB encoding of linear `0.5021`, which is
   `0.7367 × 255 = 187.9`, rounded to **188** (`0xbc`).

The tests `"half coverage mixes in linear light"` and `"alpha and coverage combine"` expect `0xffbcbcbc`. The same value
shows up in the rasterizer and renderer tests whenever a pixel is half covered.

## Blending one pixel

`Bitmap.blend(x, y, c, coverage)` draws color `c` over one pixel. `coverage` (0..255) is how much of the pixel the
shape covers; it comes from the rasterizer. The effective alpha is `c.a × coverage / 255`. Pixels outside the bitmap
are ignored, which matters for clipping (below).

The private `over` function does source-over in three cases:

- Effective alpha 0: the pixel is unchanged. Alpha 255: the pixel is replaced by the opaque color.
- Opaque destination (the common case, a window background): nothing to un-premultiply. Each channel is
  `mix(src, dst, sa, 255 − sa)` in linear light, and the result stays opaque.
- Translucent destination: the output alpha is `sa + da × (1 − sa)`. The destination channel is un-premultiplied to
  straight sRGB, both colors are decoded, averaged by their weights (`sa` and `da × (1 − sa)`), encoded, and
  premultiplied by the output alpha again.

Other drawing helpers build on `blend`:

- `fillRect` fills a pixel rectangle. Opaque colors are stored with `@memset` row by row; translucent ones go through
  `blend`.
- `blendMask` draws a width × height coverage mask (a glyph) in one color.
- `blendPremultiplied` draws one image pixel. Alpha 255 is copied as is; other alphas are un-premultiplied and passed
  to `blend`.

## The coverage rasterizer

`Rasterizer` turns a closed outline (straight lines and quadratic curves) into anti-aliased coverage: for each pixel,
the fraction of its area inside the shape. It computes that fraction exactly for straight edges, without
supersampling. Shapes and font glyphs share it, so rounded corners and text have the same edge quality. The method is
the signed-area accumulation of font-rs, described in Raph Levien's
["Inside the fastest font renderer in the world"](https://medium.com/@raphlinus/inside-the-fastest-font-renderer-in-the-world-75ae5270c445);
the variable names in `line` (`a0`, `am`, `x0f`, `x1f`) and the curve flattening in `quad` follow it.

### The accumulation buffer

The canvas is `acc: []f32`, one value per pixel in row-major order plus 2 extra slots. `init` and `reset` size it and
zero it. Edges do not write coverage into `acc` directly. They write *changes*: how much the coverage steps up or down
at that pixel, compared with the pixel to its left.

Reading the result is a running sum along the canvas. `coverage` and `fill` keep one `sum`, add each `acc` value in
turn, and turn the sum into a byte with `toCoverage`: `round(min(|sum|, 1) × 255)`.

### What one edge writes

`line(from, to)` handles one edge:

1. Horizontal edges are skipped: they never change how much of a row is inside.
2. The edge is walked downwards. `dir` is `+1` if it originally went down, `-1` if it went up. That sign is the
   winding direction.
3. For each pixel row the edge crosses, `dy` is the part of the row's height it spans, and `d = dy × dir` is the total
   change it adds in that row.
4. That `d` is split between the cells of the row so that, after the running sum, each pixel sees the share of `d`
   that lies to the right of the edge in that pixel, and every pixel further right sees all of `d`.
   - If the edge stays inside one pixel column on this row, `xmf` is the edge's average x within that pixel (0 at
     the left side, 1 at the right). The pixel gets `d × (1 − xmf)`, the area of the pixel to the right of the edge,
     and the next cell gets the remaining `d × xmf`.
   - If the edge crosses several columns, the area right of the edge in each column is a triangle or trapezoid.
     The first cell gets `d × a0`, each full column in between `d × s` (`s = 1 / (x1 − x0)`, how much of the step
     happens per column; the second cell gets `a1 − a0`), and the cell after the last column gets `d × am`. The
     second-to-last cell gets whatever makes the parts add up to `d`.

Whatever the case, an edge adds exactly `d` to each row it crosses. A closed outline crosses each row as many times
going down as going up, so on each row the deltas add up to zero and the running sum ends every row at zero (up to
float rounding). That is why `coverage` and `fill` can carry one `sum` across rows without resetting it. It is also
why the 2 extra slots are safe: an edge at the right border writes one or two cells past its row, into the start of
the next row (or the slack after the last row), and the sum carries that value over correctly.

### A worked example

The test `"half-covered pixels get half coverage"` uses a 2 × 1 canvas and the rectangle from (0, 0) to (1.5, 1),
drawn clockwise (y down): top, right, bottom, left.

- Top edge (0, 0) → (1.5, 0) and bottom edge (1.5, 1) → (0, 1): horizontal, skipped.
- Right edge (1.5, 0) → (1.5, 1): goes down, `dir = +1`, `d = 1`. It stays in column 1 with `xmf = 0.5`, so
  `acc[1] += 0.5` and `acc[2] += 0.5` (slot 2 is slack past the only row).
- Left edge (0, 1) → (0, 0): goes up, `dir = −1`, `d = −1`. It sits at x = 0 in column 0 with `xmf = 0`, so
  `acc[0] += −1` and `acc[1] += 0`.

`acc` is `[−1, 0.5, 0.5]`. The running sum over the two pixels is `−1, −0.5`. Taking the absolute value gives
coverage `255` and `round(0.5 × 255) = 128`: the first pixel is full, the second half covered.

The sum came out negative because the left edge, which goes up, is met first. `toCoverage` takes `|sum|`, so the
direction of a contour does not matter on its own (test `"contour direction does not matter"`). Direction does matter
when contours combine: a contour inside another, wound the other way, cancels it and cuts a hole. Borders use this.

`"diagonal edge splits pixels in half"` is a second example to work through: a triangle under the diagonal of a
2 × 2 canvas gives `128, 0, 255, 128`.

### Clipping to the canvas

Parts of an outline outside the canvas are clipped in `line`:

- Rows above 0 or below `height` are skipped; an edge starting above the canvas starts at its top edge.
- x is clamped to `0..width`. An edge left of the canvas becomes an edge at column 0, so pixels right of it still get
  the winding it contributes. An edge right of the canvas writes past the row, which the running sum handles as above.

The test `"outlines are clipped to the canvas"` draws rectangles that poke out on every side.

### Curves

`quad(p0, p1, p2)` flattens a quadratic Bézier into straight `line` calls. `dev_sq` measures how far the curve bends.
Nearly straight curves (`dev_sq < 0.333`) become one line; otherwise the segment count is
`1 + floor(sqrt(sqrt(3 × dev_sq)))`, enough to keep the error well under a pixel. The test
`"quadratic curves: a circle covers pi r^2"` builds a radius-16 circle from 8 quadratic arcs and checks that the summed
coverage is within 1% of πr².

### Output

- `coverage(out)` writes 0..255 bytes, one per pixel. The font rasterizer
  ([`font/rasterize.zig`](../../src/ui/font/rasterize.zig)) uses this to build glyph masks.
- `fill(bitmap, x, y, color)` blends `color` into a bitmap with the canvas top-left at (x, y), skipping pixels with
  zero coverage. Shapes use this.

## From commands to outlines

`software.render(gpa, cmds, target, r, glyphs)` loops over the commands. `r` is one scratch `Rasterizer` reused for every
shape; `reset` only grows its memory.

Each shape is built through a private `Shape` struct, a small path builder with `moveTo`, `lineTo`, `quadTo` and
`close`. `Shape.begin` intersects the command's bounding box (rounded outwards to whole pixels) with the current clip
and resets the rasterizer to exactly that size, so a shape costs work in proportion to its visible area. `map` moves
points into canvas coordinates. If the box is empty, the path calls do nothing. `Shape.fill` blends the result into
the clipped view.

### Rectangles

A `rect` with no radius and whole-number position and size (`isWhole`) needs no rasterizer: `fillAligned` turns it into
a `fillRect` of the pixels it covers. Every other rect goes through `roundedRect`.

`roundedRect` first fits the radii to the rect (`fitRadii`): when the two radii along a side add up to more than the
side, all four shrink by the same factor, keeping their ratio, as CSS does ("Overlapping Curves" in CSS Backgrounds 3).
So `.all(40)` on an 8 px square is a circle, and a 12 + 4 pair along 8 px becomes 6 + 2. Then it visits the four
corners clockwise (y down), each with its own radius: top right,
bottom right, bottom left, top left. For each corner `arc` adds a 90° circular arc, joined to the previous one by a
straight line (the straight side of the rectangle). With radius 0 the arcs collapse to the corner points and the
result is a plain rectangle, which is how fractional rects get anti-aliased edges (test `"fractional rect edges are
anti-aliased"`).

`arc` splits the 90° into two 45° quadratic curves. A quadratic's control point goes where the tangents at both ends
meet: on the middle angle, at distance `radius / cos(half the sweep)`.

### Borders

A `border` is two contours in one rasterizer pass:

1. The outer rounded rect, clockwise.
2. The inner rect, inset by `width` on each side, each corner's radius less `width` (at least 0), drawn with
   `reverse = true`:
   corners visited in the opposite order and each arc swept backwards, so the contour runs counter-clockwise.

Inside the inner contour the windings `+1` and `−1` cancel and the sum is 0, so the inside is left alone; in the band
between the contours the sum is 1. Test `"border leaves the inside alone"`. If the inset leaves no area, only the
outer contour is drawn, which fills the whole rect.

### Shadows

A `shadow` is a rounded rect, grown by `spread`, blurred with a Gaussian of sigma `blur / 2` (what CSS means by a blur
radius). Blurring pixels would take a buffer and two passes; instead `drawShadow` works out each pixel's blurred
coverage directly, with [Evan Wallace's method](https://madebyevan.com/shaders/fast-rounded-rectangle-shadows/):

- Across x the blur is exact. One row of a rect, blurred, is the difference of two error functions at its ends
  (`shadowRow`); within a corner's rows each end is pulled in along its own corner's circle (`inset`), so corners of
  any size, even one as big as the box, keep their shape.
- Down y it is summed: four rows spread over the 3 sigma around the pixel, each weighted by the Gaussian
  (`shadowAt`). Past 3 sigma the Gaussian holds 0.3% of its weight, so the shadow stops there.

`erf` is the Abramowitz and Stegun approximation 7.1.27 (error under 5·10⁻⁴). With no blur the shadow is just its rounded rect, drawn by the rasterizer. Tests: `"a shadow is
solid inside, fades across its edge, and is gone past three sigma"`, `"rounded shadows fade at the corners"`, and the
golden `software_shadows_corners`.

### Lines

A `line` is a thin rectangle. `render` computes the unit vector perpendicular to the line, scaled to half the width
(`nx`, `ny`), and draws the four corners `from + n`, `to + n`, `to − n`, `from − n`. The ends are cut flat at `from`
and `to`; the line does not extend past its end points (test `"line"`: a line from x = 1 to x = 7 covers columns 1
to 6).

### Images

`image` blends pixels with `blendPremultiplied` into the clipped view. Fully transparent pixels are skipped, opaque ones
copied.

When `rect` is whole pixels and the image's own size, each image pixel is copied to one target pixel. Otherwise
`drawScaled` visits the target pixels whose centers are inside `rect` and asks where that center falls in the image
(`(x + 0.5 − rect.x) · width / rect.w`):

- `nearest` takes the image pixel there: each pixel of a 2× pixel-art icon becomes a 2 × 2 block.
- `linear` (bilinear) blends the four image pixels around it by distance, with pixel centers at whole numbers and the
  edges repeated. A black-white pair stretched to four pixels gives 0, 25%, 75% and 100% white.

Filtering mixes the stored values (premultiplied sRGB), the way most toolkits do; mixing in linear light would be
truer to the eye.

## Clipping: views and the clip stack

`Bitmap.view(x0, y0, x1, y1)` returns a `Bitmap` for a sub-rectangle that shares the same memory: `pixels` starts at the
view's top-left pixel, `width` and `height` shrink, `stride` stays the same. Every drawing function already ignores
pixels outside its bitmap's `width` and `height`, so drawing into a view cannot touch anything outside it. Clipping
costs nothing per drawing call.

`render` keeps the current clip as integer target pixels (`Clip`, half-open `[x0, x1) × [y0, y1)`) and a fixed stack of
saved clips (`max_clips = 64`):

- `push_clip` saves the current clip, intersects it with the new rectangle (rounded to whole pixels by `toPixel`), and
  makes a new view.
- `pop_clip` restores the saved clip and its view.
- Popping an empty stack, pushing past 64, or ending with clips still pushed returns `error.UnbalancedClip`.

Since the view's origin is the clip's top-left, every command subtracts `clip.x0` and `clip.y0` from its target
coordinates before drawing (`fillAligned`, `Shape.fill`, images, glyphs). Test `"clips nest and pop"`.

## Dirty rectangles: `damage.zig`

Most frames change little: a caret blinks, a scrollbar lights up under the pointer. `damage.diff` compares the new
draw list with the last one, position by position. Where the command differs, or the clip it draws under does, both
the old command's pixels and the new one's are damaged. `bounds` says how far each command reaches: its rect rounded
outward, a line's ends padded by half its width, a shadow's rect plus spread plus 3 sigma, and a glyph's own outline box
(from its `glyf` header, scaled, plus a pixel for anti-aliasing): combining marks reach well left of their pen. Test
`"no command changes a pixel outside its damage bounds"` renders every kind of command, and glyphs from the bundled
fonts that reach far, and checks nothing outside `bounds` changed. Images are compared by a hash of their pixels.
`Tracker` keeps each frame's hashes, so an image rebuilt in the same memory with new contents still counts as changed;
a direct `diff` call hashes both lists when called, so its caller must keep the old pixels until then. The result is one rectangle around all of
it, clipped to the screen, or null when nothing changed.

`renderArea` then draws the whole list clipped to that rectangle, so pixels outside keep what the buffer held, and
the window reports only that rectangle to the compositor.

The window has two buffers, and the one drawn now last showed the frame before the previous one. `damage.Tracker`
keeps, for each buffer, what changed while the other was on screen (`owed`), and the buffer being drawn repaints that
too. A new size (new buffers, empty) repaints everything in both, and so does a forced frame: the window says
(`needsCommit`) when it has state only a present sends, like an acked configure or a new scale at the same pixel size.
Test: `"each buffer repaints what changed since it
was last drawn"`.

## Glyphs and the glyph cache

A `glyph` command names a font id, a glyph id, a size in pixels and a pen position. It does not rasterize anything
itself; it asks the `GlyphCache` ([`font/GlyphCache.zig`](../../src/ui/font/GlyphCache.zig)) passed to `render`:

- `GlyphCache.get(font, glyph, size, pen_x)` rounds the pen x to quarter pixels. The whole part places the mask; the
  quarter (0..3) is part of the cache key, so each glyph and size has at most four rasterized variants. Spacing stays
  smooth without rasterizing every fraction.
- On a miss it rasterizes the glyph outline with a `Rasterizer` of its own (`c.rasterizer`, the same type the shapes
  use, via `font/rasterize.zig`) into a coverage mask
  (`GlyphBitmap`: `width`, `height`, `left`, `top`, `coverage`) and keeps it.
- It returns the mask and the pixel column of its left edge, or null for glyphs with no ink (a space).

`render` then places the mask: its top is the baseline (`c.y`, rounded to a whole pixel) minus `mask.top`, and it
calls `blendMask` on the clipped view. So text goes through the same linear-light `blend` as every shape. Test `"glyph
lands on the pen and baseline"`.

## Golden-image tests

Small cases are tested as text: `software.zig`'s test helper `rows` prints an 8 × 8 bitmap as `#`, `.` and `+`. Bigger
scenes are compared with reviewed images. `golden.expectMatches(bitmap, name)` compares a rendering pixel for pixel
with `src/ui/render/testdata/golden/<name>.png`:

- No golden yet: it writes the rendering as `<name>.png` and fails with `error.GoldenWritten`. A person looks at the
  image and commits it; the next run passes.
- Mismatch: it writes the rendering as `<name>.actual.png` (gitignored), prints how many pixels differ and the first
  one, and fails with `error.GoldenMismatch`. To accept a new rendering, delete the golden and rerun.
- Match: it deletes any stale `.actual.png`.

Comparison is exact, with no tolerance. The renderer is integer and strict IEEE float arithmetic, plus `@sin` and
`@cos` for arcs, which IEEE does not pin to the last bit but which have matched on Linux, Windows and macOS in CI. `software.zig`'s test `"golden: one of
every command"` renders each command type into one 48 × 32 image.

### The PNG writer and reader

`png.zig` exists only for goldens and follows the [PNG spec](https://www.w3.org/TR/png-3/), zlib
([RFC 1950](https://www.rfc-editor.org/rfc/rfc1950)) and DEFLATE stored blocks
([RFC 1951 §3.2.4](https://www.rfc-editor.org/rfc/rfc1951#section-3.2.4)).

- `encode` writes 8-bit RGBA (color type 6) with straight alpha, as PNG requires (`toStraight` un-premultiplies),
  filter 0 on every row, and DEFLATE *stored* blocks of at most 65535 bytes: no compression, so no compressor to
  write. Any image viewer opens the files. It reads only the bitmap's `width` pixels of each row, so views encode
  correctly.
- `decode` reads back only that subset. It treats the file as untrusted: every chunk length and CRC-32, the zlib
  header, each stored block's `LEN`/`NLEN` and the Adler-32 are checked. Tests feed it every truncated prefix and
  every single flipped byte of a valid file.
- Size limits: `max_pixels = 1 << 26` (64 Mi pixels, 8192 × 8192). `encode` refuses empty bitmaps (PNG has no empty
  images) and bitmaps over the limit, so it never writes a file `decode` would refuse. `max_encoded_len` bounds the
  bytes `golden` reads.
- Pixels survive the round trip: the test `"premultiplied pixels survive the trip through straight alpha"` checks
  every premultiplied value.

## Deliberate limits

Each of these is marked `ponytail:` in the code, naming the limit and the upgrade path.

- **sRGB encode table** (`color.zig`): 4096 entries indexed by the top 12 bits. Exact for every 8-bit round trip; switch
  to a full 64K table if gradients in very dark tones band.
- **Winding** (`Rasterizer.coverage`): `|sum|` clamped to 1 approximates the non-zero fill rule. Enough for glyphs and
  simple shapes; overlapping contours of opposite direction would need a real winding count.
- **Image blending** (`Bitmap.blendPremultiplied`): un-premultiplies to reuse `blend`, losing a little precision at low
  alpha.
- **Clips** (`software.render`): rounded to whole pixels. Anti-aliased clip edges would need a coverage mask per clip.
- **Borders** (`software.render`): the whole rect area is rasterized, about 1.5 ms for a window-sized border; split
  into edge and corner strips if that shows up in profiles.
- **Damage** (`damage.diff`): one rectangle around all changes, and commands are matched by position, so a command
  inserted early damages everything after it. Keep a few rectangles, or match by widget, if far-apart changes repaint
  too much.
- **Image scaling** (`software.drawScaled`): filters premultiplied sRGB values, not linear light, and shrinking by
  more than 2× skips image pixels (aliasing). Mipmaps when large images are drawn small.
- **Shadows** (`software.drawShadow`): four samples down y. Close for blurry shapes; sample more if large blurs show
  bands.
- **Glyph cache** (`GlyphCache.get`): clears everything when the byte budget is full; switch to LRU if profiles show
  thrashing.
- **PNG reader** (`png.decode`): reads only what `encode` writes (8-bit RGBA, no interlace, filter 0, stored blocks).
  A golden re-saved by another tool is `error.Unsupported`.

## Further reading

- Raph Levien, [Inside the fastest font renderer in the world](https://medium.com/@raphlinus/inside-the-fastest-font-renderer-in-the-world-75ae5270c445)
  (font-rs): the accumulation rasterizer this one follows.
- stb_truetype, listed in [design.md](../design.md) as a rasterizer to read.
- [sRGB transfer function](https://en.wikipedia.org/wiki/SRGB#Transfer_function_(%22gamma%22)), IEC 61966-2-1.
- [PNG (Third Edition)](https://www.w3.org/TR/png-3/), [RFC 1950](https://www.rfc-editor.org/rfc/rfc1950),
  [RFC 1951](https://www.rfc-editor.org/rfc/rfc1951).
