// SPDX-License-Identifier: MIT

//! The monitors' refresh rates through RandR (the X Resize, Rotate and
//! Reflect Extension, version 1.3:
//! https://gitlab.freedesktop.org/xorg/proto/xorgproto/-/blob/master/randrproto.txt):
//! what an X11 window paces its frames by, as X has no frame callbacks.
//! GetScreenResourcesCurrent lists the CRTCs (the scanouts) and the
//! modes; GetCrtcInfo says which mode each CRTC shows (0: off); a mode's
//! rate is its dot clock over its total size (§ "ModeInfo"), twice that
//! interlaced, half that double-scanned. The fastest monitor on gives
//! the frame time (`frameMs`).
//!
//! Every count and length the server sends is checked against the
//! reply's bytes before it's read; past `max_crtcs` or `max_modes` the
//! rest are left out.
//!
//! #939: each monitor's scale from its size: GetCrtcInfo names the
//! outputs a CRTC drives, GetOutputInfo the first one's physical size
//! (`mm_width`, `mm_height`, as the EDID says). Its density per axis is
//! its mode's pixels (not the CRTC's size, which `xrandr --scale` and
//! rotations change; both the mode and the millimetres go the output's
//! way) over inches, the smaller of the two taken, and the scale that
//! over 96 dpi rounded down to a quarter, 1 to 4, under 1.5 kept at 1
//! as GNOME, KDE and Qt do (`monitorScale`: 141 dpi is 1, 157 is 1.5). A size
//! that says nothing is 1: a side of 0 mm, a density outside
//! `resources.min_dpi`..`max_dpi`, axes more than 1.25 apart, or one of
//! the sizes projectors and some monitors give for their aspect ratio
//! (mutter's list: 160 × 90, 1600 × 900...).
//!
//! ponytail: frames to the fastest monitor's rate, not the one the
//! window is on, and not in step with it (no vblank: the Present
//! extension's CompleteNotify would be). A mirrored CRTC is sized by
//! its first output; RandR 1.5's GetMonitors (monitors made of several
//! CRTCs) isn't read.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");
const wire = @import("wire.zig");
const resources = @import("resources.zig");

/// RandR's minor opcodes zui sends.
pub const op = struct {
    pub const query_version = 0;
    pub const select_input = 4;
    pub const get_output_info = 9;
    pub const get_crtc_info = 20;
    pub const get_screen_resources_current = 25;
    pub const get_output_primary = 31;
};

/// The events RandR numbers from its first event.
pub const screen_change_notify = 0;
pub const notify = 1;

/// The most CRTCs and modes read from a reply.
pub const max_crtcs = 16;
pub const max_modes = 256;

/// The frame time's range (ms): 500 Hz to 20 Hz.
pub const min_frame_ms = 2;
pub const max_frame_ms = 50;

/// QueryVersion, asking for 1.3.
pub fn queryVersion(buf: *[12]u8, major: u8) []const u8 {
    var w = wire.Writer.begin(buf, major, op.query_version);
    w.card32(1);
    w.card32(3);
    return w.finish(3) catch unreachable;
}

/// Whether QueryVersion's reply says 1.3 or later.
pub fn versionOk(reply: []const u8) bool {
    if (reply.len < 32) return false;
    const major = std.mem.readInt(u32, reply[8..12], .little);
    const minor = std.mem.readInt(u32, reply[12..16], .little);
    return major > 1 or (major == 1 and minor >= 3);
}

/// SelectInput on `window`: screen changes and CRTC changes.
pub fn selectInput(buf: *[12]u8, major: u8, window: u32) []const u8 {
    var w = wire.Writer.begin(buf, major, op.select_input);
    w.card32(window);
    w.card16(1 | 2); // ScreenChangeNotifyMask, CrtcChangeNotifyMask
    w.skip(2);
    return w.finish(3) catch unreachable;
}

/// GetScreenResourcesCurrent of `window`'s screen (no probing).
pub fn getScreenResourcesCurrent(buf: *[8]u8, major: u8, window: u32) []const u8 {
    var w = wire.Writer.begin(buf, major, op.get_screen_resources_current);
    w.card32(window);
    return w.finish(2) catch unreachable;
}

/// GetCrtcInfo of `crtc` as of the resources' `config_timestamp`.
pub fn getCrtcInfo(buf: *[12]u8, major: u8, crtc: u32, config_timestamp: u32) []const u8 {
    var w = wire.Writer.begin(buf, major, op.get_crtc_info);
    w.card32(crtc);
    w.card32(config_timestamp);
    return w.finish(3) catch unreachable;
}

