// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala: the editor application, built on zui.
//!
//! For now: `swala <file>` shows the file read-only, with line numbers,
//! in a window; the wheel or touchpad scrolls it. The file is mapped, not
//! read (`rope.Rope.fromFile`), so any size opens at once; line numbers
//! show once its lines are counted in the background.

const std = @import("std");
const zui = @import("zui");
const log = @import("log.zig");
const lines = @import("lines.zig");
const Rope = @import("rope.zig").Rope;

/// Every message is compiled in; `log.logFn` filters at run time.
pub const std_options: std.Options = .{ .log_level = .debug, .logFn = log.logFn };

const theme = struct {
    const background = zui.Color.hex(0x1e1e2e);
    const gutter = zui.Color.hex(0x181825);
    const line_number = zui.Color.hex(0x6c7086);
    const text = zui.Color.hex(0xcdd6f4);
    const scrollbar: zui.Scroll.BarStyle = .{
        .track = .hexa(0x00000000),
        .thumb = .hexa(0x6c708660),
        .thumb_hot = .hexa(0x9399b2a0),
    };
};

/// Text size in logical pixels.
const font_size = 14;

const View = struct {
    /// Fallback chain, primary first; line metrics come from the primary.
    faces: []const zui.text.Face,
    lines: lines.Lines,
    /// Columns of the widest line, for the horizontal scroll range: of
    /// the whole text when it is small enough to measure, otherwise of
    /// the lines shown so far (the range grows as wider lines show).
    // ponytail: columns × the width of "0" is right for monospace text;
    // wide characters from fallback fonts (CJK, emoji) are wider, so the
    // end of such lines can be out of reach. Text layout (E4) will
    // measure lines.
    widest: usize,

    /// Texts up to this size are measured whole for `widest`.
    const measured = 64 << 20;

    fn init(gpa: std.mem.Allocator, faces: []const zui.text.Face, text: *const Rope) !View {
        const widest = if (text.len() <= measured) try lines.widest(gpa, text) else 0;
        return .{ .faces = faces, .lines = .init(text), .widest = widest };
    }

    fn build(v: *View, f: *zui.Ui.Frame) !void {
        f.cursor = .text; // the whole window is text, for now
        const s = f.scale;
        const size = font_size * s;
        // One line height from the primary font (not lineMetricsFor): line
        // positions stay arithmetic; a taller fallback glyph (emoji, CJK)
        // may reach into the next line, as in other code editors.
        const m = zui.text.lineMetrics(v.faces[0].font, size);
        const line_h = @ceil(m.height);
        const digit = zui.text.width(v.faces, "0", size);
        // Until a big file's lines are counted, the count and line starts
        // are estimates; frames keep coming so the numbers show once
        // known.
        // ponytail: a frame per refresh while counting (tens of seconds
        // for tens of GB); a wakeup from the counting thread would do.
        const known = v.lines.known();
        if (!known) f.redraw = true;
        const count = v.lines.count();
        const digits: f32 = @floatFromInt(std.fmt.count("{d}", .{count}));
        const gutter_w = @round((digits + 2) * digit);
        const pad = @round(4 * s);

        // A row: the gutter, then the text in the rest. The text scrolls
        // both ways inside its viewport; the gutter follows it vertically
        // only.
        var l: zui.layout.Layout = .init(f.arena);
        const window = try l.node(.none, .{ .width = .grow, .height = .grow });
        const gutter = try l.node(window, .{ .width = .fixed(gutter_w), .height = .grow });
        const text = try l.node(window, .{ .width = .grow, .height = .grow });
        l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
        const gutter_view = l.rect(gutter);
        const text_view = l.rect(text);
        // Room for the scrollbars after the last column and line.
        const bar = @round(10 * s);
        const content_w = @as(f32, @floatFromInt(v.widest + 2)) * digit + bar;
        const content_h = @as(f32, @floatFromInt(count)) * line_h + 2 * pad + bar;
        // The gutter scrolls the text too, as in every editor.
        // The scroll offset is the text view's state, kept by zui.
        const text_id = f.id(@src(), 0);
        const scroll = try f.state(zui.Scroll, text_id);
        const bounds: zui.Scroll.Bounds = .{
            .hit = l.rect(window),
            .view = text_view,
            .content_w = content_w,
            .content_h = content_h,
            .step = 3 * line_h,
            .bar = bar,
        };
        try scroll.update(f, text_id, bounds);

        try f.add(.{ .rect = .{ .rect = l.rect(window), .color = theme.background } });
        try f.add(.{ .rect = .{ .rect = gutter_view, .color = theme.gutter } });

        // Only the visible lines: line i spans pad + i * line_h, scrolled.
        const range = lines.visible(scroll.y, f.height, pad, line_h, count);

        // What it is, for tests, agents and (later) screen readers.
        try f.beginNode(.{ .role = .window, .label = "swala", .bounds = l.rect(window) });
        try f.describe(.{ .role = .group, .label = "line numbers", .bounds = gutter_view });
        var shown_buf: [64]u8 = undefined;
        const shown = if (range.end <= range.first)
            "no lines"
        else if (known)
            std.fmt.bufPrint(&shown_buf, "lines {d}-{d} of {d}", .{ range.first + 1, range.end, count }) catch unreachable
        else
            "counting lines";
        // The document holds its scrollbars (`scroll.bars` describes them).
        try f.beginNode(.{ .id = text_id, .role = .document, .label = "text", .value = shown, .bounds = text_view });
        const top = @round(pad + m.ascent - scroll.y);
        const text_x = text_view.x + digit - scroll.x;
        // Numbers only once known: an estimated line number is wrong.
        if (known) for (range.first..range.end) |i| {
            const baseline = top + @as(f32, @floatFromInt(i)) * line_h;
            var buf: [20]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch unreachable;
            const r = try f.textRun(v.faces, label, size);
            try zui.run.draw(&f.list, f.arena, r, gutter_view.x + gutter_view.w - digit - r.width, baseline, theme.line_number);
        };
        try scroll.begin(f, text_view);
        // Each line is read up to the last visible column: a column is at
        // least one code point of at most 4 bytes (a tab, one byte, is at
        // least one column), so 4 bytes a column always reach it.
        const right = text_view.x + text_view.w;
        const visible_columns: usize = if (digit > 0) @intFromFloat(std.math.clamp(@ceil((right - text_x) / digit), 0, 1 << 24)) else 0;
        const cap = 4 * (visible_columns + 2);
        var at: ?usize = if (range.end > range.first) v.lines.start(range.first) else null;
        for (range.first..range.end) |i| {
            const start = at orelse break;
            const baseline = top + @as(f32, @floatFromInt(i)) * line_h;
            const line = v.lines.text(start, try f.arena.alloc(u8, cap));
            v.widest = @max(v.widest, lines.columns(line));
            try v.drawLine(f, line, text_x, baseline, size, digit, text_view.x, right);
            at = v.lines.next(start);
        }
        try scroll.end(f);
        try scroll.bars(f, text_id, bounds, theme.scrollbar);
        f.endNode(); // document
        f.endNode(); // window
    }

    /// Draws the part of `line` (starting at `x`) that falls between
    /// `left` and `right`, expanding tabs to the next multiple of
    /// `lines.tab_width` columns.
    fn drawLine(v: *const View, f: *zui.Ui.Frame, line: []const u8, x: f32, baseline: f32, size: f32, column_w: f32, left: f32, right: f32) !void {
        if (!(column_w > 0)) return; // a font without digit widths: nothing to place
        const most: f64 = @floatFromInt(line.len * lines.tab_width + 1);
        const first: usize = @intFromFloat(std.math.clamp(@floor((@as(f64, left) - x) / column_w), 0, most));
        const last: usize = @intFromFloat(std.math.clamp(@ceil((@as(f64, right) - x) / column_w), 0, most));
        // Segments between tabs start at whole columns (tab stops), never
        // at pixels: a fractional `x` (touchpad scrolling) could otherwise
        // make a tab 0 wide. Only ASCII segments are cut to the visible
        // columns, where a column is exactly one glyph. Other segments
        // (combining marks, wide CJK, malformed bytes) are shaped whole,
        // since their glyphs and columns differ, and drawn only where
        // their glyphs reach into the view.
        var column: usize = 0;
        var rest = line;
        while (column <= last) {
            const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len;
            const seg = rest[0..tab];
            const width = if (isAscii(seg)) seg.len else lines.columns(seg);
            if (isAscii(seg)) {
                const from = @min(seg.len, first -| column);
                const to = @min(seg.len, (last + 1) -| column);
                if (from < to) {
                    const pen = x + @as(f32, @floatFromInt(column + from)) * column_w;
                    try zui.run.draw(&f.list, f.arena, try f.textRun(v.faces, seg[from..to], size), pen, baseline, theme.text);
                }
            } else {
                const pen = x + @as(f32, @floatFromInt(column)) * column_w;
                try zui.run.drawSpan(&f.list, f.arena, try f.textRun(v.faces, seg, size), pen, baseline, theme.text, left, right);
            }
            if (tab == rest.len) break;
            column = ((column + width) / lines.tab_width + 1) * lines.tab_width;
            rest = rest[tab + 1 ..];
        }
    }
};

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const args = init.minimal.args.vector;
    log.init(io, env, if (args.len == 2) std.mem.span(args[1]) else null);
    defer log.deinit();
    if (args.len != 2) {
        std.debug.print("usage: swala <file>\n", .{});
        std.process.exit(2);
    }
    const path = std.mem.span(args[1]);
    var text = openFile(gpa, io, path) catch |e| {
        std.debug.print("swala: cannot read {s}: {s}\n", .{ path, @errorName(e) });
        std.process.exit(1);
    };
    defer text.deinit();

    // $SWALA_FONT: fonts tried left to right per character, as family
    // names, .ttf/.ttc paths or `monospace`; the bundled mono font is
    // always in the list (last unless the setting names it earlier).
    // SWALA_FONT_DISCOVERY=off skips scanning system fonts.
    // ponytail: environment variables until swala has a settings file.
    const d = zui.fonts.discovery;
    const setting = env.get("SWALA_FONT") orelse "monospace";
    const discover = !std.mem.eql(u8, env.get("SWALA_FONT_DISCOVERY") orelse "on", "off") and d.wantsCatalog(setting);
    var catalog: ?d.Catalog = null;
    defer if (catalog) |*c| c.deinit();
    if (discover) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const dirs = try d.linuxDirs(arena.allocator(), .{
            .home = env.get("HOME"),
            .xdg_data_home = env.get("XDG_DATA_HOME"),
            .xdg_data_dirs = env.get("XDG_DATA_DIRS"),
        });
        catalog = try d.scan(gpa, io, dirs);
    }
    var sources: std.ArrayList(d.Source) = .empty;
    defer sources.deinit(gpa);
    try d.resolve(gpa, if (catalog) |*c| c else null, setting, .bundled_mono, &sources);
    var loaded = try d.load(gpa, io, sources.items, env.get("HOME"));
    defer loaded.deinit();

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = try gpa.alloc(zui.text.Face, loaded.fonts.items.len);
    defer gpa.free(faces);
    for (faces, loaded.fonts.items) |*face, *font| face.* = .{ .font = font, .id = try ui.glyphs.addFont(font.*) };
    var view = try View.init(gpa, faces, &text);

    var socket_buf: [108]u8 = undefined;
    const socket = try zui.wayland.Connection.socketPath(&socket_buf, env.get("XDG_RUNTIME_DIR"), env.get("WAYLAND_DISPLAY"));
    var title_buf: [256]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} - swala", .{std.fs.path.basename(path)}) catch "swala";
    var window = try zui.wayland.Window.open(gpa, try zui.wayland.Connection.connect(socket), title);
    defer window.close();
    try ui.run(io, &window, &view, View.build);
}

