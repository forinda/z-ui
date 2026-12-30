// SPDX-License-Identifier: MIT

//! `zui.Assets` (#880, kept by `Ui`, `Frame.asset`): media by name,
//! decoded once (`media.load`) and shared by every frame and window
//! while they're drawn. Sources are bytes the app has (`addBytes`) or a
//! file (`addFile`); both are decoded off the frame thread on `run`'s
//! `Io`, as `Net`'s requests run, and land in a later frame. No frame
//! waits on disk: a file is opened non-blocking and only a regular file
//! is read (`files.read`; off Linux looked at, then read), its size
//! checked against the budget.
//!
//! Kept within `budget` bytes, decoded sizes counted: past it, the least
//! recently drawn not drawn this frame are dropped, and loaded again
//! when asked; one bigger than all of it is refused. A file asset is
//! checked for changes (its size and mtime) when asked, at most every
//! `recheck_ms`; changed, it loads again, the old media shown until the
//! new is ready.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const load = @import("../media/load.zig");
const files = @import("../platform/wayland/files.zig");
const Waker = @import("wake.zig");
const log = std.log.scoped(.core);

const Assets = @This();

pub const Media = load.Media;

/// Why an asset isn't there.
pub const Error = load.Error || error{
    /// No asset by that name (`addBytes`, `addFile`).
    UnknownAsset,
    /// The file is missing, or not a regular file (a directory, a FIFO,
    /// a device), or couldn't be read.
    Unreadable,
};

/// Why an asset isn't there, and the format its bytes said they are in
/// (#883: `media.sniff`; null when unread or none is known):
/// `Unsupported` with a kind is a file of that format zui doesn't read
/// (a CMYK JPEG, an encrypted PDF), without one a format it doesn't know.
pub const Failure = struct {
    err: Error,
    kind: ?load.Kind = null,

    /// In words for the person who opened it ("This JPEG can't be
    /// read: it uses a feature that isn't supported."), with `{f}`.
    pub fn format(fl: Failure, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const k = if (fl.kind) |k| k.name() else "file";
        switch (fl.err) {
            error.Unsupported => if (fl.kind == null)
                try w.writeAll("Not a picture or document that can be opened.")
            else
                try w.print("This {s} can't be read: it uses a feature that isn't supported.", .{k}),
            error.Malformed => try w.print("This {s} is damaged.", .{k}),
            error.TooLarge => try w.print("This {s} is too large to open.", .{k}),
            error.Unreadable => try w.writeAll("The file can't be read."),
            error.UnknownAsset => try w.writeAll("Nothing has been opened."),
            error.OutOfMemory => try w.writeAll("Not enough memory to open it."),
        }
    }
};

/// What `Frame.asset` gives.
pub const Asset = union(enum) {
    /// Being decoded; a frame is built when it lands.
    loading,
    /// Ready; valid until the frame ends.
    ready: *const Media,
    failed: Failure,
};

gpa: std.mem.Allocator,
/// What jobs run on: `run`'s, unless the app set one. Null: decoded on
/// the frame's thread, as it's asked (outside `run`).
io: ?Io = null,
/// Woken when a job lands (`Ui.waker`).
waker: ?*Waker = null,
/// Decoded bytes kept at most.
budget: usize = 64 << 20,
/// A file asset's size and mtime looked at no more often than this.
recheck_ms: u64 = 1000,
/// What every load is given (`media.load`).
opts: load.Options = .{},
entries: std.StringArrayHashMapUnmanaged(*Entry) = .empty,
/// Jobs in flight and landed, guarded by `mutex`.
jobs: std.ArrayList(*Job) = .empty,
mutex: Io.Mutex = .init,
group: Io.Group = .init,
/// Decoded bytes kept now.
kept: usize = 0,
/// The last frame that asked (`get`).
serial: u64 = 0,
/// Loads finished, decoded or refused (tests).
loads: u64 = 0,
/// File dialogs whose file becomes an asset (`Frame.openMedia`, #883),
/// until answered (`chose`).
opens: std.ArrayList(Open) = .empty,
/// Assets replaced or removed in the frame that drew them: freed by
/// `poll`, once that frame is over (its draw list holds their pixels).
retired: std.ArrayList(*Entry) = .empty,

/// A file dialog's id, and the asset its file is added as (owned).
const Open = struct { id: u32, name: []u8 };

const Source = union(enum) {
    /// The app's: outlives the asset.
    bytes: []const u8,
    /// A copy (`addCopy`): freed with the asset.
    owned: []const u8,
    /// Owned.
    path: [:0]const u8,
};

/// A file's size and modification time: what tells it changed.
pub const Stamp = struct { size: u64, mtime: i96 };

const Entry = struct {
    name: []const u8,
    source: Source,
    media: ?Media = null,
    failed: ?Failure = null,
    cost: usize = 0,
    /// The frame (`Frame.serial`) that last asked.
    used: u64 = 0,
    job: ?*Job = null,
    /// The file as last loaded, and when it was last looked at.
    stamp: ?Stamp = null,
    checked_ms: ?u64 = null,
    /// A name for bytes that have none (an embedded TGA's, #966): what
    /// `media.sniffNamed` is given.
    hint: []const u8 = "",
};

