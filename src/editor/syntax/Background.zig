// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Background parsing (#254): a document's syntax tree, parsed on a
//! thread of its own so the UI thread never waits on tree-sitter.
//!
//! The UI thread `submit`s after edits: the buffer's new ops (copied,
//! their texts borrowed from the buffer's log) and a snapshot of its
//! text (a rope clone, O(1)). Neither waits on a parse: the lock is held
//! only to swap these in. A submit while a parse runs cancels it, through
//! tree-sitter's progress check; the worker then starts over with all
//! the ops it hasn't applied and the newest text. A finished parse is
//! published (a copy of the tree, what changed) and `done` is called,
//! `Ui.wake` in swala, so the next frame `take`s it. Until then, the UI
//! keeps drawing from the tree it has (#255).
//!
//! tree-sitter cancellation: https://tree-sitter.github.io/tree-sitter/using-parsers/2-basic-parsing.html

const std = @import("std");
const Io = std.Io;
const ts = @import("tree_sitter.zig");
const Syntax = @import("Syntax.zig");
const Buffer = @import("../Buffer.zig");
const Rope = @import("../rope.zig").Rope;

const Background = @This();

/// A finished parse, owned by whoever `take`s it.
pub const Published = struct {
    tree: ts.Tree,
    /// The text `tree` was parsed from (predicates read it).
    text: Rope,
    /// Byte ranges of the tree's text whose highlights may differ from
    /// those of the tree published before (all of it, the first time),
    /// sorted and merged.
    changed: []ts.Range,
    /// How many of the buffer's ops the tree's text reflects.
    ops: usize,

    pub fn deinit(p: *Published, gpa: std.mem.Allocator) void {
        p.tree.deinit();
        p.text.deinit();
        gpa.free(p.changed);
    }
};

/// A call from the worker thread when something is published.
pub const Done = struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque) void };

gpa: std.mem.Allocator,
io: Io,
language: ts.Language,
done: ?Done,
/// Called first in every progress check, on the worker (tests: to hold
/// a parse mid-way).
hook: ?ts.Parser.Progress,
thread: std.Thread = undefined,

/// Held only to swap work in and out, never during a parse.
mutex: Io.Mutex = .init,
wakeup: Io.Condition = .init,
/// Ops submitted, not yet taken by the worker; `text` is the text after
/// them. Under `mutex`.
pending: std.ArrayList(Buffer.Op) = .empty,
text: ?Rope = null,
/// The last parse, not yet taken. Under `mutex`.
published: ?Published = null,
quit: bool = false,
/// Set by `submit` (under `mutex`): the parse running is out of date.
cancel: std.atomic.Value(bool) = .init(false),
/// Parses stopped by a newer submit.
cancelled: std.atomic.Value(u32) = .init(0),
/// The buffer's log length at the last submit (UI thread only).
submitted: usize = 0,

// The worker's own.
syntax: ?Syntax = null,
/// Ops taken, not yet applied (a cancelled parse keeps them).
inflight: std.ArrayList(Buffer.Op) = .empty,
/// The log length `inflight` ends at.
inflight_end: usize = 0,
/// A publication was lost (allocation failure, or text past 4 GiB): the
/// next one reports the whole text, since ranges reported before can't
/// be moved through what was lost. The worker's.
lost: bool = false,
/// Parsing (`waitIdle`). Under `mutex`.
busy: bool = false,
idle: Io.Condition = .init,

/// Starts parsing `buffer` as `language` on a thread of its own; `done`
/// is called (on that thread) after each publication. `buffer` must
/// outlive it: the ops' texts are read from its log.
pub fn start(gpa: std.mem.Allocator, io: Io, language: ts.Language, buffer: *const Buffer, done: ?Done) (error{OutOfMemory} || std.Thread.SpawnError)!*Background {
    return startWith(gpa, io, language, buffer, done, null);
}

/// `start` with a `hook` called first in every progress check.
pub fn startWith(gpa: std.mem.Allocator, io: Io, language: ts.Language, buffer: *const Buffer, done: ?Done, hook: ?ts.Parser.Progress) (error{OutOfMemory} || std.Thread.SpawnError)!*Background {
    const bg = try gpa.create(Background);
    errdefer gpa.destroy(bg);
    bg.* = .{ .gpa = gpa, .io = io, .language = language, .done = done, .hook = hook };
    bg.text = buffer.snapshot();
    bg.submitted = buffer.log.items.len;
    bg.inflight_end = bg.submitted;
    errdefer bg.text.?.deinit();
    bg.thread = try std.Thread.spawn(.{}, run, .{bg});
    return bg;
}