/// #939: GetOutputInfo of `output` as of the resources'
/// `config_timestamp`: its physical size.
pub fn getOutputInfo(buf: *[12]u8, major: u8, output: u32, config_timestamp: u32) []const u8 {
    var w = wire.Writer.begin(buf, major, op.get_output_info);
    w.card32(output);
    w.card32(config_timestamp);
    return w.finish(3) catch unreachable;
}

/// #939: the first output GetCrtcInfo's reply says the CRTC drives;
/// null when it lists none, its list passes the reply's bytes, or its
/// status isn't Success.
pub fn crtcOutput(reply: []const u8) ?u32 {
    if (reply.len < 36 or reply[1] != 0) return null;
    const n_outputs: usize = std.mem.readInt(u16, reply[28..30], .little);
    const n_possible: usize = std.mem.readInt(u16, reply[30..32], .little);
    if (n_outputs == 0 or 32 + 4 * (n_outputs + n_possible) > reply.len) return null;
    return std.mem.readInt(u32, reply[32..36], .little);
}

/// #939: GetOutputInfo's physical size (millimetres wide, high); null
/// when the reply is short or its status isn't Success.
pub fn outputMm(reply: []const u8) ?[2]u32 {
    if (reply.len < 36 or reply[1] != 0) return null;
    return .{ std.mem.readInt(u32, reply[16..20], .little), std.mem.readInt(u32, reply[20..24], .little) };
}

/// The sizes (mm) some monitors and projectors give for their aspect
/// ratio, not their size (mutter's list, meta-monitor.c).
const aspect_sizes = [_][2]u32{ .{ 1600, 900 }, .{ 1600, 1000 }, .{ 160, 90 }, .{ 160, 100 }, .{ 16, 9 }, .{ 16, 10 } };

/// #939: a monitor's scale in 1/120ths from its mode's size in pixels
/// and its output's in millimetres: the smaller axis' density over 96
/// dpi, rounded down to a quarter, 1 to 4, under 1.5 kept at 1; null
/// when the size says nothing (the header's rule).
pub fn monitorScale(px: [2]u32, mm: [2]u32) ?u32 {
    if (mm[0] == 0 or mm[1] == 0 or px[0] == 0 or px[1] == 0) return null;
    for (aspect_sizes) |a| if (mm[0] == a[0] and mm[1] == a[1]) return null;
    // dpi = px · 25.4 / mm: in tenths, px · 254 / mm; checked across.
    for (0..2) |i| {
        const d: u128 = @as(u128, px[i]) * 254;
        if (d < @as(u128, resources.min_dpi) * 10 * mm[i] or d > @as(u128, resources.max_dpi) * 10 * mm[i]) return null;
    }
    // Axes more than 1.25 apart: px0/mm0 · 4 > px1/mm1 · 5, either way.
    const a: u128 = @as(u128, px[0]) * mm[1];
    const b: u128 = @as(u128, px[1]) * mm[0];
    if (a * 4 > b * 5 or b * 4 > a * 5) return null;
    // Quarter steps of 96 dpi: dpi / 24, the smaller axis.
    var steps: u128 = std.math.maxInt(u128);
    for (0..2) |i| steps = @min(steps, @as(u128, px[i]) * 254 / (@as(u128, mm[i]) * 240));
    // Under 1.5 (a 141 dpi laptop, a 122 dpi 1440p monitor): 1.
    const quarters: u32 = if (steps < 6) 4 else @intCast(@min(steps, 16));
    return quarters * 30;
}

/// A mode, its rate in millihertz (0: none it can say) and its size.
pub const Mode = struct { id: u32, mhz: u32, size: [2]u16 = .{ 0, 0 } };

/// What GetScreenResourcesCurrent says that zui uses.
pub const Resources = struct {
    config_timestamp: u32 = 0,
    crtcs: [max_crtcs]u32 = undefined,
    crtcs_len: usize = 0,
    modes: [max_modes]Mode = undefined,
    modes_len: usize = 0,

    /// Mode `id`'s rate, 0 when it isn't listed.
    pub fn rateOf(r: *const Resources, id: u32) u32 {
        for (r.modes[0..r.modes_len]) |m| if (m.id == id) return m.mhz;
        return 0;
    }

    /// #939: mode `id`'s size in pixels, null when it isn't listed.
    pub fn sizeOf(r: *const Resources, id: u32) ?[2]u32 {
        for (r.modes[0..r.modes_len]) |m| if (m.id == id) return .{ m.size[0], m.size[1] };
        return null;
    }
};

