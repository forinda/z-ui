# 02 — Platform layer and rendering

## What the platform layer must provide
Window create/resize/DPI scale, event loop (wait vs poll — an editor must
idle at ~0% CPU), keyboard (keycodes + text input), **IME composition**,
mouse/trackpad (precise scroll), clipboard, cursor shapes, file dialogs,
drag-and-drop, multiple windows, high-DPI, native menus (macOS), timers.

## Options

| Option | Pros | Cons |
|--------|------|------|
| **SDL3** | Win/macOS/Linux(X11+Wayland)/web; IME, clipboard, dialogs, DnD, GPU API built in; builds with Zig (castholm/SDL port) | C dependency (~1 MB); some native polish (macOS menus, title bar) limited |
| GLFW | Small | No IME composition events, no dialogs, no GPU API |
| wio (Zig) | Pure Zig, targets 0.17, Metal/Vulkan/D3D11/GL handles | Young; two forks with same name; IME coverage unclear |
| zinit / RGFW / zwl | Small/pure | Immature |
| Native per OS (Win32 / Cocoa via objc / Wayland+X11) | Total control, smallest binary | 3–4× work; Wayland alone is large |

**Recommendation:** SDL3 behind a thin `Platform` interface. Replace per-OS
later only if a concrete gap appears. Ghostty shows native shells are
viable when needed.

## GPU backend options

| Option | Pros | Cons |
|--------|------|------|
| **SDL3 GPU** | One API → Vulkan/Metal/D3D12; thin; comes with SDL3 | Needs per-backend shader blobs (SDL_shadercross: HLSL/SPIR-V → MSL/DXIL); no WebGPU |
| OpenGL 3.3 core | Simplest, one shader language, runs everywhere incl. WebGL2 | Deprecated on macOS (still works); driver quirks |
| WebGPU (wgpu-native / Dawn) | Same API desktop + browser | Large dependency (Dawn huge, wgpu-native is Rust) — against leanness |
| sokol_gfx | Tiny, GL/Metal/D3D11/WebGPU | Another C dep; overlaps SDL |
| Raw Vulkan/Metal/D3D | Max control | 3 backends to maintain |
| Software rasterizer | Zero GPU deps, great for tests | Too slow at 4K for editor scroll |

UI rendering needs only: textured + colored quads, rounded-rect SDF, glyph
atlas sampling, scissor/clip, maybe blur for shadows. **Two or three shaders
total.** Backend choice is therefore low-risk if the renderer consumes a
backend-neutral draw list.

**Recommendation:** draw list → `Renderer` interface. First backend: SDL3 GPU
(or GL 3.3 if shader cross-compilation is annoying early). Add a software
backend for headless golden-image tests.

## Frame model
- Redraw only on event/animation/timer (`SDL_WaitEventTimeout`), never
  busy-loop.
- Target 8 ms frame budget (GPUI). Damage tracking is optional later; full
  redraw of a UI is cheap on GPU.
- Render on main thread first; separate render thread (Ghostty) only if
  profiling demands.

## Sources
- https://wiki.libsdl.org/SDL3/CategoryGPU
- https://codeberg.org/y0z0ng/wio
- https://github.com/ypsvlq/wio
- https://github.com/mdmrk/zsdl
