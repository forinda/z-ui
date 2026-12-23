// SPDX-License-Identifier: MIT

//! Themed cursors from XCursor files, for compositors without
//! cursor-shape-v1: the window draws the cursor itself, on a cursor
//! surface (Window.zig).
//!
//! A theme is a folder `<theme>/cursors/` of files named for X11's
//! cursor names (`left_ptr`, `xterm`) or the CSS ones (`default`,
//! `text`), found in the icon folders (`XCURSOR_PATH`, else the XDG data
//! dirs' `icons`, `~/.icons`, `/usr/share/pixmaps`); a theme without a
//! cursor inherits it (`index.theme`'s `Inherits=`). `XCURSOR_THEME` and
//! `XCURSOR_SIZE` pick the theme and size.
//!
//! An XCursor file: a header ("Xcur", its size, a version, the number
//! of table entries), a table of (type, subtype, position), and chunks
//! at those positions. Image chunks (type 0xfffd0002) hold a nominal
//! size, width, height, hotspot, a delay and premultiplied ARGB pixels,
//! little-endian. Files are untrusted: every size and position is
//! checked against the file.
//!
//! Format: https://www.x.org/releases/current/doc/man/man3/Xcursor.3.xhtml
//! Themes: https://specifications.freedesktop.org/icon-theme-spec/latest/

const std = @import("std");
const builtin = @import("builtin");
const Cursor = @import("../cursor.zig").Cursor;
const files = @import("files.zig");

/// The table entry type of an image chunk.
pub const image_type: u32 = 0xfffd0002;
/// Widest and tallest an image may be (the format's own limit).
const max_dim = 0x7fff;
/// Largest cursor file read.
const max_file = 8 << 20;

/// One image of a cursor file: its pixels are premultiplied ARGB,
/// 4 bytes each, little-endian, row after row; they point into the file.
pub const Image = struct {
    width: u32,
    height: u32,
    /// The pixel the pointer is at.
    xhot: u32,
    yhot: u32,
    pixels: []const u8,
};

/// The first image of the nominal size nearest `want` (pixels) in an
/// XCursor `file`: an animation's first frame.
pub fn pick(file: []const u8, want: u32) error{InvalidCursor}!Image {
    if (file.len < 16 or !std.mem.eql(u8, file[0..4], "Xcur")) return error.InvalidCursor;
    const header = try word(file, 4);
    const ntoc = try word(file, 12);
    const toc_end = @as(u64, header) + 12 * @as(u64, ntoc);
    if (header < 16 or toc_end > file.len) return error.InvalidCursor;
    // The nearest size; the first one on a tie.
    var best: ?u32 = null;
    var k: u32 = 0;
    while (k < ntoc) : (k += 1) {
        const at = header + 12 * k;
        if (try word(file, at) != image_type) continue;
        const nominal = try word(file, at + 4);
        if (best == null or distance(nominal, want) < distance(best.?, want)) best = nominal;
    }
    const nominal = best orelse return error.InvalidCursor;
    k = 0;
    while (k < ntoc) : (k += 1) {
        const at = header + 12 * k;
        if (try word(file, at) == image_type and try word(file, at + 4) == nominal) return chunk(file, try word(file, at + 8), nominal);
    }
    unreachable;
}

/// The image chunk at `pos`, checked against the table's `nominal` size
/// and the file's end.
fn chunk(file: []const u8, pos: u32, nominal: u32) error{InvalidCursor}!Image {
    if (@as(u64, pos) + 36 > file.len) return error.InvalidCursor;
    if (try word(file, pos) != 36 or try word(file, pos + 4) != image_type or try word(file, pos + 8) != nominal) return error.InvalidCursor;
    const w = try word(file, pos + 16);
    const h = try word(file, pos + 20);
    const xhot = try word(file, pos + 24);
    const yhot = try word(file, pos + 28);
    if (w == 0 or h == 0 or w > max_dim or h > max_dim or xhot > w or yhot > h) return error.InvalidCursor;
    const bytes = @as(u64, w) * h * 4;
    if (@as(u64, pos) + 36 + bytes > file.len) return error.InvalidCursor;
    const start: usize = pos + 36;
    return .{ .width = w, .height = h, .xhot = xhot, .yhot = yhot, .pixels = file[start..][0..@intCast(bytes)] };
}

