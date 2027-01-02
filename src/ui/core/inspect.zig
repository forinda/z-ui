// SPDX-License-Identifier: MIT

//! The inspector (#1146): pick a point of the window, get what's there:
//! the builder's node (its kind, style by name, text, path id and build
//! count), the widget's input region (its id, rect, what it senses), the
//! semantic node (role, name, states, bounds) and the widget's state
//! (hovered, pressed, focused), from the last frame shown. The debug
//! server's `inspect` (`zui inspect x,y`): `{on: true}` starts pick mode
//! (the builder's nodes recorded each frame), `{x, y}` picks. Reading
//! only: nothing is changed, so read-only debug clients may use it.
//!
//! ponytail: the main window's frames only; the resolved style's tokens
//! aren't listed (its name and state are). Record `common.Look` per id if
//! tools need them.

const std = @import("std");
const Rect = @import("../render/DrawList.zig").Rect;
const input = @import("input.zig");
const semantics = @import("semantics.zig");
const Id = @import("id.zig").Id;

/// A builder node as the last frame laid it out.
pub const Picked = struct {
    rect: Rect,
    /// The builder's kind name (static).
    kind: []const u8,
    style: [max_text]u8 = @splat(0),
    style_len: u8 = 0,
    text: [max_text]u8 = @splat(0),
    text_len: u8 = 0,
    path: u64,
};

pub const max_text = 32;
/// Builder nodes recorded a frame, at most.
pub const max_nodes = 8192;

/// Pick mode's state, kept by `Ui`.
pub const Inspector = struct {
    gpa: std.mem.Allocator,
    on: bool = false,
    /// This frame's nodes, as the builder lays them out.
    building: std.ArrayList(Picked) = .empty,
    /// The last frame shown's.
    shown: std.ArrayList(Picked) = .empty,

    pub fn init(gpa: std.mem.Allocator) Inspector {
        return .{ .gpa = gpa };
    }

    pub fn deinit(i: *Inspector) void {
        i.building.deinit(i.gpa);
        i.shown.deinit(i.gpa);
    }

    /// Pick mode on or off; off frees what it kept.
    pub fn set(i: *Inspector, on: bool) void {
        i.on = on;
        if (!on) {
            i.building.clearAndFree(i.gpa);
            i.shown.clearAndFree(i.gpa);
        }
    }

    /// A frame begins: what it lays out is recorded anew.
    pub fn beginFrame(i: *Inspector) void {
        i.building.clearRetainingCapacity();
    }

    /// The frame was shown: its nodes are what `at` picks from.
    pub fn shownFrame(i: *Inspector) void {
        std.mem.swap(std.ArrayList(Picked), &i.building, &i.shown);
    }

    /// A node laid out at `rect`; past `max_nodes` or out of memory left
    /// out.
    pub fn add(i: *Inspector, rect: Rect, kind: []const u8, style: []const u8, text: []const u8, path: u64) void {
        if (!i.on or i.building.items.len >= max_nodes) return;
        var p: Picked = .{ .rect = rect, .kind = kind, .path = path };
        const st = cut(style);
        p.style_len = @intCast(st.len);
        @memcpy(p.style[0..st.len], st);
        const t = cut(text);
        p.text_len = @intCast(t.len);
        @memcpy(p.text[0..t.len], t);
        i.building.append(i.gpa, p) catch {};
    }

    /// The deepest (smallest) builder node holding `(x, y)`, the
    /// latest built on a tie (drawn over the others).
    pub fn nodeAt(i: *const Inspector, x: f32, y: f32) ?Picked {
        var best: ?Picked = null;
        for (i.shown.items) |p| if (holds(p.rect, x, y)) {
            if (best == null or area(p.rect) <= area(best.?.rect)) best = p;
        };
        return best;
    }
};

/// The topmost region at `(x, y)`, window pixels (the last added: drawn
/// on top), its clip and transform as input sees them (`Region.hits`).
pub fn regionAt(regions: []const input.Region, x: f32, y: f32) ?input.Region {
    var i = regions.len;
    while (i > 0) {
        i -= 1;
        if (regions[i].hits(.{ .x = x, .y = y })) return regions[i];
    }
    return null;
}

/// The deepest semantic node holding `(x, y)`: of the topmost layer,
/// the smallest, never a clipped one.
pub fn semanticAt(nodes: []const semantics.Node, x: f32, y: f32) ?usize {
    var best: ?usize = null;
    for (nodes, 0..) |n, at| {
        if (n.state.clipped or !holds(n.bounds, x, y)) continue;
        if (best) |b| {
            const o = nodes[b];
            if (n.layer < o.layer) continue;
            if (n.layer == o.layer and area(n.bounds) > area(o.bounds)) continue;
        }
        best = at;
    }
    return best;
}

fn holds(r: Rect, x: f32, y: f32) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}

fn area(r: Rect) f32 {
    return r.w * r.h;
}

fn cut(text: []const u8) []const u8 {
    if (text.len <= max_text) return text;
    var end: usize = max_text;
    while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    return text[0..end];
}

const testing = std.testing;

test "inspector: the smallest node at a point, the topmost region, the deepest semantic node" {
    var i: Inspector = .init(testing.allocator);
    defer i.deinit();
    i.add(.{ .x = 0, .y = 0, .w = 100, .h = 100 }, "column", "", "", 1);
    try testing.expectEqual(0, i.building.items.len); // off
    i.set(true);
    i.beginFrame();
    i.add(.{ .x = 0, .y = 0, .w = 100, .h = 100 }, "column", "", "", 1);
    i.add(.{ .x = 10, .y = 10, .w = 40, .h = 20 }, "button", "card", "Save", 2);
    try testing.expect(i.nodeAt(15, 15) == null); // not shown yet
    i.shownFrame();
    try testing.expectEqualStrings("button", i.nodeAt(15, 15).?.kind);
    const b = i.nodeAt(15, 15).?;
    try testing.expectEqualStrings("card", b.style[0..b.style_len]);
    try testing.expectEqualStrings("column", i.nodeAt(80, 80).?.kind);
    try testing.expect(i.nodeAt(200, 5) == null);
    const regions = [_]input.Region{
        .{ .id = @fromBackingInt(@intCast(1)), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{} },
        .{ .id = @fromBackingInt(@intCast(2)), .rect = .{ .x = 10, .y = 10, .w = 40, .h = 20 }, .sense = .{ .click = true } },
    };
    try testing.expectEqual(@as(Id, @fromBackingInt(@intCast(2))), regionAt(&regions, 15, 15).?.id);
    try testing.expectEqual(@as(Id, @fromBackingInt(@intCast(1))), regionAt(&regions, 80, 80).?.id);
    i.set(false);
    try testing.expectEqual(0, i.shown.items.len);
}
