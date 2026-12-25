// SPDX-License-Identifier: MIT

//! CCITT fax images (PDF's CCITTFaxDecode): bilevel scans coded as ITU-T
//! T.4 (Group 3: one-dimensional Modified Huffman lines, or mixed with
//! two-dimensional ones) and T.6 (Group 4: every line two-dimensional).
//!
//! A line is a list of changing elements: the columns where the colour
//! flips, starting from an imaginary white pixel before the first. A
//! one-dimensional line codes the runs between them with the white and
//! black run-length codes; a two-dimensional line codes each change
//! against the line above (the reference line): in pass mode the coder
//! skips a pair of the reference's changes, in vertical mode the change
//! is within 3 columns of the reference's, and horizontal mode codes two
//! runs as a one-dimensional line would. JBIG2's MMR regions are T.6
//! too (`jbig2.zig`).
//!
//! Spec: ITU-T T.4 (07/2003) 4.1, 4.2; ITU-T T.6 (11/88); ISO 32000-1
//! (PDF 1.7) 7.4.6, Table 11.
//!
//! Untrusted input: the output and the line buffers are sized once from
//! the image's size and charged to the caller's budget; a line takes at
//! most a column's worth of changes. Data that stops or turns into
//! nonsense ends the image there: the lines decoded so far are kept and
//! the rest left white, as fax viewers do.
//! ponytail: uncompressed mode (T.4 Annex A's extensions) ends the image
//! where it starts, and `DamagedRowsBeforeError` isn't read (every
//! damaged line ends it); scans that use them are rare.

const std = @import("std");

/// Why an image couldn't be decoded at all.
pub const Error = error{
    /// Parameters that make no image (no columns, or too many).
    Malformed,
    /// More memory than the budget.
    TooLarge,
} || std.mem.Allocator.Error;

/// A CCITTFaxDecode filter's parameters (PDF's `DecodeParms`, Table 11).
pub const Params = struct {
    /// `K`: below 0 every line is two-dimensional (Group 4); 0, every
    /// line is one-dimensional (Group 3, Modified Huffman); above 0,
    /// each line says which it is (Group 3, Modified READ).
    k: i64 = 0,
    /// `Columns`: pixels a coded line has.
    columns: u32 = 1728,
    /// `EncodedByteAlign`: each line begins on a byte (with
    /// `end_of_line`, each EOL ends on one).
    byte_align: bool = false,
    /// `EndOfLine`: an EOL comes before each line.
    end_of_line: bool = false,
    /// `BlackIs1`: black pixels are written as 1 (else as 0).
    black_is_1: bool = false,
};

/// The most columns a line may have.
pub const max_columns = 1 << 20;

/// Decodes `data` into `height` rows of `width` pixels, each row
/// `(width + 7) / 8` bytes, most significant bit first; columns past the
/// coded ones are white, coded ones past `width` dropped. Allocates the
/// result with `a` (caller owns it) and charges what it allocates to
/// `budget` (bytes), `TooLarge` when that's short.
pub fn decode(a: std.mem.Allocator, data: []const u8, p: Params, width: u32, height: u32, budget: *usize) Error![]u8 {
    return (try decodeEnd(a, data, p, width, height, budget)).data;
}

/// What `decodeEnd` gives: the rows and where the coded data ended.
pub const Decoded = struct {
    data: []u8,
    /// The byte after the last line, or after the EOFB (RTC) that
    /// follows it: JBIG2's halftone planes come one after another.
    end: usize,
    /// Every line was read; else the data ran out, ended or broke
    /// first, and the rows after are white.
    complete: bool,
};

