// SPDX-License-Identifier: MIT

//! ZIP archives (#979), as packages (OPC: XPS) keep their parts: the
//! central directory read, entries stored or Deflate-compressed.
//!
//! Spec: PKWARE's APPNOTE.TXT 6.3.10 (§ 4.3: the end of central directory
//! record, § 4.3.12 the central directory, § 4.3.14 ZIP64's end records,
//! § 4.5.3 its extra field); ECMA-376 Part 2 (OPC) § 10.2.4 for parts
//! interleaved as pieces.
//!
//! `Archive.open` finds the end record (within the last 64 KiB and its
//! header: the last one whose comment ends the file), its ZIP64 record
//! when a field says so, and reads every entry of the central directory
//! (at most `Options.max_entries`), each checked against the bytes.
//! `read` gives an entry's data: its local header checked, stored or
//! inflated (`media.inflate`) to exactly the size the directory says,
//! never past the caller's limit, its CRC-32 compared; a size more than
//! Deflate's 1032:1 could make from the bytes there refused before any is
//! inflated. `part` reads an OPC part: the entry of that name (case
//! aside, a leading `/` dropped, by a binary search of the names `open`
//! sorted), else
//! its pieces `[0].piece` to `[n].last.piece` joined, their compressed
//! bytes together no more than the file.
// ponytail: encrypted entries, methods other than 0 and 8, archives over
// several disks are `Unsupported`; names past 1 KiB aren't found.

const std = @import("std");
const inflate = @import("inflate.zig");

pub const Error = error{
    /// Not a ZIP, or a broken one.
    Malformed,
    /// Encrypted, or compressed in a way not read here.
    Unsupported,
    /// Past `Options.max_entries` or the caller's limit.
    TooLarge,
} || std.mem.Allocator.Error;

pub const Options = struct {
    /// The most entries the central directory may list.
    max_entries: u32 = 1 << 16,
};

/// Whether `bytes` start as a ZIP: a local file header.
pub fn isZip(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "PK\x03\x04");
}

/// An entry of the central directory.
pub const Entry = struct {
    name: []const u8,
    method: u16,
    flags: u16,
    crc: u32,
    compressed: u64,
    size: u64,
    /// Its local header's offset.
    offset: u64,
};