const Job = struct {
    /// Null once the asset it was for went (`remove`, a newer job).
    entry: ?*Entry,
    source: Source,
    /// The entry's `hint`, for a source of bytes.
    hint: []const u8 = "",
    result: Error!Media = error.UnknownAsset,
    /// What the bytes said they are (`load.sniff`), read or not.
    kind: ?load.Kind = null,
    stamp: ?Stamp = null,
    /// A recheck: the stamp it had. The same again, nothing is read
    /// (`unchanged`).
    check: ?(?Stamp) = null,
    unchanged: bool = false,
    /// The file's bytes read: what an SVG or PDF from it costs at least.
    read_len: usize = 0,
    done: bool = false,
    /// Set with `done`: what `remove` waits on.
    finished: Io.Event = .unset,
};

pub fn init(gpa: std.mem.Allocator) Assets {
    return .{ .gpa = gpa };
}

/// Waits for jobs in flight, then frees every asset.
pub fn deinit(a: *Assets) void {
    a.release();
    for (a.jobs.items) |j| {
        if (j.entry) |e| e.job = null; // its entry is freed next
        a.dropJob(j);
    }
    a.jobs.deinit(a.gpa);
    for (a.entries.values()) |e| a.freeEntry(e);
    a.entries.deinit(a.gpa);
    a.freeRetired();
    a.retired.deinit(a.gpa);
    for (a.opens.items) |o| a.gpa.free(o.name);
    a.opens.deinit(a.gpa);
    a.* = undefined;
}

/// Waits for the jobs on `io` and lets it go: `run` does as it returns,
/// if it gave `io`. Their answers land on the next `io`, or now when
/// done.
pub fn release(a: *Assets) void {
    const io = a.io orelse return;
    a.group.await(io) catch {};
    a.io = null;
}

/// Adds `bytes` (borrowed: they outlive the asset) as asset `name`,
/// replacing one by that name.
pub fn addBytes(a: *Assets, name: []const u8, bytes: []const u8) error{OutOfMemory}!void {
    try a.add(name, .{ .bytes = bytes });
}

/// Adds a copy of `bytes` as asset `name`, replacing one by that name:
/// a drop's or a paste's (#883), gone with the frame.
pub fn addCopy(a: *Assets, name: []const u8, bytes: []const u8) error{OutOfMemory}!void {
    if (bytes.len > a.opts.max_bytes) {
        // Refused before it's copied.
        try a.add(name, .{ .bytes = "" });
        a.entries.get(name).?.failed = .{ .err = error.TooLarge };
        return;
    }
    const copy = try a.gpa.dupe(u8, bytes);
    errdefer a.gpa.free(copy);
    try a.add(name, .{ .owned = copy });
}

/// Adds the file at `path` (copied) as asset `name`, replacing one by
/// that name.
pub fn addFile(a: *Assets, name: []const u8, path: []const u8) error{OutOfMemory}!void {
    const p = try a.gpa.dupeSentinel(u8, path, 0);
    errdefer a.gpa.free(p);
    try a.add(name, .{ .path = p });
}

/// A file dialog's answer (`Frame.chosen`): when it is one
/// `Frame.openMedia` opened, its first path (if any: cancelled or failed
/// has none) becomes the asset it named, and the dialog is forgotten.
pub fn chose(a: *Assets, id: u32, paths: []const []const u8) error{OutOfMemory}!void {
    for (a.opens.items, 0..) |o, i| if (o.id == id) {
        if (paths.len > 0) try a.addFile(o.name, paths[0]);
        a.gpa.free(o.name);
        _ = a.opens.swapRemove(i);
        return;
    };
}

/// Adds every `media.Embedded` declared in `set` (a module `assetSet`
/// made, #881) under its name; its other declarations left alone. Each
/// one named is in the binary, as with any `@embedFile`.
pub fn addEmbedded(a: *Assets, comptime set: type) error{OutOfMemory}!void {
    inline for (comptime std.meta.declarations(set)) |d| {
        const v = @field(set, d);
        if (@TypeOf(v) == load.Embedded) {
            try a.addBytes(v.name, v.bytes);
            // A TGA without its footer is known by its name (#966).
            if (v.kind == .tga) a.entries.get(v.name).?.hint = "embedded.tga";
        }
    }
}

fn add(a: *Assets, name: []const u8, source: Source) error{OutOfMemory}!void {
    try a.entries.ensureUnusedCapacity(a.gpa, 1);
    // Room to retire every entry there is, and those retired: `remove`
    // never allocates.
    try a.retired.ensureTotalCapacity(a.gpa, a.entries.count() + a.retired.items.len + 1);
    const e = try a.gpa.create(Entry);
    errdefer a.gpa.destroy(e);
    const owned = try a.gpa.dupe(u8, name);
    e.* = .{ .name = owned, .source = source };
    a.remove(name);
    a.entries.putAssumeCapacity(owned, e);
}

/// Forgets asset `name` and frees it (a job in flight for it is dropped
/// when it lands).
pub fn remove(a: *Assets, name: []const u8) void {
    const kv = a.entries.fetchSwapRemove(name) orelse return;
    const e = kv.value;
    // Drawn this frame: its pixels are in the frame's draw list, so it
    // goes once the frame is over (`poll`).
    if (e.media != null and e.used == a.serial and a.serial != 0) {
        a.detach(e);
        a.retired.appendAssumeCapacity(e); // `add` made room
        return;
    }
    a.freeEntry(e);
}

/// Frees what `remove` retired: the frame that drew them is over.
fn freeRetired(a: *Assets) void {
    for (a.retired.items) |e| a.freeEntry(e);
    a.retired.clearRetainingCapacity();
}

/// Its job, if any, let go: what it reads may go, its answer is freed
/// when it lands.
fn detach(a: *Assets, e: *Entry) void {
    const j = e.job orelse return;
    // Borrowed bytes may go once the asset does: let their load end.
    if (e.source != .path) a.waitFor(j);
    a.orphan(j);
    e.job = null;
}

