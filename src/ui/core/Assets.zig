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
//!
//! #1130: a source is a local file or an `http`/`https` URL, the same way
//! (`addSource`, `Frame.assetAt`). A URL is fetched through `Net` (its
//! own requests, never in `Frame.fetched`), decoded as a file is, and
//! kept in `cache_dir` when the app gives one: a later launch shows the
//! kept copy at once and asks the server only whether it changed
//! (`asset_cache.zig`); offline, the kept copy stays.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const load = @import("../media/load.zig");
const files = @import("../platform/wayland/files.zig");
const Waker = @import("wake.zig");
const Net = @import("../net/Net.zig");
const cache = @import("asset_cache.zig");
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
    /// #1130: a URL's server couldn't be reached or didn't answer in
    /// time (no connection, a timeout, a bad response).
    Network,
    /// #1130: a URL's server answered with an error (`Failure.status`).
    HttpStatus,
};

/// Why an asset isn't there, and the format its bytes said they are in
/// (#883: `media.sniff`; null when unread or none is known):
/// `Unsupported` with a kind is a file of that format zui doesn't read
/// (a CMYK JPEG, an encrypted PDF), without one a format it doesn't know.
pub const Failure = struct {
    err: Error,
    kind: ?load.Kind = null,
    /// `HttpStatus`'s: what the server answered (404).
    status: u16 = 0,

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
            error.Network => try w.writeAll("It couldn't be downloaded: the server can't be reached."),
            error.HttpStatus => try w.print("It couldn't be downloaded: the server answered {d}.", .{fl.status}),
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
/// #1130: what URL sources are fetched through (`Ui.net`, set by `run`);
/// null: a URL fails as `Network`.
net: ?*Net = null,
/// #1130: where URL sources are kept between launches (made, 0700, when
/// first written); null keeps nothing (each launch downloads again).
/// Borrowed: outlives the assets.
cache_dir: ?[]const u8 = null,
/// #1130: URLs fetched at once at most; more wait their turn.
max_fetches: u8 = 6,
fetching: u8 = 0,
/// The frame clock as last asked (`get`): requests' deadlines.
now_ms: u64 = 0,

/// How a URL source is fetched (#1130).
pub const UrlOptions = struct {
    timeouts: Net.Timeouts = .{},
    /// Tried again after a failure that may pass; null: once.
    retry: ?Net.Retry = .{ .attempts = 2 },
    /// Only hosts on the internet at large (`Net.Request.public_only`):
    /// for URLs from untrusted input (a document's images).
    public_only: bool = false,
    /// Kept in `cache_dir` (when there is one).
    cache: bool = true,
};

/// A URL source's state (#1130).
const Remote = struct {
    url: [:0]u8,
    opts: UrlOptions,
    /// Its request in flight (`Net.fetchOwn`).
    fetch: ?u32 = null,
    /// Waiting for a free fetch (`max_fetches`).
    queued: bool = false,
    /// The request in flight carried validators (a 304 may answer it).
    conditional: bool = false,
    /// The kept copy looked at for the media it shows (hit or miss).
    looked: bool = false,
    /// The kept copy's validators (owned) and when it stops being fresh.
    etag: []u8 = "",
    modified: []u8 = "",
    fresh_until: i64 = 0,
};

/// A download to decode and keep (#1130).
const Download = struct {
    url: [:0]u8,
    bytes: []u8,
    meta: cache.Meta,
    /// The meta's strings.
    text: []u8,
};

/// A file dialog's id, and the asset its file is added as (owned).
const Open = struct { id: u32, name: []u8 };

const Source = union(enum) {
    /// The app's: outlives the asset.
    bytes: []const u8,
    /// A copy (`addCopy`): freed with the asset.
    owned: []const u8,
    /// Owned.
    path: [:0]const u8,
    /// #1130: an `http`/`https` URL.
    url: *Remote,
    /// #1130, jobs only: a URL's kept copy read from the cache (the URL, owned).
    cached: [:0]u8,
    /// #1130, jobs only: a URL's body to decode and keep.
    download: Download,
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
    /// #1130: a cached job found nothing kept.
    miss: bool = false,
    /// #1130: the kept copy's or download's meta, its strings in
    /// `meta_text` (owned), and the time it was read.
    meta: cache.Meta = .{},
    meta_text: []u8 = "",
    now_s: i64 = 0,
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

/// #1130: an asset's name as logged: a URL's scheme, host and path, its
/// user, password, query and fragment left out (they may hold tokens).
const Redacted = struct {
    name: []const u8,

    pub fn format(r: Redacted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!isUrl(r.name)) return w.writeAll(r.name);
        const scheme_end = std.mem.indexOf(u8, r.name, "://").? + 3;
        const rest = r.name[scheme_end..];
        const cut = std.mem.indexOfAny(u8, rest, "?#") orelse rest.len;
        const auth_end = std.mem.indexOfScalar(u8, rest[0..cut], '/') orelse cut;
        const host_start = if (std.mem.lastIndexOfScalar(u8, rest[0..auth_end], '@')) |at| at + 1 else 0;
        try w.writeAll(r.name[0..scheme_end]);
        try w.writeAll(rest[host_start..cut]);
    }
};

/// #1130: whether `src` names a URL (`http:` or `https:`, any case)
/// rather than a file.
pub fn isUrl(src: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(src, "https://") or std.ascii.startsWithIgnoreCase(src, "http://");
}

/// #1130: adds `src`, a file path or an `http`/`https` URL, as asset
/// `name` (copied), replacing one by that name: local and remote media
/// the same way (a document's images, `Frame.assetAt`). Meant for
/// sources from content (a document's links), so a URL is fetched only
/// from the internet at large (`UrlOptions.public_only`): a host on this
/// machine or the local network is refused; `addUrl` for one the app
/// trusts. A path is read as given: resolve a document's relative paths
/// and refuse ones it shouldn't reach before asking.
pub fn addSource(a: *Assets, name: []const u8, src: []const u8) error{OutOfMemory}!void {
    if (isUrl(src)) return a.addUrl(name, src, .{ .public_only = true });
    if (isShare(src)) {
        // Refused before it's opened: a share or device path
        // (`\\server\share`, `//server`, `\\?\`) may hand the user's
        // credentials to another machine, or reach a device.
        try a.add(name, .{ .bytes = "" });
        a.entries.get(name).?.failed = .{ .err = error.Unreadable };
        return;
    }
    return a.addFile(name, src);
}

/// A path starting with two separators, either kind: a network share or
/// a device namespace; or with the NT namespace's `\??\`.
fn isShare(path: []const u8) bool {
    const sep = struct {
        fn is(c: u8) bool {
            return c == '/' or c == '\\';
        }
    }.is;
    if (path.len >= 2 and sep(path[0]) and sep(path[1])) return true;
    return path.len >= 4 and sep(path[0]) and path[1] == '?' and path[2] == '?' and sep(path[3]);
}

/// #1130: adds the media at `url` (copied) as asset `name`, replacing one
/// by that name: fetched through `Net` when first asked, kept in
/// `cache_dir`.
pub fn addUrl(a: *Assets, name: []const u8, url: []const u8, opts: UrlOptions) error{OutOfMemory}!void {
    const r = try a.gpa.create(Remote);
    errdefer a.gpa.destroy(r);
    r.* = .{ .url = try a.gpa.dupeSentinel(u8, url, 0), .opts = opts };
    errdefer a.gpa.free(r.url);
    try a.add(name, .{ .url = r });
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
    if (e.source == .bytes or e.source == .owned) a.waitFor(j);
    a.orphan(j);
    e.job = null;
}

fn freeEntry(a: *Assets, e: *Entry) void {
    a.detach(e);
    a.dropMedia(e);
    switch (e.source) {
        .bytes, .cached, .download => {},
        .owned => |b| a.gpa.free(b),
        .path => |p| a.gpa.free(p),
        .url => |r| {
            if (r.fetch) |id| {
                if (a.net) |n| n.discardOwn(id);
                a.fetching -= 1;
            }
            a.gpa.free(r.url);
            a.gpa.free(r.etag);
            a.gpa.free(r.modified);
            a.gpa.destroy(r);
        },
    }
    a.gpa.free(e.name);
    a.gpa.destroy(e);
}

fn dropMedia(a: *Assets, e: *Entry) void {
    if (e.source == .url) e.source.url.looked = false; // shown again from the cache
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
    switch (j.source) {
        .path => |p| a.gpa.free(p),
        .cached => |u| a.gpa.free(u),
        .download => |d| {
            a.gpa.free(d.url);
            a.gpa.free(d.bytes);
            a.gpa.free(d.text);
        },
        .bytes, .owned, .url => {},
    }
    a.gpa.free(j.meta_text);
    a.gpa.destroy(j);
}

/// Asset `name` for the frame numbered `serial` at `now_ms`: started
/// loading if it isn't, checked for changes if a file.
/// What it gives stays as it is until the frame ends: a load or reload
/// landing meanwhile waits for the next frame (`poll`).
pub fn get(a: *Assets, name: []const u8, serial: u64, now_ms: u64) Asset {
    a.serial = serial;
    a.now_ms = now_ms;
    _ = a.take(serial);
    const e = a.entries.get(name) orelse return .{ .failed = .{ .err = error.UnknownAsset } };
    const first = e.used != serial;
    defer e.used = serial;
    if (first and e.job == null and e.source == .path and (e.media != null or e.failed != null)) a.recheck(e, now_ms);
    if (e.media == null and e.failed == null and e.job == null and !fetchPending(e)) {
        e.checked_ms = now_ms; // read now: looked at again from here
        a.start(e) catch |err| {
            e.failed = .{ .err = err };
        };
    }
    if (first and e.job != null and a.io == null) _ = a.take(null); // decoded here: landed already
    if (e.media) |*m| return .{ .ready = m };
    if (e.failed) |fl| return .{ .failed = fl }; // until a look again finds it
    if (e.job != null or fetchPending(e)) return .loading;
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
    if (e.source == .url) return a.startUrl(e);
    return a.startJob(e, null);
}

/// A URL with a request in flight or waiting for one.
fn fetchPending(e: *const Entry) bool {
    return e.source == .url and (e.source.url.fetch != null or e.source.url.queued);
}

/// #1130: a URL's kept copy read first (shown at once), else fetched.
fn startUrl(a: *Assets, e: *Entry) error{OutOfMemory}!void {
    const r = e.source.url;
    if (!r.looked and r.opts.cache and a.cache_dir != null) return a.startJob(e, null);
    a.requestFetch(e);
}

/// #1130: asks for a URL's bytes, with the kept copy's validators when
/// it shows one (the server may answer 304), or queues it.
fn requestFetch(a: *Assets, e: *Entry) void {
    const r = e.source.url;
    if (r.fetch != null) return;
    if (a.fetching >= a.max_fetches) {
        r.queued = true;
        return;
    }
    r.queued = false;
    const net = a.net orelse {
        if (e.media == null) e.failed = .{ .err = error.Network };
        return;
    };
    var headers: [2]Net.Header = undefined;
    var n: usize = 0;
    if (e.media != null) {
        if (r.etag.len > 0) {
            headers[n] = .{ .name = "If-None-Match", .value = r.etag };
            n += 1;
        }
        if (r.modified.len > 0) {
            headers[n] = .{ .name = "If-Modified-Since", .value = r.modified };
            n += 1;
        }
    }
    const id = net.fetchOwn(.{
        .url = r.url,
        .headers = headers[0..n],
        .timeouts = r.opts.timeouts,
        .limits = .{ .body_bytes = a.opts.max_bytes },
        .retry = r.opts.retry,
        .public_only = r.opts.public_only,
    }, @intCast(@min(a.now_ms, std.math.maxInt(i64)))) catch |err| {
        log.info("asset {f}: not fetched ({t})", .{ Redacted{ .name = e.name }, err });
        if (e.media == null) e.failed = .{ .err = switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidUrl => error.Unreadable,
            else => error.Network,
        } };
        return;
    };
    r.fetch = id;
    r.conditional = n > 0;
    a.fetching += 1;
}

