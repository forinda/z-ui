// SPDX-License-Identifier: MIT

//! The WebSocket protocol's client side without I/O (RFC 6455): the
//! opening handshake's key and its `Sec-WebSocket-Accept` check (§4),
//! frames written masked, as a client must (§5.3), and frames read from
//! a server: fragmented messages put together, control frames between
//! their fragments, ping, pong, close and its codes (§5.5, §7.4), text
//! checked as UTF-8 (§8.1), every message held to `max_message`.
//!
//! A server breaking the protocol is a `Failure`: the close code to
//! send (1002 protocol error, 1007 invalid text, 1009 too big) before
//! the connection is dropped (§7.1.7).
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc6455
// ponytail: no extensions (permessage-deflate, RFC 7692): a server
// setting RSV bits is a protocol error. Text is checked once its
// message is whole, not as each fragment comes.

const std = @import("std");

/// The GUID the accept key is made with (§1.3).
pub const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// The largest message read by default: bigger ones close the
/// connection with 1009.
pub const default_max_message = 1 << 20;

/// A `Sec-WebSocket-Key`: 16 random bytes in base64.
pub const Key = [24]u8;

/// The key sent with the handshake, from 16 random bytes.
pub fn key(nonce: [16]u8) Key {
    var out: Key = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &nonce);
    return out;
}

/// Whether a server's `Sec-WebSocket-Accept` answers `k` (§4.2.2).
pub fn accepts(k: Key, accept: []const u8) bool {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(&k);
    sha.update(guid);
    var want: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&want, &sha.finalResult());
    return std.mem.eql(u8, std.mem.trim(u8, accept, " \t"), &want);
}

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,
};

/// The most a frame's head takes: 2 bytes, 8 of length, 4 of mask.
pub const max_head = 14;

/// Writes a client frame (FIN set, masked with `mask`) into `out`, at
/// least `max_head + payload.len` long. The bytes written.
pub fn writeFrame(out: []u8, op: Opcode, payload: []const u8, mask: [4]u8) []u8 {
    out[0] = 0x80 | @as(u8, @backingInt(op));
    var n: usize = 2;
    if (payload.len < 126) {
        out[1] = 0x80 | @as(u8, @intCast(payload.len));
    } else if (payload.len <= 0xffff) {
        out[1] = 0x80 | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload.len), .big);
        n = 4;
    } else {
        out[1] = 0x80 | 127;
        std.mem.writeInt(u64, out[2..10], payload.len, .big);
        n = 10;
    }
    @memcpy(out[n..][0..4], &mask);
    n += 4;
    for (payload, 0..) |c, i| out[n + i] = c ^ mask[i % 4];
    return out[0 .. n + payload.len];
}

/// A close frame's payload: `code` and `reason` (cut to fit a control
/// frame's 125 bytes, on a character).
pub fn closePayload(buf: *[125]u8, code: u16, reason: []const u8) []const u8 {
    std.mem.writeInt(u16, buf[0..2], code, .big);
    var n = @min(reason.len, buf.len - 2);
    if (n < reason.len) {
        while (n > 0 and reason[n] & 0xc0 == 0x80) n -= 1;
    }
    @memcpy(buf[2..][0..n], reason[0..n]);
    return buf[0 .. 2 + n];
}

/// Whether a server may close with `code` (§7.4.1, IANA's registry):
/// never 1004 to 1006, 1015 or the rest of 1000–2999 unassigned.
pub fn validCode(code: u16) bool {
    return switch (code) {
        1000...1003, 1007...1014, 3000...4999 => true,
        else => false,
    };
}

/// What a server's bytes said.
pub const Event = union(enum) {
    /// A whole message; its bytes valid until the next `next`.
    text: []const u8,
    binary: []const u8,
    /// The server pings: answer with a pong of the same bytes.
    ping: []const u8,
    pong: []const u8,
    /// The server closes: `code` null when it gave none.
    close: struct { code: ?u16, reason: []const u8 },
};

/// The close code to send to a server that broke the protocol.
pub const Failure = enum(u16) {
    protocol = 1002,
    invalid_text = 1007,
    too_big = 1009,
};

