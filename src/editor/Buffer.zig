// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A text buffer: a rope plus the log of every change made to it.
//!
//! Changes are operations, not mutations (the Design page, "AI agents and
//! collaboration"). `edit` takes a set of replacements, one per cursor,
//! from one author, and records each as an `Op`: who made it, an id
//! (replica + Lamport clock) that orders it among every replica's ops,
//! and the text it removed and inserted, which is all undo needs.
//!
//! Anchors are positions that move with the text: insert before one and
//! it moves right, delete around it and it lands where the deletion was.
//! Selections, diagnostics and an agent's proposed edits hold anchors, not
//! offsets.
//!
//! Undo is per author: `undo(author)` reverts that author's last edit,
//! even if others edited since, as long as they didn't touch the same
//! text. The inverse is moved through the later ops the way anchors are.
// ponytail: one replica. Anchors are offsets moved by each local op, and
// ops apply in arrival order. Collaboration (E16) makes the buffer a CRDT:
// anchors become (op id, offset in its insertion) and remote ops are
// merged by id; the op ids and clocks are already here for it.
// ponytail: the log keeps every op's text for the buffer's life; trim it
// (or move it to disk) when long sessions make it matter.

const Buffer = @This();
const std = @import("std");
const rope = @import("rope.zig");
pub const Rope = rope.Rope;

/// Who made a change: the local user, an agent, a remote peer. The editor
/// hands out the numbers; undo is kept per author.
pub const Author = u32;
/// The local user.
pub const local: Author = 0;

/// Orders ops across replicas: by clock, then by replica.
pub const OpId = struct { replica: u16, clock: u64 };

/// One change: `removed` at `at` became `inserted`. Offsets are in the
/// text as it was just before this op.
pub const Op = struct {
    id: OpId,
    author: Author,
    /// The undo group (one `edit` call) the op belongs to.
    group: u32,
    at: usize,
    removed: []const u8,
    inserted: []const u8,
};

/// Replace `from`..`to` (offsets in the text before the edit) with `text`.
pub const Edit = struct { from: usize, to: usize, text: []const u8 };

/// Which way an anchor goes when text is inserted exactly at it: a left
/// anchor stays before the new text, a right one moves past it.
pub const Bias = enum { left, right };

/// A position that follows the text through edits (`offset`).
pub const Anchor = enum(u32) { _ };

const AnchorState = struct { offset: usize, bias: Bias };

const Group = struct {
    author: Author,
    /// Its ops: log[first..][0..count].
    first: usize,
    count: usize,
    /// The group this one reverts (an undo or redo), if any.
    inverts: ?u32 = null,
    /// Typing: the next `merge` edit by the same author may join it.
    open: bool = false,
};

const History = struct {
    undo: std.ArrayList(u32) = .empty,
    redo: std.ArrayList(u32) = .empty,
    /// Changes this author made (edits, joined or not; undos; redos), for
    /// `mark`.
    made: usize = 0,
};

/// Where an author's history stands, to tell later whether the text is
/// as it was (`mark`).
pub const Mark = struct {
    /// The group on top of the author's undo stack, as the group it
    /// stands for (a redo stands for the group it redoes).
    top: ?u32,
    /// Changes made by everyone else (a typed key that joins a step
    /// counts too).
    others: usize,
};

gpa: std.mem.Allocator,
text: Rope,
/// This buffer's replica id.
replica: u16,
/// Lamport clock: above every op id this buffer has seen.
clock: u64 = 0,
log: std.ArrayList(Op) = .empty,
groups: std.ArrayList(Group) = .empty,
history: std.AutoHashMapUnmanaged(Author, History) = .empty,
anchors: std.ArrayList(?AnchorState) = .empty,
/// Removed anchors' slots, for reuse.
free_anchors: std.ArrayList(u32) = .empty,
/// The text the open typing group inserted, as it is now: sorted, with
/// touching ranges merged (a run of typing at one cursor is one range).
/// Kept as the group grows, so checking where the next key lands costs
/// one comparison per range, not a rebuild of the group's inverse.
typing: std.ArrayList(Range) = .empty,
/// Changes made, by everyone: edits (joined or not), undos, redos.
changes: usize = 0,

const Range = struct { from: usize, to: usize };

pub const Error = error{ OutOfMemory, InvalidEdit };

