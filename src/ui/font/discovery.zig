// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Finding fonts on the system and choosing them by name.
//!
//! `scan` walks font directories and lists every face it finds (family,
//! style, path, monospaced or not): what a font picker shows. It reads
//! only each file's header, table directory and `name`/`post` tables, so
//! big collections cost a few small reads, not their whole size.
//!
//! `resolve` turns a font setting into an ordered fallback list, the way
//! editors take it: comma-separated entries tried left to right, each a
//! family name ("JetBrains Mono"), a file path ("/opt/fonts/My.ttf") or a
//! generic name (`monospace`, `sans-serif`) that means a bundled font.
//! Without a catalog (discovery off) only paths and generics resolve.
//!
//! Directories follow the XDG Base Directory spec, as fontconfig does:
//! https://specifications.freedesktop.org/basedir-spec/latest/
//!
//! Font files are untrusted: malformed ones are skipped, never fatal.

const std = @import("std");
const Font = @import("Font.zig");
const names = @import("names.zig");
const log = std.log.scoped(.font);

/// One face of one font file.
pub const Entry = struct {
    family: []const u8,
    style: []const u8,
    path: []const u8,
    /// Face index within a .ttc collection; 0 for single fonts.
    face: u32,
    /// The font says it is monospaced (post.isFixedPitch).
    fixed_pitch: bool,
    /// Has outlines we can draw (TrueType glyf or CFF); see Font.hasOutlines.
    outlines: bool,
};

/// Every face found by `scan`. Strings live in the catalog's arena.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    /// Frees the catalog.
    pub fn deinit(c: *Catalog) void {
        c.arena.deinit();
    }
};

/// Where one entry of a font setting comes from.
pub const Source = union(enum) {
    bundled_mono,
    bundled_sans,
    file: struct { path: []const u8, face: u32 = 0 },
};

/// Environment variables that place font directories on Linux.
pub const Env = struct {
    home: ?[]const u8 = null,
    xdg_data_home: ?[]const u8 = null,
    xdg_data_dirs: ?[]const u8 = null,
};

/// Font directories on Linux, most personal first: $XDG_DATA_HOME/fonts
/// (default ~/.local/share/fonts), ~/.fonts, then each of $XDG_DATA_DIRS
/// (default /usr/local/share:/usr/share) + /fonts. Strings are allocated
/// in `arena`.
pub fn linuxDirs(arena: std.mem.Allocator, env: Env) error{OutOfMemory}![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    const home = nonEmpty(env.home);
    if (nonEmpty(env.xdg_data_home)) |d| {
        try dirs.append(arena, try fontsIn(arena, d));
    } else if (home) |h| {
        try dirs.append(arena, try std.fmt.allocPrint(arena, "{s}/.local/share/fonts", .{trimSlash(h)}));
    }
    if (home) |h| try dirs.append(arena, try std.fmt.allocPrint(arena, "{s}/.fonts", .{trimSlash(h)}));
    var it = std.mem.tokenizeScalar(u8, nonEmpty(env.xdg_data_dirs) orelse "/usr/local/share:/usr/share", ':');
    while (it.next()) |d| try dirs.append(arena, try fontsIn(arena, d));
    return dirs.toOwnedSlice(arena);
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

fn trimSlash(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "/");
}

fn fontsIn(arena: std.mem.Allocator, dir: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/fonts", .{trimSlash(dir)});
}

/// Lists every font face under `dirs` (recursively). Missing or unreadable
/// directories and files are skipped.
///
/// ponytail: rescans every time (~1000 faces: 8 ms warm, ~350 ms with a
/// cold disk cache); cache
/// the catalog keyed by directory mtimes, as fontconfig does, if startup
/// time shows it.
pub fn scan(gpa: std.mem.Allocator, io: std.Io, dirs: []const []const u8) error{OutOfMemory}!Catalog {
    var cat: Catalog = .{ .arena = .init(gpa) };
    errdefer cat.deinit();
    const start: std.Io.Timestamp = .now(io, .awake);
    for (dirs) |root| {
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
            log.debug("skip {s}: {s}", .{ root, @errorName(err) });
            continue;
        };
        log.debug("scanning {s}", .{root});
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!isFontFile(entry.basename)) continue;
            const file = entry.dir.openFile(io, entry.basename, .{}) catch continue;
            defer file.close(io);
            try addFile(&cat, gpa, io, file, root, entry.path);
        }
    }
    const ns = start.durationTo(.now(io, .awake)).toNanoseconds();
    log.debug("found {d} faces in {d} dirs in {d} ms", .{ cat.entries.items.len, dirs.len, @divTrunc(ns, std.time.ns_per_ms) });
    return cat;
}

