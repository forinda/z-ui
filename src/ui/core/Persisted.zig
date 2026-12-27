// SPDX-License-Identifier: MIT

//! `zui.Persisted(T, spec)`: an app's state, a plain struct, kept in a
//! file in its data directory (`zui.paths`) and read back at the next
//! launch, typed, versioned and crash-safe.
//!
//! The file is JSON (RFC 8259, https://www.rfc-editor.org/rfc/rfc8259):
//! `{"version": N, "value": {...}}`, the value as `value.zig` writes it
//! (text strings, rows arrays, structs objects, enums by name). `T` is
//! version `spec.versions.len + 1`; `spec.versions` are the older
//! shapes, oldest first, and each next one (and `T`) has
//! `pub fn upgrade(gpa, old: *Prev) !Next`: an older file is read as its
//! shape and upgraded step by step. Its bytes are kept as
//! `<name>.v<old>` by the first save after (never over an earlier one).
//! A version 1 file with no `value` (and some other key) is read whole
//! as version 1's shape:
//! an app's own file from before, `{"version": 1, ...}` beside its
//! fields, upgraded as any other.
//!
//! The file is untrusted: at most `Options.max_bytes`, read without
//! blocking (a FIFO never waits), anything malformed, of the wrong
//! shape or failing its upgrade is a file that doesn't read. That file
//! is kept aside, renamed to `<name>.broken` (then `.broken-2` ... up
//! to `max_kept_aside`, never over an earlier one), and the state starts
//! from `T`'s defaults. A file that can't be kept aside, or can't be read
//! at all, or was written by a newer version of the app, makes the state
//! `read_only`: it is never written over. A missing file is the first
//! launch: the defaults.
//!
//! Saving writes a temporary file in the same directory, syncs it,
//! renames it over the old one and syncs the directory, so a crash
//! leaves the old file or the new one, never half of one. Changes are
//! batched: `changed` asks for a save `Options.save_delay_ms` after the
//! first change since the last save, `poll` makes it once that time
//! comes, `deinit` makes any still owed. `attach` hands the polling to
//! a `Ui`'s frame loop (#835): changes made in frames are saved on its
//! clock, `Frame.time_ms`, with no `poll` of the app's; the state is
//! written as JSON on the loop's thread and the file (its syncs and
//! rename) in a task on `run`'s `Io`, one at a time, so the frames never
//! wait for the disk.

const std = @import("std");
const builtin = @import("builtin");
const paths = @import("../platform/paths.zig");
const Assets = @import("Assets.zig");
const value_mod = @import("value.zig");
const Ui = @import("Ui.zig");
const log = std.log.scoped(.core);

/// The older shapes of an app's state.
pub const Spec = struct {
    /// Version 1's type, then version 2's... `T` is the next version.
    versions: []const type = &.{},
};

/// Budgets and the save's batching.
pub const Options = struct {
    /// A larger file doesn't read; a save that would be larger fails.
    max_bytes: usize = 1 << 20,
    /// How long after the first change a save comes.
    save_delay_ms: u32 = 1000,
    /// A file's most values (`max_values` by default): an app keeping
    /// a large `max_bytes` raises it with it.
    max_values: usize = max_values,
};

/// A file's deepest nesting of objects and arrays, and its most values
/// (each object, array, key, string, number, literal): past either it
/// doesn't read, before a tree is made of it.
pub const max_depth = 64;
pub const max_values = 1 << 16;

/// A file name's longest.
pub const max_name = 255;

/// How many files that didn't read are kept aside, each under a name of
/// its own.
pub const max_kept_aside = 9;

/// The name a file that didn't read went to (`<name>.broken`...).
pub const Aside = struct {
    buf: [max_name + ".broken-9".len]u8 = undefined,
    len: usize = 0,

    /// The name, in the state's directory.
    pub fn name(a: *const Aside) []const u8 {
        return a.buf[0..a.len];
    }
};

/// What was wrong with the file at `load`.
pub const Problem = union(enum) {
    /// It didn't read; it was renamed to this name, the state the
    /// defaults.
    kept_aside: Aside,
    /// It didn't read and couldn't be kept aside, or couldn't be read at
    /// all (not a regular file, no permission): `read_only`.
    unreadable,
    /// A newer version of the app wrote it (its version): `read_only`.
    too_new: u32,
};

/// Why `load` failed; nothing on disk changed.
pub const LoadError = error{
    OutOfMemory,
    /// The name is empty, past `max_name`, or not a plain file name.
    InvalidName,
};

/// Why `save` failed; the file on disk is as it was.
pub const SaveError = error{
    /// `read_only`: the file is never written over.
    ReadOnly,
    /// The state written is past `Options.max_bytes`.
    TooLarge,
    /// Text that isn't UTF-8, or an enum value without a name.
    InvalidValue,
    OutOfMemory,
} || std.Io.Dir.CreateDirPathOpenError || std.Io.Dir.CreateFileAtomicError ||
    std.Io.File.Writer.Error || std.Io.File.SyncError || std.Io.File.Atomic.ReplaceError ||
    std.Io.File.Atomic.LinkError;

/// Mode 0600 where files have modes; the default elsewhere (Windows).
const private_file: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode"))
    .fromMode(0o600)
else
    .default_file;

