// SPDX-License-Identifier: MIT

//! JBIG2's Huffman tables (T.88 Annex B): a table is a list of lines,
//! each a prefix code and a range of values (its low value and how many
//! bits follow the prefix to pick one), plus a lower range line (values
//! below the table, read downwards), an upper one (values above it) and
//! an out-of-band value that ends a run. Codes come from the lines'
//! prefix lengths alone, canonically (B.3); the fifteen standard tables
//! (B.5, Tables B.1 to B.15) are built at compile time and checked there
//! against the codes the spec lists, and custom ones are read from table
//! segments (type 53, B.2). Huffman-coded symbol dictionaries and text
//! regions (`jbig2_text.zig`) read every value through them.
//!
//! Spec: ITU-T T.88 (06/2015) Annex B; 7.4.13 (table segments).
//!
//! Untrusted input: a table segment has at most `max_lines` lines, each
//! prefix and range at most 32 bits, its range not empty; reads past the
//! data are `Malformed`, as are bits no line's code matches.

const std = @import("std");
const Error = @import("jbig2.zig").Error;

/// A table line (B.1): values `low` to `low + 2^rangelen - 1` after a
/// prefix of `preflen` bits (0: the line has no code).
pub const Line = struct {
    preflen: u8,
    rangelen: u8 = 0,
    low: i64 = 0,
    /// The lower range line: `low - n` for the `n` read after its prefix.
    lower: bool = false,
    /// The out-of-band value.
    oob: bool = false,
};

/// The most lines a table segment may have (its range lines aside).
pub const max_lines = 1024;

/// A table: its lines and their codes, found by prefix length.
pub const Table = struct {
    lines: []const Line,
    /// Line indices by prefix length, then by their order in `lines`.
    order: []const u32,
    shape: Shape,

    /// The next value from `b`; null for the out-of-band value.
    pub fn decode(t: *const Table, b: *Bits) Error!?i64 {
        var v: u64 = 0;
        for (1..33) |len| {
            v = v << 1 | try b.read(1);
            const c = t.shape.count[len];
            if (c != 0 and v >= t.shape.first[len] and v - t.shape.first[len] < c) {
                const line = t.lines[t.order[t.shape.start[len] + @as(u32, @intCast(v - t.shape.first[len]))]];
                if (line.oob) return null;
                const r: i64 = @intCast(try b.read(@intCast(line.rangelen)));
                return if (line.lower) line.low - r else line.low + r;
            }
        }
        return error.Malformed;
    }
};

/// What B.3's assignment gives a table: per prefix length, how many
/// lines, the first code and where they start in `Table.order`.
pub const Shape = struct {
    count: [33]u32 = @splat(0),
    first: [33]u64 = @splat(0),
    start: [33]u32 = @splat(0),
};

/// B.3: codes by prefix length, in line order; `order` (one slot a
/// line) gets the lines with codes by length.
pub fn assign(lines: []const Line, order: []u32) Shape {
    var s: Shape = .{};
    for (lines) |l| s.count[l.preflen] += 1;
    s.count[0] = 0;
    var at: u32 = 0;
    for (1..33) |len| {
        s.first[len] = (s.first[len - 1] + s.count[len - 1]) << 1;
        s.start[len] = at;
        at += s.count[len];
    }
    var next = s.start;
    for (lines, 0..) |l, i| if (l.preflen != 0) {
        order[next[l.preflen]] = @intCast(i);
        next[l.preflen] += 1;
    };
    return s;
}

/// A table of `lines` (each prefix at most 32 bits), its order in
/// `order` (as many slots as lines).
pub fn table(lines: []const Line, order: []u32) Table {
    return .{ .lines = lines, .order = order, .shape = assign(lines, order) };
}

/// A standard table's line with the code the spec lists for it.
const Std = struct { i64, u8, u8, u32, enum { range, lower, oob } };