fn freeEntry(a: *Assets, e: *Entry) void {
    a.detach(e);
    a.dropMedia(e);
    switch (e.source) {
        .bytes => {},
        .owned => |b| a.gpa.free(b),
        .path => |p| a.gpa.free(p),
    }
    a.gpa.free(e.name);
    a.gpa.destroy(e);
}

fn dropMedia(a: *Assets, e: *Entry) void {
    if (e.media) |*m| m.deinit(a.gpa);
    e.media = null;
    a.kept -= e.cost;
    e.cost = 0;
}

/// Waits until `j` is done, cancelation or not: the bytes it reads may
/// go once this returns.
fn waitFor(a: *Assets, j: *Job) void {
    const io = a.io orelse return; // none: decoded already, as asked
    j.finished.waitUncancelable(io);
}

/// A job's asset is gone: its answer, when it lands, is freed.
fn orphan(a: *Assets, j: *Job) void {
    if (a.io) |io| a.mutex.lockUncancelable(io);
    defer if (a.io) |io| a.mutex.unlock(io);
    j.entry = null;
}

fn dropJob(a: *Assets, j: *Job) void {
    if (j.result) |*m| {
        var mm = m.*;
        mm.deinit(a.gpa);
    } else |_| {}
    if (j.source == .path) a.gpa.free(j.source.path);
    a.gpa.destroy(j);
}

/// Asset `name` for the frame numbered `serial` at `now_ms`: started
/// loading if it isn't, checked for changes if a file.
/// What it gives stays as it is until the frame ends: a load or reload
/// landing meanwhile waits for the next frame (`poll`).
pub fn get(a: *Assets, name: []const u8, serial: u64, now_ms: u64) Asset {
    a.serial = serial;
    _ = a.take(serial);
    const e = a.entries.get(name) orelse return .{ .failed = .{ .err = error.UnknownAsset } };
    const first = e.used != serial;
    defer e.used = serial;
    if (first and e.job == null and e.source == .path and (e.media != null or e.failed != null)) a.recheck(e, now_ms);
    if (e.media == null and e.failed == null and e.job == null) {
        e.checked_ms = now_ms; // read now: looked at again from here
        a.start(e) catch |err| {
            e.failed = .{ .err = err };
        };
    }
    if (first and e.job != null and a.io == null) _ = a.take(null); // decoded here: landed already
    if (e.media) |*m| return .{ .ready = m };
    if (e.failed) |fl| return .{ .failed = fl }; // until a look again finds it
    if (e.job != null) return .loading;
    return .{ .failed = .{ .err = error.UnknownAsset } };
}

/// A file asset looked at again: changed on disk, it loads again.
fn recheck(a: *Assets, e: *Entry, now_ms: u64) void {
    if (e.checked_ms) |t| if (now_ms -| t < a.recheck_ms) return;
    e.checked_ms = now_ms;
    // Looked at by the job, off the frame thread (a slow disk).
    a.startCheck(e, e.stamp) catch {};
}

/// The file's size and mtime; null when it can't be looked at.
fn stampOf(a: *Assets, path: [:0]const u8) ?Stamp {
    return fileStamp(a.fileIo(), path);
}

/// A file's size and mtime (statx on Linux, else through `io`); null
/// when it can't be looked at. Live screen files too (`builder.Live`).
pub fn fileStamp(io: Io, path: [:0]const u8) ?Stamp {
    if (builtin.os.tag != .linux) {
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        return .{ .size = st.size, .mtime = st.mtime.nanoseconds };
    }
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .SIZE = true, .MTIME = true }, &st)) != .SUCCESS) return null;
    return .{ .size = st.size, .mtime = @as(i96, st.mtime.sec) * std.time.ns_per_s + st.mtime.nsec };
}

fn start(a: *Assets, e: *Entry) error{OutOfMemory}!void {
    return a.startJob(e, null);
}

fn startCheck(a: *Assets, e: *Entry, was: ?Stamp) error{OutOfMemory}!void {
    return a.startJob(e, was);
}

/// `start`, but with `check` an unchanged file (or one still missing)
/// is left as it is.
fn startJob(a: *Assets, e: *Entry, check: ?(?Stamp)) error{OutOfMemory}!void {
    const j = try a.gpa.create(Job);
    errdefer a.gpa.destroy(j);
    const source: Source = switch (e.source) {
        .bytes, .owned => |b| .{ .bytes = b },
        .path => |p| .{ .path = try a.gpa.dupeSentinel(u8, p, 0) },
    };
    errdefer if (source == .path) a.gpa.free(source.path);
    j.* = .{ .entry = e, .source = source, .check = check, .hint = e.hint };
    const io = a.io orelse {
        try a.jobs.append(a.gpa, j);
        e.job = j;
        a.work(j);
        return;
    };
    a.mutex.lockUncancelable(io);
    defer a.mutex.unlock(io);
    try a.jobs.append(a.gpa, j);
    a.group.concurrent(io, task, .{ a, j }) catch {
        _ = a.jobs.pop();
        log.info("asset {s}: no thread to load it on", .{e.name});
        return error.OutOfMemory;
    };
    e.job = j;
}

fn task(a: *Assets, j: *Job) void {
    a.work(j);
    if (a.waker) |w| w.wake();
}