/// Stops the worker (cancelling a parse) and frees everything.
pub fn stop(bg: *Background) void {
    bg.mutex.lockUncancelable(bg.io);
    bg.quit = true;
    bg.cancel.store(true, .release);
    bg.wakeup.signal(bg.io);
    bg.mutex.unlock(bg.io);
    bg.thread.join();

    if (bg.text) |*t| t.deinit();
    if (bg.published) |*p| p.deinit(bg.gpa);
    if (bg.syntax) |*s| s.deinit();
    bg.pending.deinit(bg.gpa);
    bg.inflight.deinit(bg.gpa);
    bg.gpa.destroy(bg);
}

/// Hands the worker `buffer`'s ops since the last submit and its text
/// now, cancelling the parse in progress. Never waits on a parse. On
/// allocation failure the ops are dropped and the worker parses the
/// whole text instead.
pub fn submit(bg: *Background, buffer: *const Buffer) void {
    const ops = buffer.log.items[bg.submitted..];
    if (ops.len == 0) return;
    const now = buffer.snapshot();
    bg.mutex.lockUncancelable(bg.io);
    defer bg.mutex.unlock(bg.io);
    bg.pending.appendSlice(bg.gpa, ops) catch {
        std.log.scoped(.syntax).warn("out of memory for edits: parsing the whole text", .{});
        bg.pending.clearAndFree(bg.gpa);
        bg.inflight_end = std.math.maxInt(usize); // the worker drops its tree
    };
    if (bg.text) |*t| t.deinit();
    bg.text = now;
    bg.submitted = buffer.log.items.len;
    bg.cancel.store(true, .release);
    bg.wakeup.signal(bg.io);
}

/// The last parse, if one finished since the last take.
pub fn take(bg: *Background) ?Published {
    bg.mutex.lockUncancelable(bg.io);
    defer bg.mutex.unlock(bg.io);
    const p = bg.published orelse return null;
    bg.published = null;
    return p;
}

/// Waits until the worker has nothing to do (tests).
pub fn waitIdle(bg: *Background) Io.Cancelable!void {
    try bg.mutex.lock(bg.io);
    defer bg.mutex.unlock(bg.io);
    while (bg.busy or bg.text != null) try bg.idle.wait(bg.io, &bg.mutex);
}

fn progress(ctx: *anyopaque, at: usize) bool {
    const bg: *Background = @ptrCast(@alignCast(ctx));
    if (bg.hook) |h| if (h.call(h.ctx, at)) return true;
    return bg.cancel.load(.acquire);
}

fn run(bg: *Background) void {
    const log = std.log.scoped(.syntax);
    while (true) {
        bg.mutex.lockUncancelable(bg.io);
        bg.busy = false;
        bg.idle.broadcast(bg.io);
        while (bg.text == null and !bg.quit) bg.wakeup.waitUncancelable(bg.io, &bg.mutex);
        if (bg.quit) {
            bg.mutex.unlock(bg.io);
            return;
        }
        const text = bg.text.?;
        bg.text = null;
        const dropped = bg.inflight_end == std.math.maxInt(usize);
        const moved = if (dropped) true else blk: {
            bg.inflight.appendSlice(bg.gpa, bg.pending.items) catch break :blk false;
            break :blk true;
        };
        bg.pending.clearRetainingCapacity();
        bg.inflight_end = bg.submitted;
        const end = bg.inflight_end;
        bg.cancel.store(false, .release);
        bg.busy = true;
        bg.mutex.unlock(bg.io);

        if (dropped or !moved) {
            // Edits lost to allocation failure: the tree can't follow
            // them; parse the whole text.
            if (bg.syntax) |*s| s.deinit();
            bg.syntax = null;
            bg.lost = true;
        }
        // Without a tree the whole text is parsed: edits don't matter.
        if (bg.syntax == null) bg.inflight.clearRetainingCapacity();
        const pr: ts.Parser.Progress = .{ .ctx = bg, .call = progress };
        var changed: []ts.Range = undefined;
        if (bg.syntax) |*s| {
            changed = s.apply(bg.gpa, bg.inflight.items, text) catch |e| switch (e) {
                error.Cancelled => {
                    _ = bg.cancelled.fetchAdd(1, .monotonic);
                    continue;
                },
                error.TooBig => {
                    // The text was taken; the whole text is parsed from
                    // now on, ops or not, until it fits.
                    log.warn("not parsed: past 4 GiB", .{});
                    bg.inflight.clearRetainingCapacity();
                    bg.lost = true;
                    continue;
                },
                error.OutOfMemory => {
                    // The tree can't follow ops it won't see: start over
                    // with the next text.
                    log.warn("not parsed: out of memory", .{});
                    s.deinit();
                    bg.syntax = null;
                    bg.lost = true;
                    continue;
                },
            };
        } else {
            bg.syntax = Syntax.fromText(bg.language, text, pr) catch |e| {
                var t = text;
                t.deinit();
                if (e == error.Cancelled) {
                    _ = bg.cancelled.fetchAdd(1, .monotonic);
                } else log.warn("not parsed: {t}", .{e});
                continue;
            };
            changed = bg.gpa.dupe(ts.Range, &.{.{ .start = 0, .end = bg.syntax.?.text.len() }}) catch {
                log.warn("not published: out of memory", .{});
                bg.lost = true;
                continue;
            };
        }
        const applied = bg.inflight.items;
        defer bg.inflight.clearRetainingCapacity();
        bg.publish(changed, applied, end) catch {
            log.warn("not published: out of memory", .{});
            bg.lost = true;
        };
    }
}