/// The file at `path`, mapped; its lines are counted in the background.
fn openFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Rope {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    return Rope.fromFile(gpa, io, file, .background);
}

test {
    _ = @import("log.zig");
    _ = @import("lines.zig");
    _ = @import("rope.zig");
    _ = @import("Buffer.zig");
    _ = @import("selection.zig");
    _ = @import("Editor.zig");
}

test "tabs stop at whole columns, whatever the fractional start" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var text = try Rope.init(std.testing.allocator, "");
    defer text.deinit();
    var view = try View.init(std.testing.allocator, &faces, &text);
    const digit = zui.text.width(&faces, "0", 14);
    // Sweep many fractional starts: float tab stops misplace a tab only
    // at a few of them (#48 review: 23 in 20 000).
    var x: f32 = 31.3;
    while (x < 31.3 + 20_000 * 0.0137) : (x += 0.0137) {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "abcd\tz", x, 20, 14, digit, 0, 800);
        const glyphs = f.list.commands.items;
        try std.testing.expectEqual(5, glyphs.len);
        // z sits at column 8: a full tab after "abcd", never 0 wide.
        try std.testing.expectApproxEqAbs(x + 8 * digit, glyphs[4].glyph.x, 0.001);
    }
}

test "only the visible columns of a long line are drawn" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    var text = try Rope.init(std.testing.allocator, "");
    defer text.deinit();
    var view = try View.init(std.testing.allocator, &faces, &text);
    const digit = zui.text.width(&faces, "0", 14);
    var line: [10_000]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = '0' + @as(u8, @intCast(i % 10));
    // Scrolled 5000 columns right; the viewport spans x 100..300.
    const x = 100 - 5000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, &line, x, 20, 14, digit, 100, 300);
    const glyphs = f.list.commands.items;
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expectApproxEqAbs(x + 5000 * digit, glyphs[0].glyph.x, 0.001);
}