pub const Archive = struct {
    bytes: []const u8,
    entries: []Entry,
    /// Entry indexes sorted by name, lowercased, a leading `/` dropped
    /// (ties in the directory's order): a binary search a lookup, however
    /// many entries and whatever their names.
    sorted: []u32 = &.{},
    /// Each entry's name, lowercased, a leading `/` dropped.
    keys: [][]const u8 = &.{},
    /// The lowercased names `keys` borrow.
    lowered: []u8 = &.{},

    /// Reads the central directory of `bytes` (borrowed, as the entries'
    /// names are). Freed by `deinit`.
    pub fn open(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Archive {
        const end = endRecord(bytes) orelse return error.Malformed;
        var count: u64 = le(u16, bytes, end + 10);
        var dir_size: u64 = le(u32, bytes, end + 12);
        var dir_at: u64 = le(u32, bytes, end + 16);
        var dir_end = end; // the directory comes before what follows it
        if (le(u16, bytes, end + 4) != 0 or le(u16, bytes, end + 6) != 0) return error.Unsupported;
        if (count == 0xffff or dir_size == 0xffffffff or dir_at == 0xffffffff) {
            // ZIP64: its locator just before the end record, naming its
            // end record (§ 4.3.14, § 4.3.15).
            if (end < 20 or le(u32, bytes, end - 20) != 0x07064b50) return error.Malformed;
            const at = le(u64, bytes, end - 12);
            if (at > end - 20 or end - 20 - at < 56 or le(u32, bytes, @intCast(at)) != 0x06064b50) return error.Malformed;
            const z: usize = @intCast(at);
            count = le(u64, bytes, z + 32);
            dir_size = le(u64, bytes, z + 40);
            dir_at = le(u64, bytes, z + 48);
            dir_end = z;
        }
        if (count > opts.max_entries) return error.TooLarge;
        if (dir_at > dir_end or dir_size > dir_end - dir_at) return error.Malformed;
        // Each entry at least its 46-byte header: the count can't claim more.
        if (count > dir_size / 46) return error.Malformed;
        const entries = try gpa.alloc(Entry, @intCast(count));
        errdefer gpa.free(entries);
        const dir = bytes[@intCast(dir_at)..@intCast(dir_at + dir_size)];
        var at: usize = 0;
        for (entries) |*e| {
            if (dir.len - at < 46 or le(u32, dir, at) != 0x02014b50) return error.Malformed;
            const name_len = le(u16, dir, at + 28);
            const extra_len = le(u16, dir, at + 30);
            const comment_len = le(u16, dir, at + 32);
            const rest = dir.len - at - 46;
            if (@as(usize, name_len) + extra_len + comment_len > rest) return error.Malformed;
            e.* = .{
                .name = dir[at + 46 ..][0..name_len],
                .flags = le(u16, dir, at + 8),
                .method = le(u16, dir, at + 10),
                .crc = le(u32, dir, at + 16),
                .compressed = le(u32, dir, at + 20),
                .size = le(u32, dir, at + 24),
                .offset = le(u32, dir, at + 42),
            };
            try zip64Extra(e, dir[at + 46 + name_len ..][0..extra_len]);
            at += 46 + @as(usize, name_len) + extra_len + comment_len;
        }
        // The names fit the directory: lowering them all copies at most it.
        var total: usize = 0;
        for (entries) |e| total += e.name.len;
        const lowered = try gpa.alloc(u8, total);
        errdefer gpa.free(lowered);
        const keys = try gpa.alloc([]const u8, entries.len);
        errdefer gpa.free(keys);
        const sorted = try gpa.alloc(u32, entries.len);
        errdefer gpa.free(sorted);
        var k: usize = 0;
        for (entries, keys, sorted, 0..) |e, *key, *si, i| {
            key.* = std.mem.trimStart(u8, std.ascii.lowerString(lowered[k..][0..e.name.len], e.name), "/");
            k += e.name.len;
            si.* = @intCast(i);
        }
        std.sort.pdq(u32, sorted, keys, struct {
            fn lt(ks: [][]const u8, x: u32, y: u32) bool {
                return switch (std.mem.order(u8, ks[x], ks[y])) {
                    .lt => true,
                    .gt => false,
                    .eq => x < y,
                };
            }
        }.lt);
        return .{ .bytes = bytes, .entries = entries, .sorted = sorted, .keys = keys, .lowered = lowered };
    }

    pub fn deinit(a: *Archive, gpa: std.mem.Allocator) void {
        gpa.free(a.sorted);
        gpa.free(a.keys);
        gpa.free(a.lowered);
        gpa.free(a.entries);
    }

    /// The entry named `name`, ASCII case aside, a leading `/` dropped.
    pub fn find(a: *const Archive, name: []const u8) ?*const Entry {
        const want = std.mem.trimStart(u8, name, "/");
        var buf: [1024]u8 = undefined;
        if (want.len > buf.len) return null;
        const key = std.ascii.lowerString(buf[0..want.len], want);
        // The first of the sorted entries not before the key.
        var lo: usize = 0;
        var hi: usize = a.sorted.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (std.mem.order(u8, a.keys[a.sorted[mid]], key) == .lt) lo = mid + 1 else hi = mid;
        }
        if (lo == a.sorted.len or !std.mem.eql(u8, a.keys[a.sorted[lo]], key)) return null;
        return &a.entries[a.sorted[lo]];
    }

    /// The entry's data, at most `limit` bytes (`TooLarge` past it).
    pub fn read(a: *const Archive, gpa: std.mem.Allocator, e: *const Entry, limit: u64) Error![]u8 {
        if (e.flags & 1 != 0) return error.Unsupported;
        if (e.size > limit) return error.TooLarge;
        const b = a.bytes;
        if (e.offset > b.len or b.len - e.offset < 30) return error.Malformed;
        const h: usize = @intCast(e.offset);
        if (le(u32, b, h) != 0x04034b50) return error.Malformed;
        const skip = 30 + @as(usize, le(u16, b, h + 26)) + le(u16, b, h + 28);
        if (b.len - h < skip or b.len - h - skip < e.compressed) return error.Malformed;
        const data = b[h + skip ..][0..@intCast(e.compressed)];
        const out: []u8 = switch (e.method) {
            0 => blk: {
                if (e.compressed != e.size) return error.Malformed;
                break :blk try gpa.dupe(u8, data);
            },
            8 => blk: {
                // Deflate makes at most 1032 bytes of one (a run of
                // 258-byte matches): a size past that lies.
                if (e.size > e.compressed *| 1032 +| 64) return error.Malformed;
                const got = inflate.inflate(gpa, data, @intCast(e.size)) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Malformed,
                };
                if (got.len != e.size) {
                    gpa.free(got);
                    return error.Malformed;
                }
                break :blk got;
            },
            else => return error.Unsupported,
        };
        if (std.hash.Crc32.hash(out) != e.crc) {
            gpa.free(out);
            return error.Malformed;
        }
        return out;
    }

    /// What reading part `name` costs, before anything is inflated: the
    /// larger of each entry's stored and inflated sizes, summed over its
    /// pieces with `piece_cost` more each (finding them is work too;
    /// saturating); null when there's no such part. The walk stops once
    /// the cost passes `left`, what the caller may spend: what it gives
    /// then is past it.
    pub fn partCost(a: *const Archive, name: []const u8, left: u64) ?u64 {
        if (a.find(name)) |e| return @max(e.compressed, e.size);
        var buf: [1024]u8 = undefined;
        var cost: u64 = 0;
        var n: usize = 0;
        while (n <= a.entries.len) : (n += 1) {
            // A name too long to number is no piece: what's found so far
            // still counts.
            const piece = std.fmt.bufPrint(&buf, "{s}/[{d}].piece", .{ name, n }) catch return if (n == 0) null else cost;
            const last = std.fmt.bufPrint(buf[piece.len..], "{s}/[{d}].last.piece", .{ name, n }) catch return if (n == 0) null else cost;
            const e = a.find(piece) orelse a.find(last) orelse break;
            cost +|= piece_cost +| @max(e.compressed, e.size);
            if (e == a.find(last) or cost > left) return cost;
        }
        return if (n == 0) null else cost;
    }

    /// The OPC part `name`: its entry, or its pieces joined; null when
    /// there's neither. At most `limit` bytes all told.
    pub fn part(a: *const Archive, gpa: std.mem.Allocator, name: []const u8, limit: u64) Error!?[]u8 {
        if (a.find(name)) |e| return try a.read(gpa, e, limit);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var buf: [1024]u8 = undefined;
        var n: usize = 0;
        // Honest pieces are each their own bytes: together no more than
        // the file (entries can share data).
        var read_from: u64 = 0;
        while (n <= a.entries.len) : (n += 1) {
            const piece = std.fmt.bufPrint(&buf, "{s}/[{d}].piece", .{ name, n }) catch return error.Malformed;
            const last = std.fmt.bufPrint(buf[piece.len..], "{s}/[{d}].last.piece", .{ name, n }) catch return error.Malformed;
            const e = a.find(piece) orelse a.find(last) orelse break;
            if (e.compressed > a.bytes.len - read_from) return error.Malformed;
            read_from += e.compressed;
            const data = try a.read(gpa, e, limit - out.items.len);
            defer gpa.free(data);
            try out.appendSlice(gpa, data);
            if (e == a.find(last)) return try out.toOwnedSlice(gpa);
        }
        // Pieces must end in a last one; none at all is no part.
        if (n == 0) return null;
        return error.Malformed;
    }
};