fn isFontFile(name: []const u8) bool {
    if (name.len < 4) return false;
    const ext = name[name.len - 4 ..];
    for ([_][]const u8{ ".ttf", ".otf", ".ttc" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// Most tables a face may list, and the biggest name table there can be:
/// a 6-byte header, up to 65535 12-byte records, and strings that end at
/// most at storage offset + string offset + length, each a u16. Bigger
/// is never needed, so nothing valid is cut off.
const max_tables = 256;
const max_name_table = 6 + 12 * 65535 + 3 * 65535;

/// Adds every face of `file` to the catalog. Malformed faces are skipped.
fn addFile(cat: *Catalog, gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, root: []const u8, sub: []const u8) error{OutOfMemory}!void {
    var head: [12]u8 = undefined;
    if ((file.readPositionalAll(io, &head, 0) catch return) < head.len) return;
    var offsets_buf: [Font.max_faces]u32 = undefined;
    var offsets: []const u32 = &.{0};
    if (std.mem.eql(u8, head[0..4], "ttcf")) {
        const n = std.mem.readInt(u32, head[8..12], .big);
        if (n == 0 or n > Font.max_faces) return;
        var raw: [4 * Font.max_faces]u8 = undefined;
        if ((file.readPositionalAll(io, raw[0 .. 4 * n], 12) catch return) < 4 * n) return;
        for (0..n) |i| offsets_buf[i] = std.mem.readInt(u32, raw[4 * i ..][0..4], .big);
        offsets = offsets_buf[0..n];
    }
    var path: ?[]const u8 = null;
    for (offsets, 0..) |off, i| {
        var info = (try describeFace(gpa, io, file, off)) orelse continue;
        defer info.deinit(gpa);
        const a = cat.arena.allocator();
        var buf: [256]u8 = undefined;
        const family = names.family(info.name, &buf) orelse continue;
        const fam = try a.dupe(u8, family);
        const style = try a.dupe(u8, names.style(info.name, &buf) orelse "Regular");
        if (path == null) path = try std.fmt.allocPrint(a, "{s}/{s}", .{ trimSlash(root), sub });
        try cat.entries.append(a, .{
            .family = fam,
            .style = style,
            .path = path.?,
            .face = @intCast(i),
            .fixed_pitch = info.fixed_pitch,
            .outlines = info.outlines,
        });
    }
}

const FaceInfo = struct {
    name: []u8,
    fixed_pitch: bool,
    outlines: bool,

    fn deinit(f: *FaceInfo, gpa: std.mem.Allocator) void {
        gpa.free(f.name);
    }
};

/// Reads the table directory at `off` and the name and post tables.
fn describeFace(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, off: u32) error{OutOfMemory}!?FaceInfo {
    var head: [12]u8 = undefined;
    if ((file.readPositionalAll(io, &head, off) catch return null) < head.len) return null;
    switch (std.mem.readInt(u32, head[0..4], .big)) {
        0x00010000, 0x74727565, 0x4f54544f => {}, // 1.0, 'true', 'OTTO'
        else => return null,
    }
    const n = std.mem.readInt(u16, head[4..6], .big);
    if (n > max_tables) return null;
    var dir_buf: [16 * max_tables]u8 = undefined;
    const dir = dir_buf[0 .. 16 * @as(usize, n)];
    if ((file.readPositionalAll(io, dir, @as(u64, off) + 12) catch return null) < dir.len) return null;

    var name: ?[2]u32 = null;
    var post: ?[2]u32 = null;
    var glyf = false;
    var loca = false;
    var cff = false; // CFF or CFF2; load checks it parses
    for (0..n) |i| {
        const rec = dir[16 * i ..][0..16];
        const where: [2]u32 = .{ std.mem.readInt(u32, rec[8..12], .big), std.mem.readInt(u32, rec[12..16], .big) };
        if (std.mem.eql(u8, rec[0..4], "name")) name = where;
        if (std.mem.eql(u8, rec[0..4], "post")) post = where;
        if (std.mem.eql(u8, rec[0..4], "glyf")) glyf = true;
        if (std.mem.eql(u8, rec[0..4], "loca")) loca = true;
        if (std.mem.eql(u8, rec[0..4], "CFF ") or std.mem.eql(u8, rec[0..4], "CFF2")) cff = true;
    }
    const name_rec = name orelse return null;
    const name_data = try gpa.alloc(u8, @min(name_rec[1], max_name_table));
    errdefer gpa.free(name_data);
    const got = file.readPositionalAll(io, name_data, name_rec[0]) catch 0;

    var fixed_pitch = false;
    if (post) |p| {
        var pb: [16]u8 = undefined;
        if (p[1] >= 16 and (file.readPositionalAll(io, &pb, p[0]) catch 0) == 16)
            fixed_pitch = std.mem.readInt(u32, pb[12..16], .big) != 0;
    }
    return .{ .name = name_data[0..got], .fixed_pitch = fixed_pitch, .outlines = (glyf and loca) or cff };
}

/// Appends the sources named by `setting` to `out`, in order, then
/// `last` unless already there. Unknown family names and fonts we cannot
/// draw are skipped. `catalog` null means discovery is off. Paths borrow
/// from `setting` or the catalog.
pub fn resolve(gpa: std.mem.Allocator, catalog: ?*const Catalog, setting: []const u8, last: Source, out: *std.ArrayList(Source)) error{OutOfMemory}!void {
    var it = std.mem.splitScalar(u8, setting, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, std.mem.trim(u8, raw, " \t"), "'\"");
        if (entry.len == 0) continue;
        const source: Source = if (generic(entry)) |g|
            g
        else if (isPath(entry))
            .{ .file = .{ .path = entry } }
        else if (catalog) |c|
            (findFamily(c, entry) orelse continue)
        else
            continue;
        try out.append(gpa, source);
    }
    for (out.items) |s| if (sameSource(s, last)) return;
    try out.append(gpa, last);
}

/// Whether `setting` names any family, so resolving it needs a catalog;
/// settings of only paths and generic names skip the scan.
pub fn wantsCatalog(setting: []const u8) bool {
    var it = std.mem.splitScalar(u8, setting, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, std.mem.trim(u8, raw, " \t"), "'\"");
        if (entry.len > 0 and generic(entry) == null and !isPath(entry)) return true;
    }
    return false;
}

/// Fonts loaded from sources, in order. Owns the file bytes they borrow.
pub const Loaded = struct {
    gpa: std.mem.Allocator,
    fonts: std.ArrayList(Font) = .empty,
    files: std.ArrayList([]u8) = .empty,

    /// Frees the loaded fonts.
    pub fn deinit(l: *Loaded) void {
        for (l.files.items) |f| l.gpa.free(f);
        l.files.deinit(l.gpa);
        l.fonts.deinit(l.gpa);
    }
};

/// Biggest font file `load` reads.
const max_font_file = 64 << 20;

/// Loads each source. Files that are missing, malformed or have no
/// outlines we can draw are skipped with a warning, so a bad entry in a
/// setting falls through to the next. A path starting with `~/` is under
/// `home`.
pub fn load(gpa: std.mem.Allocator, io: std.Io, sources: []const Source, home: ?[]const u8) error{OutOfMemory}!Loaded {
    const bundled = @import("bundled.zig");
    var l: Loaded = .{ .gpa = gpa };
    errdefer l.deinit();
    for (sources) |src| switch (src) {
        .bundled_mono, .bundled_sans => {
            log.debug("font {d}: {t}", .{ l.fonts.items.len, src });
            try l.fonts.append(gpa, Font.parse(if (src == .bundled_mono) bundled.mono else bundled.sans) catch unreachable);
        },
        .file => |f| {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = if (std.mem.startsWith(u8, f.path, "~/") and home != null)
                std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ trimSlash(home.?), f.path[2..] }) catch continue
            else
                f.path;
            const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_font_file)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.warn("{s}: {s}", .{ path, @errorName(err) });
                    continue;
                },
            };
            const font = Font.parseFace(data, f.face) catch |err| {
                log.warn("{s}: {s}", .{ path, @errorName(err) });
                gpa.free(data);
                continue;
            };
            if (!font.hasOutlines()) {
                log.warn("{s}: no drawable outlines", .{path});
                gpa.free(data);
                continue;
            }
            var name_buf: [128]u8 = undefined;
            log.debug("font {d}: {s} face {d} ({s})", .{ l.fonts.items.len, path, f.face, if (font.tables.name) |n| names.family(n, &name_buf) orelse "?" else "?" });
            l.files.append(gpa, data) catch |err| {
                gpa.free(data);
                return err;
            };
            try l.fonts.append(gpa, font);
        },
    };
    return l;
}

