// SPDX-License-Identifier: MIT

//! Finding fonts on the system and choosing them by name.
//!
//! `scan` walks font directories and lists every face it finds (family,
//! style, path, monospaced or not): what a font picker shows. It reads
//! only each file's header, table directory and `name`/`post` tables, so
//! big collections cost a few small reads, not their whole size.
//! `scanCached` keeps the catalog in the app's cache directory and checks
//! it with a `stat` per directory and font file, as fontconfig checks its
//! caches by directory mtimes: a scan only when fonts changed.
//!
//! `resolve` turns a font setting into an ordered fallback list, the way
//! editors take it: comma-separated entries tried left to right, each a
//! family name ("JetBrains Mono"), a file path ("/opt/fonts/My.ttf") or a
//! generic name (`monospace`, `sans-serif`) that means a bundled font.
//! Without a catalog (discovery off) only paths and generics resolve.
//! `load` maps the chosen files into memory, so a face's tables are read
//! from disk when first used.
//!
//! Directories follow the XDG Base Directory spec, as fontconfig does:
//! https://specifications.freedesktop.org/basedir-spec/latest/
//! On Windows (#73) the system's fonts folder and the one fonts a user
//! installs without being an administrator go to (Windows 10 1809 on):
//! https://learn.microsoft.com/en-us/windows/win32/gdi/font-installation-and-deletion
//!
//! Font files are untrusted: malformed ones are skipped, never fatal.

const std = @import("std");
const builtin = @import("builtin");
const Font = @import("Font.zig");
const names = @import("names.zig");
const paths = @import("../platform/paths.zig");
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
    /// Has color glyphs we can draw (CBDT images, or COLR layers over
    /// outlines; see Font.hasColor): an emoji font. Drawable without
    /// outlines.
    color: bool = false,
};

/// Every face found by `scan`. Strings live in the catalog's arena.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Read from the cache file (`scanCached`) rather than scanned.
    cached: bool = false,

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

/// Environment variables that place font directories on Windows.
pub const WindowsEnv = struct {
    windir: ?[]const u8 = null,
    local_app_data: ?[]const u8 = null,
};

/// Font directories on Windows, most personal first: the user's own
/// (`%LOCALAPPDATA%\Microsoft\Windows\Fonts`, where a font installed
/// for one user goes), then the system's (`%WINDIR%\Fonts`, else
/// `C:\Windows\Fonts`). Strings are allocated in `arena`.
// ponytail: fonts the registry names elsewhere
// (HKCU\Software\Microsoft\Windows NT\CurrentVersion\Fonts with a
// full path) aren't listed; read it if an installer is found doing so.
pub fn windowsDirs(arena: std.mem.Allocator, env: WindowsEnv) error{OutOfMemory}![]const []const u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    if (nonEmpty(env.local_app_data)) |d| try dirs.append(arena, try std.fmt.allocPrint(arena, "{s}\\Microsoft\\Windows\\Fonts", .{std.mem.trimEnd(u8, d, "\\/")}));
    const windir = nonEmpty(env.windir) orelse "C:\\Windows";
    try dirs.append(arena, try std.fmt.allocPrint(arena, "{s}\\Fonts", .{std.mem.trimEnd(u8, windir, "\\/")}));
    return dirs.toOwnedSlice(arena);
}

/// This system's font directories from its environment: `windowsDirs`
/// on Windows, else `linuxDirs` (the XDG layout).
pub fn systemDirs(arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}![]const []const u8 {
    if (builtin.os.tag == .windows) return windowsDirs(arena, .{ .windir = env.get("WINDIR"), .local_app_data = env.get("LOCALAPPDATA") });
    return linuxDirs(arena, .{ .home = env.get("HOME"), .xdg_data_home = env.get("XDG_DATA_HOME"), .xdg_data_dirs = env.get("XDG_DATA_DIRS") });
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
/// directories and files are skipped. `scanCached` keeps the catalog
/// between runs.
pub fn scan(gpa: std.mem.Allocator, io: std.Io, dirs: []const []const u8) error{OutOfMemory}!Catalog {
    return scanStamped(gpa, io, dirs, null);
}

/// The cache file's name in the app's cache directory (`scanCached`).
pub const cache_name = "fonts.cache";

/// Like `scan`, but through a cache of the catalog: `cache_name` in
/// `cache_dir`, the app's cache directory (`paths.Dirs.cache`; made if
/// missing). The cache holds the catalog and the modification time of
/// every directory scanned and every font file found (and its size), so
/// a font added, removed or changed is seen with a `stat` each, without
/// opening a font. A cache that is missing, damaged, stale or for other
/// `dirs` is a scan, written back for next time; a cache that can't be
/// read or written is only logged (`debug`). `cache_dir` null: `scan`.
/// The catalog says which it was (`cached`).
///
/// A stamp is only as fine as its filesystem's timestamps (FAT's 2 s,
/// ext3's 1 s, NTFS's clock tick): a font changed just after it was
/// stamped can keep its mtime. So a path whose mtime is within
/// `racy_ns` of the scan (or after it) isn't trusted: it is written as
/// `Stamp.racy`, and the next run scans again, as Git treats a "racily
/// clean" index entry. Fonts that old are the usual case, so a cache
/// written after a change is trusted on the run after next.
///
/// The cache is untrusted: it is checked whole (CRC-32, every length and
/// index) before any of it is used.
// ponytail: an mtime set back by hand (touch -d) on a same-size change,
// or a network mount whose clock is off ours by over `racy_ns`, is
// missed; add a content hash per file if that ever shows.
pub fn scanCached(gpa: std.mem.Allocator, io: std.Io, dirs: []const []const u8, cache_dir: ?[]const u8) error{OutOfMemory}!Catalog {
    const dir = cache_dir orelse return scan(gpa, io, dirs);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ trimSlash(dir), cache_name }) catch return scan(gpa, io, dirs);
    const start: std.Io.Timestamp = .now(io, .awake);
    if (try readCache(gpa, io, path, dirs)) |cat| {
        const us = start.durationTo(.now(io, .awake)).toNanoseconds();
        log.debug("{s}: {d} faces, checked in {d} us", .{ path, cat.entries.items.len, @divTrunc(us, std.time.ns_per_us) });
        return cat;
    }
    // Before any stat: a change after a path's stat is after this.
    const now: i64 = @truncate(std.Io.Clock.real.now(io).nanoseconds);
    var stamps: Stamps = .{ .racy_from = now -| racy_ns };
    defer stamps.deinit(gpa);
    var cat = try scanStamped(gpa, io, dirs, &stamps);
    errdefer cat.deinit();
    // A directory or font that couldn't be read may become readable with
    // no mtime to show it (chmod): that catalog is this run's only.
    if (stamps.partial) {
        log.debug("{s}: not cached: some fonts couldn't be read", .{path});
        return cat;
    }
    try writeCache(gpa, io, dir, path, dirs, &cat, &stamps);
    return cat;
}

