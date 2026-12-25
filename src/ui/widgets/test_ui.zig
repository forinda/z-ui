// SPDX-License-Identifier: MIT

//! Test-only: a `Ui` with the bundled sans font as its widget font, and
//! helpers to render a frame into a bitmap for golden images.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Font = @import("../font/Font.zig");
const Face = @import("../text/measure.zig").Face;
const Bitmap = @import("../render/Bitmap.zig");
const DrawList = @import("../render/DrawList.zig");

const testing = std.testing;

/// `testing.allocator` that never resizes a block in place, for
/// `checkAllAllocationFailures` over whole frames. Whether a block grows
/// or shrinks in place depends on what lies around it in memory (macOS's
/// 16 KiB pages differ from Linux's; ReleaseSafe's testing allocator
/// shrinks a block in place or not by where it landed, #545), and a
/// resize that fails falls back to an allocation, so the count
/// `checkAllAllocationFailures` relies on would change from run to run
/// (`NondeterministicMemoryUsage`). Refusing every change of size makes
/// it the same on every system and in every mode.
pub const no_growth: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = struct {
        fn f(_: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
            return testing.allocator.rawAlloc(len, a, ra);
        }
    }.f,
    .resize = struct {
        fn f(_: *anyopaque, m: []u8, _: std.mem.Alignment, len: usize, _: usize) bool {
            return len == m.len;
        }
    }.f,
    .remap = struct {
        fn f(_: *anyopaque, m: []u8, _: std.mem.Alignment, len: usize, _: usize) ?[*]u8 {
            return if (len == m.len) m.ptr else null;
        }
    }.f,
    .free = struct {
        fn f(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
            testing.allocator.rawFree(m, a, ra);
        }
    }.f,
} };

test "no_growth refuses to grow or shrink a block in place, and still frees and leaks nothing" {
    const b = try no_growth.alloc(u8, 64 << 10);
    try testing.expect(!no_growth.resize(b, 128 << 10));
    try testing.expect(no_growth.remap(b, 128 << 10) == null);
    // #545: shrinking in place too: whether a block shrinks in place
    // depends on where it landed (ReleaseSafe's testing allocator).
    try testing.expect(!no_growth.resize(b, 32 << 10));
    try testing.expect(no_growth.remap(b, 32 << 10) == null);
    const small = try no_growth.alloc(u8, 364);
    defer no_growth.free(small);
    try testing.expect(!no_growth.resize(small, 168));
    try testing.expect(no_growth.remap(small, 168) == null);
    try testing.expect(no_growth.resize(small, 364)); // the same size is no change
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(no_growth);
    try list.appendNTimes(no_growth, 1, 100_000);
    try testing.expectEqual(100_000, list.items.len);
    no_growth.free(b);
}

pub const TestUi = struct {
    ui: Ui,
    sans: Font,
    faces: [1]Face,

    /// Sets `t` up in place (`faces` points into it).
    pub fn init(t: *TestUi) !void {
        t.ui = Ui.init(testing.allocator);
        t.sans = try Font.parse(@import("../font/bundled.zig").sans);
        t.faces = .{.{ .font = &t.sans, .id = try t.ui.glyphs.addFont(t.sans) }};
        t.ui.faces = &t.faces;
    }

    pub fn deinit(t: *TestUi) void {
        t.ui.deinit();
    }

    /// A new frame, `w` × `h` pixels at `scale`.
    pub fn frame(t: *TestUi, w: f32, h: f32, scale: f32) !Ui.Frame {
        return t.ui.begin(w, h, scale);
    }

    /// Ends `f` (layers go on top) and renders it over the theme's
    /// background; caller frees `pixels`.
    pub fn render(t: *TestUi, f: *Ui.Frame) !Bitmap {
        try f.end();
        const w: usize = @intFromFloat(f.width);
        const h: usize = @intFromFloat(f.height);
        const px = try testing.allocator.alloc(u32, w * h);
        var b: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w };
        b.clear(f.theme.colors.background);
        try t.ui.render(f, &b);
        return b;
    }
};