/// `decode`, also saying where the data ended.
pub fn decodeEnd(a: std.mem.Allocator, data: []const u8, p: Params, width: u32, height: u32, budget: *usize) Error!Decoded {
    if (p.columns < 1 or p.columns > max_columns or width > max_columns) return error.Malformed;
    const stride = (@as(usize, width) + 7) / 8;
    const out_bytes = std.math.mul(usize, stride, height) catch return error.TooLarge;
    // Two lines of changes: at most a change a column, two sentinels.
    const changes = @as(usize, p.columns) + 2;
    const need = std.math.add(usize, out_bytes, 2 * changes * @sizeOf(u32)) catch return error.TooLarge;
    if (need > budget.*) return error.TooLarge;
    budget.* -= need;
    const white: u8 = if (p.black_is_1) 0 else 0xff;
    const out = try a.alloc(u8, out_bytes);
    errdefer a.free(out);
    @memset(out, white);
    var ref_buf = try a.alloc(u32, changes);
    defer a.free(ref_buf);
    var cur_buf = try a.alloc(u32, changes);
    defer a.free(cur_buf);

    var r: Bits = .{ .data = data };
    var ref_len: usize = 0; // the line above every first line: white
    var rows: usize = 0;
    // Where the last line read ended: past the data, its code was made
    // up of the zeros `Bits` reads there.
    var line_end: u64 = 0;
    while (rows < height) : (rows += 1) {
        const row = rows;
        // Fill and end-of-line codes before the line; two in a row end
        // the data (Group 4's EOFB, Group 3's RTC). Byte-aligned lines
        // without EOLs are read from their byte, so a line's padding
        // never joins the next code's leading zeros into an EOL; with
        // EOLs the padding is the EOL's fill, before it.
        var eols: usize = 0;
        if (p.byte_align and !p.end_of_line) r.alignByte();
        while (!r.atEnd()) {
            const c = r.peek(12);
            if (c == 0) {
                r.eat(1);
            } else if (c == 1) {
                r.eat(12);
                eols += 1;
            } else break;
        }
        if (eols >= 2 or r.atEnd()) break;
        if (p.byte_align) r.alignByte();
        const two_d = if (p.k > 0) r.take(1) == 0 else p.k < 0;
        const n = (if (two_d)
            line2d(&r, ref_buf[0..ref_len], cur_buf, p.columns)
        else
            line1d(&r, cur_buf, p.columns)) catch break;
        paint(out[row * stride ..][0..stride], cur_buf[0..n], @min(width, p.columns), !p.black_is_1);
        std.mem.swap([]u32, &ref_buf, &cur_buf);
        ref_len = n;
        line_end = r.pos;
    }
    // Every line there: an EOFB after them is part of the data (T.88
    // 6.2.6: MMR data may end with one).
    if (rows == height and p.k < 0 and r.peek(24) == 0x001001) r.pos += 24;
    return .{ .data = out, .end = @intCast(@min((r.pos + 7) / 8, data.len)), .complete = rows == height and line_end <= @as(u64, data.len) * 8 };
}

/// Bits read most significant first; past the end, zeros.
const Bits = struct {
    data: []const u8,
    pos: u64 = 0,

    fn atEnd(b: *const Bits) bool {
        return b.pos >= @as(u64, b.data.len) * 8;
    }

    fn peek(b: *const Bits, n: u5) u32 {
        var v: u32 = 0;
        var at = b.pos;
        for (0..n) |_| {
            const i = at / 8;
            const bit: u32 = if (i < b.data.len) b.data[@intCast(i)] >> @intCast(7 - at % 8) & 1 else 0;
            v = v << 1 | bit;
            at += 1;
        }
        return v;
    }

    fn eat(b: *Bits, n: u5) void {
        b.pos += n;
    }

    fn take(b: *Bits, n: u5) u32 {
        const v = b.peek(n);
        b.eat(n);
        return v;
    }

    fn alignByte(b: *Bits) void {
        b.pos = (b.pos + 7) / 8 * 8;
    }

    /// Past the data by more than any code: what's read is padding.
    fn exhausted(b: *const Bits) bool {
        return b.pos > @as(u64, b.data.len) * 8 + 13;
    }
};

const LineError = error{Malformed};

/// A one-dimensional line into `cur` (its changes, the last at
/// `columns`); returns how many.
fn line1d(r: *Bits, cur: []u32, columns: u32) LineError!usize {
    var n: usize = 0;
    var pos: u32 = 0;
    var color: u1 = 0;
    while (pos < columns) {
        pos = @min(columns, pos +| try run(r, color));
        if (n == cur.len) return error.Malformed;
        cur[n] = pos;
        n += 1;
        color ^= 1;
    }
    return n;
}

