// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Project search: a find query (`find.zig`) over every file under a
//! folder (`walk.zig`), as ripgrep does, off the UI thread.
//!
//! A coordinating thread walks the tree, then a pool of workers takes the
//! files one at a time: each reads its file (or, for a file open in the
//! editor, searches the buffer's snapshot, so unsaved edits count), skips
//! it as binary when a NUL byte is in its first 8 KiB, and runs the regex
//! with its literal prefilter. Matches come back per file, with line,
//! column and a line of context; `poll` takes those in so far, and
//! `wake` (throttled) tells the UI there are some. `stop` ends it at
//! once: the regex VM, the walk and the workers check the same flag.
// ponytail: files are read whole, up to `max_file_size`; mapping them
// would spare the copy, but mappings are limited (`mapped.max_mappings`)
// and shared with the open documents.

const std = @import("std");
const Document = @import("../Document.zig");
const find = @import("../find.zig");
const Regex = @import("../regex/Regex.zig");
const Rope = @import("../rope.zig").Rope;
const walk = @import("walk.zig");
const input = @import("../regex/input.zig");

pub const Options = struct {
    query: find.Query,
    walk: walk.Options = .{},
    /// Matches kept; past these they're only counted (`Results.more`).
    max_matches: usize = 10_000,
    /// Files larger than this are skipped.
    max_file_size: usize = 64 << 20,
    /// Worker threads; 0 for one per CPU.
    threads: usize = 0,
    /// Tests: workers wait while this is raised (a search held mid-way),
    /// before the file numbered `hold_from` (in walk order) and after.
    hold: ?*const std.atomic.Value(bool) = null,
    hold_from: usize = 0,
    /// The UI is woken at most once in this many ms while matches come.
    wake_ms: u32 = 50,
};

/// A file open in the editor: searched as its buffer is, not as on disk.
pub const Open = struct {
    /// Relative to the searched folder, as `walk` gives paths.
    path: []const u8,
    /// A snapshot of the buffer (`Buffer.snapshot`); the search owns it.
    text: Rope,
    /// How many ops the buffer had then (`Buffer.log`): its version.
    ops: usize = 0,
};

/// Which text a file's matches were found in: a replace applies only
/// to that one (`FileMatches.version`).
pub const Version = union(enum) {
    /// An open buffer, after this many ops.
    buffer: usize,
    /// The file on disk, as it was then.
    disk: Document.Disk,
};

/// One match.
pub const Match = struct {
    /// Byte offsets in the file.
    start: usize,
    end: usize,
    /// Line (from 0) and byte column of the start.
    line: usize,
    column: usize,
    /// Part of the line around the match (whole UTF-8 characters, at most
    /// `context_bytes`), and where the match starts and ends in it.
    context: []const u8,
    context_start: usize,
    context_end: usize,
};

/// The matches in one file, in order.
pub const FileMatches = struct {
    /// Relative to the searched folder; lives as long as the search.
    path: []const u8,
    matches: []const Match,
    /// The text they were found in.
    version: Version,
};

/// Most bytes of context kept per match.
pub const context_bytes = 200;

