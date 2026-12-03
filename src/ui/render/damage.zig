// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Dirty rectangles: which pixels a frame changes. `diff` compares two
//! draw lists command by command; what differs (with the clip each
//! command draws under) is damage: the pixels those commands cover, in the
//! old list and the new one. Only that area needs repainting, and only
//! that area is reported to the compositor (wl_surface.damage_buffer,
//! https://wayland.app/protocols/wayland#wl_surface:request:damage_buffer).
//!
//! `Tracker` adds double buffering: the buffer drawn now last showed the
//! frame before the previous one, so it also repaints what changed while
//! the other buffer was on screen.

const std = @import("std");
const DrawList = @import("DrawList.zig");
const Command = DrawList.Command;

/// Pixels [x0, x1) × [y0, y1).
pub const Area = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    /// The smallest area holding both (`a` may be none).
    pub fn join(a: ?Area, b: Area) Area {
        const x = a orelse return b;
        return .{ .x0 = @min(x.x0, b.x0), .y0 = @min(x.y0, b.y0), .x1 = @max(x.x1, b.x1), .y1 = @max(x.y1, b.y1) };
    }

    /// Where both overlap, or null.
    pub fn meet(a: Area, b: Area) ?Area {
        const r: Area = .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
        return if (r.x0 < r.x1 and r.y0 < r.y1) r else null;
    }

    /// The pixels a rect touches, edges rounded outward.
    pub fn around(rc: DrawList.Rect) Area {
        return .{ .x0 = pixel(@floor(rc.x)), .y0 = pixel(@floor(rc.y)), .x1 = pixel(@ceil(rc.x + rc.w)), .y1 = pixel(@ceil(rc.y + rc.h)) };
    }
};

fn pixel(v: f32) i32 {
    return @intFromFloat(std.math.clamp(v, -1e9, 1e9));
}

/// Deepest clip nesting followed; deeper lists count as all damaged.
const max_clips = 64;

/// What changes on `screen` going from `prev` to `cur`: null when they
/// draw the same. Lists are compared position by position, so a command
/// inserted early damages everything after it.
// ponytail: one rectangle around all changes, and no matching of moved
// or inserted commands; keep a few rectangles, or match by widget, if
// two far-apart changes (a caret and a status bar) repaint too much.
pub fn diff(prev: []const Command, cur: []const Command, screen: Area) ?Area {
    var old: Clips = .{ .clip = screen };
    var new: Clips = .{ .clip = screen };
    var damage: ?Area = null;
    for (0..@max(prev.len, cur.len)) |i| {
        const a: ?Command = if (i < prev.len) prev[i] else null;
        const b: ?Command = if (i < cur.len) cur[i] else null;
        // Each command with the clip it draws under.
        const clip_a = old.clip;
        const clip_b = new.clip;
        if (a) |c| old.follow(c) catch return screen;
        if (b) |c| new.follow(c) catch return screen;
        const same = a != null and b != null and std.meta.eql(a.?, b.?) and std.meta.eql(clip_a, clip_b);
        if (same) continue;
        if (a) |c| if (bounds(c)) |area| if (area.meet(clip_a)) |hit| {
            damage = .join(damage, hit);
        };
        if (b) |c| if (bounds(c)) |area| if (area.meet(clip_b)) |hit| {
            damage = .join(damage, hit);
        };
    }
    if (old.depth != 0 or new.depth != 0) return screen;
    return damage;
}

/// The clip stack while walking a list, as the renderer keeps it.
const Clips = struct {
    clip: Area,
    stack: [max_clips]Area = undefined,
    depth: usize = 0,

    fn follow(c: *Clips, cmd: Command) error{UnbalancedClip}!void {
        switch (cmd) {
            .push_clip => |rc| {
                if (c.depth == max_clips) return error.UnbalancedClip;
                c.stack[c.depth] = c.clip;
                c.depth += 1;
                // The renderer rounds clips to the nearest pixel.
                const r: Area = .{ .x0 = round(rc.x), .y0 = round(rc.y), .x1 = round(rc.x + rc.w), .y1 = round(rc.y + rc.h) };
                c.clip = .{ .x0 = @max(c.clip.x0, r.x0), .y0 = @max(c.clip.y0, r.y0), .x1 = @min(c.clip.x1, r.x1), .y1 = @min(c.clip.y1, r.y1) };
            },
            .pop_clip => {
                if (c.depth == 0) return error.UnbalancedClip;
                c.depth -= 1;
                c.clip = c.stack[c.depth];
            },
            else => {},
        }
    }

    fn round(v: f32) i32 {
        return pixel(@round(v));
    }
};