fn standardTable(comptime rows: []const Std) Table {
    @setEvalBranchQuota(100_000);
    const lines = comptime blk: {
        var ls: [rows.len]Line = undefined;
        for (rows, &ls) |r, *l| l.* = .{ .low = r[0], .preflen = r[1], .rangelen = r[2], .lower = r[4] == .lower, .oob = r[4] == .oob };
        break :blk ls;
    };
    const built = comptime blk: {
        var o: [rows.len]u32 = undefined;
        const s = assign(&lines, &o);
        // Each line's code as B.3 assigns it, against the spec's.
        for (rows, 0..) |r, i| {
            const k = std.mem.indexOfScalar(u32, o[s.start[r[1]]..][0..s.count[r[1]]], i).?;
            if (s.first[r[1]] + k != r[3]) @compileError("a standard table's codes aren't the spec's");
        }
        break :blk .{ o, s };
    };
    const final_lines = lines;
    const final_order = built[0];
    return .{ .lines = &final_lines, .order = &final_order, .shape = built[1] };
}

/// Tables B.1 to B.15 (`standard[0]` is B.1): (low, prefix length,
/// range length, code, kind), as T.88 lists them.
pub const standard = [15]Table{
    standardTable(&.{ .{ 0, 1, 4, 0x0, .range }, .{ 16, 2, 8, 0x2, .range }, .{ 272, 3, 16, 0x6, .range }, .{ 65808, 3, 32, 0x7, .range } }),
    standardTable(&.{ .{ 0, 1, 0, 0x0, .range }, .{ 1, 2, 0, 0x2, .range }, .{ 2, 3, 0, 0x6, .range }, .{ 3, 4, 3, 0xe, .range }, .{ 11, 5, 6, 0x1e, .range }, .{ 75, 6, 32, 0x3e, .range }, .{ 0, 6, 0, 0x3f, .oob } }),
    standardTable(&.{ .{ -256, 8, 8, 0xfe, .range }, .{ 0, 1, 0, 0x0, .range }, .{ 1, 2, 0, 0x2, .range }, .{ 2, 3, 0, 0x6, .range }, .{ 3, 4, 3, 0xe, .range }, .{ 11, 5, 6, 0x1e, .range }, .{ -257, 8, 32, 0xff, .lower }, .{ 75, 7, 32, 0x7e, .range }, .{ 0, 6, 0, 0x3e, .oob } }),
    standardTable(&.{ .{ 1, 1, 0, 0x0, .range }, .{ 2, 2, 0, 0x2, .range }, .{ 3, 3, 0, 0x6, .range }, .{ 4, 4, 3, 0xe, .range }, .{ 12, 5, 6, 0x1e, .range }, .{ 76, 5, 32, 0x1f, .range } }),
    standardTable(&.{ .{ -255, 7, 8, 0x7e, .range }, .{ 1, 1, 0, 0x0, .range }, .{ 2, 2, 0, 0x2, .range }, .{ 3, 3, 0, 0x6, .range }, .{ 4, 4, 3, 0xe, .range }, .{ 12, 5, 6, 0x1e, .range }, .{ -256, 7, 32, 0x7f, .lower }, .{ 76, 6, 32, 0x3e, .range } }),
    standardTable(&.{ .{ -2048, 5, 10, 0x1c, .range }, .{ -1024, 4, 9, 0x8, .range }, .{ -512, 4, 8, 0x9, .range }, .{ -256, 4, 7, 0xa, .range }, .{ -128, 5, 6, 0x1d, .range }, .{ -64, 5, 5, 0x1e, .range }, .{ -32, 4, 5, 0xb, .range }, .{ 0, 2, 7, 0x0, .range }, .{ 128, 3, 7, 0x2, .range }, .{ 256, 3, 8, 0x3, .range }, .{ 512, 4, 9, 0xc, .range }, .{ 1024, 4, 10, 0xd, .range }, .{ -2049, 6, 32, 0x3e, .lower }, .{ 2048, 6, 32, 0x3f, .range } }),
    standardTable(&.{ .{ -1024, 4, 9, 0x8, .range }, .{ -512, 3, 8, 0x0, .range }, .{ -256, 4, 7, 0x9, .range }, .{ -128, 5, 6, 0x1a, .range }, .{ -64, 5, 5, 0x1b, .range }, .{ -32, 4, 5, 0xa, .range }, .{ 0, 4, 5, 0xb, .range }, .{ 32, 5, 5, 0x1c, .range }, .{ 64, 5, 6, 0x1d, .range }, .{ 128, 4, 7, 0xc, .range }, .{ 256, 3, 8, 0x1, .range }, .{ 512, 3, 9, 0x2, .range }, .{ 1024, 3, 10, 0x3, .range }, .{ -1025, 5, 32, 0x1e, .lower }, .{ 2048, 5, 32, 0x1f, .range } }),
    standardTable(&.{ .{ -15, 8, 3, 0xfc, .range }, .{ -7, 9, 1, 0x1fc, .range }, .{ -5, 8, 1, 0xfd, .range }, .{ -3, 9, 0, 0x1fd, .range }, .{ -2, 7, 0, 0x7c, .range }, .{ -1, 4, 0, 0xa, .range }, .{ 0, 2, 1, 0x0, .range }, .{ 2, 5, 0, 0x1a, .range }, .{ 3, 6, 0, 0x3a, .range }, .{ 4, 3, 4, 0x4, .range }, .{ 20, 6, 1, 0x3b, .range }, .{ 22, 4, 4, 0xb, .range }, .{ 38, 4, 5, 0xc, .range }, .{ 70, 5, 6, 0x1b, .range }, .{ 134, 5, 7, 0x1c, .range }, .{ 262, 6, 7, 0x3c, .range }, .{ 390, 7, 8, 0x7d, .range }, .{ 646, 6, 10, 0x3d, .range }, .{ -16, 9, 32, 0x1fe, .lower }, .{ 1670, 9, 32, 0x1ff, .range }, .{ 0, 2, 0, 0x1, .oob } }),
    standardTable(&.{ .{ -31, 8, 4, 0xfc, .range }, .{ -15, 9, 2, 0x1fc, .range }, .{ -11, 8, 2, 0xfd, .range }, .{ -7, 9, 1, 0x1fd, .range }, .{ -5, 7, 1, 0x7c, .range }, .{ -3, 4, 1, 0xa, .range }, .{ -1, 3, 1, 0x2, .range }, .{ 1, 3, 1, 0x3, .range }, .{ 3, 5, 1, 0x1a, .range }, .{ 5, 6, 1, 0x3a, .range }, .{ 7, 3, 5, 0x4, .range }, .{ 39, 6, 2, 0x3b, .range }, .{ 43, 4, 5, 0xb, .range }, .{ 75, 4, 6, 0xc, .range }, .{ 139, 5, 7, 0x1b, .range }, .{ 267, 5, 8, 0x1c, .range }, .{ 523, 6, 8, 0x3c, .range }, .{ 779, 7, 9, 0x7d, .range }, .{ 1291, 6, 11, 0x3d, .range }, .{ -32, 9, 32, 0x1fe, .lower }, .{ 3339, 9, 32, 0x1ff, .range }, .{ 0, 2, 0, 0x0, .oob } }),
    standardTable(&.{ .{ -21, 7, 4, 0x7a, .range }, .{ -5, 8, 0, 0xfc, .range }, .{ -4, 7, 0, 0x7b, .range }, .{ -3, 5, 0, 0x18, .range }, .{ -2, 2, 2, 0x0, .range }, .{ 2, 5, 0, 0x19, .range }, .{ 3, 6, 0, 0x36, .range }, .{ 4, 7, 0, 0x7c, .range }, .{ 5, 8, 0, 0xfd, .range }, .{ 6, 2, 6, 0x1, .range }, .{ 70, 5, 5, 0x1a, .range }, .{ 102, 6, 5, 0x37, .range }, .{ 134, 6, 6, 0x38, .range }, .{ 198, 6, 7, 0x39, .range }, .{ 326, 6, 8, 0x3a, .range }, .{ 582, 6, 9, 0x3b, .range }, .{ 1094, 6, 10, 0x3c, .range }, .{ 2118, 7, 11, 0x7d, .range }, .{ -22, 8, 32, 0xfe, .lower }, .{ 4166, 8, 32, 0xff, .range }, .{ 0, 2, 0, 0x2, .oob } }),
    standardTable(&.{ .{ 1, 1, 0, 0x0, .range }, .{ 2, 2, 1, 0x2, .range }, .{ 4, 4, 0, 0xc, .range }, .{ 5, 4, 1, 0xd, .range }, .{ 7, 5, 1, 0x1c, .range }, .{ 9, 5, 2, 0x1d, .range }, .{ 13, 6, 2, 0x3c, .range }, .{ 17, 7, 2, 0x7a, .range }, .{ 21, 7, 3, 0x7b, .range }, .{ 29, 7, 4, 0x7c, .range }, .{ 45, 7, 5, 0x7d, .range }, .{ 77, 7, 6, 0x7e, .range }, .{ 141, 7, 32, 0x7f, .range } }),
    standardTable(&.{ .{ 1, 1, 0, 0x0, .range }, .{ 2, 2, 0, 0x2, .range }, .{ 3, 3, 1, 0x6, .range }, .{ 5, 5, 0, 0x1c, .range }, .{ 6, 5, 1, 0x1d, .range }, .{ 8, 6, 1, 0x3c, .range }, .{ 10, 7, 0, 0x7a, .range }, .{ 11, 7, 1, 0x7b, .range }, .{ 13, 7, 2, 0x7c, .range }, .{ 17, 7, 3, 0x7d, .range }, .{ 25, 7, 4, 0x7e, .range }, .{ 41, 8, 5, 0xfe, .range }, .{ 73, 8, 32, 0xff, .range } }),
    standardTable(&.{ .{ 1, 1, 0, 0x0, .range }, .{ 2, 3, 0, 0x4, .range }, .{ 3, 4, 0, 0xc, .range }, .{ 4, 5, 0, 0x1c, .range }, .{ 5, 4, 1, 0xd, .range }, .{ 7, 3, 3, 0x5, .range }, .{ 15, 6, 1, 0x3a, .range }, .{ 17, 6, 2, 0x3b, .range }, .{ 21, 6, 3, 0x3c, .range }, .{ 29, 6, 4, 0x3d, .range }, .{ 45, 6, 5, 0x3e, .range }, .{ 77, 7, 6, 0x7e, .range }, .{ 141, 7, 32, 0x7f, .range } }),
    standardTable(&.{ .{ -2, 3, 0, 0x4, .range }, .{ -1, 3, 0, 0x5, .range }, .{ 0, 1, 0, 0x0, .range }, .{ 1, 3, 0, 0x6, .range }, .{ 2, 3, 0, 0x7, .range } }),
    standardTable(&.{ .{ -24, 7, 4, 0x7c, .range }, .{ -8, 6, 2, 0x3c, .range }, .{ -4, 5, 1, 0x1c, .range }, .{ -2, 4, 0, 0xc, .range }, .{ -1, 3, 0, 0x4, .range }, .{ 0, 1, 0, 0x0, .range }, .{ 1, 3, 0, 0x5, .range }, .{ 2, 4, 0, 0xd, .range }, .{ 3, 5, 1, 0x1d, .range }, .{ 5, 6, 2, 0x3d, .range }, .{ 9, 7, 4, 0x7d, .range }, .{ -25, 7, 32, 0x7e, .lower }, .{ 25, 7, 32, 0x7f, .range } }),
};