/// #1130: the answers to URL requests taken: decoded (kept), or a kept
/// copy confirmed (304), or failed; waiting ones started. Whether any
/// changed what an asset gives.
fn takeAnswers(a: *Assets) bool {
    const net = a.net orelse return false;
    var changed = false;
    var arena: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena.deinit();
    for (a.entries.values()) |e| {
        if (e.source != .url) continue;
        const r = e.source.url;
        const id = r.fetch orelse continue;
        const got = (net.takeOwn(id, arena.allocator()) catch continue) orelse continue;
        r.fetch = null;
        a.fetching -= 1;
        changed = a.answered(e, got.result) or changed;
    }
    for (a.entries.values()) |e| if (e.source == .url and e.source.url.queued and a.fetching < a.max_fetches) a.requestFetch(e);
    return changed;
}

/// One URL's answer; whether it changed what the asset gives.
fn answered(a: *Assets, e: *Entry, result: Net.Error!Net.Response) bool {
    const r = e.source.url;
    const resp = result catch |err| {
        log.info("asset {f}: {t}", .{ Redacted{ .name = e.name }, err });
        if (e.media != null) return false; // offline: the kept copy stays
        e.failed = .{ .err = switch (err) {
            error.TooLarge => error.TooLarge,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Network,
        } };
        return true;
    };
    if (resp.status == 304 and r.conditional) {
        if (e.media != null) return false; // the kept copy is current
        // Evicted meanwhile: asked again once, with no validators now; a
        // 304 to that is the server's error (below).
        r.queued = true;
        return false;
    }
    if (!resp.ok()) {
        log.info("asset {f}: the server answered {d}", .{ Redacted{ .name = e.name }, resp.status });
        if (e.media != null) return false;
        e.failed = .{ .err = error.HttpStatus, .status = resp.status };
        return true;
    }
    a.startDownload(e, r, resp) catch {
        if (e.media != null) return false;
        e.failed = .{ .err = error.OutOfMemory };
        return true;
    };
    return false;
}