/// Reads a server's frames, a piece of the stream at a time.
pub const Reader = struct {
    max_message: usize = default_max_message,
    /// Set when `next` fails: the code to close with.
    failure: ?Failure = null,
    /// The frame head read so far.
    head: [max_head]u8 = undefined,
    head_len: u8 = 0,
    /// A frame's head was read: its payload comes.
    in_frame: bool = false,
    fin: bool = false,
    op: Opcode = .continuation,
    left: u64 = 0,
    /// A control frame's payload.
    control: [125]u8 = undefined,
    control_len: u8 = 0,
    /// The data message being put together, and its kind.
    message: std.ArrayList(u8) = .empty,
    kind: ?Opcode = null,
    /// `message` was handed out: cleared by the next call.
    handed: bool = false,

    pub fn deinit(r: *Reader, gpa: std.mem.Allocator) void {
        r.message.deinit(gpa);
    }

    fn fail(r: *Reader, why: Failure) error{Failed} {
        r.failure = why;
        return error.Failed;
    }

    /// The next event in `input`, taking the bytes it read from its
    /// front; null when it needs more. `error.Failed`: see `failure`,
    /// and read no more.
    pub fn next(r: *Reader, gpa: std.mem.Allocator, input: *[]const u8) error{ Failed, OutOfMemory }!?Event {
        if (r.failure) |why| return r.fail(why);
        if (r.handed) {
            r.message.clearRetainingCapacity();
            r.handed = false;
        }
        while (true) {
            if (!r.in_frame) {
                if (!r.fill(input, 2)) return null;
                const len7 = r.head[1] & 0x7f;
                const need: usize = switch (len7) {
                    126 => 4,
                    127 => 10,
                    else => 2,
                };
                if (!r.fill(input, need)) return null;
                try r.begin(gpa, len7);
            }
            const take: usize = @intCast(@min(r.left, input.len));
            if (@backingInt(r.op) >= 8) {
                @memcpy(r.control[r.control_len..][0..take], input.*[0..take]);
                r.control_len += @intCast(take);
            } else {
                r.message.appendSliceAssumeCapacity(input.*[0..take]);
            }
            input.* = input.*[take..];
            r.left -= take;
            if (r.left > 0) return null;
            r.in_frame = false;
            r.head_len = 0;
            if (@backingInt(r.op) >= 8) return try r.controlEvent();
            if (!r.fin) continue;
            const kind = r.kind.?;
            r.kind = null;
            r.handed = true;
            if (kind == .text) {
                if (!std.unicode.utf8ValidateSlice(r.message.items)) return r.fail(.invalid_text);
                return .{ .text = r.message.items };
            }
            return .{ .binary = r.message.items };
        }
    }

    /// Takes bytes into the head until it holds `n`: whether it does.
    fn fill(r: *Reader, input: *[]const u8, n: usize) bool {
        const take = @min(n -| r.head_len, input.len);
        @memcpy(r.head[r.head_len..][0..take], input.*[0..take]);
        r.head_len += @intCast(take);
        input.* = input.*[take..];
        return r.head_len >= n;
    }

    /// A whole head read: checks it and readies its payload.
    fn begin(r: *Reader, gpa: std.mem.Allocator, len7: u8) error{ Failed, OutOfMemory }!void {
        const b0 = r.head[0];
        if (b0 & 0x70 != 0) return r.fail(.protocol); // no extensions
        if (r.head[1] & 0x80 != 0) return r.fail(.protocol); // servers don't mask
        const op: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0))));
        const fin = b0 & 0x80 != 0;
        const len: u64 = switch (len7) {
            126 => std.mem.readInt(u16, r.head[2..4], .big),
            127 => std.mem.readInt(u64, r.head[2..10], .big),
            else => len7,
        };
        if (len >> 63 != 0) return r.fail(.protocol);
        // The shortest encoding only (§5.2).
        if ((len7 == 126 and len < 126) or (len7 == 127 and len <= 0xffff)) return r.fail(.protocol);
        switch (op) {
            .close, .ping, .pong => {
                if (!fin or len > 125) return r.fail(.protocol);
                r.control_len = 0;
            },
            .continuation, .text, .binary => {
                if ((op == .continuation) != (r.kind != null)) return r.fail(.protocol);
                if (len > r.max_message -| r.message.items.len) return r.fail(.too_big);
                try r.message.ensureUnusedCapacity(gpa, @intCast(len));
                if (op != .continuation) r.kind = op;
            },
            _ => return r.fail(.protocol),
        }
        r.op = op;
        r.fin = fin;
        r.left = len;
        r.in_frame = true;
    }

    fn controlEvent(r: *Reader) error{Failed}!Event {
        const body = r.control[0..r.control_len];
        return switch (r.op) {
            .ping => .{ .ping = body },
            .pong => .{ .pong = body },
            else => {
                if (body.len == 0) return .{ .close = .{ .code = null, .reason = "" } };
                if (body.len == 1) return r.fail(.protocol);
                const code = std.mem.readInt(u16, body[0..2], .big);
                if (!validCode(code)) return r.fail(.protocol);
                if (!std.unicode.utf8ValidateSlice(body[2..])) return r.fail(.invalid_text);
                return .{ .close = .{ .code = code, .reason = body[2..] } };
            },
        };
    }
};

const testing = std.testing;