/// What a catalog was made from: every directory and font file scanned,
/// with their modification times, so `fresh` can tell whether it is
/// still what a scan would find. Roots come first in `dirs`, in order.
const Stamps = struct {
    dirs: std.ArrayList(Stamp) = .empty,
    /// Font files; `Stamp.missing` for a font name that isn't a regular
    /// file (a dangling link), so its target appearing is a change.
    files: std.ArrayList(Stamp) = .empty,
    /// Something couldn't be read (a directory not opened, a font not
    /// opened): the catalog may lack what a later scan finds.
    partial: bool = false,
    /// Mtimes from this on (nanoseconds) are too close to the scan to
    /// trust: written as `Stamp.racy`.
    racy_from: i64 = std.math.maxInt(i64),

    /// The mtime to write for `s`: `Stamp.racy` if it can't be trusted.
    fn written(stamps: *const Stamps, s: Stamp) i64 {
        return if (s.mtime != Stamp.missing and s.mtime >= stamps.racy_from) Stamp.racy else s.mtime;
    }

    fn deinit(s: *Stamps, gpa: std.mem.Allocator) void {
        s.dirs.deinit(gpa);
        s.files.deinit(gpa);
    }
};

/// A path as it was: modification time in nanoseconds (`missing`: not
/// there) and size in bytes (files only).
const Stamp = struct {
    path: []const u8,
    mtime: i64,
    size: u64 = 0,

    const missing = std.math.minInt(i64);
    /// Stamped too close to the scan to trust: never as stamped.
    const racy = std.math.minInt(i64) + 1;

    fn of(st: std.Io.File.Stat) Stamp {
        return .{ .path = "", .mtime = @truncate(st.mtime.nanoseconds), .size = st.size };
    }
};

fn scanStamped(gpa: std.mem.Allocator, io: std.Io, dirs: []const []const u8, stamps: ?*Stamps) error{OutOfMemory}!Catalog {
    var cat: Catalog = .{ .arena = .init(gpa) };
    errdefer cat.deinit();
    const a = cat.arena.allocator();
    const start: std.Io.Timestamp = .now(io, .awake);
    // Roots first, missing ones too: one made later is a change.
    if (stamps) |s| for (dirs) |root| try s.dirs.append(gpa, .{ .path = root, .mtime = dirTime(io, root) });
    for (dirs) |root| {
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| {
            log.debug("skip {s}: {s}", .{ root, @errorName(err) });
            // Missing or not a directory is stamped (`dirTime`); any
            // other failure may pass with no mtime to show it.
            if (stamps) |s| switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => s.partial = true,
            };
            continue;
        };
        log.debug("scanning {s}", .{root});
        defer dir.close(io);
        var walker = try dir.walkSelectively(gpa);
        defer walker.deinit();
        while (true) {
            // An unreadable directory is left out; the walk goes on.
            const entry = (walker.next(io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    if (stamps) |s| s.partial = true;
                    continue;
                },
            }) orelse break;
            switch (entry.kind) {
                .directory => {
                    if (stamps) |s| {
                        const st = entry.dir.statFile(io, entry.basename, .{}) catch {
                            s.partial = true;
                            continue;
                        };
                        var stamp: Stamp = .of(st);
                        stamp.path = try joinPath(a, root, entry.path);
                        try s.dirs.append(gpa, stamp);
                    }
                    walker.enter(io, entry) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => if (stamps) |s| {
                            s.partial = true;
                        },
                    };
                },
                .file, .sym_link => {
                    if (!isFontFile(entry.basename)) continue;
                    const path = try joinPath(a, root, entry.path);
                    const opened = openRegular(io, entry.dir, entry.basename) catch |err| {
                        if (stamps) |s| switch (err) {
                            // Not a font file (yet): stamped as missing.
                            error.FileNotFound, error.NotDir, error.SymLinkLoop, error.NotAFile => try s.files.append(gpa, .{ .path = path, .mtime = Stamp.missing }),
                            else => s.partial = true,
                        };
                        continue;
                    };
                    defer opened.file.close(io);
                    if (stamps) |s| {
                        var stamp: Stamp = .of(opened.stat);
                        stamp.path = path;
                        try s.files.append(gpa, stamp);
                    }
                    try addFile(&cat, gpa, io, opened.file, path);
                },
                else => {},
            }
        }
    }
    const ns = start.durationTo(.now(io, .awake)).toNanoseconds();
    log.debug("found {d} faces in {d} dirs in {d} ms", .{ cat.entries.items.len, dirs.len, @divTrunc(ns, std.time.ns_per_ms) });
    return cat;
}

fn joinPath(a: std.mem.Allocator, root: []const u8, sub: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ trimSlash(root), sub });
}

/// A directory's modification time, `Stamp.missing` if it isn't one.
fn dirTime(io: std.Io, path: []const u8) i64 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return Stamp.missing;
    return if (st.kind == .directory) Stamp.of(st).mtime else Stamp.missing;
}

/// Whether every directory and file is as stamped. A `stat` each.
fn fresh(io: std.Io, stamps: *const Stamps) bool {
    for (stamps.dirs.items) |s| if (dirTime(io, s.path) != s.mtime) return false;
    for (stamps.files.items) |s| {
        // Not a regular file is as stamped only if stamped missing.
        const st = std.Io.Dir.cwd().statFile(io, s.path, .{}) catch
            if (s.mtime == Stamp.missing) continue else return false;
        if (st.kind != .file) {
            if (s.mtime == Stamp.missing) continue else return false;
        }
        const now: Stamp = .of(st);
        if (now.mtime != s.mtime or now.size != s.size) return false;
    }
    return true;
}

/// How close to a scan (or after it) an mtime is too close to trust:
/// FAT's 2 s granularity, the coarsest of the filesystems fonts live on.
const racy_ns = 2 * std.time.ns_per_s;

/// The cache file, version 6 (6: COLRv1 base glyphs count as color, 5:
/// color only with COLR v0 base glyphs,
/// 3 added racy stamps, 2 the color flag; an older file is a rescan),
/// little-endian:
///
///     "zuifont6"  magic and version
///     u32         CRC-32 of everything after it
///     u32 roots, u32 dirs; dirs × (str path, i64 mtime): roots first
///                 (an mtime `Stamp.racy` is never fresh)
///     u32 files; files × (str path, i64 mtime, u64 size)
///     u32 faces; faces × (u32 file, str family, str style, u32 face,
///                         u8 flags: 1 fixed pitch, 2 outlines, 4 color)
///
/// where `str` is a u16 length and that many bytes.
const cache_magic = "zuifont6";

