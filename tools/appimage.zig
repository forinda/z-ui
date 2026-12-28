//! An AppImage for a zui app (#469), made with no tool but the AppImage
//! runtime: the app's AppDir (its binary, a .desktop file, its icon, the
//! licenses it ships) written as a SquashFS image and appended to the
//! runtime, which mounts it from its own end when the file runs. Run by
//! `build.zig`'s `appImage` for the host.
//!
//! The image is SquashFS 4.0 stored uncompressed (every block's
//! "uncompressed" bit set: data and metadata as they are), so no
//! compressor is needed and squashfuse, the kernel and unsquashfs read
//! it alike.
//!
//! SquashFS: https://dr-emann.github.io/squashfs/ and the kernel's
//! Documentation/filesystems/squashfs.rst; AppImage:
//! https://docs.appimage.org/reference/appdir.html and the type 2
//! format, https://github.com/AppImage/AppImageSpec/blob/master/draft.md;
//! desktop entries: https://specifications.freedesktop.org/desktop-entry-spec/.
// ponytail: stored uncompressed (an image the binary's size); gzip or
// zstd blocks when size matters, through std's compressors.

const std = @import("std");
const zui = @import("zui");

/// One entry of the tree to write: a path below the root, `/`-separated,
/// no leading `/`, no `.` or `..` parts.
pub const Entry = struct {
    path: []const u8,
    kind: Kind,

    pub const Kind = union(enum) {
        dir,
        file: struct { data: []const u8, exec: bool = false },
        symlink: []const u8,
    };
};

const magic: u32 = 0x73717368;
const block_log = 17;
const block_size: u32 = 1 << block_log;
const meta_size = 8192;
/// A data block's size word: stored as is.
const data_uncompressed: u32 = 1 << 24;
/// A metadata block's header: stored as is.
const meta_uncompressed: u16 = 0x8000;
const none: u64 = 0xffff_ffff_ffff_ffff;
const mtime: u32 = 0; // reproducible: the same tree, the same bytes

const Type = enum(u16) { dir = 1, file = 2, symlink = 3 };

pub const Error = error{ OutOfMemory, InvalidPath, DuplicatePath, TooLarge };

/// Node of the tree being written.
const Node = struct {
    name: []const u8,
    kind: Entry.Kind,
    kids: std.ArrayList(*Node) = .empty,
    number: u32 = 0,
    parent: ?*Node = null,
    /// Its inode's reference, once written.
    ref: u64 = 0,
};

