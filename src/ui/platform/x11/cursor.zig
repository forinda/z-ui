// SPDX-License-Identifier: MIT

//! Themed cursors on an X server, through the RENDER extension (The X
//! Rendering Extension, version 0.11:
//! https://www.x.org/releases/X11R7.7/doc/renderproto/renderproto.txt,
//! § "CreateCursor", 0.5 and later): the theme's image (Xcursor files,
//! `wayland/xcursor.zig`: https://www.x.org/releases/current/doc/man/man3/Xcursor.3.xhtml)
//! put in a 32-bit pixmap (PutImage: premultiplied ARGB in our byte
//! order is RENDER's a8r8g8b8), a picture of it in the ARGB32 format
//! QueryPictFormats lists, and a cursor made from the picture with its
//! hotspot. The pixmap, its graphics context and the picture are freed
//! at once; the cursor stays (the window keeps one a shape, `Window`).
//!
//! The formats reply is untrusted: its count is checked against its
//! bytes, and a server without ARGB32 gets no cursors.
//!
//! ponytail: no core cursor-font fallback (servers without RENDER keep
//! the window manager's cursor); an image larger than one request
//! (`maximum-request-length`) gets none; animated cursors show their
//! first frame.
//!
//! Linux only (through `Connection`).

const std = @import("std");
const wire = @import("wire.zig");
const Connection = @import("Connection.zig");
const xcursor = @import("../wayland/xcursor.zig");
const log = std.log.scoped(.x11);

/// RENDER's minor opcodes zui sends.
pub const op = struct {
    pub const query_version = 0;
    pub const query_pict_formats = 1;
    pub const create_picture = 4;
    pub const free_picture = 7;
    pub const create_cursor = 27;
};

/// RENDER as the server has it.
pub const Render = struct {
    major: u8,
    first_error: u8,
    /// The ARGB32 picture format, 0 until QueryPictFormats answers (and
    /// when it has none).
    format: u32 = 0,
    /// The server refused one of its requests: no more cursors.
    broken: bool = false,

    /// RENDER from its QueryVersion reply, null (logged at info) before
    /// 0.5, which has no ARGB cursors, or for a reply too short.
    pub fn ofVersion(ext: Connection.Extension, reply: []const u8) ?Render {
        if (reply.len < 16) return null;
        const major = std.mem.readInt(u32, reply[8..12], .little);
        const minor = std.mem.readInt(u32, reply[12..16], .little);
        if (major == 0 and minor < 5) {
            log.info("the X server's RENDER is {d}.{d}, before ARGB cursors (0.5): the window manager's cursor stays", .{ major, minor });
            return null;
        }
        return .{ .major = ext.major, .first_error = ext.first_error };
    }

    /// QueryVersion, asking for 0.11.
    pub fn queryVersion(buf: *[12]u8, major: u8) []const u8 {
        var w = wire.Writer.begin(buf, major, op.query_version);
        w.card32(0);
        w.card32(11);
        return w.finish(3) catch unreachable;
    }

    /// QueryPictFormats.
    pub fn queryFormats(buf: *[4]u8, major: u8) []const u8 {
        var w = wire.Writer.begin(buf, major, op.query_pict_formats);
        return w.finish(1) catch unreachable;
    }

    /// Takes QueryPictFormats' reply: the ARGB32 format, when it lists
    /// one. None, or a reply that doesn't hold its formats: no cursors.
    pub fn takeFormats(r: *Render, reply: []const u8) void {
        r.format = argb32(reply) orelse {
            log.info("the X server's RENDER has no ARGB32 picture format: the window manager's cursor stays", .{});
            r.broken = true;
            return;
        };
    }

    /// Whether cursors can be made now.
    pub fn ready(r: *const Render) bool {
        return r.format != 0 and !r.broken;
    }

    /// Takes an error if it's RENDER's: no more cursors.
    pub fn failed(r: *Render, err: []const u8) bool {
        if (err[10] != r.major) return false;
        return r.refuse(err);
    }

    /// No more cursors after `err` (RENDER's, or the depth-32 CreatePixmap
    /// a cursor's image goes in: the only one zui sends).
    pub fn refuse(r: *Render, err: []const u8) bool {
        if (!r.broken) log.info("the X server refused a cursor (error {d}): the window manager's cursor stays", .{err[1]});
        r.broken = true;
        return true;
    }

    /// A cursor of `im` (premultiplied ARGB) on `root`'s screen, its XID;
    /// null when it's larger than a request (`scratch` holds one) or the
    /// out buffer hasn't room for its requests now.
    pub fn make(r: *Render, c: *Connection, scratch: []u8, root: u32, im: *const xcursor.Loaded) Connection.Error!?u32 {
        const put_len = 24 + @as(u64, im.width) * im.height * 4;
        if (im.width == 0 or im.height == 0 or im.width > 0x7fff or im.height > 0x7fff) return null;
        if (put_len > @min(scratch.len, c.maxRequest())) {
            log.info("a {d} × {d} cursor is larger than an X request: not shown", .{ im.width, im.height });
            return null;
        }
        if (!c.fits(put_len + 128)) return null;
        const pixmap = try c.newId();
        const gc = try c.newId();
        const picture = try c.newId();
        const cursor = try c.newId();
        var buf: [32]u8 = undefined;
        var cp = wire.Writer.begin(&buf, 53, 32); // CreatePixmap, depth 32
        cp.card32(pixmap);
        cp.card32(root);
        cp.card16(@intCast(im.width));
        cp.card16(@intCast(im.height));
        _ = try c.send(try cp.finish(c.setup.maximum_request_length), &.{});
        var cg = wire.Writer.begin(&buf, 55, 0); // CreateGC, on the pixmap: its depth
        cg.card32(gc);
        cg.card32(pixmap);
        cg.card32(0);
        _ = try c.send(try cg.finish(c.setup.maximum_request_length), &.{});
        var pi = wire.Writer.begin(scratch, 72, 2); // PutImage, ZPixmap
        pi.card32(pixmap);
        pi.card32(gc);
        pi.card16(@intCast(im.width));
        pi.card16(@intCast(im.height));
        pi.int16(0);
        pi.int16(0);
        pi.card8(0);
        pi.card8(32);
        pi.skip(2);
        pi.bytes(im.pixels[0 .. @as(usize, im.width) * im.height * 4]);
        _ = try c.send(try pi.finish(c.setup.maximum_request_length), &.{});
        var fg = wire.Writer.begin(&buf, 60, 0); // FreeGC
        fg.card32(gc);
        _ = try c.send(try fg.finish(c.setup.maximum_request_length), &.{});
        var pic = wire.Writer.begin(&buf, r.major, op.create_picture);
        pic.card32(picture);
        pic.card32(pixmap);
        pic.card32(r.format);
        pic.card32(0); // no values
        _ = try c.send(try pic.finish(c.setup.maximum_request_length), &.{});
        var cc = wire.Writer.begin(&buf, r.major, op.create_cursor);
        cc.card32(cursor);
        cc.card32(picture);
        cc.card16(@intCast(@min(im.xhot, im.width - 1)));
        cc.card16(@intCast(@min(im.yhot, im.height - 1)));
        _ = try c.send(try cc.finish(c.setup.maximum_request_length), &.{});
        var fp = wire.Writer.begin(&buf, r.major, op.free_picture);
        fp.card32(picture);
        _ = try c.send(try fp.finish(c.setup.maximum_request_length), &.{});
        var fx = wire.Writer.begin(&buf, 54, 0); // FreePixmap
        fx.card32(pixmap);
        _ = try c.send(try fx.finish(c.setup.maximum_request_length), &.{});
        return cursor;
    }
};