/// Biggest cache file read: far past a system with every font there is
/// (~100 bytes a face).
const max_cache = 16 << 20;

/// The catalog from the cache at `path`, if it is there, whole, for
/// `dirs` and fresh; null otherwise (scan).
fn readCache(gpa: std.mem.Allocator, io: std.Io, path: []const u8, dirs: []const []const u8) error{OutOfMemory}!?Catalog {
    const opened = openRegular(io, std.Io.Dir.cwd(), path) catch |err| {
        log.debug("{s}: {s}", .{ path, @errorName(err) });
        return null;
    };
    defer opened.file.close(io);
    if (opened.stat.size > max_cache) {
        log.debug("{s}: not a cache file", .{path});
        return null;
    }
    var cat: Catalog = .{ .arena = .init(gpa), .cached = true };
    errdefer cat.deinit();
    const a = cat.arena.allocator();
    const buf = try a.alloc(u8, @intCast(opened.stat.size));
    // Cut short or grown since the stat: the CRC tells.
    const got = opened.file.readPositionalAll(io, buf, 0) catch |err| {
        log.debug("{s}: {s}", .{ path, @errorName(err) });
        cat.deinit();
        return null;
    };
    const bytes = buf[0..got];
    var stamps: Stamps = .{};
    defer stamps.deinit(gpa);
    if (!try parseCache(gpa, bytes, dirs, &cat, &stamps)) {
        log.debug("{s}: damaged or for other directories", .{path});
        cat.deinit();
        return null;
    }
    if (!fresh(io, &stamps)) {
        log.debug("{s}: fonts changed", .{path});
        cat.deinit();
        return null;
    }
    return cat;
}

/// Reads a cache file into `cat` (strings borrow `bytes`) and `stamps`.
/// False when it is malformed or for other directories than `dirs`.
fn parseCache(gpa: std.mem.Allocator, bytes: []const u8, dirs: []const []const u8, cat: *Catalog, stamps: *Stamps) error{OutOfMemory}!bool {
    if (bytes.len < cache_magic.len + 4 or !std.mem.eql(u8, bytes[0..cache_magic.len], cache_magic)) return false;
    const body = bytes[cache_magic.len + 4 ..];
    if (std.mem.readInt(u32, bytes[cache_magic.len..][0..4], .little) != std.hash.Crc32.hash(body)) return false;
    var r: CacheReader = .{ .bytes = body };
    const roots = r.int(u32) orelse return false;
    const dir_count = r.int(u32) orelse return false;
    if (roots != dirs.len or roots > dir_count) return false;
    for (0..dir_count) |i| {
        const s: Stamp = .{ .path = r.str() orelse return false, .mtime = r.int(i64) orelse return false };
        if (i < roots and !std.mem.eql(u8, s.path, dirs[i])) return false;
        try stamps.dirs.append(gpa, s);
    }
    const file_count = r.int(u32) orelse return false;
    for (0..file_count) |_| try stamps.files.append(gpa, .{
        .path = r.str() orelse return false,
        .mtime = r.int(i64) orelse return false,
        .size = r.int(u64) orelse return false,
    });
    const face_count = r.int(u32) orelse return false;
    const a = cat.arena.allocator();
    for (0..face_count) |_| {
        const file = r.int(u32) orelse return false;
        if (file >= stamps.files.items.len) return false;
        const family = r.str() orelse return false;
        const style = r.str() orelse return false;
        const face = r.int(u32) orelse return false;
        const flags = r.int(u8) orelse return false;
        if (face >= Font.max_faces or flags > 7) return false;
        try cat.entries.append(a, .{
            .family = family,
            .style = style,
            .path = stamps.files.items[file].path,
            .face = face,
            .fixed_pitch = flags & 1 != 0,
            .outlines = flags & 2 != 0,
            .color = flags & 4 != 0,
        });
    }
    return r.pos == body.len;
}

/// Bounds-checked reads from a cache file; null past its end.
const CacheReader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn int(r: *CacheReader, comptime T: type) ?T {
        const n = @sizeOf(T);
        if (r.bytes.len - r.pos < n) return null;
        defer r.pos += n;
        return std.mem.readInt(T, r.bytes[r.pos..][0..n], .little);
    }

    fn str(r: *CacheReader) ?[]const u8 {
        const n = r.int(u16) orelse return null;
        if (r.bytes.len - r.pos < n) return null;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }
};

/// Writes the catalog and its stamps to `path`, in `dir` (made if
/// missing). Replaced whole (a new file renamed over it), so a reader
/// never sees half a cache. Failures are logged, not returned.
fn writeCache(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, path: []const u8, dirs: []const []const u8, cat: *const Catalog, stamps: *const Stamps) error{OutOfMemory}!void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    encodeCache(&out.writer, dirs.len, cat, stamps) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.TooLong => {
            log.debug("{s}: not cached: a path or name over 64 KiB", .{path});
            return;
        },
    };
    const bytes = out.written();
    std.mem.writeInt(u32, bytes[cache_magic.len..][0..4], std.hash.Crc32.hash(bytes[cache_magic.len + 4 ..]), .little);
    paths.create(io, dir) catch |err| {
        log.debug("{s}: {s}", .{ dir, @errorName(err) });
        return;
    };
    var file = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true }) catch |err| {
        log.debug("{s}: {s}", .{ path, @errorName(err) });
        return;
    };
    defer file.deinit(io);
    file.file.writePositionalAll(io, bytes, 0) catch |err| {
        log.debug("{s}: {s}", .{ path, @errorName(err) });
        return;
    };
    file.replace(io) catch |err| {
        log.debug("{s}: {s}", .{ path, @errorName(err) });
        return;
    };
    log.debug("{s}: {d} faces written", .{ path, cat.entries.items.len });
}

fn encodeCache(w: *std.Io.Writer, roots: usize, cat: *const Catalog, stamps: *const Stamps) error{ WriteFailed, TooLong }!void {
    try w.writeAll(cache_magic ++ "\x00\x00\x00\x00"); // CRC filled in after
    try w.writeInt(u32, @intCast(roots), .little);
    try w.writeInt(u32, @intCast(stamps.dirs.items.len), .little);
    for (stamps.dirs.items) |s| {
        try writeStr(w, s.path);
        try w.writeInt(i64, stamps.written(s), .little);
    }
    try w.writeInt(u32, @intCast(stamps.files.items.len), .little);
    for (stamps.files.items) |s| {
        try writeStr(w, s.path);
        try w.writeInt(i64, stamps.written(s), .little);
        try w.writeInt(u64, s.size, .little);
    }
    try w.writeInt(u32, @intCast(cat.entries.items.len), .little);
    // Faces come in the order of their files, each file's path shared.
    var file: usize = 0;
    for (cat.entries.items) |e| {
        while (stamps.files.items[file].path.ptr != e.path.ptr) file += 1;
        try w.writeInt(u32, @intCast(file), .little);
        try writeStr(w, e.family);
        try writeStr(w, e.style);
        try w.writeInt(u32, e.face, .little);
        try w.writeInt(u8, @as(u8, @intFromBool(e.fixed_pitch)) | @as(u8, @intFromBool(e.outlines)) << 1 | @as(u8, @intFromBool(e.color)) << 2, .little);
    }
}

