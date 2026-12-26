// SPDX-License-Identifier: MIT

//! The website's reference screenshots (#859): each `Shot` drawn on a
//! headless window (`zui.headless.Window`) with zui's bundled sans, in
//! the dark theme at 1x, and written as a PNG compressed with std's
//! zlib (https://www.w3.org/TR/png-3/: one IDAT, filter Sub on every
//! row). `zig build docs-shots -- <dir>` writes them all, as the
//! website's `public/` folder keeps them: `reference/` (#859), the
//! examples' (`examples/`, #1007: each example's window driven to the
//! state its page shows, through its accessibility tree) and the Tasks
//! tutorial's (`tutorials/tasks/`).

const std = @import("std");
const zui = @import("zui");

const Frame = zui.Ui.Frame;
const Rect = zui.DrawList.Rect;
const layout = zui.layout;
const w = zui.widgets;

pub const std_options: std.Options = .{ .log_level = .warn };

/// One screenshot: its file name (without `.png`), its size in logical
/// pixels, and what it draws.
pub const Shot = struct {
    name: []const u8,
    width: i32,
    height: i32,
    draw: *const fn (*Frame) anyerror!void,
    theme: zui.Theme = .dark,
    high_contrast: bool = false,
};

pub const shots = layout_shots ++ theme_shots ++ action_shots ++ widget_shots;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage; // docs-shots <dir>
    var top = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer top.close(init.io);
    var dir = try top.createDirPathOpen(init.io, "reference", .{});
    defer dir.close(init.io);
    // The apps' files (Tasks') in a folder of their own, gone after.
    const scratch = try std.fmt.allocPrint(init.arena.allocator(), "{s}/.docs-shots", .{args[1]});
    defer std.Io.Dir.cwd().deleteTree(init.io, scratch) catch {};
    for (app_shots, 0..) |shot, k| {
        const files = try std.fmt.allocPrint(init.arena.allocator(), "{s}/{d}", .{ scratch, k });
        var ctx: Ctx = .{ .gpa = gpa, .io = init.io, .files = files, .shot = &shot, .out = top };
        try take(&ctx);
    }
    for (shots) |shot| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var sans: zui.fonts.Sans = undefined;
        try sans.init(&ui);
        var win: zui.headless.Window = try .open(gpa, shot.width, shot.height, 1);
        defer win.close();
        try draw(init.io, &ui, &win, &shot);
        const png = try encode(gpa, win.bitmap());
        defer gpa.free(png);
        var name: [128]u8 = undefined;
        try dir.writeFile(init.io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.png", .{shot.name}), .data = png });
        std.debug.print("{s}.png {d} bytes\n", .{ shot.name, png.len });
    }
}

/// Runs `shot` on `win` until it settles.
pub fn draw(io: std.Io, ui: *zui.Ui, win: *zui.headless.Window, shot: *const Shot) !void {
    ui.theme = shot.theme;
    ui.high_contrast = shot.high_contrast;
    // Pictures, not motion: what fades in is there at once.
    ui.reduced_motion = true;
    try ui.run(io, win, shot, struct {
        fn build(s: *const Shot, f: *Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });
            try s.draw(f);
        }
    }.build);
}

/// `b` as a PNG, 8-bit RGBA, rows filtered Sub and zlib compressed.
pub fn encode(gpa: std.mem.Allocator, b: zui.Bitmap) ![]u8 {
    const width: usize = @intCast(b.width);
    const height: usize = @intCast(b.height);
    const raw = try gpa.alloc(u8, height * (1 + 4 * width));
    defer gpa.free(raw);
    for (0..height) |y| {
        const row = raw[y * (1 + 4 * width) ..][0 .. 1 + 4 * width];
        row[0] = 1; // Sub: each byte less the one a pixel before it
        var prev: [4]u8 = @splat(0);
        for (b.pixels[y * b.stride ..][0..width], 0..) |p, x| {
            const px = straight(p);
            for (0..4) |i| row[1 + 4 * x + i] = px[i] -% prev[i];
            prev = px;
        }
    }
    // The compressor writes through a buffer of at least 8 bytes.
    var z: std.Io.Writer.Allocating = try .initCapacity(gpa, 1 << 16);
    defer z.deinit();
    {
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        var c = try std.compress.flate.Compress.init(&z.writer, window, .zlib, .best);
        try c.writer.writeAll(raw);
        try c.finish();
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(width), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(height), .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 };
    try chunk(&out.writer, "IHDR", &ihdr);
    try chunk(&out.writer, "IDAT", z.written());
    try chunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

fn chunk(out: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try out.writeInt(u32, @intCast(data.len), .big);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    try out.writeAll(kind);
    try out.writeAll(data);
    try out.writeInt(u32, crc.final(), .big);
}

/// A premultiplied ARGB pixel as straight RGBA bytes.
fn straight(p: u32) [4]u8 {
    const a: u32 = p >> 24;
    if (a == 0) return @splat(0);
    const un = struct {
        fn f(c: u32, al: u32) u8 {
            return @intCast(@min(255, (c * 255 + al / 2) / al));
        }
    }.f;
    return .{ un((p >> 16) & 0xff, a), un((p >> 8) & 0xff, a), un(p & 0xff, a), @intCast(a) };
}

// Layout: boxes and the containers they sit in.

/// A child: a box in the accent, its name in the middle.
fn box(f: *Frame, r: Rect, name: []const u8) !void {
    try f.draw(.{ .rect = .{ .bounds = r, .color = f.theme.colors.accent, .radius = .all(4 * f.scale) } });
    try w.label(f, r, name, .{ .@"align" = .center, .color = f.theme.colors.on_accent });
}

/// A container's edge.
fn edge(f: *Frame, r: Rect) !void {
    try f.draw(.{ .border = .{ .bounds = r, .color = f.theme.colors.border, .width = 1, .radius = .all(6) } });
}

const Kid = struct { name: []const u8, width: layout.Size = .fixed(48), height: layout.Size = .fixed(32), cell: layout.Cell = .{} };

/// One row of a strip: a caption, then a container of `style` holding `kids`.
fn strip(f: *Frame, l: *layout.Layout, parent: layout.Node, caption: []const u8, style: layout.Style, kids: []const Kid) ![]layout.Node {
    const line = try l.node(parent, .{ .width = .grow, .gap = 12, .cross_align = .center });
    const cap = try l.node(line, .{ .width = .fixed(120), .content = try w.labelContent(f, caption, .{ .role = .caption }) });
    const c = try l.node(line, style);
    const nodes = try f.arena.alloc(layout.Node, kids.len + 2);
    nodes[0] = cap;
    nodes[1] = c;
    // A fit box is as big as its name, a little padded.
    for (kids, 2..) |k, i| nodes[i] = try l.node(c, .{ .width = k.width, .height = k.height, .cell = k.cell, .padding = .{ .left = 10, .right = 10, .top = 6, .bottom = 6 }, .content = try w.labelContent(f, k.name, .{}) });
    return nodes;
}

/// A shot of strips: each a caption beside a container and its boxes.
fn strips(f: *Frame, rows: []const struct { []const u8, layout.Style, []const Kid }) !void {
    var l: layout.Layout = .init(f.arena);
    const top = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(16), .gap = 12 });
    const built = try f.arena.alloc([]layout.Node, rows.len);
    for (rows, built) |row, *b| b.* = try strip(f, &l, top, row[0], row[1], row[2]);
    l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
    for (rows, built) |row, b| {
        try w.label(f, l.rect(b[0]), row[0], .{ .role = .caption });
        try edge(f, l.rect(b[1]));
        for (row[2], b[2..]) |k, n| try box(f, l.rect(n), k.name);
    }
}