fn generic(name: []const u8) ?Source {
    if (std.ascii.eqlIgnoreCase(name, "monospace")) return .bundled_mono;
    for ([_][]const u8{ "sans-serif", "sans", "system-ui" }) |g| if (std.ascii.eqlIgnoreCase(name, g)) return .bundled_sans;
    return null;
}

fn isPath(entry: []const u8) bool {
    return entry[0] == '~' or std.mem.indexOfAny(u8, entry, "/\\") != null;
}

/// The family's regular face if it has one, else its first drawable face.
fn findFamily(c: *const Catalog, family: []const u8) ?Source {
    var best: ?Entry = null;
    for (c.entries.items) |e| {
        if (!e.outlines or !std.ascii.eqlIgnoreCase(e.family, family)) continue;
        if (best == null) best = e;
        for ([_][]const u8{ "Regular", "Book", "Normal", "Roman" }) |s| {
            if (std.ascii.eqlIgnoreCase(e.style, s)) return .{ .file = .{ .path = e.path, .face = e.face } };
        }
    }
    const e = best orelse return null;
    return .{ .file = .{ .path = e.path, .face = e.face } };
}

fn sameSource(a: Source, b: Source) bool {
    return switch (a) {
        .bundled_mono => b == .bundled_mono,
        .bundled_sans => b == .bundled_sans,
        .file => |f| b == .file and f.face == b.file.face and std.mem.eql(u8, f.path, b.file.path),
    };
}