fn writeStr(w: *std.Io.Writer, s: []const u8) error{ WriteFailed, TooLong }!void {
    try w.writeInt(u16, std.math.cast(u16, s.len) orelse return error.TooLong, .little);
    try w.writeAll(s);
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
/// `path` is the file's, in the catalog's arena; its entries share it.
fn addFile(cat: *Catalog, gpa: std.mem.Allocator, io: std.Io, file: std.Io.File, path: []const u8) error{OutOfMemory}!void {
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
    for (offsets, 0..) |off, i| {
        var info = (try describeFace(gpa, io, file, off)) orelse continue;
        defer info.deinit(gpa);
        const a = cat.arena.allocator();
        var buf: [256]u8 = undefined;
        const family = names.family(info.name, &buf) orelse continue;
        const fam = try a.dupe(u8, family);
        const style = try a.dupe(u8, names.style(info.name, &buf) orelse "Regular");
        try cat.entries.append(a, .{
            .family = fam,
            .style = style,
            .path = path,
            .face = @intCast(i),
            .fixed_pitch = info.fixed_pitch,
            .outlines = info.outlines,
            .color = info.color,
        });
    }
}

const FaceInfo = struct {
    name: []u8,
    fixed_pitch: bool,
    outlines: bool,
    color: bool,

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
    var cbdt = false;
    var cblc = false;
    var colr: ?[2]u32 = null;
    for (0..n) |i| {
        const rec = dir[16 * i ..][0..16];
        const where: [2]u32 = .{ std.mem.readInt(u32, rec[8..12], .big), std.mem.readInt(u32, rec[12..16], .big) };
        if (std.mem.eql(u8, rec[0..4], "name")) name = where;
        if (std.mem.eql(u8, rec[0..4], "post")) post = where;
        if (std.mem.eql(u8, rec[0..4], "glyf")) glyf = true;
        if (std.mem.eql(u8, rec[0..4], "loca")) loca = true;
        if (std.mem.eql(u8, rec[0..4], "CFF ") or std.mem.eql(u8, rec[0..4], "CFF2")) cff = true;
        if (std.mem.eql(u8, rec[0..4], "CBDT")) cbdt = true;
        if (std.mem.eql(u8, rec[0..4], "CBLC")) cblc = true;
        if (std.mem.eql(u8, rec[0..4], "COLR")) colr = where;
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
    const outlines = (glyf and loca) or cff;
    // COLR layers are outlines: without them it draws nothing. A table
    // with no base glyphs, v0's or v1's BaseGlyphList, is no color font,
    // so it can't hide an emoji font that is.
    var bases = false;
    if (colr) |c| {
        var cb: [18]u8 = undefined;
        const got_head = if (c[1] >= 4) file.readPositionalAll(io, &cb, c[0]) catch 0 else 0;
        if (got_head >= 4) bases = std.mem.readInt(u16, cb[2..4], .big) != 0;
        // Version 1: BaseGlyphList's count, where its offset says.
        if (!bases and got_head == 18 and c[1] >= 34 and std.mem.readInt(u16, cb[0..2], .big) >= 1) {
            const list = std.mem.readInt(u32, cb[14..18], .big);
            var count: [4]u8 = undefined;
            if (list != 0 and @as(u64, list) + 4 <= c[1] and (file.readPositionalAll(io, &count, @as(u64, c[0]) + list) catch 0) == 4)
                bases = std.mem.readInt(u32, &count, .big) != 0;
        }
    }
    return .{ .name = name_data[0..got], .fixed_pitch = fixed_pitch, .outlines = outlines, .color = (cbdt and cblc) or (bases and outlines) };
}

/// Appends the sources named by `setting` to `out`, in order, then
/// `last` unless already there. Unknown family names and fonts we cannot
/// draw are skipped. `emoji` names the system's color emoji font, as in
/// CSS (`findEmoji`): put it after the text fonts ("Inter, emoji") so
/// emoji the text fonts lack come in color. `catalog` null means
/// discovery is off. Paths borrow from `setting` or the catalog.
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
            ((if (std.ascii.eqlIgnoreCase(entry, "emoji")) findEmoji(c) else findFamily(c, entry)) orelse continue)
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

/// Fonts loaded from sources, in order. Owns the file mappings they
/// borrow.
pub const Loaded = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    fonts: std.ArrayList(Font) = .empty,
    /// Each font file, mapped into memory (`load`).
    files: std.ArrayList(std.Io.File.MemoryMap) = .empty,

    /// Frees the loaded fonts and unmaps their files.
    pub fn deinit(l: *Loaded) void {
        for (l.files.items) |*f| f.destroy(l.io);
        l.files.deinit(l.gpa);
        l.fonts.deinit(l.gpa);
    }
};

/// Biggest font file `load` maps.
const max_font_file = 64 << 20;

/// Loads each source. Files that are missing, malformed or have no
/// outlines or color glyphs we can draw are skipped with a warning, so a bad entry in a
/// setting falls through to the next. A path starting with `~/` is under
/// `home`.
///
/// Files are mapped into memory, not read: the system reads a page of a
/// font when a glyph first needs it, so a big fallback font (a CJK
/// collection of 20 MB) costs only the pages of its tables in use.
// ponytail: a font file cut short by another program while mapped is a
// SIGBUS, as with FreeType's mapped fonts; read it whole (or check the
// size on each glyph miss) if that ever happens outside a package
// upgrade, which replaces files rather than rewriting them.
pub fn load(gpa: std.mem.Allocator, io: std.Io, sources: []const Source, home: ?[]const u8) error{OutOfMemory}!Loaded {
    const bundled = @import("bundled.zig");
    var l: Loaded = .{ .gpa = gpa, .io = io };
    errdefer l.deinit();
    try l.fonts.ensureTotalCapacityPrecise(gpa, sources.len);
    try l.files.ensureTotalCapacityPrecise(gpa, sources.len);
    for (sources) |src| switch (src) {
        .bundled_mono, .bundled_sans => {
            log.debug("font {d}: {t}", .{ l.fonts.items.len, src });
            l.fonts.appendAssumeCapacity(Font.parse(if (src == .bundled_mono) bundled.mono else bundled.sans) catch unreachable);
        },
        .file => |f| {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = if (std.mem.startsWith(u8, f.path, "~/") and home != null)
                std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ trimSlash(home.?), f.path[2..] }) catch continue
            else
                f.path;
            var map = mapFile(io, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    log.warn("{s}: {s}", .{ path, @errorName(err) });
                    continue;
                },
            };
            const font = Font.parseFace(map.memory, f.face) catch |err| {
                log.warn("{s}: {s}", .{ path, @errorName(err) });
                map.destroy(io);
                continue;
            };
            if (!font.hasOutlines() and !font.hasColor()) {
                log.warn("{s}: no drawable outlines", .{path});
                map.destroy(io);
                continue;
            }
            var name_buf: [128]u8 = undefined;
            log.debug("font {d}: {s} face {d} ({s})", .{ l.fonts.items.len, path, f.face, if (font.tables.name) |n| names.family(n, &name_buf) orelse "?" else "?" });
            l.files.appendAssumeCapacity(map);
            l.fonts.appendAssumeCapacity(font);
        },
    };
    return l;
}

