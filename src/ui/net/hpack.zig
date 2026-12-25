//! `zui.net.hpack` (#806): HTTP/2 header compression, RFC 7541, without
//! I/O. A `Decoder` reads a header block (untrusted: every length, index
//! and integer checked; its dynamic table held to the size the settings
//! allow; a header list held to `Limits.list_bytes`), an `Encoder` writes
//! one from the static table and literals. Huffman strings (Appendix B)
//! both ways.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc7541

const std = @import("std");

// ponytail: the encoder never adds to its dynamic table (literals without
// indexing, static table names): blocks a little larger, no table to keep
// in step. Index repeated headers when a request rate makes it matter.

/// A header as a block gives it: slices into the decoder's caller's arena.
pub const Header = struct {
    name: []const u8,
    value: []const u8,
    /// Sent as never indexed (§6.2.3): keep it out of any table on the
    /// way on, as a proxy must.
    sensitive: bool = false,
};

/// Why a block didn't decode.
pub const Error = error{
    OutOfMemory,
    /// Not HPACK: a bad index, an integer past its bound, a string cut
    /// short, Huffman padding not EOS's ones or EOS inside, a table size
    /// update past the settings' or after the first header (§4.2).
    Malformed,
    /// The header list past `Limits.list_bytes`.
    TooLarge,
};

/// What a decoder holds a block to.
pub const Limits = struct {
    /// The header list's size as SETTINGS_MAX_HEADER_LIST_SIZE counts it
    /// (each name and value plus 32).
    list_bytes: usize = 64 * 1024,
};

/// An entry's size in a table (§4.1): its bytes and 32.
pub fn entrySize(name: []const u8, value: []const u8) usize {
    return name.len + value.len + 32;
}

/// The static table (Appendix A), index 1 first.
pub const static_table = [_]struct { []const u8, []const u8 }{
    .{ ":authority", "" },                   .{ ":method", "GET" },                  .{ ":method", "POST" },
    .{ ":path", "/" },                       .{ ":path", "/index.html" },            .{ ":scheme", "http" },
    .{ ":scheme", "https" },                 .{ ":status", "200" },                  .{ ":status", "204" },
    .{ ":status", "206" },                   .{ ":status", "304" },                  .{ ":status", "400" },
    .{ ":status", "404" },                   .{ ":status", "500" },                  .{ "accept-charset", "" },
    .{ "accept-encoding", "gzip, deflate" }, .{ "accept-language", "" },             .{ "accept-ranges", "" },
    .{ "accept", "" },                       .{ "access-control-allow-origin", "" }, .{ "age", "" },
    .{ "allow", "" },                        .{ "authorization", "" },               .{ "cache-control", "" },
    .{ "content-disposition", "" },          .{ "content-encoding", "" },            .{ "content-language", "" },
    .{ "content-length", "" },               .{ "content-location", "" },            .{ "content-range", "" },
    .{ "content-type", "" },                 .{ "cookie", "" },                      .{ "date", "" },
    .{ "etag", "" },                         .{ "expect", "" },                      .{ "expires", "" },
    .{ "from", "" },                         .{ "host", "" },                        .{ "if-match", "" },
    .{ "if-modified-since", "" },            .{ "if-none-match", "" },               .{ "if-range", "" },
    .{ "if-unmodified-since", "" },          .{ "last-modified", "" },               .{ "link", "" },
    .{ "location", "" },                     .{ "max-forwards", "" },                .{ "proxy-authenticate", "" },
    .{ "proxy-authorization", "" },          .{ "range", "" },                       .{ "referer", "" },
    .{ "refresh", "" },                      .{ "retry-after", "" },                 .{ "server", "" },
    .{ "set-cookie", "" },                   .{ "strict-transport-security", "" },   .{ "transfer-encoding", "" },
    .{ "user-agent", "" },                   .{ "vary", "" },                        .{ "via", "" },
    .{ "www-authenticate", "" },
};

/// Appendix B's code lengths, symbol 0 to EOS (256). The code is
/// canonical: the codes follow from the lengths (`huffman`).
const huffman_lengths = [257]u5{ 13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28, 6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6, 5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15, 6, 12, 10, 13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6, 15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5, 6, 7, 6, 5, 5, 6, 7, 7, 7, 7, 7, 15, 11, 14, 13, 28, 20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23, 24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24, 22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23, 21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23, 26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25, 19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27, 20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23, 26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26, 30 };

