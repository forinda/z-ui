// SPDX-License-Identifier: MIT

//! Build counts per widget (#1143): how often each of the builder's
//! nodes was built, how often a frame went by without it, and the time
//! spent building it (its children's too: a container's time holds
//! theirs, as a profiler's total). Off by default and then costing a
//! branch a node; on through the debug server's `counts` (`zui counts`),
//! reset around an interaction to see what it rebuilt.
//!
//! ponytail: the builder's nodes only; widgets an app calls by hand
//! aren't counted. Add a hook in `Frame.interact` if apps need them.

const std = @import("std");

/// A node's numbers.
pub const Entry = struct {
    /// What it is: the builder's kind name, cut.
    kind: [16]u8 = @splat(0),
    kind_len: u8 = 0,
    /// Its text (a label's, a button's), cut at `max_text` bytes.
    text: [max_text]u8 = @splat(0),
    text_len: u8 = 0,
    /// Frames built in (a frame built twice counts twice).
    built: u64 = 0,
    /// Frames since it was first counted that didn't build it.
    skipped: u64 = 0,
    /// Time building it, in ns.
    ns: u64 = 0,
    /// The frame it was last built in.
    seen: u64 = 0,
};

/// How much of a node's text is kept.
pub const max_text = 32;
/// Nodes counted at most; past it new ones aren't (`dropped`).
pub const max_entries = 4096;
/// Entries `jsonStringify` lists, the most built first.
pub const max_listed = 256;

/// The counts, kept across frames while `on`.
pub const Counts = struct {
    gpa: std.mem.Allocator,
    on: bool = false,
    map: std.AutoHashMapUnmanaged(u64, Entry) = .empty,
    /// Frames counted since the last reset.
    frames: u64 = 0,
    /// Nodes not counted: past `max_entries`, or out of memory.
    dropped: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Counts {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Counts) void {
        c.map.deinit(c.gpa);
    }

    /// Forgets every count; `on` stays as it is.
    pub fn reset(c: *Counts) void {
        c.map.clearRetainingCapacity();
        c.frames = 0;
        c.dropped = 0;
    }

    /// Turns counting on or off; off frees what was counted.
    pub fn set(c: *Counts, on: bool) void {
        c.on = on;
        if (!on) {
            c.map.clearAndFree(c.gpa);
            c.frames = 0;
            c.dropped = 0;
        }
    }

    /// A frame begins: the nodes it builds count against it.
    pub fn beginFrame(c: *Counts) void {
        if (c.on) c.frames += 1;
    }

    /// Node `key` (its kind and text) built in `ns`.
    pub fn built(c: *Counts, key: u64, kind: []const u8, text: []const u8, ns: u64) void {
        if (!c.on) return;
        if (c.map.count() >= max_entries and !c.map.contains(key)) {
            c.dropped += 1;
            return;
        }
        const gop = c.map.getOrPut(c.gpa, key) catch {
            c.dropped += 1;
            return;
        };
        const e = gop.value_ptr;
        if (!gop.found_existing) {
            e.* = .{ .seen = c.frames };
            e.kind_len = @intCast(@min(kind.len, e.kind.len));
            @memcpy(e.kind[0..e.kind_len], kind[0..e.kind_len]);
            const t = cut(text, max_text);
            e.text_len = @intCast(t.len);
            @memcpy(e.text[0..t.len], t);
            e.skipped = c.frames -| 1; // frames counted before it came
        } else if (e.seen + 1 < c.frames) {
            e.skipped += c.frames - e.seen - 1;
        }
        e.built +|= 1;
        e.ns +|= ns;
        e.seen = c.frames;
    }

    /// The entries, skipped counts brought up to now, the most built
    /// first (then the longest), at most `max_listed`, in `arena`.
    pub fn list(c: *const Counts, arena: std.mem.Allocator) error{OutOfMemory}![]Listed {
        var all: std.ArrayList(Listed) = .empty;
        try all.ensureTotalCapacity(arena, c.map.count());
        var it = c.map.iterator();
        while (it.next()) |kv| {
            var e = kv.value_ptr.*;
            e.skipped += c.frames -| e.seen;
            all.appendAssumeCapacity(.{ .key = kv.key_ptr.*, .entry = e });
        }
        std.mem.sort(Listed, all.items, {}, struct {
            fn lt(_: void, a: Listed, b: Listed) bool {
                if (a.entry.built != b.entry.built) return a.entry.built > b.entry.built;
                if (a.entry.ns != b.entry.ns) return a.entry.ns > b.entry.ns;
                return a.key < b.key;
            }
        }.lt);
        return all.items[0..@min(all.items.len, max_listed)];
    }
};

/// An entry with its key, for `list`.
pub const Listed = struct {
    key: u64,
    entry: Entry,

    pub fn jsonStringify(l: Listed, w: *std.json.Stringify) std.json.Stringify.Error!void {
        const e = l.entry;
        try w.write(.{ .id = l.key, .kind = e.kind[0..e.kind_len], .text = e.text[0..e.text_len], .built = e.built, .skipped = e.skipped, .ns = e.ns });
    }
};

/// `text` cut to at most `n` bytes on a character.
fn cut(text: []const u8, n: usize) []const u8 {
    if (text.len <= n) return text;
    var end = n;
    while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    return text[0..end];
}

const testing = std.testing;

test "counts: built, skipped by frames that didn't build it, time; reset; off costs nothing" {
    var c: Counts = .init(testing.allocator);
    defer c.deinit();
    c.built(1, "button", "Save", 10);
    try testing.expectEqual(0, c.map.count()); // off
    c.set(true);
    c.beginFrame();
    c.built(1, "button", "Save", 10);
    c.built(2, "label", "Hello", 5);
    c.beginFrame();
    c.built(1, "button", "Save", 20);
    c.beginFrame();
    c.beginFrame();
    c.built(2, "label", "Hello", 5);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const got = try c.list(arena_state.allocator());
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(1, got[0].key);
    try testing.expectEqual(2, got[0].entry.built);
    try testing.expectEqual(2, got[0].entry.skipped); // frames 3 and 4
    try testing.expectEqual(30, got[0].entry.ns);
    try testing.expectEqual(2, got[1].entry.skipped); // frames 2 and 3
    c.reset();
    try testing.expectEqual(0, c.map.count());
    try testing.expect(c.on);
    c.set(false);
    try testing.expect(!c.on);
}

test "counts: text cut on a character, past max_entries dropped" {
    var c: Counts = .init(testing.allocator);
    defer c.deinit();
    c.set(true);
    c.beginFrame();
    c.built(1, "label_with_a_long_kind_name", "ééééééééééééééééééééé", 0);
    const e = c.map.get(1).?;
    try testing.expect(std.unicode.utf8ValidateSlice(e.text[0..e.text_len]));
    try testing.expectEqual(16, e.kind_len);
    for (2..max_entries + 5) |i| c.built(i, "x", "", 0);
    try testing.expectEqual(max_entries, c.map.count());
    try testing.expect(c.dropped >= 4);
}

test "counts: out of memory drops, never fails" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var c: Counts = .init(failing.allocator());
    defer c.deinit();
    c.set(true);
    c.beginFrame();
    c.built(1, "x", "", 0);
    try testing.expectEqual(1, c.dropped);
}