/// A two-dimensional line against `ref` (the line above's changes).
fn line2d(r: *Bits, ref: []const u32, cur: []u32, columns: u32) LineError!usize {
    var n: usize = 0;
    var a0: i64 = -1; // before the line: the imaginary white pixel
    var color: u1 = 0;
    var ib: usize = 0;
    while (a0 < columns) {
        if (r.exhausted()) return error.Malformed;
        // b1: the first change on the line above past a0 to the colour
        // opposite a0's (even changes are to black), b2 the next. A
        // vertical mode moves a0 back past at most one of them.
        ib -|= 1;
        while (ib < ref.len and (ref[ib] <= a0 or ib % 2 != color)) ib += 1;
        const b1: i64 = if (ib < ref.len) ref[ib] else columns;
        const b2: i64 = if (ib + 1 < ref.len) ref[ib + 1] else columns;
        const m = modes[r.peek(7)];
        if (m.len == 0) return error.Malformed;
        r.eat(m.len);
        switch (m.mode) {
            .pass => a0 = b2,
            .horizontal => {
                const start: u32 = @intCast(@max(a0, 0));
                const a1 = @min(columns, start +| try run(r, color));
                const a2 = @min(columns, a1 +| try run(r, color ^ 1));
                if (n + 2 > cur.len) return error.Malformed;
                cur[n] = a1;
                cur[n + 1] = a2;
                n += 2;
                a0 = a2;
            },
            .vertical => {
                const a1 = b1 + m.delta;
                if (a1 < @max(a0, 0) or a1 > columns or n == cur.len) return error.Malformed;
                cur[n] = @intCast(a1);
                n += 1;
                a0 = a1;
                color ^= 1;
            },
        }
    }
    return n;
}

/// A run of `color` (0 white, 1 black): make-up codes, then a
/// terminating one.
fn run(r: *Bits, color: u1) LineError!u32 {
    const table = if (color == 0) &white_table else &black_table;
    var total: u32 = 0;
    while (true) {
        const e = table[r.peek(13)];
        if (e.len == 0) return error.Malformed;
        r.eat(e.len);
        total +|= e.run;
        if (e.run < 64) return total;
        if (r.exhausted()) return error.Malformed;
    }
}

/// Paints a line's black runs (between each change to black and the
/// next) into `row`, whose bits start white.
fn paint(row: []u8, cur: []const u32, width: u32, black_is_0: bool) void {
    var i: usize = 0;
    while (i < cur.len) : (i += 2) {
        const from = @min(cur[i], width);
        const to = if (i + 1 < cur.len) @min(cur[i + 1], width) else width;
        for (from..to) |x| {
            const bit = @as(u8, 0x80) >> @intCast(x % 8);
            if (black_is_0) row[x / 8] &= ~bit else row[x / 8] |= bit;
        }
    }
}

/// One code: its bits as text, and the run it stands for.
pub const Code = struct { []const u8, u16 };