pub fn init(gpa: std.mem.Allocator, replica: u16, text: []const u8) error{OutOfMemory}!Buffer {
    return fromRope(gpa, replica, try Rope.init(gpa, text));
}

/// A buffer over `text`, which it takes (a file's mapped rope, say).
pub fn fromRope(gpa: std.mem.Allocator, replica: u16, text: Rope) Buffer {
    return .{ .gpa = gpa, .text = text, .replica = replica };
}

pub fn deinit(b: *Buffer) void {
    b.text.deinit();
    for (b.log.items) |op| {
        b.gpa.free(op.removed);
        b.gpa.free(op.inserted);
    }
    b.log.deinit(b.gpa);
    b.groups.deinit(b.gpa);
    var it = b.history.valueIterator();
    while (it.next()) |h| {
        h.undo.deinit(b.gpa);
        h.redo.deinit(b.gpa);
    }
    b.history.deinit(b.gpa);
    b.anchors.deinit(b.gpa);
    b.free_anchors.deinit(b.gpa);
    b.typing.deinit(b.gpa);
    b.* = undefined;
}

/// Length in bytes.
pub fn len(b: *const Buffer) usize {
    return b.text.len();
}

/// The text as it is now, shared: valid however the buffer changes after.
pub fn snapshot(b: *const Buffer) Rope {
    return b.text.clone();
}

/// Notes an op id seen from elsewhere (a remote peer), so this buffer's
/// next ops order after it (Lamport's rule).
pub fn witness(b: *Buffer, clock: u64) void {
    b.clock = @max(b.clock, clock);
}

/// Applies `edits` as one change by `author`: one undo step. Edits are in
/// the text's current offsets, sorted, and don't overlap (they may
/// touch); otherwise `error.InvalidEdit` and nothing changes. Out of
/// memory, nothing changes either. Clears the author's redo.
pub fn edit(b: *Buffer, author: Author, edits: []const Edit) Error!void {
    return b.editWith(author, edits, .{});
}

pub const EditOptions = struct {
    /// Typing: join the author's last change if it was typing too and
    /// nothing happened since, so undo takes back a run of typing at once.
    /// Only insertions join; callers merge typing at the cursors the last
    /// typing left (text typed into earlier typing can't be undone apart).
    merge: bool = false,
};

/// `edit`, with options.
pub fn editWith(b: *Buffer, author: Author, edits: []const Edit, options: EditOptions) Error!void {
    try b.validate(edits);
    if (edits.len == 0) return;
    const h = try b.historyOf(author);
    try h.undo.ensureUnusedCapacity(b.gpa, 1);
    const last: ?u32 = if (b.groups.items.len > 0) @intCast(b.groups.items.len - 1) else null;
    const inserts = for (edits) |e| {
        if (e.from != e.to) break false;
    } else true;
    const typing = options.merge and inserts;
    if (typing) try b.typing.ensureUnusedCapacity(b.gpa, edits.len);
    const joins = typing and last != null and b.groups.items[last.?].open and
        h.undo.items.len > 0 and h.undo.items[h.undo.items.len - 1] == last.? and
        !b.landsInside(edits);
    const g = try b.apply(author, edits, null);
    if (typing) b.noteTyping(edits, joins);
    if (joins) {
        // The new ops follow the last group's in the log: extend it.
        const new = b.groups.pop().?;
        b.groups.items[last.?].count += new.count;
        for (b.log.items[new.first..]) |*op| op.group = last.?;
    } else {
        b.groups.items[g].open = typing;
        h.undo.appendAssumeCapacity(g);
    }
    h.made += 1;
    b.changes += 1;
    h.redo.clearRetainingCapacity();
}

/// Ends `author`'s run of typing: their next typing starts a new undo
/// step. Callers end it on anything else the author does (moving the
/// caret, say).
pub fn endTyping(b: *Buffer, author: Author) void {
    const h = b.history.getPtr(author) orelse return;
    const g = h.undo.getLastOrNull() orelse return;
    b.groups.items[g].open = false;
}

/// Whether an edit starts strictly inside text the open typing group
/// inserted: typing there must stay its own undo step, or undoing the
/// group would have to remove text with new text in the middle of it.
fn landsInside(b: *const Buffer, edits: []const Edit) bool {
    for (edits) |e| for (b.typing.items) |r| {
        if (r.from < e.from and e.from < r.to) return true;
    };
    return false;
}

