// SPDX-License-Identifier: MIT

//! Stream filters: what a PDF stream's bytes go through to be read.
//! FlateDecode (with PNG and TIFF predictors), LZWDecode, ASCIIHexDecode,
//! ASCII85Decode and RunLengthDecode are undone here; image codecs
//! (DCTDecode and the rest) are left for the image's decoder.
//!
//! Spec: ISO 32000-1 (PDF 1.7), 7.4 Filters.
//!
//! Untrusted input: output is held to the caller's limit (bombs are
//! `TooLarge`), and malformed data is an error, never a crash.

const std = @import("std");
const inflate = @import("../inflate.zig");
const syntax = @import("syntax.zig");
const testing = std.testing;

/// Why a stream couldn't be decoded.
pub const Error = error{
    /// Bytes the filter can't make sense of.
    Malformed,
    /// A filter not implemented here.
    Unsupported,
    /// More output than the limit.
    TooLarge,
} || std.mem.Allocator.Error;

/// One filter and its parameters (`DecodeParms`).
pub const Filter = struct { name: []const u8, parms: syntax.Dict = .{} };

/// What decoding gave: the bytes, and the image filter left for the
/// image's decoder (DCTDecode, JPXDecode, CCITTFaxDecode, JBIG2Decode),
/// if one ends the chain.
pub const Decoded = struct { data: []const u8, image: ?Filter = null };

/// The filters' names, including their abbreviations (inline images).
pub fn canonical(name: []const u8) []const u8 {
    const short = [_][2][]const u8{
        .{ "Fl", "FlateDecode" },     .{ "LZW", "LZWDecode" },      .{ "AHx", "ASCIIHexDecode" },
        .{ "A85", "ASCII85Decode" },  .{ "RL", "RunLengthDecode" }, .{ "DCT", "DCTDecode" },
        .{ "CCF", "CCITTFaxDecode" },
    };
    for (short) |s| if (std.mem.eql(u8, s[0], name)) return s[1];
    return name;
}

/// Undoes `filters` on `data`, in order. Allocates with `a` (an arena).
pub fn decode(a: std.mem.Allocator, data: []const u8, filters: []const Filter, limit: usize) Error!Decoded {
    var budget: usize = std.math.maxInt(usize);
    return decodeBudgeted(a, data, filters, limit, &budget);
}

/// `decode`, charging `budget` for every buffer a filter makes, kept or
/// not (a chain's middle stages, a stage that stopped at its limit), and
/// holding each stage to what's left of it.
pub fn decodeBudgeted(a: std.mem.Allocator, data: []const u8, filters: []const Filter, limit_in: usize, budget: *usize) Error!Decoded {
    var cur = data;
    if (filters.len == 0 and data.len > limit_in) return error.TooLarge;
    for (filters, 0..) |f, i| {
        const limit = @min(limit_in, budget.*);
        const before = cur;
        errdefer budget.* -|= limit; // stopped at its limit: at most that much made
        const name = canonical(f.name);
        if (std.mem.eql(u8, name, "FlateDecode")) {
            const raw = inflate.zlib(a, cur, limit) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLarge => return error.TooLarge,
                // Some writers leave the zlib header off.
                else => inflate.inflate(a, cur, limit) catch |e2| switch (e2) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooLarge => return error.TooLarge,
                    else => return error.Malformed,
                },
            };
            cur = try predicted(a, raw, f.parms, limit, budget);
        } else if (std.mem.eql(u8, name, "LZWDecode")) {
            const early = if (f.parms.get("EarlyChange")) |e| (e.number() orelse 1) != 0 else true;
            cur = try predicted(a, try lzw(a, cur, early, limit), f.parms, limit, budget);
        } else if (std.mem.eql(u8, name, "ASCIIHexDecode")) {
            cur = try asciiHex(a, cur, limit);
        } else if (std.mem.eql(u8, name, "ASCII85Decode")) {
            cur = try ascii85(a, cur, limit);
        } else if (std.mem.eql(u8, name, "RunLengthDecode")) {
            cur = try runLength(a, cur, limit);
        } else if (i == filters.len - 1 and isImage(name)) {
            return .{ .data = cur, .image = .{ .name = name, .parms = f.parms } };
        } else return error.Unsupported;
        if (cur.ptr != before.ptr and !isPredicted(name)) budget.* -|= cur.len;
        if (cur.len > limit) return error.TooLarge;
    }
    return .{ .data = cur };
}