const MapError = OpenRegularError || std.Io.File.MemoryMap.CreateError || error{ Empty, TooBig };

/// `path` mapped read-only, if it is a regular file (`openRegular`).
/// The file is closed; the mapping stays.
fn mapFile(io: std.Io, path: []const u8) MapError!std.Io.File.MemoryMap {
    const opened = try openRegular(io, std.Io.Dir.cwd(), path);
    defer opened.file.close(io);
    const size = opened.stat.size;
    if (size == 0) return error.Empty;
    if (size > max_font_file) return error.TooBig;
    return opened.file.createMemoryMap(io, .{ .len = @intCast(size), .protection = .{ .read = true }, .populate = false });
}

const OpenRegularError = std.Io.File.OpenError || std.Io.File.StatError || error{NotAFile};

/// A file opened for reading and its `stat`, taken on the handle.
const Opened = struct { file: std.Io.File, stat: std.Io.File.Stat };

/// `sub_path` in `dir` opened for reading if it is a regular file (a
/// link to one too); `NotAFile` otherwise. On Linux it is opened without
/// blocking and its type checked on the handle, so a FIFO put in its
/// place never waits for a writer.
fn openRegular(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) OpenRegularError!Opened {
    const file: std.Io.File = if (builtin.os.tag == .linux) try openNonblocking(dir, sub_path) else file: {
        // ponytail: elsewhere the type is checked by path first, so a
        // FIFO swapped in between the stat and the open still waits;
        // a nonblocking open per system (O_NONBLOCK on macOS) fixes it.
        if ((try dir.statFile(io, sub_path, .{})).kind != .file) return error.NotAFile;
        break :file try dir.openFile(io, sub_path, .{});
    };
    errdefer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.NotAFile;
    if (builtin.os.tag == .linux) {
        // A regular file: blocking reads from here, as the rest expect.
        const linux = std.os.linux;
        const flags = linux.fcntl(file.handle, linux.F.GETFL, 0);
        const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
        if (linux.errno(flags) != .SUCCESS or linux.errno(linux.fcntl(file.handle, linux.F.SETFL, flags & ~nonblock)) != .SUCCESS)
            return error.Unexpected;
    }
    return .{ .file = file, .stat = st };
}

/// `openat` with O_NONBLOCK: opening a FIFO returns at once.
fn openNonblocking(dir: std.Io.Dir, sub_path: []const u8) std.Io.File.OpenError!std.Io.File {
    const linux = std.os.linux;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}", .{sub_path}, 0) catch return error.NameTooLong;
    while (true) {
        const rc = linux.openat(dir.handle, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
        return switch (linux.errno(rc)) {
            .SUCCESS => .{ .handle = @intCast(rc), .flags = .{ .nonblocking = false } },
            .INTR => continue,
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .LOOP => error.SymLinkLoop,
            .NAMETOOLONG => error.NameTooLong,
            .ISDIR => error.IsDir,
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOMEM => error.SystemResources,
            .NXIO, .NODEV => error.NoDevice,
            else => error.Unexpected,
        };
    }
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
        if (!(e.outlines or e.color) or !std.ascii.eqlIgnoreCase(e.family, family)) continue;
        if (best == null) best = e;
        for ([_][]const u8{ "Regular", "Book", "Normal", "Roman" }) |s| {
            if (std.ascii.eqlIgnoreCase(e.style, s)) return .{ .file = .{ .path = e.path, .face = e.face } };
        }
    }
    const e = best orelse return null;
    return .{ .file = .{ .path = e.path, .face = e.face } };
}

/// The color font for emoji: the first color face whose family says
/// "emoji" (Noto Color Emoji, Twemoji), else the first color face.
// ponytail: catalog order, not a ranking; a setting naming the family
// ("Noto Color Emoji") picks one when several are installed.
fn findEmoji(c: *const Catalog) ?Source {
    var first: ?Entry = null;
    for (c.entries.items) |e| {
        if (!e.color) continue;
        if (std.ascii.findIgnoreCase(e.family, "emoji") != null) return .{ .file = .{ .path = e.path, .face = e.face } };
        if (first == null) first = e;
    }
    const e = first orelse return null;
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

test "#73: Windows font directories: the user's, then the system's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const both = try windowsDirs(a, .{ .windir = "D:\\Win\\", .local_app_data = "C:\\Users\\u\\AppData\\Local" });
    try testing.expectEqual(2, both.len);
    try testing.expectEqualStrings("C:\\Users\\u\\AppData\\Local\\Microsoft\\Windows\\Fonts", both[0]);
    try testing.expectEqualStrings("D:\\Win\\Fonts", both[1]);
    const none = try windowsDirs(a, .{ .local_app_data = "" });
    try testing.expectEqual(1, none.len);
    try testing.expectEqualStrings("C:\\Windows\\Fonts", none[0]);
}

test "#73: on Windows the system's fonts are found and read" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env = try std.testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const dirs = try systemDirs(arena.allocator(), &env);
    var cat = try scan(testing.allocator, testing.io, dirs);
    defer cat.deinit();
    var arial = false;
    for (cat.entries.items) |e| arial = arial or std.ascii.eqlIgnoreCase(e.family, "Arial");
    try testing.expect(arial); // every Windows has it
}

/// A temp dir with fonts: a/Test.ttf (Test Sans), a/b/Pair.TTC (Mono
/// Pair ×2 faces, monospaced), a/notes.txt and a/broken.ttf, all
/// `longAgo(0)`: old enough for a cache to trust.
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
    try age(tmp, "a", longAgo(0));
}

fn tmpPath(tmp: *testing.TmpDir, sub: []const u8, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, sub });
}

/// A time long past, in whole seconds (every filesystem keeps it as is),
/// plus `s` seconds: fonts that old are trusted by a cache written now.
fn longAgo(s: i64) std.Io.Timestamp {
    return .fromNanoseconds(@as(i96, 1_600_000_000 + s) * std.time.ns_per_s);
}