/// A search in progress.
pub const Search = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    wake: Rope.Done,
    opts: Options,
    root: []const u8,
    re: Regex,
    open: []Open,
    quit: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    /// The walk's (paths) and each worker's (matches) memory.
    arena: std.heap.ArenaAllocator,
    files: []const []const u8 = &.{},
    next_file: std.atomic.Value(usize) = .init(0),
    searched: std.atomic.Value(usize) = .init(0),
    kept: std.atomic.Value(usize) = .init(0),
    more: std.atomic.Value(usize) = .init(0),
    lock: std.Io.Mutex = .init,
    /// Under `lock`: files with matches not yet polled, and the rest.
    pending: std.ArrayList(FileMatches) = .empty,
    walked: bool = false,
    /// Under `lock`: the finished workers' arenas.
    kept_arenas: std.ArrayList(std.heap.ArenaAllocator) = .empty,
    done: bool = false,
    woke: ?std.Io.Timestamp = null,
    /// Matches came in since the last wake (under `lock`).
    owed: bool = false,
    /// Workers still searching (the coordinator wakes the UI meanwhile).
    working: std.atomic.Value(usize) = .init(0),

    /// At least this long between wakes of the frame loop.
    /// Bytes looked at for a NUL to call a file binary.
    const binary_probe = 8 << 10;
    /// Most bytes of context before the match.
    const context_before = 60;

    /// Starts searching `root` (a path relative to the working folder).
    /// `open` snapshots are taken over (freed by the search, also when it
    /// fails to start).
    pub fn start(gpa: std.mem.Allocator, io: std.Io, root: []const u8, opts: Options, open: []const Open, wake: Rope.Done) !*Search {
        var owned = true;
        defer if (owned) for (open) |o| {
            var t = o.text;
            t.deinit();
        };
        var re = try find.compile(gpa, opts.query, null);
        errdefer re.deinit(gpa);
        const s = try gpa.create(Search);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .wake = wake, .opts = opts, .root = &.{}, .re = re, .open = &.{}, .arena = .init(gpa) };
        errdefer s.arena.deinit();
        const a = s.arena.allocator();
        s.root = try a.dupe(u8, root);
        s.opts.query.pattern = try a.dupe(u8, opts.query.pattern);
        s.opts.walk.include = try dupeAll(a, opts.walk.include);
        s.opts.walk.exclude = try dupeAll(a, opts.walk.exclude);
        s.open = try a.alloc(Open, open.len);
        for (open, s.open) |o, *mine| {
            // `/`-separated, as the walk gives paths (Windows gives `\`).
            const p = try a.dupe(u8, o.path);
            if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, p, std.fs.path.sep, '/');
            mine.* = .{ .path = p, .text = o.text, .ops = o.ops };
        }
        owned = false;
        errdefer for (s.open) |*o| o.text.deinit();
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }

    fn dupeAll(a: std.mem.Allocator, globs: []const []const u8) ![]const []const u8 {
        const out = try a.alloc([]const u8, globs.len);
        for (out, globs) |*o, g| o.* = try a.dupe(u8, g);
        return out;
    }

    /// Stops the search (soon: every loop checks the flag), frees it.
    pub fn stop(s: *Search) void {
        s.quit.store(true, .monotonic);
        s.thread.join();
        for (s.open) |*o| o.text.deinit();
        for (s.kept_arenas.items) |*a| a.deinit();
        s.kept_arenas.deinit(s.gpa);
        s.pending.deinit(s.gpa);
        s.re.deinit(s.gpa);
        s.arena.deinit();
        s.gpa.destroy(s);
    }

    /// What's new: files with matches since the last poll, appended to
    /// `out` (owned by the caller, its items by the search).
    pub fn poll(s: *Search, gpa: std.mem.Allocator, out: *std.ArrayList(FileMatches)) error{OutOfMemory}!Progress {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        try out.appendSlice(gpa, s.pending.items);
        s.pending.clearRetainingCapacity();
        return .{
            .done = s.done,
            .searched = s.searched.load(.monotonic),
            .files = if (s.walked) s.files.len else null,
            .more = s.more.load(.monotonic),
        };
    }

    pub const Progress = struct {
        /// The search is over (every file read, or stopped).
        done: bool = false,
        /// Files searched so far, of how many (known once walked).
        searched: usize = 0,
        files: ?usize = null,
        /// Matches found past `max_matches`, not kept.
        more: usize = 0,
    };

    fn run(s: *Search) void {
        s.coordinate() catch {}; // out of memory: what was found stands
        s.lock.lockUncancelable(s.io);
        s.done = true;
        s.lock.unlock(s.io);
        s.wake.call(s.wake.ctx);
    }

    fn coordinate(s: *Search) !void {
        var dir = std.Io.Dir.cwd().openDir(s.io, s.root, .{ .iterate = true }) catch return;
        defer dir.close(s.io);
        // The walk owns the arena while no worker runs.
        const files = try walk.files(s.arena.allocator(), s.io, dir, s.opts.walk, &s.quit);
        s.lock.lockUncancelable(s.io);
        s.files = files;
        s.walked = true;
        s.lock.unlock(s.io);
        if (s.quit.load(.monotonic) or files.len == 0) return;

        const cpus = std.Thread.getCpuCount() catch 1;
        const n = @max(1, @min(if (s.opts.threads > 0) s.opts.threads else cpus, 64, files.len));
        // A slot per worker's arena now: handing it over can't fail
        // later, when its matches are already out.
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            try s.kept_arenas.ensureTotalCapacity(s.gpa, n);
        }
        var threads: [64]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |t| t.join();
        for (0..n) |_| {
            _ = s.working.fetchAdd(1, .acq_rel);
            threads[started] = std.Thread.spawn(.{}, work, .{ s, dir }) catch {
                _ = s.working.fetchSub(1, .acq_rel);
                break;
            };
            started += 1;
        }
        if (started == 0) {
            _ = s.working.fetchAdd(1, .acq_rel);
            return s.work(dir); // no threads to be had: this one
        }
        // The wake timer, while the workers search.
        while (s.working.load(.acquire) > 0) {
            s.io.sleep(.fromMilliseconds(2), .awake) catch break;
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            s.wakeIfDue();
        }
    }

    fn work(s: *Search, dir: std.Io.Dir) void {
        defer _ = s.working.fetchSub(1, .acq_rel);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer {
            // The matches live as long as the search: hand the arena's
            // memory over to the search's under the lock.
            s.lock.lockUncancelable(s.io);
            s.keep(&arena);
            s.lock.unlock(s.io);
        }
        var m = Regex.Matcher.init(s.gpa, &s.re, .{ .captures = false, .stop = &s.quit }) catch return;
        defer m.deinit();
        while (!s.quit.load(.monotonic)) {
            const k = s.next_file.fetchAdd(1, .monotonic);
            if (k >= s.files.len) break;
            if (k >= s.opts.hold_from) if (s.opts.hold) |h| while (h.load(.monotonic) and !s.quit.load(.monotonic)) {
                s.io.sleep(.fromMilliseconds(1), .awake) catch break;
            };
            const path = s.files[k];
            defer _ = s.searched.fetchAdd(1, .monotonic);
            const found, const version = s.searchFile(arena.allocator(), &m, dir, path) catch continue;
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (found.len > 0) {
                s.pending.append(s.gpa, .{ .path = path, .matches = found, .version = version }) catch continue;
                s.owed = true;
            }
            s.wakeIfDue();
        }
    }

    /// Wakes the UI if matches came since the last wake and a window has
    /// passed: at most one wake a window. Called under `lock`, by workers
    /// after each file and by the coordinator's timer (a worker can spend
    /// long on one file).
    fn wakeIfDue(s: *Search) void {
        if (!s.owed) return;
        const now: std.Io.Timestamp = .now(s.io, .awake);
        if (s.woke == null or s.woke.?.durationTo(now).toMilliseconds() >= s.opts.wake_ms) {
            s.woke = now;
            s.owed = false;
            s.wake.call(s.wake.ctx);
        }
    }

    /// A worker's arena (its matches), kept until the search is freed
    /// (room made before the workers start).
    fn keep(s: *Search, arena: *std.heap.ArenaAllocator) void {
        s.kept_arenas.appendAssumeCapacity(arena.*);
    }

    /// `path`'s matches and the version of it searched; none when it
    /// can't be read.
    fn searchFile(s: *Search, a: std.mem.Allocator, m: *Regex.Matcher, dir: std.Io.Dir, path: []const u8) !struct { []const Match, Version } {
        for (s.open) |*o| if (std.mem.eql(u8, o.path, path)) return .{ try s.searchIn(a, m, &o.text), .{ .buffer = o.ops } };
        // Stat and read through one handle: the version is the text's.
        const file = dir.openFile(s.io, path, .{}) catch return .{ &.{}, .{ .buffer = 0 } }; // no matches: no version needed
        defer file.close(s.io);
        const stat = file.stat(s.io) catch return .{ &.{}, .{ .buffer = 0 } }; // no matches: no version needed
        if (stat.size > s.opts.max_file_size) return .{ &.{}, .{ .buffer = 0 } }; // no matches: no version needed
        const data = try s.gpa.alloc(u8, @intCast(stat.size));
        defer s.gpa.free(data);
        const n = file.readPositionalAll(s.io, data, 0) catch return .{ &.{}, .{ .buffer = 0 } }; // no matches: no version needed
        const bytes: input.Bytes = .{ .bytes = data[0..n] };
        return .{ try s.searchIn(a, m, &bytes), .{ .disk = .of(stat) } };
    }

    fn searchIn(s: *Search, a: std.mem.Allocator, m: *Regex.Matcher, hay: anytype) ![]const Match {
        var c = input.Cursor(@TypeOf(hay.*)).init(hay);
        // Binary: a NUL early on.
        var pos: usize = 0;
        while (pos < @min(c.len, binary_probe)) {
            const chunk = c.chunk(pos);
            const n = @min(chunk.len, binary_probe - pos);
            if (std.mem.indexOfScalar(u8, chunk[0..n], 0) != null) return &.{};
            pos += n;
        }
        var out: std.ArrayList(Match) = .empty;
        var line: usize = 0;
        var line_start: usize = 0;
        var counted: usize = 0; // newlines counted up to here
        var it = m.iterator(hay, 0);
        while (try it.next()) |span| {
            if (s.quit.load(.monotonic)) break;
            if (s.kept.fetchAdd(1, .monotonic) >= s.opts.max_matches) {
                _ = s.more.fetchAdd(1, .monotonic);
                continue;
            }
            // Newlines between the last match and this one.
            while (counted < span.start) {
                const chunk = c.chunk(counted);
                const n = @min(chunk.len, span.start - counted);
                var from: usize = 0;
                while (std.mem.indexOfScalarPos(u8, chunk[0..n], from, '\n')) |i| {
                    line += 1;
                    line_start = counted + i + 1;
                    from = i + 1;
                }
                counted += n;
            }
            try out.append(a, try context(a, &c, span.start, span.end, line, line_start));
        }
        return out.items;
    }

    fn context(a: std.mem.Allocator, c: anytype, at: usize, end: usize, line: usize, line_start: usize) !Match {
        var from = @max(line_start, at -| context_before);
        while (from < at and isContinuation(c.byte(from))) from += 1;
        var to = from;
        while (to < c.len and to - from < context_bytes and c.byte(to) != '\n') to += 1;
        while (to > at and to < c.len and isContinuation(c.byte(to))) to -= 1;
        const text = try a.alloc(u8, to - from);
        for (text, from..) |*b, i| b.* = c.byte(i);
        // A CRLF line's \r isn't shown; offsets kept inside what is.
        const shown = std.mem.trimEnd(u8, text, "\r");
        return .{
            .start = at,
            .end = end,
            .line = line,
            .column = at - line_start,
            .context = shown,
            .context_start = @min(at - from, shown.len),
            .context_end = @min(@min(end, to) - from, shown.len),
        };
    }

    fn isContinuation(b: u8) bool {
        return b & 0xC0 == 0x80;
    }
};