/// A table segment's data (B.2): its lines (allocated with `a`, charged
/// to `budget`) and codes.
pub fn parse(a: std.mem.Allocator, body: []const u8, budget: *usize) Error!Table {
    if (body.len < 9) return error.Malformed;
    const flags = body[0];
    const oob = flags & 1 != 0;
    const ps: u6 = @intCast((flags >> 1 & 7) + 1);
    const rs: u6 = @intCast((flags >> 4 & 7) + 1);
    const low: i64 = std.mem.readInt(i32, body[1..5], .big);
    const high: i64 = std.mem.readInt(i32, body[5..9], .big);
    if (high <= low) return error.Malformed;
    // Counted first, then read into exactly as many lines.
    var n: usize = 0;
    {
        var b: Bits = .{ .data = body[9..] };
        var cur = low;
        while (cur < high) : (n += 1) {
            if (n == max_lines) return error.TooLarge;
            _ = try b.read(ps);
            const range = try b.read(rs);
            if (range > 32) return error.Malformed;
            cur += @as(i64, 1) << @intCast(range);
        }
    }
    const count = n + 2 + @intFromBool(oob);
    const bytes = count * (@sizeOf(Line) + @sizeOf(u32));
    if (bytes > budget.*) return error.TooLarge;
    budget.* -= bytes;
    const lines = try a.alloc(Line, count);
    const order = try a.alloc(u32, count);
    var b: Bits = .{ .data = body[9..] };
    var cur = low;
    for (lines[0..n]) |*l| {
        l.* = .{ .preflen = @intCast(try b.read(ps)), .rangelen = @intCast(try b.read(rs)), .low = cur };
        cur += @as(i64, 1) << @intCast(l.rangelen);
    }
    lines[n] = .{ .preflen = @intCast(try b.read(ps)), .rangelen = 32, .low = low - 1, .lower = true };
    lines[n + 1] = .{ .preflen = @intCast(try b.read(ps)), .rangelen = 32, .low = high };
    if (oob) lines[n + 2] = .{ .preflen = @intCast(try b.read(ps)), .oob = true };
    for (lines) |l| if (l.preflen > 32) return error.Malformed;
    return table(lines, order);
}