/// Reads and decodes a job's source; never on the frame thread with an
/// `io`.
fn work(a: *Assets, j: *Job) void {
    const result: Error!Media = switch (j.source) {
        .bytes, .owned => |b| blk: {
            j.kind = load.sniffNamed(b, j.hint);
            var o = a.opts;
            o.name = j.hint;
            break :blk load.load(a.gpa, b, o);
        },
        .path => |p| blk: {
            j.stamp = a.stampOf(p);
            if (j.check) |was| if (std.meta.eql(j.stamp, was)) {
                j.unchanged = true;
                break :blk error.UnknownAsset;
            };
            const max: usize = @intCast(@min(a.opts.max_bytes, std.math.maxInt(usize) - 1));
            const bytes = (a.readFile(p, max + 1) catch break :blk error.OutOfMemory) orelse break :blk error.Unreadable;
            defer a.gpa.free(bytes);
            j.read_len = bytes.len;
            j.kind = load.sniffNamed(bytes, p);
            if (bytes.len > max) break :blk error.TooLarge;
            // A PDF keeps its own copy: the bytes go when this ends.
            var o = a.opts;
            o.borrow = false;
            o.name = p;
            break :blk load.load(a.gpa, bytes, o);
        },
    };
    if (a.io) |io| a.mutex.lockUncancelable(io);
    defer if (a.io) |io| a.mutex.unlock(io);
    j.result = result;
    j.done = true;
    if (a.io) |io| j.finished.set(io);
}

/// A regular file's bytes, at most `max` (null: missing, not a regular
/// file, unreadable). On Linux opened without blocking (a FIFO never
/// waits); elsewhere looked at first, then read.
// ponytail: off Linux a file swapped for a FIFO between the look and
// the read blocks this job's thread (never the frame's, given an `io`).
fn readFile(a: *Assets, path: [:0]const u8, max: usize) error{OutOfMemory}!?[]u8 {
    return readWhole(a.gpa, a.fileIo(), path, max);
}

/// A regular file whole, at most `max` bytes (past it, `max` bytes: the
/// caller's check refuses them); null when it can't be read. Never
/// blocks on a FIFO (`files.read` on Linux).
pub fn readWhole(gpa: std.mem.Allocator, io: Io, path: [:0]const u8, max: usize) error{OutOfMemory}!?[]u8 {
    if (builtin.os.tag == .linux) return files.read(gpa, path, max);
    return readPortable(gpa, io, path, max);
}

/// `readWhole` off Linux, through `io`.
fn readPortable(gpa: std.mem.Allocator, io: Io, path: [:0]const u8, max: usize) error{OutOfMemory}!?[]u8 {
    return readIn(gpa, io, std.Io.Dir.cwd(), path, max);
}

/// Linux: `path` opened within `dir` without following a link at its
/// end (review of #1033: a state file swapped for a link out of an
/// app's no-follow folder isn't read through), nonblocking (a FIFO put
/// there after any look never waits for a writer), and only when what
/// was opened is a regular file; null otherwise.
// ponytail: a link in a folder above the last part is followed, as
// openat does; RESOLVE_BENEATH (openat2) when callers pass subpaths.
fn openIn(dir: std.Io.Dir, path: []const u8) error{OutOfMemory}!?std.os.linux.fd_t {
    const linux = std.os.linux;
    var z: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len == 0 or path.len >= z.len or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const rc = linux.openat(dir.handle, &z, .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true, .NOFOLLOW = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS or !linux.S.ISREG(st.mode)) {
        _ = linux.close(fd);
        return null;
    }
    return fd;
}

/// `readWhole` of `path` within `dir` (#1033: `Persisted.loadIn`'s):
/// regular files only, at most `max` bytes (past it, its first `max`:
/// the caller's size check refuses it); null when it can't be read.
/// On Linux opened through `dir` itself, never following a link at
/// the path's end and never waiting on a FIFO (`openIn`); off Linux a
/// look by name first, links followed.
pub fn readIn(gpa: std.mem.Allocator, io: Io, dir: std.Io.Dir, path: []const u8, max: usize) error{OutOfMemory}!?[]u8 {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const fd = (try openIn(dir, path)) orelse return null;
        defer _ = linux.close(fd);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var chunk: [16 << 10]u8 = undefined;
        while (out.items.len < max) {
            const n = linux.read(fd, &chunk, @min(chunk.len, max - out.items.len));
            switch (linux.errno(n)) {
                .SUCCESS => if (n == 0) break else try out.appendSlice(gpa, chunk[0..n]),
                .INTR => {},
                else => {
                    out.deinit(gpa);
                    return null;
                },
            }
        }
        return try out.toOwnedSlice(gpa);
    }
    // ponytail: off Linux (only `readPortable`'s cwd), a look by name
    // first and links followed; a no-follow open when a backend needs it.
    // By path first: a FIFO isn't opened (it would wait for a writer).
    const st = dir.statFile(io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    const file = dir.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    // Past `max`, its first `max` bytes: the caller's check refuses it,
    // as files.read's, and can still sniff what it is. To its end, not
    // the size the look said (it may have grown since): that is a hint.
    var buf: std.ArrayList(u8) = try .initCapacity(gpa, @intCast(@min(st.size, max)));
    errdefer buf.deinit(gpa);
    while (buf.items.len < max) {
        if (buf.unusedCapacitySlice().len == 0) try buf.ensureTotalCapacity(gpa, @min(max, @max(4096, buf.capacity * 2)));
        const room = buf.unusedCapacitySlice();
        const into = room[0..@min(room.len, max - buf.items.len)];
        const n = file.readPositionalAll(io, into, buf.items.len) catch {
            buf.deinit(gpa);
            return null;
        };
        buf.items.len += n;
        if (n < into.len) break; // its end
    }
    return try buf.toOwnedSlice(gpa);
}

