// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Find and replace in a file (#243), the headless core: queries
//! (literal or regex, case, whole words) compiled to our regex engine
//! (regex/Regex.zig), replacement templates with groups, and `Finder`,
//! a query's matches kept up to date as the text changes, searched on a
//! worker thread so a huge file never blocks typing.

const std = @import("std");
const zui = @import("zui");
const Regex = @import("regex/Regex.zig");
const class = @import("regex/class.zig");
const Buffer = @import("Buffer.zig");
const Rope = Buffer.Rope;

pub const Span = Regex.Span;

/// What to look for.
pub const Query = struct {
    pattern: []const u8,
    /// `pattern` is a regular expression (Regex.zig's syntax), not text.
    regex: bool = false,
    case_sensitive: bool = false,
    /// Only where the pattern doesn't run on into a word.
    whole_word: bool = false,
};

/// `q` as a regex. A literal query is escaped; not case-sensitive adds
/// `(?i)`; whole words add `\b` on each side that is a word character
/// (`.x` as a whole word needs a boundary only after `x`).
/// An empty query is `InvalidPattern`: it would match everywhere.
pub fn compile(gpa: std.mem.Allocator, q: Query, diag: ?*Regex.Diagnostic) Regex.Error!Regex {
    if (q.pattern.len == 0) return error.InvalidPattern;
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(gpa);
    if (!q.case_sensitive) try p.appendSlice(gpa, "(?i)");
    const word_start = q.regex or class.isWord(zui.utf8.decode(q.pattern).cp);
    const word_end = q.regex or class.isWord(lastCodePoint(q.pattern));
    if (q.whole_word and word_start) try p.appendSlice(gpa, "\\b");
    try p.appendSlice(gpa, "(?:");
    if (q.regex) {
        try p.appendSlice(gpa, q.pattern);
    } else for (q.pattern) |c| {
        if (std.mem.indexOfScalar(u8, "\\.+*?()|[]{}^$#&-~ ", c) != null) try p.append(gpa, '\\');
        try p.append(gpa, c);
    }
    try p.appendSlice(gpa, ")");
    if (q.whole_word and word_end) try p.appendSlice(gpa, "\\b");
    return Regex.compile(gpa, p.items, diag);
}

/// The code point `text` (not empty) ends with.
fn lastCodePoint(text: []const u8) u21 {
    var i = text.len - 1;
    while (i > 0 and text.len - i < 4 and text[i] & 0xC0 == 0x80) i -= 1;
    const d = zui.utf8.decode(text[i..]);
    return if (i + d.len == text.len) d.cp else zui.utf8.replacement;
}

/// A replacement: `template` with `$1` or `${1}` (a group), `${name}`
/// (a named group), `$0` (the whole match) and `$$` (a `$`) filled from
/// `m`'s last match in `text`. A group that took no part, or isn't
/// there, is empty; a `$` before anything else is itself.
pub fn expand(arena: std.mem.Allocator, template: []const u8, re: *const Regex, m: *const Regex.Matcher, text: *const Rope) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) {
        const c = template[i];
        if (c != '$' or i + 1 == template.len) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        const next = template[i + 1];
        var group: ?usize = null;
        var consumed: usize = 0;
        if (next == '$') {
            try out.append(arena, '$');
            i += 2;
            continue;
        } else if (std.ascii.isDigit(next)) {
            var end = i + 1;
            while (end < template.len and std.ascii.isDigit(template[end])) end += 1;
            group = std.fmt.parseInt(usize, template[i + 1 .. end], 10) catch std.math.maxInt(usize);
            consumed = end - i;
        } else if (next == '{') {
            if (std.mem.indexOfScalarPos(u8, template, i + 2, '}')) |close| {
                const name = template[i + 2 .. close];
                group = std.fmt.parseInt(usize, name, 10) catch re.groupNamed(name) orelse std.math.maxInt(usize);
                consumed = close + 1 - i;
            }
        }
        if (consumed == 0) {
            try out.append(arena, '$');
            i += 1;
            continue;
        }
        if (group.? <= re.groups()) if (m.group(group.?)) |g| {
            const bytes = try text.dupe(arena, g.start, g.end);
            try out.appendSlice(arena, bytes);
        };
        i += consumed;
    }
    return out.toOwnedSlice(arena);
}

