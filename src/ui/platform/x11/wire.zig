// SPDX-License-Identifier: MIT

//! The X11 wire format (X Window System Protocol, version 11, release 6.9:
//! https://www.x.org/releases/X11R7.7/doc/xproto/x11protocol.html,
//! § "Connection Setup" and the "Protocol Encoding" appendix): what a
//! client sends (the setup request, requests: an opcode, a data byte, a
//! length in 4-byte units, padded to 4) and how what the server sends is
//! framed (the setup reply; replies, errors and events, 32 bytes each, a
//! reply or a GenericEvent longer by its length field).
//!
//! zui sends the little-endian byte order ('l'), so the server answers
//! little-endian too: every number here is read and written as such.
//! Everything the server sends is untrusted: lengths and counts are
//! checked against the bytes there before anything is read, and a reply
//! past `max_message` is `Malformed`.
//!
//! Portable: no syscalls, so its tests run everywhere.

const std = @import("std");
const builtin = @import("builtin");

/// The longest reply or event zui takes from a server; a longer one is
/// `Malformed` (the connection is then dropped: message boundaries are
/// lost).
pub const max_message = 1 << 20;

/// What a malformed server message, or one zui can't use, fails with.
pub const Error = error{ Malformed, Unsupported };

/// A request that doesn't fit its buffer or the server's
/// `maximum-request-length`.
pub const TooLarge = error{TooLarge};

/// Bytes `n` takes padded to a multiple of 4.
pub fn pad4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

/// Encodes one request into a caller's buffer: `begin` writes the
/// header, the field writers append, `finish` pads and patches the
/// length. Writing past the buffer is remembered, not done: `finish`
/// says `TooLarge`.
pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    over: bool = false,

    /// A request with `opcode` and its data byte (an extension's minor
    /// opcode, or a small argument such as CreateWindow's depth).
    pub fn begin(buf: []u8, opcode: u8, data: u8) Writer {
        var w: Writer = .{ .buf = buf };
        w.card8(opcode);
        w.card8(data);
        w.card16(0); // the length, patched by `finish`
        return w;
    }

    fn room(w: *Writer, n: usize) ?[]u8 {
        if (w.over or w.buf.len - w.len < n) {
            w.over = true;
            return null;
        }
        defer w.len += n;
        return w.buf[w.len..][0..n];
    }

    pub fn card8(w: *Writer, v: u8) void {
        if (w.room(1)) |b| b[0] = v;
    }

    pub fn card16(w: *Writer, v: u16) void {
        if (w.room(2)) |b| std.mem.writeInt(u16, b[0..2], v, .little);
    }

    pub fn int16(w: *Writer, v: i16) void {
        w.card16(@bitCast(v));
    }

    pub fn card32(w: *Writer, v: u32) void {
        if (w.room(4)) |b| std.mem.writeInt(u32, b[0..4], v, .little);
    }

    /// `n` zero bytes.
    pub fn skip(w: *Writer, n: usize) void {
        if (w.room(n)) |b| @memset(b, 0);
    }

    /// Bytes, then zeros up to a multiple of 4 (a STRING8 or LISTofBYTE).
    pub fn bytes(w: *Writer, b: []const u8) void {
        if (w.room(b.len)) |d| @memcpy(d, b);
        w.skip(pad4(b.len) - b.len);
    }

    /// A value mask and its values (CreateWindow, ChangeWindowAttributes,
    /// CreateGC, ConfigureWindow): `list` holds (bit, value) pairs in any
    /// order; the protocol wants the values in the order of their bits.
    /// `mask16`: ConfigureWindow's mask is a CARD16 and 2 bytes unused.
    pub fn values(w: *Writer, list: []const [2]u32, mask16: bool) void {
        var mask: u32 = 0;
        for (list) |p| mask |= p[0];
        if (mask16) {
            w.card16(@intCast(mask & 0xffff));
            w.skip(2);
        } else w.card32(mask);
        var bit: u32 = 1;
        while (bit != 0) : (bit <<= 1) for (list) |p| if (p[0] == bit) w.card32(p[1]);
    }

    /// The request, padded, its length in 4-byte units set; `TooLarge`
    /// past the buffer or `max_units` (the server's
    /// maximum-request-length).
    pub fn finish(w: *Writer, max_units: u32) TooLarge![]const u8 {
        w.skip(pad4(w.len) - w.len);
        if (w.over) return error.TooLarge;
        const units = w.len / 4;
        if (units > max_units or units > std.math.maxInt(u16)) return error.TooLarge;
        std.mem.writeInt(u16, w.buf[2..4], @intCast(units), .little);
        return w.buf[0..w.len];
    }
};