/// The canonical Huffman code (RFC 1951 §3.2.2's way of assigning it):
/// each symbol's code, and per length the first code and where its
/// symbols start in `sorted`, for decoding.
const Huffman = struct {
    code: [257]u32,
    /// Symbols ordered by (length, symbol).
    sorted: [257]u16,
    /// Per length: the first code of that length, the index in `sorted` of
    /// its first symbol, and how many there are.
    first: [31]u32,
    start: [31]u16,
    count: [31]u16,
};

const huffman: Huffman = blk: {
    @setEvalBranchQuota(100_000);
    var h: Huffman = undefined;
    h.count = @splat(0);
    for (huffman_lengths) |n| h.count[n] += 1;
    var at: u16 = 0;
    var code: u32 = 0;
    for (0..31) |n| {
        h.start[n] = at;
        h.first[n] = code;
        var k: u16 = 0;
        for (huffman_lengths, 0..) |m, s| if (m == n) {
            h.sorted[at + k] = s;
            h.code[s] = code + k;
            k += 1;
        };
        at += k;
        code = (code + k) << 1;
    }
    break :blk h;
};

/// The Huffman encoding's length of `s`, in bytes.
pub fn huffmanLen(s: []const u8) usize {
    var bits: usize = 0;
    for (s) |c| bits += huffman_lengths[c];
    return (bits + 7) / 8;
}

/// Appends `s` Huffman-encoded to `out`, padded with EOS's leading ones.
pub fn huffmanEncode(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    try out.ensureUnusedCapacity(gpa, huffmanLen(s));
    var acc: u64 = 0;
    var n: u6 = 0;
    for (s) |c| {
        const len = huffman_lengths[c];
        acc = (acc << len) | huffman.code[c];
        n += len;
        while (n >= 8) {
            n -= 8;
            out.appendAssumeCapacity(@truncate(acc >> n));
        }
    }
    if (n > 0) out.appendAssumeCapacity(@truncate((acc << (8 - n)) | (@as(u64, 0xff) >> n)));
}

/// Decodes a Huffman string into `out` (§5.2): bit by bit through the
/// canonical code. EOS inside, or padding over 7 bits or not all ones,
/// `Malformed`; past `max` bytes `TooLarge`.
pub fn huffmanDecode(gpa: std.mem.Allocator, out: *std.ArrayList(u8), in: []const u8, max: usize) Error!void {
    var code: u32 = 0;
    var len: u5 = 0;
    // Each byte holds at most 1.6 symbols (5 bits the shortest code).
    try out.ensureUnusedCapacity(gpa, @min(max, in.len * 8 / 5 + 1));
    for (in) |byte| {
        var bit: u4 = 8;
        while (bit > 0) {
            bit -= 1;
            code = (code << 1) | ((byte >> @intCast(bit)) & 1);
            len += 1;
            if (len > 30) return error.Malformed;
            const off = code -% huffman.first[len];
            if (code >= huffman.first[len] and off < huffman.count[len]) {
                const sym = huffman.sorted[huffman.start[len] + off];
                if (sym == 256) return error.Malformed;
                if (out.items.len >= max) return error.TooLarge;
                try out.append(gpa, @intCast(sym));
                code = 0;
                len = 0;
            }
        }
    }
    // Padding: under 8 bits, all ones (a prefix of EOS).
    if (len > 7 or code != (@as(u32, 1) << len) - 1) return error.Malformed;
}

/// Largest integer a decoder takes (§5.1 leaves it to the decoder).
pub const max_int = 1 << 28;

/// Reads an integer with an `n`-bit prefix at `in[pos.*]` (§5.1).
fn readInt(in: []const u8, pos: *usize, comptime n: u4) Error!usize {
    if (pos.* >= in.len) return error.Malformed;
    const mask: u8 = (1 << n) - 1;
    var v: usize = in[pos.*] & mask;
    pos.* += 1;
    if (v < mask) return v;
    var shift: u6 = 0;
    while (true) {
        if (pos.* >= in.len or shift > 21) return error.Malformed;
        const b = in[pos.*];
        pos.* += 1;
        v += @as(usize, b & 0x7f) << shift;
        if (v > max_int) return error.Malformed;
        if (b & 0x80 == 0) return v;
        shift += 7;
    }
}