/// An empty text: owns nothing, needs no deinit.
const no_text: Rope = .{ .gpa = std.testing.allocator, .root = null };

fn testView(ui: *zui.Ui, font: *const zui.Font, faces: *[1]zui.text.Face) !View {
    faces.* = .{.{ .font = font, .id = try ui.glyphs.addFont(font.*) }};
    return View.init(std.testing.allocator, faces, &no_text);
}

/// x of every glyph drawLine emits.
fn glyphXs(f: *const zui.Ui.Frame, out: []f32) []f32 {
    var n: usize = 0;
    for (f.list.commands.items) |c| {
        out[n] = c.glyph.x;
        n += 1;
    }
    return out[0..n];
}

test "non-ASCII segments are drawn whole: combining marks aren't columns" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    const e = "e\u{301}"; // e + combining acute: 2 code points, 1 wide
    const line = e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e ++ e; // 10 wide, 20 code points
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 20, 14, digit, 0, 10.5 * digit);
    try std.testing.expectEqual(20, f.list.commands.items.len);
}

test "a long non-ASCII line draws only what the view shows" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    var buf: [10_000]u8 = undefined; // é ×5000: one column, two bytes each
    for (0..5000) |i| buf[2 * i ..][0..2].* = "\u{e9}".*;
    const line: []const u8 = &buf;
    // Scrolled 2000 columns right; the viewport spans x 100..300.
    const x = 100 - 2000 * digit;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, x, 20, 14, digit, 100, 300);
    const visible_columns: usize = @intFromFloat(@ceil(200 / digit));
    const glyphs = f.list.commands.items;
    try std.testing.expect(glyphs.len >= visible_columns and glyphs.len <= visible_columns + 2);
    try std.testing.expect(glyphs[0].glyph.x + digit > 100);
    try std.testing.expect(glyphs[glyphs.len - 1].glyph.x < 300);
}