/// Flate's and LZW's output through their predictor, both copies held
/// and charged (`predicted` charges them itself).
fn isPredicted(name: []const u8) bool {
    return std.mem.eql(u8, name, "FlateDecode") or std.mem.eql(u8, name, "LZWDecode");
}

/// `raw` charged, then predicted; a predictor's new copy charged too.
fn predicted(a: std.mem.Allocator, raw: []const u8, parms: syntax.Dict, limit: usize, budget: *usize) Error![]const u8 {
    if (raw.len > budget.*) return error.TooLarge;
    budget.* -= raw.len;
    const out = try predict(a, raw, parms, @min(budget.*, limit));
    if (out.ptr != raw.ptr) {
        if (out.len > budget.* or out.len > limit) return error.TooLarge;
        budget.* -= out.len;
    }
    return out;
}

fn isImage(name: []const u8) bool {
    for ([_][]const u8{ "DCTDecode", "JPXDecode", "CCITTFaxDecode", "JBIG2Decode" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn int(d: syntax.Dict, key: []const u8, default: i64) i64 {
    const v = d.get(key) orelse return default;
    return switch (v) {
        .integer => |x| x,
        .real => |r| if (std.math.isFinite(r) and @abs(r) < 1e9) @intFromFloat(r) else default,
        else => default,
    };
}

/// Undoes a Flate or LZW predictor (`Predictor` 2: TIFF; 10–15: PNG).
/// A copy past `max` bytes is `TooLarge` before it's made.
fn predict(a: std.mem.Allocator, data: []const u8, parms: syntax.Dict, max: usize) Error![]const u8 {
    const pred = int(parms, "Predictor", 1);
    if (pred < 2) return data;
    const colors = int(parms, "Colors", 1);
    const bpc = int(parms, "BitsPerComponent", 8);
    const columns = int(parms, "Columns", 1);
    if (colors < 1 or colors > 32 or columns < 1 or columns > 1 << 24) return error.Malformed;
    switch (bpc) {
        1, 2, 4, 8, 16 => {},
        else => return error.Malformed,
    }
    const bits: usize = @intCast(colors * bpc);
    const row = (bits * @as(usize, @intCast(columns)) + 7) / 8;
    const bpp = @max(1, (bits + 7) / 8); // bytes per pixel, rounded up
    if (pred == 2) {
        // ponytail: TIFF prediction only for 8-bit components, the
        // common case; other depths are left as they are.
        if (bpc != 8) return data;
        if (data.len > max) return error.TooLarge;
        const out = try a.dupe(u8, data);
        var y: usize = 0;
        while (y + row <= out.len) : (y += row) for (bpp..row) |x| {
            out[y + x] +%= out[y + x - bpp];
        };
        return out;
    }
    // PNG: each row has a filter type byte first.
    const n = data.len / (row + 1);
    if (n * row > max) return error.TooLarge;
    const out = try a.alloc(u8, n * row);
    for (0..n) |r| {
        const src = data[r * (row + 1) ..][0 .. row + 1];
        const dst = out[r * row ..][0..row];
        const up: ?[]const u8 = if (r > 0) out[(r - 1) * row ..][0..row] else null;
        for (0..row) |x| {
            const left: u8 = if (x >= bpp) dst[x - bpp] else 0;
            const above: u8 = if (up) |u| u[x] else 0;
            const corner: u8 = if (up != null and x >= bpp) up.?[x - bpp] else 0;
            const v = src[1 + x];
            dst[x] = switch (src[0]) {
                0 => v,
                1 => v +% left,
                2 => v +% above,
                3 => v +% @as(u8, @intCast((@as(u16, left) + above) / 2)),
                4 => v +% paeth(left, above, corner),
                else => return error.Malformed,
            };
        }
    }
    return out;
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

/// LZW as PDF codes it: most significant bit first, 9 to 12 bits, 256
/// clears, 257 ends; with `early`, codes widen one entry early.
fn lzw(a: std.mem.Allocator, data: []const u8, early: bool, limit: usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Each entry: its prefix entry and last byte; its first byte and length.
    var prefix: [4096]u16 = undefined;
    var last: [4096]u8 = undefined;
    var first: [4096]u8 = undefined;
    var len: [4096]u16 = undefined;
    for (0..256) |i| {
        last[i] = @intCast(i);
        first[i] = @intCast(i);
        len[i] = 1;
    }
    var next: u16 = 258;
    var width: u4 = 9;
    var prev: ?u16 = null;
    var acc: u32 = 0;
    var nbits: u5 = 0;
    var i: usize = 0;
    while (true) {
        while (nbits < width) {
            if (i >= data.len) return out.items; // no EOD: what there is
            acc = acc << 8 | data[i];
            i += 1;
            nbits += 8;
        }
        nbits -= width;
        const code: u16 = @intCast((acc >> nbits) & ((@as(u32, 1) << width) - 1));
        acc &= (@as(u32, 1) << nbits) - 1;
        if (code == 256) {
            next = 258;
            width = 9;
            prev = null;
            continue;
        }
        if (code == 257) break;
        if (code > next or (code == next and prev == null)) return error.Malformed;
        // The entry's bytes, written back to front.
        const entry = if (code == next) prev.? else code;
        const n: usize = len[entry] + @intFromBool(code == next);
        if (out.items.len + n > limit) return error.TooLarge;
        const at = out.items.len;
        try out.resize(a, at + n);
        var e = entry;
        var k = at + len[entry];
        while (k > at) {
            k -= 1;
            out.items[k] = last[e];
            e = prefix[e];
        }
        if (code == next) out.items[at + n - 1] = first[entry];
        if (prev) |p| if (next < 4096) {
            prefix[next] = p;
            last[next] = first[code];
            if (code == next) last[next] = first[p];
            first[next] = first[p];
            len[next] = len[p] + 1;
            next += 1;
        };
        prev = code;
        const grow: u16 = if (early) 1 else 0;
        if (next + grow >= (@as(u16, 1) << width) and width < 12) width += 1;
    }
    return out.items;
}

fn asciiHex(a: std.mem.Allocator, data: []const u8, limit: usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // At most what the limit allows, however long the input's tail.
    try out.ensureTotalCapacity(a, @min(data.len / 2 + 1, limit));
    var half: ?u8 = null;
    for (data) |c| {
        if (c == '>') break;
        if (syntax.Parser.isSpaceByte(c)) continue;
        const v = std.fmt.charToDigit(c, 16) catch return error.Malformed;
        if (half) |h| {
            if (out.items.len >= limit) return error.TooLarge;
            try out.append(a, h << 4 | v);
            half = null;
        } else half = v;
    }
    if (half) |h| {
        if (out.items.len >= limit) return error.TooLarge;
        try out.append(a, h << 4);
    }
    return out.items;
}

fn ascii85(a: std.mem.Allocator, data: []const u8, limit: usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var group: [5]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    if (std.mem.startsWith(u8, data, "<~")) i = 2;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (c == '~') break;
        if (syntax.Parser.isSpaceByte(c)) continue;
        if (c == 'z' and n == 0) {
            if (out.items.len + 4 > limit) return error.TooLarge;
            try out.appendSlice(a, &.{ 0, 0, 0, 0 });
            continue;
        }
        if (c < '!' or c > 'u') return error.Malformed;
        group[n] = c - '!';
        n += 1;
        if (n == 5) {
            if (out.items.len + 4 > limit) return error.TooLarge;
            try out.appendSlice(a, &try word85(group));
            n = 0;
        }
    }
    if (n == 1) return error.Malformed;
    if (n > 1) {
        // A short last group: padded with 'u', its first n - 1 bytes kept.
        for (n..5) |k| group[k] = 'u' - '!';
        const w = try word85(group);
        try out.appendSlice(a, w[0 .. n - 1]);
    }
    return out.items;
}

fn word85(g: [5]u8) Error![4]u8 {
    var v: u64 = 0;
    for (g) |d| v = v * 85 + d;
    if (v > std.math.maxInt(u32)) return error.Malformed;
    var w: [4]u8 = undefined;
    std.mem.writeInt(u32, &w, @intCast(v), .big);
    return w;
}

fn runLength(a: std.mem.Allocator, data: []const u8, limit: usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < data.len) {
        const l = data[i];
        i += 1;
        if (l == 128) break;
        if (l < 128) {
            const n = @as(usize, l) + 1;
            if (i + n > data.len) return error.Malformed;
            if (out.items.len + n > limit) return error.TooLarge;
            try out.appendSlice(a, data[i .. i + n]);
            i += n;
        } else {
            if (i >= data.len) return error.Malformed;
            const n: usize = 257 - @as(usize, l);
            if (out.items.len + n > limit) return error.TooLarge;
            try out.appendNTimes(a, data[i], n);
            i += 1;
        }
    }
    return out.items;
}

test "each filter, and a chain of them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zl = "789c730a51d0773354303452084953d0f048cdc9c9d75408c952700d010054a906b6";
    try testing.expectEqualStrings("BT /F1 12 Tf (Hello) Tj ET", (try decode(a, zl, &.{ .{ .name = "AHx" }, .{ .name = "FlateDecode" } }, 1 << 20)).data);
    try testing.expectEqualStrings("Hello", (try decode(a, "48 65 6C\n6c 6F>", &.{.{ .name = "ASCIIHexDecode" }}, 100)).data);
    try testing.expectEqualStrings("\x70", (try decode(a, "7>", &.{.{ .name = "ASCIIHexDecode" }}, 100)).data);
    // "Man is" in ASCII85 (Wikipedia's example) and z.
    try testing.expectEqualStrings("Man is d\x00\x00\x00\x00", (try decode(a, "<~9jqo^BlbD-z~>", &.{.{ .name = "ASCII85Decode" }}, 100)).data);
    try testing.expectEqualStrings("Man i", (try decode(a, "9jqo^ Bl~>", &.{.{ .name = "ASCII85Decode" }}, 100)).data); // a short last group
    try testing.expectEqualStrings("abccccc", (try decode(a, "\x02abc\xfdc\x80zz", &.{.{ .name = "RunLengthDecode" }}, 100)).data);
    // The PDF spec's LZW example (7.4.4.2): 80 0B 60 50 22 0C 0C 85 01.
    try testing.expectEqualStrings("-----A---B", (try decode(a, "\x80\x0b\x60\x50\x22\x0c\x0c\x85\x01", &.{.{ .name = "LZWDecode" }}, 100)).data);
    // An image filter at the end is left for the image.
    const d = try decode(a, "41>", &.{ .{ .name = "AHx" }, .{ .name = "DCT" } }, 100);
    try testing.expectEqualStrings("A", d.data);
    try testing.expectEqualStrings("DCTDecode", d.image.?.name);
    try testing.expectError(error.Unsupported, decode(a, "x", &.{ .{ .name = "DCTDecode" }, .{ .name = "AHx" } }, 100));
    try testing.expectError(error.Unsupported, decode(a, "x", &.{.{ .name = "Crypt" }}, 100));
}

test "PNG and TIFF predictors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var keys = [_][]const u8{ "Predictor", "Columns" };
    var vals = [_]syntax.Object{ .{ .integer = 12 }, .{ .integer = 3 } };
    var hex: [64]u8 = undefined;
    const z = try std.fmt.hexToBytes(&hex, "789c6360646266026200003c000f");
    const out = try decode(a, z, &.{.{ .name = "FlateDecode", .parms = .{ .keys = &keys, .values = &vals } }}, 100);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 2, 4, 6 }, out.data);
    vals[0] = .{ .integer = 2 };
    try testing.expectEqualSlices(u8, &.{ 1, 3, 6, 4, 4, 4 }, try predict(a, &.{ 1, 2, 3, 4, 0, 0 }, .{ .keys = &keys, .values = &vals }, 100));
}