/// An app's state of type `T` (a struct whose fields all have defaults,
/// of what `value.zig` holds) kept in a file; see the file's header.
// ponytail: saves run on the caller's thread (an fsync each) unless
// attached inside `run`; `deinit` waits for a save in flight on the Io it
// was started on (free a state before that Io goes); two processes on
// one file aren't guarded (`Ui.singleInstance`); no maps or unions in `T`.
pub fn Persisted(comptime T: type, comptime spec: Spec) type {
    const shapes = spec.versions ++ [_]type{T};
    comptime {
        for (shapes, 0..) |S, k| {
            if (value_mod.kindOf(S) != .record) @compileError("zui.Persisted: a state is a struct, not " ++ @typeName(S));
            if (k > 0 and !@hasDecl(S, "upgrade"))
                @compileError("zui.Persisted: " ++ @typeName(S) ++ " needs `pub fn upgrade(gpa: std.mem.Allocator, old: *" ++
                    @typeName(shapes[k - 1]) ++ ") !" ++ @typeName(S) ++ "`");
        }
    }
    return struct {
        const Self = @This();

        /// This shape's version, written in the file.
        pub const version: u32 = shapes.len;

        /// The state: the app's to read and change (then `changed`).
        value: T,
        /// What was wrong with the file at `load`, if anything.
        problem: ?Problem = null,
        /// The file is never written over (`problem` says why).
        read_only: bool = false,
        /// The version the file was upgraded from at `load`.
        upgraded_from: ?u32 = null,
        /// Why the last save failed; null once one works.
        save_error: ?SaveError = null,

        gpa: std.mem.Allocator,
        io: std.Io,
        opts: Options,
        /// The directory and file name (owned); `dir` empty with `at`.
        dir: []u8,
        /// #1033: the app's open directory (`loadIn`), never closed here.
        at: ?std.Io.Dir = null,
        name: []u8,
        /// A change not saved yet.
        dirty: bool = false,
        /// When the save owed is due (ms, the caller's clock).
        due_at: ?i64 = null,
        /// An upgraded file's bytes, kept as `<name>.v<upgraded_from>`
        /// by the first save.
        old: ?[]u8 = null,
        /// The loop polling it (`attach`).
        ui: ?*Ui = null,
        /// The save in flight on the loop's `Io` (attached), its task in
        /// `group`; taken by `poll` once `landed`.
        saving: ?*Saving = null,
        group: std.Io.Group = .init,

        /// The state in `dir`/`name` (both copied): the defaults when
        /// there's no file; see the file's header for one that doesn't
        /// read. Free with `deinit`.
        pub fn load(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8, opts: Options) LoadError!Self {
            return loadWhere(gpa, io, .{ .path = dir }, name, opts);
        }

        fn loadWhere(gpa: std.mem.Allocator, io: std.Io, at: Where, name: []const u8, opts: Options) LoadError!Self {
            if (!validName(name)) return error.InvalidName;
            const d = try gpa.dupe(u8, switch (at) {
                .path => |x| x,
                .dir => "",
            });
            errdefer gpa.free(d);
            const n = try gpa.dupe(u8, name);
            errdefer gpa.free(n);
            // The defaults copied: a text default may be static bytes.
            var p: Self = .{ .value = try value_mod.dupeValue(gpa, T, .{}), .gpa = gpa, .io = io, .opts = opts, .dir = d, .name = n, .at = switch (at) {
                .path => null,
                .dir => |x| x,
            } };
            errdefer value_mod.freeValue(gpa, T, &p.value);
            const path = try std.fs.path.joinZ(gpa, &.{ d, name });
            defer gpa.free(path);
            const in: std.Io.Dir = p.at orelse std.Io.Dir.cwd();
            const bytes = (if (p.at) |x| try Assets.readIn(gpa, io, x, name, opts.max_bytes +| 1) else try Assets.readWhole(gpa, io, path, opts.max_bytes +| 1)) orelse {
                // None, or not one to read (a FIFO, a directory, no
                // permission): that one is never written over.
                _ = in.statFile(io, if (p.at != null) name else path, .{}) catch |e| switch (e) {
                    error.FileNotFound => return p,
                    else => {},
                };
                log.info("state file can't be read, kept read only", .{});
                p.problem = .unreadable;
                p.read_only = true;
                return p;
            };
            var keep = false;
            defer if (!keep) gpa.free(bytes);
            switch (try read(gpa, bytes, opts.max_bytes, opts.max_values)) {
                .ok => |r| {
                    value_mod.freeValue(gpa, T, &p.value);
                    p.value = r.value;
                    if (r.from != version) {
                        p.upgraded_from = r.from;
                        p.old = bytes;
                        keep = true;
                    }
                },
                .too_new => |v| {
                    log.info("state file from a newer version ({d}), kept read only", .{v});
                    p.problem = .{ .too_new = v };
                    p.read_only = true;
                },
                .broken => {
                    var aside: Aside = .{};
                    if (keepAside(io, p.where(), name, &aside)) {
                        log.info("state file doesn't read, kept aside", .{});
                        p.problem = .{ .kept_aside = aside };
                    } else |e| {
                        log.info("state file doesn't read and can't be kept aside ({t}), kept read only", .{e});
                        p.problem = .unreadable;
                        p.read_only = true;
                    }
                },
            }
            return p;
        }

        /// #1033: the state in `name` within `dir`, a directory the app
        /// opened and keeps open (`Persisted` never closes it): every read,
        /// keep-aside rename, temporary file, rename and sync goes through
        /// it, so a check the app made on it holds through every save.
        pub fn loadIn(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8, opts: Options) LoadError!Self {
            return loadWhere(gpa, io, .{ .dir = dir }, name, opts);
        }

        /// Where the file is: by path (`load`) or in a directory the app
        /// keeps open (`loadIn`).
        fn where(p: *const Self) Where {
            return if (p.at) |d| .{ .dir = d } else .{ .path = p.dir };
        }

        /// Frees the state, saving it first if a change wasn't (a failure
        /// logged).
        pub fn deinit(p: *Self) void {
            if (p.ui) |u| u.removePoller(p);
            if (p.saving) |sv| {
                p.group.await(sv.io) catch {};
                p.land(sv);
            }
            if (p.dirty and !p.read_only) p.save() catch |e| log.warn("state not saved: {t}", .{e});
            value_mod.freeValue(p.gpa, T, &p.value);
            if (p.old) |o| p.gpa.free(o);
            p.gpa.free(p.dir);
            p.gpa.free(p.name);
            p.* = undefined;
        }

        /// Says `value` changed at `now_ms` (any clock the caller keeps,
        /// in ms): a save is owed `Options.save_delay_ms` after the first
        /// change since the last save, later ones not moving it.
        pub fn changed(p: *Self, now_ms: i64) void {
            if (p.read_only) return;
            p.dirty = true;
            if (p.due_at == null) p.due_at = now_ms +| p.opts.save_delay_ms;
        }

        /// Saves when the save owed is due at `now_ms` (a failure kept in
        /// `save_error`, tried again at the next `changed`); the time the
        /// next is due, or null when none is owed.
        pub fn poll(p: *Self, now_ms: i64) ?i64 {
            if (p.saving) |sv| {
                // In flight: its landing wakes the loop to look again.
                if (!sv.landed.load(.acquire)) return null;
                p.group.await(sv.io) catch {};
                p.land(sv);
            }
            const at = p.due_at orelse return null;
            if (now_ms < at) return at;
            const u = p.ui orelse {
                p.save() catch {};
                return null;
            };
            const io = u.running_io orelse {
                p.save() catch {};
                return null;
            };
            p.start(u, io);
            return null;
        }

        /// A save in flight: the bytes to write, what came of it.
        const Saving = struct {
            io: std.Io,
            waker: *@import("wake.zig"),
            bytes: []u8,
            /// The upgraded file's bytes, null once kept (`write`).
            old: ?[]u8,
            result: SaveError!void = {},
            landed: std.atomic.Value(bool) = .init(false),
        };

        /// Starts a save on `io` (the loop's): the JSON made here, the
        /// file written by a task. A failure to start is a save's failure.
        fn start(p: *Self, u: *Ui, io: std.Io) void {
            p.due_at = null;
            if (p.read_only) return;
            const bytes = p.serialize() catch |e| return p.failed(e);
            const sv = p.gpa.create(Saving) catch {
                p.gpa.free(bytes);
                return p.failed(error.OutOfMemory);
            };
            sv.* = .{ .io = io, .waker = &u.waker, .bytes = bytes, .old = p.old };
            p.old = null;
            p.dirty = false; // a change from now on is the next save's
            u.waker.begin();
            p.group.concurrent(io, saveTask, .{ p, sv }) catch {
                saveTask(p, sv); // no task to run it on: here, then
                p.land(sv);
                return;
            };
            p.saving = sv;
        }

        fn saveTask(p: *Self, sv: *Saving) void {
            sv.result = writeBytes(sv.io, p.where(), p.name, p.upgraded_from, sv.bytes, &sv.old, p.gpa);
            const waker = sv.waker; // `sv` may be gone once landed
            sv.landed.store(true, .release);
            waker.nudge();
            waker.done(false);
        }

        /// A save that came back: its error kept, the change still owed.
        fn land(p: *Self, sv: *Saving) void {
            p.saving = null;
            p.old = sv.old;
            if (sv.result) |_| {
                p.save_error = null;
            } else |e| p.failed(e);
            p.gpa.free(sv.bytes);
            p.gpa.destroy(sv);
        }

        fn failed(p: *Self, e: SaveError) void {
            log.warn("state not saved: {t}", .{e});
            p.save_error = e;
            p.dirty = true; // tried again at the next `changed`
        }

        /// Has `ui`'s frame loop `poll` it each turn on its thread, so a
        /// `changed` at `Frame.time_ms` is saved on time (#835), until
        /// `deinit`. Keep it at one address from now on, and call
        /// `changed` on the loop's thread. Once.
        pub fn attach(p: *Self, ui: *Ui) error{OutOfMemory}!void {
            std.debug.assert(p.ui == null);
            try ui.addPoller(.{ .ctx = p, .poll = pollErased });
            p.ui = ui;
        }

        fn pollErased(ctx: *anyopaque, now_ms: i64) ?i64 {
            const p: *Self = @ptrCast(@alignCast(ctx));
            return p.poll(now_ms);
        }

        /// Saves now (see the file's header); the file as it was on an
        /// error, which is also kept in `save_error`.
        pub fn save(p: *Self) SaveError!void {
            // One in flight lands first: never over this one after.
            if (p.saving) |sv| {
                p.group.await(sv.io) catch {};
                p.land(sv);
            }
            p.due_at = null;
            if (p.read_only) return error.ReadOnly;
            write(p) catch |e| {
                log.warn("state not saved: {t}", .{e});
                p.save_error = e;
                return e;
            };
            p.save_error = null;
            p.dirty = false;
        }

        fn write(p: *Self) SaveError!void {
            const bytes = try p.serialize();
            defer p.gpa.free(bytes);
            try writeBytes(p.io, p.where(), p.name, p.upgraded_from, bytes, &p.old, p.gpa);
        }

        /// The file's bytes (owned), within `Options.max_bytes`, `max_depth` and `Options.max_values`.
        fn serialize(p: *const Self) SaveError![]u8 {
            var out: std.Io.Writer.Allocating = .init(p.gpa);
            defer out.deinit();
            var w: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
            writeFile(&w, &p.value) catch |e| return switch (e) {
                error.WriteFailed => error.OutOfMemory,
                error.InvalidValue => error.InvalidValue,
            };
            out.writer.writeByte('\n') catch return error.OutOfMemory;
            if (out.written().len > p.opts.max_bytes) return error.TooLarge;
            // What its own load would refuse is never written over a good file.
            if (!bounded(out.written(), p.opts.max_values)) return error.TooLarge;
            return out.toOwnedSlice() catch error.OutOfMemory;
        }

        fn writeFile(w: *std.json.Stringify, v: *const T) value_mod.WriteError!void {
            try w.beginObject();
            try w.objectField("version");
            try w.write(version);
            try w.objectField("value");
            try value_mod.toJson(T, v, w);
            try w.endObject();
        }

        /// What `bytes` (a file's) hold.
        const Read = union(enum) {
            ok: struct { value: T, from: u32 },
            too_new: u32,
            broken,
        };

        /// `bytes` read (untrusted): its version's shape upgraded to `T`.
        fn read(gpa: std.mem.Allocator, bytes: []const u8, max: usize, values: usize) error{OutOfMemory}!Read {
            if (bytes.len > max) return .broken;
            if (!bounded(bytes, values)) return .broken;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            // Duplicate keys are an error (std.json's default).
            const j = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes, .{}) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .broken,
            };
            const obj = switch (j) {
                .object => |o| o,
                else => return .broken,
            };
            const v: u32 = switch (obj.get("version") orelse return .broken) {
                .integer => |n| std.math.cast(u32, n) orelse return .broken,
                else => return .broken,
            };
            if (v == 0) return .broken;
            if (v > version) return .{ .too_new = v };
            // #1004: a version 1 file with no `value` is an app's own
            // from before it kept its state here (`{"version": 1, ...}`
            // beside its fields): read whole as version 1's shape, the
            // `version` key passed over as unknown; one with nothing
            // beside it says nothing.
            const jv = obj.get("value") orelse if (v == 1 and obj.count() > 1) j else return .broken;
            inline for (shapes, 1..) |S, k| if (v == k) {
                var old = value_mod.fromJson(gpa, S, jv) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Malformed => return .broken,
                };
                const up = upgrade(gpa, k - 1, &old) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.UpgradeFailed => return .broken,
                };
                return .{ .ok = .{ .value = up, .from = v } };
            };
            unreachable; // 1 ≤ v ≤ version
        }

        /// `old`, of shape `k`, upgraded to `T` step by step, each shape
        /// freed once the next is made (what an upgrade took from it left
        /// empty).
        fn upgrade(gpa: std.mem.Allocator, comptime k: usize, old: *shapes[k]) error{ OutOfMemory, UpgradeFailed }!T {
            if (k == shapes.len - 1) return old.*;
            defer value_mod.freeValue(gpa, shapes[k], old);
            var next = shapes[k + 1].upgrade(gpa, old) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                log.info("state upgrade to version {d} failed: {t}", .{ k + 2, e });
                return error.UpgradeFailed;
            };
            return upgrade(gpa, k + 1, &next);
        }
    };
}