/// Sets the modification time of `sub`, a file or a directory, in `dir`.
fn setMtime(dir: std.Io.Dir, sub: []const u8, t: std.Io.Timestamp) !void {
    const io = testing.io;
    if (builtin.os.tag != .windows) return dir.setTimestamps(io, sub, .{ .modify_timestamp = .{ .new = t } });
    // std can't on Windows (Zig 0.17: `Dir.setTimestamps` is a TODO, and
    // a directory it opens lacks FILE_WRITE_ATTRIBUTES): opened here.
    const w = std.os.windows;
    var path = try std.Io.Threaded.sliceToPrefixedFileW(dir.handle, sub, .{});
    var handle: w.HANDLE = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    const status = w.ntdll.NtOpenFile(
        &handle,
        .{ .SPECIFIC = .{ .FILE = .{ .WRITE_ATTRIBUTES = true } }, .STANDARD = .{ .SYNCHRONIZE = true } },
        &.{ .RootDirectory = dir.handle, .ObjectName = @constCast(&w.UNICODE_STRING.init(path.span())) },
        &iosb,
        .{ .READ = true, .WRITE = true, .DELETE = true },
        .{ .IO = .SYNCHRONOUS_NONALERT, .OPEN_FOR_BACKUP_INTENT = true },
    );
    if (status != .SUCCESS) return error.Unexpected;
    defer w.CloseHandle(handle);
    const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = t } });
}

/// Sets the modification time of `root` in `tmp` and of every file and
/// directory under it (links and FIFOs left alone) to `t`.
fn age(tmp: *testing.TmpDir, root: []const u8, t: std.Io.Timestamp) !void {
    const io = testing.io;
    var dir = try tmp.dir.openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .file, .directory => try setMtime(dir, entry.path, t),
        else => {},
    };
    try setMtime(tmp.dir, root, t);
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
    testing.log_level = .err; // its warnings are expected (#606)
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

/// Test helper: writes a font of color images only, family `family`, to
/// `name` in `tmp`.
fn writeColorFont(tmp: *testing.TmpDir, name: []const u8, family: []const u8) !void {
    const png = [_]u8{ 0x89, 'P', 'N', 'G' };
    const b = try test_font.bitmapTables(testing.allocator, 20, 3, &.{.{ .width = 20, .height = 18, .bearing_y = 16, .advance = 22, .png = &png }}, .offsets32, false);
    defer testing.allocator.free(b.cblc);
    defer testing.allocator.free(b.cbdt);
    var t: test_font.TestFont = .{ .family = family, .no_outlines = true, .extra = &.{ .{ .tag = "CBLC", .data = b.cblc }, .{ .tag = "CBDT", .data = b.cbdt } } };
    defer t.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = try t.build(true) });
}

test "a font of color images only is drawable: found by name or as `emoji`, cached, loaded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "fonts");
    try writeColorFont(&tmp, "fonts/Emoji.ttf", "Test Color Emoji");
    var t: test_font.TestFont = .{};
    defer t.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fonts/Test.ttf", .data = try t.build(false) });
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "fonts", &buf)};
    var cat = try scan(testing.allocator, testing.io, dirs);
    defer cat.deinit();
    const emoji = for (cat.entries.items) |e| {
        if (std.mem.eql(u8, e.family, "Test Color Emoji")) break e;
    } else return error.TestUnexpectedResult;
    try testing.expect(emoji.color and !emoji.outlines);

    var out: std.ArrayList(Source) = .empty;
    defer out.deinit(testing.allocator);
    try resolve(testing.allocator, &cat, "Test Color Emoji, sans, emoji", .bundled_mono, &out);
    try testing.expectEqual(4, out.items.len);
    try testing.expectEqualStrings(emoji.path, out.items[0].file.path);
    try testing.expectEqual(Source.bundled_sans, out.items[1]);
    try testing.expectEqualStrings(emoji.path, out.items[2].file.path);
    try testing.expect(wantsCatalog("sans, emoji"));

    var loaded = try load(testing.allocator, testing.io, out.items[0..1], null);
    defer loaded.deinit();
    try testing.expectEqual(1, loaded.fonts.items.len);
    try testing.expect(loaded.fonts.items[0].hasColor());

    // The color flag goes through the cache (the fonts aged past `racy_ns`,
    // so a cache written now trusts them).
    try age(&tmp, "fonts", longAgo(0));
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
}

test "a COLR table without base glyphs is no color font; one with v0's or v1's is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Version 1 header, no base glyphs of either version.
    var empty: [34]u8 = @splat(0);
    empty[1] = 1;
    // A v0 table relabelled version 1: its base glyphs still drawn.
    const v0 = try test_font.colrTable(testing.allocator, &.{.{ .glyph = 3, .layers = &.{.{ .glyph = 4, .palette = 0 }} }});
    defer testing.allocator.free(v0);
    v0[1] = 1;
    // Version 1's paint graphs alone.
    const v1 = try test_font.colrV1Table(testing.allocator, &.{.{ .glyph = 3, .paint = .{ .colr_glyph = 4 } }}, &.{});
    defer testing.allocator.free(v1);
    for ([_]struct { []const u8, []const u8, []const u8 }{ .{ "E.ttf", "Empty Emoji", &empty }, .{ "V0.ttf", "V0 Emoji", v0 }, .{ "V1.ttf", "V1 Emoji", v1 } }) |f| {
        var t: test_font.TestFont = .{ .family = f[1], .extra = &.{.{ .tag = "COLR", .data = f[2] }} };
        defer t.deinit();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = f[0], .data = try t.build(false) });
    }
    var buf: [256]u8 = undefined;
    var cat = try scan(testing.allocator, testing.io, &.{try tmpPath(&tmp, "", &buf)});
    defer cat.deinit();
    try testing.expectEqual(3, cat.entries.items.len);
    for (cat.entries.items) |e| try testing.expectEqual(!std.mem.eql(u8, e.family, "Empty Emoji"), e.color);
}

test "a COLR table claiming 4 GiB and a BaseGlyphList past it is read as nothing, never a wrap" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const v1 = try test_font.colrV1Table(testing.allocator, &.{.{ .glyph = 3, .paint = .{ .colr_glyph = 4 } }}, &.{});
    defer testing.allocator.free(v1);
    std.mem.writeInt(u32, v1[14..18], 0xffff_ff00, .big);
    var t: test_font.TestFont = .{ .family = "Huge", .extra = &.{.{ .tag = "COLR", .data = v1 }} };
    defer t.deinit();
    const bytes = try testing.allocator.dupe(u8, try t.build(false));
    defer testing.allocator.free(bytes);
    // The table's directory length: all of a u32.
    const n = std.mem.readInt(u16, bytes[4..6], .big);
    for (0..n) |i| {
        const rec = bytes[12 + 16 * i ..][0..16];
        if (std.mem.eql(u8, rec[0..4], "COLR")) std.mem.writeInt(u32, rec[12..16], 0xffff_ffff, .big);
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "Huge.ttf", .data = bytes });
    var buf: [256]u8 = undefined;
    var cat = try scan(testing.allocator, testing.io, &.{try tmpPath(&tmp, "", &buf)});
    defer cat.deinit();
    try testing.expectEqual(1, cat.entries.items.len);
    try testing.expect(!cat.entries.items[0].color);
}