const testing = std.testing;

fn write(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |d| try dir.createDirPath(testing.io, d);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

const Waits = struct {
    count: std.atomic.Value(usize) = .init(0),
    fn call(ctx: *anyopaque) void {
        const w: *Waits = @ptrCast(@alignCast(ctx));
        _ = w.count.fetchAdd(1, .monotonic);
    }
    fn done(w: *Waits) Rope.Done {
        return .{ .ctx = w, .call = call };
    }
};

/// Runs a search to its end; the files with matches, sorted by path.
fn searchAll(root: []const u8, opts: Options, open: []const Open, all: *std.ArrayList(FileMatches), waits: *Waits) !*Search {
    const s = try Search.start(testing.allocator, testing.io, root, opts, open, waits.done());
    errdefer s.stop();
    var p: Search.Progress = .{};
    var tries: usize = 0;
    while (!p.done) : (tries += 1) {
        if (tries > 5000) return error.TestTimeout;
        p = try s.poll(testing.allocator, all);
        if (!p.done) try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    std.mem.sort(FileMatches, all.items, {}, struct {
        fn less(_: void, a: FileMatches, b: FileMatches) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.less);
    return s;
}

/// The tmp dir's path relative to the working folder.
fn tmpPath(tmp: *const std.testing.TmpDir, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

test "matches in every file the walk keeps, with line, column and context; binary files skipped" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.txt", "one cat\ntwo\nthree cat cat\n");
    try write(tmp.dir, "src/b.zig", "const cat = 1;\n");
    try write(tmp.dir, "bin.dat", "cat\x00cat");
    try write(tmp.dir, "skip.log", "cat\n");
    try write(tmp.dir, ".gitignore", "*.log\n");
    try write(tmp.dir, "none.txt", "dog\n");
    var buf: [128]u8 = undefined;
    var all: std.ArrayList(FileMatches) = .empty;
    defer all.deinit(testing.allocator);
    var waits: Waits = .{};
    const s = try searchAll(try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = "cat" }, .threads = 2 }, &.{}, &all, &waits);
    defer s.stop();
    try testing.expectEqual(2, all.items.len);
    try testing.expectEqualStrings("a.txt", all.items[0].path);
    const a = all.items[0].matches;
    try testing.expectEqual(3, a.len);
    try testing.expectEqual(0, a[0].line);
    try testing.expectEqual(4, a[0].column);
    try testing.expectEqualStrings("one cat", a[0].context);
    try testing.expectEqual(2, a[1].line);
    try testing.expectEqual(6, a[1].column);
    try testing.expectEqual(10, a[2].column);
    try testing.expectEqualStrings("cat", a[2].context[a[2].context_start..a[2].context_end]);
    try testing.expectEqualStrings("src/b.zig", all.items[1].path);
    try testing.expect(waits.count.load(.monotonic) > 0);
}

test "matches owed a wake get it after the window, even while every worker is busy" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.txt", "cat\n");
    try write(tmp.dir, "b.txt", "cat\n");
    try write(tmp.dir, "c.txt", "cat\n");
    var buf: [128]u8 = undefined;
    var waits: Waits = .{};
    var held: std.atomic.Value(bool) = .init(true);
    // One worker: a.txt wakes the UI, b.txt comes inside the window,
    // then the worker is held on c.txt (a long file) past the window.
    const s = try Search.start(testing.allocator, testing.io, try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = "cat" }, .threads = 1, .hold = &held, .hold_from = 2, .wake_ms = 200 }, &.{}, waits.done());
    defer s.stop();
    defer held.store(false, .monotonic);
    var tries: usize = 0;
    while (s.searched.load(.monotonic) < 2) : (tries += 1) {
        if (tries > 5000) return error.TestTimeout;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    const before = waits.count.load(.monotonic);
    tries = 0;
    while (waits.count.load(.monotonic) == before) : (tries += 1) {
        if (tries > 2000) return error.TestTimeout; // b.txt's matches never shown
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    var got: std.ArrayList(FileMatches) = .empty;
    defer got.deinit(testing.allocator);
    const p = try s.poll(testing.allocator, &got);
    try testing.expect(!p.done); // still held
    try testing.expectEqual(2, got.items.len);
}

test "an open buffer is searched instead of its file; matches past the cap are counted" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.txt", "cat\n");
    try write(tmp.dir, "b.txt", "cat cat cat cat cat\n");
    var buf: [128]u8 = undefined;
    var all: std.ArrayList(FileMatches) = .empty;
    defer all.deinit(testing.allocator);
    var waits: Waits = .{};
    const edited = try Rope.init(testing.allocator, "dog\ndog cat\n");
    const s = try searchAll(try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = "cat" }, .max_matches = 3 }, &.{.{ .path = "a.txt", .text = edited }}, &all, &waits);
    defer s.stop();
    var kept: usize = 0;
    for (all.items) |fm| {
        kept += fm.matches.len;
        if (std.mem.eql(u8, fm.path, "a.txt")) {
            try testing.expectEqual(1, fm.matches[0].line); // the buffer's, not the file's
            try testing.expectEqual(4, fm.matches[0].column);
        }
    }
    try testing.expectEqual(3, kept);
    const p = try s.poll(testing.allocator, &all);
    try testing.expectEqual(3, p.more);
    try testing.expectEqual(2, p.searched);
}