/// The longest authorization name or data the setup request takes.
pub const max_auth = 256;

/// The setup request (§ "Connection Setup"): little-endian, protocol
/// 11.0, an authorization protocol's name and data (empty: none).
/// `buf` holds at least `12 + 2 * max_auth` bytes.
pub fn setupRequest(buf: []u8, auth_name: []const u8, auth_data: []const u8) TooLarge![]const u8 {
    if (auth_name.len > max_auth or auth_data.len > max_auth) return error.TooLarge;
    const n = 12 + pad4(auth_name.len) + pad4(auth_data.len);
    if (buf.len < n) return error.TooLarge;
    var w: Writer = .{ .buf = buf };
    w.card8('l');
    w.skip(1);
    w.card16(11);
    w.card16(0);
    w.card16(@intCast(auth_name.len));
    w.card16(@intCast(auth_data.len));
    w.skip(2);
    w.bytes(auth_name);
    w.bytes(auth_data);
    return buf[0..w.len];
}

/// The visual zui draws with: TrueColor 8-8-8 in 32-bit pixels.
pub const Screen = struct {
    root: u32,
    width: u16,
    height: u16,
    root_visual: u32,
    root_depth: u8,
    /// #793: a depth-32 TrueColor visual with alpha (0xff0000/0xff00/0xff,
    /// 32 bits a pixel): what translucent windows (popups' shadows) are
    /// made with; null when the screen has none.
    argb_visual: ?u32 = null,
};

/// What a successful setup reply says that zui uses.
pub const Setup = struct {
    resource_id_base: u32,
    resource_id_mask: u32,
    /// In 4-byte units.
    maximum_request_length: u16,
    min_keycode: u8,
    max_keycode: u8,
    /// The screen asked for, and its number (#793: its compositing
    /// manager's selection is _NET_WM_CM_S<n>).
    screen: Screen,
    screen_number: u32 = 0,
};

/// How a setup reply went: accepted, or refused with the server's reason
/// (Failed or Authenticate; the reason borrowed from the reply).
pub const SetupReply = union(enum) {
    ok: Setup,
    refused: []const u8,
};

/// Bytes of the setup reply's whole length from its first 8: the header
/// and the additional data its length field counts.
pub fn setupLength(head: *const [8]u8) usize {
    return 8 + @as(usize, std.mem.readInt(u16, head[6..8], .little)) * 4;
}