/// The glyph commands in `f`'s draw list.
pub fn glyphs(f: *const Ui.Frame) usize {
    var n: usize = 0;
    for (f.list.commands.items) |c| n += @intFromBool(c == .glyph);
    return n;
}

/// The first command of kind `tag` in `f`'s draw list.
pub fn first(f: *const Ui.Frame, comptime tag: std.meta.Tag(DrawList.Command)) ?@FieldType(DrawList.Command, @tagName(tag)) {
    return firstIn(f.list.commands.items, tag);
}

/// The first command of kind `tag` in `cmds` (a popup's own layer:
/// `Frame.native_layers`), or null.
pub fn firstIn(cmds: []const DrawList.Command, comptime tag: std.meta.Tag(DrawList.Command)) ?@FieldType(DrawList.Command, @tagName(tag)) {
    for (cmds) |c| if (c == tag) return @field(c, @tagName(tag));
    return null;
}

/// Whether `f` draws a focus ring (`common.focusRing`: an accent edge 2
/// logical px wide), within `in` when given.
pub fn ringed(f: *const Ui.Frame, in: ?DrawList.Rect) bool {
    const w = @round(2 * f.scale);
    for (f.list.commands.items) |c| if (c == .border) {
        const b = c.border;
        if (b.width != w or !std.meta.eql(b.color, f.theme.colors.accent)) continue;
        const r = in orelse return true;
        const cx = b.bounds.x + b.bounds.w / 2;
        const cy = b.bounds.y + b.bounds.h / 2;
        if (cx >= r.x and cx <= r.x + r.w and cy >= r.y and cy <= r.y + r.h) return true;
    };
    return false;
}

const Event = @import("../platform/event.zig").Event;
const Key = @import("../platform/key.zig").Key;

/// Queues a left click (press and release) at `x`, `y` for the next frame.
pub fn click(ui: *Ui, x: f32, y: f32) void {
    ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
}

/// Queues a key press for the next frame.
pub fn key(ui: *Ui, k: Key) void {
    ui.addEvent(.{ .key = .{ .sym = k, .code = 0, .pressed = true } });
}

/// Queues a key press with modifiers for the next frame.
pub fn keyWith(ui: *Ui, k: Key, mods: @import("../platform/key.zig").Mods) void {
    ui.addEvent(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = true } });
}

/// Queues typed text for the next frame.
pub fn typeText(ui: *Ui, s: []const u8) void {
    ui.addEvent(.{ .text = .init(s) });
}

/// A clipboard in memory: what was copied, and whether reading it is
/// still under way (as another app's text is, read in the background).
pub const FakeClipboard = struct {
    text: std.ArrayList(u8) = .empty,
    /// Reads return null (still reading) while set.
    pending: bool = false,
    /// How many times text was put on it.
    sets: usize = 0,

    pub fn deinit(c: *FakeClipboard) void {
        c.text.deinit(testing.allocator);
    }

    /// The clipboard for `f`: set `f.clipboard` to it.
    pub fn clipboard(c: *FakeClipboard) Ui.Clipboard {
        const S = struct {
            fn set(ptr: *anyopaque, s: []const u8) error{OutOfMemory}!Ui.Clipboard.Copied {
                const fc: *FakeClipboard = @ptrCast(@alignCast(ptr));
                fc.text.clearRetainingCapacity();
                try fc.text.appendSlice(testing.allocator, s);
                fc.sets += 1;
                return .published;
            }
            fn read(ptr: *anyopaque, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
                const fc: *FakeClipboard = @ptrCast(@alignCast(ptr));
                if (fc.pending) return null;
                return try gpa.dupe(u8, fc.text.items);
            }
        };
        return .{ .window = c, .set = S.set, .read = S.read };
    }
};