/// Writes `bytes` as `dir`/`name` (see the file's header): a temporary
/// file synced, renamed over it, the directory synced. `old.*`, an
/// upgraded file's bytes, first kept as `<name>.v<from>` (never over an
/// earlier one), then freed and null. Any thread: it reads only what it's
/// given.
fn writeBytes(io: std.Io, at: Where, name: []const u8, from: ?u32, bytes: []const u8, old: *?[]u8, gpa: std.mem.Allocator) SaveError!void {
    const d = switch (at) {
        .path => |dir| try std.Io.Dir.cwd().createDirPathOpen(io, dir, .{ .permissions = paths.private_dir }),
        .dir => |x| x,
    };
    defer if (at == .path) d.close(io);
    if (old.*) |o| {
        var b: [max_name + 16]u8 = undefined;
        const kept = std.fmt.bufPrint(&b, "{s}.v{d}", .{ name, from.? }) catch unreachable;
        var file = try d.createFileAtomic(io, kept, .{ .permissions = private_file });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, o);
        try file.file.sync(io);
        file.link(io) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        gpa.free(o);
        old.* = null;
    }
    var file = try d.createFileAtomic(io, name, .{ .permissions = private_file, .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
    syncDir(io, d);
}

/// Whether `bytes` (untrusted) stay within `max_depth` and `limit` values:
/// a scan with no tree, so a file of brackets costs a bit a level. JSON
/// that doesn't scan is false too.
fn bounded(bytes: []const u8, limit: usize) bool {
    // The scanner's stack (a bit a level) in a buffer of its own: past
    // it is past `max_depth` anyway, and nothing here can run out.
    var stack: [256]u8 = undefined; // a first growth is 65 bytes: 520 levels
    var fixed: std.heap.FixedBufferAllocator = .init(&stack);
    var sc: std.json.Scanner = .initCompleteInput(fixed.allocator(), bytes);
    var values: usize = 0;
    while (true) {
        const tok = sc.next() catch return false;
        switch (tok) {
            .end_of_document => return true,
            .object_begin, .array_begin => if (sc.stackHeight() > max_depth) return false,
            .string, .number, .true, .false, .null => {},
            else => continue, // ends and pieces of one value
        }
        values += 1;
        if (values > limit) return false;
    }
}

/// Renames `name` in `dir`, a file that doesn't read, to the first of
/// its `.broken` names not taken (never over an earlier one), named in
/// `aside`. Every name taken is `error.PathAlreadyExists`.
fn keepAside(io: std.Io, at: Where, name: []const u8, aside: *Aside) !void {
    const d = switch (at) {
        .path => |dir| try std.Io.Dir.cwd().openDir(io, dir, .{}),
        .dir => |x| x,
    };
    defer if (at == .path) d.close(io);
    for (1..max_kept_aside + 1) |k| {
        const to = if (k == 1)
            std.fmt.bufPrint(&aside.buf, "{s}.broken", .{name}) catch unreachable
        else
            std.fmt.bufPrint(&aside.buf, "{s}.broken-{d}", .{ name, k }) catch unreachable;
        std.Io.Dir.renamePreserve(d, name, d, to, io) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return e,
        };
        aside.len = to.len;
        return;
    }
    return error.PathAlreadyExists;
}