/// Whether an entry's name in `bytes`' central directory satisfies `pred`:
/// a sniff, nothing allocated, at most `Options.max_entries` names read.
/// What `partCost` adds for each piece beyond its bytes.
pub const piece_cost = 4096;

pub fn hasName(bytes: []const u8, comptime pred: fn ([]const u8) bool) bool {
    const end = endRecord(bytes) orelse return false;
    var count: u64 = le(u16, bytes, end + 10);
    var dir_size: u64 = le(u32, bytes, end + 12);
    var dir_at: u64 = le(u32, bytes, end + 16);
    if (count == 0xffff or dir_size == 0xffffffff or dir_at == 0xffffffff) {
        if (end < 20 or le(u32, bytes, end - 20) != 0x07064b50) return false;
        const at = le(u64, bytes, end - 12);
        if (at > end - 20 or end - 20 - at < 56 or le(u32, bytes, @intCast(at)) != 0x06064b50) return false;
        const z: usize = @intCast(at);
        count = le(u64, bytes, z + 32);
        dir_size = le(u64, bytes, z + 40);
        dir_at = le(u64, bytes, z + 48);
    }
    if (dir_at > bytes.len or dir_size > bytes.len - dir_at) return false;
    const dir = bytes[@intCast(dir_at)..@intCast(dir_at + dir_size)];
    var at: usize = 0;
    var n: u64 = 0;
    while (n < @min(count, (Options{}).max_entries)) : (n += 1) {
        if (dir.len - at < 46 or le(u32, dir, at) != 0x02014b50) return false;
        const name_len = le(u16, dir, at + 28);
        const skip = @as(usize, name_len) + le(u16, dir, at + 30) + le(u16, dir, at + 32);
        if (skip > dir.len - at - 46) return false;
        if (pred(dir[at + 46 ..][0..name_len])) return true;
        at += 46 + skip;
    }
    return false;
}