test "the last visible letter keeps its combining mark" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // The right edge cuts the second e, then falls on its end: its accent
    // (zero advance, pen at the e's end) is drawn either way.
    for ([_]f32{ 1.5, 2 }) |cols| {
        var f = try ui.begin(800, 100, 1);
        try view.drawLine(&f, "e\u{301}e\u{301}e\u{301}", 0, 20, 14, digit, 0, cols * digit);
        try std.testing.expectEqual(4, f.list.commands.items.len);
    }
}

test "scrolling sideways moves text, never reflows it" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    const digit = zui.text.width(&faces, "0", 14);
    // ASCII cut inside a segment before a tab; malformed bytes and a
    // combining mark in another segment.
    const line = "abcdefgh\tz\x80\x80e\u{301}\tend";
    var all: [64]f32 = undefined;
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, line, 0, 20, 14, digit, 0, 800);
    const unscrolled = glyphXs(&f, &all);
    var some: [64]f32 = undefined;
    var g = try ui.begin(800, 100, 1);
    try view.drawLine(&g, line, 0, 20, 14, digit, 6.5 * digit, 800); // inside column 6
    const scrolled = glyphXs(&g, &some);
    // Every glyph still drawn sits where it did unscrolled.
    try std.testing.expectEqual(unscrolled.len - 6, scrolled.len); // "abcdef" cut
    for (scrolled, unscrolled[6..]) |a, b| try std.testing.expectApproxEqAbs(b, a, 0.001);
}