test "`emoji` is the catalog's color font named for emoji, else its first color font, else nothing" {
    var cat: Catalog = .{ .arena = .init(testing.allocator) };
    defer cat.deinit();
    const a = cat.arena.allocator();
    var out: std.ArrayList(Source) = .empty;
    defer out.deinit(testing.allocator);
    try cat.entries.append(a, .{ .family = "Sans", .style = "Regular", .path = "/f/Sans.ttf", .face = 0, .fixed_pitch = false, .outlines = true });
    try resolve(testing.allocator, &cat, "emoji", .bundled_sans, &out);
    try testing.expectEqual(1, out.items.len); // none: just the fallback
    try cat.entries.append(a, .{ .family = "Color Icons", .style = "Regular", .path = "/f/Icons.ttf", .face = 0, .fixed_pitch = false, .outlines = true, .color = true });
    out.clearRetainingCapacity();
    try resolve(testing.allocator, &cat, "emoji", .bundled_sans, &out);
    try testing.expectEqualStrings("/f/Icons.ttf", out.items[0].file.path);
    try cat.entries.append(a, .{ .family = "Noto Color Emoji", .style = "Regular", .path = "/f/Noto.ttf", .face = 0, .fixed_pitch = false, .outlines = false, .color = true });
    out.clearRetainingCapacity();
    try resolve(testing.allocator, &cat, "EMOJI", .bundled_sans, &out);
    try testing.expectEqualStrings("/f/Noto.ttf", out.items[0].file.path);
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

/// The fixture's catalog, sorted, as one string per entry, to compare
/// a cached catalog with a scanned one.
fn describe(cat: *const Catalog, out: *std.ArrayList(u8)) !void {
    const lines = try testing.allocator.alloc([]u8, cat.entries.items.len);
    var made: usize = 0; // only those are freed
    defer {
        for (lines[0..made]) |l| testing.allocator.free(l);
        testing.allocator.free(lines);
    }
    for (cat.entries.items, lines) |e, *l| {
        l.* = try std.fmt.allocPrint(testing.allocator, "{s}|{s}|{s}|{d}|{}|{}|{}\n", .{ e.family, e.style, e.path, e.face, e.fixed_pitch, e.outlines, e.color });
        made += 1;
    }
    std.mem.sort([]u8, lines, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (lines) |l| try out.appendSlice(testing.allocator, l);
}

fn expectSameCatalog(a: *const Catalog, b: *const Catalog) !void {
    var x: std.ArrayList(u8) = .empty;
    defer x.deinit(testing.allocator);
    var y: std.ArrayList(u8) = .empty;
    defer y.deinit(testing.allocator);
    try describe(a, &x);
    try describe(b, &y);
    try testing.expectEqualStrings(x.items, y.items);
}

/// Scans through the cache and checks the catalog is what a plain scan
/// finds, read from the cache or not as `cached` says.
fn expectCachedScan(dirs: []const []const u8, cache_dir: []const u8, cached: bool) !void {
    var plain = try scan(testing.allocator, testing.io, dirs);
    defer plain.deinit();
    var cat = try scanCached(testing.allocator, testing.io, dirs, cache_dir);
    defer cat.deinit();
    try testing.expectEqual(cached, cat.cached);
    try expectSameCatalog(&plain, &cat);
}

test "a cached scan writes the catalog, and the next one reads it back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{ try tmpPath(&tmp, "a", &buf), "/nonexistent/fonts" };
    const cache_dir = try tmpPath(&tmp, "cache/org.example.App", &cbuf);
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
    try expectCachedScan(dirs, cache_dir, true);
    // Another list of directories is another catalog.
    try expectCachedScan(dirs[0..1], cache_dir, false);
    try expectCachedScan(dirs[0..1], cache_dir, true);
}

test "a font added, removed or changed, or a missing directory made, is a rescan" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    const io = testing.io;
    var buf: [256]u8 = undefined;
    var buf2: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{ try tmpPath(&tmp, "a", &buf), try tmpPath(&tmp, "later", &buf2) };
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);

    var t: test_font.TestFont = .{ .family = "Added Sans" };
    defer t.deinit();
    const added = try t.build(false);
    // Each change is given an old time of its own, a second on, so it is
    // seen by its stamps (not as too new to trust), and then trusted.
    // Added in a subdirectory: only its own mtime changes.
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/Added.ttf", .data = added });
    try setMtime(tmp.dir, "a/b/Added.ttf", longAgo(1));
    try setMtime(tmp.dir, "a/b", longAgo(1));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
    // Removed.
    try tmp.dir.deleteFile(io, "a/Test.ttf");
    try setMtime(tmp.dir, "a", longAgo(2));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
    // Changed in place: the directory's mtime stays, the file's doesn't.
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/Pair.TTC", .data = added });
    try setMtime(tmp.dir, "a/b/Pair.TTC", longAgo(3));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
    // A directory that was missing now made, with a font in it.
    try tmp.dir.createDirPath(io, "later");
    try tmp.dir.writeFile(io, .{ .sub_path = "later/Late.ttf", .data = added });
    try age(&tmp, "later", longAgo(4));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
}

test "a font changed within a timestamp's granularity of the scan is a rescan, an old one trusted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    const io = testing.io;
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "a", &buf)};
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    // Fonts long older than the cache: trusted.
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
    // A font stamped as the scan runs, then changed within its
    // timestamp's granularity (FAT's 2 s, NTFS's clock tick): the same
    // mtime and size, other contents. Its stamp can't tell.
    var t1: test_font.TestFont = .{};
    defer t1.deinit();
    var t2: test_font.TestFont = .{ .family = "Best Sans" };
    defer t2.deinit();
    const before = try t1.build(false);
    const after = try t2.build(false);
    try testing.expectEqual(before.len, after.len);
    const now = std.Io.Clock.real.now(io);
    try setMtime(tmp.dir, "a/Test.ttf", now);
    try expectCachedScan(dirs, cache_dir, false);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/Test.ttf", .data = after });
    try setMtime(tmp.dir, "a/Test.ttf", now);
    try expectCachedScan(dirs, cache_dir, false);
    // Old again: trusted again.
    try age(&tmp, "a", longAgo(1));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
}

