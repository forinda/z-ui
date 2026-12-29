// SPDX-License-Identifier: MIT

//! How the Windows window paces and puts its frames (#1066), the parts
//! that build everywhere: a monitor's refresh rate as a frame time, and
//! a damaged area held to the frame, as `Window.present` puts each.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/api/wingdi/ns-wingdi-devmodew
//! (`dmDisplayFrequency`: 0 or 1 for the hardware's default),
//! https://learn.microsoft.com/en-us/windows/win32/api/wingdi/nf-wingdi-setdibitstodevice

const std = @import("std");

/// The frame time without a rate: 60 Hz.
pub const default_frame_ms = 16;
/// The shortest and longest frame times taken from a rate, as X11's.
pub const min_frame_ms = 2;
pub const max_frame_ms = 50;

/// A frame a refresh at `hz`, rounded down (a frame never later than
/// the refresh after it), held to `min_frame_ms`..`max_frame_ms`; 0 or 1
/// (the hardware's default) `default_frame_ms`.
pub fn frameMs(hz: u32) u32 {
    if (hz <= 1) return default_frame_ms;
    return std.math.clamp(1000 / hz, min_frame_ms, max_frame_ms);
}

/// An area in a frame's pixels.
pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };

/// `r` held to a `width` × `height` frame; null when nothing of it is
/// inside.
pub fn clip(r: Rect, width: i32, height: i32) ?Rect {
    const x0 = std.math.clamp(r.x, 0, width);
    const y0 = std.math.clamp(r.y, 0, height);
    const x1 = std.math.clamp(r.x +| @max(r.width, 0), 0, width);
    const y1 = std.math.clamp(r.y +| @max(r.height, 0), 0, height);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

const testing = std.testing;

test "#1066: a refresh rate as a frame time" {
    try testing.expectEqual(16, frameMs(60));
    try testing.expectEqual(6, frameMs(144));
    try testing.expectEqual(4, frameMs(240));
    try testing.expectEqual(33, frameMs(30));
    try testing.expectEqual(default_frame_ms, frameMs(0)); // the default
    try testing.expectEqual(default_frame_ms, frameMs(1));
    try testing.expectEqual(min_frame_ms, frameMs(1000));
    try testing.expectEqual(max_frame_ms, frameMs(2)); // nonsense held
}

test "#1066: a damaged area held to the frame; outside it nothing" {
    try testing.expectEqual(Rect{ .x = 10, .y = 20, .width = 30, .height = 40 }, clip(.{ .x = 10, .y = 20, .width = 30, .height = 40 }, 100, 100).?);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 5, .height = 7 }, clip(.{ .x = -5, .y = -3, .width = 10, .height = 10 }, 100, 100).?);
    try testing.expectEqual(Rect{ .x = 90, .y = 95, .width = 10, .height = 5 }, clip(.{ .x = 90, .y = 95, .width = 50, .height = 50 }, 100, 100).?);
    try testing.expectEqual(null, clip(.{ .x = 100, .y = 0, .width = 5, .height = 5 }, 100, 100));
    try testing.expectEqual(null, clip(.{ .x = 0, .y = 0, .width = 0, .height = 5 }, 100, 100));
    try testing.expectEqual(null, clip(.{ .x = 0, .y = 0, .width = -5, .height = 5 }, 100, 100));
    try testing.expectEqual(null, clip(.{ .x = std.math.maxInt(i32), .y = 0, .width = std.math.maxInt(i32), .height = 5 }, 100, 100));
}
