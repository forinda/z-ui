// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The tray icon as an app asks for it (`Frame.tray`): a `Tray` built
//! each frame like any widget, its menu from `menu.Item`s (each one's
//! `action` fired when chosen in the tray, as in a window's menu), its
//! icon a `zui.icons.Icon` or a theme icon name. This file turns it into
//! what the bus side sends (`portal/tray.zig`): the menu flattened into
//! entries (`entries`), the icon drawn into ARGB pixmaps (`IconCache`,
//! only when the icon changes).
//!
//! What the user does comes back in the next frame: `Frame.tray_events`
//! (a click, a middle click, a scroll, a menu entry chosen), and the
//! chosen entries' actions through `action.dispatch`.
//!
//! Spec: https://www.freedesktop.org/wiki/Specifications/StatusNotifierItem/StatusNotifierItem/
//! (IconPixmap: ARGB32, network byte order).

const std = @import("std");
const wire_tray = @import("../platform/portal/tray.zig");
const menu = @import("../widgets/menu.zig");
const icons = @import("../icons/icons.zig");
const Color = @import("../render/color.zig").Color;
const Bitmap = @import("../render/Bitmap.zig");
const DrawList = @import("../render/DrawList.zig");
const Rasterizer = @import("../render/Rasterizer.zig");
const GlyphCache = @import("../font/GlyphCache.zig");
const software = @import("../render/software.zig");
const path = @import("../render/path.zig");

/// What a tray item asks of the user (`Tray.status`).
pub const Status = wire_tray.Status;
/// What kind of app shows the item (`Tray.category`).
pub const Category = wire_tray.Category;
/// What the user did with the tray icon (`Frame.tray_events`).
pub const Event = wire_tray.Event;

/// The tray icon a frame shows (`Frame.tray`). Borrowed for the frame.
pub const Tray = struct {
    /// What the app is known by among tray items ("org.example.Sync");
    /// hosts remember by it whether the user hid the icon. Read when the
    /// item registers (a change registers it again).
    id: []const u8,
    /// The app's name, for hosts that show it.
    title: []const u8 = "",
    status: Status = .active,
    category: Category = .application_status,
    /// The icon, drawn into pixmaps at `IconCache.sizes`; null for none.
    icon: ?icons.Icon = null,
    /// The color of the icon's `currentColor` shapes; null for the
    /// theme's text color. The panel's own colors aren't known to apps:
    /// pick one that reads on it, or use `icon_name`.
    icon_color: ?Color = null,
    /// An icon from the user's icon theme ("mail-unread"), which hosts
    /// prefer to `icon` when they have it; empty for none.
    icon_name: []const u8 = "",
    /// The tooltip's title and body; both empty for none.
    tooltip: []const u8 = "",
    tooltip_body: []const u8 = "",
    /// The menu shown on a right click: labels, separators, checks,
    /// disabled items, one level of submenus; an item's `action` stands
    /// for its label and state and fires when it's chosen.
    menu: []const menu.Item = &.{},
};

/// `items` flattened for the bus (`portal/tray.zig`'s `Entry`): each
/// item, then its submenu's items after it. Actions stand for their
/// items' label, enabled and checked state, as in a window's menu. In
/// `arena`.
pub fn entries(arena: std.mem.Allocator, items: []const menu.Item) error{OutOfMemory}![]const wire_tray.Entry {
    var out: std.ArrayList(wire_tray.Entry) = .empty;
    for (items, 0..) |it, i| {
        try out.append(arena, entryOf(it, 0, i, null));
        if (it.items.len == 0 or it.separator) continue;
        const parent: u16 = @intCast(@min(out.items.len, std.math.maxInt(u16))); // its id: index + 1
        for (it.items, 0..) |sub, k| try out.append(arena, entryOf(sub, parent, i, k));
    }
    return out.items;
}

/// `it` as an entry under `parent`, at `item` (and `sub`) among the
/// app's items.
fn entryOf(it: menu.Item, parent: u16, item: usize, sub: ?usize) wire_tray.Entry {
    const at = struct {
        fn cap(n: usize) u16 {
            return @intCast(@min(n, std.math.maxInt(u16)));
        }
    };
    if (it.separator) return .{ .parent = parent, .separator = true, .item = at.cap(item), .sub = if (sub) |k| at.cap(k) else null };
    const a = it.action;
    return .{
        .parent = parent,
        .label = if (a) |x| (if (x.label.len > 0) x.label else x.icon) else it.label,
        .enabled = if (a) |x| x.enabled else !it.disabled,
        .checked = if (a) |x| x.checked else it.checked,
        .action = if (a) |x| x.name else "",
        .item = at.cap(item),
        .sub = if (sub) |k| at.cap(k) else null,
    };
}