/// A little-endian field of `b` at `at`; 0 past its end (callers check
/// lengths first where it matters).
fn le(comptime T: type, b: []const u8, at: usize) T {
    if (at > b.len or b.len - at < @sizeOf(T)) return 0;
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

/// The end of central directory record: the last one within the last
/// 64 KiB and its 22 bytes whose comment reaches the file's end.
fn endRecord(b: []const u8) ?usize {
    if (b.len < 22) return null;
    var at = b.len - 22;
    const stop = b.len -| (22 + 0xffff);
    while (true) : (at -= 1) {
        if (le(u32, b, at) == 0x06054b50 and at + 22 + le(u16, b, at + 20) == b.len) return at;
        if (at == stop) return null;
    }
}

/// ZIP64's extended information (§ 4.5.3): the sizes and the offset whose
/// fields say 0xffffffff, in that order.
fn zip64Extra(e: *Entry, extra: []const u8) Error!void {
    const wants = [_]bool{ e.size == 0xffffffff, e.compressed == 0xffffffff, e.offset == 0xffffffff };
    if (!(wants[0] or wants[1] or wants[2])) return;
    var at: usize = 0;
    while (extra.len - at >= 4) {
        const id = le(u16, extra, at);
        const len = le(u16, extra, at + 2);
        if (extra.len - at - 4 < len) return error.Malformed;
        if (id == 1) {
            const field = extra[at + 4 ..][0..len];
            var k: usize = 0;
            inline for (.{ "size", "compressed", "offset" }, 0..) |name, i| if (wants[i]) {
                if (field.len - k < 8) return error.Malformed;
                @field(e, name) = le(u64, field, k);
                k += 8;
            };
            return;
        }
        at += 4 + len;
    }
    return error.Malformed;
}

const testing = std.testing;
const text = @embedFile("testdata/zip/text.txt");

test "zip (#979): stored, deflated and empty entries by name, case aside; a comment; ZIP64; OPC pieces joined" {
    const gpa = testing.allocator;
    inline for (.{ "plain", "zip64" }) |name| {
        var a = try Archive.open(gpa, @embedFile("testdata/zip/" ++ name ++ ".zip"), .{});
        defer a.deinit(gpa);
        const which: []const []const u8 = if (comptime std.mem.eql(u8, name, "plain")) &.{ "stored.txt", "/DIR/Deflated.TXT" } else &.{"big.txt"};
        for (which) |n| {
            const e = a.find(n) orelse return error.TestUnexpectedResult;
            const data = try a.read(gpa, e, 1 << 20);
            defer gpa.free(data);
            try testing.expectEqualSlices(u8, text, data);
        }
    }
    var a = try Archive.open(gpa, @embedFile("testdata/zip/plain.zip"), .{});
    defer a.deinit(gpa);
    try testing.expectEqual(@as(usize, 3), a.entries.len);
    const empty = try a.read(gpa, a.find("empty").?, 0);
    defer gpa.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);
    try testing.expectError(error.TooLarge, a.read(gpa, a.find("stored.txt").?, text.len - 1));
    try testing.expect(a.find("missing") == null);
    var p = try Archive.open(gpa, @embedFile("testdata/zip/pieces.zip"), .{});
    defer p.deinit(gpa);
    const joined = (try p.part(gpa, "/Documents/1/Pages/1.fpage", 1 << 20)).?;
    defer gpa.free(joined);
    try testing.expectEqualSlices(u8, text, joined);
    try testing.expect((try p.part(gpa, "/Documents/1/Pages/2.fpage", 1 << 20)) == null);
    try testing.expectError(error.TooLarge, p.part(gpa, "/Documents/1/Pages/1.fpage", text.len - 1));
}