const testing = std.testing;

fn spans(gpa: std.mem.Allocator, q: Query, text: []const u8) ![]Span {
    var re = try compile(gpa, q, null);
    defer re.deinit(gpa);
    var rope = try Rope.init(gpa, text);
    defer rope.deinit();
    var m = try Regex.Matcher.init(gpa, &re, .{ .captures = false });
    defer m.deinit();
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(gpa);
    var it = m.iterator(&rope, 0);
    while (try it.next()) |s| try out.append(gpa, s);
    return out.toOwnedSlice(gpa);
}

fn expectSpans(q: Query, text: []const u8, want: []const [2]usize) !void {
    const got = try spans(testing.allocator, q, text);
    defer testing.allocator.free(got);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqual(Span{ .start = w[0], .end = w[1] }, g);
}

test "queries: literal text (metacharacters too), case, whole words, regex" {
    try expectSpans(.{ .pattern = "a.b" }, "a.b axb A.B", &.{ .{ 0, 3 }, .{ 8, 11 } });
    try expectSpans(.{ .pattern = "a.b", .case_sensitive = true }, "a.b axb A.B", &.{.{ 0, 3 }});
    try expectSpans(.{ .pattern = "(x)*[y]$" }, "(x)*[y]$", &.{.{ 0, 8 }});
    try expectSpans(.{ .pattern = "cat", .whole_word = true }, "cat concat cats cat.", &.{ .{ 0, 3 }, .{ 16, 19 } });
    // A side that isn't a word character needs no boundary.
    try expectSpans(.{ .pattern = ".x", .whole_word = true }, "a.x .x .xy", &.{ .{ 1, 3 }, .{ 4, 6 } });
    try expectSpans(.{ .pattern = "c.t", .regex = true }, "cat cut CAT", &.{ .{ 0, 3 }, .{ 4, 7 }, .{ 8, 11 } });
    try expectSpans(.{ .pattern = "c.t", .regex = true, .case_sensitive = true }, "cat cut CAT", &.{ .{ 0, 3 }, .{ 4, 7 } });
    try testing.expectError(error.InvalidPattern, compile(testing.allocator, .{ .pattern = "(", .regex = true }, null));
    // An empty query finds nothing.
    try testing.expectError(error.InvalidPattern, compile(testing.allocator, .{ .pattern = "" }, null));
}

test "replacements: $1, ${name}, $0, $$; a literal query's $ is still a template" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var re = try compile(gpa, .{ .pattern = "(?P<k>\\w+)=(\\d+)", .regex = true }, null);
    defer re.deinit(gpa);
    var rope = try Rope.init(gpa, "x key=42");
    defer rope.deinit();
    var m = try Regex.Matcher.init(gpa, &re, .{});
    defer m.deinit();
    _ = (try m.find(&rope, 0)).?;
    const a = arena.allocator();
    try testing.expectEqualStrings("42:key", try expand(a, "$2:$1", &re, &m, &rope));
    try testing.expectEqualStrings("key!", try expand(a, "${k}!", &re, &m, &rope));
    // A group that isn't there is empty; a `$` not before a group is itself.
    try testing.expectEqualStrings("[key=42] $ <> <> $x $", try expand(a, "[$0] $$ <$9> <${nope}> $x $", &re, &m, &rope));
}