/// Reads a whole setup reply (`setupLength` bytes) for screen `screen`.
/// `Malformed` when a count or length doesn't fit the bytes, the status
/// is unknown, or the screen isn't there; `Unsupported` when the root
/// visual isn't TrueColor 0xff0000/0xff00/0xff at depth 24 or 32 in
/// 32-bit pixels, or images are in the other byte order than ours.
pub fn parseSetup(bytes: []const u8, screen: u32) Error!SetupReply {
    if (bytes.len < 8 or bytes.len != setupLength(bytes[0..8])) return error.Malformed;
    switch (bytes[0]) {
        0 => { // Failed: the reason's length in byte 1
            const n = bytes[1];
            if (8 + @as(usize, n) > bytes.len) return error.Malformed;
            return .{ .refused = bytes[8..][0..n] };
        },
        2 => return .{ .refused = bytes[8..] }, // Authenticate: the rest is its reason
        1 => {},
        else => return error.Malformed,
    }
    var r: Reader = .{ .bytes = bytes, .at = 8 };
    _ = try r.card32(); // release number
    const base = try r.card32();
    const mask = try r.card32();
    _ = try r.card32(); // motion buffer size
    const vendor_len = try r.card16();
    const max_request = try r.card16();
    const screens = try r.card8();
    const formats = try r.card8();
    const image_byte_order = try r.card8(); // 0 LSBFirst, 1 MSBFirst
    try r.skip(3); // bitmap bit order, scanline unit, scanline pad
    const min_keycode = try r.card8();
    const max_keycode = try r.card8();
    try r.skip(4);
    try r.skip(pad4(vendor_len));
    // A base and mask that leave no ids, or overlap, give a client no XIDs.
    if (mask == 0 or base & mask != 0) return error.Malformed;
    // Requests of at least 4096 bytes, as the protocol promises.
    if (max_request < 4096 / 4) return error.Malformed;

    var bpp_of: [256]u8 = @splat(0);
    for (0..formats) |_| {
        const depth = try r.card8();
        bpp_of[depth] = try r.card8();
        try r.skip(6);
    }
    var chosen: ?Screen = null;
    var visual_ok = false;
    var argb: ?u32 = null;
    for (0..screens) |i| {
        const root = try r.card32();
        try r.skip(4 + 4 + 4 + 4); // colormap, white, black, input masks
        const width = try r.card16();
        const height = try r.card16();
        try r.skip(2 + 2 + 2 + 2); // mm, installed maps
        const visual = try r.card32();
        try r.skip(2); // backing stores, save unders
        const depth = try r.card8();
        const depths = try r.card8();
        const ours = i == screen;
        if (ours) chosen = .{ .root = root, .width = width, .height = height, .root_visual = visual, .root_depth = depth };
        for (0..depths) |_| {
            const d = try r.card8();
            try r.skip(1);
            const visuals = try r.card16();
            try r.skip(4);
            for (0..visuals) |_| {
                const id = try r.card32();
                const class = try r.card8();
                try r.skip(3);
                const red = try r.card32();
                const green = try r.card32();
                const blue = try r.card32();
                try r.skip(4);
                const rgb = class == 4 and red == 0xff0000 and green == 0xff00 and blue == 0xff;
                if (ours and id == visual and d == depth) visual_ok = rgb;
                if (ours and d == 32 and rgb and argb == null) argb = id;
            }
        }
    }
    if (r.at != bytes.len) return error.Malformed;
    const s = chosen orelse return error.Malformed;
    // ponytail: the root visual TrueColor 8-8-8 in 32-bit pixels (and an
    // ARGB one for popups, #793): no 16-bit or paletted displays.
    const native_lsb = builtin.cpu.arch.endian() == .little;
    if (!visual_ok or (s.root_depth != 24 and s.root_depth != 32) or bpp_of[s.root_depth] != 32 or
        (image_byte_order == 0) != native_lsb) return error.Unsupported;
    var screen_ = s;
    if (bpp_of[32] == 32) screen_.argb_visual = argb;
    return .{ .ok = .{
        .resource_id_base = base,
        .resource_id_mask = mask,
        .maximum_request_length = max_request,
        .min_keycode = min_keycode,
        .max_keycode = max_keycode,
        .screen = screen_,
        .screen_number = screen,
    } };
}

/// Reads little-endian numbers from untrusted bytes, every read checked.
const Reader = struct {
    bytes: []const u8,
    at: usize,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (r.bytes.len - r.at < n) return error.Malformed;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }
    fn skip(r: *Reader, n: usize) Error!void {
        _ = try r.take(n);
    }
    fn card8(r: *Reader) Error!u8 {
        return (try r.take(1))[0];
    }
    fn card16(r: *Reader) Error!u16 {
        return std.mem.readInt(u16, (try r.take(2))[0..2], .little);
    }
    fn card32(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.take(4))[0..4], .little);
    }
};

/// What a server message is, by its first byte.
pub const Kind = enum { err, reply, event };

/// A GenericEvent's code: 32 bytes and its length field's more.
pub const generic_event = 35;