test "review of #1033: readIn refuses a link in the directory, and a FIFO without waiting for a writer" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside", .data = "secret" });
    try tmp.dir.createDirPath(testing.io, "d");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "d/plain", .data = "ok" });
    try tmp.dir.symLink(testing.io, "../outside", "d/link", .{});
    var d = try tmp.dir.openDir(testing.io, "d", .{});
    defer d.close(testing.io);
    const ok = (try readIn(testing.allocator, testing.io, d, "plain", 64)).?;
    defer testing.allocator.free(ok);
    try testing.expectEqualStrings("ok", ok);
    // A link in it isn't followed out of it.
    try testing.expect((try readIn(testing.allocator, testing.io, d, "link", 64)) == null);
    // A FIFO: refused at once (the open never waits for a writer).
    try testing.expectEqual(@as(usize, 0), std.os.linux.mknodat(d.handle, "fifo", std.os.linux.S.IFIFO | 0o600, 0));
    try testing.expect((try openIn(d, "fifo")) == null);
    try testing.expect((try readIn(testing.allocator, testing.io, d, "fifo", 64)) == null);
}

/// What file calls block on off Linux: the jobs' `io`, else (decoded as
/// asked) a single-threaded one.
fn fileIo(a: *Assets) Io {
    return a.io orelse std.Io.Threaded.global_single_threaded.io();
}

/// Takes the jobs that landed into their assets, keeping within the
/// budget; whether any did (a frame is built for them).
pub fn poll(a: *Assets) bool {
    a.freeRetired();
    const changed = a.take(null);
    // What the last frame didn't draw goes, if over (its own may not).
    if (a.kept > a.budget) a.evict(a.serial, null);
    return changed;
}

/// `poll`, but within frame `frame` an asset it drew keeps its media.
fn take(a: *Assets, frame: ?u64) bool {
    var landed: [16]*Job = undefined;
    var n: usize = 0;
    {
        if (a.io) |io| a.mutex.lockUncancelable(io);
        defer if (a.io) |io| a.mutex.unlock(io);
        var k: usize = 0;
        while (k < a.jobs.items.len and n < landed.len) {
            const j = a.jobs.items[k];
            // Asked already in this frame: it keeps that answer (layout
            // and drawing see the same), landing in the next.
            const held = if (frame) |fr| if (j.entry) |e| e.used == fr else false else false;
            if (j.done and !held) {
                landed[n] = a.jobs.swapRemove(k);
                n += 1;
            } else k += 1;
        }
    }
    var changed = false;
    for (landed[0..n]) |j| changed = a.land(j) or changed;
    return changed;
}

/// Whether it changed what an asset gives.
fn land(a: *Assets, j: *Job) bool {
    defer a.dropJob(j);
    const e = j.entry orelse return false;
    e.job = null;
    if (j.unchanged) return false;
    a.loads += 1;
    const m = j.result catch |err| {
        // A reload that failed keeps what it had; the file as it was
        // then isn't tried again until it changes.
        e.stamp = j.stamp;
        log.info("asset {s}: {t}", .{ e.name, err });
        if (e.media != null) return false;
        e.failed = .{ .err = err, .kind = j.kind };
        return true;
    };
    j.result = error.UnknownAsset; // taken
    const cost = costOf(&m, j);
    if (cost > a.budget) {
        var mm = m;
        mm.deinit(a.gpa);
        e.stamp = j.stamp; // not read again until it changes
        if (e.media != null) return false;
        e.failed = .{ .err = error.TooLarge, .kind = j.kind };
        return true;
    }
    a.dropMedia(e);
    e.media = m;
    e.failed = null;
    e.cost = cost;
    e.stamp = j.stamp;
    a.kept += cost;
    a.evict(a.serial, e);
    return true;
}

/// What `m` holds in memory, near enough: pixels exactly, an SVG or PDF
/// by its source's size.
// ponytail: vector and document costs are their bytes, not their arenas.
fn costOf(m: *const Media, j: *const Job) usize {
    return switch (m.value) {
        .image => |i| i.pixels.len * 4,
        .animation => |an| blk: {
            var c: usize = 0;
            for (an.frames) |f| c += f.pixels.len * 4;
            break :blk c;
        },
        .vector, .document => switch (j.source) {
            .bytes, .owned => |b| b.len,
            .path => j.read_len,
        },
        .sound => |p| p.samples.len * @sizeOf(f32),
        // #982: its bytes (the packets borrow them) and its poster.
        .video => |v| v.bytes.len + v.poster.pixels.len * 4,
    };
}

/// Drops the least recently drawn until the budget holds, never one
/// drawn in frame `serial` nor `keep`, just landed.
fn evict(a: *Assets, serial: u64, keep: ?*Entry) void {
    while (a.kept > a.budget) {
        var oldest: ?*Entry = null;
        for (a.entries.values()) |e| if (e.media != null and e.used < serial and e != keep) {
            if (oldest == null or e.used < oldest.?.used) oldest = e;
        };
        const e = oldest orelse return;
        a.dropMedia(e);
    }
}