/// Updates `typing` after insertions `edits` (offsets from before them)
/// were applied: moved along by them when they joined the open group,
/// started over when they open a new one. Room was reserved.
fn noteTyping(b: *Buffer, edits: []const Edit, joined: bool) void {
    if (joined) {
        // None landed inside a range: each moves by what went in at or
        // before its start.
        for (b.typing.items) |*r| {
            var shift: usize = 0;
            for (edits) |e| if (e.from <= r.from) {
                shift += e.text.len;
            };
            r.from += shift;
            r.to += shift;
        }
    } else b.typing.clearRetainingCapacity();
    var before: usize = 0; // inserted by earlier edits of this call
    for (edits) |e| {
        b.typing.appendAssumeCapacity(.{ .from = e.from + before, .to = e.from + before + e.text.len });
        before += e.text.len;
    }
    std.mem.sort(Range, b.typing.items, {}, struct {
        fn less(_: void, x: Range, y: Range) bool {
            return x.from < y.from;
        }
    }.less);
    var out: usize = 0;
    for (b.typing.items) |r| {
        if (out > 0 and r.from <= b.typing.items[out - 1].to) {
            b.typing.items[out - 1].to = @max(b.typing.items[out - 1].to, r.to);
        } else {
            b.typing.items[out] = r;
            out += 1;
        }
    }
    b.typing.shrinkRetainingCapacity(out);
}

/// Reverts `author`'s last change. Returns false when there is none, and
/// `error.Conflict` when someone else changed that text since: the
/// change is dropped from the author's history then, and the next undo
/// goes further back.
pub fn undo(b: *Buffer, author: Author) (Error || error{Conflict})!bool {
    const h = try b.historyOf(author);
    // The step stays in the history until nothing more can fail.
    const g = h.undo.getLastOrNull() orelse return false;
    try h.redo.ensureUnusedCapacity(b.gpa, 1);
    const inverse = try b.invert(g) orelse {
        _ = h.undo.pop();
        return error.Conflict;
    };
    defer b.gpa.free(inverse);
    const done = try b.apply(author, inverse, g);
    _ = h.undo.pop();
    h.redo.appendAssumeCapacity(done);
    h.made += 1;
    b.changes += 1;
    return true;
}

/// Applies again what `author`'s last undo reverted; false when there is
/// nothing to redo, `error.Conflict` as for `undo`.
pub fn redo(b: *Buffer, author: Author) (Error || error{Conflict})!bool {
    const h = try b.historyOf(author);
    // The step stays in the history until nothing more can fail.
    const g = h.redo.getLastOrNull() orelse return false;
    try h.undo.ensureUnusedCapacity(b.gpa, 1);
    const inverse = try b.invert(g) orelse {
        _ = h.redo.pop();
        return error.Conflict;
    };
    defer b.gpa.free(inverse);
    const done = try b.apply(author, inverse, g);
    _ = h.redo.pop();
    h.undo.appendAssumeCapacity(done);
    h.made += 1;
    b.changes += 1;
    return true;
}

/// An anchor at offset `at` (clamped to the text).
pub fn addAnchor(b: *Buffer, at: usize, bias: Bias) error{OutOfMemory}!Anchor {
    const state: AnchorState = .{ .offset = @min(at, b.len()), .bias = bias };
    if (b.free_anchors.pop()) |i| {
        b.anchors.items[i] = state;
        return @fromBackingInt(@intCast(i));
    }
    try b.anchors.append(b.gpa, state);
    return @fromBackingInt(@intCast(b.anchors.items.len - 1));
}

pub fn removeAnchor(b: *Buffer, a: Anchor) void {
    const i = @backingInt(a);
    std.debug.assert(b.anchors.items[i] != null);
    b.anchors.items[i] = null;
    b.free_anchors.append(b.gpa, i) catch {}; // the slot is lost, nothing else
}

/// Where anchor `a` is now.
pub fn offset(b: *const Buffer, a: Anchor) usize {
    return b.anchors.items[@backingInt(a)].?.offset;
}

/// Moves anchor `a` to `to` (clamped), keeping its bias.
pub fn moveAnchor(b: *Buffer, a: Anchor, to: usize) void {
    b.anchors.items[@backingInt(a)].?.offset = @min(to, b.len());
}

fn validate(b: *const Buffer, edits: []const Edit) error{InvalidEdit}!void {
    var end: usize = 0;
    for (edits) |e| {
        if (e.from > e.to or e.from < end or e.to > b.len()) return error.InvalidEdit;
        end = e.to;
    }
}