/// The whole length of the server message starting `head` (at least 32
/// bytes of it there): 32, or a reply's or GenericEvent's 32 plus 4 per
/// unit of its length field. `Malformed` past `max_message`.
pub fn messageLength(head: *const [32]u8) error{Malformed}!usize {
    const extra: u64 = switch (head[0] & 0x7f) {
        1 => if (head[0] == 1) std.mem.readInt(u32, head[4..8], .little) else 0,
        generic_event => std.mem.readInt(u32, head[4..8], .little),
        else => 0,
    };
    const n = 32 + extra * 4;
    if (n > max_message) return error.Malformed;
    return @intCast(n);
}

/// The kind of the message starting with `first` (a sent event's high
/// bit aside).
pub fn kindOf(first: u8) Kind {
    return switch (first) {
        0 => .err,
        1 => .reply,
        else => .event,
    };
}

/// The full sequence number a message's 16 bits stand for, given the
/// last request sent (`sent`): the latest number at or before it with
/// those low bits, as Xlib and xcb widen it.
pub fn widen(sent: u64, low: u16) u64 {
    const back: u64 = @as(u16, @truncate(sent)) -% low;
    return if (back > sent) 0 else sent - back;
}

/// GetProperty of `property` on `window` (delete false, from the
/// start), of `type` (0: any), at most `max_units` 4-byte units.
pub fn getProperty(buf: *[24]u8, window: u32, property: u32, @"type": u32, max_units: u32) []const u8 {
    var w = Writer.begin(buf, 20, 0);
    w.card32(window);
    w.card32(property);
    w.card32(@"type");
    w.card32(0); // long-offset
    w.card32(max_units);
    return w.finish(6) catch unreachable;
}

/// A GetProperty reply's value: its type, format (0 when the property
/// isn't there, or 8, 16, 32), the bytes of what came and how many more
/// there are.
pub const Property = struct {
    type: u32,
    format: u8,
    value: []const u8,
    bytes_after: u32,
};

/// Reads a GetProperty reply; `Malformed` when its format is none of
/// GetProperty's or its value doesn't fit the reply.
pub fn propertyValue(reply: []const u8) error{Malformed}!Property {
    if (reply.len < 32) return error.Malformed;
    const format = reply[1];
    const unit: u64 = switch (format) {
        0 => 0,
        8 => 1,
        16 => 2,
        32 => 4,
        else => return error.Malformed,
    };
    const n = unit * std.mem.readInt(u32, reply[16..20], .little);
    if (n > reply.len - 32) return error.Malformed;
    return .{
        .type = std.mem.readInt(u32, reply[8..12], .little),
        .format = format,
        .value = reply[32..][0..@intCast(n)],
        .bytes_after = std.mem.readInt(u32, reply[12..16], .little),
    };
}

const testing = std.testing;

test "x11: requests pad to 4 and carry their length in units" {
    var buf: [64]u8 = undefined;
    var w = Writer.begin(&buf, 16, 0); // InternAtom
    w.card16(5);
    w.skip(2);
    w.bytes("hello");
    const req = try w.finish(1000);
    try testing.expectEqualSlices(u8, &.{ 16, 0, 4, 0, 5, 0, 0, 0, 'h', 'e', 'l', 'l', 'o', 0, 0, 0 }, req);
}

test "x11: a value list goes out in the order of its bits" {
    var buf: [64]u8 = undefined;
    var w = Writer.begin(&buf, 1, 24);
    w.values(&.{ .{ 0x800, 7 }, .{ 0x1, 0 }, .{ 0x10, 1 } }, false);
    const req = try w.finish(1000);
    try testing.expectEqual(0x811, std.mem.readInt(u32, req[4..8], .little));
    try testing.expectEqual(0, std.mem.readInt(u32, req[8..12], .little));
    try testing.expectEqual(1, std.mem.readInt(u32, req[12..16], .little));
    try testing.expectEqual(7, std.mem.readInt(u32, req[16..20], .little));
    var w2 = Writer.begin(&buf, 12, 0);
    w2.values(&.{ .{ 8, 30 }, .{ 4, 40 } }, true);
    const req2 = try w2.finish(1000);
    try testing.expectEqualSlices(u8, &.{ 12, 0, 4, 0, 12, 0, 0, 0, 40, 0, 0, 0, 30, 0, 0, 0 }, req2);
}