test "context around a match in a long line: whole characters, at most context_bytes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var line: [1000]u8 = undefined;
    for (&line, 0..) |*c, i| c.* = "é"[i % 2];
    @memcpy(line[600..606], "needle");
    try write(tmp.dir, "long.txt", &line);
    var buf: [128]u8 = undefined;
    var all: std.ArrayList(FileMatches) = .empty;
    defer all.deinit(testing.allocator);
    var waits: Waits = .{};
    const s = try searchAll(try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = "needle" } }, &.{}, &all, &waits);
    defer s.stop();
    const m = all.items[0].matches[0];
    try testing.expect(m.context.len <= context_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(m.context));
    try testing.expectEqualStrings("needle", m.context[m.context_start..m.context_end]);
}

test "stop ends a search over many files at once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var name: [32]u8 = undefined;
    for (0..300) |i| try write(tmp.dir, try std.fmt.bufPrint(&name, "d{d}/f{d}.txt", .{ i % 10, i }), "cat ");
    var buf: [128]u8 = undefined;
    var waits: Waits = .{};
    const s = try Search.start(testing.allocator, testing.io, try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = "cat" } }, &.{}, waits.done());
    s.stop(); // joins every thread and frees all: no leak, no hang
}

test "a bad pattern fails to start" {
    var waits: Waits = .{};
    try testing.expectError(error.InvalidPattern, Search.start(testing.allocator, testing.io, ".", .{ .query = .{ .pattern = "(", .regex = true } }, &.{}, waits.done()));
}