/// Appends an integer with an `n`-bit prefix, `flags` in the prefix byte's
/// other bits.
fn writeInt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime n: u4, flags: u8, v: usize) error{OutOfMemory}!void {
    const mask: u8 = (1 << n) - 1;
    if (v < mask) return out.append(gpa, flags | @as(u8, @intCast(v)));
    try out.append(gpa, flags | mask);
    var rest = v - mask;
    while (rest >= 0x80) : (rest >>= 7) try out.append(gpa, @as(u8, @truncate(rest)) | 0x80);
    try out.append(gpa, @intCast(rest));
}

/// The dynamic table (§2.3.2): entries newest first, their names and
/// values in one owned buffer each, at most `max_size` by `entrySize`.
pub const Table = struct {
    gpa: std.mem.Allocator,
    /// Oldest first; index 62 is the last.
    entries: std.ArrayList(Entry) = .empty,
    size: usize = 0,
    max_size: usize,

    const Entry = struct { bytes: []u8, name_len: usize };

    pub fn init(gpa: std.mem.Allocator, max_size: usize) Table {
        return .{ .gpa = gpa, .max_size = max_size };
    }

    pub fn deinit(t: *Table) void {
        for (t.entries.items) |e| t.gpa.free(e.bytes);
        t.entries.deinit(t.gpa);
        t.* = undefined;
    }

    /// The entry at a dynamic index (0 the newest).
    pub fn at(t: *const Table, i: usize) ?struct { []const u8, []const u8 } {
        if (i >= t.entries.items.len) return null;
        const e = t.entries.items[t.entries.items.len - 1 - i];
        return .{ e.bytes[0..e.name_len], e.bytes[e.name_len..] };
    }

    /// Sets the maximum, evicting the oldest to fit.
    pub fn resize(t: *Table, max_size: usize) void {
        t.max_size = max_size;
        t.evict(0);
    }

    /// Adds an entry (§4.4): the oldest evicted for room first; one larger
    /// than the whole table empties it and isn't kept.
    pub fn add(t: *Table, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        const size = entrySize(name, value);
        if (size > t.max_size) {
            t.evict(t.max_size + 1);
            return;
        }
        // Memory first: a failure leaves the table as it was.
        try t.entries.ensureUnusedCapacity(t.gpa, 1);
        const bytes = try t.gpa.alloc(u8, name.len + value.len);
        @memcpy(bytes[0..name.len], name);
        @memcpy(bytes[name.len..], value);
        t.evict(size);
        t.entries.appendAssumeCapacity(.{ .bytes = bytes, .name_len = name.len });
        t.size += size;
    }

    /// Evicts the oldest until `room` more fits.
    fn evict(t: *Table, room: usize) void {
        var drop: usize = 0;
        while (drop < t.entries.items.len and t.size + room > t.max_size) : (drop += 1) {
            const e = t.entries.items[drop];
            t.size -= e.bytes.len + 32;
            t.gpa.free(e.bytes);
        }
        t.entries.replaceRangeAssumeCapacity(0, drop, &.{});
    }
};

