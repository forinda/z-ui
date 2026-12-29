// SPDX-License-Identifier: MIT

//! `zui.recent` (#1023): the user's recent files, as file choosers and
//! launchers offer them again: freedesktop's Desktop Bookmark Spec, the
//! XBEL file `$XDG_DATA_HOME/recently-used.xbel` (else
//! `~/.local/share/recently-used.xbel`) that GTK's `GtkRecentManager`,
//! KDE's and others read and write.
//!
//!     try zui.recent.add(gpa, io, env, .{ .path = "/home/me/notes.txt", .mime = "text/plain", .app_id = "org.example.Notes" });
//!     var got = try zui.recent.list(gpa, io, env, "org.example.Notes");
//!     defer got.deinit();
//!     for (got.items) |item| ... item.path, item.mime ...
//!
//! `add` reads the file, puts the path's bookmark first in line (its
//! modified and visited times now, its MIME type, this app's
//! `bookmark:application` with its count one more), keeps every other
//! bookmark and element as it was, holds it to `max_items` (the least
//! recently modified dropped), and writes it again atomically (a
//! temporary file beside it, synced, renamed over it). `list` gives the
//! `file:` bookmarks an app is named in, newest first.
//!
//! Untrusted: the file is another program's. Past `max_bytes` it is
//! `TooLarge`; one that isn't XBEL (`media.xml` refuses it, or its root
//! isn't `xbel`) is `Malformed`; one that can't be read is `Unreadable`:
//! in each case `add` writes nothing, so the user's file stays. A
//! bookmark without an href, or not a `file:` URI, is passed over by
//! `list` and kept as it was by `add`.
//!
//! Spec: https://www.freedesktop.org/wiki/Specifications/desktop-bookmark-spec/
//! (XBEL: https://pyxml.sourceforge.net/topics/xbel/)

const std = @import("std");
const builtin = @import("builtin");
const xml = @import("../media/xml.zig");
const files = @import("wayland/files.zig");
const formats = @import("formats.zig");
const app_id = @import("app_id.zig");
const application = @import("portal/application.zig");
const open_uri = @import("portal/open_uri.zig");

const log = std.log.scoped(.core);

/// Largest file read.
pub const max_bytes = 4 << 20;
/// Most bookmarks kept (GTK keeps 1000 too, by default).
pub const max_items = 1000;
/// Longest path added.
pub const max_path = 4096;

/// The file's name in the data directory.
pub const file_name = "recently-used.xbel";

const ns_bookmark = "http://www.freedesktop.org/standards/desktop-bookmarks";
const ns_mime = "http://www.freedesktop.org/standards/shared-mime-info";
const owner = "http://freedesktop.org";

/// What to add.
pub const Entry = struct {
    /// Absolute.
    path: []const u8,
    /// Its MIME type ("text/plain").
    mime: []const u8,
    /// The app's id (reverse DNS): its `bookmark:application` name.
    app_id: []const u8,
    /// How to open it again: the application's `exec`; null:
    /// `'<app_id> %u'`.
    exec: ?[]const u8 = null,
};

/// Why `add` or `list` failed; `add` wrote nothing.
pub const Error = error{
    OutOfMemory,
    /// The path isn't absolute, is past `max_path` or holds a NUL; the
    /// MIME type isn't one; the app id isn't one; the exec holds a
    /// control character.
    InvalidEntry,
    /// Neither `$XDG_DATA_HOME` nor `$HOME` is absolute.
    NoHome,
    /// The file is past `max_bytes`.
    TooLarge,
    /// The file isn't XBEL.
    Malformed,
    /// The file is there and can't be read (a directory, a FIFO, no
    /// permission).
    Unreadable,
    /// The file couldn't be written; it is as it was.
    WriteFailed,
};

/// A recent file, as `list` gives it.
pub const Item = struct {
    /// Decoded from its `file:` URI.
    path: []const u8,
    /// Empty when the bookmark names none.
    mime: []const u8,
    /// Its `modified` time, as written (ISO 8601, UTC).
    modified: []const u8,
};

/// What `list` gives: `items` in its own arena.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Item,

    pub fn deinit(l: *List) void {
        l.arena.deinit();
    }
};

/// The file's path: `$XDG_DATA_HOME`, else `$HOME/.local/share`, each
/// only when absolute. Caller frees.
pub fn path(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) error{ OutOfMemory, NoHome }![:0]u8 {
    if (env.get("XDG_DATA_HOME")) |d| if (d.len > 0 and d[0] == '/') return std.fmt.allocPrintSentinel(gpa, "{s}/" ++ file_name, .{d}, 0);
    if (env.get("HOME")) |h| if (h.len > 0 and h[0] == '/') return std.fmt.allocPrintSentinel(gpa, "{s}/.local/share/" ++ file_name, .{h}, 0);
    return error.NoHome;
}

/// Adds `entry` to the user's recent files, at the wall clock's now.
/// Off Linux nothing (an info log).
pub fn add(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, entry: Entry) Error!void {
    if (builtin.os.tag != .linux) {
        log.info("recent files: not kept on this system", .{});
        return;
    }
    const where = try path(gpa, env);
    defer gpa.free(where);
    const old = try readFile(gpa, where);
    defer if (old) |o| gpa.free(o);
    var stamp_buf: [32]u8 = undefined;
    const now = stamp(&stamp_buf, std.Io.Clock.real.now(io).nanoseconds);
    const text = try update(gpa, old, entry, now);
    defer gpa.free(text);
    writeFile(io, where, text) catch return error.WriteFailed;
}

/// The `file:` bookmarks naming `app` among their applications, newest
/// first. No file: none. Off Linux none.
pub fn list(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, app: []const u8) Error!List {
    _ = io;
    if (builtin.os.tag != .linux) return .{ .arena = .init(gpa), .items = &.{} };
    const where = try path(gpa, env);
    defer gpa.free(where);
    const bytes = try readFile(gpa, where) orelse return .{ .arena = .init(gpa), .items = &.{} };
    defer gpa.free(bytes);
    return parseList(gpa, bytes, app);
}

/// The file's bytes; null when there is none.
fn readFile(gpa: std.mem.Allocator, where: [:0]const u8) Error!?[]u8 {
    const bytes = try files.read(gpa, where, max_bytes + 1) orelse {
        // Missing: start a new one; there but unreadable: leave it be.
        return if (std.os.linux.errno(std.os.linux.access(where, std.os.linux.F_OK)) == .NOENT) null else error.Unreadable;
    };
    if (bytes.len > max_bytes) {
        gpa.free(bytes);
        return error.TooLarge;
    }
    return bytes;
}