/// The matches of a query in a buffer, kept as the text changes.
///
/// Matches are offsets in the text as it was when the op log held
/// `since` ops; `sync` moves them through edits made since (as anchors
/// would: a match's start after text inserted at it, its end before),
/// then searches again. Until the new search reaches them, the moved
/// matches stand in.
///
/// With `background` set, searching runs on a worker thread over a
/// snapshot of the text, calling `background.wake` as matches come in
/// and when it's done; typing never waits for it, and a search an edit
/// made stale is stopped (the regex VM's stop flag). Without it (tests,
/// small tools), `set` and `sync` search the whole text at once.
pub const Finder = struct {
    gpa: std.mem.Allocator,
    background: ?Background = null,
    /// The query, its pattern owned; null: nothing to find.
    query: ?Query = null,
    re: ?Regex = null,
    /// Sorted, not overlapping. Those starting before `scanned` come
    /// from the current search; the rest were moved through edits.
    matches: std.ArrayList(Span) = .empty,
    scanned: usize = 0,
    /// The current search has read the whole text.
    done: bool = true,
    /// A restart ran out of memory: the next `sync` tries again.
    retry: bool = false,
    since: usize = 0,
    scan: ?*Scan = null,

    pub const Background = struct { io: std.Io, wake: Rope.Done };

    pub fn init(gpa: std.mem.Allocator) Finder {
        return .{ .gpa = gpa };
    }

    pub fn deinit(f: *Finder) void {
        f.clear();
        f.matches.deinit(f.gpa);
        f.* = undefined;
    }

    /// Finds nothing more.
    pub fn clear(f: *Finder) void {
        f.stopScan();
        if (f.re) |*re| re.deinit(f.gpa);
        f.re = null;
        if (f.query) |q| f.gpa.free(q.pattern);
        f.query = null;
        f.matches.clearRetainingCapacity();
        f.scanned = 0;
        f.done = true;
        f.retry = false;
    }

    /// Looks for `q` in `b` from now on. A pattern that doesn't compile is
    /// `InvalidPattern` (`diag` says why), and finds nothing.
    pub fn set(f: *Finder, b: *const Buffer, q: Query, diag: ?*Regex.Diagnostic) Regex.Error!void {
        f.clear();
        {
            var re = try compile(f.gpa, q, diag);
            errdefer re.deinit(f.gpa);
            var owned = q;
            owned.pattern = try f.gpa.dupe(u8, q.pattern);
            f.query = owned;
            f.re = re;
        }
        // Held from here on: `clear` frees them.
        f.restart(b) catch |e| {
            f.clear();
            return e;
        };
    }

    /// Brings the matches up to date with `b`: through edits since the
    /// last call, and with what the worker found. True when they changed.
    pub fn sync(f: *Finder, b: *const Buffer) error{OutOfMemory}!bool {
        if (f.re == null) return false;
        if (b.log.items.len != f.since) {
            f.stopScan();
            var kept: usize = 0;
            for (f.matches.items) |m| {
                const start = b.follow(m.start, .right, f.since);
                const end = b.follow(m.end, .left, f.since);
                if (end <= start) continue; // its text went
                f.matches.items[kept] = .{ .start = start, .end = end };
                kept += 1;
            }
            f.matches.shrinkRetainingCapacity(kept);
            try f.restart(b);
            return true;
        }
        if (f.retry) {
            try f.restart(b);
            return true;
        }
        const s = f.scan orelse return false;
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (s.found.items.len == 0 and s.scanned == f.scanned and s.done == f.done) return false;
            try f.take(s.found.items, s.scanned);
            s.found.clearRetainingCapacity();
            f.done = s.done;
        }
        if (f.done) f.stopScan(); // finished: joins at once
        return true;
    }

    /// Puts `found` (from `scanned_to`'s search) in place of the moved
    /// matches before `scanned_to`.
    fn take(f: *Finder, found: []const Span, scanned_to: usize) error{OutOfMemory}!void {
        var fresh: usize = 0;
        while (fresh < f.matches.items.len and f.matches.items[fresh].start < f.scanned) fresh += 1;
        var stale_end = fresh;
        while (stale_end < f.matches.items.len and f.matches.items[stale_end].start < scanned_to) stale_end += 1;
        try f.matches.replaceRange(f.gpa, fresh, stale_end - fresh, found);
        f.scanned = scanned_to;
    }

    /// Searches `b` again from the start. Out of memory, `retry` stays
    /// up and the next `sync` tries again (the matches already moved).
    fn restart(f: *Finder, b: *const Buffer) error{OutOfMemory}!void {
        f.since = b.log.items.len;
        f.scanned = 0;
        f.done = false;
        f.retry = true;
        const re = &f.re.?;
        if (f.background) |bg| {
            if (Scan.start(f.gpa, bg, b.snapshot(), re)) |scan| {
                f.scan = scan;
                f.retry = false;
                return;
            } else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {}, // no thread: search here
            }
        }
        var m = try Regex.Matcher.init(f.gpa, re, .{ .captures = false });
        defer m.deinit();
        var found: std.ArrayList(Span) = .empty;
        defer found.deinit(f.gpa);
        var it = m.iterator(&b.text, 0);
        while (try it.next()) |span| try found.append(f.gpa, span);
        try f.take(found.items, b.len() + 1);
        f.done = true;
        f.retry = false;
    }

    fn stopScan(f: *Finder) void {
        if (f.scan) |s| s.stop();
        f.scan = null;
    }

    /// The first match starting at or after `pos`, else (when the search
    /// is done) the first of all: wrapping.
    pub fn next(f: *const Finder, pos: usize) ?usize {
        const i = firstFrom(f.matches.items, pos);
        if (i < f.matches.items.len) return i;
        if (f.done and f.matches.items.len > 0) return 0;
        return null;
    }

    /// The last match starting before `pos`, else (when the search is
    /// done) the last of all.
    pub fn previous(f: *const Finder, pos: usize) ?usize {
        // Matches between how far the search has read and `pos` aren't in.
        if (!f.done and f.scanned < pos) return null;
        const i = firstFrom(f.matches.items, pos);
        if (i > 0) return i - 1;
        if (f.done and f.matches.items.len > 0) return f.matches.items.len - 1;
        return null;
    }

    /// The match exactly from `start` to `end`, if one is.
    pub fn at(f: *const Finder, start: usize, end: usize) ?usize {
        const i = firstFrom(f.matches.items, start);
        if (i < f.matches.items.len and f.matches.items[i].start == start and f.matches.items[i].end == end) return i;
        return null;
    }

    /// Whether a match starts in `from`..`to`.
    pub fn anyStartingIn(f: *const Finder, from: usize, to: usize) bool {
        const i = firstFrom(f.matches.items, from);
        return i < f.matches.items.len and f.matches.items[i].start < to;
    }
};