/// Waits until no job is running (a headless window's stepped clock:
/// what started lands in its next turn).
pub fn settle(a: *Assets) void {
    const io = a.io orelse return;
    while (true) {
        {
            a.mutex.lockUncancelable(io);
            defer a.mutex.unlock(io);
            for (a.jobs.items) |j| {
                if (!j.done) break;
            } else return;
        }
        io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
}

/// Whether jobs are in flight.
pub fn busy(a: *Assets) bool {
    const io = a.io orelse return false;
    a.mutex.lockUncancelable(io);
    defer a.mutex.unlock(io);
    return a.jobs.items.len > 0;
}

const testing = std.testing;
const png_bytes = @embedFile("../media/testdata/bmp/bgr24.png");
const other_png = @embedFile("../media/testdata/ico/bmp16.png"); // 16 × 16, beside 13 × 7

/// A scratch directory and paths in it, as the tests run (from the
/// project's root).
const Scratch = struct {
    tmp: testing.TmpDir,
    buf: [256]u8 = undefined,

    fn init() Scratch {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    fn path(s: *Scratch, name: []const u8) []const u8 {
        return std.fmt.bufPrint(&s.buf, ".zig-cache/tmp/{s}/{s}", .{ s.tmp.sub_path, name }) catch unreachable;
    }

    fn write(s: *Scratch, name: []const u8, data: []const u8) !void {
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }
};

/// Records what each frame of each window saw of asset "pic".
const Watcher = struct {
    seen: [16]std.meta.Tag(Asset) = undefined,
    windows: [16]u32 = undefined,
    sizes: [16]f32 = undefined,
    n: usize = 0,

    fn build(w: *Watcher, f: *Ui.Frame) !void {
        const a = f.asset("pic");
        if (w.n < w.seen.len) {
            w.seen[w.n] = a;
            w.windows[w.n] = @backingInt(f.window_id);
            w.sizes[w.n] = if (a == .ready) a.ready.size().w else 0;
            w.n += 1;
        }
    }
};

const Ui = @import("Ui.zig");
const Headless = @import("../platform/headless/Window.zig");

test "#880: a file asset loads off the frame thread: the first frame sees it loading, a later one built when it lands sees it ready" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("pic.png", png_bytes);
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try ui.assets.addFile("pic", sc.path("pic.png"));
    var w: Headless = try .open(testing.allocator, 100, 100, 1);
    defer w.close();
    var app: Watcher = .{};
    w.advance(1000); // a second of frames: the one after the landing shown
    try ui.run(testing.io, &w, &app, Watcher.build);
    try testing.expect(app.n >= 2);
    try testing.expectEqual(.loading, app.seen[0]);
    try testing.expectEqual(.ready, app.seen[app.n - 1]);
    const want = try @import("../media/png.zig").decode(testing.allocator, png_bytes, .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(@as(f32, @floatFromInt(want.width)), app.sizes[app.n - 1]);
}

test "review of #883: an asset drawn this frame, replaced or removed in it, keeps its media until the frame is over" {
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    try a.addBytes("x", other_png);
    const m = a.get("x", 5, 0).ready;
    const px = m.value.image.pixels;
    const kept = try testing.allocator.dupe(u32, px);
    defer testing.allocator.free(kept);
    try a.addCopy("x", png_bytes); // a paste over it, later in the frame
    try testing.expectEqualSlices(u32, kept, px);
    a.remove("x");
    try testing.expectEqualSlices(u32, kept, px);
    _ = a.poll(); // the next turn: freed
    try testing.expectEqual(0, a.retired.items.len);
}

test "#920 review: a file past the limit read off Linux gives its first bytes, not memory never written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "0123456789" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const path = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/f", .{dir}, 0);
    defer testing.allocator.free(path);
    const cut = (try readPortable(testing.allocator, testing.io, path, 4)).?;
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings("0123", cut);
    const whole = (try readPortable(testing.allocator, testing.io, path, 20)).?;
    defer testing.allocator.free(whole);
    try testing.expectEqualStrings("0123456789", whole);
}

test "#920 review: several assets drawn this frame, removed with no memory left, are kept to its end and freed then" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var a: Assets = .init(failing.allocator());
    defer a.deinit();
    const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t" };
    for (names) |n| try a.addBytes(n, other_png);
    for (names) |n| _ = a.get(n, 5, 0).ready;
    failing.fail_index = failing.alloc_index; // nothing more
    for (names) |n| a.remove(n);
    try testing.expectEqual(names.len, a.retired.items.len);
    _ = a.poll();
    try testing.expectEqual(0, a.retired.items.len);
}

test "review of #883: a copy past max_bytes isn't made: it fails TooLarge" {
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.opts.max_bytes = 10;
    try a.addCopy("x", png_bytes);
    try testing.expectEqual(Asset{ .failed = .{ .err = error.TooLarge } }, a.get("x", 1, 0));
}

test "#880: a missing file, a directory, a FIFO and one over the budget fail without blocking; an unknown name too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("pic.png", png_bytes);
    try sc.tmp.dir.createDir(testing.io, "dir", .default_dir);
    const fifo = try testing.allocator.dupeSentinel(u8, sc.path("fifo"), 0);
    defer testing.allocator.free(fifo);
    try testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.mknodat(std.os.linux.AT.FDCWD, fifo, std.os.linux.S.IFIFO | 0o600, 0)));
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.io = testing.io;
    try a.addFile("missing", sc.path("nothing.png"));
    try a.addFile("dir", sc.path("dir"));
    try a.addFile("fifo", fifo);
    try a.addFile("huge", sc.path("pic.png"));
    for ([_][]const u8{ "missing", "dir", "fifo" }) |n| try testing.expectEqual(.loading, a.get(n, 1, 0));
    a.opts.max_bytes = 16;
    try testing.expectEqual(.loading, a.get("huge", 1, 0));
    a.settle();
    for ([_][]const u8{ "missing", "dir", "fifo" }) |n| try testing.expectEqual(Asset{ .failed = .{ .err = error.Unreadable } }, a.get(n, 2, 0));
    try testing.expectEqual(Asset{ .failed = .{ .err = error.TooLarge, .kind = .png } }, a.get("huge", 2, 0));
    try testing.expectEqual(Asset{ .failed = .{ .err = error.UnknownAsset } }, a.get("nope", 2, 0));
}