// ponytail: another app writing between our read and rename loses its
// change (last wins, as GTK's own); lock the file if that bites.
fn writeFile(io: std.Io, where: []const u8, text: []const u8) !void {
    const dir_path = std.fs.path.dirname(where) orelse return error.WriteFailed;
    var d = try std.Io.Dir.cwd().createDirPathOpen(io, dir_path, .{ .permissions = .fromMode(0o700) });
    defer d.close(io);
    var file = try d.createFileAtomic(io, file_name, .{ .permissions = .fromMode(0o600), .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.file.sync(io);
    try file.replace(io);
}

/// `ns` since 1970 as the spec's time, `2026-12-29T10:00:00.000000Z`.
pub fn stamp(buf: *[32]u8, ns: i96) []const u8 {
    const total_us = @divFloor(ns, 1000);
    const secs: u64 = @intCast(std.math.clamp(@divFloor(total_us, 1_000_000), 0, 253402300799)); // to 9999
    const us: u64 = @intCast(@mod(total_us, 1_000_000));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}Z", .{ yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), us }) catch unreachable;
}

fn checkEntry(e: Entry) Error!void {
    if (e.path.len == 0 or e.path[0] != '/' or e.path.len > max_path or std.mem.indexOfScalar(u8, e.path, 0) != null) return error.InvalidEntry;
    if (!validMime(e.mime) or !app_id.valid(e.app_id)) return error.InvalidEntry;
    if (e.exec) |x| {
        if (!std.unicode.utf8ValidateSlice(x)) return error.InvalidEntry;
        for (x) |c| if (c < 0x20 or c == 0x7f) return error.InvalidEntry;
    }
}

/// Whether time `a` is before `b`: the spec's UTC times
/// (`2026-12-29T10:00:00Z`, a fraction of any length before the `Z`),
/// compared as times; one that doesn't read is older than any that does.
fn earlier(a: []const u8, b: []const u8) bool {
    const ka = timeKey(a) orelse return timeKey(b) != null;
    const kb = timeKey(b) orelse return false;
    switch (std.mem.order(u8, &ka.secs, &kb.secs)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    // The fractions digit by digit, the shorter one's missing digits 0.
    for (0..@max(ka.frac.len, kb.frac.len)) |i| {
        const da = if (i < ka.frac.len) ka.frac[i] else '0';
        const db = if (i < kb.frac.len) kb.frac[i] else '0';
        if (da != db) return da < db;
    }
    return false;
}

const TimeKey = struct { secs: [19]u8, frac: []const u8 };

/// `YYYY-MM-DDTHH:MM:SS[.f+]Z`, a real day and time, as its seconds'
/// text and its fraction's digits; else null.
fn timeKey(t: []const u8) ?TimeKey {
    if (t.len < 20 or t[t.len - 1] != 'Z') return null;
    for (t[0..19], 0..) |c, i| switch (i) {
        4, 7 => if (c != '-') return null,
        10 => if (c != 'T') return null,
        13, 16 => if (c != ':') return null,
        else => if (c < '0' or c > '9') return null,
    };
    const num = struct {
        fn of(d: []const u8) u16 {
            var v: u16 = 0;
            for (d) |c| v = v * 10 + (c - '0');
            return v;
        }
    }.of;
    const year = num(t[0..4]);
    const month = num(t[5..7]);
    if (month < 1 or month > 12) return null;
    const days = std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)));
    const day = num(t[8..10]);
    if (day < 1 or day > days) return null;
    if (num(t[11..13]) > 23 or num(t[14..16]) > 59 or num(t[17..19]) > 60) return null; // 60: a leap second
    const rest = t[19 .. t.len - 1];
    if (rest.len > 0) {
        if (rest[0] != '.' or rest.len == 1) return null;
        for (rest[1..]) |c| if (c < '0' or c > '9') return null;
    }
    return .{ .secs = t[0..19].*, .frac = if (rest.len > 0) rest[1..] else "" };
}

/// The namespaces in scope: the declarations of each element from the
/// root down to where they're read (`within`), a prefix resolved from
/// the innermost out, as namespace-aware XML does; the spec's own
/// `bookmark` and `mime` theirs where nothing declares them. A default
/// namespace (`xmlns=`) isn't followed: the spec's elements are prefixed.
const Names = struct {
    /// Deeper than what's read (root, bookmark, info, metadata, a part,
    /// an entry).
    const max_depth = 8;
    const Which = enum { bookmark, mime };
    scopes: [max_depth][]const xml.Attr = undefined,
    len: usize = 0,

    fn of(root: ?*const xml.Node) Names {
        return if (root) |r| (Names{}).within(r) else .{};
    }

    /// These names inside element `el`, with what it declares.
    fn within(n: Names, el: *const xml.Node) Names {
        std.debug.assert(n.len < max_depth);
        var m = n;
        m.scopes[m.len] = el.attrs;
        m.len += 1;
        return m;
    }

    /// The namespace prefix `p` names here; null for none declared.
    fn uriOf(n: *const Names, p: []const u8) ?[]const u8 {
        var i = n.len;
        while (i > 0) {
            i -= 1;
            for (n.scopes[i]) |a| if (std.mem.startsWith(u8, a.name, "xmlns:") and std.mem.eql(u8, a.name["xmlns:".len..], p)) return a.value;
        }
        return null;
    }

    fn means(n: *const Names, p: []const u8, which: Which) bool {
        const uri = switch (which) {
            .bookmark => ns_bookmark,
            .mime => ns_mime,
        };
        return if (n.uriOf(p)) |u| std.mem.eql(u8, u, uri) else std.mem.eql(u8, p, @tagName(which));
    }

    /// Whether `name` is `<a prefix of which>:local`.
    fn is(n: *const Names, name: []const u8, which: Which, local: []const u8) bool {
        const colon = std.mem.indexOfScalar(u8, name, ':') orelse return false;
        return std.mem.eql(u8, name[colon + 1 ..], local) and n.means(name[0..colon], which);
    }

    const Pick = struct { prefix: []const u8, declare: bool };

    /// The prefix `add` writes `which`'s elements with here: the spec's
    /// own while it means them (the root declares it where nothing
    /// does), else one declared for them, else a new one declared on our
    /// metadata that nothing around declares, so what it holds means what
    /// it did; null past nine tried.
    fn pick(n: *const Names, which: Which, buf: *[16]u8) ?Pick {
        if (n.means(@tagName(which), which)) return .{ .prefix = @tagName(which), .declare = false };
        for (n.scopes[0..n.len]) |attrs| for (attrs) |a| {
            if (!std.mem.startsWith(u8, a.name, "xmlns:")) continue;
            const p = a.name["xmlns:".len..];
            if (p.len > 0 and n.means(p, which) and n.uriOf(p) != null) return .{ .prefix = p, .declare = false };
        };
        for (1..10) |i| {
            const p = std.fmt.bufPrint(buf, "{s}{d}", .{ @tagName(which), i }) catch unreachable;
            if (n.uriOf(p) == null) return .{ .prefix = p, .declare = true };
        }
        return null;
    }
};

