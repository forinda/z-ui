# 05 — Editor core (what the framework must support later)

Not part of the framework itself, but drives its requirements.

## Text buffer
| Structure | Used by | Notes |
|-----------|---------|-------|
| Gap buffer | Emacs | Simple; bad for multi-cursor far apart |
| **Piece table / piece tree** | VS Code | Fast load (mmap original), cheap undo |
| **Rope** | Zed, Helix, Xi | Balanced tree, O(log n) edits, easy snapshots for threads |
| Hybrid rope/piece table | Flow (Zig) | Reference implementation in Zig |

Recommendation: rope of ~1 KB leaves with line-count summaries (Zed-style
SumTree idea). Immutable snapshots let syntax/LSP threads read without locks.

## Syntax
- tree-sitter: incremental parsing, highlighting queries, folds, selections.
  Official Zig bindings exist (`zig-tree-sitter`); C core builds with Zig.
- Parse from a rope via tree-sitter's read callback — no flattening.

## Language features
- LSP client (JSON-RPC over stdio) — completion, diagnostics, go-to-def.
- Process spawning, file watching, async IO: Zig std (0.16+ `std.Io`).

## Requirements this puts on z-ui
- Virtualized rendering of very long lists/lines.
- Text layout API returning cluster ↔ x mapping for hit testing.
- Decorations/overlays (squiggles, inline hints, highlights) on text runs.
- Background work → wake the UI loop (thread-safe `ui.requestRedraw()`).
- Fast keybinding dispatch with chords.

## Sources
- https://git.flow-control.dev/neurocyte/flow
- https://tree-sitter.github.io/tree-sitter/
- https://github.com/tree-sitter/zig-tree-sitter
- https://zed.dev/blog/syntax-aware-editing