test "#880: two windows share one asset, loaded once" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    try ui.assets.addBytes("pic", png_bytes);
    var w: Headless = try .open(testing.allocator, 100, 100, 1);
    defer w.close();
    var app: Watcher = .{};
    _ = try ui.openWindow(.{ .title = "Second", .width = 100, .height = 100 });
    w.advance(1000);
    try ui.run(testing.io, &w, &app, Watcher.build);
    var ready = [2]bool{ false, false };
    for (app.seen[0..app.n], app.windows[0..app.n]) |s, id| if (s == .ready) {
        ready[@min(id, 1)] = true;
    };
    try testing.expect(ready[0] and ready[1]);
    try testing.expectEqual(1, ui.assets.entries.count());
}

test "#880: past the budget the least recently drawn goes, never one drawn this frame; asked again, it loads again; one bigger than it all is refused" {
    var a: Assets = .init(testing.allocator);
    defer a.deinit(); // no io: decoded as asked
    for ([_][]const u8{ "a", "b", "c" }) |n| try a.addBytes(n, png_bytes);
    try testing.expect(a.get("a", 1, 0) == .ready);
    const one = a.kept;
    a.budget = 2 * one;
    try testing.expect(a.get("b", 2, 0) == .ready);
    try testing.expect(a.get("c", 3, 0) == .ready); // "a" goes
    try testing.expectEqual(null, a.entries.get("a").?.media);
    try testing.expect(a.entries.get("b").?.media != null);
    try testing.expectEqual(2 * one, a.kept);
    try testing.expect(a.get("a", 4, 0) == .ready); // back; "b" goes
    try testing.expectEqual(null, a.entries.get("b").?.media);
    // Two asked in one frame, only one fits: neither goes while drawn.
    a.budget = one;
    try testing.expect(a.get("b", 5, 0) == .ready);
    try testing.expect(a.get("c", 5, 0) == .ready);
    try testing.expect(a.entries.get("b").?.media != null and a.entries.get("c").?.media != null);
    a.budget = one - 1;
    try a.addBytes("big", png_bytes);
    try testing.expectEqual(Asset{ .failed = .{ .err = error.TooLarge, .kind = .png } }, a.get("big", 6, 0));
}

test "#880: a file changed on disk loads again once rechecked; one now broken keeps the old media" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("pic.png", png_bytes);
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.recheck_ms = 100;
    try a.addFile("pic", sc.path("pic.png"));
    const first = a.get("pic", 1, 0).ready.size();
    try sc.write("pic.png", other_png);
    try testing.expectEqual(first, a.get("pic", 2, 50).ready.size()); // not looked at yet
    const second = a.get("pic", 3, 200).ready.size();
    try testing.expectEqual(Media.Size{ .w = 13, .h = 7 }, first);
    try testing.expectEqual(Media.Size{ .w = 16, .h = 16 }, second);
    try sc.write("pic.png", "not a picture at all, and longer");
    try testing.expectEqual(second, a.get("pic", 4, 400).ready.size()); // the old kept
    a.remove("pic");
    try testing.expectEqual(Asset{ .failed = .{ .err = error.UnknownAsset } }, a.get("pic", 5, 500));
}

test "#880 review: within one frame an asset stays as first given, changed on disk or not" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("pic.png", png_bytes);
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.recheck_ms = 0;
    try a.addFile("pic", sc.path("pic.png"));
    const first = a.get("pic", 1, 0).ready;
    try sc.write("pic.png", other_png);
    try testing.expectEqual(first, a.get("pic", 1, 10).ready); // the same frame: kept
    try testing.expectEqual(Media.Size{ .w = 13, .h = 7 }, first.size());
    try testing.expectEqual(Media.Size{ .w = 16, .h = 16 }, a.get("pic", 2, 20).ready.size());

    // Loaded on `io`: a reload landing while frame 3 draws waits for
    // the next frame.
    a.io = testing.io;
    try sc.write("pic.png", png_bytes);
    const held = a.get("pic", 3, 30).ready; // starts the reload
    a.settle();
    try testing.expectEqual(Media.Size{ .w = 16, .h = 16 }, a.get("pic", 3, 30).ready.size());
    try testing.expectEqual(Media.Size{ .w = 16, .h = 16 }, held.size());
    try testing.expect(a.poll()); // between frames: it lands
    try testing.expectEqual(Media.Size{ .w = 13, .h = 7 }, a.get("pic", 4, 40).ready.size());
}

test "#880 review: a file's SVG costs at least the bytes read" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    const doc = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"><!--" ++ @as([9000]u8, @splat('x')) ++ "--><rect width=\"4\" height=\"4\"/></svg>";
    try sc.write("pic.svg", doc);
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    try a.addFile("pic", sc.path("pic.svg"));
    try testing.expect(a.get("pic", 1, 0) == .ready);
    try testing.expect(a.kept >= doc.len);
}