/// A MIME type as the shared MIME database names them: `type/subtype`,
/// no spaces or parameters.
fn validMime(m: []const u8) bool {
    if (!formats.valid(m)) return false;
    const slash = std.mem.indexOfScalar(u8, m, '/') orelse return false;
    if (slash == 0 or slash + 1 == m.len or std.mem.indexOfScalar(u8, m[slash + 1 ..], '/') != null) return false;
    for (m) |c| if (c <= ' ' or c == ';' or c == '"') return false;
    return true;
}

/// A bookmark's own parts `add` writes again for the path it touches.
const App = struct { name: []const u8, exec: []const u8, modified: []const u8, count: u64 };

/// `old` (null: none) with `entry` added at `now`, as the file's new
/// text. Caller frees.
pub fn update(gpa: std.mem.Allocator, old: ?[]const u8, entry: Entry, now: []const u8) Error![]u8 {
    try checkEntry(entry);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var href: std.ArrayList(u8) = .empty;
    try href.appendSlice(arena, "file://");
    try application.encodePath(arena, &href, entry.path);

    var doc: ?xml.Document = null;
    defer if (doc) |*d| d.deinit();
    var root: ?*const xml.Node = null;
    // An empty file holds nothing to lose: started anew, as none.
    if (old) |bytes| if (std.mem.trim(u8, bytes, " \t\r\n").len > 0) {
        doc = xml.parse(gpa, bytes, .{ .max_elements = 1 << 17, .max_depth = 64 }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Malformed,
        };
        root = doc.?.root();
        if (!std.mem.eql(u8, root.?.name, "xbel")) return error.Malformed;
    };

    // Which bookmarks stay: all but ours, the least recently modified
    // dropped past `max_items` - 1.
    const names: Names = .of(root);
    const kids: []const u32 = if (root) |r| r.kids else &.{};
    var ours: ?*const xml.Node = null;
    var buf: [max_path]u8 = undefined;
    var marks: std.ArrayList(u32) = .empty; // other bookmarks' kid indices
    for (kids, 0..) |k, i| {
        const n = doc.?.node(k);
        if (!std.mem.eql(u8, n.name, "bookmark")) continue;
        // By its path, whatever its file: URI's spelling (#1023 review).
        if (ours == null) if (n.attr("href")) |h| if (open_uri.filePath(h, &buf)) |p| if (std.mem.eql(u8, p, entry.path)) {
            ours = n;
            continue;
        };
        try marks.append(arena, @intCast(i));
    }
    const drop = try arena.alloc(bool, kids.len);
    @memset(drop, false);
    if (ours) |o| drop[std.mem.indexOfScalar(u32, kids, @intCast((@intFromPtr(o) - @intFromPtr(doc.?.nodes.ptr)) / @sizeOf(xml.Node))).?] = true;
    if (marks.items.len > max_items - 1) {
        const Ctx = struct {
            d: *const xml.Document,
            kids: []const u32,
            fn older(c: @This(), a: u32, b: u32) bool {
                return earlier(c.d.node(c.kids[a]).attr("modified") orelse "", c.d.node(c.kids[b]).attr("modified") orelse "");
            }
        };
        std.mem.sort(u32, marks.items, Ctx{ .d = &doc.?, .kids = kids }, Ctx.older);
        for (marks.items[0 .. marks.items.len - (max_items - 1)]) |i| drop[i] = true;
    }

    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    writeAll(w, arena, doc, root, names, kids, drop, ours, href.items, entry, now) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WriteFailed => error.OutOfMemory,
        error.Malformed => error.Malformed, // no prefix left for ours
    };
    // Escaping can grow it past what `list` and `add` read again, and
    // what's added past the reader's other limits (#1023 review): read
    // again before it's kept.
    if (out.written().len > max_bytes) return error.TooLarge;
    var again = xml.parse(gpa, out.written(), .{ .max_elements = 1 << 17, .max_depth = 64 }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => error.Malformed,
    };
    again.deinit();
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn writeAll(w: *std.Io.Writer, arena: std.mem.Allocator, doc: ?xml.Document, root: ?*const xml.Node, names: Names, kids: []const u32, drop: []const bool, ours: ?*const xml.Node, href: []const u8, entry: Entry, now: []const u8) !void {
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xbel");
    var has_bookmark_ns = false;
    var has_mime_ns = false;
    var has_version = false;
    if (root) |r| for (r.attrs) |a| {
        if (std.mem.eql(u8, a.name, "xmlns:bookmark")) has_bookmark_ns = true;
        if (std.mem.eql(u8, a.name, "xmlns:mime")) has_mime_ns = true;
        if (std.mem.eql(u8, a.name, "version")) has_version = true;
        try attr(w, a.name, a.value);
    };
    if (!has_version) try attr(w, "version", "1.0");
    if (!has_bookmark_ns) try attr(w, "xmlns:bookmark", ns_bookmark);
    if (!has_mime_ns) try attr(w, "xmlns:mime", ns_mime);
    try w.writeAll(">\n");
    // The root's own text (whitespace between bookmarks) isn't kept:
    // one element a line instead.
    if (root != null) for (kids, 0..) |k, i| if (!drop[i]) {
        try w.writeAll("  ");
        try element(w, &doc.?, doc.?.node(k), 0);
        try w.writeByte('\n');
    };
    try ourBookmark(w, arena, if (ours != null) &doc.? else null, names, ours, href, entry, now);
    try w.writeAll("</xbel>\n");
}

/// Writes `n` and all inside it as it was read (comments, PIs and
/// entity declarations aside).
fn element(w: *std.Io.Writer, doc: *const xml.Document, n: *const xml.Node, depth: usize) !void {
    try w.print("<{s}", .{n.name});
    for (n.attrs) |a| try attr(w, a.name, a.value);
    if (n.kids.len == 0 and n.text.len == 0) return w.writeAll("/>");
    try w.writeByte('>');
    var at: usize = 0;
    for (n.kids, 0..) |k, i| {
        const before = if (i < n.kid_at.len) @min(n.kid_at[i], n.text.len) else at;
        if (before > at) try escaped(w, n.text[at..before], false);
        at = @max(at, before);
        try element(w, doc, doc.node(k), depth + 1);
    }
    if (at < n.text.len) try escaped(w, n.text[at..], false);
    try w.print("</{s}>", .{n.name});
}

fn attr(w: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    try w.print(" {s}=\"", .{name});
    try escaped(w, value, true);
    try w.writeByte('"');
}

fn escaped(w: *std.Io.Writer, s: []const u8, in_attr: bool) !void {
    for (s) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll(if (in_attr) "&quot;" else "\""),
        '\'' => try w.writeAll(if (in_attr) "&apos;" else "'"),
        '\t', '\n', '\r' => if (in_attr) try w.print("&#{d};", .{c}) else try w.writeByte(c),
        else => try w.writeByte(c),
    };
}