/// Reads GetScreenResourcesCurrent's reply; `Malformed` when its counts
/// don't fit its bytes.
pub fn parseResources(reply: []const u8) error{Malformed}!Resources {
    if (reply.len < 32) return error.Malformed;
    const n_crtcs: usize = std.mem.readInt(u16, reply[16..18], .little);
    const n_outputs: usize = std.mem.readInt(u16, reply[18..20], .little);
    const n_modes: usize = std.mem.readInt(u16, reply[20..22], .little);
    const n_names: usize = std.mem.readInt(u16, reply[22..24], .little);
    if (32 + 4 * (n_crtcs + n_outputs) + 32 * n_modes + n_names > reply.len) return error.Malformed;
    var r: Resources = .{ .config_timestamp = std.mem.readInt(u32, reply[12..16], .little) };
    r.crtcs_len = @min(n_crtcs, max_crtcs);
    for (r.crtcs[0..r.crtcs_len], 0..) |*c, i| c.* = std.mem.readInt(u32, reply[32 + 4 * i ..][0..4], .little);
    const modes = reply[32 + 4 * (n_crtcs + n_outputs) ..];
    r.modes_len = @min(n_modes, max_modes);
    for (r.modes[0..r.modes_len], 0..) |*m, i| {
        const b = modes[32 * i ..][0..32];
        const rd = struct {
            fn c16(x: *const [32]u8, at: usize) u16 {
                return std.mem.readInt(u16, x[at..][0..2], .little);
            }
        };
        m.* = .{
            .id = std.mem.readInt(u32, b[0..4], .little),
            .mhz = rateMilliHz(std.mem.readInt(u32, b[8..12], .little), rd.c16(b, 16), rd.c16(b, 24), std.mem.readInt(u32, b[28..32], .little)) orelse 0,
            .size = .{ rd.c16(b, 4), rd.c16(b, 6) },
        };
    }
    return r;
}

/// The mode GetCrtcInfo's reply says the CRTC shows (0: it's off), null
/// when the reply is short or its status isn't Success.
pub fn crtcMode(reply: []const u8) ?u32 {
    if (reply.len < 32 or reply[1] != 0) return null;
    return std.mem.readInt(u32, reply[20..24], .little);
}

/// #793: where GetCrtcInfo's reply says the CRTC is on the root
/// (x, y, width, height: a monitor, where popups are kept); null when
/// the reply is short, its status isn't Success, or it shows nothing
/// (no mode, or a side of 0).
pub fn crtcRect(reply: []const u8) ?[4]i32 {
    if (reply.len < 32 or reply[1] != 0) return null;
    if (std.mem.readInt(u32, reply[20..24], .little) == 0) return null;
    const w = std.mem.readInt(u16, reply[16..18], .little);
    const h = std.mem.readInt(u16, reply[18..20], .little);
    if (w == 0 or h == 0) return null;
    return .{ std.mem.readInt(i16, reply[12..14], .little), std.mem.readInt(i16, reply[14..16], .little), w, h };
}

/// ModeInfo's flags zui reads.
pub const interlace = 0x10;
pub const double_scan = 0x20;

/// A mode's refresh rate in millihertz; null when its totals are 0 or
/// it comes to nothing.
pub fn rateMilliHz(dot_clock: u32, h_total: u16, v_total: u16, flags: u32) ?u32 {
    if (h_total == 0 or v_total == 0) return null;
    var pixels: u64 = @as(u64, h_total) * v_total;
    var clock: u64 = @as(u64, dot_clock) * 1000;
    if (flags & interlace != 0) clock *= 2;
    if (flags & double_scan != 0) pixels *= 2;
    const mhz = clock / pixels;
    if (mhz == 0) return null;
    return @intCast(@min(mhz, std.math.maxInt(u32)));
}

/// The frame time (ms) for a rate: a frame a refresh, rounded down, from
/// `min_frame_ms` to `max_frame_ms`; null for no rate.
pub fn frameMs(mhz: u32) ?i64 {
    if (mhz == 0) return null;
    return std.math.clamp(@as(i64, 1_000_000 / mhz), min_frame_ms, max_frame_ms);
}

const testing = std.testing;