test "the options are the search's own: the caller's slices may go once it starts" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.txt", "cat\n");
    try write(tmp.dir, "b.zig", "cat\n");
    var buf: [128]u8 = undefined;
    const gpa = testing.allocator;
    // Freed (and overwritten) before the search runs.
    const pattern = try gpa.dupe(u8, "cat");
    const glob = try gpa.dupe(u8, "*.zig");
    const include = try gpa.dupe([]const u8, &.{glob});
    var waits: Waits = .{};
    const s = try Search.start(gpa, testing.io, try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = pattern }, .walk = .{ .include = include } }, &.{}, waits.done());
    defer s.stop();
    @memset(pattern, 'x');
    @memset(glob, 'x');
    gpa.free(pattern);
    gpa.free(glob);
    @memset(include, "");
    gpa.free(include);
    var all: std.ArrayList(FileMatches) = .empty;
    defer all.deinit(gpa);
    var p: Search.Progress = .{};
    var tries: usize = 0;
    while (!p.done) : (tries += 1) {
        if (tries > 5000) return error.TestTimeout;
        p = try s.poll(gpa, &all);
        if (!p.done) try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(1, all.items.len);
    try testing.expectEqualStrings("b.zig", all.items[0].path);
}

test "each file's matches say which version was searched: the buffer's ops, or the file on disk" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.txt", "cat\n");
    try write(tmp.dir, "b.txt", "a cat\n");
    var buf: [128]u8 = undefined;
    var all: std.ArrayList(FileMatches) = .empty;
    defer all.deinit(testing.allocator);
    var waits: Waits = .{};
    const edited = try Rope.init(testing.allocator, "cat cat\n");
    const s = try searchAll(try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = "cat" } }, &.{.{ .path = "a.txt", .text = edited, .ops = 7 }}, &all, &waits);
    defer s.stop();
    try testing.expectEqual(2, all.items.len);
    try testing.expectEqual(Version{ .buffer = 7 }, all.items[0].version);
    const stat = try tmp.dir.statFile(testing.io, "b.txt", .{});
    try testing.expectEqual(Version{ .disk = .of(stat) }, all.items[1].version);
}

test "CRLF lines: the context drops the \r, its offsets stay inside it" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try write(tmp.dir, "a.txt", "foo\r\nbar\r\n");
    var buf: [128]u8 = undefined;
    var all: std.ArrayList(FileMatches) = .empty;
    defer all.deinit(testing.allocator);
    var waits: Waits = .{};
    const s = try searchAll(try tmpPath(&tmp, &buf), .{ .query = .{ .pattern = "o\\r|\\s", .regex = true } }, &.{}, &all, &waits);
    defer s.stop();
    try testing.expectEqual(1, all.items.len);
    for (all.items[0].matches) |m| {
        try testing.expect(m.context_start <= m.context_end);
        try testing.expect(m.context_end <= m.context.len);
    }
    try testing.expectEqualStrings("foo", all.items[0].matches[0].context);
}