/// The bookmark of the path added: everything it held kept (its added
/// time, other attributes, title and other elements, other owners'
/// metadata, and in ours its groups, icon, private and the other apps),
/// its times now, its MIME type ours, this app counted.
fn ourBookmark(w: *std.Io.Writer, arena: std.mem.Allocator, doc: ?*const xml.Document, names: Names, ours: ?*const xml.Node, href: []const u8, entry: Entry, now: []const u8) !void {
    var added: []const u8 = now;
    var title: ?[]const u8 = null;
    var groups: std.ArrayList([]const u8) = .empty;
    var apps: std.ArrayList(App) = .empty;
    var own: ?*const xml.Node = null; // our metadata
    var own_info: ?*const xml.Node = null; // the info holding it
    if (ours) |o| {
        if (o.attr("added")) |a| added = a;
        const in_b = names.within(o);
        for (o.kids) |k| {
            const n = doc.?.node(k);
            if (std.mem.eql(u8, n.name, "title") and title == null) title = n.text;
            if (!std.mem.eql(u8, n.name, "info") or own != null) continue;
            const in_info = in_b.within(n);
            for (n.kids) |mk| {
                const md = doc.?.node(mk);
                if (!std.mem.eql(u8, md.name, "metadata") or !std.mem.eql(u8, md.attr("owner") orelse "", owner)) continue;
                own = md;
                own_info = n;
                const in_md = in_info.within(md);
                for (md.kids) |pk| {
                    const p = doc.?.node(pk);
                    const in_p = in_md.within(p);
                    if (in_p.is(p.name, .bookmark, "groups")) for (p.kids) |gk| {
                        const g = doc.?.node(gk);
                        if (in_p.within(g).is(g.name, .bookmark, "group")) try groups.append(arena, g.text);
                    };
                    if (in_p.is(p.name, .bookmark, "applications")) for (p.kids) |ak| {
                        const a = doc.?.node(ak);
                        if (!in_p.within(a).is(a.name, .bookmark, "application")) continue;
                        const name = a.attr("name") orelse continue;
                        const count = std.fmt.parseInt(u64, a.attr("count") orelse "1", 10) catch 1;
                        try apps.append(arena, .{ .name = name, .exec = a.attr("exec") orelse "", .modified = a.attr("modified") orelse now, .count = count });
                    };
                }
                break;
            }
        }
    }
    const exec = entry.exec orelse try std.fmt.allocPrint(arena, "'{s} %u'", .{entry.app_id});
    const mine = for (apps.items) |*a| {
        if (std.mem.eql(u8, a.name, entry.app_id)) break a;
    } else null;
    if (mine) |a| {
        a.count +|= 1;
        a.modified = now;
        a.exec = exec;
    } else try apps.append(arena, .{ .name = entry.app_id, .exec = exec, .modified = now, .count = 1 });

    try w.writeAll("  <bookmark");
    try attr(w, "href", href);
    try attr(w, "added", added);
    try attr(w, "modified", now);
    try attr(w, "visited", now);
    if (ours) |o| for (o.attrs) |a| {
        const mine_attr = for ([_][]const u8{ "href", "added", "modified", "visited" }) |x| {
            if (std.mem.eql(u8, a.name, x)) break true;
        } else false;
        if (!mine_attr) try attr(w, a.name, a.value);
    };
    try w.writeAll(">\n");
    if (title) |t| {
        try w.writeAll("    <title>");
        try escaped(w, t, false);
        try w.writeAll("</title>\n");
    }
    // Its other elements, as they were, but the info we write.
    var title_seen = false;
    if (ours) |o| for (o.kids) |k| {
        const n = doc.?.node(k);
        if (std.mem.eql(u8, n.name, "title") and !title_seen) {
            title_seen = true;
            continue;
        }
        if (own_info != null and n == own_info.?) continue;
        try w.writeAll("    ");
        try element(w, doc.?, n, 0);
        try w.writeByte('\n');
    };
    var scope = names;
    if (ours) |o| scope = scope.within(o);
    try w.writeAll("    <info");
    if (own_info) |inf| {
        for (inf.attrs) |a| try attr(w, a.name, a.value);
        scope = scope.within(inf);
    }
    try w.writeAll(">\n");
    // The info's other metadata (other owners') and elements, as they were.
    if (own_info) |inf| for (inf.kids) |k| {
        const n = doc.?.node(k);
        if (n == own.?) continue;
        try w.writeAll("      ");
        try element(w, doc.?, n, 0);
        try w.writeByte('\n');
    };
    try w.writeAll("      <metadata");
    try attr(w, "owner", owner);
    if (own) |md| {
        for (md.attrs) |a| if (!std.mem.eql(u8, a.name, "owner")) try attr(w, a.name, a.value);
        scope = scope.within(md);
    }
    // Ours in prefixes that mean them here (#1023 review).
    var bb: [16]u8 = undefined;
    var mb: [16]u8 = undefined;
    const pb = scope.pick(.bookmark, &bb) orelse return error.Malformed;
    const pm = scope.pick(.mime, &mb) orelse return error.Malformed;
    if (pb.declare) try attr(w, try std.fmt.allocPrint(arena, "xmlns:{s}", .{pb.prefix}), ns_bookmark);
    if (pm.declare) try attr(w, try std.fmt.allocPrint(arena, "xmlns:{s}", .{pm.prefix}), ns_mime);
    try w.print(">\n        <{s}:mime-type", .{pm.prefix});
    try attr(w, "type", entry.mime);
    try w.writeAll("/>\n");
    // Our metadata's other elements (icon, private...), as they were.
    if (own) |md| for (md.kids) |k| {
        const n = doc.?.node(k);
        const in_n = scope.within(n);
        if (in_n.is(n.name, .mime, "mime-type") or in_n.is(n.name, .bookmark, "groups") or in_n.is(n.name, .bookmark, "applications")) continue;
        try w.writeAll("        ");
        try element(w, doc.?, n, 0);
        try w.writeByte('\n');
    };
    const b = pb.prefix;
    if (groups.items.len > 0) {
        try w.print("        <{s}:groups>\n", .{b});
        for (groups.items) |g| {
            try w.print("          <{s}:group>", .{b});
            try escaped(w, g, false);
            try w.print("</{s}:group>\n", .{b});
        }
        try w.print("        </{s}:groups>\n", .{b});
    }
    try w.print("        <{s}:applications>\n", .{b});
    for (apps.items) |a| {
        try w.print("          <{s}:application", .{b});
        try attr(w, "name", a.name);
        try attr(w, "exec", a.exec);
        try attr(w, "modified", a.modified);
        try w.print(" count=\"{d}\"/>\n", .{a.count});
    }
    try w.print("        </{s}:applications>\n      </metadata>\n    </info>\n  </bookmark>\n", .{b});
}