const abc = [_]Kid{ .{ .name = "A" }, .{ .name = "B" }, .{ .name = "C" } };
const tall = [_]Kid{ .{ .name = "A", .height = .fixed(24) }, .{ .name = "B", .height = .fixed(48) }, .{ .name = "C" } };
const row_box: layout.Style = .{ .width = .fixed(320), .height = .fixed(64), .padding = .all(8), .gap = 8 };

pub const layout_shots = [_]Shot{
    .{ .name = "flex-direction", .width = 520, .height = 260, .draw = struct {
        fn d(f: *Frame) !void {
            try strips(f, &.{
                .{ "row", .{ .padding = .all(8), .gap = 8 }, &abc },
                .{ "column", .{ .dir = .column, .padding = .all(8), .gap = 8 }, &abc },
            });
        }
    }.d },
    .{ .name = "flex-main-align", .width = 520, .height = 250, .draw = struct {
        fn d(f: *Frame) !void {
            var s = row_box;
            var rows: [3]struct { []const u8, layout.Style, []const Kid } = undefined;
            for (&rows, [_]layout.Align{ .start, .center, .end }, [_][]const u8{ ".start", ".center", ".end" }) |*r, a, n| {
                s.main_align = a;
                r.* = .{ n, s, &abc };
            }
            try strips(f, &rows);
        }
    }.d },
    .{ .name = "flex-cross-align", .width = 520, .height = 330, .draw = struct {
        fn d(f: *Frame) !void {
            var s = row_box;
            var rows: [4]struct { []const u8, layout.Style, []const Kid } = undefined;
            const fit_c = [_]Kid{ .{ .name = "A", .height = .fixed(24) }, .{ .name = "B", .height = .fixed(48) }, .{ .name = "fit", .height = .fit } };
            for (&rows, [_]layout.Align{ .start, .center, .end, .stretch }, [_][]const u8{ ".start", ".center", ".end", ".stretch" }) |*r, a, n| {
                s.cross_align = a;
                r.* = .{ n, s, if (a == .stretch) &fit_c else &tall };
            }
            try strips(f, &rows);
        }
    }.d },
    .{ .name = "flex-sizes", .width = 520, .height = 400, .draw = struct {
        fn d(f: *Frame) !void {
            const g2: layout.Size = .{ .kind = .grow, .weight = 2 };
            try strips(f, &.{
                .{ ".fixed(48)", row_box, &.{ .{ .name = "48" }, .{ .name = "48" } } },
                .{ ".fit", row_box, &.{ .{ .name = "fit", .width = .fit }, .{ .name = "a longer fit", .width = .fit } } },
                .{ ".grow", row_box, &.{ .{ .name = "48" }, .{ .name = "grow", .width = .grow } } },
                .{ "weights 1 : 2", row_box, &.{ .{ .name = "1", .width = .grow }, .{ .name = "2", .width = g2 } } },
                .{ ".percent(25)", row_box, &.{ .{ .name = "25%", .width = .{ .kind = .percent, .value = 25 } }, .{ .name = "grow", .width = .grow } } },
            });
        }
    }.d },
    .{ .name = "flex-padding-gap", .width = 520, .height = 250, .draw = struct {
        fn d(f: *Frame) !void {
            try strips(f, &.{
                .{ "none", .{ .width = .fixed(320) }, &abc },
                .{ "padding 16", .{ .width = .fixed(320), .padding = .all(16) }, &abc },
                .{ "gap 24", .{ .width = .fixed(320), .gap = 24 }, &abc },
            });
        }
    }.d },
    .{ .name = "flex-wrap", .width = 520, .height = 180, .draw = struct {
        fn d(f: *Frame) !void {
            const many = [_]Kid{ .{ .name = "A" }, .{ .name = "B" }, .{ .name = "C" }, .{ .name = "D" }, .{ .name = "E" }, .{ .name = "F" }, .{ .name = "G" } };
            try strips(f, &.{
                .{ "no wrap", .{ .width = .fixed(240), .padding = .all(8), .gap = 8 }, many[0..4] },
                .{ ".wrap", .{ .width = .fixed(240), .padding = .all(8), .gap = 8, .wrap = true }, &many },
            });
        }
    }.d },
    .{ .name = "grid-tracks", .width = 540, .height = 80, .draw = struct {
        fn d(f: *Frame) !void {
            const k = [_]Kid{
                .{ .name = "fixed 80", .width = .fit, .cell = .{ .column = 0 } },
                .{ .name = "fit", .width = .fit, .cell = .{ .column = 1 } },
                .{ .name = "fr(1)", .width = .fit, .cell = .{ .column = 2 } },
                .{ .name = "fr(2)", .width = .fit, .cell = .{ .column = 3 } },
            };
            try strips(f, &.{.{ "columns", .{ .width = .fixed(360), .padding = .all(8), .gap = 8, .grid = .{ .columns = &.{ .fixed(80), .fit, .fr(1), .fr(2) } } }, &k }});
        }
    }.d },
    .{ .name = "grid-spans", .width = 540, .height = 160, .draw = struct {
        fn d(f: *Frame) !void {
            const k = [_]Kid{
                .{ .name = "column_span 2", .width = .fit, .cell = .{ .column = 0, .row = 0, .column_span = 2 } },
                .{ .name = "C", .width = .fit, .cell = .{ .column = 2, .row = 0 } },
                .{ .name = "row_span 2", .width = .fit, .height = .fit, .cell = .{ .column = 0, .row = 1, .row_span = 2 } },
                .{ .name = "E", .width = .fit, .cell = .{ .column = 1, .row = 1 } },
                .{ .name = "F", .width = .fit, .cell = .{ .column = 2, .row = 1 } },
                .{ .name = "G", .width = .fit, .cell = .{ .column = 1, .row = 2 } },
                .{ .name = "H", .width = .fit, .cell = .{ .column = 2, .row = 2 } },
            };
            try strips(f, &.{.{ "spans", .{ .width = .fixed(360), .padding = .all(8), .gap = 8, .grid = .{ .columns = &.{ .fr(1), .fr(1), .fr(1) }, .rows = &.{ .fixed(32), .fixed(32), .fixed(32) } } }, &k }});
        }
    }.d },
    .{ .name = "grid-cell-align", .width = 540, .height = 130, .draw = struct {
        fn d(f: *Frame) !void {
            const k = [_]Kid{
                .{ .name = "stretch", .width = .fit, .height = .fit, .cell = .{ .column = 0 } },
                .{ .name = "start", .width = .fit, .cell = .{ .column = 1, .main_align = .start, .cross_align = .start } },
                .{ .name = "center", .width = .fit, .cell = .{ .column = 2, .main_align = .center, .cross_align = .center } },
                .{ .name = "end", .width = .fit, .cell = .{ .column = 3, .main_align = .end, .cross_align = .end } },
            };
            try strips(f, &.{.{ "cell align", .{ .width = .fixed(360), .padding = .all(8), .gap = 8, .grid = .{ .columns = &.{ .fr(1), .fr(1), .fr(1), .fr(1) }, .rows = &.{.fixed(80)} } }, &k }});
        }
    }.d },
};

