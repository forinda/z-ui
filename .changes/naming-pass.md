**Names that say what they hold** (#851). Search and replace:
- a key event's key: `.key = .{ .key = .tab }` is `.key = .{ .sym = .tab }`, `e.key.key` is `e.key.sym`;
- a platform window's pixel buffer (`Window.frame()`'s type) is `Buffer`, not `Frame`;
- a theme's text sizes are `text_sizes`, their smallest `caption`: `f.theme.text.small` is `f.theme.text_sizes.caption`, `f.theme.text.body` is `f.theme.text_sizes.body`;
- `f.popTheme()` is `f.pop()`, ending either `pushTheme` or `pushStyle`;
- every `begin*` returns what its `.end()` closes: `const p = try w.beginPanel(...)` then `p.rect` and `p.end()` (was `w.endPanel(f)`); `if (try w.beginDialog(...)) |d|` then `d.rect` and `try d.end()` (was `w.endDialog(f)`), the same for `beginPopup`; `try fld.end()` for `w.endField(f, fld)`, and the same for expanders, reveals, fades, view stacks, navigation views, docks, dock layouts and the preferences dialog; an expander row: `const row = try g.beginExpanderRow(...)`, `if (row.open)` its rows, `try row.end()`;
- `f.redraw_in = ms` is `f.redrawIn(ms)` (the soonest asked wins);
- a grid cell's `.justify` and `.alignment` are `.main_align` and `.cross_align`;
- `f.content` (the window less zui's title bar) is `f.client`;
- `f.add(command)` is `f.draw(command)`; SVG and PDF draw into anything with `draw(DrawList.Command)`.