/// Where a state file is (#1033).
const Where = union(enum) { path: []const u8, dir: std.Io.Dir };

/// Makes a rename in `d` last: POSIX's file sync doesn't cover its name.
/// Windows can't sync a directory.
// ponytail: a directory made by the save isn't synced in its parent; a
// crash then may lose the first save.
fn syncDir(io: std.Io, d: std.Io.Dir) void {
    if (builtin.os.tag == .windows) return;
    // A handle that can be synced (`d`'s may be a path only).
    var sd = d.openDir(io, ".", .{ .iterate = true }) catch return;
    defer sd.close(io);
    (std.Io.File{ .handle = sd.handle, .flags = .{ .nonblocking = false } }).sync(io) catch {};
}

/// Whether `name` is a plain file name: not empty, ≤ `max_name`, not
/// `.` or `..`, no separators or NUL.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\\\x00") == null;
}

const testing = std.testing;

test "#1033: state loaded on an opened directory is read and saved there, even after its path became a link elsewhere" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t = Tmp.init();
    defer t.tmp.cleanup();
    try t.put("state.json", "{\"version\": 1, \"value\": {\"zoom\": 2}}");
    var d = try t.tmp.dir.openDir(testing.io, "data", .{});
    defer d.close(testing.io);
    var p = try Plain.loadIn(testing.allocator, testing.io, d, "state.json", .{});
    defer p.deinit();
    try testing.expectEqual(@as(f64, 2), p.value.zoom);
    // The path swapped for a link to another folder while it's open.
    try t.tmp.dir.createDirPath(testing.io, "elsewhere");
    try t.tmp.dir.rename("data", t.tmp.dir, "moved", testing.io);
    try t.tmp.dir.symLink(testing.io, "elsewhere", "data", .{ .is_directory = true });
    p.value.zoom = 3;
    try p.save();
    // Written into the directory it opened, nothing through the link.
    var e = try t.tmp.dir.openDir(testing.io, "elsewhere", .{ .iterate = true });
    defer e.close(testing.io);
    var it = e.iterate();
    try testing.expect((try it.next(testing.io)) == null);
    const got = try t.tmp.dir.readFileAlloc(testing.io, "moved/state.json", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(got);
    try testing.expect(std.mem.indexOf(u8, got, "\"zoom\": 3") != null);
}

test "#1033: a broken file in an opened directory is kept aside there; out of memory leaks nothing" {
    var t = Tmp.init();
    defer t.tmp.cleanup();
    try t.put("state.json", "not json");
    var d = try t.tmp.dir.openDir(testing.io, "data", .{});
    defer d.close(testing.io);
    var p = try Plain.loadIn(testing.allocator, testing.io, d, "state.json", .{});
    p.deinit();
    try t.expectNoFile("state.json");
    const kept = (try t.get("state.json.broken")) orelse return error.TestExpectedFile;
    testing.allocator.free(kept);
    try t.put("state.json", "{\"version\": 1, \"value\": {\"zoom\": 2}}");
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn go(gpa: std.mem.Allocator, dir: std.Io.Dir) !void {
            var q = try Plain.loadIn(gpa, testing.io, dir, "state.json", .{});
            q.deinit();
        }
    }.go, .{d});
}

const Item = struct { text: std.ArrayList(u8) = .empty, done: bool = false };
/// The tests' state at version 1.
const State = struct {
    title: std.ArrayList(u8) = .empty,
    items: std.ArrayList(Item) = .empty,
    zoom: f64 = 1,
    sort: enum { name, date } = .name,
    limit: ?u32 = null,
};
const Plain = Persisted(State, .{});