/// `bytes`' `file:` bookmarks naming `app`, newest first, at most `max_items`.
pub fn parseList(gpa: std.mem.Allocator, bytes: []const u8, app: []const u8) Error!List {
    var result: List = .{ .arena = .init(gpa), .items = &.{} };
    errdefer result.deinit();
    const arena = result.arena.allocator();
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return result;
    var doc = xml.parse(gpa, bytes, .{ .max_elements = 1 << 17, .max_depth = 64 }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
    defer doc.deinit();
    const root = doc.root();
    if (!std.mem.eql(u8, root.name, "xbel")) return error.Malformed;
    const names: Names = .of(root);
    var items: std.ArrayList(Item) = .empty;
    var buf: [max_path]u8 = undefined;
    for (root.kids) |k| {
        const n = doc.node(k);
        if (!std.mem.eql(u8, n.name, "bookmark")) continue;
        const href = n.attr("href") orelse continue;
        const p = open_uri.filePath(href, &buf) orelse continue;
        if (p.len == 0 or p[0] != '/') continue;
        var mime: []const u8 = "";
        var named = false;
        const in_b = names.within(n);
        for (n.kids) |ik| {
            const info = doc.node(ik);
            if (!std.mem.eql(u8, info.name, "info")) continue;
            const in_info = in_b.within(info);
            for (info.kids) |mk| {
                const md = doc.node(mk);
                if (!std.mem.eql(u8, md.name, "metadata")) continue;
                const in_md = in_info.within(md);
                for (md.kids) |pk| {
                    const part = doc.node(pk);
                    const in_part = in_md.within(part);
                    if (in_part.is(part.name, .mime, "mime-type")) mime = part.attr("type") orelse mime;
                    if (in_part.is(part.name, .bookmark, "applications")) for (part.kids) |ak| {
                        const a = doc.node(ak);
                        if (in_part.within(a).is(a.name, .bookmark, "application") and std.mem.eql(u8, a.attr("name") orelse "", app)) named = true;
                    };
                }
            }
        }
        if (!named) continue;
        try items.append(arena, .{
            .path = try arena.dupe(u8, p),
            .mime = try arena.dupe(u8, if (validMime(mime)) mime else ""),
            .modified = try arena.dupe(u8, n.attr("modified") orelse ""),
        });
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn newer(_: void, a: Item, b: Item) bool {
            return earlier(b.modified, a.modified);
        }
    }.newer);
    // All read (the file's size bounds them), sorted, then the newest kept.
    result.items = items.items[0..@min(items.items.len, max_items)];
    return result;
}

const testing = std.testing;

/// A file as GTK writes it: two of another app's, one of ours.
const gtk_file =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<xbel version="1.0"
    \\      xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks"
    \\      xmlns:mime="http://www.freedesktop.org/standards/shared-mime-info"
    \\>
    \\  <bookmark href="file:///home/u/a%20b.txt" added="2026-12-01T09:00:00.000000Z" modified="2026-12-01T09:00:00.000000Z" visited="2026-12-01T09:00:00.000000Z">
    \\    <info>
    \\      <metadata owner="http://freedesktop.org">
    \\        <mime:mime-type type="text/plain"/>
    \\        <bookmark:groups><bookmark:group>gedit</bookmark:group></bookmark:groups>
    \\        <bookmark:applications>
    \\          <bookmark:application name="gedit" exec="&apos;gedit %u&apos;" modified="2026-12-01T09:00:00.000000Z" count="2"/>
    \\        </bookmark:applications>
    \\      </metadata>
    \\    </info>
    \\  </bookmark>
    \\  <bookmark href="https://example.org/x" added="2026-12-02T09:00:00Z" modified="2026-12-02T09:00:00Z" visited="2026-12-02T09:00:00Z">
    \\    <info><metadata owner="http://freedesktop.org"><bookmark:applications><bookmark:application name="org.example.Notes" exec="x" modified="2026-12-02T09:00:00Z" count="1"/></bookmark:applications></metadata></info>
    \\  </bookmark>
    \\  <bookmark added="2026-12-03T09:00:00Z"/>
    \\  <bookmark href="file:///home/u/notes.md" added="2026-12-04T09:00:00Z" modified="2026-12-04T09:00:00Z" visited="2026-12-04T09:00:00Z">
    \\    <info><metadata owner="http://freedesktop.org"><mime:mime-type type="text/markdown"/><bookmark:applications><bookmark:application name="org.example.Notes" exec="'org.example.Notes %u'" modified="2026-12-04T09:00:00Z" count="3"/></bookmark:applications></metadata></info>
    \\  </bookmark>
    \\</xbel>
    \\
;

const now_text = "2026-12-29T10:00:00.000000Z";

test "#1023: stamp writes the spec's time in UTC" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01T00:00:00.000000Z", stamp(&buf, 0));
    try testing.expectEqualStrings("2026-12-29T10:00:00.123456Z", stamp(&buf, (1798538400 * 1_000_000 + 123456) * 1000));
}

test "#1023: list gives an app's file: bookmarks newest first, paths decoded; others passed over" {
    var l = try parseList(testing.allocator, gtk_file, "org.example.Notes");
    defer l.deinit();
    try testing.expectEqual(1, l.items.len); // the https one and the one without href passed over
    try testing.expectEqualStrings("/home/u/notes.md", l.items[0].path);
    try testing.expectEqualStrings("text/markdown", l.items[0].mime);
    var g = try parseList(testing.allocator, gtk_file, "gedit");
    defer g.deinit();
    try testing.expectEqualStrings("/home/u/a b.txt", g.items[0].path);
    try testing.expectError(error.Malformed, parseList(testing.allocator, "<html/>", "x"));
    try testing.expectError(error.Malformed, parseList(testing.allocator, "<xbel>", "x"));
}

