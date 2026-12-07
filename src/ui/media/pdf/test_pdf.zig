// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: writes PDF files from object bodies, with a classic xref
//! table or an xref stream, objects packed into an object stream, an
//! incremental update, or a broken xref, so the reader's tests can build
//! any shape of file.
//!
//! Spec: ISO 32000-1 (PDF 1.7), 7.5 File structure.

const std = @import("std");

/// What to write.
pub const Options = struct {
    /// Object i + 1's body (what goes between `obj` and `endobj`).
    objects: []const []const u8,
    /// The catalog's object number.
    root: u32 = 1,
    /// An xref stream instead of a table.
    xref_stream: bool = false,
    /// With `xref_stream`: objects without streams go in an object stream.
    object_stream: bool = false,
    /// Objects added by an incremental update: number and new body.
    update: []const struct { num: u32, body: []const u8 } = &.{},
    /// Point startxref at nothing, so the xref must be rebuilt.
    broken_xref: bool = false,
};

/// Writes the file; the caller frees it.
pub fn build(gpa: std.mem.Allocator, o: Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "%PDF-1.7\n%\xe2\xe3\xcf\xd3\n");
    const n = o.objects.len;
    var offsets = try gpa.alloc(usize, n + 3);
    defer gpa.free(offsets);
    @memset(offsets, 0);
    // In an object stream: (number, index) per packed object.
    var packed_at = try gpa.alloc(?u32, n + 3);
    defer gpa.free(packed_at);
    @memset(packed_at, null);
    var packed_objs: std.ArrayList(u8) = .empty;
    defer packed_objs.deinit(gpa);
    var header: std.ArrayList(u8) = .empty;
    defer header.deinit(gpa);
    var count: u32 = 0;
    for (o.objects, 1..) |body, num| {
        if (o.object_stream and std.mem.indexOf(u8, body, "stream") == null) {
            try header.print(gpa, "{d} {d} ", .{ num, packed_objs.items.len });
            try packed_objs.appendSlice(gpa, body);
            try packed_objs.append(gpa, '\n');
            packed_at[num] = count;
            count += 1;
            continue;
        }
        offsets[num] = out.items.len;
        try out.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ num, body });
    }
    const stm_num: u32 = @intCast(n + 1);
    if (o.object_stream) {
        offsets[stm_num] = out.items.len;
        try out.print(gpa, "{d} 0 obj\n<< /Type /ObjStm /N {d} /First {d} /Length {d} >>\nstream\n{s}{s}\nendstream\nendobj\n", .{ stm_num, count, header.items.len, header.items.len + packed_objs.items.len, header.items, packed_objs.items });
    }
    const xref_at = out.items.len;
    const size = n + 3;
    if (o.xref_stream) {
        const xnum = n + 2;
        offsets[xnum] = xref_at;
        var rows: std.ArrayList(u8) = .empty;
        defer rows.deinit(gpa);
        for (0..size) |i| {
            if (i == 0 or (offsets[i] == 0 and packed_at[i] == null)) {
                try rows.appendSlice(gpa, &.{ 0, 0, 0, 0, 0, 0xff, 0xff });
            } else if (packed_at[i]) |idx| {
                try rows.append(gpa, 2);
                try rows.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, stm_num)));
                try rows.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(idx))));
            } else {
                try rows.append(gpa, 1);
                try rows.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(offsets[i]))));
                try rows.appendSlice(gpa, &.{ 0, 0 });
            }
        }
        try out.print(gpa, "{d} 0 obj\n<< /Type /XRef /Size {d} /W [1 4 2] /Root {d} 0 R /Length {d} >>\nstream\n", .{ xnum, size, o.root, rows.items.len });
        try out.appendSlice(gpa, rows.items);
        try out.appendSlice(gpa, "\nendstream\nendobj\n");
    } else {
        try out.print(gpa, "xref\n0 {d}\n0000000000 65535 f \n", .{size});
        for (1..size) |i| {
            if (offsets[i] == 0) try out.appendSlice(gpa, "0000000000 65535 f \n") else try out.print(gpa, "{d:0>10} 00000 n \n", .{offsets[i]});
        }
        try out.print(gpa, "trailer\n<< /Size {d} /Root {d} 0 R >>\n", .{ size, o.root });
    }
    // The fault goes in the last startxref, the one a reader starts from.
    try out.print(gpa, "startxref\n{d}\n%%EOF\n", .{if (o.broken_xref and o.update.len == 0) 999999 else xref_at});
    if (o.update.len > 0) {
        var at = try gpa.alloc(usize, o.update.len);
        defer gpa.free(at);
        for (o.update, 0..) |u, i| {
            at[i] = out.items.len;
            try out.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ u.num, u.body });
        }
        const x2 = out.items.len;
        try out.appendSlice(gpa, "xref\n");
        for (o.update, 0..) |u, i| try out.print(gpa, "{d} 1\n{d:0>10} 00000 n \n", .{ u.num, at[i] });
        try out.print(gpa, "trailer\n<< /Size {d} /Root {d} 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{ size, o.root, xref_at, if (o.broken_xref) 999999 else x2 });
    }
    return out.toOwnedSlice(gpa);
}