test "x11: RandR's modes read past the outputs listed before them" {
    var buf: [256]u8 = undefined;
    const good = testResources(&buf, 1, &.{0x41}, &.{.{ 0x50, 148_500_000, 2200, 1125, 0 }}, &.{});
    // Two outputs put in after the CRTC, as a real reply has them.
    var with: [264]u8 = undefined;
    @memcpy(with[0..36], good[0..36]);
    @memset(with[36..44], 0x7f);
    @memcpy(with[44..][0 .. good.len - 36], good[36..]);
    std.mem.writeInt(u16, with[18..20], 2, .little);
    std.mem.writeInt(u32, with[4..8], @intCast((good.len + 8 - 32) / 4), .little);
    const r = try parseResources(with[0 .. good.len + 8]);
    try testing.expectEqual(0x50, r.modes[0].id);
    try testing.expectEqual(60_000, r.rateOf(0x50));
}

/// A GetScreenResourcesCurrent reply (test-only): `crtcs`, no outputs,
/// `modes` as (id, dot clock, h total, v total, flags), named "m", each
/// `sizes`' (past them 1920 × 1080).
pub fn testResources(buf: []u8, seq: u16, crtcs: []const u32, modes: []const [5]u32, sizes: []const [2]u16) []const u8 {
    var n: usize = 32;
    const put = struct {
        fn c32(b: []u8, at: *usize, v: u32) void {
            std.mem.writeInt(u32, b[at.*..][0..4], v, .little);
            at.* += 4;
        }
        fn c16(b: []u8, at: *usize, v: u16) void {
            std.mem.writeInt(u16, b[at.*..][0..2], v, .little);
            at.* += 2;
        }
    };
    @memset(buf[0..32], 0);
    buf[0] = 1;
    std.mem.writeInt(u16, buf[2..4], seq, .little);
    std.mem.writeInt(u32, buf[8..12], 5, .little); // timestamp
    std.mem.writeInt(u32, buf[12..16], 77, .little); // config timestamp
    std.mem.writeInt(u16, buf[16..18], @intCast(crtcs.len), .little);
    std.mem.writeInt(u16, buf[18..20], 0, .little);
    std.mem.writeInt(u16, buf[20..22], @intCast(modes.len), .little);
    std.mem.writeInt(u16, buf[22..24], @intCast(modes.len), .little); // a byte of name each
    for (crtcs) |c| put.c32(buf, &n, c);
    for (modes, 0..) |m, i| {
        const size: [2]u16 = if (i < sizes.len) sizes[i] else .{ 1920, 1080 };
        put.c32(buf, &n, m[0]);
        put.c16(buf, &n, size[0]);
        put.c16(buf, &n, size[1]);
        put.c32(buf, &n, m[1]);
        for ([_]u16{ 0, 0, @intCast(m[2]), 0, 0, 0, @intCast(m[3]), 1 }) |v| put.c16(buf, &n, v);
        put.c32(buf, &n, m[4]);
    }
    for (modes) |_| {
        buf[n] = 'm';
        n += 1;
    }
    while (n % 4 != 0) : (n += 1) buf[n] = 0;
    std.mem.writeInt(u32, buf[4..8], @intCast((n - 32) / 4), .little);
    return buf[0..n];
}

/// A GetCrtcInfo reply showing `mode` (test-only).
pub fn testCrtc(buf: *[32]u8, seq: u16, mode: u32) []const u8 {
    return testCrtcAt(buf, seq, mode, .{ 0, 0, 1920, 1080 });
}

/// #939: `testCrtcAt` driving `output` (0: none listed), not turned.
pub fn testCrtcWith(buf: *[40]u8, seq: u16, mode: u32, rect: [4]i32, output: u32) []const u8 {
    _ = testCrtcAt(buf[0..32], seq, mode, rect);
    std.mem.writeInt(u16, buf[24..26], 1, .little);
    std.mem.writeInt(u16, buf[26..28], 0xf, .little);
    if (output == 0) return buf[0..32];
    std.mem.writeInt(u32, buf[4..8], 1, .little);
    std.mem.writeInt(u16, buf[28..30], 1, .little);
    std.mem.writeInt(u32, buf[32..36], output, .little);
    return buf[0..36];
}

/// #939: a GetOutputInfo reply (test-only): connected, `mm` in size,
/// no CRTCs, modes or name listed.
pub fn testOutput(buf: *[40]u8, seq: u16, mm: [2]u32) []const u8 {
    return testOutputNamed(buf, seq, mm, "");
}