test "#880 review: removing an asset whose bytes are loading waits for the load, so the bytes may go" {
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.io = testing.io;
    const bytes = try testing.allocator.dupe(u8, png_bytes);
    try a.addBytes("pic", bytes);
    try testing.expectEqual(.loading, a.get("pic", 1, 0));
    a.remove("pic");
    for (a.jobs.items) |j| try testing.expect(j.done);
    testing.allocator.free(bytes);
    a.settle();
    _ = a.poll();
}

test "#880 review: deinit with loads landed on io and never polled frees each once" {
    var a: Assets = .init(testing.allocator);
    a.io = testing.io;
    try a.addBytes("pic", png_bytes);
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("pic.png", png_bytes);
    try a.addFile("file", sc.path("pic.png"));
    try testing.expectEqual(.loading, a.get("pic", 1, 0));
    try testing.expectEqual(.loading, a.get("file", 1, 0));
    a.settle();
    a.deinit();
}

test "#881: a built-in set registered whole, each under its declaration's name" {
    const set = struct {
        pub const logo: load.Embedded = .{ .name = "logo", .kind = .png, .bytes = png_bytes };
        pub const icon: load.Embedded = .{ .name = "icon", .kind = .png, .bytes = other_png };
        pub const unrelated = 3;
    };
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    try a.addEmbedded(set);
    try testing.expectEqual(2, a.entries.count());
    try testing.expectEqual(Media.Size{ .w = 13, .h = 7 }, a.get("logo", 1, 0).ready.size());
    try testing.expectEqual(Media.Size{ .w = 16, .h = 16 }, a.get("icon", 1, 0).ready.size());
}

test "#966: a TGA without its footer, embedded or a file, read by its name" {
    const old = @embedFile("../media/testdata/tga/old24.tga");
    const set = struct {
        pub const old_tga: load.Embedded = .{ .name = "old", .kind = .tga, .bytes = old };
    };
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("old.tga", old);
    try sc.write("old.bin", old);
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    try a.addEmbedded(set);
    try a.addFile("file", sc.path("old.tga"));
    try a.addFile("nameless", sc.path("old.bin"));
    try a.addBytes("bytes", old);
    try testing.expectEqual(Media.Size{ .w = 4, .h = 2 }, a.get("old", 1, 0).ready.size());
    try testing.expectEqual(Media.Size{ .w = 4, .h = 2 }, a.get("file", 1, 0).ready.size());
    try testing.expectEqual(error.Unsupported, a.get("nameless", 1, 0).failed.err);
    try testing.expectEqual(error.Unsupported, a.get("bytes", 1, 0).failed.err);
}

test "#880 review: a file too large for the budget isn't read again until it changes" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("pic.png", other_png);
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.recheck_ms = 0;
    a.budget = 100;
    try a.addFile("pic", sc.path("pic.png"));
    try testing.expectEqual(Asset{ .failed = .{ .err = error.TooLarge, .kind = .png } }, a.get("pic", 1, 0));
    const loads = a.loads;
    _ = a.get("pic", 2, 10);
    _ = a.get("pic", 3, 20);
    try testing.expectEqual(loads, a.loads);
}

test "#880 review: media past the budget is dropped once no frame draws it, without another load" {
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.budget = 1100; // 364 + 1024 together don't fit
    try a.addBytes("small", png_bytes);
    try a.addBytes("big", other_png);
    _ = a.get("small", 1, 0).ready;
    _ = a.get("big", 1, 0).ready; // both drawn in frame 1: both kept
    try testing.expect(a.kept > a.budget);
    _ = a.get("small", 2, 10).ready;
    _ = a.poll();
    try testing.expect(a.kept <= a.budget);
    try testing.expect(a.get("small", 3, 20) == .ready);
}

test "#880 review: a file is looked at again off the frame thread; unchanged, no frame is asked" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    try sc.write("pic.png", png_bytes);
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.io = testing.io;
    a.recheck_ms = 0;
    try a.addFile("pic", sc.path("pic.png"));
    try testing.expect(a.get("pic", 1, 0) == .loading);
    a.settle();
    try testing.expect(a.poll());
    try testing.expect(a.get("pic", 2, 10) == .ready); // looked at: a job does it
    try testing.expect(a.busy());
    a.settle();
    try testing.expect(!a.poll()); // unchanged: nothing to build a frame for
    try testing.expect(a.get("pic", 3, 20) == .ready);
    a.settle();
    _ = a.poll();
}

test "#880 review: a file missing at first is found once it's there, looked at off the frame thread" {
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    a.io = testing.io;
    a.recheck_ms = 0;
    try a.addFile("pic", sc.path("pic.png"));
    _ = a.get("pic", 1, 0);
    a.settle();
    try testing.expect(a.poll());
    try testing.expectEqual(Asset{ .failed = .{ .err = error.Unreadable } }, a.get("pic", 2, 10));
    a.settle();
    try testing.expect(!a.poll()); // still missing: no frame
    try sc.write("pic.png", png_bytes);
    _ = a.get("pic", 3, 20);
    a.settle();
    try testing.expect(a.poll());
    try testing.expect(a.get("pic", 4, 30) == .ready);
}

test "#920 review: off Linux's reader reads to the end, not to the size the file said it had" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // /proc's files say they're empty and aren't: as a file grown since.
    const got = (try readPortable(testing.allocator, testing.io, "/proc/self/status", 1 << 16)).?;
    defer testing.allocator.free(got);
    try testing.expect(std.mem.startsWith(u8, got, "Name:"));
    const cut = (try readPortable(testing.allocator, testing.io, "/proc/self/status", 3)).?;
    defer testing.allocator.free(cut);
    try testing.expectEqualStrings("Nam", cut);
}