/// A download decoded off the frame thread, and kept.
fn startDownload(a: *Assets, e: *Entry, r: *Remote, resp: Net.Response) error{OutOfMemory}!void {
    const now_s = if (a.io) |io| cache.nowSeconds(io) else 0;
    const m = cache.metaOf(resp.header("ETag"), resp.header("Last-Modified"), resp.header("Cache-Control"), now_s);
    const text = try std.mem.concat(a.gpa, u8, &.{ m.etag, m.modified });
    errdefer a.gpa.free(text);
    const bytes = try a.gpa.dupe(u8, resp.body);
    errdefer a.gpa.free(bytes);
    const url = try a.gpa.dupeSentinel(u8, r.url, 0);
    errdefer a.gpa.free(url);
    var meta = m;
    meta.etag = text[0..m.etag.len];
    meta.modified = text[m.etag.len..];
    if (!r.opts.cache) meta.store = false;
    const d: Download = .{ .url = url, .bytes = bytes, .meta = meta, .text = text };
    try a.launch(e, .{ .download = d }, null);
}

fn startCheck(a: *Assets, e: *Entry, was: ?Stamp) error{OutOfMemory}!void {
    return a.startJob(e, was);
}

/// `start`, but with `check` an unchanged file (or one still missing)
/// is left as it is.
fn startJob(a: *Assets, e: *Entry, check: ?(?Stamp)) error{OutOfMemory}!void {
    const source: Source = switch (e.source) {
        .bytes, .owned => |b| .{ .bytes = b },
        .path => |p| .{ .path = try a.gpa.dupeSentinel(u8, p, 0) },
        .url => |r| .{ .cached = try a.gpa.dupeSentinel(u8, r.url, 0) },
        .cached, .download => unreachable, // jobs' only
    };
    errdefer switch (source) {
        .path => |p| a.gpa.free(p),
        .cached => |u| a.gpa.free(u),
        else => {},
    };
    return a.launch(e, source, check);
}