/// #958: `testOutput` naming the output: one CRTC and one mode listed
/// before the name, so its offset is read, not assumed.
pub fn testOutputNamed(buf: []u8, seq: u16, mm: [2]u32, name: []const u8) []const u8 {
    const extra = if (name.len == 0) 0 else 8 + name.len;
    const len = 36 + extra + (4 - (36 + extra) % 4) % 4;
    @memset(buf[0..@max(len, 40)], 0);
    buf[0] = 1;
    std.mem.writeInt(u16, buf[2..4], seq, .little);
    std.mem.writeInt(u32, buf[4..8], @intCast((@max(len, 40) - 32) / 4), .little);
    std.mem.writeInt(u32, buf[16..20], mm[0], .little);
    std.mem.writeInt(u32, buf[20..24], mm[1], .little);
    if (name.len > 0) {
        std.mem.writeInt(u16, buf[26..28], 1, .little); // a CRTC
        std.mem.writeInt(u16, buf[28..30], 1, .little); // a mode
        std.mem.writeInt(u16, buf[34..36], @intCast(name.len), .little);
        @memcpy(buf[44..][0..name.len], name);
    }
    return buf[0..@max(len, 40)];
}

/// #958: GetOutputPrimary (RandR 1.3): the output the user made primary
/// on `window`'s screen.
pub fn getOutputPrimary(buf: *[8]u8, major: u8, window: u32) []const u8 {
    var w = wire.Writer.begin(buf, major, op.get_output_primary);
    w.card32(window);
    return w.finish(2) catch unreachable;
}

/// #958: GetOutputPrimary's output (0: none); null when short.
pub fn primaryOf(reply: []const u8) ?u32 {
    if (reply.len < 12) return null;
    return std.mem.readInt(u32, reply[8..12], .little);
}

/// #958: GetOutputInfo's name (the connector's: "DP-1"), after its
/// CRTCs, modes and clones; null when it passes the reply, the reply is
/// short or its status isn't Success.
pub fn outputName(reply: []const u8) ?[]const u8 {
    if (reply.len < 36 or reply[1] != 0) return null;
    const lists: usize = @as(usize, std.mem.readInt(u16, reply[26..28], .little)) + std.mem.readInt(u16, reply[28..30], .little) + std.mem.readInt(u16, reply[32..34], .little);
    const at = 36 + 4 * lists;
    const n: usize = std.mem.readInt(u16, reply[34..36], .little);
    if (at > reply.len or reply.len - at < n) return null;
    return reply[at..][0..n];
}

test "#958: GetOutputPrimary's bytes and answer; an output's name after its lists, none past the reply" {
    var b8: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 140, 31, 2, 0, 0x20, 1, 0, 0 }, getOutputPrimary(&b8, 140, 0x120));
    var reply: [32]u8 = @splat(0);
    std.mem.writeInt(u32, reply[8..12], 0x142, .little);
    try testing.expectEqual(@as(?u32, 0x142), primaryOf(&reply));
    try testing.expectEqual(@as(?u32, null), primaryOf(reply[0..11]));
    var b: [64]u8 = undefined;
    const named = testOutputNamed(&b, 3, .{ 600, 340 }, "HDMI-A-1");
    try testing.expectEqualStrings("HDMI-A-1", outputName(named).?);
    try testing.expectEqual([2]u32{ 600, 340 }, outputMm(named).?);
    var b2: [64]u8 = undefined;
    try testing.expectEqualStrings("", outputName(testOutputNamed(&b2, 3, .{ 1, 1 }, "")).?);
    // Cut short: the name passes the reply.
    try testing.expectEqual(@as(?[]const u8, null), outputName(named[0 .. named.len - 5]));
    // A clone count pushing it past.
    var hostile: [64]u8 = undefined;
    @memcpy(hostile[0..named.len], named);
    std.mem.writeInt(u16, hostile[32..34], 0xffff, .little);
    try testing.expectEqual(@as(?[]const u8, null), outputName(hostile[0..named.len]));
    @memcpy(hostile[0..named.len], named);
    hostile[1] = 1; // a status other than Success
    try testing.expectEqual(@as(?[]const u8, null), outputName(hostile[0..named.len]));
}

/// `testCrtc` at `rect` on the root (x, y, width, height).
pub fn testCrtcAt(buf: *[32]u8, seq: u16, mode: u32, rect: [4]i32) []const u8 {
    @memset(buf, 0);
    buf[0] = 1;
    std.mem.writeInt(u16, buf[2..4], seq, .little);
    std.mem.writeInt(i16, buf[12..14], @intCast(rect[0]), .little);
    std.mem.writeInt(i16, buf[14..16], @intCast(rect[1]), .little);
    std.mem.writeInt(u16, buf[16..18], @intCast(rect[2]), .little);
    std.mem.writeInt(u16, buf[18..20], @intCast(rect[3]), .little);
    std.mem.writeInt(u32, buf[20..24], mode, .little);
    return buf;
}