/// The little-endian u32 at `at` in `file`.
fn word(file: []const u8, at: u64) error{InvalidCursor}!u32 {
    if (at + 4 > file.len) return error.InvalidCursor;
    const i: usize = @intCast(at);
    return std.mem.readInt(u32, file[i..][0..4], .little);
}

fn distance(a: u32, b: u32) u32 {
    return if (a > b) a - b else b - a;
}

/// The file names a cursor goes by in themes, the CSS name first, then
/// the X11 ones older themes use.
pub fn names(c: Cursor) []const []const u8 {
    return switch (c) {
        .default => &.{ "default", "left_ptr" },
        .context_menu => &.{"context-menu"}, // else the arrow, after every theme
        .help => &.{ "help", "question_arrow", "whats_this" },
        .pointer => &.{ "pointer", "hand2", "hand1" },
        .progress => &.{ "progress", "left_ptr_watch", "half-busy" },
        .wait => &.{ "wait", "watch" },
        .cell => &.{ "cell", "plus" },
        .crosshair => &.{ "crosshair", "cross" },
        .text => &.{ "text", "xterm" },
        .vertical_text => &.{ "vertical-text", "xterm" },
        .alias => &.{ "alias", "dnd-link" },
        .copy => &.{ "copy", "dnd-copy" },
        .move => &.{ "move", "fleur" },
        .no_drop => &.{ "no-drop", "dnd-none" },
        .not_allowed => &.{ "not-allowed", "crossed_circle" },
        .grab => &.{ "grab", "openhand", "hand1" },
        .grabbing => &.{ "grabbing", "closedhand", "fleur" },
        .e_resize => &.{ "e-resize", "right_side" },
        .n_resize => &.{ "n-resize", "top_side" },
        .ne_resize => &.{ "ne-resize", "top_right_corner" },
        .nw_resize => &.{ "nw-resize", "top_left_corner" },
        .s_resize => &.{ "s-resize", "bottom_side" },
        .se_resize => &.{ "se-resize", "bottom_right_corner" },
        .sw_resize => &.{ "sw-resize", "bottom_left_corner" },
        .w_resize => &.{ "w-resize", "left_side" },
        .ew_resize => &.{ "ew-resize", "sb_h_double_arrow" },
        .ns_resize => &.{ "ns-resize", "sb_v_double_arrow" },
        .nesw_resize => &.{ "nesw-resize", "fd_double_arrow" },
        .nwse_resize => &.{ "nwse-resize", "bd_double_arrow" },
        .col_resize => &.{ "col-resize", "sb_h_double_arrow" },
        .row_resize => &.{ "row-resize", "sb_v_double_arrow" },
        .all_scroll => &.{ "all-scroll", "fleur" },
        .zoom_in => &.{ "zoom-in", "zoom_in" },
        .zoom_out => &.{ "zoom-out", "zoom_out" },
        .dnd_ask => &.{ "dnd-ask", "dnd-copy" },
        .all_resize => &.{ "all-resize", "fleur" },
    };
}

/// The environment variables that pick the cursor theme (the app has
/// them; `Window.openFromEnv` reads them).
pub const Env = struct {
    /// XCURSOR_THEME: the theme's name ("default" when unset).
    theme: ?[]const u8 = null,
    /// XCURSOR_SIZE: the size in pixels at scale 1 (24 when unset).
    size: ?[]const u8 = null,
    /// XCURSOR_PATH: the icon folders, colon separated, in place of the
    /// XDG ones.
    path: ?[]const u8 = null,
    home: ?[]const u8 = null,
    xdg_data_home: ?[]const u8 = null,
    xdg_data_dirs: ?[]const u8 = null,
};