/// T.4 Table 2 and 3: white runs, terminating then make-up codes.
pub const white_codes = [_]Code{
    .{ "00110101", 0 },     .{ "000111", 1 },       .{ "0111", 2 },         .{ "1000", 3 },
    .{ "1011", 4 },         .{ "1100", 5 },         .{ "1110", 6 },         .{ "1111", 7 },
    .{ "10011", 8 },        .{ "10100", 9 },        .{ "00111", 10 },       .{ "01000", 11 },
    .{ "001000", 12 },      .{ "000011", 13 },      .{ "110100", 14 },      .{ "110101", 15 },
    .{ "101010", 16 },      .{ "101011", 17 },      .{ "0100111", 18 },     .{ "0001100", 19 },
    .{ "0001000", 20 },     .{ "0010111", 21 },     .{ "0000011", 22 },     .{ "0000100", 23 },
    .{ "0101000", 24 },     .{ "0101011", 25 },     .{ "0010011", 26 },     .{ "0100100", 27 },
    .{ "0011000", 28 },     .{ "00000010", 29 },    .{ "00000011", 30 },    .{ "00011010", 31 },
    .{ "00011011", 32 },    .{ "00010010", 33 },    .{ "00010011", 34 },    .{ "00010100", 35 },
    .{ "00010101", 36 },    .{ "00010110", 37 },    .{ "00010111", 38 },    .{ "00101000", 39 },
    .{ "00101001", 40 },    .{ "00101010", 41 },    .{ "00101011", 42 },    .{ "00101100", 43 },
    .{ "00101101", 44 },    .{ "00000100", 45 },    .{ "00000101", 46 },    .{ "00001010", 47 },
    .{ "00001011", 48 },    .{ "01010010", 49 },    .{ "01010011", 50 },    .{ "01010100", 51 },
    .{ "01010101", 52 },    .{ "00100100", 53 },    .{ "00100101", 54 },    .{ "01011000", 55 },
    .{ "01011001", 56 },    .{ "01011010", 57 },    .{ "01011011", 58 },    .{ "01001010", 59 },
    .{ "01001011", 60 },    .{ "00110010", 61 },    .{ "00110011", 62 },    .{ "00110100", 63 },
    .{ "11011", 64 },       .{ "10010", 128 },      .{ "010111", 192 },     .{ "0110111", 256 },
    .{ "00110110", 320 },   .{ "00110111", 384 },   .{ "01100100", 448 },   .{ "01100101", 512 },
    .{ "01101000", 576 },   .{ "01100111", 640 },   .{ "011001100", 704 },  .{ "011001101", 768 },
    .{ "011010010", 832 },  .{ "011010011", 896 },  .{ "011010100", 960 },  .{ "011010101", 1024 },
    .{ "011010110", 1088 }, .{ "011010111", 1152 }, .{ "011011000", 1216 }, .{ "011011001", 1280 },
    .{ "011011010", 1344 }, .{ "011011011", 1408 }, .{ "010011000", 1472 }, .{ "010011001", 1536 },
    .{ "010011010", 1600 }, .{ "011000", 1664 },    .{ "010011011", 1728 },
} ++ extended_codes;

/// T.4 Table 2 and 3: black runs, terminating then make-up codes.
pub const black_codes = [_]Code{
    .{ "0000110111", 0 },       .{ "010", 1 },              .{ "11", 2 },               .{ "10", 3 },
    .{ "011", 4 },              .{ "0011", 5 },             .{ "0010", 6 },             .{ "00011", 7 },
    .{ "000101", 8 },           .{ "000100", 9 },           .{ "0000100", 10 },         .{ "0000101", 11 },
    .{ "0000111", 12 },         .{ "00000100", 13 },        .{ "00000111", 14 },        .{ "000011000", 15 },
    .{ "0000010111", 16 },      .{ "0000011000", 17 },      .{ "0000001000", 18 },      .{ "00001100111", 19 },
    .{ "00001101000", 20 },     .{ "00001101100", 21 },     .{ "00000110111", 22 },     .{ "00000101000", 23 },
    .{ "00000010111", 24 },     .{ "00000011000", 25 },     .{ "000011001010", 26 },    .{ "000011001011", 27 },
    .{ "000011001100", 28 },    .{ "000011001101", 29 },    .{ "000001101000", 30 },    .{ "000001101001", 31 },
    .{ "000001101010", 32 },    .{ "000001101011", 33 },    .{ "000011010010", 34 },    .{ "000011010011", 35 },
    .{ "000011010100", 36 },    .{ "000011010101", 37 },    .{ "000011010110", 38 },    .{ "000011010111", 39 },
    .{ "000001101100", 40 },    .{ "000001101101", 41 },    .{ "000011011010", 42 },    .{ "000011011011", 43 },
    .{ "000001010100", 44 },    .{ "000001010101", 45 },    .{ "000001010110", 46 },    .{ "000001010111", 47 },
    .{ "000001100100", 48 },    .{ "000001100101", 49 },    .{ "000001010010", 50 },    .{ "000001010011", 51 },
    .{ "000000100100", 52 },    .{ "000000110111", 53 },    .{ "000000111000", 54 },    .{ "000000100111", 55 },
    .{ "000000101000", 56 },    .{ "000001011000", 57 },    .{ "000001011001", 58 },    .{ "000000101011", 59 },
    .{ "000000101100", 60 },    .{ "000001011010", 61 },    .{ "000001100110", 62 },    .{ "000001100111", 63 },
    .{ "0000001111", 64 },      .{ "000011001000", 128 },   .{ "000011001001", 192 },   .{ "000001011011", 256 },
    .{ "000000110011", 320 },   .{ "000000110100", 384 },   .{ "000000110101", 448 },   .{ "0000001101100", 512 },
    .{ "0000001101101", 576 },  .{ "0000001001010", 640 },  .{ "0000001001011", 704 },  .{ "0000001001100", 768 },
    .{ "0000001001101", 832 },  .{ "0000001110010", 896 },  .{ "0000001110011", 960 },  .{ "0000001110100", 1024 },
    .{ "0000001110101", 1088 }, .{ "0000001110110", 1152 }, .{ "0000001110111", 1216 }, .{ "0000001010010", 1280 },
    .{ "0000001010011", 1344 }, .{ "0000001010100", 1408 }, .{ "0000001010101", 1472 }, .{ "0000001011010", 1536 },
    .{ "0000001011011", 1600 }, .{ "0000001100100", 1664 }, .{ "0000001100101", 1728 },
} ++ extended_codes;