/// A job for `source` (owned by the job once it's made).
fn launch(a: *Assets, e: *Entry, source: Source, check: ?(?Stamp)) error{OutOfMemory}!void {
    const j = try a.gpa.create(Job);
    errdefer a.gpa.destroy(j);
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
        log.info("asset {f}: no thread to load it on", .{Redacted{ .name = e.name }});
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
        .cached => |url| blk: {
            const io = a.fileIo();
            j.now_s = cache.nowSeconds(io);
            const dir = a.cache_dir orelse {
                j.miss = true;
                break :blk error.UnknownAsset;
            };
            const max: usize = @intCast(@min(a.opts.max_bytes, std.math.maxInt(usize) - 1));
            const kept = (cache.read(a.gpa, io, dir, url, max) catch break :blk error.OutOfMemory) orelse {
                j.miss = true;
                break :blk error.UnknownAsset;
            };
            defer a.gpa.free(kept.body);
            j.meta = kept.meta;
            j.meta_text = kept.text; // the meta's strings: freed with the job
            j.read_len = kept.body.len;
            j.kind = load.sniffNamed(kept.body, url);
            var o = a.opts;
            o.borrow = false;
            o.name = url;
            const m = load.load(a.gpa, kept.body, o);
            if (m) |_| {} else |_| j.miss = true; // a damaged copy: fetched again
            break :blk m;
        },
        .download => |d| blk: {
            j.read_len = d.bytes.len;
            j.kind = load.sniffNamed(d.bytes, d.url);
            var o = a.opts;
            o.borrow = false;
            o.name = d.url;
            const m = load.load(a.gpa, d.bytes, o);
            // Only what decodes is kept.
            if (m) |_| if (a.cache_dir) |dir| cache.write(a.gpa, a.fileIo(), dir, d.url, d.bytes, d.meta) else {} else |_| {}
            j.meta = d.meta;
            break :blk m;
        },
        .url => unreachable, // entries' only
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
    return a.pollAt(a.now_ms);
}