/// Writes `entries` as a SquashFS image into `out` (directories they
/// imply made, in name order; files `0644`, `0755` when `exec`,
/// directories `0755`, every owner root, time 0: the same tree gives the
/// same bytes).
pub fn writeImage(gpa: std.mem.Allocator, out: *std.ArrayList(u8), entries: []const Entry) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try arena.create(Node);
    root.* = .{ .name = "", .kind = .dir };
    for (entries) |e| try insert(arena, root, e);
    // Numbers in breadth-first order, from 1 (0 isn't an inode).
    var all: std.ArrayList(*Node) = .empty;
    try all.append(arena, root);
    var i: usize = 0;
    while (i < all.items.len) : (i += 1) {
        const n = all.items[i];
        n.number = @intCast(i + 1);
        std.mem.sort(*Node, n.kids.items, {}, struct {
            fn less(_: void, a: *Node, b: *Node) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.less);
        for (n.kids.items) |k| try all.append(arena, k);
    }
    if (all.items.len > std.math.maxInt(u32) - 1) return error.TooLarge;

    const start = out.items.len;
    try out.appendNTimes(gpa, 0, 96); // the superblock, written last
    var w: Writer = .{ .gpa = gpa, .out = out, .start = start, .arena = arena };
    // Files' data first, each file's blocks in a row.
    var data_at: std.AutoHashMapUnmanaged(*Node, u64) = .empty;
    for (all.items) |n| if (n.kind == .file) {
        if (out.items.len - start + n.kind.file.data.len > std.math.maxInt(u32)) return error.TooLarge;
        try data_at.put(arena, n, out.items.len - start);
        try out.appendSlice(gpa, n.kind.file.data);
    };
    // Inodes (children before their directory) and directory listings.
    try w.writeTree(root, &data_at, @intCast(all.items.len));
    const inode_table = out.items.len - start;
    try metaBlocks(gpa, out, w.inodes.items);
    const dir_table = out.items.len - start;
    try metaBlocks(gpa, out, w.dirs.items);
    // The id table: one id, 0 (root), in a metadata block, then the
    // table of where its blocks are.
    const id_block = out.items.len - start;
    try metaBlocks(gpa, out, &.{ 0, 0, 0, 0 });
    const id_table = out.items.len - start;
    try put(u64, gpa, out, id_block);
    const used = out.items.len - start;

    var sb: [96]u8 = undefined;
    var sw: std.Io.Writer = .fixed(&sb);
    sw.writeInt(u32, magic, .little) catch unreachable;
    sw.writeInt(u32, @intCast(all.items.len), .little) catch unreachable;
    sw.writeInt(u32, mtime, .little) catch unreachable;
    sw.writeInt(u32, block_size, .little) catch unreachable;
    sw.writeInt(u32, 0, .little) catch unreachable; // fragments
    sw.writeInt(u16, 1, .little) catch unreachable; // gzip (never used)
    sw.writeInt(u16, block_log, .little) catch unreachable;
    // Uncompressed inodes, data, fragments; no fragments; no xattrs.
    sw.writeInt(u16, 0x0001 | 0x0002 | 0x0008 | 0x0010 | 0x0200, .little) catch unreachable;
    sw.writeInt(u16, 1, .little) catch unreachable; // ids
    sw.writeInt(u16, 4, .little) catch unreachable;
    sw.writeInt(u16, 0, .little) catch unreachable;
    sw.writeInt(u64, root.ref, .little) catch unreachable;
    sw.writeInt(u64, used, .little) catch unreachable;
    sw.writeInt(u64, id_table, .little) catch unreachable;
    sw.writeInt(u64, none, .little) catch unreachable; // xattrs
    sw.writeInt(u64, inode_table, .little) catch unreachable;
    sw.writeInt(u64, dir_table, .little) catch unreachable;
    sw.writeInt(u64, none, .little) catch unreachable; // fragment table
    sw.writeInt(u64, none, .little) catch unreachable; // export table
    @memcpy(out.items[start..][0..96], &sb);
    // Padded to 4 KiB, as mksquashfs does (loop devices read whole pages).
    const pad = (4096 - used % 4096) % 4096;
    try out.appendNTimes(gpa, 0, pad);
}

fn insert(arena: std.mem.Allocator, root: *Node, e: Entry) Error!void {
    if (e.path.len == 0 or e.path[0] == '/' or e.path[e.path.len - 1] == '/') return error.InvalidPath;
    var at = root;
    var it = std.mem.splitScalar(u8, e.path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 256 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidPath;
        const last = it.peek() == null;
        const found = for (at.kids.items) |k| {
            if (std.mem.eql(u8, k.name, part)) break k;
        } else null;
        if (found) |k| {
            if (last) {
                if (k.kind == .dir and e.kind == .dir) return; // named twice: one
                return error.DuplicatePath;
            }
            if (k.kind != .dir) return error.InvalidPath;
            at = k;
            continue;
        }
        const n = try arena.create(Node);
        n.* = .{ .name = part, .kind = if (last) e.kind else .dir, .parent = at };
        try at.kids.append(arena, n);
        at = n;
    }
}