/// `file` copied, its central directory entry for `name` edited: `value`
/// at `field` (§ 4.3.12's offsets).
fn editedEntry(buf: []u8, file: []const u8, name: []const u8, field: usize, comptime T: type, value: T) []u8 {
    const out = buf[0..file.len];
    @memcpy(out, file);
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, out, at, "PK\x01\x02")) |i| : (at = i + 4) {
        const n = std.mem.readInt(u16, out[i + 28 ..][0..2], .little);
        if (std.mem.eql(u8, out[i + 46 ..][0..n], name)) {
            std.mem.writeInt(T, out[i + field ..][0..@sizeOf(T)], value, .little);
            return out;
        }
    }
    unreachable;
}

test "zip (#979): hostile archives: a size Deflate can't make, too many entries, a CRC that lies, encryption, other methods, offsets past the file" {
    const gpa = testing.allocator;
    const file = @embedFile("testdata/zip/plain.zip");
    var buf: [4096]u8 = undefined;
    const reads = struct {
        fn of(f: []const u8, name: []const u8, limit: u64) Error!void {
            var a = try Archive.open(testing.allocator, f, .{});
            defer a.deinit(testing.allocator);
            const d = try a.read(testing.allocator, a.find(name) orelse return error.Malformed, limit);
            testing.allocator.free(d);
        }
    }.of;
    // A deflated entry saying it's 4 GiB: past 1032 times its bytes.
    try testing.expectError(error.Malformed, reads(editedEntry(&buf, file, "dir/deflated.txt", 24, u32, 0xfffffff0), "dir/deflated.txt", 1 << 40));
    // Within the ratio but not what it inflates to.
    try testing.expectError(error.Malformed, reads(editedEntry(&buf, file, "dir/deflated.txt", 24, u32, text.len + 1), "dir/deflated.txt", 1 << 40));
    try testing.expectError(error.Malformed, reads(editedEntry(&buf, file, "stored.txt", 16, u32, 0), "stored.txt", 1 << 20));
    try testing.expectError(error.Unsupported, reads(editedEntry(&buf, file, "stored.txt", 8, u16, 1), "stored.txt", 1 << 20));
    try testing.expectError(error.Unsupported, reads(editedEntry(&buf, file, "stored.txt", 10, u16, 12), "stored.txt", 1 << 20));
    try testing.expectError(error.Malformed, reads(editedEntry(&buf, file, "stored.txt", 42, u32, 0xfffffff0), "stored.txt", 1 << 20));
    try testing.expectError(error.Malformed, reads(editedEntry(&buf, file, "stored.txt", 20, u32, 1 << 30), "stored.txt", 1 << 40));
    try testing.expectError(error.Malformed, reads(editedEntry(&buf, file, "stored.txt", 28, u16, 0x7fff), "stored.txt", 1 << 20));
    // A stored entry whose sizes differ.
    {
        const f = editedEntry(&buf, file, "stored.txt", 24, u32, text.len - 1);
        try testing.expectError(error.Malformed, reads(f, "stored.txt", 1 << 20));
    }
    // The end record: its count past the limit, its directory past the
    // file, its comment's length not reaching the end, missing.
    {
        const out = buf[0..file.len];
        @memcpy(out, file);
        const end = std.mem.lastIndexOf(u8, out, "PK\x05\x06").?;
        try testing.expectError(error.TooLarge, Archive.open(gpa, out, .{ .max_entries = 2 }));
        std.mem.writeInt(u16, out[end + 10 ..][0..2], 400, .little);
        try testing.expectError(error.Malformed, Archive.open(gpa, out, .{}));
        @memcpy(out, file);
        std.mem.writeInt(u32, out[end + 16 ..][0..4], 0xffff0000, .little);
        try testing.expectError(error.Malformed, Archive.open(gpa, out, .{}));
        @memcpy(out, file);
        std.mem.writeInt(u16, out[end + 20 ..][0..2], 3, .little);
        try testing.expectError(error.Malformed, Archive.open(gpa, out, .{}));
        @memcpy(out, file);
        std.mem.writeInt(u16, out[end + 4 ..][0..2], 1, .little);
        try testing.expectError(error.Unsupported, Archive.open(gpa, out, .{}));
    }
    try testing.expectError(error.Malformed, Archive.open(gpa, "PK\x03\x04", .{}));
    // A ZIP64 record's directory past the file.
    {
        const z = @embedFile("testdata/zip/zip64.zip");
        const out = buf[0..z.len];
        @memcpy(out, z);
        const at = std.mem.lastIndexOf(u8, out, "PK\x06\x06").?;
        std.mem.writeInt(u64, out[at + 48 ..][0..8], std.math.maxInt(u64), .little);
        try testing.expectError(error.Malformed, Archive.open(gpa, out, .{}));
        @memcpy(out, z);
        std.mem.writeInt(u64, out[at + 32 ..][0..8], std.math.maxInt(u64), .little);
        try testing.expectError(error.TooLarge, Archive.open(gpa, out, .{}));
    }
    // Pieces without a last one.
    {
        // The last piece renamed in the directory: [2].xxxx.piece.
        const f = @embedFile("testdata/zip/pieces.zip");
        const out = buf[0..f.len];
        @memcpy(out, f);
        const at = std.mem.lastIndexOf(u8, out, "[2].last.piece").?;
        @memcpy(out[at + 4 ..][0..4], "xxxx");
        var p = try Archive.open(gpa, out, .{});
        defer p.deinit(gpa);
        try testing.expectError(error.Malformed, p.part(gpa, "Documents/1/Pages/1.fpage", 1 << 20));
    }
    try testing.expect(isZip(file) and !isZip("PK\x05\x06"));
}