const V1 = struct { name: std.ArrayList(u8) = .empty, count: u32 = 0 };
const V2 = struct {
    title: std.ArrayList(u8) = .empty,
    count: u64 = 0,
    done: bool = false,

    pub fn upgrade(gpa: std.mem.Allocator, old: *V1) !V2 {
        _ = gpa;
        if (old.count == 13) return error.Unlucky;
        const title = old.name;
        old.name = .empty;
        return .{ .title = title, .count = old.count };
    }
};
const V3 = struct {
    title: std.ArrayList(u8) = .empty,
    total: u64 = 0,
    tags: std.ArrayList(std.ArrayList(u8)) = .empty,

    pub fn upgrade(gpa: std.mem.Allocator, old: *V2) !V3 {
        var tags: std.ArrayList(std.ArrayList(u8)) = .empty;
        errdefer value_mod.freeValue(gpa, @TypeOf(tags), &tags);
        if (old.done) {
            try tags.append(gpa, .empty);
            try tags.items[0].appendSlice(gpa, "done");
        }
        const title = old.title;
        old.title = .empty;
        return .{ .title = title, .total = old.count * 10, .tags = tags };
    }
};

/// A test's own directory: `path` for `load`, `dir` to look in.
const Tmp = struct {
    tmp: testing.TmpDir,
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn init() Tmp {
        var t: Tmp = .{ .tmp = testing.tmpDir(.{}) };
        t.len = (std.fmt.bufPrint(&t.buf, ".zig-cache/tmp/{s}/data", .{t.tmp.sub_path}) catch unreachable).len;
        t.tmp.dir.createDirPath(testing.io, "data") catch unreachable;
        return t;
    }
    fn path(t: *const Tmp) []const u8 {
        return t.buf[0..t.len];
    }
    fn put(t: *Tmp, name: []const u8, bytes: []const u8) !void {
        var b: [300]u8 = undefined;
        try t.tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&b, "data/{s}", .{name}), .data = bytes });
    }
    /// A file's bytes (the caller frees), or null when there's none.
    fn get(t: *Tmp, name: []const u8) !?[]u8 {
        var b: [300]u8 = undefined;
        return t.tmp.dir.readFileAlloc(testing.io, try std.fmt.bufPrint(&b, "data/{s}", .{name}), testing.allocator, .limited(1 << 22)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }
    fn expectFile(t: *Tmp, name: []const u8, want: []const u8) !void {
        const got = (try t.get(name)) orelse return error.TestExpectedFile;
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
    fn expectNoFile(t: *Tmp, name: []const u8) !void {
        if (try t.get(name)) |got| {
            testing.allocator.free(got);
            return error.TestUnexpectedFile;
        }
    }
    /// How many entries the data directory holds.
    fn count(t: *Tmp) !usize {
        var d = try t.tmp.dir.openDir(testing.io, "data", .{ .iterate = true });
        defer d.close(testing.io);
        var it = d.iterate();
        var n: usize = 0;
        while (try it.next(testing.io)) |_| n += 1;
        return n;
    }
    fn deinit(t: *Tmp) void {
        t.tmp.cleanup();
    }
};

test "#838 Persisted: no file is the defaults, and loading writes nothing" {
    var t: Tmp = .init();
    defer t.deinit();
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
    defer p.deinit();
    try testing.expectEqual(null, p.problem);
    try testing.expect(!p.read_only);
    try testing.expectEqual(@as(f64, 1), p.value.zoom);
    try testing.expectEqual(0, try t.count());
}

test "review of #997: a default of text over static bytes is copied, so the state owns what it frees" {
    const untitled = "Untitled";
    const S = struct { title: std.ArrayList(u8) = .{ .items = @constCast(untitled), .capacity = untitled.len, .pointer_stability = .{} } };
    var t: Tmp = .init();
    defer t.deinit();
    inline for (.{ false, true }) |broken| {
        if (broken) try t.put("state.json", "{");
        var p = try Persisted(S, .{}).load(testing.allocator, testing.io, t.path(), "state.json", .{});
        defer p.deinit();
        if (p.value.title.items.ptr == untitled.ptr) {
            p.value.title = .empty; // not ours to free
            return error.TestExpectedCopy;
        }
        try testing.expectEqualStrings("Untitled", p.value.title.items);
        try p.value.title.appendSlice(testing.allocator, "!");
        p.dirty = false;
    }
}

test "#838 Persisted: a state saved is the state loaded, the file versioned" {
    var t: Tmp = .init();
    defer t.deinit();
    {
        var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
        defer p.deinit();
        try p.value.title.appendSlice(testing.allocator, "Shopping");
        try p.value.items.append(testing.allocator, .{ .done = true });
        try p.value.items.items[0].text.appendSlice(testing.allocator, "milk");
        p.value.zoom = std.math.inf(f64);
        p.value.sort = .date;
        p.value.limit = 3;
        try p.save();
        try testing.expectEqual(null, p.save_error);
    }
    const bytes = (try t.get("state.json")).?;
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "{\n  \"version\": 1,"));
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
    defer p.deinit();
    try testing.expectEqual(null, p.problem);
    try testing.expectEqualStrings("Shopping", p.value.title.items);
    try testing.expectEqualStrings("milk", p.value.items.items[0].text.items);
    try testing.expect(p.value.items.items[0].done);
    try testing.expect(std.math.isPositiveInf(p.value.zoom));
    try testing.expectEqual(.date, p.value.sort);
    try testing.expectEqual(@as(?u32, 3), p.value.limit);
    // Nothing but the file: no temporary one left.
    try testing.expectEqual(1, try t.count());
}

test "#838 Persisted: changes within the delay are one save, when the first change's delay is up" {
    var t: Tmp = .init();
    defer t.deinit();
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .save_delay_ms = 1000 });
    defer p.deinit();
    try testing.expectEqual(null, p.poll(0));
    p.value.zoom = 2;
    p.changed(100);
    p.value.zoom = 3;
    p.changed(600);
    p.value.zoom = 4;
    p.changed(1050);
    try testing.expectEqual(@as(?i64, 1100), p.poll(1099));
    try t.expectNoFile("state.json");
    try testing.expectEqual(null, p.poll(1100));
    const bytes = (try t.get("state.json")).?;
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"zoom\": 4") != null);
    // Saved: nothing owed.
    try t.put("state.json", "mine");
    try testing.expectEqual(null, p.poll(5000));
    try t.expectFile("state.json", "mine");
}

test "#835 Persisted: attached, a change made in a frame is saved by the loop when its delay is up (headless)" {
    const Headless = @import("../platform/headless/Window.zig");
    var t: Tmp = .init();
    defer t.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .save_delay_ms = 1000 });
    defer p.deinit();
    try p.attach(&ui);
    const App = struct {
        p: *Plain,
        frames: u32 = 0,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            app.frames += 1;
            if (app.frames != 1) return;
            app.p.value.zoom = 5;
            app.p.changed(f.time_ms);
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(5000);
    var app: App = .{ .p = &p };
    try ui.run(testing.io, &win, &app, App.build);
    // Saved while the loop ran (not by deinit), nothing owed after.
    try testing.expect(!p.dirty);
    const bytes = (try t.get("state.json")).?;
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"zoom\": 5") != null);
}

