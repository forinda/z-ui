// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala: the editor application, built on zui.
//!
//! For now (M1): `swala <file>` shows the file read-only, with line
//! numbers, in a window.

const std = @import("std");
const zui = @import("zui");

/// Monospace fonts tried in order until #36 bundles one. $SWALA_FONT
/// overrides.
const font_paths = [_][]const u8{
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
    "/usr/share/fonts/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
};

const theme = struct {
    const background = zui.Color.hex(0x1e1e2e);
    const gutter = zui.Color.hex(0x181825);
    const line_number = zui.Color.hex(0x6c7086);
    const text = zui.Color.hex(0xcdd6f4);
};

/// Text size in logical pixels.
const font_size = 14;
const tab_width = 4;

const View = struct {
    font: *const zui.Font,
    font_id: u16,
    source: []const u8,

    fn build(v: *const View, f: *zui.Ui.Frame) !void {
        const s = f.scale;
        const size = font_size * s;
        const m = zui.text.lineMetrics(v.font, size);
        const line_h = @ceil(m.height);
        const digit = zui.text.width(v.font, "0", size);
        const lines = std.mem.count(u8, v.source, "\n") + 1;
        const digits: f32 = @floatFromInt(std.fmt.count("{d}", .{lines}));
        const gutter_w = @round((digits + 2) * digit);

        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = theme.background } });
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = gutter_w, .h = f.height }, .color = theme.gutter } });

        var baseline = @round(4 * s + m.ascent);
        var it = std.mem.splitScalar(u8, v.source, '\n');
        var number: usize = 1;
        while (it.next()) |line| : ({
            number += 1;
            baseline += line_h;
        }) {
            if (baseline - m.ascent > f.height) break;
            var buf: [20]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{d}", .{number}) catch unreachable;
            const label_x = gutter_w - digit - zui.text.width(v.font, label, size);
            _ = try zui.text.draw(&f.list, f.arena, v.font, v.font_id, label, label_x, baseline, size, theme.line_number);
            try v.drawLine(f, std.mem.trimEnd(u8, line, "\r"), gutter_w + digit, baseline, size, digit);
        }
    }

    /// Draws one line, expanding tabs to the next multiple of tab_width
    /// columns.
    fn drawLine(v: *const View, f: *zui.Ui.Frame, line: []const u8, x: f32, baseline: f32, size: f32, column_w: f32) !void {
        var pen = x;
        var rest = line;
        while (rest.len > 0) {
            const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len;
            pen = try zui.text.draw(&f.list, f.arena, v.font, v.font_id, rest[0..tab], pen, baseline, size, theme.text);
            if (tab == rest.len) break;
            const stop = tab_width * column_w;
            pen = x + (@floor((pen - x) / stop) + 1) * stop;
            rest = rest[tab + 1 ..];
            if (pen > f.width) break;
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const env = init.environ_map;
    const args = init.minimal.args.vector;
    if (args.len != 2) {
        std.debug.print("usage: swala <file>\n", .{});
        std.process.exit(2);
    }
    const path = std.mem.span(args[1]);
    const source = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |e| {
        std.debug.print("swala: cannot read {s}: {s}\n", .{ path, @errorName(e) });
        std.process.exit(1);
    };
    defer gpa.free(source);

    const font_data = try loadFont(gpa, io, env.get("SWALA_FONT"));
    defer gpa.free(font_data);
    const font = try zui.Font.parse(font_data);

    var ui = zui.Ui.init(gpa);
    defer ui.deinit();
    const view: View = .{ .font = &font, .font_id = try ui.glyphs.addFont(font), .source = source };

    var socket_buf: [108]u8 = undefined;
    const socket = try zui.wayland.Connection.socketPath(&socket_buf, env.get("XDG_RUNTIME_DIR"), env.get("WAYLAND_DISPLAY"));
    var title_buf: [256]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} - swala", .{std.fs.path.basename(path)}) catch "swala";
    var window = try zui.wayland.Window.open(try zui.wayland.Connection.connect(socket), title);
    defer window.close();
    try ui.run(&window, &view, View.build);
}

fn loadFont(gpa: std.mem.Allocator, io: std.Io, override: ?[]const u8) ![]u8 {
    if (override) |p| return std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64 << 20));
    for (font_paths) |p| {
        return std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64 << 20)) catch continue;
    }
    std.debug.print("swala: no monospace font found; set SWALA_FONT to a .ttf file\n", .{});
    std.process.exit(1);
}