test "#939: GetOutputInfo's bytes; an output's millimetres, none short or failed; a CRTC's first output" {
    var b12: [12]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 140, 9, 3, 0, 0x41, 1, 0, 0, 77, 0, 0, 0 }, getOutputInfo(&b12, 140, 0x141, 77));
    var o: [40]u8 = undefined;
    try testing.expectEqual([2]u32{ 344, 194 }, outputMm(testOutput(&o, 1, .{ 344, 194 })).?);
    try testing.expectEqual(null, outputMm(o[0..35]));
    o[1] = 1; // InvalidConfigTime
    try testing.expectEqual(null, outputMm(&o));
    var c: [40]u8 = undefined;
    try testing.expectEqual(0x141, crtcOutput(testCrtcWith(&c, 1, 0x50, .{ 0, 0, 1920, 1080 }, 0x141)).?);
    try testing.expectEqual(null, crtcOutput(testCrtcWith(&c, 1, 0x50, .{ 0, 0, 1920, 1080 }, 0))); // none listed
    // A count past the bytes: none.
    _ = testCrtcWith(&c, 1, 0x50, .{ 0, 0, 1920, 1080 }, 0x141);
    std.mem.writeInt(u16, c[28..30], 2, .little);
    try testing.expectEqual(null, crtcOutput(c[0..36]));
    try testing.expectEqual(null, crtcOutput(c[0..32]));
    std.mem.writeInt(u16, c[28..30], 1, .little);
    std.mem.writeInt(u16, c[30..32], 1, .little); // a possible output past them
    try testing.expectEqual(null, crtcOutput(c[0..36]));
    _ = testCrtcWith(&c, 1, 0x50, .{ 0, 0, 1920, 1080 }, 0x141);
    c[1] = 1;
    try testing.expectEqual(null, crtcOutput(c[0..36]));
    // Every prefix and byte flip: an answer or none, never a panic.
    const good_c = testCrtcWith(&c, 1, 0x50, .{ 0, 0, 1920, 1080 }, 0x141);
    const good_o = testOutput(&o, 1, .{ 344, 194 });
    var cut: [40]u8 = undefined;
    for (0..good_c.len + 1) |n| {
        _ = crtcOutput(good_c[0..n]);
        _ = outputMm(good_o[0..@min(n, good_o.len)]);
    }
    for (0..good_c.len) |i| for ([_]u8{ 0xff, 0x80, 0x01 }) |x| {
        @memcpy(cut[0..good_c.len], good_c);
        cut[i] ^= x;
        _ = crtcOutput(cut[0..good_c.len]);
        @memcpy(cut[0..good_o.len], good_o);
        cut[i] ^= x;
        if (outputMm(cut[0..good_o.len])) |mm| _ = monitorScale(.{ 1920, 1080 }, mm);
    };
}