/// T.4 Table 3's extended make-up codes, shared by both colours.
const extended_codes = [_]Code{
    .{ "00000001000", 1792 },  .{ "00000001100", 1856 },  .{ "00000001101", 1920 },  .{ "000000010010", 1984 },
    .{ "000000010011", 2048 }, .{ "000000010100", 2112 }, .{ "000000010101", 2176 }, .{ "000000010110", 2240 },
    .{ "000000010111", 2304 }, .{ "000000011100", 2368 }, .{ "000000011101", 2432 }, .{ "000000011110", 2496 },
    .{ "000000011111", 2560 },
};

/// A two-dimensional line's modes (T.4 Table 4).
pub const Mode = enum { pass, horizontal, vertical };

/// The mode codes: pass, horizontal, and vertical by a1 − b1.
pub const mode_codes = [_]struct { []const u8, Mode, i8 }{
    .{ "0001", .pass, 0 },     .{ "001", .horizontal, 0 },   .{ "1", .vertical, 0 },
    .{ "011", .vertical, 1 },  .{ "000011", .vertical, 2 },  .{ "0000011", .vertical, 3 },
    .{ "010", .vertical, -1 }, .{ "000010", .vertical, -2 }, .{ "0000010", .vertical, -3 },
};

const RunEntry = struct { len: u5 = 0, run: u16 = 0 };

/// Every 13-bit look-ahead's code: its length (0: none) and run.
fn runTable(comptime codes: []const Code) [1 << 13]RunEntry {
    @setEvalBranchQuota(200_000);
    var t: [1 << 13]RunEntry = @splat(.{});
    for (codes) |c| {
        const bits = std.fmt.parseInt(u16, c[0], 2) catch unreachable;
        const shift = 13 - c[0].len;
        for (0..1 << shift) |low| {
            const i = (@as(usize, bits) << shift) | low;
            if (t[i].len != 0) @compileError("CCITT codes overlap: " ++ c[0]);
            t[i] = .{ .len = c[0].len, .run = c[1] };
        }
    }
    return t;
}

const white_table = runTable(&white_codes);
const black_table = runTable(&black_codes);

const ModeEntry = struct { len: u5 = 0, mode: Mode = .pass, delta: i8 = 0 };

const modes = blk: {
    var t: [1 << 7]ModeEntry = @splat(.{});
    for (mode_codes) |c| {
        const bits = std.fmt.parseInt(u8, c[0], 2) catch unreachable;
        const shift = 7 - c[0].len;
        for (0..1 << shift) |low| t[(@as(usize, bits) << shift) | low] = .{ .len = c[0].len, .mode = c[1], .delta = c[2] };
    }
    break :blk t;
};