/// Reads header blocks of one connection, its dynamic table kept between
/// them.
pub const Decoder = struct {
    table: Table,
    /// SETTINGS_HEADER_TABLE_SIZE as we sent it: a table size update
    /// past it is `Malformed`.
    settings_max: usize,
    limits: Limits,

    pub fn init(gpa: std.mem.Allocator, settings_max: usize, limits: Limits) Decoder {
        return .{ .table = .init(gpa, settings_max), .settings_max = settings_max, .limits = limits };
    }

    pub fn deinit(d: *Decoder) void {
        d.table.deinit();
    }

    /// Decodes a whole header block (its HEADERS and CONTINUATION frames'
    /// fragments joined) into headers whose bytes are in `arena`. An error
    /// leaves the connection's table unusable: it is a connection error
    /// (COMPRESSION_ERROR), the connection ends.
    pub fn decode(d: *Decoder, arena: std.mem.Allocator, block: []const u8) Error![]Header {
        var out: std.ArrayList(Header) = .empty;
        var pos: usize = 0;
        var list: usize = 0;
        var updates_allowed = true;
        while (pos < block.len) {
            const b = block[pos];
            if (b & 0xe0 == 0x20) { // a dynamic table size update (§6.3)
                if (!updates_allowed) return error.Malformed;
                const size = try readInt(block, &pos, 5);
                if (size > d.settings_max) return error.Malformed;
                d.table.resize(size);
                continue;
            }
            updates_allowed = false;
            var h: Header = undefined;
            if (b & 0x80 != 0) { // indexed (§6.1)
                const i = try readInt(block, &pos, 7);
                const e = d.entry(i) orelse return error.Malformed;
                h = .{ .name = try arena.dupe(u8, e[0]), .value = try arena.dupe(u8, e[1]) };
            } else {
                const incremental = b & 0xc0 == 0x40;
                const i = if (incremental) try readInt(block, &pos, 6) else try readInt(block, &pos, 4);
                const left = d.limits.list_bytes -| list;
                const name = if (i == 0) try readString(arena, block, &pos, left) else try arena.dupe(u8, (d.entry(i) orelse return error.Malformed)[0]);
                const value = try readString(arena, block, &pos, left -| name.len);
                h = .{ .name = name, .value = value, .sensitive = b & 0xf0 == 0x10 };
                if (incremental) try d.table.add(name, value);
            }
            list += entrySize(h.name, h.value);
            if (list > d.limits.list_bytes) return error.TooLarge;
            try out.append(arena, h);
        }
        return out.items;
    }

    /// Index `i` (§2.3.3): 1–61 the static table, then the dynamic one.
    fn entry(d: *const Decoder, i: usize) ?struct { []const u8, []const u8 } {
        if (i == 0) return null;
        if (i <= static_table.len) return static_table[i - 1];
        return d.table.at(i - static_table.len - 1);
    }
};

/// A string literal (§5.2) into `arena`, at most `max` bytes decoded.
fn readString(arena: std.mem.Allocator, in: []const u8, pos: *usize, max: usize) Error![]const u8 {
    if (pos.* >= in.len) return error.Malformed;
    const huff = in[pos.*] & 0x80 != 0;
    const len = try readInt(in, pos, 7);
    if (len > in.len - pos.*) return error.Malformed;
    const raw = in[pos.*..][0..len];
    pos.* += len;
    if (!huff) {
        if (len > max) return error.TooLarge;
        return arena.dupe(u8, raw);
    }
    var out: std.ArrayList(u8) = .empty;
    try huffmanDecode(arena, &out, raw, max);
    return out.items;
}

/// Writes header blocks: names from the static table where it has them,
/// values as literals without indexing (never indexed for credentials),
/// each string Huffman-coded when that's shorter.
pub const Encoder = struct {
    /// Appends `headers`' block to `out`. Names must be lowercase (HTTP/2
    /// §8.2.1), the caller's to see to.
    pub fn encode(gpa: std.mem.Allocator, out: *std.ArrayList(u8), headers: []const Header) error{OutOfMemory}!void {
        for (headers) |h| {
            // A sensitive header is never indexed, even when the static
            // table has it whole (§7.1.3).
            if (!h.sensitive) {
                if (exact(h.name, h.value)) |i| {
                    try writeInt(gpa, out, 7, 0x80, i);
                    continue;
                }
            }
            const sensitive = h.sensitive or std.mem.eql(u8, h.name, "authorization") or std.mem.eql(u8, h.name, "cookie") or std.mem.eql(u8, h.name, "proxy-authorization");
            const flags: u8 = if (sensitive) 0x10 else 0x00;
            if (nameIndex(h.name)) |i| {
                try writeInt(gpa, out, 4, flags, i);
            } else {
                try writeInt(gpa, out, 4, flags, 0);
                try writeString(gpa, out, h.name);
            }
            try writeString(gpa, out, h.value);
        }
    }

    fn exact(name: []const u8, value: []const u8) ?usize {
        for (static_table, 1..) |e, i| if (value.len > 0 and std.mem.eql(u8, e[0], name) and std.mem.eql(u8, e[1], value)) return i;
        return null;
    }

    fn nameIndex(name: []const u8) ?usize {
        for (static_table, 1..) |e, i| if (std.mem.eql(u8, e[0], name)) return i;
        return null;
    }

    fn writeString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
        const hl = huffmanLen(s);
        if (hl < s.len) {
            try writeInt(gpa, out, 7, 0x80, hl);
            try huffmanEncode(gpa, out, s);
        } else {
            try writeInt(gpa, out, 7, 0x00, s.len);
            try out.appendSlice(gpa, s);
        }
    }
};