/// Publishes the worker's tree (a copy); one not taken yet is folded in,
/// its ranges moved through `applied`. Takes `changed`, also on error.
/// `done` is called after, with the lock let go (it may `take`).
fn publish(bg: *Background, changed: []ts.Range, applied: []const Buffer.Op, end: usize) error{OutOfMemory}!void {
    defer if (bg.done) |d| d.call(d.ctx);
    defer bg.gpa.free(changed);
    bg.mutex.lockUncancelable(bg.io);
    defer bg.mutex.unlock(bg.io);
    if (bg.lost) {
        // Everything, in place of what was reported before.
        const all = try bg.gpa.dupe(ts.Range, &.{.{ .start = 0, .end = bg.syntax.?.text.len() }});
        if (bg.published) |*p| p.deinit(bg.gpa);
        bg.published = .{ .tree = bg.syntax.?.tree.copy(), .text = bg.syntax.?.text.clone(), .changed = all, .ops = end };
        bg.lost = false;
        return;
    }
    const old: []ts.Range = if (bg.published) |p| p.changed else &.{};
    const both = try bg.gpa.alloc(ts.Range, old.len + changed.len);
    defer bg.gpa.free(both);
    @memcpy(both[0..old.len], old);
    Syntax.moveRanges(both[0..old.len], applied);
    @memcpy(both[old.len..], changed);
    const all = try Syntax.mergeRanges(bg.gpa, both);
    if (bg.published) |*p| p.deinit(bg.gpa);
    bg.published = .{ .tree = bg.syntax.?.tree.copy(), .text = bg.syntax.?.text.clone(), .changed = all, .ops = end };
}

const testing = std.testing;
const input = @import("../regex/input.zig");

/// Waits until `bg` has published, up to a few seconds.
fn waitPublished(bg: *Background) !Published {
    for (0..5000) |_| {
        if (bg.take()) |p| return p;
        try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    return error.Timeout;
}

fn expectFreshTree(b: *const Buffer, tree: *const ts.Tree) !void {
    var p = try ts.Parser.init(.json());
    defer p.deinit();
    var text = b.snapshot();
    defer text.deinit();
    var fresh = try p.parse(&text, null);
    defer fresh.deinit();
    const want = ts.c.ts_node_string(fresh.root().raw);
    defer ts.memory.free(want);
    const got = ts.c.ts_node_string(tree.root().raw);
    defer ts.memory.free(got);
    try testing.expectEqualStrings(std.mem.span(want), std.mem.span(got));
}

test "a document is parsed away from the UI thread, and each edit after" {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, "[1, 2]");
    defer b.deinit();
    var woken: std.atomic.Value(u32) = .init(0);
    const bg = try Background.start(gpa, testing.io, .json(), &b, .{ .ctx = &woken, .call = struct {
        fn call(ctx: *anyopaque) void {
            const w: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx));
            _ = w.fetchAdd(1, .monotonic);
        }
    }.call });
    defer bg.stop();

    var first = try waitPublished(bg);
    defer first.deinit(gpa);
    try expectFreshTree(&b, &first.tree);
    try testing.expectEqualSlices(ts.Range, &.{.{ .start = 0, .end = 6 }}, first.changed);
    try testing.expectEqual(@as(usize, 6), first.text.len());
    // `done` comes after the publication is let go: wait for it.
    for (0..5000) |_| {
        if (woken.load(.monotonic) >= 1) break;
        try Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else return error.Timeout;

    try b.edit(Buffer.local, &.{.{ .from = 5, .to = 5, .text = ", true" }});
    bg.submit(&b);
    var second = try waitPublished(bg);
    defer second.deinit(gpa);
    try expectFreshTree(&b, &second.tree);
    try testing.expect(second.changed.len >= 1 and second.changed[0].start <= 5 and second.changed[second.changed.len - 1].end >= 11);
}