test "#1023: add counts an app's own again, keeps the rest, and the new file reads back" {
    const text = try update(testing.allocator, gtk_file, .{ .path = "/home/u/notes.md", .mime = "text/markdown", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "count=\"4\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "added=\"2026-12-04T09:00:00Z\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "&apos;gedit %u&apos;") != null);
    try testing.expect(std.mem.indexOf(u8, text, "https://example.org/x") != null);
    try testing.expect(std.mem.indexOf(u8, text, "<bookmark:group>gedit</bookmark:group>") != null);
    try testing.expectEqual(1, std.mem.count(u8, text, "notes.md"));
    var g = try parseList(testing.allocator, text, "gedit");
    defer g.deinit();
    try testing.expectEqualStrings("/home/u/a b.txt", g.items[0].path);

    // A new path: added last, newest first in the list.
    const more = try update(testing.allocator, text, .{ .path = "/tmp/new file.txt", .mime = "text/plain", .app_id = "org.example.Notes" }, "2026-12-30T10:00:00.000000Z");
    defer testing.allocator.free(more);
    try testing.expect(std.mem.indexOf(u8, more, "file:///tmp/new%20file.txt") != null);
    var l = try parseList(testing.allocator, more, "org.example.Notes");
    defer l.deinit();
    try testing.expectEqual(2, l.items.len);
    try testing.expectEqualStrings("/tmp/new file.txt", l.items[0].path);

    // None to begin with.
    const fresh = try update(testing.allocator, null, .{ .path = "/x", .mime = "text/plain", .app_id = "org.example.Notes", .exec = "notes \"%u\"" }, now_text);
    defer testing.allocator.free(fresh);
    var f = try parseList(testing.allocator, fresh, "org.example.Notes");
    defer f.deinit();
    try testing.expectEqualStrings("/x", f.items[0].path);
    try testing.expect(std.mem.indexOf(u8, fresh, "exec=\"notes &quot;%u&quot;\"") != null);
}

test "#1023: bad entries and files refused, nothing made" {
    const ok: Entry = .{ .path = "/x", .mime = "text/plain", .app_id = "org.example.Notes" };
    for ([_]Entry{
        .{ .path = "x", .mime = ok.mime, .app_id = ok.app_id },
        .{ .path = "/a\x00b", .mime = ok.mime, .app_id = ok.app_id },
        .{ .path = ok.path, .mime = "not a type", .app_id = ok.app_id },
        .{ .path = ok.path, .mime = ok.mime, .app_id = "../x" },
        .{ .path = ok.path, .mime = ok.mime, .app_id = ok.app_id, .exec = "a\nb" },
    }) |e| try testing.expectError(error.InvalidEntry, update(testing.allocator, null, e, now_text));
    try testing.expectError(error.Malformed, update(testing.allocator, "<other/>", ok, now_text));
    try testing.expectError(error.Malformed, update(testing.allocator, "<xbel><bookmark>", ok, now_text));
}

test "#1023: past max_items the least recently modified go" {
    var big: std.Io.Writer.Allocating = .init(testing.allocator);
    defer big.deinit();
    try big.writer.writeAll("<xbel>");
    for (0..max_items + 5) |i| try big.writer.print("<bookmark href=\"file:///f{d}\" modified=\"2026-01-01T00:00:{d:0>4}Z\"/>", .{ i, i });
    try big.writer.writeAll("</xbel>");
    const text = try update(testing.allocator, big.written(), .{ .path = "/new", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    try testing.expectEqual(max_items, std.mem.count(u8, text, "<bookmark "));
    try testing.expect(std.mem.indexOf(u8, text, "file:///f5\"") == null);
    try testing.expect(std.mem.indexOf(u8, text, "file:///f6\"") != null);
}

test "#1023: every prefix and byte flip of a file: an error or a file that reads back, never a crash" {
    const e: Entry = .{ .path = "/home/u/notes.md", .mime = "text/markdown", .app_id = "org.example.Notes" };
    var copy: [gtk_file.len]u8 = undefined;
    for (0..gtk_file.len + 1) |n| try survives(gtk_file[0..n], e);
    for (0..gtk_file.len) |i| {
        @memcpy(&copy, gtk_file);
        copy[i] ^= 0xa5;
        try survives(&copy, e);
    }
}

fn survives(bytes: []const u8, e: Entry) !void {
    var l = parseList(testing.allocator, bytes, "org.example.Notes") catch |err| switch (err) {
        error.Malformed => null,
        else => return err,
    };
    if (l) |*x| x.deinit();
    const text = update(testing.allocator, bytes, e, now_text) catch |err| switch (err) {
        error.Malformed => return,
        else => return err,
    };
    defer testing.allocator.free(text);
    var back = try parseList(testing.allocator, text, "org.example.Notes");
    defer back.deinit();
    try testing.expect(back.items.len >= 1);
}

test "#1023: out of memory anywhere: an error, nothing leaked" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: std.mem.Allocator) !void {
            const text = try update(gpa, gtk_file, .{ .path = "/home/u/notes.md", .mime = "text/markdown", .app_id = "org.example.Notes" }, now_text);
            defer gpa.free(text);
            var l = try parseList(gpa, text, "gedit");
            l.deinit();
        }
    }.f, .{});
}

test "#1023: add and list on the file, under XDG_DATA_HOME; another's unreadable file left be" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const data = try std.fmt.allocPrint(testing.allocator, "{s}/share", .{dir});
    defer testing.allocator.free(data);
    try env.put("XDG_DATA_HOME", data);
    try add(testing.allocator, io, &env, .{ .path = "/home/u/one.txt", .mime = "text/plain", .app_id = "org.example.Notes" });
    try add(testing.allocator, io, &env, .{ .path = "/home/u/two.txt", .mime = "text/plain", .app_id = "org.example.Notes" });
    var l = try list(testing.allocator, io, &env, "org.example.Notes");
    defer l.deinit();
    try testing.expectEqual(2, l.items.len);
    try testing.expectEqualStrings("/home/u/two.txt", l.items[0].path);
    // A directory in its place: unreadable, left be.
    try env.put("XDG_DATA_HOME", dir);
    try tmp.dir.createDirPath(io, file_name);
    try testing.expectError(error.Unreadable, add(testing.allocator, io, &env, .{ .path = "/a", .mime = "text/plain", .app_id = "org.example.Notes" }));
    var empty: std.process.Environ.Map = .init(testing.allocator);
    defer empty.deinit();
    try testing.expectError(error.NoHome, add(testing.allocator, io, &empty, .{ .path = "/a", .mime = "text/plain", .app_id = "org.example.Notes" }));
}

test "#1023 review: an exec not UTF-8 refused" {
    try testing.expectError(error.InvalidEntry, update(testing.allocator, null, .{ .path = "/x", .mime = "text/plain", .app_id = "org.example.Notes", .exec = "a\xffb" }, now_text));
}