/// `poll` at the loop's clock `now_ms`: requests it starts (queued ones,
/// a cache's misses) timed from now, not the last frame that read one.
pub fn pollAt(a: *Assets, now_ms: u64) bool {
    a.now_ms = @max(a.now_ms, now_ms);
    a.freeRetired();
    var changed = a.take(null);
    changed = a.takeAnswers() or changed;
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
    if (e.source == .url) if (a.landUrl(e, j)) |changed| return changed;
    a.loads += 1;
    const m = j.result catch |err| {
        // A reload that failed keeps what it had; the file as it was
        // then isn't tried again until it changes.
        e.stamp = j.stamp;
        log.info("asset {f}: {t}", .{ Redacted{ .name = e.name }, err });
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
    if (e.source == .url) e.source.url.looked = true; // its copy shown
    e.media = m;
    e.failed = null;
    e.cost = cost;
    e.stamp = j.stamp;
    a.kept += cost;
    a.evict(a.serial, e);
    return true;
}

/// #1130: a URL's job landing: a miss fetched, a kept copy's validators
/// taken (and, stale, asked about); null: land its media as any asset's.
fn landUrl(a: *Assets, e: *Entry, j: *Job) ?bool {
    const r = e.source.url;
    if (j.source == .cached) {
        r.looked = true;
        if (j.miss) {
            a.requestFetch(e);
            return e.failed != null;
        }
    }
    // The validators of what it now shows.
    const etag = a.gpa.dupe(u8, j.meta.etag) catch return null;
    const modified = a.gpa.dupe(u8, j.meta.modified) catch {
        a.gpa.free(etag);
        return null;
    };
    a.gpa.free(r.etag);
    a.gpa.free(r.modified);
    r.etag = etag;
    r.modified = modified;
    r.fresh_until = j.meta.fresh_until;
    if (j.source == .cached and j.now_s >= r.fresh_until) {
        // Shown now, asked about: a 200 replaces it, a 304 keeps it.
        const changed = a.landMedia(e, j);
        a.requestFetch(e);
        return changed;
    }
    return null;
}

/// `land`'s media part, for a URL's kept copy shown before it's asked about.
fn landMedia(a: *Assets, e: *Entry, j: *Job) bool {
    a.loads += 1;
    const m = j.result catch return false;
    j.result = error.UnknownAsset; // taken
    const cost = costOf(&m, j);
    if (cost > a.budget) {
        var mm = m;
        mm.deinit(a.gpa);
        return false;
    }
    a.dropMedia(e);
    if (e.source == .url) e.source.url.looked = true; // its copy shown
    e.media = m;
    e.failed = null;
    e.cost = cost;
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
            .path, .url, .cached, .download => j.read_len,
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

// #1130: media from URLs.

const TestServer = @import("../net/test_server.zig");

/// A Ui whose assets and requests run on `testing.io` (no `run`), a fake
/// server, frames by hand.
const Remote1130 = struct {
    ui: Ui,
    server: TestServer,
    serial: u64 = 1,
    buf: [96]u8 = undefined,

    fn init(h: *Remote1130) !void {
        h.* = .{ .ui = Ui.init(testing.allocator), .server = try .start(testing.io) };
        h.ui.net.io = testing.io;
        h.ui.assets.io = testing.io;
        h.ui.assets.net = &h.ui.net;
    }

    fn deinit(h: *Remote1130) void {
        h.ui.deinit();
        h.server.stop();
    }

    fn url(h: *Remote1130, path: []const u8) []const u8 {
        return h.server.url(&h.buf, path);
    }

    fn get(h: *Remote1130, name: []const u8) Asset {
        h.serial += 1;
        return h.ui.assets.get(name, h.serial, 0);
    }

    /// Answers the next request with `head` and `body`; gives its head.
    fn serve(h: *Remote1130, head: []const u8, body: []const u8, got: []u8) ![]const u8 {
        const c = try h.server.accept();
        defer TestServer.done(c);
        const req = try c.readRequest();
        const n = @min(req.len, got.len);
        @memcpy(got[0..n], req[0..n]);
        var line: [64]u8 = undefined;
        try c.send(head);
        try c.send(try std.fmt.bufPrint(&line, "Content-Length: {d}\r\n\r\n", .{body.len}));
        try c.send(body);
        return got[0..n];
    }

    /// Polls until `name` stops loading (5 s is the test failing).
    fn settle(h: *Remote1130, name: []const u8) !Asset {
        for (0..5000) |_| {
            _ = h.ui.assets.poll();
            const a = h.get(name);
            if (a != .loading) return a;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimedOut;
    }
};

test "#1130: a URL asset is fetched off the frame thread and decoded: loading, then ready; `isUrl` tells URLs from paths" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Remote1130 = undefined;
    try h.init();
    defer h.deinit();
    try testing.expect(isUrl("HTTPS://x.org/a.png") and isUrl("http://x/a") and !isUrl("img/https.png") and !isUrl("/tmp/a.png"));
    // A source from content: this machine's server refused (public only).
    try h.ui.assets.addSource("local", h.url("/a.png"));
    try testing.expect(h.ui.assets.entries.get("local").?.source.url.opts.public_only);
    try h.ui.assets.addUrl("pic", h.url("/a.png"), .{});
    try testing.expect(h.get("pic") == .loading);
    var got: [1024]u8 = undefined;
    _ = try h.serve("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\n", png_bytes, &got);
    const a = try h.settle("pic");
    try testing.expectEqual(13, a.ready.size().w);
    try testing.expectEqual(0, h.ui.assets.fetching);
}

test "#1130: a source naming a network share or device is refused before it's opened; a Ui torn down with a URL's request unanswered" {
    var a: Assets = .init(testing.allocator);
    defer a.deinit();
    for ([_][]const u8{ "\\\\server\\share\\a.png", "//server/share/a.png", "\\\\?\\C:\\a.png", "/\\x", "\\??\\UNC\\server\\share\\a.png", "\\??\\C:\\a.png" }) |p| {
        try a.addSource("x", p);
        try testing.expectEqual(error.Unreadable, a.get("x", 1, 0).failed.err);
    }
    try testing.expect(!isShare("/tmp/a.png") and !isShare("img/a.png") and !isShare("C:\\a.png"));

    if (builtin.single_threaded) return;
    var h: Remote1130 = undefined;
    try h.init();
    try h.ui.assets.addUrl("pic", h.url("/slow.png"), .{});
    _ = h.get("pic");
    h.deinit(); // its request withdrawn from a live Net, nothing left
}

test "#1130: a URL logged without its user, password, query or fragment" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("https://example.org/a.png", try std.fmt.bufPrint(&buf, "{f}", .{Redacted{ .name = "https://me:secret@example.org/a.png?token=x#y" }}));
    try testing.expectEqualStrings("http://h", try std.fmt.bufPrint(&buf, "{f}", .{Redacted{ .name = "http://h?q" }}));
    try testing.expectEqualStrings("img/a.png", try std.fmt.bufPrint(&buf, "{f}", .{Redacted{ .name = "img/a.png" }}));
}

test "#1130: a URL the server refuses fails with its status in words; none reachable fails as Network; a body that isn't media, Unsupported" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Remote1130 = undefined;
    try h.init();
    defer h.deinit();
    try h.ui.assets.addUrl("gone", h.url("/gone.png"), .{ .retry = null });
    _ = h.get("gone");
    var got: [1024]u8 = undefined;
    _ = try h.serve("HTTP/1.1 404 Not Found\r\n", "", &got);
    const a = try h.settle("gone");
    try testing.expectEqual(error.HttpStatus, a.failed.err);
    try testing.expectEqual(404, a.failed.status);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("It couldn't be downloaded: the server answered 404.", try std.fmt.bufPrint(&buf, "{f}", .{a.failed}));

    try h.ui.assets.addUrl("text", h.url("/t"), .{ .retry = null });
    _ = h.get("text");
    _ = try h.serve("HTTP/1.1 200 OK\r\n", "hello", &got);
    try testing.expectEqual(error.Unsupported, (try h.settle("text")).failed.err);

    // No Net to fetch through.
    var a2: Assets = .init(testing.allocator);
    defer a2.deinit();
    try a2.addUrl("x", "https://example.org/x.png", .{});
    try testing.expectEqual(error.Network, a2.get("x", 1, 0).failed.err);
}