const testing = std.testing;

fn hexLen(comptime s: []const u8) usize {
    @setEvalBranchQuota(20_000);
    var n: usize = 0;
    for (s) |c| if (c != ' ') {
        n += 1;
    };
    return n / 2;
}

fn hex(comptime s: []const u8) *const [hexLen(s)]u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var clean: []const u8 = "";
        for (s) |c| if (c != ' ') {
            clean = clean ++ .{c};
        };
        var out: [clean.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, clean) catch unreachable;
        const final = out;
        return &final;
    }
}

fn expectHeaders(want: []const [2][]const u8, got: []const Header) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w[0], g.name);
        try testing.expectEqualStrings(w[1], g.value);
    }
}

test "#806: Huffman code against RFC 7541 Appendix C.4.1 and C.6.1; both ways" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try huffmanEncode(a, &out, "www.example.com");
    try testing.expectEqualSlices(u8, comptime hex("f1e3 c2e5 f23a 6ba0 ab90 f4ff"), out.items);
    try testing.expectEqual(12, huffmanLen("www.example.com"));
    var back: std.ArrayList(u8) = .empty;
    try huffmanDecode(a, &back, comptime hex("d07a be94 1054 d444 a820 0595 040b 8166 e082 a62d 1bff"), 100);
    try testing.expectEqualStrings("Mon, 21 Oct 2013 20:13:21 GMT", back.items);
    // Every byte, every way round.
    var all: [256]u8 = undefined;
    for (&all, 0..) |*c, i| c.* = @intCast(i);
    out.clearRetainingCapacity();
    try huffmanEncode(a, &out, &all);
    back.clearRetainingCapacity();
    try huffmanDecode(a, &back, out.items, 1000);
    try testing.expectEqualSlices(u8, &all, back.items);
}

test "#806: Huffman padding and EOS refused; output held to its bound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    // 'a' (00011) then padding of zeros: not EOS's ones.
    try testing.expectError(error.Malformed, huffmanDecode(a, &out, &.{0x18}, 10));
    // A whole byte of padding (8 ones).
    out.clearRetainingCapacity();
    try testing.expectError(error.Malformed, huffmanDecode(a, &out, &.{ 0x1f, 0xff }, 10));
    // EOS itself (30 ones), padded.
    out.clearRetainingCapacity();
    try testing.expectError(error.Malformed, huffmanDecode(a, &out, &.{ 0xff, 0xff, 0xff, 0xff }, 10));
    out.clearRetainingCapacity();
    try testing.expectError(error.TooLarge, huffmanDecode(a, &out, comptime hex("f1e3 c2e5 f23a 6ba0 ab90 f4ff"), 5));
}

test "#806: RFC 7541 C.3: requests without Huffman, the dynamic table kept between blocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Decoder = .init(testing.allocator, 4096, .{});
    defer d.deinit();
    try expectHeaders(&.{ .{ ":method", "GET" }, .{ ":scheme", "http" }, .{ ":path", "/" }, .{ ":authority", "www.example.com" } }, try d.decode(arena.allocator(), comptime hex("8286 8441 0f77 7777 2e65 7861 6d70 6c65 2e63 6f6d")));
    try testing.expectEqual(57, d.table.size);
    try expectHeaders(&.{ .{ ":method", "GET" }, .{ ":scheme", "http" }, .{ ":path", "/" }, .{ ":authority", "www.example.com" }, .{ "cache-control", "no-cache" } }, try d.decode(arena.allocator(), comptime hex("8286 84be 5808 6e6f 2d63 6163 6865")));
    try testing.expectEqual(110, d.table.size);
    try expectHeaders(&.{ .{ ":method", "GET" }, .{ ":scheme", "https" }, .{ ":path", "/index.html" }, .{ ":authority", "www.example.com" }, .{ "custom-key", "custom-value" } }, try d.decode(arena.allocator(), comptime hex("8287 85bf 400a 6375 7374 6f6d 2d6b 6579 0c63 7573 746f 6d2d 7661 6c75 65")));
    try testing.expectEqual(164, d.table.size);
    try testing.expectEqualStrings("custom-key", d.table.at(0).?[0]);
}