/// Applies sorted, non-overlapping `edits` (current offsets) as a new
/// group; returns its index.
fn apply(b: *Buffer, author: Author, edits: []const Edit, inverts: ?u32) error{OutOfMemory}!u32 {
    const g: u32 = @intCast(b.groups.items.len);
    try b.groups.ensureUnusedCapacity(b.gpa, 1);
    try b.log.ensureUnusedCapacity(b.gpa, edits.len);
    // Everything that can fail first, on the side: the ops' texts and the
    // new rope. Then the commit, which can't fail: an edit is all or nothing.
    const ops = try b.gpa.alloc(Op, edits.len);
    defer b.gpa.free(ops);
    var made: usize = 0;
    errdefer for (ops[0..made]) |op| {
        b.gpa.free(op.removed);
        b.gpa.free(op.inserted);
    };
    var next: ?Rope = null;
    errdefer if (next) |*r| r.deinit();
    // Last to first, so each edit's offsets are still those it was given.
    var i = edits.len;
    while (i > 0) {
        i -= 1;
        const e = edits[i];
        const current = if (next) |*r| r else &b.text;
        const removed = try current.dupe(b.gpa, e.from, e.to);
        errdefer b.gpa.free(removed);
        const inserted = try b.gpa.dupe(u8, e.text);
        errdefer b.gpa.free(inserted);
        const replaced = try current.replace(e.from, e.to, e.text);
        if (next) |*r| r.deinit();
        next = replaced;
        ops[made] = .{ .id = .{ .replica = b.replica, .clock = b.clock + made + 1 }, .author = author, .group = g, .at = e.from, .removed = removed, .inserted = inserted };
        made += 1;
    }

    b.text.deinit();
    b.text = next.?;
    const first = b.log.items.len;
    for (ops) |op| {
        b.log.appendAssumeCapacity(op);
        for (b.anchors.items) |*slot| if (slot.*) |*a| {
            a.offset = transform(a.offset, a.bias, op);
        };
    }
    b.clock += ops.len;
    b.groups.appendAssumeCapacity(.{ .author = author, .first = first, .count = ops.len, .inverts = inverts });
    return g;
}

/// The edits that revert group `g` now, in current offsets; null when an
/// op after it touched its text.
fn invert(b: *Buffer, g: u32) error{OutOfMemory}!?[]Edit {
    const group = b.groups.items[g];
    const ops = b.log.items[group.first..][0..group.count];
    const out = try b.gpa.alloc(Edit, ops.len);
    errdefer b.gpa.free(out);
    // Each op's inserted text, moved through the ops after it: first the
    // rest of its group (a multi-cursor edit went last to first, so later
    // ops sit before earlier ones and shift them; merged typing goes
    // forward and leaves earlier text alone), then the groups since.
    for (ops, out) |op, *e| e.* = .{ .from = op.at, .to = op.at + op.inserted.len, .text = op.removed };
    for (out, 0..) |*e, k| for (ops[k + 1 ..]) |later| {
        if (!moveThrough(e, later)) {
            b.gpa.free(out);
            return null;
        }
    };
    // Then through every group since, except those an adjacent later one
    // reverted (an edit and its undo, an undo and its redo): together they
    // change nothing. Matched like brackets.
    var since: std.ArrayList(u32) = .empty;
    defer since.deinit(b.gpa);
    for (g + 1..b.groups.items.len) |i| {
        const h: u32 = @intCast(i);
        const top = if (since.items.len > 0) since.items[since.items.len - 1] else null;
        if (top != null and b.groups.items[h].inverts == top) {
            _ = since.pop();
        } else try since.append(b.gpa, h);
    }
    for (since.items) |h| for (b.log.items[b.groups.items[h].first..][0..b.groups.items[h].count]) |later| {
        for (out) |*e| if (!moveThrough(e, later)) {
            b.gpa.free(out);
            return null;
        };
    };
    // Insertions at one place: the group's later op is earlier in the
    // text (edits apply last to first). Reverse, then a stable sort.
    std.mem.reverse(Edit, out);
    std.mem.sort(Edit, out, {}, struct {
        fn less(_: void, x: Edit, y: Edit) bool {
            return x.from < y.from;
        }
    }.less);
    return out;
}