const Writer = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    start: usize,
    arena: std.mem.Allocator,
    /// The inode table and the directory table, as they'll be once
    /// split into metadata blocks.
    inodes: std.ArrayList(u8) = .empty,
    dirs: std.ArrayList(u8) = .empty,

    /// Where byte `p` of a table lands: its metadata block's offset
    /// from the table's start, and the offset inside it.
    fn loc(p: usize) struct { block: u32, offset: u16 } {
        return .{ .block = @intCast(p / meta_size * (meta_size + 2)), .offset = @intCast(p % meta_size) };
    }

    fn writeTree(w: *Writer, n: *Node, data_at: *std.AutoHashMapUnmanaged(*Node, u64), count: u32) Error!void {
        for (n.kids.items) |k| try w.writeTree(k, data_at, count);
        const a = w.arena;
        const here = loc(w.inodes.items.len);
        n.ref = (@as(u64, here.block) << 16) | here.offset;
        const b = &w.inodes;
        const kind: Type = switch (n.kind) {
            .dir => .dir,
            .file => .file,
            .symlink => .symlink,
        };
        const perm: u16 = switch (n.kind) {
            .dir => 0o755,
            .file => |f| if (f.exec) 0o755 else 0o644,
            .symlink => 0o777,
        };
        try put(u16, a, b, @backingInt(kind));
        try put(u16, a, b, perm);
        try put(u16, a, b, 0); // uid: id 0
        try put(u16, a, b, 0); // gid
        try put(u32, a, b, mtime);
        try put(u32, a, b, n.number);
        switch (n.kind) {
            .dir => {
                const listed = loc(w.dirs.items.len);
                const before = w.dirs.items.len;
                try w.listing(n);
                const size = w.dirs.items.len - before + 3;
                if (size > std.math.maxInt(u16)) return error.TooLarge;
                var links: u32 = 2;
                for (n.kids.items) |k| links += @intFromBool(k.kind == .dir);
                try put(u32, a, b, listed.block);
                try put(u32, a, b, links);
                try put(u16, a, b, @intCast(size));
                try put(u16, a, b, listed.offset);
                try put(u32, a, b, if (n.parent) |p| p.number else count + 1);
            },
            .file => |f| {
                if (f.data.len > std.math.maxInt(u32)) return error.TooLarge;
                try put(u32, a, b, @intCast(data_at.get(n).?));
                try put(u32, a, b, 0xffff_ffff); // no fragment
                try put(u32, a, b, 0);
                try put(u32, a, b, @intCast(f.data.len));
                var left = f.data.len;
                while (left > 0) {
                    const len: u32 = @intCast(@min(left, block_size));
                    try put(u32, a, b, len | data_uncompressed);
                    left -= len;
                }
            },
            .symlink => |target| {
                try put(u32, a, b, 1);
                try put(u32, a, b, @intCast(target.len));
                try b.appendSlice(a, target);
            },
        }
    }

    /// `n`'s directory listing: its children in name order, a header
    /// before each run sharing one inode metadata block (at most 256,
    /// numbers within an i16 of the header's).
    fn listing(w: *Writer, n: *Node) Error!void {
        const a = w.arena;
        const d = &w.dirs;
        var k: usize = 0;
        while (k < n.kids.items.len) {
            const first = n.kids.items[k];
            const block: u32 = @intCast(first.ref >> 16);
            var end = k;
            while (end < n.kids.items.len and end - k < 256) : (end += 1) {
                const c = n.kids.items[end];
                if (@as(u32, @intCast(c.ref >> 16)) != block) break;
                const delta = @as(i64, c.number) - @as(i64, first.number);
                if (delta < std.math.minInt(i16) or delta > std.math.maxInt(i16)) break;
            }
            try put(u32, a, d, @intCast(end - k - 1));
            try put(u32, a, d, block);
            try put(u32, a, d, first.number);
            for (n.kids.items[k..end]) |c| {
                try put(u16, a, d, @intCast(c.ref & 0xffff));
                try put(i16, a, d, @intCast(@as(i64, c.number) - @as(i64, first.number)));
                try put(u16, a, d, @backingInt(@as(Type, switch (c.kind) {
                    .dir => .dir,
                    .file => .file,
                    .symlink => .symlink,
                })));
                try put(u16, a, d, @intCast(c.name.len - 1));
                try d.appendSlice(a, c.name);
            }
            k = end;
        }
    }
};

fn put(comptime T: type, gpa: std.mem.Allocator, b: *std.ArrayList(u8), v: T) error{OutOfMemory}!void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, v, .little);
    try b.appendSlice(gpa, &bytes);
}

/// `table` as metadata blocks of 8 KiB, each stored as is.
fn metaBlocks(gpa: std.mem.Allocator, out: *std.ArrayList(u8), table: []const u8) error{OutOfMemory}!void {
    var at: usize = 0;
    while (at < table.len) {
        const len = @min(meta_size, table.len - at);
        try put(u16, gpa, out, @as(u16, @intCast(len)) | meta_uncompressed);
        try out.appendSlice(gpa, table[at..][0..len]);
        at += len;
    }
}