/// The ARGB32 format in a QueryPictFormats reply: direct, depth 32,
/// alpha 24, red 16, green 8, blue 0, each 8 bits.
fn argb32(reply: []const u8) ?u32 {
    if (reply.len < 32) return null;
    const n = std.mem.readInt(u32, reply[8..12], .little);
    if (n > (reply.len - 32) / 28) return null;
    for (0..n) |i| {
        const f = reply[32 + i * 28 ..][0..28];
        var d: [8]u16 = undefined;
        for (&d, 0..) |*x, k| x.* = std.mem.readInt(u16, f[8 + k * 2 ..][0..2], .little);
        if (f[4] == 1 and f[5] == 32 and std.mem.eql(u16, &d, &.{ 16, 0xff, 8, 0xff, 0, 0xff, 24, 0xff })) return std.mem.readInt(u32, f[0..4], .little);
    }
    return null;
}

/// A QueryPictFormats reply (test-only, the fake server's): an RGB24
/// format (id 0x30) and, unless `argb` is false, ARGB32 (id 0x31).
pub fn testFormats(buf: []u8, seq: u16, argb: bool) []const u8 {
    var w: wire.Writer = .{ .buf = buf };
    w.card8(1);
    w.skip(1);
    w.card16(seq);
    w.card32(0);
    const n: u32 = if (argb) 2 else 1;
    w.card32(n);
    w.skip(20);
    const formats = [_]struct { id: u32, depth: u8, alpha: [2]u16 }{ .{ .id = 0x30, .depth = 24, .alpha = .{ 0, 0 } }, .{ .id = 0x31, .depth = 32, .alpha = .{ 24, 0xff } } };
    for (formats[0..n]) |f| {
        w.card32(f.id);
        w.card8(1);
        w.card8(f.depth);
        w.skip(2);
        for ([_]u16{ 16, 0xff, 8, 0xff, 0, 0xff, f.alpha[0], f.alpha[1] }) |v| w.card16(v);
        w.card32(0);
    }
    std.mem.writeInt(u32, buf[4..8], @intCast((w.len - 32) / 4), .little);
    return buf[0..w.len];
}

const testing = std.testing;

test "x11: RENDER's ARGB32 format found among the formats; none, or a count past the bytes, gives no cursors" {
    var buf: [256]u8 = undefined;
    const good = testFormats(&buf, 1, true);
    try testing.expectEqual(0x31, argb32(good).?);
    try testing.expectEqual(null, argb32(testFormats(&buf, 1, false)));
    const again = testFormats(&buf, 1, true);
    std.mem.writeInt(u32, buf[8..12], 3, .little);
    try testing.expectEqual(null, argb32(again));
    for (0..good.len) |n| _ = argb32(good[0..n]);
    var r: Render = .{ .major = 140, .first_error = 150 };
    r.takeFormats(testFormats(&buf, 1, false));
    try testing.expect(r.broken and !r.ready());
}