/// A progress hook that holds the first parse until let go.
const Hold = struct {
    started: Io.Event = .unset,
    release: Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),
    fn call(ctx: *anyopaque, _: usize) bool {
        const h: *Hold = @ptrCast(@alignCast(ctx));
        if (h.calls.fetchAdd(1, .monotonic) == 0) {
            h.started.set(testing.io);
            h.release.waitUncancelable(testing.io);
        }
        return false;
    }
};

test "typing during a slow parse never waits, cancels it, and ends with the tree of the last text" {
    const gpa = testing.allocator;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    try big.append(gpa, '[');
    for (0..20_000) |i| try big.print(gpa, "{d}, ", .{i});
    try big.appendSlice(gpa, "0]");
    var b = try Buffer.init(gpa, 1, big.items);
    defer b.deinit();

    var hold: Hold = .{};
    const bg = try Background.startWith(gpa, testing.io, .json(), &b, null, .{ .ctx = &hold, .call = Hold.call });
    defer bg.stop();
    // Let go before stopping (defers run last first), also when an
    // expectation below fails: the worker would wait for it forever.
    defer hold.release.set(testing.io);
    // The first parse is held mid-way: typing goes on regardless.
    hold.started.waitUncancelable(testing.io);
    for (0..50) |i| {
        try b.edit(Buffer.local, &.{.{ .from = 1, .to = 1, .text = if (i % 2 == 0) "\"k\", " else "7, " }});
        bg.submit(&b);
        try testing.expect(bg.take() == null); // nothing new, and no waiting
    }
    hold.release.set(testing.io);

    var last: Published = try waitPublished(bg);
    defer last.deinit(gpa);
    // Publications not taken yet are folded together: wait for the one
    // of the last text.
    while (last.ops != b.log.items.len) {
        var next = try waitPublished(bg);
        std.mem.swap(Published, &last, &next);
        next.deinit(gpa);
    }
    try expectFreshTree(&b, &last.tree);
    try testing.expectEqual(@as(u32, 1), bg.cancelled.load(.monotonic));
}

test "publications not taken fold together, their ranges moved through later edits" {
    const gpa = testing.allocator;
    var b = try Buffer.init(gpa, 1, "[1, 2, 3]");
    defer b.deinit();
    const bg = try Background.start(gpa, testing.io, .json(), &b, null);
    defer bg.stop();
    var first = try waitPublished(bg);
    first.deinit(gpa);

    // "2" becomes "true"; once parsed (not taken), "xyz, " goes in front.
    try b.edit(Buffer.local, &.{.{ .from = 4, .to = 5, .text = "true" }});
    bg.submit(&b);
    try bg.waitIdle();
    try b.edit(Buffer.local, &.{.{ .from = 1, .to = 1, .text = "\"xyz\", " }});
    bg.submit(&b);
    try bg.waitIdle();
    var both = bg.take().?;
    defer both.deinit(gpa);
    try expectFreshTree(&b, &both.tree);
    // "true" is now at 11..15, the insertion at 1..8: both reported.
    var covers_true = false;
    var covers_xyz = false;
    for (both.changed) |r| {
        if (r.start <= 11 and r.end >= 15) covers_true = true;
        if (r.start <= 1 and r.end >= 8) covers_xyz = true;
    }
    try testing.expect(covers_true and covers_xyz);
    try testing.expect(bg.take() == null);
}