/// What goes in an AppDir.
pub const App = struct {
    /// The program's file name, its `Exec=`.
    name: []const u8,
    /// Reverse DNS (`zui.app_id.valid`): the .desktop and icon names.
    app_id: []const u8,
    /// What people see (`Name=`).
    title: []const u8,
    comment: []const u8 = "",
    /// `;`-separated, as the desktop entry spec's `Categories=`.
    categories: []const u8 = "Utility;",
    binary: []const u8,
    icon: []const u8,
    /// `png` or `svg`.
    icon_ext: []const u8,
    /// Notice files: name and bytes, under usr/share/licenses/<name>/.
    licenses: []const struct { []const u8, []const u8 } = &.{},
};

pub const AppError = Error || error{ InvalidAppId, InvalidIcon, InvalidText };

/// A desktop entry string value: a backslash written as `\\`, as the
/// spec's escapes read it back.
const Escaped = struct {
    s: []const u8,
    pub fn format(e: Escaped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (e.s) |ch| if (ch == '\\') try w.writeAll("\\\\") else try w.writeByte(ch);
    }
};

/// The AppDir of `app` as entries (arena-owned strings): `AppRun` and
/// `.DirIcon` links, the .desktop file and icon at the top and under
/// usr/share, the binary under usr/bin, the licenses.
pub fn appDir(arena: std.mem.Allocator, app: App) AppError![]Entry {
    if (!zui.app_id.valid(app.app_id)) return error.InvalidAppId;
    if (!std.mem.eql(u8, app.icon_ext, "png") and !std.mem.eql(u8, app.icon_ext, "svg")) return error.InvalidIcon;
    for ([_][]const u8{ app.title, app.comment, app.categories, app.name }) |t|
        if (!std.unicode.utf8ValidateSlice(t) or std.mem.indexOfAny(u8, t, "\n\r\x00") != null) return error.InvalidText;
    // The program's name goes unquoted into `Exec=`: only characters
    // the desktop entry spec reserves nothing for (no quoting needed).
    if (app.name.len == 0) return error.InvalidText;
    for (app.name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-' or ch == '+')) return error.InvalidText;
    var desktop: std.ArrayList(u8) = .empty;
    try desktop.print(arena, "[Desktop Entry]\nType=Application\nName={f}\nExec={s}\nIcon={s}\nTerminal=false\nCategories={s}\n", .{ Escaped{ .s = app.title }, app.name, app.app_id, app.categories });
    if (app.comment.len > 0) try desktop.print(arena, "Comment={f}\n", .{Escaped{ .s = app.comment }});
    const icon_name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ app.app_id, app.icon_ext });
    const desktop_name = try std.fmt.allocPrint(arena, "{s}.desktop", .{app.app_id});
    const icon_dir = if (std.mem.eql(u8, app.icon_ext, "svg")) "scalable" else "256x256";
    var es: std.ArrayList(Entry) = .empty;
    try es.appendSlice(arena, &.{
        .{ .path = "AppRun", .kind = .{ .symlink = try std.fmt.allocPrint(arena, "usr/bin/{s}", .{app.name}) } },
        .{ .path = desktop_name, .kind = .{ .file = .{ .data = desktop.items } } },
        .{ .path = icon_name, .kind = .{ .file = .{ .data = app.icon } } },
        .{ .path = ".DirIcon", .kind = .{ .symlink = icon_name } },
        .{ .path = try std.fmt.allocPrint(arena, "usr/bin/{s}", .{app.name}), .kind = .{ .file = .{ .data = app.binary, .exec = true } } },
        .{ .path = try std.fmt.allocPrint(arena, "usr/share/applications/{s}", .{desktop_name}), .kind = .{ .file = .{ .data = desktop.items } } },
        .{ .path = try std.fmt.allocPrint(arena, "usr/share/icons/hicolor/{s}/apps/{s}", .{ icon_dir, icon_name }), .kind = .{ .file = .{ .data = app.icon } } },
    });
    for (app.licenses) |l| try es.append(arena, .{ .path = try std.fmt.allocPrint(arena, "usr/share/licenses/{s}/{s}", .{ app.name, l[0] }), .kind = .{ .file = .{ .data = l[1] } } });
    return es.items;
}