test "#939: a monitor's scale from its size: quarter steps down, 1 to 4, the smaller axis; sizes that say nothing none" {
    // 96 dpi: 1920 px in 508 mm.
    try testing.expectEqual(120, monitorScale(.{ 1920, 1080 }, .{ 508, 286 }).?);
    try testing.expectEqual(240, monitorScale(.{ 3840, 2160 }, .{ 508, 285 }).?);
    // 157 dpi (a 14" 2560 × 1440 panel): 1.5; 283 dpi: 2.75.
    try testing.expectEqual(180, monitorScale(.{ 2560, 1440 }, .{ 414, 233 }).?);
    try testing.expectEqual(330, monitorScale(.{ 3840, 2160 }, .{ 345, 194 }).?);
    // Under 96: 1. Past 4: 4.
    try testing.expectEqual(120, monitorScale(.{ 1920, 1080 }, .{ 531, 299 }).?);
    try testing.expectEqual(480, monitorScale(.{ 7680, 4320 }, .{ 330, 186 }).?);
    // The smaller axis: 192 dpi across, 170 down: 1.75.
    try testing.expectEqual(210, monitorScale(.{ 3840, 1920 }, .{ 508, 287 }).?);
    try testing.expectEqual(210, monitorScale(.{ 1920, 3840 }, .{ 287, 508 }).?);
    // Under 1.5: 1 (a 141 dpi 14" 1080p laptop, a 122 dpi 27" 1440p);
    // 144 dpi: 1.5.
    try testing.expectEqual(120, monitorScale(.{ 1920, 1080 }, .{ 344, 194 }).?);
    try testing.expectEqual(120, monitorScale(.{ 2560, 1440 }, .{ 533, 300 }).?);
    try testing.expectEqual(180, monitorScale(.{ 1920, 1080 }, .{ 338, 190 }).?);
    // Sizes that say nothing.
    try testing.expectEqual(null, monitorScale(.{ 1920, 1080 }, .{ 0, 286 }));
    try testing.expectEqual(null, monitorScale(.{ 1920, 1080 }, .{ 508, 0 }));
    for ([_][2]u32{ .{ 160, 90 }, .{ 160, 100 }, .{ 16, 9 }, .{ 16, 10 }, .{ 1600, 900 }, .{ 1600, 1000 } }) |mm|
        try testing.expectEqual(null, monitorScale(.{ 1920, 1080 }, mm));
    try testing.expectEqual(null, monitorScale(.{ 1920, 1080 }, .{ 508, 190 })); // axes 1.5 apart
    try testing.expectEqual(null, monitorScale(.{ 7680, 4320 }, .{ 100, 56 })); // past 960 dpi
    try testing.expectEqual(null, monitorScale(.{ 640, 480 }, .{ 1000, 750 })); // under 48 dpi
    try testing.expectEqual(null, monitorScale(.{ 0, 0 }, .{ 508, 286 }));
    // Hostile sizes never overflow.
    _ = monitorScale(.{ std.math.maxInt(u32), std.math.maxInt(u32) }, .{ 1, 1 });
    _ = monitorScale(.{ 1, 1 }, .{ std.math.maxInt(u32), std.math.maxInt(u32) });
}

test "#793: a CRTC's place on the root: x and y signed, sides; off, short or failed none" {
    var c: [32]u8 = undefined;
    try testing.expectEqual([4]i32{ -1280, 40, 1280, 1024 }, crtcRect(testCrtcAt(&c, 1, 0x50, .{ -1280, 40, 1280, 1024 })).?);
    try testing.expectEqual([4]i32{ 1920, 0, 2560, 1440 }, crtcRect(testCrtcAt(&c, 1, 0x51, .{ 1920, 0, 2560, 1440 })).?);
    try testing.expectEqual(null, crtcRect(testCrtcAt(&c, 1, 0, .{ 0, 0, 1920, 1080 }))); // off
    try testing.expectEqual(null, crtcRect(testCrtcAt(&c, 1, 0x50, .{ 0, 0, 0, 1080 })));
    try testing.expectEqual(null, crtcRect(c[0..31]));
    _ = testCrtcAt(&c, 1, 0x50, .{ 0, 0, 1920, 1080 });
    c[1] = 1;
    try testing.expectEqual(null, crtcRect(&c));
}

test "x11: RandR requests: version 1.3, screen and CRTC changes on the root, resources and CRTCs" {
    var b12: [12]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 140, 0, 3, 0, 1, 0, 0, 0, 3, 0, 0, 0 }, queryVersion(&b12, 140));
    try testing.expectEqualSlices(u8, &.{ 140, 4, 3, 0, 0, 1, 0, 0, 3, 0, 0, 0 }, selectInput(&b12, 140, 0x100));
    var b8: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 140, 25, 2, 0, 0, 1, 0, 0 }, getScreenResourcesCurrent(&b8, 140, 0x100));
    try testing.expectEqualSlices(u8, &.{ 140, 20, 3, 0, 0x42, 0, 0, 0, 77, 0, 0, 0 }, getCrtcInfo(&b12, 140, 0x42, 77));
    var v: [32]u8 = @splat(0);
    v[0] = 1;
    std.mem.writeInt(u32, v[8..12], 1, .little);
    std.mem.writeInt(u32, v[12..16], 3, .little);
    try testing.expect(versionOk(&v));
    std.mem.writeInt(u32, v[12..16], 2, .little);
    try testing.expect(!versionOk(&v));
    std.mem.writeInt(u32, v[8..12], 2, .little);
    std.mem.writeInt(u32, v[12..16], 0, .little);
    try testing.expect(versionOk(&v));
    try testing.expect(!versionOk(v[0..16]));
}