/// `env` with its strings copied into one allocation, `mem` (the
/// caller's to free), for a window to keep.
pub fn dupeEnv(gpa: std.mem.Allocator, env: Env) error{OutOfMemory}!struct { env: Env, mem: []u8 } {
    const fields = .{ "theme", "size", "path", "home", "xdg_data_home", "xdg_data_dirs" };
    var len: usize = 0;
    inline for (fields) |name| if (@field(env, name)) |v| {
        len += v.len;
    };
    const mem = try gpa.alloc(u8, len);
    var copy: Env = .{};
    var at: usize = 0;
    inline for (fields) |name| if (@field(env, name)) |v| {
        @memcpy(mem[at..][0..v.len], v);
        @field(copy, name) = mem[at..][0..v.len];
        at += v.len;
    };
    return .{ .env = copy, .mem = mem };
}

/// The cursor size `env` asks for, at scale 1: 1 to 512 pixels, else 24.
pub fn size(env: Env) u32 {
    const s = nonEmpty(env.size) orelse return 24;
    const v = std.fmt.parseInt(u32, s, 10) catch return 24;
    return if (v >= 1 and v <= 512) v else 24;
}

/// The icon folders to look in, colon separated, written into `buf`.
fn searchPath(buf: []u8, env: Env) error{NoSpaceLeft}![]const u8 {
    if (nonEmpty(env.path)) |p| return std.fmt.bufPrint(buf, "{s}", .{p});
    var w: std.Io.Writer = .fixed(buf);
    if (nonEmpty(env.xdg_data_home)) |d| {
        w.print("{s}/icons:", .{d}) catch return error.NoSpaceLeft;
    } else if (nonEmpty(env.home)) |h| w.print("{s}/.local/share/icons:", .{h}) catch return error.NoSpaceLeft;
    if (nonEmpty(env.home)) |h| w.print("{s}/.icons:", .{h}) catch return error.NoSpaceLeft;
    var dirs = std.mem.tokenizeScalar(u8, nonEmpty(env.xdg_data_dirs) orelse "/usr/local/share:/usr/share", ':');
    while (dirs.next()) |d| w.print("{s}/icons:", .{d}) catch return error.NoSpaceLeft;
    w.writeAll("/usr/share/pixmaps") catch return error.NoSpaceLeft;
    return w.buffered();
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len > 0) v else null;
}

/// A cursor image loaded from a theme, its pixels its own.
pub const Loaded = struct {
    width: u32,
    height: u32,
    xhot: u32,
    yhot: u32,
    /// Premultiplied ARGB, 4 bytes a pixel, little-endian (wl_shm's
    /// argb8888).
    pixels: []u8,

    pub fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
        gpa.free(l.pixels);
        l.* = undefined;
    }
};

/// Cursor `c` from `env`'s theme, the themes it inherits, then the
/// "default" theme and its, the image nearest `px` pixels; when none
/// has that shape, the default cursor the same way; null when there's
/// none at all.
pub fn load(gpa: std.mem.Allocator, env: Env, c: Cursor, px: u32) error{OutOfMemory}!?Loaded {
    var path_buf: [4096]u8 = undefined;
    const search = searchPath(&path_buf, env) catch return null;
    var chain: Chain = .{};
    // A slot kept for "default", whatever another theme inherits.
    const theme = nonEmpty(env.theme) orelse "default";
    try chain.resolve(gpa, search, theme, if (std.mem.eql(u8, theme, "default")) 0 else 1);
    try chain.resolve(gpa, search, "default", 0);
    for ([_][]const []const u8{ names(c), names(.default) }) |list| {
        for (0..chain.len) |k| for (list) |name| {
            const file = try fileIn(gpa, search, chain.get(k), name) orelse continue;
            defer gpa.free(file);
            const im = pick(file, px) catch continue;
            return .{ .width = im.width, .height = im.height, .xhot = im.xhot, .yhot = im.yhot, .pixels = try gpa.dupe(u8, im.pixels) };
        };
    }
    return null;
}