const testing = std.testing;
const test_ccitt = @import("test_ccitt.zig");

/// `rows` packed as `decode` writes them (black 0 unless `black_is_1`).
fn packRows(gpa: std.mem.Allocator, rows: []const []const u8, width: usize, black_is_1: bool) ![]u8 {
    const stride = (width + 7) / 8;
    const out = try gpa.alloc(u8, stride * rows.len);
    @memset(out, if (black_is_1) 0 else 0xff);
    for (rows, 0..) |row, y| for (0..width) |x| {
        if (x >= row.len or row[x] != '#') continue;
        const bit = @as(u8, 0x80) >> @intCast(x % 8);
        if (black_is_1) out[y * stride + x / 8] |= bit else out[y * stride + x / 8] &= ~bit;
    };
    return out;
}

fn decodeAll(data: []const u8, p: Params, width: u32, height: u32) ![]u8 {
    var budget: usize = 1 << 30;
    return decode(testing.allocator, data, p, width, height, &budget);
}

/// Random rows with runs of every length class, wide enough for the
/// extended make-up codes.
fn randomRows(gpa: std.mem.Allocator, r: std.Random, width: usize, height: usize) ![][]u8 {
    const rows = try gpa.alloc([]u8, height);
    for (rows, 0..) |*row, y| {
        row.* = try gpa.alloc(u8, width);
        var x: usize = 0;
        var black = false;
        while (x < width) : (black = !black) {
            const lens = [_]usize{ 1, 2, 3, 4, 7, 63, 64, 65, 200, 1800, 2600 };
            // Some rows copy the one above, a pixel or two off: vertical
            // and pass modes.
            const n = if (y % 3 == 0) lens[r.uintLessThan(usize, lens.len)] else r.uintLessThan(usize, 30) + 1;
            const end = @min(width, x + n);
            @memset(row.*[x..end], if (black) '#' else '.');
            x = end;
        }
        if (y % 3 == 2) {
            @memcpy(row.*, rows[y - 1]);
            const at = r.uintLessThan(usize, width);
            row.*[at] = if (row.*[at] == '#') '.' else '#';
        }
    }
    return rows;
}

test "every layout round-trips: Group 4, Group 3 one- and two-dimensional, EOLs, byte alignment, end markers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(799);
    const r = prng.random();
    const layouts = [_]test_ccitt.Options{
        .{ .k = -1 },                                  .{ .k = -1, .end = false },
        .{ .k = -1, .byte_align = true },              .{ .k = 0 },
        .{ .k = 0, .eol = true },                      .{ .k = 0, .eol = true, .byte_align = true },
        .{ .k = 0, .byte_align = true, .end = false }, .{ .k = 2, .eol = true },
        .{ .k = 4, .eol = true, .byte_align = true },  .{ .k = 3, .end = false },
    };
    for ([_]usize{ 1, 9, 64, 3000 }) |width| {
        const rows = try randomRows(a, r, width, 12);
        const want = try packRows(a, rows, width, false);
        for (layouts) |l| {
            const data = try test_ccitt.encode(a, rows, l);
            const got = try decodeAll(data, .{ .k = l.k, .columns = @intCast(width), .byte_align = l.byte_align, .end_of_line = l.eol }, @intCast(width), 12);
            defer testing.allocator.free(got);
            try testing.expectEqualSlices(u8, want, got);
        }
    }
}

test "#997 review: the test encoder codes no rows as Group 4's EOFB alone" {
    const data = try test_ccitt.encode(std.testing.allocator, &.{}, .{ .k = -1 });
    defer std.testing.allocator.free(data);
    // Two EOLs, 24 bits: 000000000001 000000000001.
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x10, 0x01 }, data);
}

