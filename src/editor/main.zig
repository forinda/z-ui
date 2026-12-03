// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! swala: the editor application, built on zui.
//!
//! For now: `swala <file>` shows the file read-only, with line numbers,
//! in a window; the wheel or touchpad scrolls it.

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
    lines: usize,
    /// Columns of the widest line, for the horizontal scroll range.
    // ponytail: columns × the width of "0" is exact for monospace text,
    // the only kind swala draws; text layout (E4) will measure lines.
    widest: usize,
    scroll: zui.Scroll = .{},

    fn init(faces: []const zui.text.Face, source: []const u8) View {
        return .{ .faces = faces, .source = source, .lines = std.mem.count(u8, source, "\n") + 1, .widest = widest(source) };
    }

    fn build(v: *View, f: *zui.Ui.Frame) !void {
        f.cursor = .text; // the whole window is text, for now
        const s = f.scale;
        const size = font_size * s;
        const m = zui.text.lineMetrics(v.faces[0].font, size);
        const line_h = @ceil(m.height);
        const digit = zui.text.width(v.faces, "0", size);
        const digits: f32 = @floatFromInt(std.fmt.count("{d}", .{v.lines}));
        const gutter_w = @round((digits + 2) * digit);
        const pad = @round(4 * s);

        // The text scrolls both ways inside its viewport; the gutter
        // follows it vertically only.
        const text_view: zui.DrawList.Rect = .{ .x = gutter_w, .y = 0, .w = @max(0, f.width - gutter_w), .h = f.height };
        const content_w = @as(f32, @floatFromInt(v.widest + 2)) * digit;
        const content_h = @as(f32, @floatFromInt(v.lines)) * line_h + 2 * pad;
        v.scroll.update(f.events, f.pointer, text_view, content_w, content_h, 3 * line_h);

        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = theme.background } });
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = gutter_w, .h = f.height }, .color = theme.gutter } });

        // ponytail: walks the source from the top every frame and skips
        // lines above the viewport; a line index (#64) jumps straight to
        // the first visible line.
        const top = @round(pad + m.ascent - v.scroll.y);
        for ([_]bool{ false, true }) |text_pass| {
            if (text_pass) try v.scroll.begin(f, text_view);
            var baseline = top;
            var it = std.mem.splitScalar(u8, v.source, '\n');
            var number: usize = 1;
            while (it.next()) |line| : ({
                number += 1;
                baseline += line_h;
            }) {
                if (baseline + line_h < 0) continue; // above the viewport
                if (baseline - m.ascent > f.height) break;
                if (text_pass) {
                    try v.drawLine(f, std.mem.trimEnd(u8, line, "\r"), gutter_w + digit - v.scroll.x, baseline, size, digit);
                } else {
                    var buf: [20]u8 = undefined;
                    const label = std.fmt.bufPrint(&buf, "{d}", .{number}) catch unreachable;
                    const label_x = gutter_w - digit - zui.text.width(v.faces, label, size);
                    _ = try zui.text.draw(&f.list, f.arena, v.faces, label, label_x, baseline, size, theme.line_number);
                }
            }
            if (text_pass) try v.scroll.end(f);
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

/// Width of `line` in columns: one per code point, tabs to the next
/// multiple of `tab_width`.
fn columns(line: []const u8) usize {
    var n: usize = 0;
    for (line) |c| {
        if (c == '\t') {
            n = (n / tab_width + 1) * tab_width;
        } else if (c & 0xc0 != 0x80) { // not a UTF-8 continuation byte
            n += 1;
        }
    }
    return n;
}

/// Columns of the widest line in `source`.
fn widest(source: []const u8) usize {
    var most: usize = 0;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| most = @max(most, columns(std.mem.trimEnd(u8, line, "\r")));
    return most;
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
    var view: View = .init(faces, source);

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

test "columns count code points and expand tabs to the next stop" {
    try std.testing.expectEqual(0, columns(""));
    try std.testing.expectEqual(5, columns("héllo"));
    try std.testing.expectEqual(4, columns("\t"));
    try std.testing.expectEqual(5, columns("ab\tc")); // tab to column 4, then c
    try std.testing.expectEqual(8, columns("abcd\t")); // at a stop: a full tab
}

test "widest line in columns, \\r ignored" {
    try std.testing.expectEqual(6, widest("ab\n\tcd\r\nxyz"));
}
