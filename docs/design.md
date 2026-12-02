# z-ui design

Status: draft, 2026-12-02. Background and references: [end of this document](#background-and-references).

## Intent

A lean, composable, cross-platform desktop UI framework written in Zig,
built from the ground up. First real consumer: a fast, VS Code–class text
editor without Electron's weight.

**Editor-first.** The editor, **swala**, is the product that drives the framework: every
milestone ends in something usable in the editor. The framework (`zui`,
`src/ui/`) lives in the same repo as a separate Zig module that never imports
editor code (`src/editor/`). Once swala is ready it moves to its own repo
(`git subtree split` of `src/editor/`) and depends on zui as a Zig package;
zui stays in this repo. Same app-drives-framework path Zed (GPUI) and
Ghostty (libghostty) took.

Why from scratch: the author wants to understand how every layer works and
binds together, and to be able to build and maintain it alone. Learning and
control beat time-to-market.

## Goals
- Runs natively on Linux (Wayland), Windows, macOS from one codebase.
- Small, readable code: each layer understandable in an afternoon.
- Composable widgets: a widget is a plain function; bigger widgets call smaller ones.
- Fast enough for an editor: idle at ~0% CPU, smooth scroll, instant input.
- Documented: autodoc API reference + "how it works" notes per layer.

## Non-goals (for now)
- Native OS look (we draw everything ourselves).
- Complex-script shaping (Arabic, Indic), colour emoji, bidi.
- GPU rendering (later epic), WebAssembly (later epic), mobile.

## Anti-goals
- Pulling in C/Rust libraries to skip understanding. Exception: tree-sitter.
- Framework-shaped bloat: retained object trees, callbacks everywhere, vtables
  except at OS/renderer seams.

## Constraints
- Zig 0.17. Only OS-provided interfaces are used: Wayland wire protocol over a
  Unix socket (no libwayland), Win32/GDI, Cocoa via the Objective-C runtime.
- Only third-party C dependency allowed: tree-sitter (editor, later).
- License: MPL-2.0 (file-level copyleft, notices must be kept, commercial use allowed).

## Approaches considered

| Area | Options | Picked | Why |
|------|---------|--------|-----|
| Platform | SDL3 + C libs / pure Zig per OS | **Pure Zig per OS** | Understanding and control |
| Text | Own font engine / OS text APIs | **Own font engine** | Same look everywhere; Linux has no pure OS option |
| Pixels | Software first / OpenGL first / Vulkan first | **Software first** | Shares the coverage rasterizer with fonts; ~200 lines to first pixels; GPU later behind the same draw list |
| UI model | Retained / immediate / hybrid | **Hybrid** | Immediate-style API, state kept by stable ID, per-frame arena |

## Architecture

```
app code
  └─ widgets        (plain functions)
      └─ ui core    (frame, IDs, state store, input routing, focus, layout, theme)
          ├─ text   (UTF-8, segmentation, line layout, hit testing)
          │   └─ font (TrueType/OpenType parse, rasterize, shape, glyph cache)
          └─ draw list (rects, rounded rects, glyphs, images, clips)
              └─ renderer: software (now) | GPU (later)
                  └─ platform: wayland | win32 | cocoa  (window, input, IME, clipboard, present)
```

Seams (the only interfaces): `Platform` backend, `Renderer` backend.
Everything else is concrete code.

## Future: AI agents and collaboration (not built yet, designed for now)

swala will support AI editing / agent harnesses and real-time collaboration
(JetBrains Code With Me / VS Code Live Share style, but simpler to join).
Neither is built early, but these foundations are cheap now and expensive
to retrofit:

- **Edits are operations, not mutations.** Every buffer change is an
  operation with an author (local user, remote peer, agent) and a replica
  id + Lamport clock, so the buffer can become a CRDT without a rewrite.
  Undo is per author.
- **Anchors.** Positions that survive concurrent edits. Needed for remote
  cursors, AI inline diffs, diagnostics, decorations.
- **Headless editor core.** Buffer, selections, commands run without UI, so
  agents, tests and remote peers drive the same model the view renders.
- **Everything is a named command** with structured arguments. Keybindings,
  palette, agents and remote peers all invoke the same commands. Exposed
  later over JSON-RPC (agent protocols such as MCP/ACP, collaboration server).
- **Proposed edits.** An edit set can be shown as a pending diff
  (accept/reject) before applying: used by agents and review.
- **zui requirements:** thread-safe redraw wake (streaming responses,
  network), per-user coloured cursors/selections, ghost text, inline diff
  decorations, presence avatars. All fall out of decorations + layers.

## Debugging and agent access

AI agents (and people) must be able to see and drive a running zui app
for debugging: read what is on screen, what each widget is, and send
input. We own every pixel and the widget tree, so no screen scraping:

- **Semantic tree.** Every frame, UI core records each widget's role,
  label, state and bounds. One tree feeds screen readers (E12), the
  inspector, the debug server and tests.
- **Input as data.** Platform backends turn OS events into one `Event`
  type. Injected events (debug server, tests) take exactly the same path.
- **Headless backend.** A platform backend with no compositor: renders
  into memory, takes injected events. CI and agents run the real UI.
- **Debug server** (opt-in, `-Ddebug-server`, never in release builds by
  default): JSON-RPC 2.0 on a Unix socket, exposed as MCP tools:
  `screenshot` (PNG of the framebuffer), `tree` (semantic tree as JSON),
  `click`, `type`, `key`, `scroll`, `wait_idle`. Binds to a socket only
  the user can open; no network listener.
- **OS accessibility** (E12) exports the same tree to AT-SPI, UIA and
  NSAccessibility, so generic desktop agents see it too.

## Left to the builder
Module/file layout inside `src/`, exact API names, test layout, story order
within an epic. Roadmap: [`roadmap.md`](roadmap.md).

## Background and references

Refined from local research notes (2026-12-02). What each layer learns from, and where to read more.

**Prior art**
- Zed / GPUI: describe primitives (quads, glyph sprites, shadows) as data, batch them, few shaders; flexbox layout;
  8 ms frame budget. <https://zed.dev/blog/videogame>
- Ghostty: Zig core library + thin native shells (AppKit, GTK); dedicated renderer thread; its `src/font/` is the
  best Zig reference for a font stack. <https://ghostty.org/docs/about>
- DVUI: most active Zig immediate-mode GUI; IDs from `@src()`, persistent per-widget state. Read before designing
  the widget API. <https://github.com/david-vanderson/dvui>
- Clay: flexbox-like layout in one C header, outputs flat render commands: the layout → draw list seam we want.
  <https://github.com/nicbarker/clay>
- Capy (native OS widgets): rejected direction; can't give one consistent look.
- Flow Control: Zig editor with hybrid rope/piece-table buffer and tree-sitter. <https://git.flow-control.dev/neurocyte/flow>

**Platform (Wayland first)**
- Wire format and protocol: <https://wayland.freedesktop.org/docs/html/ch04.html>, protocol XML in
  wayland and wayland-protocols repos (xdg-shell, text-input-v3, fractional-scale-v1, cursor-shape-v1).
- Must provide: window, DPI, idle-at-0%-CPU event loop, keyboard + IME, pointer + precise scroll, clipboard,
  cursors, drag and drop, multiple windows.

**Rendering**
- Software first: one coverage rasterizer shared by shapes and glyphs; present via `wl_shm` / GDI DIB / CGImage.
- GPU later behind the same draw list; UI needs only 2–3 shaders (coloured quad, rounded-rect SDF, glyph atlas).

**Text**
- Pipeline: UTF-8 → segmentation (UAX #29, #14) → font selection/fallback → shaping (cmap, kern/GPOS, GSUB) →
  rasterization → glyph cache → quads.
- Specs: OpenType <https://learn.microsoft.com/typography/opentype/spec/>, TrueType outlines (Apple TrueType
  Reference Manual), Unicode annexes <https://www.unicode.org/reports/tr29/>, <https://www.unicode.org/reports/tr14/>.
- References to read (not depend on): stb_truetype (rasterizer), kb_text_shape (shaping), HarfBuzz (behaviour).
- Editor needs cluster ↔ x mapping for carets, subpixel x offsets, inline IME preedit.

**UI model and layout**
- Hybrid: immediate-style API, state kept by stable ID, per-frame arena. Flexbox subset: row/column, gap, padding,
  fixed/fit/grow/min/max, align, scroll, floating layers.

**Editor core (swala)**
- Rope with line summaries and snapshots (Zed SumTree idea); tree-sitter parses from the rope through its read
  callback. <https://tree-sitter.github.io/tree-sitter/>

**Later**
- Accessibility: talk to AT-SPI (Linux), UI Automation (Windows), NSAccessibility (macOS); AccessKit as the
  reference design. Widgets carry role/label/state from the start.
- Docs: `zig build docs` via `getEmittedDocs()` + `addInstallDirectory`, hosted on GitHub Pages.
- WebAssembly: keep the draw list as the seam; a small JS host renders it with WebGL2/Canvas.
- Shipping: Zig cross-compiles; macOS needs SDK frameworks (build on macOS CI). AppImage, zip/MSIX, .app/.dmg.