/// `appimage --runtime R --binary B --icon I --name N --id ID --title T
/// [--comment C] [--categories C] [--licenses DIR] OUT`: the AppImage
/// written to OUT, executable.
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var opt: std.StringHashMapUnmanaged([]const u8) = .empty;
    var out_path: ?[]const u8 = null;
    var k: usize = 1;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.startsWith(u8, a, "--")) {
            k += 1;
            if (k == args.len) return usage();
            try opt.put(arena, a[2..], args[k]);
        } else out_path = a;
    }
    const need = [_][]const u8{ "runtime", "binary", "icon", "name", "id", "title" };
    for (need) |n| if (opt.get(n) == null) return usage();
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(1 << 30);
    const icon_path = opt.get("icon").?;
    var lic: std.ArrayList(struct { []const u8, []const u8 }) = .empty;
    if (opt.get("licenses")) |dir_path| {
        var dir = try cwd.openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| if (e.kind == .file)
            try lic.append(arena, .{ try arena.dupe(u8, e.name), try dir.readFileAlloc(io, e.name, arena, limit) });
        std.mem.sort(@TypeOf(lic.items[0]), lic.items, {}, struct {
            fn less(_: void, x: @TypeOf(lic.items[0]), y: @TypeOf(lic.items[0])) bool {
                return std.mem.order(u8, x[0], y[0]) == .lt;
            }
        }.less);
    }
    const entries = try appDir(arena, .{
        .name = opt.get("name").?,
        .app_id = opt.get("id").?,
        .title = opt.get("title").?,
        .comment = opt.get("comment") orelse "",
        .categories = opt.get("categories") orelse "Utility;",
        .binary = try cwd.readFileAlloc(io, opt.get("binary").?, arena, limit),
        .icon = try cwd.readFileAlloc(io, icon_path, arena, limit),
        .icon_ext = std.fs.path.extension(icon_path)[@min(1, std.fs.path.extension(icon_path).len)..],
        .licenses = lic.items,
    });
    var image: std.ArrayList(u8) = .empty;
    try image.appendSlice(arena, try cwd.readFileAlloc(io, opt.get("runtime").?, arena, limit));
    try writeImage(arena, &image, entries);
    const path = out_path orelse return usage();
    var file = try cwd.createFile(io, path, .{ .permissions = .fromMode(0o755) });
    defer file.close(io);
    try file.writePositionalAll(io, image.items, 0);
}

fn usage() error{Usage} {
    std.log.err("usage: appimage --runtime R --binary B --icon I --name N --id ID --title T [--comment C] [--categories C] [--licenses DIR] OUT", .{});
    return error.Usage;
}

// Tests read the image back with a reader written from the format's
// description apart from the writer (by hand, `unsquashfs -ll` agrees).

const testing = std.testing;

const Reader = struct {
    img: []const u8,

    fn int(r: Reader, comptime T: type, at: usize) !T {
        if (at + @sizeOf(T) > r.img.len) return error.Truncated;
        return std.mem.readInt(T, r.img[at..][0..@sizeOf(T)], .little);
    }

    /// The table starting at `start` with its metadata blocks joined.
    fn table(r: Reader, gpa: std.mem.Allocator, start: u64, end: u64) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var at: usize = @intCast(start);
        while (at < end) {
            const h = try r.int(u16, at);
            if (h & 0x8000 == 0) return error.Compressed;
            const len = h & 0x7fff;
            if (at + 2 + len > r.img.len) return error.Truncated;
            try out.appendSlice(gpa, r.img[at + 2 ..][0..len]);
            at += 2 + len;
        }
        return out.toOwnedSlice(gpa);
    }

    /// A metadata reference into a joined table.
    fn refAt(ref: u64) usize {
        return @intCast((ref >> 16) / (meta_size + 2) * meta_size + (ref & 0xffff));
    }
};