/// Moves `e`'s range through `later`: shifted when `later` is entirely
/// before it, unchanged when entirely after; false when they overlap.
fn moveThrough(e: *Edit, later: Op) bool {
    const end = later.at + later.removed.len;
    const delta = @as(isize, @intCast(later.inserted.len)) - @as(isize, @intCast(later.removed.len));
    // An insertion exactly at an empty range goes before it.
    if (e.to < later.at or (e.to == later.at and !(e.from == e.to and later.removed.len == 0))) return true;
    if (e.from >= end) {
        e.from = @intCast(@as(isize, @intCast(e.from)) + delta);
        e.to = @intCast(@as(isize, @intCast(e.to)) + delta);
        return true;
    }
    return false;
}

/// Where the line starting at `pos`, in the text as it was when the log
/// held `since` ops, starts now. Text inserted right at it joins
/// the line (as `.left`), except what comes up to a line break in it,
/// which is a line of its own before.
pub fn followLineStart(b: *const Buffer, pos: usize, since: usize) usize {
    var at = pos;
    for (b.log.items[@min(since, b.log.items.len)..]) |op| {
        at = transform(at, .left, op);
        if (op.removed.len == 0 and at == op.at) {
            if (std.mem.lastIndexOfScalar(u8, op.inserted, '\n')) |nl| at += nl + 1;
        }
    }
    return at;
}

/// Where `pos`, in the text as it was when the log held `since` ops, is
/// now; `bias` says which way it goes when text is inserted right at it.
/// The log length now is the next `since`.
pub fn follow(b: *const Buffer, pos: usize, bias: Bias, since: usize) usize {
    var at = pos;
    for (b.log.items[@min(since, b.log.items.len)..]) |op| at = transform(at, bias, op);
    return at;
}

/// Where a position goes through `op`.
fn transform(pos: usize, bias: Bias, op: Op) usize {
    const end = op.at + op.removed.len;
    const insertion = op.removed.len == 0;
    // Before the replaced text (its start included, unless nothing was
    // removed): stays. After it (its end included): moves with what follows.
    if (pos < op.at or (pos == op.at and !insertion)) return pos;
    if (pos > end or (pos == end and !insertion)) return pos + op.inserted.len - op.removed.len;
    // Inside the removed text, or where text was only inserted: the bias
    // picks the start or past the new text.
    return switch (bias) {
        .left => op.at,
        .right => op.at + op.inserted.len,
    };
}

/// Where `author`'s history stands. The text is as it was when a mark
/// was taken if the mark is the same now: after undoing (or redoing) back
/// to it too. End typing first (`endTyping`), or more typing would join
/// the marked step.
pub fn mark(b: *Buffer, author: Author) error{OutOfMemory}!Mark {
    const h = try b.historyOf(author);
    const top = if (h.undo.getLastOrNull()) |g| b.original(g) else null;
    return .{ .top = top, .others = b.changes - h.made };
}

/// The group `g` stands for: a redo inverts an undo that inverts the
/// original, so it stands for that.
fn original(b: *const Buffer, g: u32) u32 {
    var at = g;
    while (b.groups.items[at].inverts) |undone| {
        const redone = b.groups.items[undone].inverts orelse break;
        at = redone;
    }
    return at;
}

fn historyOf(b: *Buffer, author: Author) error{OutOfMemory}!*History {
    const entry = try b.history.getOrPut(b.gpa, author);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    return entry.value_ptr;
}

const testing = std.testing;