test "#799 review: a predictor's input counts against the budget too: both copies are held" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var keys = [_][]const u8{ "Predictor", "Columns" };
    var vals = [_]syntax.Object{ .{ .integer = 12 }, .{ .integer = 3 } };
    var hex: [64]u8 = undefined;
    const z = try std.fmt.hexToBytes(&hex, "789c6360646266026200003c000f");
    const fs = [_]Filter{.{ .name = "FlateDecode", .parms = .{ .keys = &keys, .values = &vals } }};
    // 8 bytes inflated, 6 predicted: 14 held.
    var budget: usize = 14;
    _ = try decodeBudgeted(a, z, &fs, 100, &budget);
    try testing.expectEqual(0, budget);
    budget = 13;
    try testing.expectError(error.TooLarge, decodeBudgeted(a, z, &fs, 100, &budget));
    // No predictor: one copy, charged once.
    budget = 8;
    const plain = [_]Filter{.{ .name = "FlateDecode" }};
    _ = try decodeBudgeted(a, z, &plain, 100, &budget);
    try testing.expectEqual(0, budget);
}

test "bombs and garbage: limits held, errors not crashes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.TooLarge, decode(a, "\x81x\x81x\x81x", &.{.{ .name = "RL" }}, 200));
    try testing.expectError(error.TooLarge, decode(a, "zzzz", &.{.{ .name = "A85" }}, 10));
    try testing.expectError(error.Malformed, decode(a, "4G>", &.{.{ .name = "AHx" }}, 10));
    try testing.expectError(error.Malformed, decode(a, "s8W-\"", &.{.{ .name = "A85" }}, 10)); // > 2^32
    var prng: std.Random.DefaultPrng = .init(2391);
    const r = prng.random();
    var buf: [64]u8 = undefined;
    const names = [_][]const u8{ "LZWDecode", "A85", "AHx", "RL", "Fl" };
    for (0..20000) |_| {
        _ = arena.reset(.retain_capacity);
        r.bytes(&buf);
        const n = r.uintLessThan(usize, buf.len);
        _ = decode(a, buf[0..n], &.{.{ .name = names[r.uintLessThan(usize, names.len)] }}, 4096) catch {};
    }
}