const Read = struct {
    inodes: []u8,
    dirs: []u8,
    r: Reader,

    /// The entry `name` in the directory whose inode is at `ino`.
    fn lookup(x: Read, ino: usize, name: []const u8) !?usize {
        const i = x.inodes;
        if (std.mem.readInt(u16, i[ino..][0..2], .little) != 1) return error.NotDir;
        const block = std.mem.readInt(u32, i[ino + 16 ..][0..4], .little);
        const size = std.mem.readInt(u16, i[ino + 24 ..][0..2], .little);
        const off = std.mem.readInt(u16, i[ino + 26 ..][0..2], .little);
        var p = Reader.refAt((@as(u64, block) << 16) | off);
        const end = p + size - 3;
        while (p < end) {
            const count = std.mem.readInt(u32, x.dirs[p..][0..4], .little) + 1;
            const start = std.mem.readInt(u32, x.dirs[p + 4 ..][0..4], .little);
            p += 12;
            for (0..count) |_| {
                const o = std.mem.readInt(u16, x.dirs[p..][0..2], .little);
                const len = std.mem.readInt(u16, x.dirs[p + 6 ..][0..2], .little) + 1;
                const n = x.dirs[p + 8 ..][0..len];
                p += 8 + len;
                if (std.mem.eql(u8, n, name)) return Reader.refAt((@as(u64, start) << 16) | o);
            }
        }
        return null;
    }

    fn find(x: Read, root: usize, path: []const u8) !usize {
        var ino = root;
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| ino = (try x.lookup(ino, part)) orelse return error.NotFound;
        return ino;
    }

    /// A file inode's bytes (its blocks stored as is).
    fn content(x: Read, ino: usize) ![]const u8 {
        const i = x.inodes;
        if (std.mem.readInt(u16, i[ino..][0..2], .little) != 2) return error.NotFile;
        const start = std.mem.readInt(u32, i[ino + 16 ..][0..4], .little);
        const size = std.mem.readInt(u32, i[ino + 28 ..][0..4], .little);
        const blocks = (size + block_size - 1) / block_size;
        for (0..blocks) |b| {
            const word = std.mem.readInt(u32, i[ino + 32 + 4 * b ..][0..4], .little);
            if (word & data_uncompressed == 0) return error.Compressed;
        }
        if (start + size > x.r.img.len) return error.Truncated;
        return x.r.img[start..][0..size];
    }

    fn perm(x: Read, ino: usize) u16 {
        return std.mem.readInt(u16, x.inodes[ino + 2 ..][0..2], .little);
    }

    fn link(x: Read, ino: usize) ![]const u8 {
        const i = x.inodes;
        if (std.mem.readInt(u16, i[ino..][0..2], .little) != 3) return error.NotLink;
        const len = std.mem.readInt(u32, i[ino + 20 ..][0..4], .little);
        return i[ino + 24 ..][0..len];
    }
};

fn open(gpa: std.mem.Allocator, img: []const u8) !struct { Read, usize } {
    const r: Reader = .{ .img = img };
    try testing.expectEqual(magic, try r.int(u32, 0));
    try testing.expectEqual(@as(u16, 4), try r.int(u16, 28));
    const root = try r.int(u64, 32);
    const used = try r.int(u64, 40);
    const inode_table = try r.int(u64, 64);
    const dir_table = try r.int(u64, 72);
    const id_table = try r.int(u64, 48);
    try testing.expect(used <= img.len);
    // The id table's one block holds id 0.
    const id_block = try r.int(u64, @intCast(id_table));
    try testing.expectEqual(@as(u32, 0), try r.int(u32, @intCast(id_block + 2)));
    const inodes = try r.table(gpa, inode_table, dir_table);
    errdefer gpa.free(inodes);
    const dirs = try r.table(gpa, dir_table, id_block);
    return .{ .{ .inodes = inodes, .dirs = dirs, .r = r }, Reader.refAt(root) };
}