test "#838 Persisted: deinit saves a change still owed" {
    var t: Tmp = .init();
    defer t.deinit();
    {
        var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
        defer p.deinit();
        p.value.zoom = 7;
        p.changed(0);
    }
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
    defer p.deinit();
    try testing.expectEqual(@as(f64, 7), p.value.zoom);
}

test "#838 Persisted: a temporary file left by a crash is ignored, a failed save leaves the old file and is tried again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t: Tmp = .init();
    defer t.deinit();
    try t.put("state.json", "{\"version\":1,\"value\":{\"zoom\":5}}");
    try t.put("0123456789abcdef", "{\"version\":1,\"val"); // a save cut short
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
    defer p.deinit();
    try testing.expectEqual(@as(f64, 5), p.value.zoom);
    // The directory refuses new files: the save fails, the old file stays.
    var d = try t.tmp.dir.openDir(testing.io, "data", .{ .iterate = true });
    defer d.close(testing.io);
    try d.setPermissions(testing.io, .fromMode(0o500));
    // Put back whatever fails, before the directory is removed.
    defer d.setPermissions(testing.io, .fromMode(0o700)) catch {};
    p.value.zoom = 6;
    p.changed(0);
    try testing.expectEqual(null, p.poll(5000));
    try testing.expect(p.save_error != null);
    try testing.expectEqual(@as(f64, 6), p.value.zoom);
    try d.setPermissions(testing.io, .fromMode(0o700));
    try t.expectFile("state.json", "{\"version\":1,\"value\":{\"zoom\":5}}");
    // Tried again at the next change.
    p.changed(6000);
    try testing.expectEqual(null, p.poll(7000));
    try testing.expectEqual(null, p.save_error);
    var back = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
    defer back.deinit();
    try testing.expectEqual(@as(f64, 6), back.value.zoom);
}

test "#838 Persisted: a save past max_bytes fails and leaves the file" {
    var t: Tmp = .init();
    defer t.deinit();
    try t.put("state.json", "{\"version\":1,\"value\":{}}");
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .max_bytes = 64 });
    defer p.deinit();
    try p.value.title.appendNTimes(testing.allocator, 'a', 100);
    try testing.expectError(error.TooLarge, p.save());
    try testing.expectEqual(error.TooLarge, p.save_error.?);
    try t.expectFile("state.json", "{\"version\":1,\"value\":{}}");
}

test "#835 review: a save its own load would refuse (past max_values) fails and leaves the file" {
    var t: Tmp = .init();
    defer t.deinit();
    try t.put("state.json", "{\"version\":1,\"value\":{}}");
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .max_bytes = 16 << 20 });
    defer p.deinit();
    try p.value.items.appendNTimes(testing.allocator, .{}, max_values / 2);
    try testing.expectError(error.TooLarge, p.save());
    try testing.expectEqual(error.TooLarge, p.save_error.?);
    try t.expectFile("state.json", "{\"version\":1,\"value\":{}}");
}

test "#1005 review: Options.max_values raises the values a file may hold, and a save keeps to it" {
    var t: Tmp = .init();
    defer t.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    try bytes.appendSlice(testing.allocator, "{\"version\":1,\"value\":{\"items\":[");
    for (0..max_values / 2) |i| try bytes.appendSlice(testing.allocator, if (i == 0) "{}" else ",{}");
    try bytes.appendSlice(testing.allocator, "]}}");
    try t.put("state.json", bytes.items);
    const opts: Options = .{ .max_bytes = 16 << 20, .max_values = 1 << 20 };
    {
        var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", opts);
        defer p.deinit();
        try testing.expectEqual(null, p.problem);
        try testing.expectEqual(max_values / 2, p.value.items.items.len);
        try p.save();
    }
    // The default still refuses it, as saved (five values an item).
    var q = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .max_bytes = 16 << 20 });
    defer q.deinit();
    try testing.expect(q.problem != null);
}

test "#838 Persisted: a version 1 file is upgraded to 2, its bytes kept as .v1 by the first save" {
    var t: Tmp = .init();
    defer t.deinit();
    const v1 = "{\"version\":1,\"value\":{\"name\":\"Inbox\",\"count\":4}}";
    try t.put("s.json", v1);
    {
        var p = try Persisted(V2, .{ .versions = &.{V1} }).load(testing.allocator, testing.io, t.path(), "s.json", .{});
        defer p.deinit();
        try testing.expectEqual(null, p.problem);
        try testing.expectEqual(@as(?u32, 1), p.upgraded_from);
        try testing.expectEqualStrings("Inbox", p.value.title.items);
        try testing.expectEqual(4, p.value.count);
        try t.expectFile("s.json", v1); // untouched until a save
        try p.save();
    }
    try t.expectFile("s.json.v1", v1);
    const now = (try t.get("s.json")).?;
    defer testing.allocator.free(now);
    try testing.expect(std.mem.startsWith(u8, now, "{\n  \"version\": 2,"));
    // An earlier .v1 is never written over.
    try t.put("s.json", "{\"version\":1,\"value\":{\"name\":\"Other\"}}");
    var p = try Persisted(V2, .{ .versions = &.{V1} }).load(testing.allocator, testing.io, t.path(), "s.json", .{});
    defer p.deinit();
    try p.save();
    try t.expectFile("s.json.v1", v1);
    try p.save(); // once
    try testing.expectEqual(2, try t.count());
}

test "#838 Persisted: a version 1 file is upgraded through 2 to 3, a version 2 file from 2" {
    var t: Tmp = .init();
    defer t.deinit();
    const P = Persisted(V3, .{ .versions = &.{ V1, V2 } });
    try t.put("a.json", "{\"version\":1,\"value\":{\"name\":\"Inbox\",\"count\":4}}");
    try t.put("b.json", "{\"version\":2,\"value\":{\"title\":\"Work\",\"count\":2,\"done\":true}}");
    var a = try P.load(testing.allocator, testing.io, t.path(), "a.json", .{});
    defer a.deinit();
    try testing.expectEqualStrings("Inbox", a.value.title.items);
    try testing.expectEqual(40, a.value.total);
    try testing.expectEqual(@as(?u32, 1), a.upgraded_from);
    var b = try P.load(testing.allocator, testing.io, t.path(), "b.json", .{});
    defer b.deinit();
    try testing.expectEqualStrings("Work", b.value.title.items);
    try testing.expectEqual(20, b.value.total);
    try testing.expectEqualStrings("done", b.value.tags.items[0].items);
    try testing.expectEqual(@as(?u32, 2), b.upgraded_from);
}