/// An icon drawn into ARGB pixmaps, kept until the icon changes.
pub const IconCache = struct {
    /// The sides drawn, in pixels: Lucide's grid and twice it, crisp on
    /// whole grid units; hosts scale the nearest.
    // ponytail: two sizes; more if a host shows blurry icons at its
    // panel's size.
    pub const sizes = [_]u16{ 24, 48 };

    key: u64 = 0,
    /// Owned: each `sizes[i]`² × 4 bytes, empty before the first draw.
    argb: [sizes.len][]u8 = @splat(&.{}),

    /// Frees the pixmaps.
    pub fn deinit(c: *IconCache, gpa: std.mem.Allocator) void {
        for (c.argb) |a| gpa.free(a);
        c.* = undefined;
    }

    /// `icon`'s pixmaps in `color`, drawn again only when the icon or
    /// the color changed. Borrowed from the cache until the next call.
    pub fn get(c: *IconCache, gpa: std.mem.Allocator, icon: icons.Icon, color: Color, r: *Rasterizer, glyphs: *GlyphCache) error{OutOfMemory}![sizes.len]wire_tray.Pixmap {
        // ponytail: an icon is told apart by where its shapes are (a
        // generated icon, or one the app keeps loaded) and its grid, not
        // by its path data: hash the shapes if apps edit icons in place.
        var h: std.hash.Wyhash = .init(0);
        std.hash.autoHash(&h, @intFromPtr(icon.shapes.ptr));
        std.hash.autoHash(&h, icon.shapes.len);
        for ([_]f32{ icon.x, icon.y, icon.width, icon.height }) |v| std.hash.autoHash(&h, @as(u32, @bitCast(v)));
        std.hash.autoHash(&h, color);
        const key = h.final() | 1; // never 0, the empty cache's
        if (key != c.key) {
            var next: [sizes.len][]u8 = @splat(&.{});
            errdefer for (next) |a| gpa.free(a);
            for (&next, sizes) |*a, side| a.* = try draw(gpa, icon, color, side, r, glyphs);
            for (c.argb) |a| gpa.free(a);
            c.argb = next;
            c.key = key;
        }
        var out: [sizes.len]wire_tray.Pixmap = undefined;
        for (&out, c.argb, sizes) |*m, a, side| m.* = .{ .width = side, .height = side, .argb = a };
        return out;
    }
};

/// `icon` drawn `side` × `side` pixels, its grid fit in and centered,
/// as `widgets.icon` draws it; ARGB32 big-endian, straight alpha. Caller
/// owns it.
fn draw(gpa: std.mem.Allocator, icon: icons.Icon, color: Color, side: u16, r: *Rasterizer, glyphs: *GlyphCache) error{OutOfMemory}![]u8 {
    const n = @as(usize, side) * side;
    const px = try gpa.alloc(u32, n);
    defer gpa.free(px);
    @memset(px, 0);
    var b: Bitmap = .{ .pixels = px, .width = side, .height = side, .stride = side };
    var list: DrawList = .{};
    defer list.deinit(gpa);
    var segs: std.ArrayList([]path.Segment) = .empty;
    defer {
        for (segs.items) |sg| gpa.free(sg);
        segs.deinit(gpa);
    }
    const size: f32 = @floatFromInt(side);
    if (icon.width > 0 and icon.height > 0) {
        const s = size / @max(icon.width, icon.height);
        const grid: path.Transform = .{ .a = s, .d = s, .e = @round((size - icon.width * s) / 2) - icon.x * s, .f = @round((size - icon.height * s) / 2) - icon.y * s };
        for (icon.shapes) |sh| {
            try segs.ensureUnusedCapacity(gpa, 1);
            const sg = icons.segments(gpa, sh.d) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Malformed => continue, // the rest still drawn
            };
            segs.appendAssumeCapacity(sg);
            var c = sh.color orelse color;
            if (sh.color == null) c.a = @intCast(@as(u16, color.a) * sh.tint_alpha / 255);
            try list.add(gpa, .{ .path = .{ .segments = sg, .paint = .{ .solid = c }, .rule = sh.rule, .stroke = sh.stroke, .transform = sh.transform.then(grid) } });
        }
    }
    software.render(gpa, list.commands.items, &b, r, glyphs) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {}, // nothing but paths: no clip to unbalance
    };
    const argb = try gpa.alloc(u8, n * 4);
    for (px, 0..) |p, i| {
        const a: u32 = p >> 24;
        const out = argb[i * 4 ..][0..4];
        if (a == 0) {
            out.* = .{ 0, 0, 0, 0 };
            continue;
        }
        // Premultiplied back to straight, rounded.
        out.* = .{ @intCast(a), straight(p >> 16, a), straight(p >> 8, a), straight(p, a) };
    }
    return argb;
}

fn straight(channel: u32, a: u32) u8 {
    return @intCast(@min(255, ((channel & 0xff) * 255 + a / 2) / a));
}