test "#469: a tree written and read back: files, an executable, links, implied folders, a file of several blocks" {
    const gpa = testing.allocator;
    const big = try gpa.alloc(u8, block_size * 2 + 5);
    defer gpa.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);
    var img: std.ArrayList(u8) = .empty;
    defer img.deinit(gpa);
    try writeImage(gpa, &img, &.{
        .{ .path = "usr/bin/hello", .kind = .{ .file = .{ .data = "\x7fELF", .exec = true } } },
        .{ .path = "AppRun", .kind = .{ .symlink = "usr/bin/hello" } },
        .{ .path = "big.bin", .kind = .{ .file = .{ .data = big } } },
        .{ .path = "empty", .kind = .dir },
        .{ .path = "note.txt", .kind = .{ .file = .{ .data = "hi\n" } } },
        .{ .path = "zero", .kind = .{ .file = .{ .data = "" } } },
    });
    try testing.expectEqual(@as(usize, 0), img.items.len % 4096);
    const x, const root = try open(gpa, img.items);
    defer gpa.free(x.inodes);
    defer gpa.free(x.dirs);
    try testing.expectEqualStrings("\x7fELF", try x.content(try x.find(root, "usr/bin/hello")));
    try testing.expectEqual(@as(u16, 0o755), x.perm(try x.find(root, "usr/bin/hello")));
    try testing.expectEqual(@as(u16, 0o644), x.perm(try x.find(root, "note.txt")));
    try testing.expectEqualStrings("hi\n", try x.content(try x.find(root, "note.txt")));
    try testing.expectEqualSlices(u8, big, try x.content(try x.find(root, "big.bin")));
    try testing.expectEqualStrings("", try x.content(try x.find(root, "zero")));
    try testing.expectEqualStrings("usr/bin/hello", try x.link(try x.find(root, "AppRun")));
    try testing.expectEqual(null, try x.lookup(try x.find(root, "empty"), "x"));
    try testing.expectError(error.NotFound, x.find(root, "usr/nothing"));
}

test "#469: a folder of many entries spans metadata blocks and directory headers" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var es: std.ArrayList(Entry) = .empty;
    for (0..700) |i| try es.append(arena, .{ .path = try std.fmt.allocPrint(arena, "many/file-{d:0>4}.txt", .{i}), .kind = .{ .file = .{ .data = try std.fmt.allocPrint(arena, "{d}", .{i}) } } });
    var img: std.ArrayList(u8) = .empty;
    defer img.deinit(gpa);
    try writeImage(gpa, &img, es.items);
    const x, const root = try open(gpa, img.items);
    defer gpa.free(x.inodes);
    defer gpa.free(x.dirs);
    try testing.expect(x.inodes.len > meta_size);
    for ([_]usize{ 0, 255, 256, 511, 699 }) |i| {
        var name: [32]u8 = undefined;
        var want: [8]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "{d}", .{i}), try x.content(try x.find(root, try std.fmt.bufPrint(&name, "many/file-{d:0>4}.txt", .{i}))));
    }
}

test "#469: the same tree gives the same bytes; bad paths and duplicates refused" {
    const gpa = testing.allocator;
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    try writeImage(gpa, &a, &.{ .{ .path = "b", .kind = .{ .file = .{ .data = "1" } } }, .{ .path = "a/c", .kind = .dir } });
    try writeImage(gpa, &b, &.{ .{ .path = "a/c", .kind = .dir }, .{ .path = "b", .kind = .{ .file = .{ .data = "1" } } } });
    try testing.expectEqualSlices(u8, a.items, b.items);
    var c: std.ArrayList(u8) = .empty;
    defer c.deinit(gpa);
    for ([_][]const u8{ "", "/abs", "a/../b", "a//b", "a/", "./a" }) |p|
        try testing.expectError(error.InvalidPath, writeImage(gpa, &c, &.{.{ .path = p, .kind = .dir }}));
    try testing.expectError(error.DuplicatePath, writeImage(gpa, &c, &.{ .{ .path = "x", .kind = .dir }, .{ .path = "x", .kind = .{ .file = .{ .data = "" } } } }));
    try testing.expectError(error.InvalidPath, writeImage(gpa, &c, &.{ .{ .path = "x", .kind = .{ .file = .{ .data = "" } } }, .{ .path = "x/y", .kind = .dir } }));
}

