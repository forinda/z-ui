# z-ui research

Goal: lean, composable, cross-platform desktop UI framework in Zig (0.17), built
from the ground up, good enough to host a VS Code–class text editor without
Electron weight.

Research date: 2026-12-02. Toolchain in repo: Zig 0.17.0.

| File | Topic |
|------|-------|
| [01-prior-art.md](01-prior-art.md) | Existing frameworks/editors to learn from (GPUI/Zed, Ghostty, DVUI, Capy, Clay, Dear ImGui, Flow) |
| [02-platform-and-rendering.md](02-platform-and-rendering.md) | Windowing, input, GPU backends, shaders |
| [03-text.md](03-text.md) | Fonts, shaping, rasterization, glyph atlas |
| [04-ui-model-layout-widgets.md](04-ui-model-layout-widgets.md) | Immediate vs retained, layout engine, widget set |
| [05-editor-core.md](05-editor-core.md) | Buffer data structures, syntax, LSP — what the editor needs from the framework |
| [06-a11y-shipping-docs-wasm.md](06-a11y-shipping-docs-wasm.md) | Accessibility, packaging per OS, autodoc, WebAssembly |

## Headline findings

1. **The proven shape for "fast native editor" is: own the pixels, use the OS
   only for window/input/clipboard/IME/a11y.** Zed (GPUI) and Ghostty both do
   this. Native-widget toolkits (Capy-style) cannot give you VS Code's look
   and feel on every OS.
2. **Text is the hardest part, not widgets.** Shaping, fallback fonts, IME,
   subpixel positioning and a glyph atlas are where most of the effort goes.
   Budget for it explicitly.
3. **Separate the layers so each is replaceable**: platform (window/events) →
   renderer (draw list → GPU) → text → layout → widgets → app. A draw list
   (flat array of rects/glyphs/images with clip) is the seam that makes
   backends, testing and WASM cheap.
4. **Hybrid UI model** is the sweet spot for an editor: immediate-mode style API
   (code is the UI, no callback soup) over cached layout/state keyed by
   stable IDs (DVUI, Clay, GPUI all land near here).
5. **Platform layer: start on SDL3, keep it behind an interface; go native per
   OS only where SDL falls short** (IME, menus, file dialogs are fine in SDL3;
   decorations/macOS polish may need native later).
6. **Renderer: one small backend first.** SDL3 GPU (Vulkan/Metal/D3D12) or
   OpenGL 3.3 core. Both work; trade-offs in 02.
7. **Docs are free**: `getEmittedDocs()` + `addInstallDirectory` gives a
   `zig build docs` step. **WASM is cheap later if the draw list is the seam.**

## Decision (2026-12-02): pure Zig, native per OS

Chosen over "SDL3 + C libraries". Only OS-provided APIs are linked
(Win32/D3D, Cocoa/Metal via objc runtime, Wayland/X11/Vulkan/EGL on Linux).
No SDL, FreeType, HarfBuzz. Motivation: understand how every layer works and
binds together; be able to build and maintain it solo. Consequences:

| Layer | Plan |
|-------|------|
| Window/input/IME/clipboard | Own backend per OS: Win32, Cocoa (objc msgSend from Zig), Wayland (+ X11?) |
| GPU | Own thin backends; candidates Vulkan (Linux/Windows), Metal (macOS), D3D11/12 or OpenGL fallback |
| Text | Own font engine in Zig: TrueType/OpenType parse, outline rasterizer, kerning + GSUB ligatures. Complex scripts/colour emoji later |
| Layout | Own flexbox-lite in Zig, Clay as reference |
| Syntax | tree-sitter allowed (only C dependency, for now) |
| A11y | AccessKit needs Rust lib: likely talk to UIA / NSAccessibility / AT-SPI directly, later |

Superseded proposal (SDL3 + C libs) kept below for reference.

## Original proposal (not chosen)

| Layer | Pick | Why |
|-------|------|-----|
| Window/input/IME/clipboard/dialogs | SDL3 (vendored via Zig build) | One dep, all 3 OSes + web, mature IME |
| GPU | SDL3 GPU API | Vulkan/Metal/D3D12 without writing 3 backends |
| Shaping | HarfBuzz (or kb_text_shape for leaner) | Correct ligatures/complex scripts |
| Rasterization | FreeType (or stb_truetype for MVP) | Hinting, quality, colour emoji |
| Layout | Own flexbox-lite in Zig, Clay as reference | ~1–2k LOC, full control |
| Syntax | tree-sitter (C, builds with Zig) | Industry standard, incremental |
| A11y | AccessKit C bindings (later) | Only realistic cross-platform option |