test "#804: the handshake key and its accept, as RFC 6455's example" {
    // §1.3: the nonce "the sample nonce" in base64 and its accept.
    const k = key("the sample nonce".*);
    try testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", &k);
    try testing.expect(accepts(k, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="));
    try testing.expect(accepts(k, " s3pPLMBiTxaQ9kYGzzhZRbK+xOo= "));
    try testing.expect(!accepts(k, "s3pPLMBiTxaQ9kYGzzhZRbK+xOp="));
    try testing.expect(!accepts(k, ""));
}

test "#804: frames are written masked, lengths in 7, 16 and 64 bits" {
    var out: [max_head + 70000]u8 = undefined;
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    // §5.7: a masked "Hello".
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, writeFrame(&out, .text, "Hello", mask));
    const mid: [256]u8 = @splat(0);
    const f = writeFrame(&out, .binary, &mid, mask);
    try testing.expectEqualSlices(u8, &.{ 0x82, 0xfe, 0x01, 0x00 }, f[0..4]);
    try testing.expectEqual(8 + 256, f.len);
    try testing.expectEqual(mid[0] ^ mask[0], f[8]);
    const big: [70000]u8 = @splat(1);
    const g = writeFrame(&out, .binary, &big, mask);
    try testing.expectEqualSlices(u8, &.{ 0x82, 0xff, 0, 0, 0, 0, 0, 1, 0x11, 0x70 }, g[0..10]);
    try testing.expectEqual(14 + 70000, g.len);
    try testing.expectEqual(1 ^ mask[1], g[15]);
}

test "#804: a close payload is the code then the reason, cut on a character" {
    var buf: [125]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x03, 0xe8, 'b', 'y', 'e' }, closePayload(&buf, 1000, "bye"));
    const long: [130]u8 = @splat('a');
    try testing.expectEqual(125, closePayload(&buf, 1000, &long).len);
    var accented: [124]u8 = @splat('a');
    accented[122] = 0xc3;
    accented[123] = 0xa9;
    try testing.expectEqual(2 + 122, closePayload(&buf, 1001, &accented).len);
}

/// Test helper: a server frame (unmasked) into `out`.
fn serverFrame(out: []u8, fin: bool, op: u4, payload: []const u8) []const u8 {
    out[0] = (if (fin) @as(u8, 0x80) else 0) | op;
    var n: usize = 2;
    if (payload.len < 126) {
        out[1] = @intCast(payload.len);
    } else if (payload.len <= 0xffff) {
        out[1] = 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload.len), .big);
        n = 4;
    } else {
        out[1] = 127;
        std.mem.writeInt(u64, out[2..10], payload.len, .big);
        n = 10;
    }
    @memcpy(out[n..][0..payload.len], payload);
    return out[0 .. n + payload.len];
}

fn expectFails(r: *Reader, bytes: []const u8, want: Failure) !void {
    var in = bytes;
    while (true) {
        _ = r.next(testing.allocator, &in) catch |err| {
            try testing.expectEqual(error.Failed, err);
            try testing.expectEqual(want, r.failure.?);
            return;
        } orelse return error.TestExpectedFailure;
    }
}

test "#804: messages one byte at a time, fragmented with a ping between, and a close" {
    var r: Reader = .{};
    defer r.deinit(testing.allocator);
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    var b: [300]u8 = undefined;
    try stream.appendSlice(testing.allocator, serverFrame(&b, true, 1, "hi"));
    try stream.appendSlice(testing.allocator, serverFrame(&b, false, 1, "frag"));
    try stream.appendSlice(testing.allocator, serverFrame(&b, true, 9, "p"));
    try stream.appendSlice(testing.allocator, serverFrame(&b, false, 0, "men"));
    try stream.appendSlice(testing.allocator, serverFrame(&b, true, 0, "ted \xc3\xa9"));
    const big: [200]u8 = @splat(7);
    try stream.appendSlice(testing.allocator, serverFrame(&b, true, 2, &big));
    try stream.appendSlice(testing.allocator, serverFrame(&b, true, 10, ""));
    try stream.appendSlice(testing.allocator, serverFrame(&b, true, 8, "\x03\xe9gone"));
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(testing.allocator);
    var i: usize = 0;
    var events: usize = 0;
    while (i < stream.items.len) : (i += 1) {
        var in: []const u8 = stream.items[i .. i + 1];
        while (try r.next(testing.allocator, &in)) |e| {
            events += 1;
            switch (e) {
                .text => |t| try seen.print(testing.allocator, "T[{s}]", .{t}),
                .binary => |t| try seen.print(testing.allocator, "B{d}", .{t.len}),
                .ping => |t| try seen.print(testing.allocator, "P[{s}]", .{t}),
                .pong => |t| try seen.print(testing.allocator, "O[{s}]", .{t}),
                .close => |c| try seen.print(testing.allocator, "C{?d}[{s}]", .{ c.code, c.reason }),
            }
        }
        try testing.expectEqual(0, in.len);
    }
    try testing.expectEqualStrings("T[hi]P[p]T[fragmented \xc3\xa9]B200O[]C1001[gone]", seen.items);
    // A close with no payload has no code.
    var r2: Reader = .{};
    defer r2.deinit(testing.allocator);
    var in: []const u8 = serverFrame(&b, true, 8, "");
    try testing.expectEqual(@as(?u16, null), (try r2.next(testing.allocator, &in)).?.close.code);
}

