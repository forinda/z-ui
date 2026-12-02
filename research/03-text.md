# 03 — Text

Text quality is what users notice first in an editor. Pipeline:

```
UTF-8 → segmentation (graphemes, words, line breaks, bidi)
      → font selection + fallback (emoji, CJK)
      → shaping (glyph ids + advances + clusters; ligatures like => !=)
      → rasterization (glyph bitmaps, grayscale or subpixel)
      → atlas (GPU texture, LRU eviction)
      → quads in draw list
```

## Components

| Stage | Options | Notes |
|-------|---------|-------|
| Segmentation | kb_text_shape, ICU (too big), own UAX#29 tables | kb_text_shape includes segmentation |
| Shaping | **HarfBuzz**, kb_text_shape (single header, ~28k LOC) | HarfBuzz is the reference; kb_text_shape leaner, also usable as a HarfBuzz backend |
| Rasterization | **FreeType**, stb_truetype, OS (CoreText/DirectWrite) | FreeType for hinting & colour emoji; stb_truetype fine for MVP |
| Font discovery | fontconfig (Linux), CoreText, DirectWrite | Needed for system fonts + fallback; MVP can bundle fonts |

Ghostty already builds FreeType + HarfBuzz + fontconfig through `build.zig`;
reuse its approach (or its packages).

## Editor-specific
- Monospace fast path: cache shaped runs per line; most code is ASCII.
- Subpixel positioning: cache 3–4 horizontal subpixel variants per glyph.
- Cursor/selection mapping needs cluster info from shaping (not byte = glyph).
- IME: preedit text drawn inline at caret; caret rect reported to OS
  (`SDL_SetTextInputArea`).
- Bidi can be deferred, but keep the shaping API run-based so it fits later.

## Recommendation
MVP: stb_truetype + bundled font + ASCII/Latin, atlas, run cache.
Then: HarfBuzz + FreeType + system font discovery + fallback.
Keep `TextShaper` and `GlyphRasterizer` as separate seams.

## Sources
- https://github.com/harfbuzz/harfbuzz
- https://hackage.haskell.org/package/kb-text-shape (kb_text_shape overview)
- https://ghostty.org/docs/about
