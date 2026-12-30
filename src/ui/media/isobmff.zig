// SPDX-License-Identifier: MIT

//! The ISO base media file format's boxes (ISO/IEC 14496-12 § 4.2), read by HEIF (`heif.zig`, #975) and MP4
//! (`mp4.zig`, #983): a box's size and type, a full box's version and flags, big-endian fields; every size checked
//! against what holds it.

const std = @import("std");

/// A box that doesn't fit what holds it.
pub const Error = error{Malformed};

/// Whether `bytes` start with an `ftyp` box naming one of `names` as its major or a compatible brand (not its
/// minor version).
pub fn ftypNames(bytes: []const u8, names: []const *const [4]u8) bool {
    if (bytes.len < 16 or !std.mem.eql(u8, bytes[4..8], "ftyp")) return false;
    // A size of 1: the 64-bit size follows the type, the brands after it.
    var size: u64 = std.mem.readInt(u32, bytes[0..4], .big);
    var head: usize = 8;
    if (size == 1) {
        if (bytes.len < 24) return false;
        size = std.mem.readInt(u64, bytes[8..16], .big);
        head = 16;
    }
    if (size < head + 8 or size > bytes.len) return false;
    // The major brand, the minor version, then the compatible brands.
    var at: usize = head;
    while (at + 4 <= size) : (at += if (at == head) 8 else 4) {
        for (names) |b| if (std.mem.eql(u8, bytes[at..][0..4], b)) return true;
    }
    return false;
}

/// A box: its type and what's inside its header.
pub const Box = struct { kind: [4]u8, body: []const u8 };

/// The boxes one after another in `bytes`, each's size checked against
/// what's left: 1 a 64-bit size after the type, 0 the rest.
pub const Boxes = struct {
    bytes: []const u8,
    at: usize = 0,

    /// The next box, null at the end; a size past the bytes `Malformed`.
    pub fn next(it: *Boxes) Error!?Box {
        if (it.at == it.bytes.len) return null;
        const rest = it.bytes[it.at..];
        if (rest.len < 8) return error.Malformed;
        const size32 = std.mem.readInt(u32, rest[0..4], .big);
        var header: usize = 8;
        var size: u64 = size32;
        if (size32 == 1) {
            if (rest.len < 16) return error.Malformed;
            size = std.mem.readInt(u64, rest[8..16], .big);
            header = 16;
        } else if (size32 == 0) size = rest.len;
        if (size < header or size > rest.len) return error.Malformed;
        it.at += @intCast(size);
        return .{ .kind = rest[4..8].*, .body = rest[header..@intCast(size)] };
    }
};

/// A full box's version and flags, and what follows them.
pub const Full = struct { version: u8, flags: u24, r: Reader };

/// A full box's version, flags and the rest of its body.
pub fn full(body: []const u8) Error!Full {
    if (body.len < 4) return error.Malformed;
    return .{ .version = body[0], .flags = std.mem.readInt(u24, body[1..4], .big), .r = .{ .buf = body[4..] } };
}

/// Big-endian fields, each checked against the bytes.
pub const Reader = struct {
    buf: []const u8,
    at: usize = 0,

    /// The next big-endian integer of type `T`; past the end `Malformed`.
    pub fn int(r: *Reader, comptime T: type) Error!T {
        const n = @sizeOf(T);
        if (r.buf.len - r.at < n) return error.Malformed;
        defer r.at += n;
        return std.mem.readInt(T, r.buf[r.at..][0..n], .big);
    }

    /// An unsigned field of 0, 4 or 8 bytes (iloc's).
    pub fn sized(r: *Reader, size: u8) Error!u64 {
        return switch (size) {
            0 => 0,
            4 => try r.int(u32),
            8 => try r.int(u64),
            else => error.Malformed,
        };
    }

    /// The next four-character code.
    pub fn tag(r: *Reader) Error![4]u8 {
        if (r.buf.len - r.at < 4) return error.Malformed;
        defer r.at += 4;
        return r.buf[r.at..][0..4].*;
    }
};

/// Whether a box type is `name`.
pub fn is(kind: [4]u8, comptime name: *const [4]u8) bool {
    return std.mem.eql(u8, &kind, name);
}