// Samples: a caption on the left, a widget's rect on the right.

const Spec = struct { caption: []const u8, w: f32, h: f32 = 32 };

/// Lays out `specs` one under another, draws their captions, and gives
/// each widget's rect.
fn samples(f: *Frame, specs: []const Spec) ![]Rect {
    var l: layout.Layout = .init(f.arena);
    const top = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .padding = .all(16), .gap = 12 });
    const nodes = try f.arena.alloc([2]layout.Node, specs.len);
    for (specs, nodes) |s, *n| {
        const line = try l.node(top, .{ .width = .grow, .gap = 12, .cross_align = .center });
        n[0] = try l.node(line, .{ .width = .fixed(120), .content = try w.labelContent(f, s.caption, .{ .role = .caption }) });
        n[1] = try l.node(line, .{ .width = .fixed(s.w), .height = .fixed(s.h) });
    }
    l.solve(.{ .x = 0, .y = 0, .w = f.width, .h = f.height });
    const rects = try f.arena.alloc(Rect, specs.len);
    for (specs, nodes, rects) |s, n, *r| {
        try w.label(f, l.rect(n[0]), s.caption, .{ .role = .caption });
        r.* = l.rect(n[1]);
    }
    return rects;
}

/// Splits `r` into `n` side by side, `gap` apart.
fn across(f: *Frame, r: Rect, n: usize, gap: f32) ![]Rect {
    const out = try f.arena.alloc(Rect, n);
    const each = (r.w - gap * @as(f32, @floatFromInt(n - 1))) / @as(f32, @floatFromInt(n));
    for (out, 0..) |*o, i| o.* = .{ .x = @round(r.x + @as(f32, @floatFromInt(i)) * (each + gap)), .y = r.y, .w = @round(each), .h = r.h };
    return out;
}

/// Text for a field, in the frame's arena.
fn text(f: *Frame, s: []const u8) !*std.ArrayList(u8) {
    const t = try f.arena.create(std.ArrayList(u8));
    t.* = .empty;
    try t.appendSlice(f.arena, s);
    return t;
}