/// Bits read most significant first; past the end `Malformed`.
pub const Bits = struct {
    data: []const u8,
    pos: u64 = 0,

    pub fn read(b: *Bits, n: u6) Error!u64 {
        if (b.pos + n > @as(u64, b.data.len) * 8) return error.Malformed;
        var v: u64 = 0;
        for (0..n) |_| {
            v = v << 1 | (b.data[@intCast(b.pos / 8)] >> @intCast(7 - b.pos % 8) & 1);
            b.pos += 1;
        }
        return v;
    }

    /// Skips to the next byte.
    pub fn alignByte(b: *Bits) void {
        b.pos = (b.pos + 7) / 8 * 8;
    }

    /// The next `n` bytes from the next byte on, skipped over.
    pub fn bytes(b: *Bits, n: u64) Error![]const u8 {
        b.alignByte();
        const at = b.pos / 8;
        if (n > b.data.len - @min(at, b.data.len)) return error.Malformed;
        b.pos += n * 8;
        return b.data[@intCast(at)..][0..@intCast(n)];
    }
};

const testing = std.testing;

/// Bits from a string of '0' and '1' (others skipped).
fn bitsOf(buf: []u8, s: []const u8) Bits {
    @memset(buf, 0);
    var n: usize = 0;
    for (s) |c| if (c == '0' or c == '1') {
        if (c == '1') buf[n / 8] |= @as(u8, 0x80) >> @intCast(n % 8);
        n += 1;
    };
    return .{ .data = buf[0 .. (n + 7) / 8] };
}