test "#1004 Persisted: a version 1 file with no value, an app's own from before it, is read whole as version 1" {
    var t: Tmp = .init();
    defer t.deinit();
    const P = Persisted(V3, .{ .versions = &.{ V1, V2 } });
    try t.put("a.json", "{\"version\":1,\"name\":\"Inbox\",\"count\":4}");
    var a = try P.load(testing.allocator, testing.io, t.path(), "a.json", .{});
    defer a.deinit();
    try testing.expectEqualStrings("Inbox", a.value.title.items);
    try testing.expectEqual(40, a.value.total);
    try testing.expectEqual(@as(?u32, 1), a.upgraded_from);
    // Only version 1: a later version always says `value`.
    try t.put("b.json", "{\"version\":2,\"title\":\"Work\",\"count\":2}");
    var b = try P.load(testing.allocator, testing.io, t.path(), "b.json", .{});
    defer b.deinit();
    try testing.expect(b.problem.? == .kept_aside);
}

test "#838 Persisted: an upgrade that fails is a file that doesn't read, kept aside" {
    var t: Tmp = .init();
    defer t.deinit();
    const v1 = "{\"version\":1,\"value\":{\"name\":\"x\",\"count\":13}}";
    try t.put("s.json", v1);
    var p = try Persisted(V2, .{ .versions = &.{V1} }).load(testing.allocator, testing.io, t.path(), "s.json", .{});
    defer p.deinit();
    try testing.expectEqualStrings("s.json.broken", p.problem.?.kept_aside.name());
    try testing.expect(!p.read_only);
    try testing.expectEqual(0, p.value.title.items.len);
    try t.expectFile("s.json.broken", v1);
    try t.expectNoFile("s.json");
}

test "#838 Persisted: a file from a newer version is read only, never written over" {
    var t: Tmp = .init();
    defer t.deinit();
    const v9 = "{\"version\":9,\"value\":{\"whatever\":[]}}";
    try t.put("state.json", v9);
    {
        var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
        defer p.deinit();
        try testing.expectEqual(@as(u32, 9), p.problem.?.too_new);
        try testing.expect(p.read_only);
        p.value.zoom = 3;
        p.changed(0);
        try testing.expectEqual(null, p.poll(10_000));
        try testing.expectError(error.ReadOnly, p.save());
    }
    try t.expectFile("state.json", v9);
    try testing.expectEqual(1, try t.count());
}

test "#838 Persisted: damaged files are kept aside under names of their own; none left, read only" {
    var t: Tmp = .init();
    defer t.deinit();
    const damaged = [_][]const u8{
        "{ not json",
        "{\"version\":1,\"value\":{\"title\":\"\xff\"}}", // not UTF-8
        "{\"version\":1,\"value\":{},\"version\":1}", // a key twice
        "{\"version\":1,\"value\":{\"limit\":-1}}", // out of range
        "{\"version\":1,\"value\":{\"items\":\"no\"}}", // the wrong type
        "{\"version\":0,\"value\":{}}",
        "{\"value\":{}}",
        "[1]",
        "{\"version\":1}",
    };
    for (damaged, 1..) |bytes, k| {
        try t.put("state.json", bytes);
        var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
        defer p.deinit();
        var b: [32]u8 = undefined;
        const want = if (k == 1) "state.json.broken" else try std.fmt.bufPrint(&b, "state.json.broken-{d}", .{k});
        try testing.expectEqualStrings(want, p.problem.?.kept_aside.name());
        try testing.expect(!p.read_only);
        try t.expectFile(want, bytes);
        try t.expectNoFile("state.json");
    }
    // Every name taken: the file stays, never written over.
    try t.put("state.json", "{ again");
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
    defer p.deinit();
    try testing.expectEqual(.unreadable, std.meta.activeTag(p.problem.?));
    try testing.expect(p.read_only);
    try testing.expectError(error.ReadOnly, p.save());
    try t.expectFile("state.json", "{ again");
}

test "#838 Persisted: a file past max_bytes doesn't read" {
    var t: Tmp = .init();
    defer t.deinit();
    const bytes = "{\"version\":1,\"value\":{\"title\":\"a long enough title\"}}";
    try t.put("state.json", bytes);
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .max_bytes = bytes.len - 1 });
    defer p.deinit();
    try testing.expectEqualStrings("state.json.broken", p.problem.?.kept_aside.name());
    var q = try Plain.load(testing.allocator, testing.io, t.path(), "state.json.broken", .{ .max_bytes = bytes.len });
    defer q.deinit();
    try testing.expectEqualStrings("a long enough title", q.value.title.items);
}

test "#838 Persisted: a FIFO at the path doesn't block and is never written over" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t: Tmp = .init();
    defer t.deinit();
    var b: [200]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&b, "{s}/state.json", .{t.path()}, 0);
    try testing.expectEqual(.SUCCESS, std.os.linux.errno(std.os.linux.mknodat(std.os.linux.AT.FDCWD, path, std.os.linux.S.IFIFO | 0o600, 0)));
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{});
    defer p.deinit();
    try testing.expectEqual(.unreadable, std.meta.activeTag(p.problem.?));
    try testing.expect(p.read_only);
}

test "#838 Persisted: a name that isn't a plain file name is refused" {
    const long: [max_name + 1]u8 = @splat('x');
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "a\x00b", &long }) |name|
        try testing.expectError(error.InvalidName, Plain.load(testing.allocator, testing.io, ".", name, .{}));
}

test "#838 Persisted: every prefix and byte flip of a file reads without a panic" {
    const P = Persisted(V3, .{ .versions = &.{ V1, V2 } });
    const files = [_][]const u8{
        "{\"version\":3,\"value\":{\"title\":\"Wörk\",\"total\":7,\"tags\":[\"a\",\"b\"]}}",
        "{\"version\":1,\"value\":{\"name\":\"Inbox\",\"count\":4}}",
    };
    var ok: usize = 0;
    for (files) |bytes| {
        var buf: [128]u8 = undefined;
        for (0..bytes.len + 1) |n| ok += try readAndFree(P, bytes[0..n]);
        for (0..bytes.len) |i| for ([_]u8{ 0x01, 0x20, 0x80, 0xff }) |x| {
            @memcpy(buf[0..bytes.len], bytes);
            buf[i] ^= x;
            ok += try readAndFree(P, buf[0..bytes.len]);
        };
    }
    try testing.expect(ok >= 2); // the whole files read
}

fn readAndFree(comptime P: type, bytes: []const u8) !usize {
    switch (try P.read(testing.allocator, bytes, 1 << 20, max_values)) {
        .ok => |r| {
            var v = r.value;
            value_mod.freeValue(testing.allocator, @TypeOf(v), &v);
            return 1;
        },
        else => return 0,
    }
}

