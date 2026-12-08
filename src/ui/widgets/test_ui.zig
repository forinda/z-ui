// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: a `Ui` with the bundled sans font as its widget font, and
//! helpers to render a frame into a bitmap for golden images.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Font = @import("../font/Font.zig");
const Face = @import("../text/measure.zig").Face;
const Bitmap = @import("../render/Bitmap.zig");
const DrawList = @import("../render/DrawList.zig");

const testing = std.testing;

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
    for (f.list.commands.items) |c| if (c == tag) return @field(c, @tagName(tag));
    return null;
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
    ui.addEvent(.{ .key = .{ .key = k, .code = 0, .pressed = true } });
}

/// Queues a key press with modifiers for the next frame.
pub fn keyWith(ui: *Ui, k: Key, mods: @import("../platform/key.zig").Mods) void {
    ui.addEvent(.{ .key = .{ .key = k, .code = 0, .mods = mods, .pressed = true } });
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