test "x11: a mode's rate and the frame time it gives" {
    // 1920x1080 at 60 Hz (CEA: 148.5 MHz over 2200 x 1125).
    try testing.expectEqual(60_000, rateMilliHz(148_500_000, 2200, 1125, 0).?);
    try testing.expectEqual(120_000, rateMilliHz(148_500_000, 2200, 1125, interlace).?);
    try testing.expectEqual(30_000, rateMilliHz(148_500_000, 2200, 1125, double_scan).?);
    try testing.expectEqual(59_940, rateMilliHz(148_351_648, 2200, 1125, 0).?);
    try testing.expectEqual(null, rateMilliHz(148_500_000, 0, 1125, 0));
    try testing.expectEqual(null, rateMilliHz(148_500_000, 2200, 0, 0));
    try testing.expectEqual(null, rateMilliHz(0, 2200, 1125, 0));
    try testing.expectEqual(16, frameMs(60_000).?);
    try testing.expectEqual(16, frameMs(59_940).?);
    try testing.expectEqual(6, frameMs(144_000).?);
    try testing.expectEqual(min_frame_ms, frameMs(1_000_000).?);
    try testing.expectEqual(max_frame_ms, frameMs(1_000).?);
    try testing.expectEqual(null, frameMs(0));
}

test "x11: RandR's resources and CRTCs read; counts that lie are Malformed, past the limits left out" {
    var buf: [16384]u8 = undefined;
    const r = try parseResources(testResources(&buf, 1, &.{ 0x41, 0x42 }, &.{ .{ 0x50, 148_500_000, 2200, 1125, 0 }, .{ 0x51, 0, 0, 0, 0 } }, &.{ .{ 3840, 2160 }, .{ 0, 1080 } }));
    try testing.expectEqual(77, r.config_timestamp);
    try testing.expectEqualSlices(u32, &.{ 0x41, 0x42 }, r.crtcs[0..r.crtcs_len]);
    try testing.expectEqual(60_000, r.rateOf(0x50));
    try testing.expectEqual(0, r.rateOf(0x51));
    try testing.expectEqual(0, r.rateOf(0x99));
    // #939: a mode's size; a mode not listed none.
    try testing.expectEqual([2]u32{ 3840, 2160 }, r.sizeOf(0x50).?);
    try testing.expectEqual([2]u32{ 0, 1080 }, r.sizeOf(0x51).?);
    try testing.expectEqual(null, r.sizeOf(0x99));
    var c: [32]u8 = undefined;
    try testing.expectEqual(0x50, crtcMode(testCrtc(&c, 1, 0x50)).?);
    try testing.expectEqual(0, crtcMode(testCrtc(&c, 1, 0)).?);
    c[1] = 1; // InvalidConfigTime (2 is InvalidTime)
    try testing.expectEqual(null, crtcMode(&c));
    try testing.expectEqual(null, crtcMode(c[0..20]));
    // Every prefix with its length saying so: Malformed or less.
    const good = testResources(&buf, 1, &.{0x41}, &.{.{ 0x50, 148_500_000, 2200, 1125, 0 }}, &.{});
    var cut: [256]u8 = undefined;
    var n: usize = 32;
    while (n < good.len) : (n += 4) {
        @memcpy(cut[0..n], good[0..n]);
        std.mem.writeInt(u32, cut[4..8], @intCast((n - 32) / 4), .little);
        try testing.expectError(error.Malformed, parseResources(cut[0..n]));
    }
    try testing.expectError(error.Malformed, parseResources(good[0..16]));
    // Byte flips: an answer or Malformed, never a panic.
    for (0..good.len) |i| for ([_]u8{ 0xff, 0x80, 0x01 }) |x| {
        @memcpy(cut[0..good.len], good);
        cut[i] ^= x;
        _ = parseResources(cut[0..good.len]) catch {};
        _ = crtcMode(cut[0..@min(good.len, 32)]);
    };
    // More than zui keeps: the first ones.
    var many_crtcs: [max_crtcs + 3]u32 = undefined;
    for (&many_crtcs, 0..) |*x, i| x.* = @intCast(0x100 + i);
    var many_modes: [max_modes + 3][5]u32 = undefined;
    for (&many_modes, 0..) |*m, i| m.* = .{ @intCast(0x1000 + i), 148_500_000, 2200, 1125, 0 };
    const big = try parseResources(testResources(&buf, 1, &many_crtcs, &many_modes, &.{}));
    try testing.expectEqual(max_crtcs, big.crtcs_len);
    try testing.expectEqual(max_modes, big.modes_len);
}