test "#469: an AppDir: AppRun and .DirIcon links, the desktop file and icon at the top and under usr/share, licenses" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const es = try appDir(arena, .{ .name = "hello", .app_id = "org.example.Hello", .title = "Hello", .comment = "Says hello", .binary = "\x7fELF", .icon = "<svg/>", .icon_ext = "svg", .licenses = &.{.{ "unicode.txt", "U" }} });
    var img: std.ArrayList(u8) = .empty;
    defer img.deinit(gpa);
    try writeImage(gpa, &img, es);
    const x, const root = try open(gpa, img.items);
    defer gpa.free(x.inodes);
    defer gpa.free(x.dirs);
    try testing.expectEqualStrings("usr/bin/hello", try x.link(try x.find(root, "AppRun")));
    try testing.expectEqualStrings("org.example.Hello.svg", try x.link(try x.find(root, ".DirIcon")));
    const desktop = try x.content(try x.find(root, "org.example.Hello.desktop"));
    try testing.expect(std.mem.indexOf(u8, desktop, "Exec=hello\n") != null);
    try testing.expect(std.mem.indexOf(u8, desktop, "Icon=org.example.Hello\n") != null);
    try testing.expect(std.mem.indexOf(u8, desktop, "Comment=Says hello\n") != null);
    try testing.expectEqualStrings(desktop, try x.content(try x.find(root, "usr/share/applications/org.example.Hello.desktop")));
    try testing.expectEqualStrings("<svg/>", try x.content(try x.find(root, "usr/share/icons/hicolor/scalable/apps/org.example.Hello.svg")));
    try testing.expectEqualStrings("U", try x.content(try x.find(root, "usr/share/licenses/hello/unicode.txt")));
    // Refused: a bad id, an icon of another kind, a line break in text.
    try testing.expectError(error.InvalidAppId, appDir(arena, .{ .name = "hello", .app_id = "hello", .title = "H", .binary = "", .icon = "", .icon_ext = "png" }));
    try testing.expectError(error.InvalidIcon, appDir(arena, .{ .name = "hello", .app_id = "org.example.Hello", .title = "H", .binary = "", .icon = "", .icon_ext = "jpg" }));
    try testing.expectError(error.InvalidText, appDir(arena, .{ .name = "hello", .app_id = "org.example.Hello", .title = "H\nExec=evil", .binary = "", .icon = "", .icon_ext = "png" }));
    try testing.expectError(error.InvalidText, appDir(arena, .{ .name = "a b", .app_id = "org.example.Hello", .title = "H", .binary = "", .icon = "", .icon_ext = "png" }));
    // Review of #469: names `Exec=` would need quoting refused; text's
    // backslashes escaped.
    for ([_][]const u8{ "hello;test", "a=b", "x$y" }) |bad|
        try testing.expectError(error.InvalidText, appDir(arena, .{ .name = bad, .app_id = "org.example.Hello", .title = "H", .binary = "", .icon = "", .icon_ext = "png" }));
    const notes = try appDir(arena, .{ .name = "notes", .app_id = "org.example.Notes", .title = "Notes\\todo", .comment = "a\\b", .binary = "", .icon = "", .icon_ext = "png" });
    const entry = for (notes) |e| {
        if (std.mem.eql(u8, e.path, "org.example.Notes.desktop")) break e.kind.file.data;
    } else return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOf(u8, entry, "Name=Notes\\\\todo\n") != null);
    try testing.expect(std.mem.indexOf(u8, entry, "Comment=a\\\\b\n") != null);
}

test "#469: out of memory writing an image leaks nothing" {
    // A bump allocator under the failing one: the arena's in-place
    // growth then succeeds or fails the same way on every run, as
    // testing.allocator's doesn't (its blocks' places differ, so the
    // count of allocations did, in ReleaseSafe). Leaks are still counted
    // by the failing allocator.
    const buf = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(buf);
    var fba: std.heap.FixedBufferAllocator = .init(buf);
    try testing.checkAllAllocationFailures(fba.allocator(), struct {
        fn run(gpa: std.mem.Allocator) !void {
            var img: std.ArrayList(u8) = .empty;
            defer img.deinit(gpa);
            try writeImage(gpa, &img, &.{ .{ .path = "a/b", .kind = .{ .file = .{ .data = "x" } } }, .{ .path = "l", .kind = .{ .symlink = "a/b" } } });
        }
    }.run, .{});
}