/// `n` zeros, for writing long ranges in tests.
fn zeros(comptime n: usize) *const [n]u8 {
    return comptime &@as([n]u8, @splat('0'));
}

test "standard tables decode the spec's codes: ranges, the lower and upper lines, out of band" {
    var buf: [16]u8 = undefined;
    const Case = struct { usize, []const u8, ?i64 };
    const cases = [_]Case{
        // B.1: 0, 15, 16, 271, 65808 (the upper line, 32 bits after).
        .{ 1, "0 0000", 0 },
        .{ 1, "0 1111", 15 },
        .{ 1, "10 00000000", 16 },
        .{ 1, "10 11111111", 271 },
        .{ 1, "111 " ++ zeros(32), 65808 },
        // B.2: out of band, 75 + 5.
        .{ 2, "111111", null },
        .{ 2, "111110 " ++ zeros(29) ++ "101", 80 },
        // B.3: -256 to -1 in 8 bits, the lower line counting down.
        .{ 3, "11111110 00000000", -256 },
        .{ 3, "11111110 11111111", -1 },
        .{ 3, "11111111 " ++ zeros(31) ++ "1", -258 },
        // B.8's out of band and its 2-bit 0..1 line; B.14's 0 and 2;
        // B.15's upper.
        .{ 8, "01", null },
        .{ 8, "00 1", 1 },
        .{ 14, "0", 0 },
        .{ 14, "111", 2 },
        .{ 15, "1111111 " ++ zeros(30) ++ "11", 28 },
        // B.11's 9 to 12; B.6's -2048.
        .{ 11, "11101 11", 12 },
        .{ 6, "11100 0000000000", -2048 },
    };
    for (cases) |c| {
        var b = bitsOf(&buf, c[1]);
        try testing.expectEqual(c[2], try standard[c[0] - 1].decode(&b));
        // Every bit of the code read, the padding not.
        try testing.expect(b.data.len * 8 - b.pos < 8);
    }
    // No data; data that stops inside a code.
    var none = bitsOf(&buf, "");
    try testing.expectError(error.Malformed, standard[0].decode(&none));
    var short = bitsOf(&buf, "111");
    short.data = short.data[0..0];
    try testing.expectError(error.Malformed, standard[0].decode(&short));
}