test "a damaged cache, cut short or with any byte changed, is a rescan" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    const io = testing.io;
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "a", &buf)};
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    try expectCachedScan(dirs, cache_dir, false);
    var pbuf: [300]u8 = undefined;
    const cache_path = try std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ cache_dir, cache_name });
    const good = try std.Io.Dir.cwd().readFileAlloc(io, cache_path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(good);
    try testing.expect(good.len > 0);
    for (0..good.len) |n| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cache_path, .data = good[0..n] });
        try expectCachedScan(dirs, cache_dir, false);
    }
    const bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    for (0..good.len) |i| {
        @memcpy(bad, good);
        bad[i] ^= 0x41;
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cache_path, .data = bad });
        try expectCachedScan(dirs, cache_dir, false);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cache_path, .data = good });
    try expectCachedScan(dirs, cache_dir, true);
}

test "a cache that can't be read or written is a plain scan" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    const io = testing.io;
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "a", &buf)};
    // Under a file: the directory can't be made.
    try expectCachedScan(dirs, try tmpPath(&tmp, "a/notes.txt/cache", &cbuf), false);
    // The cache file a directory.
    try tmp.dir.createDirPath(io, "c1/" ++ cache_name);
    try expectCachedScan(dirs, try tmpPath(&tmp, "c1", &cbuf), false);
    try expectCachedScan(dirs, try tmpPath(&tmp, "c1", &cbuf), false);
    // The cache file a FIFO no one writes to: never waited on.
    if (@import("builtin").os.tag == .linux) {
        try tmp.dir.createDirPath(io, "c2");
        var fbuf: [300]u8 = undefined;
        const fifo = try std.fmt.bufPrintSentinel(&fbuf, "{s}/" ++ cache_name, .{try tmpPath(&tmp, "c2", &cbuf)}, 0);
        const linux = std.os.linux;
        try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo, linux.S.IFIFO | 0o600, 0)));
        try expectCachedScan(dirs, try tmpPath(&tmp, "c2", &cbuf), false);
    }
}

test "out of memory anywhere in a cached scan is an error, never a leak" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "a", &buf)};
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    const Check = struct {
        fn run(gpa: std.mem.Allocator, d: []const []const u8, c: []const u8, t: *testing.TmpDir, rescan: bool) !void {
            if (rescan) t.dir.deleteTree(testing.io, "cache") catch {};
            var cat = try scanCached(gpa, testing.io, d, c);
            cat.deinit();
        }
    };
    // Reading the cache, then (with it gone each time) scanning and
    // writing it.
    try expectCachedScan(dirs, cache_dir, false);
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{ dirs, cache_dir, &tmp, false });
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{ dirs, cache_dir, &tmp, true });
}

test "load skips an empty file, a directory and a FIFO without waiting" {
    testing.log_level = .err; // its warnings are expected (#606)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.ttf", .data = "" });
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    var b3: [256]u8 = undefined;
    var b4: [256]u8 = undefined;
    var sources: std.ArrayList(Source) = .empty;
    defer sources.deinit(testing.allocator);
    try sources.appendSlice(testing.allocator, &.{
        .{ .file = .{ .path = try tmpPath(&tmp, "empty.ttf", &b1) } },
        .{ .file = .{ .path = try tmpPath(&tmp, "a", &b2) } },
        .{ .file = .{ .path = try tmpPath(&tmp, "a/Test.ttf", &b3) } },
    });
    if (@import("builtin").os.tag == .linux) {
        const fifo = try std.fmt.bufPrintSentinel(&b4, ".zig-cache/tmp/{s}/fifo.ttf", .{tmp.sub_path}, 0);
        const linux = std.os.linux;
        try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo, linux.S.IFIFO | 0o600, 0)));
        try sources.append(testing.allocator, .{ .file = .{ .path = fifo } });
    }
    var loaded = try load(testing.allocator, io, sources.items, null);
    defer loaded.deinit();
    try testing.expectEqual(1, loaded.fonts.items.len);
    var nb: [64]u8 = undefined;
    try testing.expectEqualStrings("Test Sans", names.family(loaded.fonts.items[0].tables.name.?, &nb).?);
}

test "out of memory while loading is an error, never a leak" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const sources: []const Source = &.{
        .{ .file = .{ .path = try tmpPath(&tmp, "a/Test.ttf", &b1) } },
        .{ .file = .{ .path = try tmpPath(&tmp, "a/b/Pair.TTC", &b2), .face = 1 } },
        .bundled_mono,
    };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, s: []const Source) !void {
            var l = try load(gpa, testing.io, s, null);
            l.deinit();
        }
    }.run, .{sources});
}

test "a directory that couldn't be opened leaves no cache to reuse" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest; // chmod
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    const io = testing.io;
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    var lbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "a", &buf)};
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    const locked = try std.fmt.bufPrintSentinel(&lbuf, ".zig-cache/tmp/{s}/a/b", .{tmp.sub_path}, 0);
    const linux = std.os.linux;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.chmod(locked, 0)));
    defer _ = linux.chmod(locked, 0o755);
    // Root reads it anyway: nothing to check.
    if (tmp.dir.openDir(io, "a/b", .{ .iterate = true })) |d| {
        d.close(io);
        return error.SkipZigTest;
    } else |_| {}
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, false); // not kept: a partial catalog
    // Readable again (the directory's mtime unchanged): its fonts seen.
    try testing.expectEqual(.SUCCESS, linux.errno(linux.chmod(locked, 0o755)));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
}

test "a font link whose target appears later is a rescan" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    const io = testing.io;
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "a", &buf)};
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    // The link's target is outside the scanned directories.
    tmp.dir.symLink(io, "../elsewhere/Later.ttf", "a/Later.ttf", .{}) catch return error.SkipZigTest;
    try setMtime(tmp.dir, "a", longAgo(1));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
    var t: test_font.TestFont = .{ .family = "Later Sans" };
    defer t.deinit();
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/Later.ttf", .data = try t.build(false) });
    try age(&tmp, "elsewhere", longAgo(2));
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
}

test "scan skips a FIFO named like a font without waiting, and caches" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest; // mknodat
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixture(&tmp);
    var buf: [256]u8 = undefined;
    var cbuf: [256]u8 = undefined;
    var fbuf: [256]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fbuf, ".zig-cache/tmp/{s}/a/Pipe.ttf", .{tmp.sub_path}, 0);
    const linux = std.os.linux;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo, linux.S.IFIFO | 0o600, 0)));
    try setMtime(tmp.dir, "a", longAgo(1));
    const dirs: []const []const u8 = &.{try tmpPath(&tmp, "a", &buf)};
    const cache_dir = try tmpPath(&tmp, "cache", &cbuf);
    try expectCachedScan(dirs, cache_dir, false);
    try expectCachedScan(dirs, cache_dir, true);
}
