// SPDX-License-Identifier: MIT

//! Test-only: writes CCITT fax data (T.4 Group 3, one- and
//! two-dimensional, and T.6 Group 4) from rows drawn as text ('#' black,
//! anything else white), choosing modes as T.4 4.2.1.3's coding
//! procedure does, so the decoder's tests can build any case.
//!
//! Spec: ITU-T T.4 (07/2003) 4.1, 4.2; ITU-T T.6 (11/88).

const std = @import("std");
const ccitt = @import("ccitt.zig");

/// How the data is laid out.
pub const Options = struct {
    /// As `ccitt.Params.k`: below 0 Group 4, 0 one-dimensional, above 0
    /// every K-th line one-dimensional and the rest two-dimensional.
    k: i64 = -1,
    /// An end-of-line code before each line.
    eol: bool = false,
    /// Each line (or its EOL) ends padded to a byte: zeros before the
    /// line, or before its EOL so the EOL ends on a byte.
    byte_align: bool = false,
    /// The end of the data marked: Group 4's EOFB, Group 3's RTC.
    end: bool = true,
};

const Writer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    bits: u64 = 0,

    fn put(w: *Writer, code: []const u8) !void {
        for (code) |c| {
            if (w.bits % 8 == 0) try w.out.append(w.gpa, 0);
            if (c == '1') w.out.items[w.out.items.len - 1] |= @as(u8, 0x80) >> @intCast(w.bits % 8);
            w.bits += 1;
        }
    }

    fn zeros(w: *Writer, n: u64) !void {
        for (0..n) |_| try w.put("0");
    }

    fn run(w: *Writer, color: u1, length: u32) !void {
        const codes: []const ccitt.Code = if (color == 0) &ccitt.white_codes else &ccitt.black_codes;
        var left = length;
        while (left >= 2560) : (left -= 2560) try w.put(find(codes, 2560));
        if (left >= 64) {
            try w.put(find(codes, left / 64 * 64));
            left %= 64;
        }
        try w.put(find(codes, left));
    }

    fn mode(w: *Writer, m: ccitt.Mode, delta: i64) !void {
        for (ccitt.mode_codes) |c| if (c[1] == m and c[2] == delta) return w.put(c[0]);
        unreachable;
    }
};

fn find(codes: []const ccitt.Code, length: u32) []const u8 {
    for (codes) |c| if (c[1] == length) return c[0];
    unreachable;
}

const eol_code = "000000000001";

/// Codes `rows` (each as wide as the first; none: the end marks alone,
/// with `end`). Caller frees the result.
pub fn encode(gpa: std.mem.Allocator, rows: []const []const u8, opts: Options) ![]u8 {
    var w: Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    const columns: u32 = if (rows.len == 0) 0 else @intCast(rows[0].len);
    var ref: std.ArrayList(u32) = .empty;
    defer ref.deinit(gpa);
    var cur: std.ArrayList(u32) = .empty;
    defer cur.deinit(gpa);
    for (rows, 0..) |row, y| {
        cur.clearRetainingCapacity();
        var prev: u8 = 0;
        for (row, 0..) |c, x| {
            const b: u8 = @intFromBool(c == '#');
            if (b != prev) try cur.append(gpa, @intCast(x));
            prev = b;
        }
        if (opts.eol) {
            if (opts.byte_align) try w.zeros((8 - (w.bits + 12) % 8) % 8);
            try w.put(eol_code);
        } else if (opts.byte_align) try w.zeros((8 - w.bits % 8) % 8);
        const two_d = if (opts.k > 0) y % @as(usize, @intCast(opts.k)) != 0 else opts.k < 0;
        if (opts.k > 0) try w.put(if (two_d) "0" else "1");
        if (two_d) try line2d(&w, ref.items, cur.items, columns) else try line1d(&w, cur.items, columns);
        std.mem.swap(std.ArrayList(u32), &ref, &cur);
    }
    if (opts.end) {
        const n: usize = if (opts.k < 0) 2 else 6;
        for (0..n) |_| {
            try w.put(eol_code);
            if (opts.k > 0) try w.put("1");
        }
    }
    return w.out.toOwnedSlice(gpa);
}

fn line1d(w: *Writer, cur: []const u32, columns: u32) !void {
    var pos: u32 = 0;
    var color: u1 = 0;
    var i: usize = 0;
    while (pos < columns) : (color ^= 1) {
        const next = if (i < cur.len) cur[i] else columns;
        i += 1;
        try w.run(color, next - pos);
        pos = next;
    }
}

/// The first change in `line` past `a0` to `color` (even changes are to
/// black), or `columns`.
fn after(line: []const u32, a0: i64, color: u1, columns: u32) struct { i64, i64 } {
    for (line, 0..) |c, i| if (c > a0 and i % 2 == color) {
        return .{ c, if (i + 1 < line.len) line[i + 1] else columns };
    };
    return .{ columns, columns };
}

fn line2d(w: *Writer, ref: []const u32, cur: []const u32, columns: u32) !void {
    var a0: i64 = -1;
    var color: u1 = 0;
    while (a0 < columns) {
        const a1, const a2 = after(cur, a0, color, columns);
        const b1, const b2 = after(ref, a0, color, columns);
        if (b2 < a1) {
            try w.mode(.pass, 0);
            a0 = b2;
        } else if (@abs(a1 - b1) <= 3) {
            try w.mode(.vertical, a1 - b1);
            a0 = a1;
            color ^= 1;
        } else {
            try w.mode(.horizontal, 0);
            try w.run(color, @intCast(a1 - @max(a0, 0)));
            try w.run(color ^ 1, @intCast(a2 - a1));
            a0 = a2;
        }
    }
}