test "#838 Persisted: out of memory loading (as is and upgraded) or saving leaves the file and the value" {
    var t: Tmp = .init();
    defer t.deinit();
    try t.put("now.json", "{\"version\":3,\"value\":{\"title\":\"Wörk\",\"total\":7,\"tags\":[\"a\",\"b\"]}}");
    try t.put("old.json", "{\"version\":1,\"value\":{\"name\":\"Inbox\",\"count\":4}}");
    const P = Persisted(V3, .{ .versions = &.{ V1, V2 } });
    const Load = struct {
        fn run(gpa: std.mem.Allocator, dir: []const u8, name: []const u8) !void {
            var p = try P.load(gpa, testing.io, dir, name, .{});
            defer p.deinit();
            if (p.problem != null or p.value.title.items.len == 0) return error.TestUnexpectedResult;
            p.dirty = false; // nothing to save: deinit only frees
        }
    };
    // In-place resizes refused: whether one works depends on the test
    // allocator's heap layout, which would change the allocation count.
    var fixed: std.testing.FailingAllocator = .init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(fixed.allocator(), Load.run, .{ t.path(), "now.json" });
    try testing.checkAllAllocationFailures(fixed.allocator(), Load.run, .{ t.path(), "old.json" });
    try t.expectNoFile("old.json.v1");
    const Save = struct {
        fn run(gpa: std.mem.Allocator, dir: []const u8) !void {
            var p = try P.load(gpa, testing.io, dir, "now.json", .{});
            defer p.deinit();
            p.value.total += 1;
            const before = p.value.total;
            p.save() catch |e| {
                if (p.value.total != before or p.value.tags.items.len != 2) return error.TestUnexpectedResult;
                p.dirty = false;
                return e;
            };
        }
    };
    try testing.checkAllAllocationFailures(fixed.allocator(), Save.run, .{t.path()});
}

/// Test-only: waits until `p`'s save in flight landed (5 s fails).
fn awaitSave(ui: *Ui) !void {
    for (0..5000) |_| {
        if (!ui.waker.busy()) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

test "#835 review: attached, a save runs off the loop's thread; a change made while it's in flight is saved after it" {
    var t: Tmp = .init();
    defer t.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.running_io = testing.io; // as `run` sets it
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .save_delay_ms = 1000 });
    defer p.deinit();
    try p.attach(&ui);
    p.value.zoom = 2;
    p.changed(0);
    try testing.expectEqual(null, p.poll(1000)); // started, not waited for
    try testing.expect(p.saving != null);
    p.value.zoom = 3;
    p.changed(1000);
    try awaitSave(&ui);
    try testing.expectEqual(@as(?i64, 2000), p.poll(1500)); // the first landed
    try testing.expectEqual(null, p.saving);
    try testing.expectEqual(null, p.save_error);
    try testing.expect(p.dirty);
    {
        const bytes = (try t.get("state.json")).?;
        defer testing.allocator.free(bytes);
        try testing.expect(std.mem.indexOf(u8, bytes, "\"zoom\": 2") != null);
    }
    try testing.expectEqual(null, p.poll(2000));
    try awaitSave(&ui);
    try testing.expectEqual(null, p.poll(2001));
    try testing.expect(!p.dirty);
    const bytes = (try t.get("state.json")).?;
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"zoom\": 3") != null);
}

test "review of #997: save waits for the save in flight, so the older one never lands over it" {
    var t: Tmp = .init();
    defer t.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    ui.running_io = testing.io;
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .save_delay_ms = 1000 });
    defer p.deinit();
    try p.attach(&ui);
    p.value.zoom = 2;
    p.changed(0);
    try testing.expectEqual(null, p.poll(1000));
    try testing.expect(p.saving != null);
    p.value.zoom = 3;
    try p.save();
    try testing.expectEqual(null, p.saving); // landed first, not after
    const bytes = (try t.get("state.json")).?;
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"zoom\": 3") != null);
}

test "#835 review: attached, a save that fails lands as save_error, the change still owed, and the loop runs on (headless)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var t: Tmp = .init();
    defer t.deinit();
    var d = try t.tmp.dir.openDir(testing.io, "data", .{ .iterate = true });
    defer d.close(testing.io);
    try d.setPermissions(testing.io, .fromMode(0o500));
    defer d.setPermissions(testing.io, .fromMode(0o700)) catch {};
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "state.json", .{ .save_delay_ms = 1000 });
    defer {
        p.dirty = false; // nothing for deinit to try
        p.deinit();
    }
    try p.attach(&ui);
    const App = struct {
        p: *Plain,
        frames: u32 = 0,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            app.frames += 1;
            if (app.frames == 1) {
                app.p.value.zoom = 5;
                app.p.changed(f.time_ms);
                f.redrawIn(3000); // a frame after the save's time
            }
        }
    };
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    win.advance(5000);
    var app: App = .{ .p = &p };
    try ui.run(testing.io, &win, &app, App.build);
    try testing.expect(app.frames >= 2); // built on after the save failed
    _ = p.poll(win.clock); // a landing the last turn didn't take
    try testing.expect(p.save_error != null);
    try testing.expect(p.dirty);
}

test "#835 review: a file nested past 64 levels or of more than 65536 values doesn't read (kept aside), a mebibyte of [ too" {
    var t: Tmp = .init();
    defer t.deinit();
    const deep = try nested(70);
    defer testing.allocator.free(deep);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    try many.appendSlice(testing.allocator, "{\"version\":1,\"value\":{},\"x\":[");
    for (0..65536) |_| try many.appendSlice(testing.allocator, "0,");
    try many.appendSlice(testing.allocator, "0]}");
    const brackets = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(brackets);
    @memset(brackets, '[');
    for ([_][]const u8{ deep, many.items, brackets }, 0..) |bytes, k| {
        var b: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&b, "s{d}.json", .{k});
        try t.put(name, bytes);
        var p = try Plain.load(testing.allocator, testing.io, t.path(), name, .{});
        defer p.deinit();
        try testing.expect(p.problem.? == .kept_aside);
    }
    // At the limits it reads.
    const ok = try nested(62);
    defer testing.allocator.free(ok);
    try t.put("ok.json", ok);
    var p = try Plain.load(testing.allocator, testing.io, t.path(), "ok.json", .{});
    defer p.deinit();
    try testing.expectEqual(null, p.problem);
}

/// Test-only: a state file with `n` arrays nested beside its value.
fn nested(n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "{\"version\":1,\"value\":{},\"x\":");
    try out.appendNTimes(testing.allocator, '[', n);
    try out.appendNTimes(testing.allocator, ']', n);
    try out.append(testing.allocator, '}');
    return out.toOwnedSlice(testing.allocator);
}