/// A table segment's bytes: flags, low, high, then the bits.
fn segmentOf(buf: []u8, flags: u8, low: i32, high: i32, bits: []const u8) []const u8 {
    buf[0] = flags;
    std.mem.writeInt(i32, buf[1..5], low, .big);
    std.mem.writeInt(i32, buf[5..9], high, .big);
    const b = bitsOf(buf[9..], bits);
    return buf[0 .. 9 + b.data.len];
}

test "a custom table: its lines, codes and range lines as B.2 reads them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [64]u8 = undefined;
    var budget: usize = 1 << 20;
    // HTPS 2, HTRS 2, out of band; 10..13 (prefix 1, 2 bits), 14
    // (prefix 3, 0 bits); lower, upper and out of band prefixes of 3.
    // B.3: "0", then "100", "101", "110", "111".
    const seg = segmentOf(&buf, 1 | 1 << 1 | 1 << 4, 10, 15, "01 10  11 00  11  11  11");
    const t = try parse(arena.allocator(), seg, &budget);
    try testing.expectEqual(5, t.lines.len);
    var data: [8]u8 = undefined;
    const Case = struct { []const u8, ?i64 };
    for ([_]Case{
        .{ "0 11", 13 },
        .{ "0 00", 10 },
        .{ "100", 14 },
        .{ "101 " ++ zeros(31) ++ "1", 8 },
        .{ "110 " ++ zeros(30) ++ "10", 17 },
        .{ "111", null },
    }) |c| {
        var b = bitsOf(&data, c[0]);
        try testing.expectEqual(c[1], try t.decode(&b));
    }
}

test "hostile table segments: too many lines, long prefixes and ranges, an empty range" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [4096]u8 = undefined;
    var budget: usize = 1 << 20;
    // HTHIGH at or under HTLOW.
    try testing.expectError(error.Malformed, parse(arena.allocator(), segmentOf(&buf, 0, 5, 5, ""), &budget));
    // HTRS 8, a range length of 33.
    try testing.expectError(error.Malformed, parse(arena.allocator(), segmentOf(&buf, 7 << 4, 0, 10, "1 00100001"), &budget));
    // Ranges of one value from 0: 1025 lines, past `max_lines`; 1024 fit.
    var many: [2 * 1100]u8 = undefined;
    for (0..1100) |i| {
        many[2 * i] = '1';
        many[2 * i + 1] = '0';
    }
    try testing.expectError(error.TooLarge, parse(arena.allocator(), segmentOf(&buf, 0, 0, 1025, &many), &budget));
    _ = try parse(arena.allocator(), segmentOf(&buf, 0, 0, 1024, many[0 .. 2 * 1024 + 4]), &budget);
    // HTPS 8: a prefix of 255 bits.
    try testing.expectError(error.Malformed, parse(arena.allocator(), segmentOf(&buf, 7 << 1, 0, 1, "11111111 0  00000001 00000001"), &budget));
    // Cut short.
    try testing.expectError(error.Malformed, parse(arena.allocator(), segmentOf(&buf, 0, 0, 4, "1 0"), &budget));
    try testing.expectError(error.Malformed, parse(arena.allocator(), buf[0..8], &budget));
    // The budget is held first.
    var small: usize = 10;
    try testing.expectError(error.TooLarge, parse(arena.allocator(), segmentOf(&buf, 0, 0, 1, "1 0 1 1"), &small));
    try testing.expectEqual(10, small);
}