test "zip (#979): every prefix and byte flips read or fail, never panic; out of memory leaks nothing" {
    const gpa = testing.allocator;
    inline for (.{ "plain", "zip64", "pieces" }) |name| {
        const file = @embedFile("testdata/zip/" ++ name ++ ".zip");
        const all = struct {
            fn of(a_gpa: std.mem.Allocator, b: []const u8) !void {
                var a = Archive.open(a_gpa, b, .{}) catch |e| return if (e == error.OutOfMemory) e else {};
                defer a.deinit(a_gpa);
                for (a.entries) |*e| {
                    const d = a.read(a_gpa, e, 1 << 20) catch |err| if (err == error.OutOfMemory) return err else continue;
                    a_gpa.free(d);
                }
                if (a.part(a_gpa, "Documents/1/Pages/1.fpage", 1 << 20) catch |err| if (err == error.OutOfMemory) return err else null) |d| a_gpa.free(d);
            }
        }.of;
        for (0..file.len) |n| try all(gpa, file[0..n]);
        var copy: [file.len]u8 = file.*;
        var rnd: std.Random.DefaultPrng = .init(979);
        for (0..800) |_| {
            const at = rnd.random().uintLessThan(usize, copy.len);
            const was = copy[at];
            copy[at] ^= rnd.random().int(u8) | 1;
            try all(gpa, &copy);
            copy[at] = was;
        }
        var no_resize: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        try testing.checkAllAllocationFailures(no_resize.allocator(), all, .{file});
    }
}