/// Themes to search, in order: a theme, then what it inherits, breadth
/// first, each once. Bounded: a theme's `index.theme` is untrusted and
/// may list hundreds of parents, or itself.
pub const Chain = struct {
    names: [max_themes][max_name]u8 = undefined,
    lens: [max_themes]u8 = undefined,
    len: usize = 0,

    const max_themes = 16;
    const max_name = 64;

    /// Theme `k`'s name.
    pub fn get(ch: *const Chain, k: usize) []const u8 {
        return ch.names[k][0..ch.lens[k]];
    }

    /// Adds `theme` and the themes it inherits, as far as they go or
    /// there's room (leaving `keep` slots free), reading each one's
    /// `index.theme` (the first found in `search`) once.
    pub fn resolve(ch: *Chain, gpa: std.mem.Allocator, search: []const u8, theme: []const u8, keep: usize) error{OutOfMemory}!void {
        var k = ch.len;
        ch.add(theme, keep);
        while (k < ch.len) : (k += 1) {
            var buf: [4096]u8 = undefined;
            var dirs = std.mem.tokenizeScalar(u8, search, ':');
            while (dirs.next()) |d| {
                const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}/index.theme", .{ d, ch.get(k) }, 0) catch continue;
                const index = try files.read(gpa, path, 64 << 10) orelse continue;
                defer gpa.free(index);
                var lines = std.mem.tokenizeAny(u8, index, "\r\n");
                while (lines.next()) |line| {
                    const rest = if (std.mem.startsWith(u8, line, "Inherits")) std.mem.trimStart(u8, line["Inherits".len..], " \t") else continue;
                    if (rest.len == 0 or rest[0] != '=') continue;
                    var parents = std.mem.tokenizeAny(u8, rest[1..], ",;");
                    while (parents.next()) |raw| ch.add(std.mem.trim(u8, raw, " \t"), keep);
                }
                break;
            }
        }
    }

    /// Adds `theme` unless it's there, unusable or there's no room past
    /// the `keep` slots.
    fn add(ch: *Chain, theme: []const u8, keep: usize) void {
        if (ch.len + keep >= max_themes or theme.len > max_name or !plain(theme)) return;
        for (0..ch.len) |k| if (std.mem.eql(u8, ch.get(k), theme)) return;
        @memcpy(ch.names[ch.len][0..theme.len], theme);
        ch.lens[ch.len] = @intCast(theme.len);
        ch.len += 1;
    }
};

/// The file of cursor `name` in `theme` (the first of `search`'s
/// folders that has it), or null.
fn fileIn(gpa: std.mem.Allocator, search: []const u8, theme: []const u8, name: []const u8) error{OutOfMemory}!?[]u8 {
    var buf: [4096]u8 = undefined;
    var dirs = std.mem.tokenizeScalar(u8, search, ':');
    while (dirs.next()) |d| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}/cursors/{s}", .{ d, theme, name }, 0) catch continue;
        if (try files.read(gpa, path, max_file)) |file| return file;
    }
    return null;
}

/// A theme name that stays inside its folder: no slashes, not "." or "..".
fn plain(theme: []const u8) bool {
    return theme.len > 0 and std.mem.indexOfScalar(u8, theme, '/') == null and !std.mem.eql(u8, theme, ".") and !std.mem.eql(u8, theme, "..");
}

const testing = std.testing;

pub const TestImage = struct { size: u32, w: u32, h: u32, xhot: u32 = 0, yhot: u32 = 0, fill: u32 = 0xff000000 };