const state = struct {
    var on = true;
    var off = false;
    var size: usize = 1;
    var seg: usize = 0;
    var styles = [_]bool{ true, false, false };
    var volume: f32 = 40;
    var number: f64 = 12;
    var tab: usize = 0;
    var bar_open = true;
    var menu_open = true;
    var preview: w.Preview = .init(std.heap.page_allocator);
};

/// A picture drawn here: a dusk sky over hills, premultiplied ARGB.
fn scene(f: *Frame) !w.Pixels {
    const wd = 96;
    const ht = 60;
    const px = try f.arena.alloc(u32, wd * ht);
    for (0..ht) |y| for (0..wd) |x| {
        const fy: f32 = @as(f32, @floatFromInt(y)) / ht;
        const hill = 40 + 8 * @sin(@as(f32, @floatFromInt(x)) / 14);
        const c: [3]f32 = if (@as(f32, @floatFromInt(y)) > hill) .{ 40, 70, 60 } else .{ 250 - 120 * fy, 150 - 40 * fy, 120 + 60 * fy };
        px[y * wd + x] = 0xff000000 | @as(u32, @intFromFloat(c[0])) << 16 | @as(u32, @intFromFloat(c[1])) << 8 | @as(u32, @intFromFloat(c[2]));
    };
    return .{ .pixels = px, .width = wd, .height = ht };
}

/// The controls each theme shot shows.
fn controls(f: *Frame) !void {
    const r = try samples(f, &.{
        .{ .caption = "Buttons", .w = 340 },
        .{ .caption = "Checks", .w = 340 },
        .{ .caption = "Text field", .w = 340 },
        .{ .caption = "Slider", .w = 340 },
        .{ .caption = "Text", .w = 340 },
    });
    const b = try across(f, r[0], 3, 8);
    _ = try w.button(f, @src(), b[0], "Cancel", .{});
    _ = try w.button(f, @src(), b[1], "Save", .{ .kind = .primary });
    _ = try w.button(f, @src(), b[2], "Help", .{ .variant = .outline });
    const c = try across(f, r[1], 2, 8);
    _ = try w.checkbox(f, @src(), c[0], "Wrap text", &state.on, .{});
    _ = try w.toggle(f, @src(), c[1], "Autosave", &state.on, .{});
    _ = try w.textInput(f, @src(), r[2], f.arena, try text(f, "Ada Lovelace"), .{ .label = "Name" });
    _ = try w.slider(f, @src(), r[3], "Volume", &state.volume, 0, 100, .{});
    try w.label(f, r[4], "Muted text for hints and captions", .{ .role = .caption });
}

pub const theme_shots = [_]Shot{
    .{ .name = "theme-dark", .width = 520, .height = 260, .draw = controls },
    .{ .name = "theme-light", .width = 520, .height = 260, .draw = controls, .theme = .light },
    .{ .name = "theme-high-contrast", .width = 520, .height = 260, .draw = controls, .high_contrast = true },
    .{ .name = "theme-accent", .width = 520, .height = 260, .draw = controls, .theme = zui.Theme.dark.withAccent(.hex(0x2ec27e)) },
    .{ .name = "theme-style", .width = 520, .height = 120, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = "theme", .w = 340 }, .{ .caption = "pushStyle", .w = 340 } });
            for (r, 0..) |row, i| {
                if (i == 1) try f.pushStyle(.{ .colors = .{ .accent = .hex(0xffa348) }, .radius = 16 });
                defer if (i == 1) f.pop();
                const b = try across(f, row, 3, 8);
                _ = try w.button(f, @src(), b[0], "Cancel", .{ .key = i });
                _ = try w.button(f, @src(), b[1], "Save", .{ .kind = .primary, .key = i });
                _ = try w.toggle(f, @src(), b[2], "On", &state.on, .{ .key = i });
            }
        }
    }.d },
    .{ .name = "theme-text-roles", .width = 520, .height = 200, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = ".title", .w = 340, .h = 36 }, .{ .caption = ".heading", .w = 340 }, .{ .caption = ".body", .w = 340 }, .{ .caption = ".caption", .w = 340 } });
            for (r, [_]zui.Theme.TextRole{ .title, .heading, .body, .caption }) |row, role| try w.label(f, row, "Quarterly report", .{ .role = role });
        }
    }.d },
};

const bold_act: zui.action.Action = .{ .name = "bold", .label = "Bold", .shortcut = .ctrl(.b), .checked = true };
const acts = [_]zui.action.Action{
    .{ .name = "new", .label = "New", .shortcut = .ctrl(.n) },
    .{ .name = "open", .label = "Open", .shortcut = .ctrl(.o) },
    .{ .name = "save", .label = "Save", .shortcut = .ctrl(.s), .enabled = false },
};

pub const action_shots = [_]Shot{
    .{ .name = "actions-toolbar", .width = 520, .height = 64, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{.{ .caption = "toolbar", .w = 340 }});
            try w.toolbar(f, @src(), r[0], &.{ .{ .action = &acts[0] }, .{ .action = &acts[1] }, .{ .action = &acts[2] }, .separator, .{ .action = &bold_act } }, .{ .label = "Tools" });
        }
    }.d },
    .{ .name = "actions-shortcut-label", .width = 520, .height = 110, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = "one", .w = 340 }, .{ .caption = "two", .w = 340 } });
            try w.shortcutLabel(f, r[0], &.{.ctrl(.s)}, .{});
            try w.shortcutLabel(f, r[1], &.{ .{ .key = .s, .mods = .{ .ctrl = true, .shift = true } }, .{ .key = .f3 } }, .{});
        }
    }.d },
    .{
        .name = "actions-menu",
        .width = 360,
        .height = 240,
        .draw = struct {
            fn d(f: *Frame) !void {
                const anchor: Rect = .{ .x = 16, .y = 16, .w = 100, .h = 32 };
                _ = try w.button(f, @src(), anchor, "Edit", .{});
                // The menu's owner: what the keys go back to when it closes.
                const owner = f.id(@src(), 0);
                _ = try f.interact(owner, anchor, .{ .focus = true });
                _ = try w.popupMenu(f, owner, anchor, &state.menu_open, &.{
                    .{ .action = &acts[0] },
                    .{ .action = &acts[1] },
                    .{ .action = &acts[2] },
                    .{ .separator = true },
                    .{ .action = &bold_act },
                    .{ .label = "Word wrap", .checked = false },
                }, .{});
            }
        }.d,
    },
};