const testing = std.testing;
const test_font = @import("test_font.zig");

test "Linux font directories follow XDG with defaults" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = try linuxDirs(a, .{ .home = "/home/u" });
    try testing.expectEqual(4, defaults.len);
    try testing.expectEqualStrings("/home/u/.local/share/fonts", defaults[0]);
    try testing.expectEqualStrings("/home/u/.fonts", defaults[1]);
    try testing.expectEqualStrings("/usr/local/share/fonts", defaults[2]);
    try testing.expectEqualStrings("/usr/share/fonts", defaults[3]);

    const custom = try linuxDirs(a, .{ .home = "/h", .xdg_data_home = "/data", .xdg_data_dirs = "/a:/b/:" });
    try testing.expectEqual(4, custom.len);
    try testing.expectEqualStrings("/data/fonts", custom[0]);
    try testing.expectEqualStrings("/a/fonts", custom[2]);
    try testing.expectEqualStrings("/b/fonts", custom[3]);

    try testing.expectEqual(2, (try linuxDirs(a, .{})).len); // no home: system dirs only
}

/// A temp dir with fonts: a/Test.ttf (Test Sans), a/b/Pair.TTC (Mono
/// Pair ×2 faces, monospaced), a/notes.txt and a/broken.ttf.
fn fixture(tmp: *testing.TmpDir) !void {
    var t1: test_font.TestFont = .{};
    defer t1.deinit();
    var t2: test_font.TestFont = .{ .family = "Mono Pair", .fixed_pitch = true };
    defer t2.deinit();
    var t3: test_font.TestFont = .{ .family = "Mono Pair", .fixed_pitch = true };
    defer t3.deinit();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/Test.ttf", .data = try t1.build(false) });
    const ttc = try test_font.collection(&.{ try t2.build(false), try t3.build(false) });
    defer testing.allocator.free(ttc);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/Pair.TTC", .data = ttc });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/notes.txt", .data = "not a font" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/broken.ttf", .data = "\x00\x01\x00\x00garbage" });
}

fn tmpPath(tmp: *testing.TmpDir, sub: []const u8, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, sub });
}

test "scan lists every face, recursively, and skips junk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    var buf: [256]u8 = undefined;
    const root = try tmpPath(&tmp, "a", &buf);
    var cat = try scan(testing.allocator, testing.io, &.{ root, "/nonexistent/fonts" });
    defer cat.deinit();

    try testing.expectEqual(3, cat.entries.items.len);
    var pair_faces: u32 = 0;
    for (cat.entries.items) |e| {
        try testing.expectEqualStrings("Regular", e.style);
        try testing.expect(e.outlines);
        if (std.mem.eql(u8, e.family, "Mono Pair")) {
            try testing.expect(e.fixed_pitch);
            try testing.expectEqualStrings("Pair.TTC", std.fs.path.basename(e.path));
            pair_faces |= @as(u32, 1) << @intCast(e.face);
        } else {
            try testing.expectEqualStrings("Test Sans", e.family);
            try testing.expect(!e.fixed_pitch);
            try testing.expectEqualStrings("Test.ttf", std.fs.path.basename(e.path));
        }
    }
    try testing.expectEqual(0b11, pair_faces);
}

test "scan lists collections with more than 256 faces" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: test_font.TestFont = .{};
    defer t.deinit();
    const face = try t.build(false);
    var faces: [300][]const u8 = undefined;
    @memset(&faces, face);
    const ttc = try test_font.collection(&faces);
    defer testing.allocator.free(ttc);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Many.ttc", .data = ttc });
    var buf: [256]u8 = undefined;
    var cat = try scan(testing.allocator, testing.io, &.{try tmpPath(&tmp, "", &buf)});
    defer cat.deinit();
    try testing.expectEqual(300, cat.entries.items.len);
}