/// An XCursor file holding `images`, in a buffer the caller frees
/// (test-only; X11's cursor tests too).
pub fn testFile(images: []const TestImage) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    const a = testing.allocator;
    const put = struct {
        fn f(o: *std.ArrayList(u8), v: u32) !void {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, v, .little);
            try o.appendSlice(testing.allocator, &b);
        }
    }.f;
    try out.appendSlice(a, "Xcur");
    try put(&out, 16);
    try put(&out, 0x10000);
    try put(&out, @intCast(images.len));
    var pos: u32 = @intCast(16 + 12 * images.len);
    for (images) |im| {
        try put(&out, image_type);
        try put(&out, im.size);
        try put(&out, pos);
        pos += 36 + 4 * im.w * im.h;
    }
    for (images) |im| {
        for ([_]u32{ 36, image_type, im.size, 1, im.w, im.h, im.xhot, im.yhot, 50 }) |v| try put(&out, v);
        for (0..im.w * im.h) |_| try put(&out, im.fill);
    }
    return out.toOwnedSlice(a);
}

test "pick: the image nearest the size asked, its hotspot and pixels" {
    const file = try testFile(&.{
        .{ .size = 24, .w = 2, .h = 3, .xhot = 1, .yhot = 2, .fill = 0xff112233 },
        .{ .size = 48, .w = 4, .h = 4, .xhot = 3, .yhot = 3, .fill = 0xff445566 },
    });
    defer testing.allocator.free(file);
    const small = try pick(file, 20);
    try testing.expectEqual(2, small.width);
    try testing.expectEqual(3, small.height);
    try testing.expectEqual(1, small.xhot);
    try testing.expectEqual(2, small.yhot);
    try testing.expectEqual(2 * 3 * 4, small.pixels.len);
    try testing.expectEqual(0xff112233, std.mem.readInt(u32, small.pixels[0..4], .little));
    const big = try pick(file, 40);
    try testing.expectEqual(4, big.width);
}

test "pick: malformed files are errors, never reads past the end" {
    const good = try testFile(&.{.{ .size = 24, .w = 2, .h = 2, .xhot = 1, .yhot = 1 }});
    defer testing.allocator.free(good);
    _ = try pick(good, 24);
    // Every truncation.
    for (0..good.len) |n| try testing.expectError(error.InvalidCursor, pick(good[0..n], 24));
    var bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    const Patch = struct { at: usize, v: u32 };
    // Magic, table entries past the end, position past the end, chunk
    // header, width 0, width too large, hotspot outside.
    const img = 16 + 12;
    for ([_]Patch{
        .{ .at = 0, .v = 0x12345678 },
        .{ .at = 12, .v = 0x7fffffff },
        .{ .at = 16 + 8, .v = 0xfffffff0 },
        .{ .at = img, .v = 40 },
        .{ .at = img + 16, .v = 0 },
        .{ .at = img + 16, .v = 0x8000 },
        .{ .at = img + 24, .v = 3 },
    }) |p| {
        @memcpy(bad, good);
        std.mem.writeInt(u32, bad[p.at..][0..4], p.v, .little);
        try testing.expectError(error.InvalidCursor, pick(bad, 24));
    }
    // No image at all.
    const empty = try testFile(&.{});
    defer testing.allocator.free(empty);
    try testing.expectError(error.InvalidCursor, pick(empty, 24));
}

test "every cursor has names to look for, the CSS one first" {
    for (std.enums.values(Cursor)) |c| {
        const n = names(c);
        try testing.expect(n.len > 0);
        for (n[0]) |ch| try testing.expect(ch != '_' or c == .default);
    }
    try testing.expectEqualStrings("text", names(.text)[0]);
    try testing.expectEqualStrings("xterm", names(.text)[1]);
}

test "the size from XCURSOR_SIZE, else 24; nonsense is 24" {
    try testing.expectEqual(24, size(.{}));
    try testing.expectEqual(32, size(.{ .size = "32" }));
    try testing.expectEqual(24, size(.{ .size = "big" }));
    try testing.expectEqual(24, size(.{ .size = "0" }));
    try testing.expectEqual(24, size(.{ .size = "99999" }));
}