test "#1023 review: a root with an attribute twice isn't XBEL: left be" {
    try testing.expectError(error.Malformed, update(testing.allocator, "<xbel a=\"1\" a=\"2\"/>", .{ .path = "/x", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text));
}

test "#1023 review: a bookmark found by its path whatever its file: URI's form" {
    const file =
        \\<xbel xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks" xmlns:mime="http://www.freedesktop.org/standards/shared-mime-info">
        \\<bookmark href="file://localhost/tmp/a%20b" added="2026-01-01T00:00:00Z" modified="2026-01-01T00:00:00Z"><info><metadata owner="http://freedesktop.org"><bookmark:applications><bookmark:application name="org.example.Notes" exec="x" modified="2026-01-01T00:00:00Z" count="1"/></bookmark:applications></metadata></info></bookmark>
        \\</xbel>
    ;
    const text = try update(testing.allocator, file, .{ .path = "/tmp/a b", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    try testing.expectEqual(1, std.mem.count(u8, text, "<bookmark "));
    try testing.expect(std.mem.indexOf(u8, text, "count=\"2\"") != null);
}

test "#1023 review: times compared as times, not as text" {
    const file =
        \\<xbel xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks">
        \\<bookmark href="file:///a" modified="2026-12-29T10:00:00Z"><info><metadata owner="http://freedesktop.org"><bookmark:applications><bookmark:application name="app.X"/></bookmark:applications></metadata></info></bookmark>
        \\<bookmark href="file:///b" modified="2026-12-29T10:00:00.000001Z"><info><metadata owner="http://freedesktop.org"><bookmark:applications><bookmark:application name="app.X"/></bookmark:applications></metadata></info></bookmark>
        \\<bookmark href="file:///c" modified="not a time"><info><metadata owner="http://freedesktop.org"><bookmark:applications><bookmark:application name="app.X"/></bookmark:applications></metadata></info></bookmark>
        \\</xbel>
    ;
    var l = try parseList(testing.allocator, file, "app.X");
    defer l.deinit();
    try testing.expectEqualStrings("/b", l.items[0].path);
    try testing.expectEqualStrings("/a", l.items[1].path);
    try testing.expectEqualStrings("/c", l.items[2].path);
    try testing.expect(earlier("2026-12-29T10:00:00Z", "2026-12-29T10:00:00.000001Z"));
    try testing.expect(!earlier("2026-12-29T10:00:00.5Z", "2026-12-29T10:00:00.49Z"));
    try testing.expect(earlier("garbage", "1970-01-01T00:00:00Z"));
}

test "#1023 review: a file that would be written past max_bytes refused, not written" {
    var big: std.Io.Writer.Allocating = .init(testing.allocator);
    defer big.deinit();
    try big.writer.writeAll("<xbel><bookmark href=\"file:///t\"><title>");
    try big.writer.splatByteAll('>', max_bytes / 2);
    try big.writer.writeAll("</title></bookmark></xbel>");
    try testing.expectError(error.TooLarge, update(testing.allocator, big.written(), .{ .path = "/x", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text));
}

test "#1023 review: bookmarks' elements known by their namespace, whatever the prefix; ours declared where the prefix means another" {
    const file =
        \\<xbel xmlns:b="http://www.freedesktop.org/standards/desktop-bookmarks" xmlns:m="http://www.freedesktop.org/standards/shared-mime-info" xmlns:bookmark="urn:other">
        \\<bookmark href="file:///doc" added="2026-01-01T00:00:00Z" modified="2026-01-01T00:00:00Z"><info><metadata owner="http://freedesktop.org"><m:mime-type type="text/plain"/><b:applications><b:application name="org.other.App" exec="o" modified="2026-01-01T00:00:00Z" count="5"/></b:applications></metadata></info></bookmark>
        \\</xbel>
    ;
    var before = try parseList(testing.allocator, file, "org.other.App");
    defer before.deinit();
    try testing.expectEqual(1, before.items.len);
    try testing.expectEqualStrings("text/plain", before.items[0].mime);
    const text = try update(testing.allocator, file, .{ .path = "/doc", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "count=\"5\"") != null); // the other app kept
    var after = try parseList(testing.allocator, text, "org.example.Notes");
    defer after.deinit();
    try testing.expectEqual(1, after.items.len);
}

test "#1023 review: what else the touched bookmark held is kept: other owners' metadata, its other attributes and elements" {
    const file =
        \\<xbel xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks" xmlns:mime="http://www.freedesktop.org/standards/shared-mime-info">
        \\<bookmark href="file:///doc" added="2026-01-01T00:00:00Z" modified="2026-01-01T00:00:00Z" extra="kept"><title>T</title><desc>D</desc><info><metadata owner="org.other.App"><thing>X</thing></metadata><metadata owner="http://freedesktop.org"><bookmark:icon type="image/png" href="i.png"/><bookmark:private/><bookmark:applications><bookmark:application name="o" exec="o" modified="2026-01-01T00:00:00Z" count="1"/></bookmark:applications></metadata></info></bookmark>
        \\</xbel>
    ;
    const text = try update(testing.allocator, file, .{ .path = "/doc", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    for ([_][]const u8{ "extra=\"kept\"", "<desc>D</desc>", "<metadata owner=\"org.other.App\"><thing>X</thing></metadata>", "<bookmark:icon type=\"image/png\" href=\"i.png\"/>", "<bookmark:private/>", "<title>T</title>" }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) {
            std.debug.print("missing {s} in\n{s}\n", .{ want, text });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(1, std.mem.count(u8, text, "<title>"));
}

test "#1023 review: past max_items list keeps the newest, wherever they are in the file" {
    var big: std.Io.Writer.Allocating = .init(testing.allocator);
    defer big.deinit();
    try big.writer.writeAll("<xbel xmlns:bookmark=\"http://www.freedesktop.org/standards/desktop-bookmarks\">");
    for (0..max_items + 1) |i| try big.writer.print("<bookmark href=\"file:///f{d}\" modified=\"2026-01-01T00:00:{d:0>2}.{d:0>6}Z\"><info><metadata owner=\"http://freedesktop.org\"><bookmark:applications><bookmark:application name=\"app.X\"/></bookmark:applications></metadata></info></bookmark>", .{ i, @min(i, 59), i });
    try big.writer.writeAll("</xbel>");
    var l = try parseList(testing.allocator, big.written(), "app.X");
    defer l.deinit();
    try testing.expectEqual(max_items, l.items.len);
    try testing.expectEqualStrings("/f1000", l.items[0].path);
}

test "#1023 review: times past nine fractional digits compared, days that aren't refused" {
    try testing.expect(earlier("2026-12-29T10:00:00.0000000001Z", "2026-12-29T10:00:00.0000000002Z"));
    try testing.expect(!earlier("2026-12-29T10:00:00.50Z", "2026-12-29T10:00:00.5Z"));
    try testing.expect(!earlier("2026-12-29T10:00:00.5Z", "2026-12-29T10:00:00.50Z"));
    for ([_][]const u8{ "2026-02-30T00:00:00Z", "2026-13-01T00:00:00Z", "2026-00-10T00:00:00Z", "2026-01-00T00:00:00Z", "2026-01-01T24:00:00Z", "2026-01-01T00:60:00Z", "2026-01-01T00:00:61Z", "2025-02-29T00:00:00Z" }) |t| {
        if (timeKey(t) != null) {
            std.debug.print("read {s}\n", .{t});
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(timeKey("2024-02-29T23:59:59Z") != null);
}

test "#1023 review: the spec's namespaces declared on any element of the way down, shadowed ones too" {
    const file =
        \\<xbel>
        \\<bookmark href="file:///doc" added="2026-01-01T00:00:00Z" modified="2026-01-01T00:00:00Z"><info><metadata owner="http://freedesktop.org"><b:applications xmlns:b="http://www.freedesktop.org/standards/desktop-bookmarks"><b:application name="org.other.App" exec="o" modified="2026-01-01T00:00:00Z" count="5"/></b:applications><bookmark:applications xmlns:bookmark="urn:other"><bookmark:application name="org.nobody.App"/></bookmark:applications></metadata></info></bookmark>
        \\</xbel>
    ;
    var before = try parseList(testing.allocator, file, "org.other.App");
    defer before.deinit();
    try testing.expectEqual(1, before.items.len);
    var nobody = try parseList(testing.allocator, file, "org.nobody.App");
    defer nobody.deinit();
    try testing.expectEqual(0, nobody.items.len); // `bookmark` there names another namespace
    const text = try update(testing.allocator, file, .{ .path = "/doc", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    try testing.expectEqual(1, std.mem.count(u8, text, "count=\"5\"")); // merged into ours, once
    try testing.expect(std.mem.indexOf(u8, text, "<bookmark:applications xmlns:bookmark=\"urn:other\">") != null); // another's, kept
    var after = try parseList(testing.allocator, text, "org.other.App");
    defer after.deinit();
    try testing.expectEqual(1, after.items.len);
    var notes = try parseList(testing.allocator, text, "org.example.Notes");
    defer notes.deinit();
    try testing.expectEqual(1, notes.items.len);
}

test "#1023 review: the info and metadata written again keep their declarations, and ours never collide with them" {
    const file =
        \\<xbel xmlns:bookmark="http://www.freedesktop.org/standards/desktop-bookmarks" xmlns:mime="http://www.freedesktop.org/standards/shared-mime-info">
        \\<bookmark href="file:///doc" added="2026-01-01T00:00:00Z" modified="2026-01-01T00:00:00Z"><info xmlns:y="urn:y"><y:thing/><metadata owner="http://freedesktop.org" xmlns:x="urn:x" xmlns:bookmark="urn:other" xmlns:mime="urn:other2"><x:icon/><bookmark:foo/><b:applications xmlns:b="http://www.freedesktop.org/standards/desktop-bookmarks"><b:application name="org.other.App" exec="o" modified="2026-01-01T00:00:00Z" count="5"/></b:applications></metadata></info></bookmark>
        \\</xbel>
    ;
    const text = try update(testing.allocator, file, .{ .path = "/doc", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    var doc = try xml.parse(testing.allocator, text, .{}); // well formed: no attribute twice
    defer doc.deinit();
    for ([_][]const u8{ "<info xmlns:y=\"urn:y\">", "xmlns:x=\"urn:x\"", "xmlns:bookmark=\"urn:other\"", "<x:icon/>", "<bookmark:foo/>", "<y:thing/>" }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) {
            std.debug.print("missing {s} in\n{s}\n", .{ want, text });
            return error.TestUnexpectedResult;
        }
    }
    // Each element's namespace as an XML namespace reader resolves it.
    for ([_][2][]const u8{
        .{ "x:icon", "urn:x" },
        .{ "y:thing", "urn:y" },
        .{ "bookmark:foo", "urn:other" },
    }) |want| try testing.expectEqualStrings(want[1], nsOfFirst(&doc, want[0]) orelse "(none)");
    for ([_][]const u8{ "applications", "application" }) |local| try testing.expectEqualStrings(ns_bookmark, nsOfLocal(&doc, local, ns_bookmark) orelse "(none)");
    try testing.expectEqualStrings(ns_mime, nsOfLocal(&doc, "mime-type", ns_mime) orelse "(none)");
    var other = try parseList(testing.allocator, text, "org.other.App");
    defer other.deinit();
    try testing.expectEqual(1, other.items.len);
    var notes = try parseList(testing.allocator, text, "org.example.Notes");
    defer notes.deinit();
    try testing.expectEqual(1, notes.items.len);
    try testing.expectEqualStrings("text/plain", notes.items[0].mime);
}

/// Test-only: an element's namespace URI as namespace-aware XML resolves
/// it, from its own declarations out to the root's; null unbound.
const NsWalk = struct {
    doc: *const xml.Document,
    stack: [16][]const xml.Attr = undefined,
    len: usize = 0,

    fn uri(w: *const NsWalk, name: []const u8) ?[]const u8 {
        const colon = std.mem.indexOfScalar(u8, name, ':') orelse return null;
        var i = w.len;
        while (i > 0) {
            i -= 1;
            for (w.stack[i]) |a| if (std.mem.startsWith(u8, a.name, "xmlns:") and std.mem.eql(u8, a.name["xmlns:".len..], name[0..colon])) return a.value;
        }
        return null;
    }

    /// The first element (document order) `pred` takes: its URI.
    fn find(w: *NsWalk, el: *const xml.Node, ctx: anytype, comptime pred: fn (@TypeOf(ctx), []const u8, ?[]const u8) bool) ?[]const u8 {
        w.stack[w.len] = el.attrs;
        w.len += 1;
        defer w.len -= 1;
        const u = w.uri(el.name);
        if (pred(ctx, el.name, u)) return u;
        for (el.kids) |k| if (w.find(w.doc.node(k), ctx, pred)) |r| return r;
        return null;
    }
};

fn nsOfFirst(doc: *const xml.Document, name: []const u8) ?[]const u8 {
    var w: NsWalk = .{ .doc = doc };
    return w.find(doc.root(), name, struct {
        fn f(want: []const u8, n: []const u8, _: ?[]const u8) bool {
            return std.mem.eql(u8, n, want);
        }
    }.f);
}

/// The URI of the first element whose local name is `local` and whose
/// namespace is `uri`: null when none is.
fn nsOfLocal(doc: *const xml.Document, local: []const u8, uri: []const u8) ?[]const u8 {
    var w: NsWalk = .{ .doc = doc };
    return w.find(doc.root(), [2][]const u8{ local, uri }, struct {
        fn f(want: [2][]const u8, n: []const u8, u: ?[]const u8) bool {
            const colon = std.mem.indexOfScalar(u8, n, ':') orelse return false;
            return std.mem.eql(u8, n[colon + 1 ..], want[0]) and u != null and std.mem.eql(u8, u.?, want[1]);
        }
    }.f);
}

test "#1023 review: a file whose rewrite would pass the reader's limits refused, not written" {
    var big: std.Io.Writer.Allocating = .init(testing.allocator);
    defer big.deinit();
    try big.writer.writeAll("<xbel");
    for (0..xml.max_attrs) |i| try big.writer.print(" a{d}=\"\"", .{i});
    try big.writer.writeAll("/>");
    try testing.expectError(error.TooLarge, update(testing.allocator, big.written(), .{ .path = "/x", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text));
}

test "#1023 review: a binding past any number declared around it still read" {
    var big: std.Io.Writer.Allocating = .init(testing.allocator);
    defer big.deinit();
    try big.writer.writeAll("<xbel");
    for (0..12) |i| try big.writer.print(" xmlns:p{d}=\"" ++ ns_bookmark ++ "\"", .{i});
    try big.writer.writeAll("><bookmark href=\"file:///doc\" modified=\"2026-01-01T00:00:00Z\"><info><metadata owner=\"http://freedesktop.org\"><q:applications xmlns:q=\"" ++ ns_bookmark ++ "\"><q:application name=\"org.other.App\" count=\"5\"/></q:applications></metadata></info></bookmark></xbel>");
    var l = try parseList(testing.allocator, big.written(), "org.other.App");
    defer l.deinit();
    try testing.expectEqual(1, l.items.len);
    const text = try update(testing.allocator, big.written(), .{ .path = "/doc", .mime = "text/plain", .app_id = "org.example.Notes" }, now_text);
    defer testing.allocator.free(text);
    try testing.expectEqual(1, std.mem.count(u8, text, "count=\"5\""));
    try testing.expectEqual(0, std.mem.count(u8, text, "q:applications"));
}