test "#1130: URLs fetched at most max_fetches at once; the next starts as one answers" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: Remote1130 = undefined;
    try h.init();
    defer h.deinit();
    h.ui.assets.max_fetches = 1;
    try h.ui.assets.addUrl("a", h.url("/a.png"), .{});
    var urlb: [96]u8 = undefined;
    try h.ui.assets.addUrl("b", h.server.url(&urlb, "/b.png"), .{});
    _ = h.get("a");
    try testing.expect(h.get("b") == .loading);
    try testing.expectEqual(1, h.ui.assets.fetching);
    try testing.expect(h.ui.assets.entries.get("b").?.source.url.queued);
    var got: [1024]u8 = undefined;
    const first = try h.serve("HTTP/1.1 200 OK\r\n", png_bytes, &got);
    try testing.expect(std.mem.indexOf(u8, first, "/a.png") != null);
    _ = try h.settle("a");
    const second = try h.serve("HTTP/1.1 200 OK\r\n", other_png, &got);
    try testing.expect(std.mem.indexOf(u8, second, "/b.png") != null);
    try testing.expectEqual(16, (try h.settle("b")).ready.size().w);
}

test "#1130: with a cache folder a URL is kept; the next launch shows the kept copy at once, asks with If-None-Match, and a 304 keeps it" {
    if (builtin.single_threaded or builtin.os.tag != .linux) return error.SkipZigTest;
    var sc: Scratch = .init();
    defer sc.tmp.cleanup();
    var dirbuf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dirbuf, "{s}", .{sc.path("cache")});
    var got: [1024]u8 = undefined;
    var h: Remote1130 = undefined;
    try h.init();
    defer h.deinit();
    h.ui.assets.cache_dir = dir;
    var url_buf: [96]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "{s}", .{h.url("/a.png")});
    try h.ui.assets.addUrl("pic", url, .{});
    _ = h.get("pic");
    // The cache looked in first (a miss), off the frame thread: landed,
    // it asks the server.
    h.ui.assets.settle();
    _ = h.ui.assets.poll();
    _ = try h.serve("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\n", png_bytes, &got);
    try testing.expect(try h.settle("pic") == .ready);
    h.ui.assets.settle(); // its copy written by the job that decoded it
    var kept = (try cache.read(testing.allocator, testing.io, dir, url, 1 << 20)).?;
    kept.deinit(testing.allocator);

    // The next launch: new assets, the same cache and server.
    h.ui.assets.deinit();
    h.ui.assets = .init(testing.allocator);
    h.ui.assets.io = testing.io;
    h.ui.assets.net = &h.ui.net;
    h.ui.assets.cache_dir = dir;
    try h.ui.assets.addUrl("pic", url, .{});
    _ = h.get("pic");
    // Ready from the cache before any server answers.
    const a = try h.settle("pic");
    try testing.expectEqual(13, a.ready.size().w);
    // It asks whether it changed (the kept copy had no max-age); 304 keeps it.
    const req = try h.serve("HTTP/1.1 304 Not Modified\r\n", "", &got);
    try testing.expect(std.ascii.findIgnoreCase(req, "If-None-Match: \"v1\"") != null);
    for (0..5000) |_| {
        _ = h.ui.assets.poll();
        if (h.ui.assets.fetching == 0) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    try testing.expect(h.get("pic") == .ready);
    try testing.expectEqual(1, h.ui.assets.loads); // this launch: the kept copy, nothing after
}