pub const widget_shots = [_]Shot{
    .{ .name = "widgets-buttons", .width = 560, .height = 210, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = ".filled", .w = 380 }, .{ .caption = ".outline", .w = 380 }, .{ .caption = ".flat", .w = 380 }, .{ .caption = "others", .w = 380 } });
            for (r[0..3], [_]@FieldType(zui.widgets.ButtonOptions, "variant"){ .filled, .outline, .flat }, 0..) |row, v, i| {
                const b = try across(f, row, 3, 8);
                _ = try w.button(f, @src(), b[0], "Normal", .{ .variant = v, .key = i });
                _ = try w.button(f, @src(), b[1], "Primary", .{ .variant = v, .kind = .primary, .key = i });
                _ = try w.button(f, @src(), b[2], "Disabled", .{ .variant = v, .disabled = true, .key = i });
            }
            const b = try across(f, r[3], 3, 8);
            _ = try w.iconButton(f, @src(), .{ .x = b[0].x, .y = b[0].y, .w = 32, .h = 32 }, zui.icons.lucide.settings, "Settings", .{});
            _ = try w.menuButton(f, @src(), b[1], "Sort", &.{.{ .label = "Name" }}, .{});
            _ = try w.splitButton(f, @src(), b[2], "Run", &.{.{ .label = "Debug" }}, .{});
        }
    }.d },
    .{ .name = "widgets-choices", .width = 560, .height = 260, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = "checkbox, switch", .w = 380 }, .{ .caption = "radio", .w = 380 }, .{ .caption = "segmented", .w = 380 }, .{ .caption = "toggleGroup", .w = 380 }, .{ .caption = "toggleButton", .w = 380 } });
            const c = try across(f, r[0], 2, 8);
            _ = try w.checkbox(f, @src(), c[0], "Wrap text", &state.on, .{});
            _ = try w.toggle(f, @src(), c[1], "Autosave", &state.off, .{});
            for (try across(f, r[1], 3, 8), [_][]const u8{ "Small", "Medium", "Large" }, 0..) |rr, t, i| _ = try w.radio(f, @src(), rr, t, &state.size, i, .{ .key = i });
            _ = try w.segmented(f, @src(), r[2], &.{ "Left", "Center", "Right" }, &state.seg, .{ .label = "Align" });
            _ = try w.toggleGroup(f, @src(), r[3], &.{ "Bold", "Italic", "Underline" }, &state.styles, .{ .label = "Text style" });
            const t = try across(f, r[4], 3, 8);
            _ = try w.toggleButton(f, @src(), t[0], "Inbox", &state.on, .{});
            _ = try w.badge(f, .{ .x = t[0].x, .y = t[0].y, .w = t[0].w - 8, .h = t[0].h }, .{ .count = 3 }, .{ .label = "unread", .on_accent = true });
        }
    }.d },
    .{ .name = "widgets-text", .width = 560, .height = 260, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = "textInput", .w = 380 }, .{ .caption = "placeholder", .w = 380 }, .{ .caption = "password", .w = 380 }, .{ .caption = "numberField", .w = 380 }, .{ .caption = "searchField", .w = 380 } });
            _ = try w.textInput(f, @src(), r[0], f.arena, try text(f, "Ada Lovelace"), .{ .label = "Name" });
            _ = try w.textInput(f, @src(), r[1], f.arena, try text(f, ""), .{ .label = "Email", .placeholder = "you@example.com" });
            _ = try w.textInput(f, @src(), r[2], f.arena, try text(f, "hunter2"), .{ .label = "Password", .password = true });
            _ = try w.numberField(f, @src(), r[3], &state.number, .{ .label = "Count", .min = 0, .max = 99 });
            _ = try w.searchField(f, @src(), r[4], f.arena, try text(f, "report"), .{ .label = "Search" });
        }
    }.d },
    .{ .name = "widgets-progress", .width = 560, .height = 210, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = "progress", .w = 380, .h = 16 }, .{ .caption = "indeterminate", .w = 380, .h = 16 }, .{ .caption = "ring, spinner", .w = 380 }, .{ .caption = "infoBar", .w = 380, .h = 48 } });
            try w.progress(f, r[0], 0.6, .{ .label = "Copying" });
            try w.progress(f, r[1], null, .{ .label = "Working" });
            try w.progressRing(f, .{ .x = r[2].x, .y = r[2].y, .w = 32, .h = 32 }, 0.6, .{ .label = "Copying" });
            try w.spinner(f, .{ .x = r[2].x + 48, .y = r[2].y, .w = 32, .h = 32 }, .{ .label = "Working" });
            _ = try w.infoBar(f, @src(), r[3], "A newer version is ready.", &state.bar_open, .{ .severity = .info });
        }
    }.d },
    .{ .name = "widgets-media", .width = 560, .height = 300, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = "image", .w = 160, .h = 72 }, .{ .caption = "imageView", .w = 380, .h = 72 }, .{ .caption = "preview", .w = 380, .h = 96 } });
            const pic = try scene(f);
            try w.image(f, r[0], pic, .{ .label = "Dusk over hills" });
            _ = try w.imageView(f, @src(), r[1], .{ .still = pic }, .{ .label = "dusk.png" });
            _ = try w.preview(f, @src(), r[2], .{ .failed = .{ .err = error.Unsupported, .kind = .jpeg } }, &state.preview, .{ .label = "scan.jpg", .file_type = "JPEG image", .file_size = 2_400_000 });
        }
    }.d },
    .{ .name = "widgets-tabs", .width = 560, .height = 120, .draw = struct {
        fn d(f: *Frame) !void {
            const r = try samples(f, &.{ .{ .caption = "tabs", .w = 380 }, .{ .caption = "tabBar", .w = 380, .h = 36 } });
            _ = try w.tabs(f, @src(), r[0], &.{ "General", "Files", "Network" }, &state.tab, .{ .label = "Pages" });
            _ = try w.tabBar(f, @src(), r[1], &.{ "main.zig", "build.zig", "README.md" }, &state.tab, .{ .label = "Documents", .closable = true, .modified = &.{ false, true, false } });
        }
    }.d },
};