test "byte-aligned lines: a line's padding and the next code's leading zeros aren't an EOL" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Group 4: V0 then 7 padding zeros, then VL3 (0000010).
    const g4_rows: []const []const u8 = &.{ "........", ".....###", ".....###" };
    // One-dimensional: 1799 white and a black (6 padding zeros), then
    // white 1792's makeup code (00000001000).
    const last = try a.alloc(u8, 1800);
    @memset(last, '.');
    last[1799] = '#';
    const white = try a.alloc(u8, 1800);
    @memset(white, '.');
    const g3_rows: []const []const u8 = &.{ last, white, last };
    for ([_]struct { []const []const u8, i64 }{ .{ g4_rows, -1 }, .{ g3_rows, 0 } }) |case| {
        const rows, const k = case;
        const width: u32 = @intCast(rows[0].len);
        const data = try test_ccitt.encode(a, rows, .{ .k = k, .byte_align = true, .end = false });
        const got = try decodeAll(data, .{ .k = k, .columns = width, .byte_align = true }, width, @intCast(rows.len));
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(u8, try packRows(a, rows, width, false), got);
    }
}

test "libtiff's Group 4 and Group 3 strips decode to the image they code" {
    const bits = @embedFile("../testdata/ccitt/rows.bits");
    const want = try testing.allocator.dupe(u8, bits);
    defer testing.allocator.free(want);
    for (want) |*b| b.* = ~b.*; // coded black is 0 in PDF's sense
    const g4 = try decodeAll(@embedFile("../testdata/ccitt/group4.bin"), .{ .k = -1, .columns = 3000 }, 3000, 6);
    defer testing.allocator.free(g4);
    try testing.expectEqualSlices(u8, want, g4);
    const g3 = try decodeAll(@embedFile("../testdata/ccitt/group3.bin"), .{ .k = 0, .columns = 3000 }, 3000, 6);
    defer testing.allocator.free(g3);
    try testing.expectEqualSlices(u8, want, g3);
}

test "the data's end (EOFB, RTC) ends the image: bytes after it aren't lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_][]const u8{ "#..#....", ".##....." };
    for ([_]i64{ -1, 0 }) |k| {
        const data = try test_ccitt.encode(a, &rows, .{ .k = k });
        // After the end: what would code two more black lines.
        const more = try test_ccitt.encode(a, &.{ "########", "########" }, .{ .k = k, .end = false });
        const got = try decodeAll(try std.mem.concat(a, u8, &.{ data, more }), .{ .k = k, .columns = 8 }, 8, 4);
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(u8, &.{ 0x6f, 0x9f, 0xff, 0xff }, got);
    }
}

test "#911: decodeEnd says where the data ended: after the EOFB, or after the last line without one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = [_][]const u8{ "#..#....##", ".##......#", "##########" };
    const second = [_][]const u8{ "....#.....", "#.#.#.#.#." };
    for ([_]bool{ true, false }) |end| {
        const one = try test_ccitt.encode(a, &first, .{ .k = -1, .end = end });
        const two = try test_ccitt.encode(a, &second, .{ .k = -1 });
        const both = try std.mem.concat(a, u8, &.{ one, two });
        var budget: usize = 1 << 20;
        const got = try decodeEnd(a, both, .{ .k = -1, .columns = 10 }, 10, 3, &budget);
        try testing.expectEqual(one.len, got.end);
        try testing.expectEqualSlices(u8, try packRows(a, &first, 10, false), got.data);
        const next = try decodeEnd(a, both[got.end..], .{ .k = -1, .columns = 10 }, 10, 2, &budget);
        try testing.expectEqualSlices(u8, try packRows(a, &second, 10, false), next.data);
        try testing.expectEqual(two.len, next.end);
    }
    // An EOFB before the last line: it ends there.
    const short = try test_ccitt.encode(a, first[0..1], .{ .k = -1 });
    var budget: usize = 1 << 20;
    const cut = try decodeEnd(a, short, .{ .k = -1, .columns = 10 }, 10, 3, &budget);
    try testing.expectEqual(short.len, cut.end);
    // #996 review: and says it, so JBIG2's dictionaries can refuse it.
    try testing.expect(!cut.complete);
    try testing.expect((try decodeEnd(a, short, .{ .k = -1, .columns = 10 }, 10, 1, &budget)).complete);
    // A last line whose code runs past the data (the zeros after it made
    // up) isn't complete; with that code all there it is.
    const past = try decodeEnd(a, "\x2f", .{ .k = -1, .columns = 5 }, 5, 1, &budget);
    try testing.expect(!past.complete);
    const there = try decodeEnd(a, "\x2f\x00", .{ .k = -1, .columns = 5 }, 5, 1, &budget);
    try testing.expect(there.complete);
}