test "zip (#979): ZIP64 named by any field; signatures checked; a lying count or size refused before anything is allocated; a ZIP64 field cut short" {
    const gpa = testing.allocator;
    const z = @embedFile("testdata/zip/zip64.zip");
    var buf: [4096]u8 = undefined;
    const out = buf[0..z.len];
    const end = std.mem.lastIndexOf(u8, z, "PK\x05\x06").?;
    {
        // Its count real, its directory's offset 0xffffffff: still ZIP64.
        @memcpy(out, z);
        std.mem.writeInt(u16, out[end + 10 ..][0..2], 1, .little);
        var a = try Archive.open(gpa, out, .{});
        defer a.deinit(gpa);
        const d = try a.read(gpa, a.find("big.txt").?, 1 << 20);
        defer gpa.free(d);
        try testing.expectEqualSlices(u8, text, d);
    }
    // The locator's signature broken.
    @memcpy(out, z);
    out[end - 20] ^= 1;
    try testing.expectError(error.Malformed, Archive.open(gpa, out, .{}));
    const file = @embedFile("testdata/zip/plain.zip");
    const p = buf[0..file.len];
    @memcpy(p, file);
    p[std.mem.indexOf(u8, p, "PK\x01\x02").?] ^= 1;
    try testing.expectError(error.Malformed, Archive.open(gpa, p, .{}));
    {
        @memcpy(p, file);
        p[0] ^= 1; // the first local header's
        var a = try Archive.open(gpa, p, .{});
        defer a.deinit(gpa);
        try testing.expectError(error.Malformed, a.read(gpa, &a.entries[0], 1 << 20));
    }
    // Nothing allocated for a count the directory can't hold, nor for a
    // size Deflate couldn't make from what's there.
    var refuse: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    {
        @memcpy(p, file);
        const e = std.mem.lastIndexOf(u8, p, "PK\x05\x06").?;
        std.mem.writeInt(u16, p[e + 10 ..][0..2], 60000, .little);
        try testing.expectError(error.Malformed, Archive.open(refuse.allocator(), p, .{}));
    }
    {
        var a = try Archive.open(gpa, file, .{});
        defer a.deinit(gpa);
        var e = a.find("dir/deflated.txt").?.*;
        e.size = e.compressed * 2000;
        try testing.expectError(error.Malformed, a.read(refuse.allocator(), &e, 1 << 40));
    }
    // ZIP64's field holding one of the three values it's asked for.
    var e: Entry = .{ .name = "", .method = 0, .flags = 0, .crc = 0, .compressed = 0xffffffff, .size = 0xffffffff, .offset = 0xffffffff };
    try testing.expectError(error.Malformed, zip64Extra(&e, "\x01\x00\x08\x00\x01\x00\x00\x00\x00\x00\x00\x00"));
    e = .{ .name = "", .method = 0, .flags = 0, .crc = 0, .compressed = 0xffffffff, .size = 0xffffffff, .offset = 0xffffffff };
    try zip64Extra(&e, "\x09\x00\x00\x00" ++ "\x01\x00\x18\x00" ++ "\x01\x00\x00\x00\x00\x00\x00\x00" ++ "\x02\x00\x00\x00\x00\x00\x00\x00" ++ "\x03\x00\x00\x00\x00\x00\x00\x00");
    try testing.expectEqual(@as(u64, 3), e.offset);
}