test "load: the theme's file, else an inherited theme's, by any of the cursor's names" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // files are read on Linux only
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "icons/base/cursors");
    try tmp.dir.createDirPath(io, "icons/mine/cursors");
    try tmp.dir.createDirPath(io, "other/loop");
    const xterm = try testFile(&.{.{ .size = 24, .w = 2, .h = 2, .xhot = 1, .yhot = 1, .fill = 0xff0000ff }});
    defer testing.allocator.free(xterm);
    const ptr = try testFile(&.{.{ .size = 24, .w = 3, .h = 3, .fill = 0xff00ff00 }});
    defer testing.allocator.free(ptr);
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/base/cursors/xterm", .data = xterm });
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/mine/cursors/default", .data = ptr });
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/mine/index.theme", .data = "[Icon Theme]\nName=Mine\nInherits=missing, base\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/loop/index.theme", .data = "[Icon Theme]\nInherits=loop\n" });
    var buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/nonexistent:.zig-cache/tmp/{s}/icons:.zig-cache/tmp/{s}/other", .{ tmp.sub_path, tmp.sub_path });

    // text: not in mine, in base (inherited) as xterm.
    var text = (try load(testing.allocator, .{ .theme = "mine", .path = path }, .text, 24)).?;
    defer text.deinit(testing.allocator);
    try testing.expectEqual(2, text.width);
    try testing.expectEqual(1, text.xhot);
    try testing.expectEqual(0xff0000ff, std.mem.readInt(u32, text.pixels[0..4], .little));
    // default: mine's own.
    var def = (try load(testing.allocator, .{ .theme = "mine", .path = path }, .default, 24)).?;
    defer def.deinit(testing.allocator);
    try testing.expectEqual(3, def.width);
    // A shape no theme has: the default cursor instead.
    var help = (try load(testing.allocator, .{ .theme = "mine", .path = path }, .help, 24)).?;
    defer help.deinit(testing.allocator);
    try testing.expectEqual(3, help.width);
    // A theme inheriting itself, a theme that isn't there: nothing.
    try testing.expectEqual(null, try load(testing.allocator, .{ .theme = "loop", .path = path }, .text, 24));
    try testing.expectEqual(null, try load(testing.allocator, .{ .theme = "nope", .path = "/nonexistent" }, .text, 24));
}

test "the icon folders: XCURSOR_PATH, else the XDG ones" {
    var buf: [2048]u8 = undefined;
    try testing.expectEqualStrings("/a:/b", try searchPath(&buf, .{ .path = "/a:/b", .home = "/h" }));
    try testing.expectEqualStrings("/h/.local/share/icons:/h/.icons:/usr/local/share/icons:/usr/share/icons:/usr/share/pixmaps", try searchPath(&buf, .{ .home = "/h" }));
    try testing.expectEqualStrings("/d/icons:/h/.icons:/x/icons:/y/icons:/usr/share/pixmaps", try searchPath(&buf, .{ .home = "/h", .xdg_data_home = "/d", .xdg_data_dirs = "/x:/y" }));
}

test "the theme chain: each theme once, breadth first, bounded; a hostile index.theme costs little" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // files are read on Linux only
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    for ([_][]const u8{ "i/a", "i/b", "i/c" }) |d| try tmp.dir.createDirPath(io, d);
    // a and b inherit each other hundreds of times over: without a list
    // of themes seen, finding c this way takes 300^8 steps.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "[Icon Theme]\nInherits=");
    for (0..300) |_| try text.appendSlice(testing.allocator, "b,a,");
    try text.appendSlice(testing.allocator, "c\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "i/a/index.theme", .data = text.items });
    try tmp.dir.writeFile(io, .{ .sub_path = "i/b/index.theme", .data = "[Icon Theme]\nInherits=a,a,a,a\n" });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/i", .{tmp.sub_path});
    var chain: Chain = .{};
    try chain.resolve(testing.allocator, path, "a", 0);
    try testing.expectEqual(3, chain.len);
    try testing.expectEqualStrings("a", chain.get(0));
    try testing.expectEqualStrings("b", chain.get(1));
    try testing.expectEqualStrings("c", chain.get(2));
}

