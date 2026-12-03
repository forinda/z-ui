// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala: the editor application, built on zui.
//!
//! For now (M1): `swala <file>` shows the file read-only, with line
//! numbers, in a window.

const std = @import("std");
const zui = @import("zui");
const log = @import("log.zig");

/// Every message is compiled in; `log.logFn` filters at run time.
pub const std_options: std.Options = .{ .log_level = .debug, .logFn = log.logFn };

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
    /// Fallback chain, primary first; line metrics come from the primary.
    faces: []const zui.text.Face,
    source: []const u8,

    fn build(v: *const View, f: *zui.Ui.Frame) !void {
        f.cursor = .text; // the whole window is text, for now
        const s = f.scale;
        const size = font_size * s;
        const m = zui.text.lineMetrics(v.faces[0].font, size);
        const line_h = @ceil(m.height);
        const digit = zui.text.width(v.faces, "0", size);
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
            const label_x = gutter_w - digit - zui.text.width(v.faces, label, size);
            _ = try zui.text.draw(&f.list, f.arena, v.faces, label, label_x, baseline, size, theme.line_number);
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
            pen = try zui.text.draw(&f.list, f.arena, v.faces, rest[0..tab], pen, baseline, size, theme.text);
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
    log.init(io, env, if (args.len == 2) std.mem.span(args[1]) else null);
    defer log.deinit();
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
    const view: View = .{ .faces = faces, .source = source };

    var socket_buf: [108]u8 = undefined;
    const socket = try zui.wayland.Connection.socketPath(&socket_buf, env.get("XDG_RUNTIME_DIR"), env.get("WAYLAND_DISPLAY"));
    var title_buf: [256]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} - swala", .{std.fs.path.basename(path)}) catch "swala";
    var window = try zui.wayland.Window.open(try zui.wayland.Connection.connect(socket), title);
    defer window.close();
    try ui.run(io, &window, &view, View.build);
}

test {
    _ = @import("log.zig");
}
