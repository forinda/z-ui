# 04 — UI model, layout, widgets

## UI model

| Model | Example | For an editor |
|-------|---------|---------------|
| Retained tree + callbacks | Qt, GTK, DOM | Heavy, lots of ownership plumbing in Zig |
| Pure immediate mode | Dear ImGui, microui | Simple; awkward for layout-before-paint, a11y, animations |
| **Hybrid (immediate API, cached state by ID)** | DVUI, Clay, GPUI | Code is the UI, plus layout pass and persistent state |
| Reactive signals | Floem, SolidJS | Nice, but adds a runtime; can be layered on later |

**Recommendation: hybrid.** Each frame the app declares the tree; the
framework keys persistent state (scroll offset, focus, animation, text
cursor) by a stable ID (`@src()` + user key, à la DVUI), runs layout, emits a
draw list. Frame-arena allocator for the per-frame tree = near-zero alloc
cost and trivial cleanup — a natural fit for Zig.

Composability rule: a widget is a plain function `fn(ui: *Ui, opts) Result`.
Bigger widgets are just functions calling smaller ones. No inheritance, no
vtables except at backend seams.

## Layout
Flexbox subset covers almost all editor chrome:
- direction row/column, gap, padding
- sizing: fixed / fit-content / grow(weight) / percent, min/max
- alignment main/cross
- scroll containers, clip
- absolute/floating (popups, tooltips, autocomplete)

Clay does exactly this in ~2–4k lines of C. Port or wrap.

## Widget inventory (by editor need)

**Tier 0 — primitives:** box/rect (bg, border, radius, shadow), text label,
image/icon, clip/scroll region, spacer.

**Tier 1 — controls:** button, icon button, checkbox, toggle, radio, slider,
single-line text input, dropdown/select, tooltip, scrollbar, progress,
separator.

**Tier 2 — containers:** row/column/stack, split pane (resizable), tabs, tree
view (virtualized), list (virtualized), popup/menu/context menu, modal,
panel/sidebar, status bar.

**Tier 3 — editor-grade:** multi-line code editor view (virtualized lines,
gutter, multi-cursor, selections, IME, decorations), command palette (fuzzy
list), minimap, terminal view (could embed libghostty-vt).

**Cross-cutting:** theming (token-based, VS Code theme JSON importable later),
focus & keyboard navigation, keybinding/command system, DPI scaling,
animation (simple tweens), drag & drop.

## Sources
- https://github.com/nicbarker/clay
- https://github.com/david-vanderson/dvui