test "review of #369: ASCIIHex stops at its limit, and reserves nothing for an unused tail" {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var arena: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const input = try a.alloc(u8, 1 << 20);
    @memset(input, ' ');
    @memcpy(input[0..5], "4142>");
    const before = counting.allocated_bytes;
    try testing.expectEqualStrings("AB", (try decode(a, input, &.{.{ .name = "AHx" }}, 100)).data);
    try testing.expect(counting.allocated_bytes - before < 64 << 10);
    try testing.expectError(error.TooLarge, decode(a, "41424344>", &.{.{ .name = "AHx" }}, 2));
}

test "review of #369: a PNG predictor's byte stride rounds up for pixels under a byte past one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two RGB pixels at 4 bits: 12 bits each, so a stride of 2 bytes.
    var keys = [_][]const u8{ "Predictor", "Colors", "BitsPerComponent", "Columns" };
    var vals = [_]syntax.Object{ .{ .integer = 11 }, .{ .integer = 3 }, .{ .integer = 4 }, .{ .integer = 2 } };
    try testing.expectEqualSlices(u8, &.{ 1, 2, 4 }, try predict(a, &.{ 1, 1, 2, 3 }, .{ .keys = &keys, .values = &vals }, 100));
}

test "#920 review: a predictor's copy that the budget can't hold is refused before it's made" {
    var keys = [_][]const u8{ "Predictor", "Columns" };
    for ([_]i64{ 2, 12 }) |p| {
        var vals = [_]syntax.Object{ .{ .integer = p }, .{ .integer = 3 } };
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
        var budget: usize = 7; // the 6 raw bytes and one more
        try testing.expectError(error.TooLarge, predicted(failing.allocator(), &.{ 1, 2, 3, 4, 0, 0 }, .{ .keys = &keys, .values = &vals }, 100, &budget));
    }
}
