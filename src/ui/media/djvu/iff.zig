// SPDX-License-Identifier: MIT

//! DjVu's container (DjVu3 Specification, section 4): "AT&T" then one IFF85 FORM; chunks are a
//! four-character ID and a big-endian length, padded to an even offset; FORM chunks hold a secondary ID
//! and chunks of their own.

const std = @import("std");

pub const Error = error{Malformed};

pub const Chunk = struct {
    id: [4]u8,
    /// A FORM's secondary ID (DJVU, DJVM, DJVI, THUM), else zeros.
    kind: [4]u8 = @splat(0),
    /// The data: a FORM's chunks after its kind.
    data: []const u8,
    /// Where the chunk (its ID) starts in the file.
    offset: usize,
};

/// The file's top FORM.
pub fn top(bytes: []const u8) Error!Chunk {
    if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "AT&T")) return error.Malformed;
    var it: Iterator = .{ .b = bytes, .at = 4, .end = bytes.len };
    const c = (try it.next()) orelse return error.Malformed;
    if (!std.mem.eql(u8, &c.id, "FORM")) return error.Malformed;
    return c;
}

/// The chunk starting at `offset` (a DIRM entry's), with `bytes` the whole file.
pub fn at(bytes: []const u8, offset: usize) Error!Chunk {
    var it: Iterator = .{ .b = bytes, .at = offset, .end = bytes.len };
    return (try it.next()) orelse error.Malformed;
}

pub const Iterator = struct {
    b: []const u8,
    at: usize,
    end: usize,

    /// The chunks inside a FORM.
    pub fn of(file: []const u8, form: Chunk) Iterator {
        const start = @intFromPtr(form.data.ptr) - @intFromPtr(file.ptr);
        return .{ .b = file, .at = start, .end = start + form.data.len };
    }

    pub fn next(it: *Iterator) Error!?Chunk {
        if (it.at + 1 >= it.end) return null; // a pad byte or nothing left
        if (it.end - it.at < 8) return error.Malformed;
        const offset = it.at;
        const id = it.b[it.at..][0..4].*;
        const len = std.mem.readInt(u32, it.b[it.at + 4 ..][0..4], .big);
        if (len > it.end - it.at - 8) return error.Malformed;
        const data = it.b[it.at + 8 ..][0..len];
        it.at += 8 + len;
        it.at += it.at & 1;
        if (std.mem.eql(u8, &id, "FORM")) {
            if (len < 4) return error.Malformed;
            return .{ .id = id, .kind = data[0..4].*, .data = data[4..], .offset = offset };
        }
        return .{ .id = id, .data = data, .offset = offset };
    }
};