test "#804: a server breaking the protocol: the close code to send" {
    var b: [300]u8 = undefined;
    var r: Reader = .{ .max_message = 8 };
    defer r.deinit(testing.allocator);
    try expectFails(&r, serverFrame(&b, true, 1, "\xff\xfe"), .invalid_text);
    r.deinit(testing.allocator);
    r = .{};
    try expectFails(&r, serverFrame(&b, true, 1, "a\xc3"), .invalid_text); // cut mid character
    r.deinit(testing.allocator);
    r = .{};
    try expectFails(&r, serverFrame(&b, true, 8, "\x03\xe8\xff"), .invalid_text); // close reason
    r.deinit(testing.allocator);
    r = .{ .max_message = 8 };
    try expectFails(&r, serverFrame(&b, true, 2, "123456789"), .too_big);
    r.deinit(testing.allocator);
    r = .{ .max_message = 8 };
    var frags: std.ArrayList(u8) = .empty;
    defer frags.deinit(testing.allocator);
    try frags.appendSlice(testing.allocator, serverFrame(&b, false, 2, "12345"));
    try frags.appendSlice(testing.allocator, serverFrame(&b, true, 0, "6789"));
    try expectFails(&r, frags.items, .too_big);
    // Protocol errors.
    const cases = [_][]const u8{
        &.{ 0x80, 0x00 }, // continuation with nothing to continue
        &.{ 0x83, 0x00 }, // reserved opcode
        &.{ 0x8b, 0x00 }, // reserved control opcode
        &.{ 0xc1, 0x00 }, // RSV1 without an extension
        &.{ 0x81, 0x81, 1, 2, 3, 4, 'a' }, // masked by the server
        &.{ 0x09, 0x00 }, // a fragmented ping
        &.{ 0x89, 0x7e, 0x00, 0x7e }, // a ping over 125 bytes
        &.{ 0x88, 0x01, 0x03 }, // a close of one byte
        &.{ 0x88, 0x02, 0x03, 0xed }, // 1005, never sent
        &.{ 0x88, 0x02, 0x03, 0xe7 }, // 999
        &.{ 0x88, 0x02, 0x13, 0x88 }, // 5000
        &.{ 0x82, 0x7f, 0x80, 0, 0, 0, 0, 0, 0, 0 }, // a 64-bit length with its top bit
        &.{ 0x01, 0x01, 'a', 0x81, 0x01, 'b' }, // a new message inside a fragmented one
        &.{ 0x81, 0x7e, 0x00, 0x01, 'a' }, // a 16-bit length under 126
        &.{ 0x82, 0x7f, 0, 0, 0, 0, 0, 0, 0xff, 0xff }, // a 64-bit length under 65536
    };
    for (cases) |c| {
        r.deinit(testing.allocator);
        r = .{};
        try expectFails(&r, c, .protocol);
    }
    // Codes a server may send.
    for ([_]u16{ 1000, 1001, 1003, 1007, 1011, 1014, 3000, 4999 }) |code| {
        r.deinit(testing.allocator);
        r = .{};
        var pl: [2]u8 = undefined;
        std.mem.writeInt(u16, &pl, code, .big);
        var in: []const u8 = serverFrame(&b, true, 8, &pl);
        try testing.expectEqual(@as(?u16, code), (try r.next(testing.allocator, &in)).?.close.code);
    }
}

test "#804: reading never fails on its allocations but out of memory" {
    var b: [64]u8 = undefined;
    var frags: [64]u8 = undefined;
    const one = serverFrame(&b, false, 1, "ab");
    @memcpy(frags[0..one.len], one);
    const two = serverFrame(b[one.len..], true, 0, "cd");
    @memcpy(frags[one.len..][0..two.len], two);
    const bytes = frags[0 .. one.len + two.len];
    const T = struct {
        fn run(gpa: std.mem.Allocator, s: []const u8) !void {
            var r: Reader = .{};
            defer r.deinit(gpa);
            var in = s;
            var got = false;
            while (try r.next(gpa, &in)) |e| got = std.mem.eql(u8, e.text, "abcd");
            try testing.expect(got);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, T.run, .{bytes});
}