/// The first of `matches` (sorted) starting at or after `pos`.
fn firstFrom(matches: []const Span, pos: usize) usize {
    var lo: usize = 0;
    var hi = matches.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (matches[mid].start < pos) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// A search on a worker thread over a snapshot.
const Scan = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    wake: Rope.Done,
    rope: Rope,
    re: *const Regex,
    quit: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    lock: std.Io.Mutex = .init,
    /// Matches found and not yet taken, and how far the search has read.
    found: std.ArrayList(Span) = .empty,
    scanned: usize = 0,
    done: bool = false,

    /// How many matches between handing them over, and how long at least
    /// between wakes of the frame loop (a frame per batch of a search
    /// finding millions would be thousands of frames).
    const batch = 4096;
    const wake_ms = 50;

    fn start(gpa: std.mem.Allocator, bg: Finder.Background, rope: Rope, re: *const Regex) (error{OutOfMemory} || std.Thread.SpawnError)!*Scan {
        var r = rope;
        errdefer r.deinit();
        const s = try gpa.create(Scan);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = bg.io, .wake = bg.wake, .rope = r, .re = re };
        s.thread = try std.Thread.spawn(.{}, run, .{s});
        return s;
    }

    /// Stops the search (quickly: the VM checks the flag), frees `s`.
    fn stop(s: *Scan) void {
        s.quit.store(true, .monotonic);
        s.thread.join();
        s.found.deinit(s.gpa);
        s.rope.deinit();
        s.gpa.destroy(s);
    }

    /// How far a search has read once it found `sp`: every match starting
    /// before it is in.
    /// After an empty match the next one starts further on, so that
    /// place is past too.
    fn reached(sp: Span) usize {
        return if (sp.start == sp.end) sp.end + 1 else sp.end;
    }

    fn run(s: *Scan) void {
        s.search() catch {
            // Out of memory: what was found stands; the search ends there.
            s.lock.lockUncancelable(s.io);
            s.done = true;
            s.lock.unlock(s.io);
        };
        s.wake.call(s.wake.ctx);
    }

    fn search(s: *Scan) error{OutOfMemory}!void {
        var m = try Regex.Matcher.init(s.gpa, s.re, .{ .captures = false, .stop = &s.quit });
        defer m.deinit();
        var pending: std.ArrayList(Span) = .empty;
        defer pending.deinit(s.gpa);
        var it = m.iterator(&s.rope, 0);
        var woke: std.Io.Timestamp = .now(s.io, .awake);
        while (true) {
            const span = try it.next();
            if (s.quit.load(.monotonic)) return;
            if (span) |sp| try pending.append(s.gpa, sp);
            if (span == null or pending.items.len == batch) {
                s.lock.lockUncancelable(s.io);
                defer s.lock.unlock(s.io);
                try s.found.appendSlice(s.gpa, pending.items);
                pending.clearRetainingCapacity();
                // Past the last match: every match starting before it is in.
                s.scanned = if (span) |sp| reached(sp) else s.rope.len() + 1;
                if (span == null) s.done = true;
            }
            if (span == null) return;
            if (pending.items.len == 0) {
                const now: std.Io.Timestamp = .now(s.io, .awake);
                if (woke.durationTo(now).toMilliseconds() >= wake_ms) {
                    woke = now;
                    s.wake.call(s.wake.ctx);
                }
            }
        }
    }
};