/// An archive of `n` entries, all sharing one stored local entry's data,
/// named by `name` with `{d}` the entry's number (a test writer).
fn manyEntries(gpa: std.mem.Allocator, n: usize, comptime name: []const u8, comptime last: []const u8, payload: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var w: std.Io.Writer.Allocating = .fromArrayList(gpa, &out);
    const crc = std.hash.Crc32.hash(payload);
    const local = &w.writer;
    try local.writeAll("PK\x03\x04");
    try local.writeAll(&.{ 20, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
    try local.writeInt(u32, crc, .little);
    try local.writeInt(u32, @intCast(payload.len), .little);
    try local.writeInt(u32, @intCast(payload.len), .little);
    try local.writeInt(u16, 0, .little);
    try local.writeInt(u16, 0, .little);
    try local.writeAll(payload);
    const dir_at = w.writer.end;
    var buf: [64]u8 = undefined;
    for (0..n) |k| {
        const nm = if (k + 1 == n) try std.fmt.bufPrint(&buf, last, .{k}) else try std.fmt.bufPrint(&buf, name, .{k});
        try local.writeAll("PK\x01\x02");
        try local.writeAll(&.{ 20, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        try local.writeInt(u32, crc, .little);
        try local.writeInt(u32, @intCast(payload.len), .little);
        try local.writeInt(u32, @intCast(payload.len), .little);
        try local.writeInt(u16, @intCast(nm.len), .little);
        try local.writeAll(&.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        try local.writeInt(u32, 0, .little);
        try local.writeAll(nm);
    }
    const dir_size = w.writer.end - dir_at;
    try local.writeAll("PK\x05\x06\x00\x00\x00\x00");
    try local.writeInt(u16, @intCast(n), .little);
    try local.writeInt(u16, @intCast(n), .little);
    try local.writeInt(u32, @intCast(dir_size), .little);
    try local.writeInt(u32, @intCast(dir_at), .little);
    try local.writeInt(u16, 0, .little);
    out = w.toArrayList();
    return out.toOwnedSlice(gpa);
}

test "zip (#979 review): names found by an index, case aside; pieces sharing one entry's data refused past the file's size" {
    const gpa = testing.allocator;
    // Every name found, case aside, whatever its place.
    const many = try manyEntries(gpa, 4096, "e{d}", "e{d}", "x");
    defer gpa.free(many);
    var a = try Archive.open(gpa, many, .{});
    defer a.deinit(gpa);
    for (0..4096) |k| {
        var buf: [16]u8 = undefined;
        try testing.expect(a.find(try std.fmt.bufPrint(&buf, "E{d}", .{k})) != null);
    }
    // Pieces all naming one 4 KiB entry: joined, more than the file holds.
    const payload: [4096]u8 = @splat('p');
    const pieces = try manyEntries(gpa, 64, "p/[{d}].piece", "p/[{d}].last.piece", &payload);
    defer gpa.free(pieces);
    var b = try Archive.open(gpa, pieces, .{});
    defer b.deinit(gpa);
    try testing.expectError(error.Malformed, b.part(gpa, "p", 1 << 30));
}

test "zip (#979 review): a piece's size past what an integer holds refused, not overflowed; names found by the sorted index" {
    const gpa = testing.allocator;
    const payload: [16]u8 = @splat('q');
    const pieces = try manyEntries(gpa, 3, "p/[{d}].piece", "p/[{d}].last.piece", &payload);
    defer gpa.free(pieces);
    var b = try Archive.open(gpa, pieces, .{});
    defer b.deinit(gpa);
    // As a ZIP64 field could say it.
    b.entries[1].compressed = std.math.maxInt(u64);
    try testing.expectError(error.Malformed, b.part(gpa, "p", 1 << 30));
    // The same name twice: the first entry's.
    const dup = try manyEntries(gpa, 2, "same{d:0}", "SAME{d:0}", &payload);
    defer gpa.free(dup);
    var d = try Archive.open(gpa, dup, .{});
    defer d.deinit(gpa);
    try testing.expect(d.find("Same0") == &d.entries[0] and d.find("same1") == &d.entries[1]);
}

test "zip (#979): hasName reads the directory's names without allocating" {
    const has = struct {
        fn deflated(name: []const u8) bool {
            return std.mem.eql(u8, name, "dir/deflated.txt");
        }
        fn none(name: []const u8) bool {
            return std.mem.eql(u8, name, "missing");
        }
        fn big(name: []const u8) bool {
            return std.mem.eql(u8, name, "big.txt");
        }
    };
    const file = @embedFile("testdata/zip/plain.zip");
    try testing.expect(hasName(file, has.deflated));
    try testing.expect(!hasName(file, has.none));
    try testing.expect(hasName(@embedFile("testdata/zip/zip64.zip"), has.big));
    for (0..file.len) |n| _ = hasName(file[0..n], has.deflated);
    try testing.expect(!hasName("PK\x03\x04", has.deflated));
}

test "zip (#979 review): a part's cost before reading: an entry's larger size, a pieced part's summed" {
    const gpa = testing.allocator;
    var p = try Archive.open(gpa, @embedFile("testdata/zip/pieces.zip"), .{});
    defer p.deinit(gpa);
    const cost = p.partCost("/Documents/1/Pages/1.fpage", std.math.maxInt(u64)).?;
    // A budget passed stops the walk after the first piece.
    try testing.expect(p.partCost("/Documents/1/Pages/1.fpage", 0).? < cost);
    // Every piece's bytes at least: no less than the part read whole.
    try testing.expect(cost >= text.len);
    try testing.expect(p.partCost("/Documents/1/Pages/2.fpage", std.math.maxInt(u64)) == null);
    var a = try Archive.open(gpa, @embedFile("testdata/zip/plain.zip"), .{});
    defer a.deinit(gpa);
    const e = a.find("stored.txt").?;
    try testing.expectEqual(@max(e.compressed, e.size), a.partCost("stored.txt", 0).?);
}