// The examples and the Tasks tutorial (#1007): each app's window
// driven to what its page shows.

const hello = @import("hello");
const todo = @import("todo");
const form = @import("form");
const signup = @import("signup");
const tasks = @import("tasks");
const showcase = @import("showcase");
const widgets = @import("widgets");

/// An app's picture: its path under the folder given (without `.png`),
/// the window's size, and how it gets there (`Ctx.done` when it has).
pub const AppShot = struct {
    path: []const u8,
    width: i32,
    height: i32,
    high_contrast: bool = false,
    /// Off for a modal dialog's picture: its scrim dims what's beneath
    /// on purpose.
    audit: bool = true,
    drive: *const fn (*Ctx) anyerror!void,
};

/// What a drive works with: the Ui, the window it draws in (a new one
/// each step: a headless window's run ends once nothing is due), and
/// what to do with the picture.
pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// A folder for an app's files, made by the drive.
    files: []const u8,
    shot: *const AppShot,
    /// Where `done` writes; null: it audits and checks the PNG (the tests).
    out: ?std.Io.Dir = null,
    ui: zui.Ui = undefined,
    sans: zui.fonts.Sans = undefined,
    win: ?zui.headless.Window = null,

    /// 9 December 2026 at noon, UTC: the wall clock every app sees.
    const noon: i96 = (@as(i96, 20796) * std.time.s_per_day + 12 * std.time.s_per_hour) * std.time.ns_per_s;

    fn window(c: *Ctx) !*zui.headless.Window {
        if (c.win) |*x| {
            x.close();
            c.win = null; // an open that fails leaves nothing to close twice
        }
        c.win = try .open(c.gpa, c.shot.width, c.shot.height, 1);
        c.win.?.wall_ns = noon;
        return &c.win.?;
    }

    /// Builds `app`'s frames until they settle.
    fn run(c: *Ctx, app: anytype) !void {
        if (c.win == null) _ = try c.window();
        const App = @TypeOf(app.*);
        try c.ui.run(c.io, &c.win.?, app, App.build);
        c.win.?.advance(400);
        try c.ui.run(c.io, &c.win.?, app, App.build);
    }

    fn node(c: *Ctx, q: zui.testing.Query) !zui.semantics.Node {
        return zui.testing.Finder.of(&c.ui).one(q);
    }

    fn click(c: *Ctx, app: anytype, q: zui.testing.Query) !void {
        const n = try c.node(q);
        zui.testing.click(try c.window(), n);
        try c.run(app);
    }

    fn fill(c: *Ctx, app: anytype, q: zui.testing.Query, words: []const u8) !void {
        const n = try c.node(q);
        const w_ = try c.window();
        zui.testing.click(w_, n);
        zui.testing.press(w_, .a, .{ .ctrl = true });
        zui.testing.typeText(w_, words);
        try c.run(app);
    }

    fn press(c: *Ctx, app: anytype, k: zui.Key, mods: zui.Mods) !void {
        zui.testing.press(try c.window(), k, mods);
        try c.run(app);
    }

    /// The picture is taken: written, or audited.
    fn done(c: *Ctx) !void {
        const b = c.win.?.bitmap();
        const dir = c.out orelse {
            if (c.shot.audit) {
                var findings = try zui.testing.audit(c.gpa, .fromUi(&c.ui, b));
                defer findings.deinit();
                try findings.expectAccessible(.{});
            }
            return expectRoundTrip(c.gpa, b);
        };
        const png = try encode(c.gpa, b);
        defer c.gpa.free(png);
        var name: [128]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "{s}.png", .{c.shot.path});
        try dir.createDirPath(c.io, std.fs.path.dirname(path).?);
        try dir.writeFile(c.io, .{ .sub_path = path, .data = png });
        std.debug.print("{s} {d} bytes\n", .{ path, png.len });
    }
};

/// Runs `ctx.shot`'s drive on a Ui of its own.
pub fn take(ctx: *Ctx) !void {
    ctx.ui = zui.Ui.init(ctx.gpa);
    defer ctx.ui.deinit();
    defer if (ctx.win) |*x| x.close();
    try ctx.sans.init(&ctx.ui);
    ctx.ui.theme = .dark;
    ctx.ui.high_contrast = ctx.shot.high_contrast;
    ctx.ui.reduced_motion = true;
    try ctx.shot.drive(ctx);
}