fn testBuffer(text: []const u8) !Buffer {
    return Buffer.init(testing.allocator, 0, text);
}

fn expectMatches(f: *const Finder, want: []const [2]usize) !void {
    try testing.expectEqual(want.len, f.matches.items.len);
    for (want, f.matches.items) |w, g| try testing.expectEqual(Span{ .start = w[0], .end = w[1] }, g);
}

test "a finder: matches, next and previous wrapping, the match at a selection" {
    var b = try testBuffer("cat dog cat");
    defer b.deinit();
    var f: Finder = .init(testing.allocator);
    defer f.deinit();
    try f.set(&b, .{ .pattern = "cat" }, null);
    try expectMatches(&f, &.{ .{ 0, 3 }, .{ 8, 11 } });
    try testing.expect(f.done);
    try testing.expectEqual(1, f.next(1).?);
    try testing.expectEqual(0, f.next(9).?); // wraps
    try testing.expectEqual(0, f.previous(8).?);
    try testing.expectEqual(1, f.previous(0).?); // wraps
    try testing.expectEqual(1, f.at(8, 11).?);
    try testing.expectEqual(null, f.at(8, 10));
    try testing.expectError(error.InvalidPattern, f.set(&b, .{ .pattern = "(", .regex = true }, null));
    try testing.expectEqual(0, f.matches.items.len);
}

test "a finder follows edits: matches move, new ones are found, broken ones go" {
    var b = try testBuffer("cat dog cat");
    defer b.deinit();
    var f: Finder = .init(testing.allocator);
    defer f.deinit();
    try f.set(&b, .{ .pattern = "cat" }, null);
    try b.edit(0, &.{.{ .from = 0, .to = 0, .text = "a cat, " }}); // "a cat, cat dog cat"
    try testing.expect(try f.sync(&b));
    try expectMatches(&f, &.{ .{ 2, 5 }, .{ 7, 10 }, .{ 15, 18 } });
    try b.edit(0, &.{.{ .from = 8, .to = 9, .text = "u" }}); // "a cat, cut dog cat"
    _ = try f.sync(&b);
    try expectMatches(&f, &.{ .{ 2, 5 }, .{ 15, 18 } });
    try testing.expect(!try f.sync(&b));
}