test "resolve reads the setting left to right and ends with the fallback" {
    var cat: Catalog = .{ .arena = .init(testing.allocator) };
    defer cat.deinit();
    const a = cat.arena.allocator();
    try cat.entries.appendSlice(a, &.{
        .{ .family = "Fira Code", .style = "Bold", .path = "/f/FiraCode-Bold.ttf", .face = 0, .fixed_pitch = true, .outlines = true },
        .{ .family = "Fira Code", .style = "Regular", .path = "/f/FiraCode-Regular.ttf", .face = 0, .fixed_pitch = true, .outlines = true },
        .{ .family = "Only CFF", .style = "Regular", .path = "/f/OnlyCff.otf", .face = 0, .fixed_pitch = false, .outlines = false },
        .{ .family = "Noto Sans CJK", .style = "Regular", .path = "/f/NotoCJK.ttc", .face = 2, .fixed_pitch = false, .outlines = true },
    });

    var out: std.ArrayList(Source) = .empty;
    defer out.deinit(testing.allocator);
    try resolve(testing.allocator, &cat, " 'fira code' , Missing Font, \"Only CFF\", /opt/My Font.ttf, Noto Sans CJK, sans-serif", .bundled_mono, &out);
    const got = out.items;
    try testing.expectEqual(5, got.len);
    try testing.expectEqualStrings("/f/FiraCode-Regular.ttf", got[0].file.path); // Regular preferred
    try testing.expectEqualStrings("/opt/My Font.ttf", got[1].file.path);
    try testing.expectEqual(2, got[2].file.face);
    try testing.expectEqual(Source.bundled_sans, got[3]);
    try testing.expectEqual(Source.bundled_mono, got[4]);
}

test "resolve without a catalog keeps paths and generics, and never duplicates the fallback" {
    var out: std.ArrayList(Source) = .empty;
    defer out.deinit(testing.allocator);
    try resolve(testing.allocator, null, "Fira Code, ~/fonts/x.ttf, monospace", .bundled_mono, &out);
    try testing.expectEqual(2, out.items.len);
    try testing.expectEqualStrings("~/fonts/x.ttf", out.items[0].file.path);
    try testing.expectEqual(Source.bundled_mono, out.items[1]);

    out.clearRetainingCapacity();
    try resolve(testing.allocator, null, "", .bundled_sans, &out);
    try testing.expectEqual(1, out.items.len);
}

test "wantsCatalog only when the setting names a family" {
    try testing.expect(!wantsCatalog(""));
    try testing.expect(!wantsCatalog("monospace, /x/y.ttf, '~/z.ttf'"));
    try testing.expect(wantsCatalog("monospace, Fira Code"));
}

test "load reads each source, skips unreadable ones, expands ~" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    var buf: [256]u8 = undefined;
    const ttf = try tmpPath(&tmp, "a/Test.ttf", &buf);
    var home_buf: [256]u8 = undefined;
    const home = try tmpPath(&tmp, "a", &home_buf);
    var loaded = try load(testing.allocator, testing.io, &.{
        .{ .file = .{ .path = ttf } },
        .{ .file = .{ .path = "/nonexistent/font.ttf" } },
        .{ .file = .{ .path = "~/broken.ttf" } },
        .{ .file = .{ .path = "~/b/Pair.TTC", .face = 1 } },
        .bundled_mono,
    }, home);
    defer loaded.deinit();
    const fonts = loaded.fonts.items;
    try testing.expectEqual(3, fonts.len);
    var nb: [64]u8 = undefined;
    try testing.expectEqualStrings("Test Sans", names.family(fonts[0].tables.name.?, &nb).?);
    try testing.expectEqualStrings("Mono Pair", names.family(fonts[1].tables.name.?, &nb).?);
    try testing.expectEqualStrings("JetBrains Mono", names.family(fonts[2].tables.name.?, &nb).?);
}

test "scan sees CFF (.otf) fonts as drawable, so families find them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: test_font.TestFont = .{ .cff = true, .family = "Otf Sans" };
    defer t.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Otf.otf", .data = try t.build(false) });
    var buf: [256]u8 = undefined;
    const root = try tmpPath(&tmp, "", &buf);
    var cat = try scan(testing.allocator, testing.io, &.{root});
    defer cat.deinit();
    try testing.expectEqual(1, cat.entries.items.len);
    try testing.expect(cat.entries.items[0].outlines);
    try testing.expect(findFamily(&cat, "Otf Sans") != null);
}
