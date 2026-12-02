# 01 — Prior art

## GPUI (Zed editor, Rust)
- Built because existing 2D GPU libs (Pathfinder) were too slow for 120 FPS.
- Primitives (quads, shadows, glyph sprites, paths) described as data on CPU,
  batched and drawn in parallel on GPU. Very few shader types.
- Pipeline: entities → element tree → flexbox layout (Taffy) → paint → scene →
  platform renderer (Metal on macOS, DirectX on Windows, Vulkan/blade on Linux).
- Hybrid model: element tree rebuilt each frame, state lives in entities.
- **Take:** primitive-batching renderer design, 8 ms frame budget as a
  target, text as sprite atlas with subpixel variants.
- https://zed.dev/blog/videogame
- https://github.com/zed-industries/zed/blob/main/crates/gpui/README.md

## Ghostty (terminal, Zig)
- Core `libghostty` (C ABI, Zig) does terminal + font + rendering.
- Thin native app shells: Swift/AppKit on macOS, Zig+GTK4 on Linux. `apprt`
  abstraction between core and shell.
- Dedicated renderer thread (Metal or OpenGL) and IO thread per surface.
- **Take:** proof Zig handles this class of app; "core library + thin
  platform runtime" split; Zig build system bundling C deps (FreeType,
  HarfBuzz, fontconfig) works in practice. Ghostty's `src/font/` is the best
  Zig reference for shaping/atlas code.
- https://ghostty.org/docs/about
- https://mitchellh.com/writing/ghostty-and-useful-zig-patterns

## DVUI (Zig, immediate mode)
- Most active Zig GUI lib (≈100 commits/month in 2026). Targets Zig 0.16.
- Backends: SDL2, SDL3, Raylib, web, new `wio` backend. AccessKit integration.
- Immediate-mode API with persistent per-widget data keyed by ID.
- **Take:** read it before designing the widget API — it has solved
  Zig-specific ergonomics (IDs from `@src()`, allocator handling). Could also
  be a fallback if building from scratch stalls.
- https://github.com/david-vanderson/dvui
- https://david-vanderson.github.io/log/2026

## Capy (Zig, native controls)
- Wraps OS widgets (GTK, Win32, Cocoa). Not production ready, behind Zig master.
- **Reject as direction:** native controls cannot give a consistent VS Code-like
  look, and editors need custom-drawn text anyway.
- https://github.com/capy-ui/capy

## Clay (C, layout only)
- Single-header flexbox-like layout, microsecond layout, outputs a flat list
  of render commands; renderer-agnostic. Text wrapping, scroll containers,
  aspect ratio.
- **Take:** exactly the "layout → render commands" seam we want. Either
  use it directly via `@cImport` or port its algorithm to Zig.
- https://github.com/nicbarker/clay

## Dear ImGui / microui
- Immediate mode, superb for tools; weak at styling, a11y, rich text.
- **Take:** ID stack, draw list with clip rects, vertex/index batching.

## Flow Control (Zig text editor)
- Terminal editor in Zig; hybrid rope/piece-table buffer, tree-sitter
  (`treez`), hundreds of cursors.
- **Take:** Zig reference for editor core (05).
- https://git.flow-control.dev/neurocyte/flow

## Others worth a skim
- Lapce/Floem (Rust): reactive signals + wgpu; VS Code-like editor.
- Sublime Text: custom C++ toolkit + Skia; proof a tiny custom toolkit wins.
- Flutter: retained render tree + layer compositing; overkill here.
