// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A window with no screen: frames are drawn into memory and input comes
//! only from `inject`. Tests in CI and agents run a UI through it with no
//! compositor. It has the methods `Ui.run` uses on a real window
//! (`nextEvent`, `frame`, `present`, `wait`, ...), so the same app code
//! runs on either.
//!
//! There is one buffer, and it keeps what was drawn: each frame repaints
//! only what changed (render/damage.zig), as on screen. Once its input runs
//! out, `wait` closes the window: `Ui.run` on a headless window builds the
//! frames its injected events call for, then returns.
// ponytail: no time passes, so key repeat, caret blink and animations
// (frames that ask for a redraw) stop at the first wait; a clock to step
// comes with timers.

const std = @import("std");
const event = @import("../event.zig");
const Event = event.Event;
const Cursor = @import("../cursor.zig").Cursor;
const Bitmap = @import("../../render/Bitmap.zig");

const Window = @This();

gpa: std.mem.Allocator,
/// The frame shown last, ARGB8888 premultiplied, `width` pixels a row.
pixels: []u32 = &.{},
/// Size in pixels, and pixels per logical unit.
width: i32 = 0,
height: i32 = 0,
scale: f32 = 1,
/// Input and window events not handled yet (`nextEvent`).
events: event.Queue = .{},
/// Size of the last resize event queued.
reported_size: Event.Size = .{ .width = 0, .height = 0, .scale = 0 },
/// The cursor the UI asked for last.
cursor: Cursor = .default,
/// New pixels since the last `present` (a resize): the next frame must
/// paint all of them, even if it draws the same as the last.
fresh: bool = false,
/// Frames presented, and the area the last one changed (null: all).
presented: u64 = 0,
damage: ?Area = null,

/// Largest side in pixels, as on Wayland.
pub const max_pixels = 16383;

pub const Error = error{OutOfMemory};

/// A buffer to draw the next frame into; the same fields as a Wayland
/// window's frame.
pub const Frame = struct {
    pixels: []u32,
    width: i32,
    height: i32,
    scale: f32,
    stride: usize,
    /// Always 0: one buffer.
    buffer: u1 = 0,
};

/// Part of a buffer, in pixels.
pub const Area = struct { x: i32, y: i32, width: i32, height: i32 };

/// A window `width` × `height` pixels at `scale` (clamped to 1 ..
/// `max_pixels` and 1/4x .. 8x), with its first resize event queued as a
/// real window has after its first configure.
pub fn open(gpa: std.mem.Allocator, width: i32, height: i32, scale: f32) Error!Window {
    var w: Window = .{ .gpa = gpa };
    try w.resize(width, height, scale);
    return w;
}

pub fn close(w: *Window) void {
    w.gpa.free(w.pixels);
    w.* = undefined;
}

/// Changes the size or scale, as a user dragging the window edge would:
/// new (cleared) pixels and a resize event.
pub fn resize(w: *Window, width: i32, height: i32, scale: f32) Error!void {
    const pw = std.math.clamp(width, 1, max_pixels);
    const ph = std.math.clamp(height, 1, max_pixels);
    const pixels = try w.gpa.alloc(u32, @as(usize, @intCast(pw)) * @as(usize, @intCast(ph)));
    @memset(pixels, 0);
    w.gpa.free(w.pixels);
    w.pixels = pixels;
    w.width = pw;
    w.height = ph;
    // NaN fails both comparisons; then 1.
    w.scale = if (scale >= 0.25) @min(scale, 8) else if (scale < 0.25) 0.25 else 1;
    w.fresh = true;
    w.reported_size = .{ .width = pw, .height = ph, .scale = w.scale };
    w.events.push(.{ .resize = w.reported_size });
}

/// Queues `e` as if the user had done it.
pub fn inject(w: *Window, e: Event) void {
    w.events.push(e);
}

/// Takes the oldest event that hasn't been handled yet.
pub fn nextEvent(w: *Window) ?Event {
    return w.events.pop();
}

/// Always ready: nothing paces a window nobody sees.
pub fn canDraw(w: *const Window) bool {
    _ = w;
    return true;
}

/// The buffer to draw into, holding the last frame.
pub fn frame(w: *Window) Error!Frame {
    return .{ .pixels = w.pixels, .width = w.width, .height = w.height, .scale = w.scale, .stride = @intCast(w.width) };
}

/// Records the frame as shown.
pub fn present(w: *Window, f: Frame, damage: ?Area) Error!void {
    _ = f; // drawn in place: the frame's pixels are the window's
    w.presented += 1;
    w.fresh = false;
    w.damage = damage;
}

pub fn setCursor(w: *Window, c: Cursor) Error!void {
    w.cursor = c;
}

/// After a resize, until a frame is presented: the pixels were cleared,
/// so the next frame repaints all of them even if it draws the same.
pub fn needsCommit(w: *const Window) bool {
    return w.fresh;
}

/// Nothing to wait for.
pub fn requestFrame(w: *Window) Error!void {
    _ = w;
}

/// No more input will come: queues `close`, so the app's loop ends.
/// Returns true (an event arrived).
pub fn wait(w: *Window, timeout_ms: ?i32) Error!bool {
    _ = timeout_ms;
    if (w.events.len == 0) w.events.push(.close);
    return true;
}

/// The last frame shown, to read pixels or save as a PNG.
pub fn bitmap(w: *const Window) Bitmap {
    return .{ .pixels = w.pixels, .width = w.width, .height = w.height, .stride = @intCast(w.width) };
}

const testing = std.testing;

test "a headless window starts with a resize, draws into memory it keeps" {
    var w: Window = try .open(testing.allocator, 40, 30, 1.5);
    defer w.close();
    try testing.expectEqual(Event{ .resize = .{ .width = 40, .height = 30, .scale = 1.5 } }, w.nextEvent().?);
    try testing.expectEqual(null, w.nextEvent());
    const f = try w.frame();
    try testing.expectEqual(40, f.width);
    try testing.expectEqual(30, f.height);
    try testing.expectEqual(1.5, f.scale);
    try testing.expectEqual(40, f.stride);
    f.pixels[41] = 0xff112233;
    try w.present(f, .{ .x = 1, .y = 1, .width = 1, .height = 1 });
    try testing.expectEqual(1, w.presented);
    try testing.expectEqual(Area{ .x = 1, .y = 1, .width = 1, .height = 1 }, w.damage.?);
    try testing.expectEqual(0xff112233, w.bitmap().get(1, 1));
    try testing.expectEqual(0xff112233, (try w.frame()).pixels[41]); // kept
}

test "resizing clears the pixels and says so; sizes are clamped" {
    var w: Window = try .open(testing.allocator, 0, 99999, 100);
    defer w.close();
    try testing.expectEqual(Event{ .resize = .{ .width = 1, .height = max_pixels, .scale = 8 } }, w.nextEvent().?);
    try w.resize(3, 2, 1);
    try testing.expectEqual(Event{ .resize = .{ .width = 3, .height = 2, .scale = 1 } }, w.nextEvent().?);
    const f = try w.frame();
    try testing.expectEqual(6, f.pixels.len);
    for (f.pixels) |p| try testing.expectEqual(0, p);
    try w.resize(3, 2, std.math.nan(f32)); // NaN scale: 1
    try testing.expectEqual(1, w.reported_size.scale);
}

test "waiting with no input left closes the window" {
    var w: Window = try .open(testing.allocator, 4, 4, 1);
    defer w.close();
    _ = w.nextEvent();
    try testing.expect(try w.wait(null));
    try testing.expectEqual(Event.close, w.nextEvent().?);
}