/// The pixels `cmd` may change, or null for none (clip commands).
pub fn bounds(cmd: Command) ?Area {
    return switch (cmd) {
        .rect => |c| .around(c.rect),
        .border => |c| .around(c.rect),
        .shadow => |c| blk: {
            const reach = c.spread + 1.5 * @max(0, c.blur); // spread, then 3 sigma
            break :blk .around(.{ .x = c.rect.x - reach, .y = c.rect.y - reach, .w = c.rect.w + 2 * reach, .h = c.rect.h + 2 * reach });
        },
        .line => |c| blk: {
            const half = c.width / 2;
            break :blk .around(.{
                .x = @min(c.from.x, c.to.x) - half,
                .y = @min(c.from.y, c.to.y) - half,
                .w = @abs(c.to.x - c.from.x) + c.width,
                .h = @abs(c.to.y - c.from.y) + c.width,
            });
        },
        .image => |c| .around(c.rect),
        // ponytail: a box around the pen sized from the font size (1.5×
        // above the baseline, 0.5× below and left, 2× right), not the
        // glyph's own: generous, so a typed letter repaints a few of its
        // neighbours. Ask the glyph cache if that shows.
        .glyph => |c| .around(.{ .x = c.x - c.size / 2, .y = c.y - 1.5 * c.size, .w = 2.5 * c.size, .h = 2 * c.size }),
        .push_clip, .pop_clip => null,
    };
}

/// Damage across frames for a window with two buffers.
pub const Tracker = struct {
    /// The last frame's commands.
    prev: std.ArrayList(Command) = .empty,
    width: i32 = -1,
    height: i32 = -1,
    /// What each buffer missed while the other was shown.
    owed: [2]?Area = .{ null, null },

    pub fn deinit(t: *Tracker, gpa: std.mem.Allocator) void {
        t.prev.deinit(gpa);
    }

    /// What to repaint in `buffer` (`width` × `height` pixels) to show
    /// `cmds`, or null when they look like the last frame: nothing to
    /// draw or show. A new size repaints everything.
    pub fn next(t: *Tracker, gpa: std.mem.Allocator, cmds: []const Command, buffer: u1, width: i32, height: i32) error{OutOfMemory}!?Area {
        const whole: Area = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
        var change: ?Area = null;
        if (width != t.width or height != t.height) {
            // New buffers (the window recreates them): nothing in either.
            t.width = width;
            t.height = height;
            t.owed = .{ whole, whole };
            change = whole;
        } else change = diff(t.prev.items, cmds, whole);
        t.prev.clearRetainingCapacity();
        try t.prev.appendSlice(gpa, cmds);
        const c = change orelse return null;
        const area = Area.join(t.owed[buffer], c);
        t.owed[buffer] = null;
        t.owed[1 - buffer] = .join(t.owed[1 - buffer], c);
        return area;
    }
};

const testing = std.testing;
const Color = @import("color.zig").Color;

const test_screen: Area = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 80 };
const white = Color.hex(0xffffff);

fn rect(x: f32, y: f32, w: f32, h: f32) Command {
    return .{ .rect = .{ .rect = .{ .x = x, .y = y, .w = w, .h = h }, .color = white } };
}

test "the same list damages nothing" {
    const list = [_]Command{ rect(0, 0, 100, 80), rect(10, 10, 5, 5) };
    try testing.expectEqual(null, diff(&list, &list, test_screen));
}