fn expectText(b: *const Buffer, want: []const u8) !void {
    const got = try b.text.dupe(testing.allocator, 0, b.len());
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "an edit is recorded as ops with author, id and the text it changed" {
    var b = try Buffer.init(testing.allocator, 7, "one two three");
    defer b.deinit();
    // Two cursors: replace "one" and "three" in one step.
    try b.edit(local, &.{ .{ .from = 0, .to = 3, .text = "1" }, .{ .from = 8, .to = 13, .text = "3" } });
    try expectText(&b, "1 two 3");
    try testing.expectEqual(2, b.log.items.len);
    const ops = b.log.items;
    // Applied last to first: "three" first, clock 1, then "one", clock 2.
    try testing.expectEqualStrings("three", ops[0].removed);
    try testing.expectEqual(OpId{ .replica = 7, .clock = 1 }, ops[0].id);
    try testing.expectEqualStrings("one", ops[1].removed);
    try testing.expectEqual(OpId{ .replica = 7, .clock = 2 }, ops[1].id);
    try testing.expectEqual(ops[0].group, ops[1].group);
    b.witness(40);
    try b.edit(5, &.{.{ .from = 0, .to = 0, .text = ">" }});
    try testing.expectEqual(41, b.log.items[2].id.clock);
    try testing.expectEqual(5, b.log.items[2].author);
}

test "edits out of order, overlapping or out of range change nothing" {
    var b = try Buffer.init(testing.allocator, 0, "abcdef");
    defer b.deinit();
    for ([_][]const Edit{
        &.{ .{ .from = 4, .to = 5, .text = "" }, .{ .from = 0, .to = 1, .text = "" } },
        &.{ .{ .from = 0, .to = 3, .text = "" }, .{ .from = 2, .to = 4, .text = "" } },
        &.{.{ .from = 3, .to = 9, .text = "" }},
        &.{.{ .from = 3, .to = 2, .text = "" }},
    }) |edits| try testing.expectError(error.InvalidEdit, b.edit(local, edits));
    try expectText(&b, "abcdef");
    try testing.expectEqual(0, b.log.items.len);
    // Touching is fine: two cursors next to each other.
    try b.edit(local, &.{ .{ .from = 1, .to = 2, .text = "B" }, .{ .from = 2, .to = 3, .text = "C" } });
    try expectText(&b, "aBCdef");
}

test "anchors follow the text; bias decides at an insertion" {
    var b = try Buffer.init(testing.allocator, 0, "hello world");
    defer b.deinit();
    const before = try b.addAnchor(6, .left); // before "world"
    const after = try b.addAnchor(6, .right);
    const end = try b.addAnchor(11, .left);
    const inside = try b.addAnchor(8, .right); // in "world"
    try b.edit(local, &.{.{ .from = 6, .to = 6, .text = "big " }});
    try testing.expectEqual(6, b.offset(before));
    try testing.expectEqual(10, b.offset(after));
    try testing.expectEqual(15, b.offset(end));
    try testing.expectEqual(12, b.offset(inside));
    try b.edit(local, &.{.{ .from = 10, .to = 15, .text = "ZIG" }}); // world → ZIG
    try testing.expectEqual(13, b.offset(inside)); // right: past the new text
    try testing.expectEqual(13, b.offset(end));
    try testing.expectEqual(10, b.offset(after));
    b.removeAnchor(before);
    const again = try b.addAnchor(99, .left);
    try testing.expectEqual(@backingInt(before), @backingInt(again)); // slot reused
    try testing.expectEqual(b.len(), b.offset(again));
}

test "undo and redo a multi-cursor edit" {
    var b = try Buffer.init(testing.allocator, 0, "a b c");
    defer b.deinit();
    try b.edit(local, &.{ .{ .from = 0, .to = 1, .text = "xx" }, .{ .from = 2, .to = 3, .text = "" }, .{ .from = 4, .to = 5, .text = "yyy" } });
    try expectText(&b, "xx  yyy");
    try testing.expect(try b.undo(local));
    try expectText(&b, "a b c");
    try testing.expect(try b.redo(local));
    try expectText(&b, "xx  yyy");
    try testing.expect(try b.undo(local));
    try testing.expect(!try b.undo(local));
    try expectText(&b, "a b c");
    // A new edit drops what could be redone.
    try b.edit(local, &.{.{ .from = 0, .to = 0, .text = "!" }});
    try testing.expect(!try b.redo(local));
}

test "undo is per author and goes through others' edits elsewhere" {
    var b = try Buffer.init(testing.allocator, 0, "fn main() {}");
    defer b.deinit();
    const agent: Author = 1;
    try b.edit(local, &.{.{ .from = 3, .to = 7, .text = "start" }}); // fn start() {}
    try b.edit(agent, &.{.{ .from = 0, .to = 0, .text = "pub " }}); // pub fn start() {}
    try b.edit(agent, &.{.{ .from = 17, .to = 17, .text = "\n" }});
    try testing.expect(try b.undo(local)); // the user's rename, moved past "pub "
    try expectText(&b, "pub fn main() {}\n");
    try testing.expect(try b.undo(agent));
    try expectText(&b, "pub fn main() {}");
    try testing.expect(try b.redo(local));
    try expectText(&b, "pub fn start() {}");
}

test "undo refuses when someone else changed that text since" {
    var b = try Buffer.init(testing.allocator, 0, "let x = 1;");
    defer b.deinit();
    try b.edit(local, &.{.{ .from = 8, .to = 9, .text = "42" }}); // let x = 42;
    try b.edit(1, &.{.{ .from = 9, .to = 10, .text = "0" }}); // let x = 40;
    try testing.expectError(error.Conflict, b.undo(local));
    try expectText(&b, "let x = 40;");
    try testing.expect(!try b.undo(local)); // dropped
    try testing.expect(try b.undo(1));
    try expectText(&b, "let x = 42;");
}

test "a snapshot keeps the text it was taken at" {
    var b = try Buffer.init(testing.allocator, 0, "v1");
    defer b.deinit();
    var snap = b.snapshot();
    defer snap.deinit();
    try b.edit(local, &.{.{ .from = 1, .to = 2, .text = "2" }});
    try testing.expectEqual('1', snap.byteAt(1));
    try testing.expectEqual('2', b.text.byteAt(1));
}

test "random multi-cursor edits all undo back to the start and redo to the end" {
    var prng = std.Random.DefaultPrng.init(0xb0f);
    const rand = prng.random();
    var b = try Buffer.init(testing.allocator, 0, "the quick brown fox\njumps over\nthe lazy dog\n");
    defer b.deinit();
    const start = try b.text.dupe(testing.allocator, 0, b.len());
    defer testing.allocator.free(start);
    var edits: [4]Edit = undefined;
    for (0..200) |_| {
        // 1 to 4 sorted, non-overlapping edits.
        const want = 1 + rand.uintLessThan(usize, edits.len);
        var n: usize = 0;
        var at: usize = 0;
        while (n < want and at <= b.len()) : (n += 1) {
            const from = at + rand.uintAtMost(usize, @min(5, b.len() - at));
            const to = from + rand.uintAtMost(usize, @min(3, b.len() - from));
            edits[n] = .{ .from = from, .to = to, .text = ([_][]const u8{ "", "x", "yz", "\n" })[rand.uintLessThan(usize, 4)] };
            at = to + 1;
        }
        try b.edit(local, edits[0..n]);
    }
    const end = try b.text.dupe(testing.allocator, 0, b.len());
    defer testing.allocator.free(end);
    while (try b.undo(local)) {}
    try expectText(&b, start);
    while (try b.redo(local)) {}
    try expectText(&b, end);
}

test "running out of memory mid-edit changes nothing" {
    // Fail each allocation of a three-cursor edit in turn: the edit either
    // happens whole or not at all, and the history stays usable.
    var k: usize = 0;
    while (true) : (k += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
        var b = try Buffer.init(failing.allocator(), 0, "aaaa bbbb cccc");
        defer b.deinit();
        try b.edit(local, &.{.{ .from = 0, .to = 1, .text = "A" }});
        const a = try b.addAnchor(12, .left);
        failing.fail_index = failing.alloc_index + k;
        const result = b.edit(local, &.{ .{ .from = 0, .to = 1, .text = "X" }, .{ .from = 5, .to = 6, .text = "Y" }, .{ .from = 10, .to = 11, .text = "Z" } });
        if (result) |_| {
            try expectText(&b, "Xaaa Ybbb Zccc");
            break; // no allocation left to fail
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try expectText(&b, "Aaaa bbbb cccc");
            try testing.expectEqual(1, b.log.items.len);
            try testing.expectEqual(12, b.offset(a));
            failing.fail_index = std.math.maxInt(usize);
            try testing.expect(try b.undo(local));
            try expectText(&b, "aaaa bbbb cccc");
        }
    }
    try testing.expect(k > 3);
}

test "running out of memory in undo keeps the step to undo" {
    var k: usize = 0;
    while (true) : (k += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
        var b = try Buffer.init(failing.allocator(), 0, "abc");
        defer b.deinit();
        try b.edit(local, &.{.{ .from = 1, .to = 2, .text = "B" }});
        failing.fail_index = failing.alloc_index + k;
        if (b.undo(local)) |done| {
            try testing.expect(done);
            try expectText(&b, "abc");
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try expectText(&b, "aBc");
            failing.fail_index = std.math.maxInt(usize);
            try testing.expect(try b.undo(local));
            try expectText(&b, "abc");
            try testing.expect(try b.redo(local));
            try expectText(&b, "aBc");
        }
    }
}

test "typing merges into one undo step until something else happens" {
    var b = try Buffer.init(testing.allocator, 0, "");
    defer b.deinit();
    for ("abc") |c| try b.editWith(local, &.{.{ .from = b.len(), .to = b.len(), .text = &.{c} }}, .{ .merge = true });
    try b.edit(local, &.{.{ .from = 3, .to = 3, .text = " " }}); // not typing: its own step
    for ("de") |c| try b.editWith(local, &.{.{ .from = b.len(), .to = b.len(), .text = &.{c} }}, .{ .merge = true });
    try expectText(&b, "abc de");
    try testing.expect(try b.undo(local));
    try expectText(&b, "abc ");
    try testing.expect(try b.undo(local));
    try expectText(&b, "abc");
    try testing.expect(try b.undo(local));
    try expectText(&b, "");
    try testing.expect(try b.redo(local));
    try expectText(&b, "abc");
    // Another author's edit in between ends the step.
    try b.editWith(local, &.{.{ .from = 3, .to = 3, .text = "!" }}, .{ .merge = true });
    try b.edit(1, &.{.{ .from = 0, .to = 0, .text = ">" }});
    try b.editWith(local, &.{.{ .from = 5, .to = 5, .text = "?" }}, .{ .merge = true });
    try testing.expect(try b.undo(local));
    try expectText(&b, ">abc!");
}

test "typing inside the text just typed starts a new undo step" {
    var b = try Buffer.init(testing.allocator, 0, "");
    defer b.deinit();
    try b.editWith(local, &.{.{ .from = 0, .to = 0, .text = "hello" }}, .{ .merge = true });
    try b.editWith(local, &.{.{ .from = 3, .to = 3, .text = "X" }}, .{ .merge = true });
    try b.editWith(local, &.{.{ .from = 6, .to = 6, .text = "!" }}, .{ .merge = true }); // after it: joins X
    try expectText(&b, "helXlo!");
    try testing.expect(try b.undo(local));
    try expectText(&b, "hello");
    try testing.expect(try b.undo(local));
    try expectText(&b, "");
}

test "a long run of typing keeps its check for joining small" {
    var b = try Buffer.init(testing.allocator, 0, "");
    defer b.deinit();
    for (0..5000) |_| try b.editWith(local, &.{.{ .from = b.len(), .to = b.len(), .text = "x" }}, .{ .merge = true });
    try testing.expectEqual(1, b.groups.items.len);
    try testing.expectEqual(1, b.typing.items.len); // one range, not 5000
    try testing.expect(try b.undo(local));
    try testing.expectEqual(0, b.len());
}

test "a mark tells whether the text is as it was: undo back to it, it is again" {
    var b = try Buffer.init(testing.allocator, 0, "");
    defer b.deinit();
    try b.editWith(local, &.{.{ .from = 0, .to = 0, .text = "ab" }}, .{ .merge = true });
    b.endTyping(local); // saving ends the typing run
    const saved = try b.mark(local);
    try testing.expectEqual(saved, try b.mark(local));
    try b.editWith(local, &.{.{ .from = 2, .to = 2, .text = "c" }}, .{ .merge = true });
    try testing.expect(!std.meta.eql(saved, try b.mark(local)));
    _ = try b.undo(local);
    try testing.expectEqual(saved, try b.mark(local));
    _ = try b.undo(local);
    try testing.expect(!std.meta.eql(saved, try b.mark(local)));
    _ = try b.redo(local); // back to "ab": the redo stands for the group it redoes
    try testing.expectEqual(saved, try b.mark(local));
    // Someone else's edit changes the text too.
    var c = try Buffer.init(testing.allocator, 0, "x");
    defer c.deinit();
    const before = try c.mark(local);
    try c.edit(7, &.{.{ .from = 0, .to = 0, .text = "y" }});
    try testing.expect(!std.meta.eql(before, try c.mark(local)));
}

test "another author's typing after a mark changes the mark, even when it joins their step" {
    var b = try Buffer.init(testing.allocator, 0, "");
    defer b.deinit();
    try b.editWith(7, &.{.{ .from = 0, .to = 0, .text = "a" }}, .{ .merge = true });
    const saved = try b.mark(local);
    try b.editWith(7, &.{.{ .from = 1, .to = 1, .text = "b" }}, .{ .merge = true });
    try testing.expect(!std.meta.eql(saved, try b.mark(local)));
}