test "#806: RFC 7541 C.4: the same requests with Huffman" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Decoder = .init(testing.allocator, 4096, .{});
    defer d.deinit();
    try expectHeaders(&.{ .{ ":method", "GET" }, .{ ":scheme", "http" }, .{ ":path", "/" }, .{ ":authority", "www.example.com" } }, try d.decode(arena.allocator(), comptime hex("8286 8441 8cf1 e3c2 e5f2 3a6b a0ab 90f4 ff")));
    _ = try d.decode(arena.allocator(), comptime hex("8286 84be 5886 a8eb 1064 9cbf"));
    try expectHeaders(&.{ .{ ":method", "GET" }, .{ ":scheme", "https" }, .{ ":path", "/index.html" }, .{ ":authority", "www.example.com" }, .{ "custom-key", "custom-value" } }, try d.decode(arena.allocator(), comptime hex("8287 85bf 4088 25a8 49e9 5ba9 7d7f 8925 a849 e95b b8e8 b4bf")));
    try testing.expectEqual(164, d.table.size);
}

test "#806: RFC 7541 C.6: responses with Huffman in a 256-byte table, evicting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: Decoder = .init(testing.allocator, 256, .{});
    defer d.deinit();
    try expectHeaders(&.{ .{ ":status", "302" }, .{ "cache-control", "private" }, .{ "date", "Mon, 21 Oct 2013 20:13:21 GMT" }, .{ "location", "https://www.example.com" } }, try d.decode(arena.allocator(), comptime hex("4882 6402 5885 aec3 771a 4b61 96d0 7abe 9410 54d4 44a8 2005 9504 0b81 66e0 82a6 2d1b ff6e 919d 29ad 1718 63c7 8f0b 97c8 e9ae 82ae 43d3")));
    try testing.expectEqual(222, d.table.size);
    try expectHeaders(&.{ .{ ":status", "307" }, .{ "cache-control", "private" }, .{ "date", "Mon, 21 Oct 2013 20:13:21 GMT" }, .{ "location", "https://www.example.com" } }, try d.decode(arena.allocator(), comptime hex("4883 640e ffc1 c0bf")));
    try testing.expectEqual(222, d.table.size);
    try expectHeaders(&.{ .{ ":status", "200" }, .{ "cache-control", "private" }, .{ "date", "Mon, 21 Oct 2013 20:13:22 GMT" }, .{ "location", "https://www.example.com" }, .{ "content-encoding", "gzip" }, .{ "set-cookie", "foo=ASDJKHQKBZXOQWEOPIUAXQWEOIU; max-age=3600; version=1" } }, try d.decode(arena.allocator(), comptime hex("88c1 6196 d07a be94 1054 d444 a820 0595 040b 8166 e084 a62d 1bff c05a 839b d9ab 77ad 94e7 821d d7f2 e6c7 b335 dfdf cd5b 3960 d5af 2708 7f36 72c1 ab27 0fb5 291f 9587 3160 65c0 03ed 4ee5 b106 3d50 07")));
    try testing.expectEqual(215, d.table.size);
    try testing.expectEqual(3, d.table.entries.items.len);
}

