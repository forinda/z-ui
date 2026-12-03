# How the font engine works

zui reads TrueType and OpenType font files itself, with no FreeType. This note follows a character from a font file
to a coverage mask: parsing the file, mapping the character to a glyph, decoding the glyph's outline, rasterizing it
at a pixel size, and caching the result. It ends with how fonts are found on the system and chosen from a setting.

The code lives in `src/ui/font/`:

| File | What |
|---|---|
| `Font.zig` | table directory, `.ttc` collections, metrics, cmap lookup, glyf/loca outlines |
| `names.zig` | family and style names from the `name` table |
| `rasterize.zig` | outline to coverage mask at a size and subpixel offset |
| `GlyphCache.zig` | rasterized masks keyed by font, glyph, size and quarter pixel |
| `discovery.zig` | font directories, scanning, resolving a font setting, loading files |
| `bundled.zig` | JetBrains Mono and Inter, embedded in the binary |
| `test_font.zig` | test-only builder of small fonts in memory |

The spec is the Microsoft OpenType specification. Each table has its own page under
<https://learn.microsoft.com/typography/opentype/spec/>; the links below go straight to them.

## The file: a table directory

A font file is a set of tables, each named by a four-byte tag. The file starts with a header
([otff](https://learn.microsoft.com/typography/opentype/spec/otff)):

- `sfntVersion` (u32): `0x00010000` or `'true'` for TrueType outlines, `'OTTO'` for CFF outlines.
- `numTables` (u16), then three search fields zui ignores.
- At offset 12, `numTables` records of 16 bytes: tag, checksum, offset, length.

All numbers are big-endian. Every read in `Font.zig` goes through `be(T, bytes, off)`, which returns null instead of
reading past the end of the slice. Callers turn that null into `error.InvalidFont` or into a harmless default.

`Font.parseFace` checks the version, checks that the directory fits in the file, and then checks that every table
record points inside the file, whether zui uses that table or not. After that, `findTable` can slice
`data[off..][0..len]` without another check. `Font` keeps borrowed slices into the file: the caller owns the bytes
and must keep them alive as long as the `Font`.

### Collections (.ttc)

A `.ttc` file holds several faces that share tables. It starts with the tag `'ttcf'`, a version, a face count at
offset 8 and one u32 offset per face from offset 12
([font collections](https://learn.microsoft.com/typography/opentype/spec/otff#font-collections)). Each face's
offset points to an ordinary table directory, and table offsets in it count from the start of the whole file, not
from the face.

`Font.faceCount` returns 1 for a single font and the face count for a collection, rejecting 0 or more than
`max_faces` (1024). `Font.parseFace(data, index)` reads the directory of face `index`; `Font.parse(data)` is face 0.
`test_font.collection` builds a `.ttc` from test fonts by rewriting each face's table offsets, and the test "a
collection holds several faces, each parsed on its own" checks both faces.

## Which tables are read, and what for

| Table | Required | Read by | Used for |
|---|---|---|---|
| [`head`](https://learn.microsoft.com/typography/opentype/spec/head) | yes | `parseFace` | `unitsPerEm` (offset 18, must be 16..16384), `indexToLocFormat` (offset 50: 1 means `long_loca`) |
| [`hhea`](https://learn.microsoft.com/typography/opentype/spec/hhea) | yes | `parseFace` | `ascender`, `descender`, `lineGap` (offsets 4, 6, 8), `numberOfHMetrics` (offset 34) |
| [`maxp`](https://learn.microsoft.com/typography/opentype/spec/maxp) | yes | `parseFace` | `numGlyphs` (offset 4) |
| [`hmtx`](https://learn.microsoft.com/typography/opentype/spec/hmtx) | yes | `hMetric` | advance width and left side bearing per glyph |
| [`cmap`](https://learn.microsoft.com/typography/opentype/spec/cmap) | no | `pickCmap`, `glyphIndex` | code point to glyph id |
| [`loca`](https://learn.microsoft.com/typography/opentype/spec/loca) | no | `glyphData` | where each glyph's bytes start and end in `glyf` |
| [`glyf`](https://learn.microsoft.com/typography/opentype/spec/glyf) | no | `outline`, `glyphBox` | the outlines |
| [`name`](https://learn.microsoft.com/typography/opentype/spec/name) | no | `names.zig` | family and style names |
| [`post`](https://learn.microsoft.com/typography/opentype/spec/post) | no | `parseFace`, `describeFace` | `isFixedPitch` (offset 12): the font says it is monospaced |

`parseFace` also records `CFF `, `kern`, `GPOS` and `GSUB` in `Font.tables` when present, but nothing reads them yet.
A font without `cmap` parses and maps every character to glyph 0. A font without `glyf`/`loca` parses but
`hasOutlines` is false and it draws nothing.

### hmtx: advances

`hmtx` stores `numberOfHMetrics` pairs of (advance u16, lsb i16), then one lsb (i16) for each remaining glyph. Glyphs
past the last pair reuse the last pair's advance; monospaced fonts often store a single pair. `parseFace` checks that
the table is at least `4 * numberOfHMetrics + 2 * (numGlyphs - numberOfHMetrics)` bytes, so `hMetric` reads with `.?`.
The test "hmtx advances repeat the last long metric" shows glyph 7 taking glyph 1's advance (600) with its own lsb.

## cmap: from code point to glyph

A `cmap` table lists encoding records (platform id, encoding id, offset to a subtable). `pickCmap` keeps only
Unicode subtables: platform 0, or platform 3 (Windows) with encoding 1 (BMP) or 10 (full Unicode). It accepts two
subtable formats:

- **Format 12**, groups of (startCharCode, endCharCode, startGlyphID), sorted, covering all Unicode planes.
- **Format 4**, segments of 16-bit code points, the BMP only.

Format 12 wins over format 4. Each subtable is size-checked before it is chosen (its length fits the table, its
arrays fit its length), so the lookups can use `.?` for the fixed-position reads. `glyphIndex` returns 0 (`.notdef`)
for anything unmapped and for any result `>= numGlyphs`.

`format12Lookup` is a binary search over the groups; a hit returns `startGlyphID + (cp - startCharCode)`.

### Format 4 in detail

After a 14-byte header (format, length, language, `segCountX2`, three search fields) come four parallel arrays of
`segCount` u16 values, with a 2-byte `reservedPad` after the first:

```
endCode[segCount]  reservedPad  startCode[segCount]  idDelta[segCount]  idRangeOffset[segCount]  glyphIdArray[...]
```

Each segment covers `startCode..endCode`. The last segment must end at `0xFFFF`. `format4Lookup`:

1. Returns 0 for code points above `0xFFFF`.
2. Binary searches for the first segment whose `endCode >= cp`. If `cp < startCode` there, the code point falls in a
   gap: 0.
3. If `idRangeOffset` is 0, the glyph is `(cp + idDelta) mod 65536`. `idDelta` is stored as u16 and added with
   wrapping (`+%`), so a negative delta works as two's complement.
4. Otherwise `idRangeOffset` is a byte offset **from the position of that idRangeOffset entry itself** into
   `glyphIdArray`. The glyph id is read at `ro_pos + idRangeOffset + 2 * (cp - startCode)`. If that value is 0 the
   result is 0; otherwise `idDelta` is added to it, again mod 65536.

The self-relative offset in step 4 is the odd part: the spec defines it that way so the whole lookup is pointer
arithmetic in C. A bad offset makes `be` return null and the lookup returns 0.

### Worked example

`TestFont.cmap4` in `test_font.zig` builds this subtable (byte offsets from the subtable start):

| Offset | Field | Values |
|---|---|---|
| 6 | `segCountX2` | 6 (3 segments) |
| 14 | `endCode` | `0x0043` ('C'), `0x03B2`, `0xFFFF` |
| 20 | `reservedPad` | 0 |
| 22 | `startCode` | `0x0041` ('A'), `0x03B1`, `0xFFFF` |
| 28 | `idDelta` | `1 - 'A'` = -64 (stored `0xFFC0`), 0, 1 |
| 34 | `idRangeOffset` | 0, 4, 0 |
| 40 | `glyphIdArray` | 7, 5 |

- **'C' (`0x43`)**: the first segment with `endCode >= 0x43` is segment 0; `0x43 >= 0x41`. `idRangeOffset` is 0, so
  the glyph is `(0x43 + 0xFFC0) & 0xFFFF = 0x10003 & 0xFFFF = 3`.
- **U+03B2**: segment 1 (`endCode` `0x3B2`), start `0x3B1`. Its `idRangeOffset` entry sits at byte 34 + 2 = 36, and
  holds 4. The glyph id is read at 36 + 4 + 2 × (`0x3B2` − `0x3B1`) = 42, which is `glyphIdArray[1]` = 5. `idDelta`
  is 0, so the glyph is 5. U+03B1 reads byte 40, `glyphIdArray[0]` = 7.
- **'D' (`0x44`)**: segment 0 ends at `0x43`, so the search lands on segment 1, whose start `0x3B1` is above `0x44`:
  glyph 0.
- **U+1F600**: above `0xFFFF`: glyph 0.

These are exactly the values the test "cmap format 4 maps by delta and through glyphIdArray" expects.

## glyf: outlines

`loca` gives each glyph's byte range in `glyf`: `numGlyphs + 1` offsets, either u32 (`long_loca`) or u16 holding
half the real offset. `glyphData` returns `glyf[start..end]`, or null when the glyph is out of range, empty
(`start == end`, as for a space) or the range does not fit `glyf`.

Each glyph starts with a 10-byte header: `numberOfContours` (i16) and a bounding box (`glyphBox` returns it as a
`Box`). A non-negative contour count means a simple glyph; -1 means a composite.

`Font.outline` emits the outline to any `sink` that has `moveTo(p)`, `lineTo(p)`, `quadTo(control, p)` and `close()`,
in font units with y up. `rasterize.zig` has two such sinks (`Bounds` and `Sink`); the tests use `PathText`, which
prints commands such as `M0,0 L100,0 Z`.

### Simple glyphs

After the header, a simple glyph has `endPtsOfContours[n]` (the last point index of each contour), an instruction
length and instructions (skipped: zui does no hinting), then three packed arrays: flags, x coordinates,
y coordinates. Each flag byte describes one point:

| Bit | Name | Meaning |
|---|---|---|
| `0x01` | ON_CURVE_POINT | the point is on the curve; otherwise it is a quadratic control point |
| `0x02` | X_SHORT_VECTOR | x delta is one unsigned byte |
| `0x04` | Y_SHORT_VECTOR | y delta is one unsigned byte |
| `0x08` | REPEAT_FLAG | the next byte says how many more points use this same flag |
| `0x10` | X_IS_SAME_OR_POSITIVE | with short: the byte is positive; without short: x delta is 0 (no bytes) |
| `0x20` | Y_IS_SAME_OR_POSITIVE | the same for y |

Coordinates are deltas from the previous point. A delta with neither short nor same takes a signed 16-bit word.
`coordDelta` decodes one delta.

The x array cannot be found without walking every flag, because its length depends on them. So `simpleOutline` makes
two passes: the first walks the flags (and repeat counts) to add up the x array's length, which gives where the y
array starts; the second decodes the points into a buffer allocated from `gpa`. The first pass also rejects a repeat
that runs past the last point.

Example: glyph 6 of the test font has the points (0,100) off, (0,0) on, (100,0) off, (100,100) off. `TestFont.simple`
encodes them as flags `0x34 0x15 0x32 0x34`, x bytes `100`, y bytes `100 100 100`: the first point's x is "same" (0)
and its y is a positive short 100; the second point's y is a short with no positive bit, so -100; and so on.

### On-curve, off-curve and implied points

TrueType contours are on-curve points joined by straight lines, with off-curve points as quadratic control points.
Two off-curve points in a row imply an on-curve point halfway between them. `emitContour`:

1. Starts at the first on-curve point, or at the midpoint of the last and first points if there is none.
2. Walks the rest of the points around the contour. An on-curve point after a control point gives `quadTo`,
   otherwise `lineTo`. An off-curve point after another one first emits `quadTo` to their midpoint.
3. Closes back to the start, with a final `quadTo` if a control point is pending.

For glyph 6 that gives `M0,0 Q100,0,100,50 Q100,100,50,100 Q0,100,0,0 Z`: (100,50) and (50,100) are implied
midpoints. The test "contours starting off-curve, with implied on-curve midpoints" checks this string.

### Composite glyphs

A composite glyph (contour count < 0) is a list of components, each another glyph placed with an offset and maybe a
scale. Each component record has flags, a glyph id, two arguments (bytes or words, flag `0x0001`), and optionally a
scale (`0x0008`), separate x and y scales (`0x0040`) or a 2×2 matrix (`0x0080`), all in F2Dot14 (`f2dot14`: an i16
divided by 16384). Flag `0x0020` says another component follows. `outlineAt` builds a `Transform` per component,
composes it with the parent's with `then`, and recurses.

A hostile font could make a composite include itself, or build a tree that expands to millions of components. Two
limits stop that, both returning `error.InvalidFont`:

- `max_depth` = 8: nesting deeper than that fails. Test glyph 4 refers to itself and hits this limit ("self-
  referencing composites stop with an error").
- `max_components` = 1024: a budget shared by the whole tree, decremented for every component.

## Defensive parsing

Fonts are untrusted input (AGENTS.md). The rules in `Font.zig`:

- Every multi-byte read goes through `be`, which checks bounds and returns null.
- `parseFace` validates every table record against the file length, and `pickCmap` validates subtable sizes, so later
  reads at fixed positions inside them can use `.?`.
- Lookups never fail: an unmapped or bad cmap entry is glyph 0; an out-of-range glyph has no metrics, no box and no
  outline. Outline decoding returns `error.InvalidFont` for broken glyph data, such as contour end points that
  decrease or exceed the point count.

Several tests take a valid font and parse every truncated prefix of it: "every truncation is rejected or safe, never
a crash", "outlines of every truncated font are safe" and "every truncated collection is rejected or safe". Each
prefix must either fail to parse or parse and then answer lookups without reading out of bounds. "corrupt offsets are
rejected" points a table record past the end of the file. `names.zig` has its own truncation test and skips name
records that point outside the table.

Known gaps, tracked in [#127](https://github.com/forinda/z-ui/issues/127): a font with no glyphs but some horizontal
metrics, and a cmap format 12 group whose start glyph id is near the top of the u32 range, can still trip an integer
overflow check.

## From font units to pixels

Glyph coordinates are in font units, `unitsPerEm` to the em. At a size of `size_px` pixels per em, the scale is
`size_px / units_per_em` (`rasterize.glyph`, and `scale` in `src/ui/text/measure.zig` for advances). The test font has
1000 units per em, so its 100-unit square glyph is 1 pixel wide at 10 px.

Font units have y up with the origin at the pen position on the baseline. Masks have y down. `rasterize.glyph` maps
a point with `x * scale + dx` and `top - y * scale`.

Pen positions are fractional: a glyph that starts 0.5 px into a pixel looks different from one that starts on the
pixel edge. `rasterize.glyph` takes `subpixel_x` (0..1) and shifts the outline right by it before rasterizing, so
glyphs keep their exact spacing instead of snapping to whole pixels. At 10 px with `subpixel_x = 0.5`, the 1-pixel
square straddles two pixels and both get coverage 128 ("a subpixel offset spreads the glyph over two pixels").

## Rasterizing an outline

`rasterize.glyph` runs the outline twice:

1. With the `Bounds` sink, which records the minimum and maximum of every point, control points included, so curves
   always fit. The stored `glyf` bounding box is not trusted. No points means no ink: the result is null.
2. With the `Sink` sink, which maps points to canvas pixels and feeds the shared `render/Rasterizer.zig`: `line` for
   lines and `close`, `quad` for curves.

The canvas is the outline's pixel bounds: `floor`/`ceil` of the scaled bounds, with the subpixel shift on x. Its
area is capped at `max_pixels` (4096 × 4096), so an absurd size returns `error.GlyphTooLarge` instead of a huge
allocation. The result is a `GlyphBitmap`: `width`, `height`, `coverage` (one byte per pixel, 0..255, top row first),
and `left`/`top`, the mask's offset from the pen and up from the baseline.

The Rasterizer accumulates signed area and winding per pixel cell and sums each row, which gives exact coverage
without supersampling; curves are flattened to lines first. Its header explains the method. The test "curved glyph
covers its exact area" checks a parabola's coverage against its area (2/3 × base × height) within 1%.

## The glyph cache

Rasterizing is slow next to copying a mask, so `GlyphCache` keeps every mask it makes. The software renderer
(`src/ui/render/software.zig`) calls `GlyphCache.get(font, glyph, size_px, pen_x)` for each glyph command in the draw
list.

The key (`Key`) is:

- `font`: a `FontId`, the index returned by `addFont`.
- `glyph`: the glyph id.
- `size`: the size in 1/64 px, rounded.
- `quarter`: the pen's subpixel position in quarter pixels, 0..3.

`get` rounds `pen_x * 4` to whole quarters. The quarter becomes the subpixel offset (0, 0.25, 0.5 or 0.75) and the
whole part becomes the mask's pixel column. A pen at 2.9 rounds to 12 quarters: pixel 3, offset 0. So each glyph at a
size has at most four masks, and spacing stays within a quarter pixel. Glyphs without ink are cached as null so a
space is not re-measured every frame.

The cache counts the bytes of coverage it holds. When a new mask would go over `budget`, `get` clears the whole cache
and then inserts the new mask. The returned `Placed.mask` pointer is valid only until the next `get`.

## Names

`names.get(table, id, buf)` reads one name from the `name` table as UTF-8 into `buf`. A name usually appears several
times; `get` ranks the records and keeps the best: Windows (platform 3, encoding 1 or 10) US English (`0x409`), then
any other Windows language, then the Unicode platform (0), then Mac Roman (platform 1, encoding 0). Windows and
Unicode strings are UTF-16BE; lone surrogates become U+FFFD. Output is cut at a character boundary if `buf` is too
small.

`names.family` prefers the typographic family (id 16) over the family (id 1), and `names.style` the typographic
subfamily (17) over the subfamily (2). Fonts with many weights set id 1 to "Inter Medium" and id 16 to "Inter"; the
typographic name groups them.

## Finding fonts on the system

`discovery.linuxDirs` lists font directories in the order fontconfig uses, following the
[XDG Base Directory spec](https://specifications.freedesktop.org/basedir-spec/latest/):

1. `$XDG_DATA_HOME/fonts`, or `~/.local/share/fonts` when it is unset or empty.
2. `~/.fonts`.
3. `fonts` under each entry of `$XDG_DATA_DIRS`, default `/usr/local/share:/usr/share`.

`discovery.scan` walks those directories recursively and adds every face of every `.ttf`, `.otf` and `.ttc` file
(case-insensitive) to a `Catalog` of `Entry` values: family, style, path, face index, `fixed_pitch`, and `outlines`
(has `glyf` and `loca`). Missing directories and malformed files are skipped.

Scanning does not read whole files. `addFile` reads the first 12 bytes and, for a collection, the face offsets.
`describeFace` reads each face's table directory, then only the `name` table (at most `max_name_table`, 128 KiB) and
the first 16 bytes of `post`. A large CJK collection costs a few small reads.

## The font setting and fallback

Applications take a font setting the way editors do: comma-separated entries, tried left to right. swala reads it
from `$SWALA_FONT` (`src/editor/main.zig`). `discovery.resolve` turns it into an ordered list of `Source` values.
Each entry is trimmed of spaces, tabs and quotes, and is one of:

- a generic name: `monospace` is `.bundled_mono`; `sans-serif`, `sans` and `system-ui` are `.bundled_sans`;
- a path, if it starts with `~` or contains `/` or `\`: `.file`;
- otherwise a family name, looked up in the catalog case-insensitively. `findFamily` prefers a face whose style is
  Regular, Book, Normal or Roman, else the family's first face. Faces without TrueType outlines are skipped.

Unknown families are dropped. With no catalog (discovery off) only paths and generics resolve. The caller's `last`
source is appended unless the list already has it, so there is always a bundled font at the end. `wantsCatalog` says
whether a setting names any family; if not, swala skips the scan.

`discovery.load` reads each source: bundled fonts from memory, files with `readFileAlloc` (up to 64 MiB, `~/`
expanded with `home`). A file that is missing, malformed, or has no `glyf` outlines is logged with a warning and
skipped, so a bad entry falls through to the next one. `Loaded` owns the file bytes the fonts borrow.

The result is a fallback chain. `pick` in `src/ui/text/measure.zig` takes each code point from the first font whose
cmap maps it, and uses the first font's `.notdef` when none does.

## Bundled fonts

`bundled.zig` embeds two fonts with `@embedFile`, so text shows on any system without discovery:

- `mono`: JetBrains Mono Regular 2.304 (<https://github.com/JetBrains/JetBrainsMono>), for code.
- `sans`: Inter Regular 4.1 (<https://github.com/rsms/inter>), for UI text.

Both are TrueType (`glyf`) builds and both are under the SIL Open Font License 1.1, not the MPL that covers zui's
code. The license texts sit beside the files: `src/ui/font/bundled/JetBrainsMono-OFL.txt` and `Inter-OFL.txt`. The
bytes only end up in a binary that references them. The tests check that both parse, map Latin letters, rasterize
every printable ASCII glyph, report their family names, and that mono has one advance width and says so in `post`.

## Deliberate limits

These are marked in the code, most with `ponytail:` comments:

- **No CFF outlines** (`Font.hasOutlines`, issue #34). `.otf` fonts with `CFF ` tables parse but draw nothing;
  `load` and `findFamily` skip them.
- **No hinting.** Glyph instructions are skipped in `simpleOutline`; outlines are scaled as they are.
- **No kerning or shaping** (`src/ui/text/measure.zig`). Text advances by `hmtx` widths only; `kern`, `GPOS` and
  `GSUB` are recorded but unread. The comment calls this fine for monospaced code.
- **Composite point matching** (`outlineAt`). Components placed by matching point indices instead of offsets are put
  at the origin.
- **Cache eviction clears everything** (`GlyphCache.get`). One frame of re-rasterizing; LRU if profiles show
  thrashing.
- **Approximate non-zero fill** (`render/Rasterizer.zig`). Winding is clamped to 1, which is exact for glyphs unless
  overlapping contours run in opposite directions.
- **Mac Roman** (`names.fromMacRoman`): only the ASCII half; other bytes become U+FFFD.
- **Rescan on every start** (`discovery.scan`): about 8 ms warm, about 350 ms cold for ~1000 faces. A cache keyed by
  directory mtimes, as fontconfig has, would fix it.
- **Fallback per code point** (`measure.pick`) walks the font list for each character.
- **Linux directories only**: `linuxDirs` is the only directory list so far.