test "x11: a request past its buffer or the server's limit is TooLarge" {
    var buf: [8]u8 = undefined;
    var w = Writer.begin(&buf, 1, 0);
    w.card32(1);
    w.card32(2);
    try testing.expectError(error.TooLarge, w.finish(1000));
    var big: [64]u8 = undefined;
    var w2 = Writer.begin(&big, 1, 0);
    w2.skip(12);
    try testing.expectError(error.TooLarge, w2.finish(3));
    var w3 = Writer.begin(&big, 1, 0);
    w3.skip(12);
    try testing.expectEqual(16, (try w3.finish(4)).len);
}

test "x11: the setup request names the byte order, version and cookie" {
    var buf: [12 + 2 * max_auth]u8 = undefined;
    const cookie: [16]u8 = @splat(0xab);
    const req = try setupRequest(&buf, "MIT-MAGIC-COOKIE-1", &cookie);
    try testing.expectEqual(12 + 20 + 16, req.len);
    try testing.expectEqualSlices(u8, &.{ 'l', 0, 11, 0, 0, 0, 18, 0, 16, 0, 0, 0 }, req[0..12]);
    try testing.expectEqualStrings("MIT-MAGIC-COOKIE-1", req[12..30]);
    try testing.expectEqualSlices(u8, &.{ 0, 0 }, req[30..32]);
    try testing.expectEqualSlices(u8, &cookie, req[32..48]);
    try testing.expectEqualSlices(u8, &.{ 'l', 0, 11, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, try setupRequest(&buf, "", ""));
    const long: [max_auth + 1]u8 = @splat('a');
    try testing.expectError(error.TooLarge, setupRequest(&buf, &long, ""));
}

/// Options for `testSetup`: a setup reply as a server would send it.
pub const TestSetup = struct {
    screens: u8 = 1,
    class: u8 = 4,
    depth: u8 = 24,
    bpp: u8 = 32,
    red: u32 = 0xff0000,
    image_msb: bool = false,
    vendor: []const u8 = "zui test",
    max_request: u16 = 65535,
    base: u32 = 0x0400000,
    mask: u32 = 0x01fffff,
    /// #793: a depth-32 TrueColor visual `0x60 + i` too (its pixmap
    /// format 32 bits a pixel, or `argb_bpp`).
    argb: bool = false,
    argb_bpp: u8 = 32,
};

/// A successful setup reply (test-only, also the fake server's): one
/// pixmap format per depth, each screen 1000 × 700 with root window
/// `0x100 + i`, its root visual `0x21 + i` at `o.depth` and a second
/// visual it doesn't use.
pub fn testSetup(buf: []u8, o: TestSetup) []const u8 {
    var w: Writer = .{ .buf = buf };
    w.card8(1);
    w.skip(1);
    w.card16(11);
    w.card16(0);
    w.card16(0); // length, set below
    w.card32(12_000_000);
    w.card32(o.base);
    w.card32(o.mask);
    w.card32(256);
    w.card16(@intCast(o.vendor.len));
    w.card16(o.max_request);
    w.card8(o.screens);
    w.card8(if (o.argb) 3 else 2); // formats
    w.card8(@intFromBool(o.image_msb));
    w.card8(0);
    w.card8(32);
    w.card8(32);
    w.card8(8);
    w.card8(255);
    w.skip(4);
    w.bytes(o.vendor);
    for ([_][2]u8{ .{ 1, 1 }, .{ o.depth, o.bpp }, .{ 32, o.argb_bpp } }, 0..) |f, i| {
        if (i == 2 and !o.argb) break;
        w.card8(f[0]);
        w.card8(f[1]);
        w.card8(32);
        w.skip(5);
    }
    for (0..o.screens) |i| {
        const k: u32 = @intCast(i);
        w.card32(0x100 + k);
        w.card32(0x20);
        w.card32(0xffffff);
        w.card32(0);
        w.card32(0);
        w.card16(1000);
        w.card16(700);
        w.card16(300);
        w.card16(200);
        w.card16(1);
        w.card16(1);
        w.card32(0x21 + k);
        w.card8(0);
        w.card8(0);
        w.card8(o.depth);
        w.card8(if (o.argb) 2 else 1); // depths
        w.card8(o.depth);
        w.skip(1);
        w.card16(2); // visuals
        w.skip(4);
        for ([_]u32{ 0x40 + k, 0x21 + k }) |id| {
            w.card32(id);
            w.card8(if (id == 0x21 + k) o.class else 3);
            w.card8(8);
            w.card16(256);
            w.card32(o.red);
            w.card32(0xff00);
            w.card32(0xff);
            w.skip(4);
        }
        if (o.argb) {
            w.card8(32);
            w.skip(1);
            w.card16(1);
            w.skip(4);
            w.card32(0x60 + k);
            w.card8(4); // TrueColor
            w.card8(8);
            w.card16(256);
            w.card32(0xff0000);
            w.card32(0xff00);
            w.card32(0xff);
            w.skip(4);
        }
    }
    std.debug.assert(!w.over);
    std.mem.writeInt(u16, buf[6..8], @intCast((w.len - 8) / 4), .little);
    return buf[0..w.len];
}

test "x11: a setup reply gives the ids, limits and the screen asked for" {
    var buf: [1024]u8 = undefined;
    const bytes = testSetup(&buf, .{ .screens = 2 });
    const s = (try parseSetup(bytes, 1)).ok;
    try testing.expectEqual(0x0400000, s.resource_id_base);
    try testing.expectEqual(0x01fffff, s.resource_id_mask);
    try testing.expectEqual(65535, s.maximum_request_length);
    try testing.expectEqual(8, s.min_keycode);
    try testing.expectEqual(0x101, s.screen.root);
    try testing.expectEqual(0x22, s.screen.root_visual);
    try testing.expectEqual(24, s.screen.root_depth);
    try testing.expectEqual(1000, s.screen.width);
    try testing.expectError(error.Malformed, parseSetup(bytes, 2));
}

test "x11: a setup reply cut anywhere, its counts or masks wrong, is Malformed, never a panic" {
    var buf: [1024]u8 = undefined;
    const bytes = testSetup(&buf, .{});
    // Every prefix, its length field saying what's there.
    var cut: [1024]u8 = undefined;
    for (8..bytes.len) |n| {
        @memcpy(cut[0..n], bytes[0..n]);
        std.mem.writeInt(u16, cut[6..8], @intCast((n - 8) / 4), .little);
        const m = 8 + (n - 8) / 4 * 4;
        try testing.expectError(error.Malformed, parseSetup(cut[0..m], 0));
    }
    // The length field lying.
    try testing.expectError(error.Malformed, parseSetup(bytes[0 .. bytes.len - 4], 0));
    // Each byte flipped: an answer or an error, never a crash.
    var flip: [1024]u8 = undefined;
    for (0..bytes.len) |i| for ([_]u8{ 0xff, 0x01, 0x80 }) |x| {
        @memcpy(flip[0..bytes.len], bytes);
        flip[i] ^= x;
        if (i >= 6 and i < 8) continue; // the length: the prefix loop's
        _ = parseSetup(flip[0..bytes.len], 0) catch {};
    };
    // More screens or visuals than there are.
    @memcpy(flip[0..bytes.len], bytes);
    flip[28] = 9;
    try testing.expectError(error.Malformed, parseSetup(flip[0..bytes.len], 0));
    // A mask overlapping the base, or empty: no XIDs.
    try testing.expectError(error.Malformed, parseSetup(testSetup(&buf, .{ .base = 0x0400000, .mask = 0x0400000 }), 0));
    try testing.expectError(error.Malformed, parseSetup(testSetup(&buf, .{ .mask = 0 }), 0));
    try testing.expectError(error.Malformed, parseSetup(testSetup(&buf, .{ .max_request = 100 }), 0));
    // Bytes past the last screen.
    const good = testSetup(&buf, .{});
    const extra = good.len + 4;
    @memcpy(flip[0..good.len], good);
    @memset(flip[good.len..extra], 0);
    std.mem.writeInt(u16, flip[6..8], @intCast((extra - 8) / 4), .little);
    try testing.expectError(error.Malformed, parseSetup(flip[0..extra], 0));
    // An unknown status (and the reply as it was).
    @memcpy(flip[0..good.len], good);
    flip[0] = 3;
    try testing.expectError(error.Malformed, parseSetup(flip[0..good.len], 0));
}

test "x11: visuals zui can't draw in are Unsupported" {
    var buf: [1024]u8 = undefined;
    try testing.expectError(error.Unsupported, parseSetup(testSetup(&buf, .{ .class = 3 }), 0)); // PseudoColor
    try testing.expectError(error.Unsupported, parseSetup(testSetup(&buf, .{ .depth = 16, .bpp = 16 }), 0));
    try testing.expectError(error.Unsupported, parseSetup(testSetup(&buf, .{ .bpp = 24 }), 0));
    try testing.expectError(error.Unsupported, parseSetup(testSetup(&buf, .{ .red = 0xff }), 0)); // BGR
    try testing.expectError(error.Unsupported, parseSetup(testSetup(&buf, .{ .image_msb = true }), 0));
    _ = (try parseSetup(testSetup(&buf, .{ .depth = 32 }), 0)).ok;
}

test "#793: the screen's ARGB visual: depth 32 TrueColor 8-8-8 in 32-bit pixels, else none" {
    var buf: [1024]u8 = undefined;
    try testing.expectEqual(null, (try parseSetup(testSetup(&buf, .{}), 0)).ok.screen.argb_visual);
    const two = testSetup(&buf, .{ .screens = 2, .argb = true });
    try testing.expectEqual(0x60, (try parseSetup(two, 0)).ok.screen.argb_visual.?);
    try testing.expectEqual(0x61, (try parseSetup(two, 1)).ok.screen.argb_visual.?);
    // At 24 bits a pixel, it isn't one zui draws in.
    try testing.expectEqual(null, (try parseSetup(testSetup(&buf, .{ .argb = true, .argb_bpp = 24 }), 0)).ok.screen.argb_visual);
    // Every prefix of it still Malformed, never a panic.
    const good = testSetup(&buf, .{ .argb = true });
    var cut: [1024]u8 = undefined;
    for (8..good.len) |n| {
        @memcpy(cut[0..n], good[0..n]);
        std.mem.writeInt(u16, cut[6..8], @intCast((n - 8) / 4), .little);
        try testing.expectError(error.Malformed, parseSetup(cut[0 .. 8 + (n - 8) / 4 * 4], 0));
    }
}

test "x11: a refused setup gives the server's reason" {
    var buf: [64]u8 = .{ 0, 11, 11, 0, 0, 0, 3, 0 } ++ "No protocol".* ++ @as([45]u8, @splat(0));
    try testing.expectEqualStrings("No protocol", (try parseSetup(buf[0..20], 0)).refused);
    buf[1] = 20; // longer than what's there
    try testing.expectError(error.Malformed, parseSetup(buf[0..20], 0));
    var auth = [_]u8{ 2, 0, 0, 0, 0, 0, 1, 0, 'n', 'o', 0, 0 };
    try testing.expectEqualStrings("no\x00\x00", (try parseSetup(&auth, 0)).refused);
}

test "x11: messages are framed by their kind and length, huge ones refused" {
    var head: [32]u8 = @splat(0);
    head[0] = 12; // Expose
    try testing.expectEqual(32, try messageLength(&head));
    try testing.expectEqual(Kind.event, kindOf(head[0]));
    head[0] = 1;
    std.mem.writeInt(u32, head[4..8], 3, .little);
    try testing.expectEqual(44, try messageLength(&head));
    try testing.expectEqual(Kind.reply, kindOf(1));
    head[0] = generic_event;
    try testing.expectEqual(44, try messageLength(&head));
    head[0] = 0x80 | 12; // a sent event: 32 whatever its bytes
    try testing.expectEqual(32, try messageLength(&head));
    head[0] = 1;
    std.mem.writeInt(u32, head[4..8], 0xffff_ffff, .little);
    try testing.expectError(error.Malformed, messageLength(&head));
    std.mem.writeInt(u32, head[4..8], (max_message - 32) / 4, .little);
    try testing.expectEqual(max_message, try messageLength(&head));
    std.mem.writeInt(u32, head[4..8], (max_message - 32) / 4 + 1, .little);
    try testing.expectError(error.Malformed, messageLength(&head));
    head[0] = 0;
    try testing.expectEqual(Kind.err, kindOf(0));
    try testing.expectEqual(32, try messageLength(&head));
}

test "x11: sequence numbers widen past 16 bits" {
    try testing.expectEqual(5, widen(5, 5));
    try testing.expectEqual(3, widen(5, 3));
    try testing.expectEqual(70_000, widen(70_000, @truncate(70_000)));
    try testing.expectEqual(65_535, widen(70_000, 65_535));
    try testing.expectEqual(65_536, widen(70_000, 0));
    // A number from before the first request: 0, not a wrap below it.
    try testing.expectEqual(0, widen(2, 9));
}

/// A GetProperty reply (test-only).
pub fn testProperty(buf: []u8, seq: u16, @"type": u32, format: u8, value: []const u8, bytes_after: u32) []const u8 {
    const n = 32 + pad4(value.len);
    @memset(buf[0..n], 0);
    buf[0] = 1;
    buf[1] = format;
    std.mem.writeInt(u16, buf[2..4], seq, .little);
    std.mem.writeInt(u32, buf[4..8], @intCast((n - 32) / 4), .little);
    std.mem.writeInt(u32, buf[8..12], @"type", .little);
    std.mem.writeInt(u32, buf[12..16], bytes_after, .little);
    std.mem.writeInt(u32, buf[16..20], @intCast(if (format == 0) 0 else value.len / (format / 8)), .little);
    @memcpy(buf[32..][0..value.len], value);
    return buf[0..n];
}

test "x11: GetProperty asked and its value read, every length checked" {
    var b: [24]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 20, 0, 6, 0, 0, 1, 0, 0, 23, 0, 0, 0, 31, 0, 0, 0, 0, 0, 0, 0, 0, 64, 0, 0 }, getProperty(&b, 0x100, 23, 31, 16384));
    var buf: [128]u8 = undefined;
    const p = try propertyValue(testProperty(&buf, 1, 31, 8, "Xft.dpi: 96\n", 3));
    try testing.expectEqual(31, p.type);
    try testing.expectEqual(8, p.format);
    try testing.expectEqualStrings("Xft.dpi: 96\n", p.value);
    try testing.expectEqual(3, p.bytes_after);
    const atoms = try propertyValue(testProperty(&buf, 1, 4, 32, &.{ 1, 0, 0, 0, 2, 0, 0, 0 }, 0));
    try testing.expectEqual(8, atoms.value.len);
    // None there: format 0, nothing.
    const shorts = try propertyValue(testProperty(&buf, 1, 6, 16, &.{ 1, 0, 2, 0, 3, 0 }, 0));
    try testing.expectEqual(6, shorts.value.len); // three 16-bit items
    const none = try propertyValue(testProperty(&buf, 1, 0, 0, "", 0));
    try testing.expectEqual(0, none.value.len);
    // A count past the bytes, an unknown format, a short reply.
    const good = testProperty(&buf, 1, 4, 32, &.{ 1, 0, 0, 0 }, 0);
    var bad: [64]u8 = undefined;
    @memcpy(bad[0..good.len], good);
    std.mem.writeInt(u32, bad[16..20], 2, .little);
    try testing.expectError(error.Malformed, propertyValue(bad[0..good.len]));
    std.mem.writeInt(u32, bad[16..20], 0x4000_0000, .little); // 32-bit items overflowing a 32-bit count
    try testing.expectError(error.Malformed, propertyValue(bad[0..good.len]));
    @memcpy(bad[0..good.len], good);
    bad[1] = 24;
    try testing.expectError(error.Malformed, propertyValue(bad[0..good.len]));
    try testing.expectError(error.Malformed, propertyValue(good[0..31]));
    for (0..good.len) |i| for ([_]u8{ 0xff, 0x80, 0x01 }) |x| {
        @memcpy(bad[0..good.len], good);
        bad[i] ^= x;
        if (propertyValue(bad[0..good.len])) |q| try testing.expect(q.value.len <= good.len - 32) else |_| {}
    };
}