const testing = std.testing;
const Action = @import("action.zig").Action;

test "a menu flattened: items in order, a submenu's after its item, actions standing for their items" {
    const acts = [_]Action{
        .{ .name = "app.mute", .label = "Mute", .checked = true },
        .{ .name = "app.sync", .label = "Sync", .enabled = false },
        .{ .name = "app.recent-a", .label = "a.txt" },
    };
    const items = [_]menu.Item{
        .{ .label = "Open", .checked = false },
        .{ .separator = true },
        .{ .action = &acts[0] },
        .{ .action = &acts[1] },
        .{ .label = "Recent", .items = &.{ .{ .action = &acts[2] }, .{ .label = "b.txt", .disabled = true, .items = &.{.{ .label = "deeper" }} } } },
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const e = try entries(arena.allocator(), &items);
    try testing.expectEqual(7, e.len);
    try testing.expectEqualStrings("Open", e[0].label);
    try testing.expectEqual(false, e[0].checked.?);
    try testing.expectEqualStrings("", e[0].action);
    try testing.expect(e[1].separator);
    try testing.expectEqualStrings("Mute", e[2].label);
    try testing.expectEqual(true, e[2].checked.?);
    try testing.expectEqualStrings("app.mute", e[2].action);
    try testing.expect(!e[3].enabled);
    try testing.expectEqualStrings("Recent", e[4].label);
    try testing.expectEqual(0, e[4].parent);
    try testing.expectEqual(5, e[5].parent);
    try testing.expectEqualStrings("a.txt", e[5].label);
    try testing.expectEqualStrings("app.recent-a", e[5].action);
    try testing.expectEqual(4, e[5].item);
    try testing.expectEqual(0, e[5].sub.?);
    try testing.expectEqual(5, e[6].parent);
    try testing.expect(!e[6].enabled);
    try testing.expectEqual(1, e[6].sub.?);
    try testing.expectEqual(null, e[4].sub);
}

/// A 24 × 24 icon: a filled square in its middle, tinted.
const test_icon: icons.Icon = .{ .width = 24, .height = 24, .shapes = &.{.{ .d = "M6 6L18 6L18 18L6 18Z" }} };

test "an icon drawn into pixmaps: ARGB big-endian, not premultiplied, clear outside its shapes" {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var glyphs: GlyphCache = .init(testing.allocator, 1 << 16);
    defer glyphs.deinit();
    var c: IconCache = .{};
    defer c.deinit(testing.allocator);
    const maps = try c.get(testing.allocator, test_icon, .hexa(0x3366cc80), &r, &glyphs);
    for (maps, IconCache.sizes) |m, side| {
        try testing.expectEqual(side, m.width);
        try testing.expectEqual(side, m.height);
        try testing.expectEqual(@as(usize, side) * side * 4, m.argb.len);
        // A corner is clear; the middle is the color, straight alpha.
        try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, m.argb[0..4]);
        const mid = (@as(usize, side / 2) * side + side / 2) * 4;
        try testing.expectEqual(0x80, m.argb[mid]);
        try testing.expectApproxEqAbs(@as(f32, 0x33), @as(f32, @floatFromInt(m.argb[mid + 1])), 2);
        try testing.expectApproxEqAbs(@as(f32, 0x66), @as(f32, @floatFromInt(m.argb[mid + 2])), 2);
        try testing.expectApproxEqAbs(@as(f32, 0xcc), @as(f32, @floatFromInt(m.argb[mid + 3])), 2);
    }
    // The same icon again: the same pixmaps, not drawn again.
    const again = try c.get(testing.allocator, test_icon, .hexa(0x3366cc80), &r, &glyphs);
    try testing.expectEqual(maps[0].argb.ptr, again[0].argb.ptr);
    // Another color: drawn again.
    const white = try c.get(testing.allocator, test_icon, .hex(0xffffff), &r, &glyphs);
    const mid = (12 * 24 + 12) * 4;
    try testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0xff, 0xff }, white[0].argb[mid..][0..4]);
}

fn drawIcon(gpa: std.mem.Allocator) !void {
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var glyphs: GlyphCache = .init(gpa, 1 << 16);
    defer glyphs.deinit();
    var c: IconCache = .{};
    defer c.deinit(gpa);
    _ = try c.get(gpa, test_icon, .hex(0xffffff), &r, &glyphs);
    _ = try c.get(gpa, test_icon, .hex(0x000000), &r, &glyphs);
}

test "drawing an icon runs out of memory cleanly at every allocation" {
    // Lists that grow in place or not change the count from run to run:
    // never growing keeps it the same (as software.zig's own test).
    try testing.checkAllAllocationFailures(@import("../widgets/test_ui.zig").no_growth, drawIcon, .{});
}