/// An example's first frame.
fn first(comptime App: type) *const fn (*Ctx) anyerror!void {
    return struct {
        fn d(c: *Ctx) !void {
            var app: App = if (@hasDecl(App, "init")) try App.init(c.gpa) else if (@hasField(App, "gpa")) .{ .gpa = c.gpa } else .{};
            defer if (@hasDecl(App, "deinit")) app.deinit();
            try c.run(&app);
            try c.done();
        }
    }.d;
}

/// The showcase's first frame, its styles from its file.
fn showcaseFirst(c: *Ctx) !void {
    var styles = try zui.Styles.load(c.gpa, showcase.styles_file, null);
    defer styles.deinit();
    c.ui.styles = &styles;
    defer c.ui.styles = null;
    var app: showcase.App = .{};
    try c.run(&app);
    try c.done();
}

/// Todo with two items, one checked.
fn todoTwo(c: *Ctx) !void {
    var app: todo.App = .{ .gpa = c.gpa };
    defer app.deinit();
    try c.run(&app);
    for ([_][]const u8{ "Buy milk", "Write the docs" }) |item| {
        try c.fill(&app, .{ .role = .text_input, .label = "What needs doing?" }, item);
        try c.press(&app, .enter, .{});
    }
    try c.click(&app, .{ .role = .checkbox, .label = "Buy milk" });
    try c.done();
}

/// The form after Send with nothing typed: the summary and each field's
/// error.
fn formSent(c: *Ctx) !void {
    var app = try form.App.init(c.gpa);
    defer app.deinit();
    try c.run(&app);
    try c.click(&app, .{ .role = .button, .label = "Send" });
    try c.done();
}

/// Signup on its Billing step after Create account, the card missing.
fn signupBilling(c: *Ctx) !void {
    var app = try signup.App.init(c.gpa);
    defer app.deinit();
    try c.run(&app);
    try c.fill(&app, .{ .role = .text_input, .label = "Email" }, "ada@example.org");
    try c.fill(&app, .{ .role = .password_input, .label = "Password" }, "correct horse");
    try c.click(&app, .{ .role = .button, .label = "Next" });
    try c.click(&app, .{ .role = .radio, .label = "Paid" });
    try c.click(&app, .{ .role = .button, .label = "Next" });
    try c.click(&app, .{ .role = .button, .label = "Create account" });
    try c.done();
}

/// Tasks on files of its own: Ada's profile unless `splash`, and
/// `issues` (null: none).
const TasksRun = struct {
    app: tasks.App,
    styles: zui.Styles,

    fn init(t: *TasksRun, c: *Ctx, splash: bool, issues: ?[]const u8) !void {
        const cwd = std.Io.Dir.cwd();
        var b1: [512]u8 = undefined;
        var b2: [512]u8 = undefined;
        const config = try std.fmt.bufPrint(&b1, "{s}/config", .{c.files});
        const data = try std.fmt.bufPrint(&b2, "{s}/data", .{c.files});
        try cwd.createDirPath(c.io, config);
        try cwd.createDirPath(c.io, data);
        if (!splash) {
            var d = try cwd.openDir(c.io, config, .{});
            defer d.close(c.io);
            try d.writeFile(c.io, .{ .sub_path = "preferences.json", .data = "{\"version\":1,\"value\":{\"name\":\"Ada Lovelace\",\"email\":\"ada@example.org\",\"key\":\"ZUI\"}}" });
        }
        if (issues) |bytes| {
            var d = try cwd.openDir(c.io, data, .{});
            defer d.close(c.io);
            try d.writeFile(c.io, .{ .sub_path = "issues.json", .data = bytes });
        }
        t.styles = try zui.Styles.load(c.gpa, tasks.styles_file, null);
        errdefer t.styles.deinit();
        c.ui.styles = &t.styles;
        t.app = try .init(c.gpa, c.io, config, data);
        try t.app.attach(&c.ui);
    }

    fn deinit(t: *TasksRun, c: *Ctx) void {
        t.app.deinit();
        c.ui.styles = null;
        t.styles.deinit();
        std.Io.Dir.cwd().deleteTree(c.io, c.files) catch {};
    }
};

/// Three issues, made in the days before 9 December 2026.
const three_issues =
    \\{"version":2,"value":{"next_number":4,"issues":[
    \\{"number":1,"title":"Write the tutorial","description":"Each step a page, with its picture.","priority":"high","due":"2026-12-12","created":1796400000,"updated":1796500000},
    \\{"number":2,"title":"Fix the build","status":"done","priority":"low","created":1796410000,"updated":1796700000},
    \\{"number":3,"title":"Polish the issue cards","description":"Pills, priorities and due dates.","status":"in_progress","priority":"high","due":"2026-12-18","created":1796600000,"updated":1796800000}]}}
;

/// Tasks' list with ZUI-3 open in the drawer.
fn tasksList(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, three_issues);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.click(&t.app, .{ .role = .label, .label = "ZUI-3" });
    try c.done();
}

/// The tutorial's steps, each a state of the finished app.
fn tutorialEmpty(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, null);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.done();
}

fn tutorialIssues(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, null);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.press(&t.app, .n, .{ .ctrl = true });
    try c.fill(&t.app, .{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    try c.press(&t.app, .s, .{ .ctrl = true });
    try c.press(&t.app, .n, .{ .ctrl = true });
    try c.fill(&t.app, .{ .role = .text_input, .label = "Title" }, "Fix the build");
    try c.click(&t.app, .{ .role = .combobox, .label = "Status" });
    try c.click(&t.app, .{ .role = .menuitem, .label = "Done" });
    try c.press(&t.app, .s, .{ .ctrl = true });
    try c.click(&t.app, .{ .role = .label, .label = "ZUI-1" });
    try c.done();
}

fn tutorialValidation(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, null);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.press(&t.app, .n, .{ .ctrl = true });
    try c.fill(&t.app, .{ .role = .text_input, .label = "Title" }, "ab");
    try c.press(&t.app, .s, .{ .ctrl = true });
    try c.done();
}