test "#806: hostile blocks: bad indexes, integers, strings, table sizes; a header list held to its limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Decoder = .init(testing.allocator, 256, .{ .list_bytes = 100 });
    defer d.deinit();
    const malformed = [_][]const u8{
        &.{0x80}, // index 0
        &.{0xbe}, // index 62, nothing there
        &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f }, // an integer past max_int
        &.{ 0xff, 0x80 }, // an integer cut short
        &.{ 0x40, 0x05, 'a' }, // a name cut short
        &.{ 0x3f, 0xe2, 0x01 }, // a table size past the settings'
        &.{ 0x82, 0x20 }, // a table size update after a header
    };
    for (malformed) |m| try testing.expectError(error.Malformed, d.decode(a, m));
    // A literal past the list's limit, raw and Huffman.
    var big: [200]u8 = @splat('a');
    var block: std.ArrayList(u8) = .empty;
    try block.appendSlice(a, &.{ 0x00, 0x01, 'x' });
    try writeInt(a, &block, 7, 0, big.len);
    try block.appendSlice(a, &big);
    try testing.expectError(error.TooLarge, d.decode(a, block.items));
    block.clearRetainingCapacity();
    try block.appendSlice(a, &.{ 0x00, 0x01, 'x' });
    try writeInt(a, &block, 7, 0x80, huffmanLen(&big));
    try huffmanEncode(a, &block, &big);
    try testing.expectError(error.TooLarge, d.decode(a, block.items));
    // Many small headers past it: each counts 32 more.
    try testing.expectError(error.TooLarge, d.decode(a, &.{ 0x82, 0x82, 0x82 }));
    // A table size update to 0 empties it; then entries larger than it
    // aren't kept.
    _ = try d.decode(a, &.{ 0x40, 0x01, 'k', 0x01, 'v' });
    try testing.expectEqual(1, d.table.entries.items.len);
    _ = try d.decode(a, &.{ 0x20, 0x40, 0x01, 'k', 0x01, 'v' });
    try testing.expectEqual(0, d.table.entries.items.len);
}

test "#806: the encoder's blocks decode back; credentials never indexed; out of memory leaves the table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hs = [_]Header{
        .{ .name = ":method", .value = "GET" },
        .{ .name = ":path", .value = "/api/items?page=2" },
        .{ .name = ":authority", .value = "example.com" },
        .{ .name = "authorization", .value = "Bearer abc" },
        .{ .name = "x-custom", .value = "\x00\xff" },
        .{ .name = ":path", .value = "/", .sensitive = true }, // in the static table whole
    };
    var out: std.ArrayList(u8) = .empty;
    try Encoder.encode(a, &out, &hs);
    try testing.expectEqual(0x82, out.items[0]); // :method GET indexed
    var d: Decoder = .init(testing.allocator, 4096, .{});
    defer d.deinit();
    const back = try d.decode(a, out.items);
    try testing.expectEqual(hs.len, back.len);
    for (hs, back) |w, g| {
        try testing.expectEqualStrings(w.name, g.name);
        try testing.expectEqualStrings(w.value, g.value);
    }
    try testing.expect(back[3].sensitive and !back[1].sensitive and back[5].sensitive);
    try testing.expectEqual(0, d.table.size);
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var t: Table = .init(gpa, 100);
            defer t.deinit();
            try t.add("a", "b");
            t.add("c", "d") catch |e| {
                try testing.expectEqual(1, t.entries.items.len);
                try testing.expectEqual(34, t.size);
                return e;
            };
            try testing.expectEqual(68, t.size);
            const long: [40]u8 = @splat('e');
            try t.add(&long, "f"); // evicts both
            try testing.expectEqual(1, t.entries.items.len);
            const huge: [100]u8 = @splat('g');
            try t.add(&huge, ""); // larger than the table: empties it
            try testing.expectEqual(0, t.entries.items.len);
            try testing.expectEqual(0, t.size);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "#806: every prefix of a block and byte flips never panic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const block = comptime hex("88c1 6196 d07a be94 1054 d444 a820 0595 040b 8166 e084 a62d 1bff c05a 839b d9ab 77ad 94e7 821d d7f2");
    var buf: [block.len]u8 = undefined;
    for (0..block.len + 1) |n| {
        var d: Decoder = .init(testing.allocator, 256, .{});
        defer d.deinit();
        _ = d.decode(arena.allocator(), block[0..n]) catch {};
    }
    for (0..block.len) |i| for (0..8) |bit| {
        @memcpy(&buf, block);
        buf[i] ^= @as(u8, 1) << @intCast(bit);
        var d: Decoder = .init(testing.allocator, 256, .{});
        defer d.deinit();
        _ = d.decode(arena.allocator(), &buf) catch {};
    };
}