test "a changed command damages where it was and where it is" {
    const before = [_]Command{ rect(0, 0, 100, 80), rect(10, 10, 5, 5) };
    const after = [_]Command{ rect(0, 0, 100, 80), rect(30, 20, 5.5, 5) };
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 36, .y1 = 25 }, diff(&before, &after, test_screen).?);
}

test "added and removed commands damage what they cover, within the screen" {
    const short = [_]Command{rect(0, 0, 100, 80)};
    const long = [_]Command{ rect(0, 0, 100, 80), rect(90, 70, 20, 20) };
    try testing.expectEqual(Area{ .x0 = 90, .y0 = 70, .x1 = 100, .y1 = 80 }, diff(&short, &long, test_screen).?);
    try testing.expectEqual(Area{ .x0 = 90, .y0 = 70, .x1 = 100, .y1 = 80 }, diff(&long, &short, test_screen).?);
}

test "a changed clip damages what draws under it, clipped" {
    const before = [_]Command{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 20, .h = 20 } }, rect(0, 0, 50, 50), .pop_clip };
    const after = [_]Command{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 30, .h = 20 } }, rect(0, 0, 50, 50), .pop_clip };
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 30, .y1 = 20 }, diff(&before, &after, test_screen).?);
    // Unbalanced or too deep: everything.
    try testing.expectEqual(test_screen, diff(&.{}, &.{.pop_clip}, test_screen).?);
}

test "bounds reach as far as each command draws" {
    try testing.expectEqual(Area{ .x0 = 1, .y0 = 2, .x1 = 5, .y1 = 7 }, bounds(rect(1.5, 2, 3, 4.5)).?);
    // A shadow: grown by the spread, then 3 sigma (blur / 2) of blur.
    const shadow: Command = .{ .shadow = .{ .rect = .{ .x = 20, .y = 20, .w = 10, .h = 10 }, .color = white, .blur = 4, .spread = 1 } };
    try testing.expectEqual(Area{ .x0 = 13, .y0 = 13, .x1 = 37, .y1 = 37 }, bounds(shadow).?);
    // A line: its ends, padded by half its width.
    const line: Command = .{ .line = .{ .from = .{ .x = 10, .y = 10 }, .to = .{ .x = 20, .y = 10 }, .width = 2, .color = white } };
    try testing.expectEqual(Area{ .x0 = 9, .y0 = 9, .x1 = 21, .y1 = 11 }, bounds(line).?);
    // A glyph: generously around the pen (accents above, descenders
    // below, wide glyphs to the right).
    const glyph: Command = .{ .glyph = .{ .font = 0, .glyph = 1, .size = 10, .x = 50, .y = 40, .color = white } };
    const g = bounds(glyph).?;
    try testing.expect(g.x0 <= 50 - 5 and g.x1 >= 50 + 15 and g.y0 <= 40 - 15 and g.y1 >= 40 + 5);
    try testing.expectEqual(null, bounds(.pop_clip));
}

test "each buffer repaints what changed since it was last drawn" {
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    const a = [_]Command{ rect(0, 0, 100, 80), rect(10, 10, 5, 5) };
    const b = [_]Command{ rect(0, 0, 100, 80), rect(40, 40, 5, 5) };
    // Both buffers start empty: each is painted whole the first time.
    try testing.expectEqual(test_screen, (try t.next(testing.allocator, &a, 0, 100, 80)).?);
    try testing.expectEqual(test_screen, (try t.next(testing.allocator, &b, 1, 100, 80)).?);
    // Back to `a` in buffer 0, which already shows `a`: but the test_screen
    // shows `b`, so the change is drawn and shown.
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 45, .y1 = 45 }, (try t.next(testing.allocator, &a, 0, 100, 80)).?);
    // Nothing new: nothing to draw.
    try testing.expectEqual(null, try t.next(testing.allocator, &a, 1, 100, 80));
    // A change, drawn into buffer 1: it also owes the a → b → a changes
    // it missed while buffer 0 was shown.
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 45, .y1 = 45 }, (try t.next(testing.allocator, &b, 1, 100, 80)).?);
    // A new size repaints everything.
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 120, .y1 = 80 }, (try t.next(testing.allocator, &b, 0, 120, 80)).?);
}