fn tutorialDates(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, null);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.press(&t.app, .n, .{ .ctrl = true });
    try c.fill(&t.app, .{ .role = .text_input, .label = "Title" }, "Write the tutorial");
    try c.fill(&t.app, .{ .role = .text_input, .label = "Due" }, "yesterday");
    try c.press(&t.app, .enter, .{});
    try c.press(&t.app, .s, .{ .ctrl = true });
    try c.done();
}

fn tutorialSaving(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, "{ not json");
    defer t.deinit(c);
    try c.run(&t.app);
    try c.done();
}

fn tutorialProfile(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, true, null);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.fill(&t.app, .{ .role = .text_input, .label = "Name" }, "Ada Lovelace");
    try c.fill(&t.app, .{ .role = .text_input, .label = "Key" }, "zui");
    try c.click(&t.app, .{ .role = .button, .label = "Get Started" });
    try c.done();
}

fn tutorialFinding(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, three_issues);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.click(&t.app, .{ .role = .tab, .label = "Open" });
    try c.done();
}

fn tutorialPreferences(c: *Ctx) !void {
    var t: TasksRun = undefined;
    try t.init(c, false, three_issues);
    defer t.deinit(c);
    try c.run(&t.app);
    try c.press(&t.app, .comma, .{ .ctrl = true });
    try c.click(&t.app, .{ .role = .combobox, .label = "Style" });
    try c.click(&t.app, .{ .role = .menuitem, .label = "Light" });
    try c.done();
}

pub const app_shots = [_]AppShot{
    .{ .path = "examples/hello", .width = 320, .height = 200, .drive = first(hello.App) },
    .{ .path = "examples/todo", .width = 480, .height = 320, .drive = todoTwo },
    .{ .path = "examples/form", .width = 560, .height = 550, .drive = formSent },
    .{ .path = "examples/signup", .width = 560, .height = 420, .drive = signupBilling },
    .{ .path = "examples/tasks", .width = 1280, .height = 800, .drive = tasksList },
    .{ .path = "examples/showcase", .width = 640, .height = 480, .drive = showcaseFirst },
    .{ .path = "examples/showcase_hc", .width = 640, .height = 480, .high_contrast = true, .drive = showcaseFirst },
    .{ .path = "examples/widgets", .width = 720, .height = 480, .drive = first(widgets.App) },
    .{ .path = "tutorials/tasks/01-window", .width = 1280, .height = 800, .drive = tutorialEmpty },
    .{ .path = "tutorials/tasks/02-issues", .width = 1280, .height = 800, .drive = tutorialIssues },
    .{ .path = "tutorials/tasks/03-validation", .width = 1280, .height = 800, .drive = tutorialValidation },
    .{ .path = "tutorials/tasks/04-dates", .width = 1280, .height = 800, .drive = tutorialDates },
    .{ .path = "tutorials/tasks/05-saving", .width = 1280, .height = 800, .drive = tutorialSaving },
    .{ .path = "tutorials/tasks/06-profile", .width = 1280, .height = 800, .drive = tutorialProfile },
    .{ .path = "tutorials/tasks/07-finding", .width = 1280, .height = 800, .drive = tutorialFinding },
    .{ .path = "tutorials/tasks/08-preferences", .width = 1280, .height = 800, .audit = false, .drive = tutorialPreferences },
};

const testing = std.testing;

test "docs-shots (#1007): every app's picture is driven to its state and passes the accessibility audit (a dialog's aside)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (&app_shots, 0..) |*shot, k| {
        var buf: [256]u8 = undefined;
        var ctx: Ctx = .{ .gpa = testing.allocator, .io = testing.io, .files = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/{d}", .{ tmp.sub_path, k }), .shot = shot };
        take(&ctx) catch |err| {
            std.debug.print("in {s}\n", .{shot.path});
            return err;
        };
    }
}

test "docs-shots: every shot draws, passes the accessibility audit, and its PNG decodes to what was drawn" {
    const gpa = testing.allocator;
    for (shots) |shot| {
        var ui = zui.Ui.init(gpa);
        defer ui.deinit();
        var sans: zui.fonts.Sans = undefined;
        try sans.init(&ui);
        var win: zui.headless.Window = try .open(gpa, shot.width, shot.height, 1);
        defer win.close();
        try draw(testing.io, &ui, &win, &shot);
        const b = win.bitmap();
        var findings = try zui.testing.audit(gpa, .fromUi(&ui, b));
        defer findings.deinit();
        findings.expectAccessible(.{}) catch |err| {
            std.debug.print("in {s}\n", .{shot.name});
            return err;
        };
        try expectRoundTrip(gpa, b);
    }
}

/// `b` encoded as the PNGs are decodes to what was drawn (test-only).
fn expectRoundTrip(gpa: std.mem.Allocator, b: zui.Bitmap) !void {
    const png = try encode(gpa, b);
    defer gpa.free(png);
    var img = try zui.media.png.decode(gpa, png, .{});
    defer img.deinit(gpa);
    try std.testing.expectEqual(@as(usize, @intCast(b.width)), img.width);
    try std.testing.expectEqual(@as(usize, @intCast(b.height)), img.height);
    for (0..img.height) |y| try std.testing.expectEqualSlices(u32, b.pixels[y * b.stride ..][0..img.width], img.pixels[y * img.width ..][0..img.width]);
}