test "a font without a digit width draws nothing and doesn't crash" {
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(std.testing.allocator);
    defer ui.deinit();
    var faces: [1]zui.text.Face = undefined;
    var view = try testView(&ui, &font, &faces);
    var f = try ui.begin(800, 100, 1);
    try view.drawLine(&f, "abc", -50, 20, 14, 0, 0, 800);
    try std.testing.expectEqual(0, f.list.commands.items.len);
}

test "swala runs headless: draws a file, and a scroll moves it" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    // A full first line, then many empty ones to scroll through.
    const newlines: [200]u8 = @splat('\n');
    var text = try Rope.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer text.deinit();
    var view = try View.init(gpa, &faces, &text);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const bg = zui.Bitmap.pack(theme.background);
    const gutter = zui.Bitmap.pack(theme.gutter);
    try std.testing.expectEqual(gutter, w.bitmap().get(1, 60));
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}

/// Whether anything but the background shows in the text area's top
/// 20 rows (the first line's glyphs), right of the gutter.
fn inkInTopRows(b: zui.Bitmap, bg: u32) bool {
    var y: i32 = 0;
    while (y < 20) : (y += 1) {
        var x: i32 = 100;
        while (x < 250) : (x += 1) if (b.get(x, y) != bg) return true;
    }
    return false;
}

test "swala describes itself: window, line numbers, and which lines the text shows" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [99]u8 = @splat('\n');
    var text = try Rope.init(gpa, "fn main() {}" ++ newlines);
    defer text.deinit();
    var view = try View.init(gpa, &faces, &text);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    const n = ui.semantics;
    try std.testing.expectEqual(4, n.len);
    try std.testing.expectEqual(.window, n[0].role);
    try std.testing.expectEqual(.group, n[1].role);
    try std.testing.expectEqualStrings("line numbers", n[1].label);
    try std.testing.expectEqual(.document, n[2].role);
    try std.testing.expectEqualStrings("lines 1-7 of 100", n[2].value);
    try std.testing.expectEqual(0, n[2].parent.?);
    try std.testing.expectEqual(.scrollbar, n[3].role);
    try std.testing.expectEqualStrings("vertical", n[3].label);
    try std.testing.expectEqual(2, n[3].parent.?);

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 340 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    // Lines are 19 px (JetBrains Mono at 14 px), after 4 px of padding.
    try std.testing.expectEqualStrings("lines 18-24 of 100", ui.semantics[2].value);
    try std.testing.expect(ui.semantics[2].state.hovered);
}

test "before a big file's lines are counted, swala scrolls by estimate and shows no line numbers" {
    const gpa = std.testing.allocator;
    const font = try zui.Font.parse(zui.fonts.mono);
    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const faces = [_]zui.text.Face{.{ .font = &font, .id = try ui.glyphs.addFont(font) }};
    const newlines: [200]u8 = @splat('\n');
    var text = try Rope.init(gpa, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMM" ++ newlines);
    defer text.deinit();
    @import("rope.zig").forgetCounts(&text);
    var view = try View.init(gpa, &faces, &text);
    var w: zui.headless.Window = try .open(gpa, 300, 120, 1);
    defer w.close();
    try ui.run(std.testing.io, &w, &view, View.build);

    try std.testing.expectEqualStrings("counting lines", ui.semantics[2].value);
    const bg = zui.Bitmap.pack(theme.background);
    try std.testing.expect(inkInTopRows(w.bitmap(), bg));
    // No numbers in the gutter: an estimated number would be wrong.
    const gutter = zui.Bitmap.pack(theme.gutter);
    var y: i32 = 0;
    while (y < 120) : (y += 1) {
        var x: i32 = 0;
        while (x < 20) : (x += 1) try std.testing.expectEqual(gutter, w.bitmap().get(x, y));
    }

    w.inject(.{ .pointer_enter = .{ .x = 150, .y = 60 } });
    w.inject(.{ .scroll = .{ .x = 0, .y = 500 } });
    try ui.run(std.testing.io, &w, &view, View.build);
    try std.testing.expect(!inkInTopRows(w.bitmap(), bg));
}