test "BlackIs1, and an image narrower or wider than its coded lines" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = [_][]const u8{ "##..##..##..", "...######..." };
    const data = try test_ccitt.encode(a, &rows, .{});
    const inv = try decodeAll(data, .{ .k = -1, .columns = 12, .black_is_1 = true }, 12, 2);
    defer testing.allocator.free(inv);
    try testing.expectEqualSlices(u8, try packRows(a, &rows, 12, true), inv);
    const narrow = try decodeAll(data, .{ .k = -1, .columns = 12 }, 5, 2);
    defer testing.allocator.free(narrow);
    try testing.expectEqualSlices(u8, &.{ 0b00110111, 0b11100111 }, narrow);
    const wide = try decodeAll(data, .{ .k = -1, .columns = 12 }, 20, 3);
    defer testing.allocator.free(wide);
    try testing.expectEqualSlices(u8, &.{ 0x33, 0x3f, 0xff, 0xe0, 0x7f, 0xff, 0xff, 0xff, 0xff }, wide);
}

test "data cut short or flipped keeps the lines before it, the rest white, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(7990);
    const r = prng.random();
    const rows = try randomRows(a, r, 300, 9);
    const want = try packRows(a, rows, 300, false);
    const stride = 38;
    for ([_]i64{ -1, 0, 2 }) |k| {
        const data = try test_ccitt.encode(a, rows, .{ .k = k, .eol = k >= 0 });
        const p: Params = .{ .k = k, .columns = 300 };
        for (0..data.len) |n| {
            const got = try decodeAll(data[0..n], p, 300, 9);
            defer testing.allocator.free(got);
            // Whole lines match, then white: a line is never half drawn
            // from the wrong data.
            var y: usize = 0;
            while (y < 9 and std.mem.eql(u8, got[y * stride ..][0..stride], want[y * stride ..][0..stride])) y += 1;
            for (got[y * stride ..]) |b| try testing.expectEqual(0xff, b);
        }
        const flipped = try a.dupe(u8, data);
        for (0..flipped.len * 8) |bit| {
            flipped[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
            testing.allocator.free(try decodeAll(flipped, p, 300, 9));
            flipped[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        }
    }
    var noise: [256]u8 = undefined;
    for (0..2000) |_| {
        r.bytes(&noise);
        const k: i64 = @as(i64, r.uintLessThan(u8, 4)) - 1;
        testing.allocator.free(try decodeAll(noise[0..r.uintLessThan(usize, noise.len)], .{ .k = k, .columns = r.uintLessThan(u32, 100) + 1, .byte_align = r.boolean() }, 64, 16));
    }
}

test "the budget is held before anything is allocated; no columns is no image; out of memory leaks nothing" {
    var budget: usize = 100;
    try testing.expectError(error.TooLarge, decode(testing.allocator, "", .{ .columns = 8 }, 8, 100, &budget));
    try testing.expectEqual(100, budget);
    try testing.expectError(error.Malformed, decode(testing.allocator, "", .{ .columns = 0 }, 8, 1, &budget));
    budget = 1 << 20;
    const got = try decode(testing.allocator, "", .{ .columns = 8 }, 8, 2, &budget);
    defer testing.allocator.free(got);
    try testing.expectEqual((1 << 20) - 2 - 2 * 10 * 4, budget);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var b: usize = 1 << 20;
            gpa.free(try decode(gpa, @embedFile("../testdata/ccitt/group4.bin"), .{ .k = -1, .columns = 3000 }, 3000, 6, &b));
        }
    }.run, .{});
}
