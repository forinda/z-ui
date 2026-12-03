# How it works

One note per layer, written to be read next to the code. Bottom up:

1. [Wayland](wayland.md): the window, without libwayland. Wire format, objects, shared-memory buffers, frame
   callbacks, HiDPI.
2. [Renderer](renderer.md): draw list to pixels. Premultiplied ARGB, blending in linear light, the coverage
   rasterizer, clipping, golden-image tests.
3. [Font engine](font-engine.md): TrueType/OpenType tables, cmap, glyf outlines, glyph rasterizing and cache, system
   font discovery and fallback.
4. [Text and frames](text-and-frames.md): UTF-8, grapheme clusters, measuring and drawing text, the per-frame arena
   and the frame loop, layout (rows and columns), and swala as the worked example.
5. [Editor core](editor-core.md): swala's model without a window. The rope, edits as operations, anchors, undo per
   author, selections, commands.
6. [Debug server](debug-server.md): driving a running app over a Unix socket: screenshots, the semantic tree,
   injected input.

Decisions and their reasons are in [design.md](../design.md); what comes next is in [roadmap.md](../roadmap.md).
Each note lists the layer's deliberate limits (`ponytail:` comments in the code).