test "load: every theme is searched for the shape before falling back to the arrow" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // files are read on Linux only
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "i/mine/cursors");
    try tmp.dir.createDirPath(io, "i/default/cursors");
    const arrow = try testFile(&.{.{ .size = 24, .w = 3, .h = 3 }});
    defer testing.allocator.free(arrow);
    const beam = try testFile(&.{.{ .size = 24, .w = 1, .h = 5 }});
    defer testing.allocator.free(beam);
    try tmp.dir.writeFile(io, .{ .sub_path = "i/mine/cursors/left_ptr", .data = arrow });
    try tmp.dir.writeFile(io, .{ .sub_path = "i/default/cursors/xterm", .data = beam });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/i", .{tmp.sub_path});
    var l = (try load(testing.allocator, .{ .theme = "mine", .path = path }, .text, 24)).?;
    defer l.deinit(testing.allocator);
    try testing.expectEqual(1, l.width); // the default theme's text cursor, not mine's arrow
}

test "load: an inherited theme's context-menu cursor before the theme's arrow" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // files are read on Linux only
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "i/mine/cursors");
    try tmp.dir.createDirPath(io, "i/base/cursors");
    const arrow = try testFile(&.{.{ .size = 24, .w = 3, .h = 3 }});
    defer testing.allocator.free(arrow);
    const menu = try testFile(&.{.{ .size = 24, .w = 5, .h = 5 }});
    defer testing.allocator.free(menu);
    try tmp.dir.writeFile(io, .{ .sub_path = "i/mine/cursors/left_ptr", .data = arrow });
    try tmp.dir.writeFile(io, .{ .sub_path = "i/mine/index.theme", .data = "[Icon Theme]\nInherits=base\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "i/base/cursors/context-menu", .data = menu });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/i", .{tmp.sub_path});
    var l = (try load(testing.allocator, .{ .theme = "mine", .path = path }, .context_menu, 24)).?;
    defer l.deinit(testing.allocator);
    try testing.expectEqual(5, l.width);
}

test "load: a theme naming more parents than the chain holds still falls back to the default theme" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // files are read on Linux only
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "i/many");
    try tmp.dir.createDirPath(io, "i/default/cursors");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "[Icon Theme]\nInherits=");
    for (0..30) |k| try text.print(testing.allocator, "p{d},", .{k});
    try text.appendSlice(testing.allocator, "\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "i/many/index.theme", .data = text.items });
    const beam = try testFile(&.{.{ .size = 24, .w = 1, .h = 5 }});
    defer testing.allocator.free(beam);
    try tmp.dir.writeFile(io, .{ .sub_path = "i/default/cursors/xterm", .data = beam });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/i", .{tmp.sub_path});
    var l = (try load(testing.allocator, .{ .theme = "many", .path = path }, .text, 24)).?;
    defer l.deinit(testing.allocator);
    try testing.expectEqual(1, l.width);
}

test "load: with no theme set, default's own parents all fit: no slot kept" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // files are read on Linux only
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "i/default");
    try tmp.dir.createDirPath(io, "i/p14/cursors");
    try tmp.dir.writeFile(io, .{ .sub_path = "i/default/index.theme", .data = "[Icon Theme]\nInherits=p0,p1,p2,p3,p4,p5,p6,p7,p8,p9,p10,p11,p12,p13,p14\n" });
    const beam = try testFile(&.{.{ .size = 24, .w = 1, .h = 5 }});
    defer testing.allocator.free(beam);
    try tmp.dir.writeFile(io, .{ .sub_path = "i/p14/cursors/xterm", .data = beam });
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/i", .{tmp.sub_path});
    var l = (try load(testing.allocator, .{ .path = path }, .text, 24)).?;
    defer l.deinit(testing.allocator);
    try testing.expectEqual(1, l.width);
}