test "a finder in the background: results come in, a wake each time, stale searches stop" {
    const gpa = testing.allocator;
    const Count = struct {
        n: std.atomic.Value(u32) = .init(0),
        fn call(ctx: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            _ = c.n.fetchAdd(1, .monotonic);
        }
    };
    var count: Count = .{};
    // 3000 matches, more than one batch.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..3000) |_| try text.appendSlice(gpa, "needle hay hay hay\n");
    var b = try testBuffer(text.items);
    defer b.deinit();
    var f: Finder = .init(gpa);
    defer f.deinit();
    f.background = .{ .io = testing.io, .wake = .{ .ctx = &count, .call = Count.call } };
    try f.set(&b, .{ .pattern = "needle" }, null);
    var tries: usize = 0;
    while (!f.done) : (tries += 1) {
        if (tries > 2000) return error.Timeout;
        _ = try f.sync(&b);
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(3000, f.matches.items.len);
    try testing.expectEqual(Span{ .start = 19, .end = 25 }, f.matches.items[1]);
    try testing.expect(count.n.load(.monotonic) >= 1);
    // A search no edit lets finish (a pattern with no literal, over a
    // long text): an edit stops it at once and starts another.
    try f.set(&b, .{ .pattern = "z+\\d", .regex = true }, null);
    const t0: std.Io.Timestamp = .now(testing.io, .awake);
    try b.edit(0, &.{.{ .from = 0, .to = 0, .text = "z1 " }});
    _ = try f.sync(&b);
    f.clear();
    try testing.expect(t0.durationTo(.now(testing.io, .awake)).toNanoseconds() < std.time.ns_per_s);
}

test "whole words: a literal starting or ending with non-word text outside ASCII" {
    try expectSpans(.{ .pattern = "€5", .whole_word = true }, "a €5 b x€5", &.{ .{ 2, 6 }, .{ 10, 14 } });
    try expectSpans(.{ .pattern = "née", .whole_word = true }, "née nées", &.{.{ 0, 4 }});
}

test "previous waits while the search hasn't reached the caret" {
    var f: Finder = .init(testing.allocator);
    defer f.deinit();
    f.done = false;
    try f.take(&.{.{ .start = 0, .end = 3 }}, 10);
    try testing.expectEqual(null, f.previous(100)); // 10..100 not searched yet
    try testing.expectEqual(0, f.previous(5).?);
}

test "an empty match ending a batch isn't lost when the next comes in" {
    var f: Finder = .init(testing.allocator);
    defer f.deinit();
    f.done = false;
    const first = [_]Span{ .{ .start = 0, .end = 0 }, .{ .start = 5, .end = 5 } };
    try f.take(&first, Scan.reached(first[1]));
    try f.take(&.{.{ .start = 7, .end = 7 }}, Scan.reached(.{ .start = 7, .end = 7 }));
    try testing.expectEqual(3, f.matches.items.len);
}

test "a finder out of memory while setting a query frees what it holds once" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var b = try Buffer.init(gpa, 0, "cat dog cat");
            defer b.deinit();
            var f: Finder = .init(gpa);
            defer f.deinit();
            try f.set(&b, .{ .pattern = "cat" }, null);
            try f.set(&b, .{ .pattern = "dog" }, null);
        }
    }.run, .{});
}

test "a search that ran out of memory starting again is retried by the next sync" {
    var b = try testBuffer("cat dog");
    defer b.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    var f: Finder = .init(failing.allocator());
    defer f.deinit();
    try f.set(&b, .{ .pattern = "cat" }, null);
    try b.edit(0, &.{.{ .from = 7, .to = 7, .text = " cat" }}); // "cat dog cat"
    failing.fail_index = failing.alloc_index; // the next allocation fails
    try testing.expectError(error.OutOfMemory, f.sync(&b));
    failing.fail_index = std.math.maxInt(usize);
    _ = try f.sync(&b);
    try expectMatches(&f, &.{ .{ 0, 3 }, .{ 8, 11 } });
}
