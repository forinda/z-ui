// SPDX-License-Identifier: MIT

//! Vorbis I (#991): the three header packets and audio packets decoded to samples, as the Vorbis I specification
//! says step by step: codebooks (codeword lengths sparse, dense or ordered, the Huffman tree built in entry order
//! and refused when over- or under-specified, a single-entry book's one bit; VQ lookup types 1 and 2), floor 1
//! (its partitions, classes and subclass books, the amplitudes unwrapped and the curve drawn by the integer line
//! algorithm), residues 0, 1 and 2, mappings with submaps and square polar coupling, modes, the two block sizes
//! and their windows, the inverse MDCT (a DCT-IV through a complex FFT) and overlap-add. Every read is checked:
//! a header that doesn't read is `Malformed`, an audio packet that ends early decodes as the spec says (floors
//! unused, residue up to there), never out of bounds. Setup memory is held to `max_setup_bytes`.
//!
//! Specification: Vorbis I, https://xiph.org/vorbis/doc/Vorbis_I_spec.html (§3 codebooks, §4 setup and packet
//! decode, §7 floor 1, §8 residues, §9 helpers, §10.1 the inverse dB table).
//! ponytail: floor 0 (LSP) streams are `Unsupported`: no encoder in use writes them (libvorbis hasn't since 1.0);
//! the channels are the stream's order (5.1 is L, C, R, rear L, rear R, LFE), as Opus's.

const std = @import("std");

/// `Malformed`: headers or packets that break the specification; `Unsupported`: floor 0 or another version;
/// `TooLarge`: a setup past `max_setup_bytes`, or a file past its sample limit.
pub const Error = error{ Malformed, Unsupported, TooLarge, OutOfMemory };

/// The most bytes a stream's setup (codebooks, their trees and values) may take.
pub const max_setup_bytes = 32 << 20;

/// Bits read least significant first (§2.1.4); past the end, zeros and `eop` set.
const Bits = struct {
    b: []const u8,
    at: usize = 0,
    eop: bool = false,

    fn read(r: *Bits, n: u6) u32 {
        if (n == 0) return 0;
        if (r.at + n > r.b.len * 8) {
            r.eop = true;
            r.at = r.b.len * 8;
            return 0;
        }
        var v: u64 = 0;
        var got: u6 = 0;
        while (got < n) {
            const off: u3 = @intCast(r.at & 7);
            const avail: u6 = 8 - @as(u6, off);
            const take = @min(avail, n - got);
            const byte: u64 = r.b[r.at >> 3] >> off;
            v |= (byte & ((@as(u64, 1) << take) - 1)) << got;
            got += take;
            r.at += take;
        }
        return @intCast(v);
    }
    fn bit(r: *Bits) u1 {
        if (r.at >= r.b.len * 8) {
            r.eop = true;
            return 0;
        }
        const v: u1 = @intCast((r.b[r.at >> 3] >> @intCast(r.at & 7)) & 1);
        r.at += 1;
        return v;
    }
};

fn ilog(x: u32) u6 {
    return @intCast(32 - @clz(x));
}

/// float32_unpack (§9.2.2).
fn unpackFloat(x: u32) f32 {
    var mantissa: f64 = @floatFromInt(x & 0x1fffff);
    if (x & 0x80000000 != 0) mantissa = -mantissa;
    const exp: i32 = @intCast((x & 0x7fe00000) >> 21);
    return @floatCast(std.math.ldexp(mantissa, exp - 788));
}

/// lookup1_values (§9.2.3): the greatest r with r^dims ≤ entries.
fn lookup1Values(entries: u32, dims: u32) u32 {
    var r: u32 = @intFromFloat(@floor(std.math.pow(f64, @floatFromInt(entries), 1.0 / @as(f64, @floatFromInt(dims)))));
    while (r > 0 and !powLe(r, dims, entries)) r -= 1;
    while (powLe(r + 1, dims, entries)) r += 1;
    return r;
}

fn powLe(base: u32, exp: u32, limit: u32) bool {
    var acc: u64 = 1;
    for (0..exp) |_| {
        acc *= base;
        if (acc > limit) return false;
    }
    return true;
}

/// Memory charged against `max_setup_bytes` as it's allocated.
const Budget = struct {
    gpa: std.mem.Allocator,
    left: usize = max_setup_bytes,

    fn alloc(b: *Budget, comptime T: type, n: usize) Error![]T {
        const bytes = std.math.mul(usize, n, @sizeOf(T)) catch return error.TooLarge;
        if (bytes > b.left) return error.TooLarge;
        b.left -= bytes;
        return b.gpa.alloc(T, n);
    }
};

const Codebook = struct {
    dims: u16,
    entries: u32,
    /// The Huffman tree: per node its two children; 0 none, > 0 a node, < 0 the entry -(child) - 1.
    tree: [][2]i32 = &.{},
    /// A single-entry book's entry (it sinks one bit).
    single: ?u32 = null,
    /// Each entry's vector (`dims` values), or empty with lookup type 0.
    values: []f32 = &.{},

    /// An entry read from the packet (§3.3): a walk down the tree a bit at a time; null at the packet's end or a
    /// path that leads nowhere.
    fn entry(cb: *const Codebook, r: *Bits) ?u32 {
        if (cb.single) |e| {
            _ = r.bit();
            return if (r.eop) null else e;
        }
        if (cb.tree.len == 0) return null;
        var node: usize = 0;
        for (0..33) |_| {
            const child = cb.tree[node][r.bit()];
            if (r.eop) return null;
            if (child < 0) return @intCast(-child - 1);
            if (child == 0) return null;
            node = @intCast(child);
        }
        return null;
    }

    /// An entry's vector (VQ context); null as `entry`, or a book with no lookup.
    fn vector(cb: *const Codebook, r: *Bits) ?[]const f32 {
        if (cb.values.len == 0) return null;
        const e = cb.entry(r) orelse return null;
        return cb.values[e * cb.dims ..][0..cb.dims];
    }
};

/// A codebook from the setup header (§3.2.1).
fn readCodebook(r: *Bits, b: *Budget) Error!Codebook {
    if (r.read(24) != 0x564342) return error.Malformed;
    const dims: u16 = @intCast(r.read(16));
    const entries = r.read(24);
    if (dims == 0 or entries == 0) return error.Malformed;
    var cb: Codebook = .{ .dims = dims, .entries = entries };
    const lengths = try b.alloc(u8, entries);
    defer b.gpa.free(lengths);
    const ordered = r.bit() == 1;
    if (!ordered) {
        const sparse = r.bit() == 1;
        for (lengths) |*l| {
            if (sparse and r.bit() == 0) {
                l.* = 0; // unused
            } else {
                l.* = @intCast(r.read(5) + 1);
            }
        }
    } else {
        var cur: u32 = 0;
        var len: u32 = r.read(5) + 1;
        while (cur < entries) {
            if (len > 32) return error.Malformed;
            const n = r.read(ilog(entries - cur));
            if (n > entries - cur) return error.Malformed;
            @memset(lengths[cur..][0..n], @intCast(len));
            cur += n;
            len += 1;
            if (r.eop) return error.Malformed;
        }
    }
    if (r.eop) return error.Malformed;
    try buildTree(&cb, lengths, b);
    errdefer b.gpa.free(cb.tree);

    const lookup = r.read(4);
    switch (lookup) {
        0 => {},
        1, 2 => {
            const min = unpackFloat(r.read(32));
            const delta = unpackFloat(r.read(32));
            const value_bits: u6 = @intCast(r.read(4) + 1);
            const seq = r.bit() == 1;
            const count: u64 = if (lookup == 1) lookup1Values(entries, dims) else @as(u64, entries) * dims;
            if (count == 0 or count * value_bits > r.b.len * 8 - @min(r.at, r.b.len * 8)) return error.Malformed;
            const mult = try b.alloc(u32, @intCast(count));
            defer b.gpa.free(mult);
            for (mult) |*m| m.* = r.read(value_bits);
            if (r.eop) return error.Malformed;
            const values = try b.alloc(f32, std.math.mul(usize, entries, dims) catch return error.TooLarge);
            errdefer b.gpa.free(values);
            for (0..entries) |e| {
                var last: f32 = 0;
                var div: u64 = 1;
                for (0..dims) |i| {
                    const off: usize = if (lookup == 1) @intCast((e / div) % count) else e * dims + i;
                    const v = @as(f32, @floatFromInt(mult[off])) * delta + min + last;
                    values[e * dims + i] = v;
                    if (seq) last = v;
                    if (lookup == 1) div *= count;
                }
            }
            cb.values = values;
        },
        else => return error.Malformed,
    }
    return cb;
}

/// The Huffman tree for the lengths (§3.2.1: each entry the lowest free codeword of its length, in entry order),
/// refused when the lengths over- or under-fill it; one used entry of length 1 is a single-entry book.
fn buildTree(cb: *Codebook, lengths: []const u8, b: *Budget) Error!void {
    var used: usize = 0;
    var first: ?usize = null;
    for (lengths, 0..) |l, i| if (l != 0) {
        used += 1;
        if (first == null) first = i;
    };
    if (used == 0) return; // a book no packet may read from
    if (used == 1) {
        if (lengths[first.?] != 1) return error.Malformed;
        cb.single = @intCast(first.?);
        return;
    }
    const tree = try b.alloc([2]i32, used);
    errdefer b.gpa.free(tree);
    @memset(tree, .{ 0, 0 });
    var nodes: usize = 1;
    var available: [33]u32 = @splat(0);
    var started = false;
    for (lengths, 0..) |len, e| {
        if (len == 0) continue;
        var code: u32 = 0;
        if (!started) {
            started = true;
            for (1..@as(usize, len) + 1) |i| available[i] = @as(u32, 1) << @intCast(32 - i);
            code = 0;
        } else {
            var z: usize = len;
            while (z > 0 and available[z] == 0) z -= 1;
            if (z == 0) return error.Malformed; // over-specified
            code = available[z];
            available[z] = 0;
            var y: usize = len;
            while (y > z) : (y -= 1) available[y] = code + (@as(u32, 1) << @intCast(32 - y));
        }
        // Into the tree, the first bit read the codeword's top bit.
        var node: usize = 0;
        for (0..len) |k| {
            const bit: usize = (code >> @intCast(31 - k)) & 1;
            const last = k + 1 == len;
            const child = tree[node][bit];
            if (last) {
                if (child != 0) return error.Malformed;
                tree[node][bit] = -@as(i32, @intCast(e)) - 1;
            } else if (child < 0) {
                return error.Malformed;
            } else if (child == 0) {
                if (nodes >= tree.len) return error.Malformed;
                tree[node][bit] = @intCast(nodes);
                node = nodes;
                nodes += 1;
            } else {
                node = @intCast(child);
            }
        }
    }
    for (available[1..]) |a| if (a != 0) return error.Malformed; // under-specified
    cb.tree = tree;
}

const Floor1 = struct {
    partitions: u8,
    class_of: [31]u8,
    class_dims: [16]u8,
    class_sub: [16]u8,
    class_master: [16]u8,
    sub_books: [16][8]i16,
    multiplier: u8,
    values: u8,
    x: [65]u16,
    /// The values' order by x, and each one's low and high neighbours (§9.2.4, §9.2.5).
    sorted: [65]u8,
    low: [65]u8,
    high: [65]u8,
};

fn readFloor1(r: *Bits, books: []const Codebook) Error!Floor1 {
    var f: Floor1 = undefined;
    f.partitions = @intCast(r.read(5));
    var max_class: i32 = -1;
    for (f.class_of[0..f.partitions]) |*c| {
        c.* = @intCast(r.read(4));
        max_class = @max(max_class, c.*);
    }
    var c: i32 = 0;
    while (c <= max_class) : (c += 1) {
        const i: usize = @intCast(c);
        f.class_dims[i] = @intCast(r.read(3) + 1);
        f.class_sub[i] = @intCast(r.read(2));
        if (f.class_sub[i] != 0) {
            f.class_master[i] = @intCast(r.read(8));
            if (f.class_master[i] >= books.len) return error.Malformed;
        }
        for (0..@as(usize, 1) << @intCast(f.class_sub[i])) |j| {
            const bk: i16 = @as(i16, @intCast(r.read(8))) - 1;
            if (bk >= books.len) return error.Malformed;
            f.sub_books[i][j] = bk;
        }
    }
    f.multiplier = @intCast(r.read(2) + 1);
    const range_bits: u6 = @intCast(r.read(4));
    f.x[0] = 0;
    f.x[1] = @intCast(@as(u32, 1) << @intCast(range_bits));
    var n: usize = 2;
    for (f.class_of[0..f.partitions]) |cls| {
        for (0..f.class_dims[cls]) |_| {
            if (n >= 65) return error.Malformed;
            f.x[n] = @intCast(r.read(range_bits));
            n += 1;
        }
    }
    if (r.eop) return error.Malformed;
    f.values = @intCast(n);
    // Unique x values, sorted, neighbours.
    for (0..n) |i| f.sorted[i] = @intCast(i);
    std.mem.sort(u8, f.sorted[0..n], &f.x, struct {
        fn lt(x: *const [65]u16, a: u8, b2: u8) bool {
            return x[a] < x[b2];
        }
    }.lt);
    for (1..n) |i| if (f.x[f.sorted[i]] == f.x[f.sorted[i - 1]]) return error.Malformed;
    for (2..n) |i| {
        var lo: usize = 0;
        var hi: usize = 1;
        for (0..i) |j| {
            if (f.x[j] < f.x[i] and f.x[j] > f.x[lo]) lo = j;
            if (f.x[j] > f.x[i] and f.x[j] < f.x[hi]) hi = j;
        }
        f.low[i] = @intCast(lo);
        f.high[i] = @intCast(hi);
    }
    return f;
}

const Residue = struct {
    kind: u2,
    begin: u32,
    end: u32,
    part_size: u32,
    classifications: u8,
    classbook: u8,
    books: [64][8]i16,
};

fn readResidue(r: *Bits, kind: u16, books: []const Codebook) Error!Residue {
    var res: Residue = undefined;
    res.kind = @intCast(kind);
    res.begin = r.read(24);
    res.end = r.read(24);
    res.part_size = r.read(24) + 1;
    res.classifications = @intCast(r.read(6) + 1);
    res.classbook = @intCast(r.read(8));
    if (res.classbook >= books.len) return error.Malformed;
    const cbk = &books[res.classbook];
    if (!powLe(res.classifications, cbk.dims, cbk.entries)) return error.Malformed;
    var cascade: [64]u8 = undefined;
    for (cascade[0..res.classifications]) |*cs| {
        const low = r.read(3);
        const high = if (r.bit() == 1) r.read(5) else 0;
        cs.* = @intCast(high * 8 + low);
    }
    for (0..res.classifications) |i| {
        for (0..8) |j| {
            if (cascade[i] & (@as(u8, 1) << @intCast(j)) != 0) {
                const bk = r.read(8);
                if (bk >= books.len or books[bk].values.len == 0) return error.Malformed;
                res.books[i][j] = @intCast(bk);
            } else res.books[i][j] = -1;
        }
    }
    if (r.eop) return error.Malformed;
    return res;
}

const Mapping = struct {
    submaps: u8,
    coupling: u16,
    magnitude: [256]u8,
    angle: [256]u8,
    mux: [255]u8,
    floor: [16]u8,
    residue: [16]u8,
};

const Mode = struct { long: bool, mapping: u8 };

/// Ogg, WebM and Matroska files to samples (`file.decode`).
pub const file = @import("file.zig");

/// A stream's setup and decoding state.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    channels: u8,
    rate: u32,
    block: [2]u16,
    books: []Codebook = &.{},
    floors: []Floor1 = &.{},
    residues: []Residue = &.{},
    mappings: []Mapping = &.{},
    modes: []Mode = &.{},
    /// Per channel: what the last block left past its middle, to be overlapped (`block[1]` / 2 each).
    carry: []f32 = &.{},
    prev_n: u16 = 0,
    /// Per channel, `block[1]` / 2: the spectrum, then the time samples.
    work: []f32 = &.{},
    imdct: []f32 = &.{},
    /// Residue format 2's one vector of every channel.
    interleaved: []f32 = &.{},
    classes: []u8 = &.{},
    fft: [2]Fft = .{ .{}, .{} },

    /// The identification header (§4.2.2) and setup header (§4.2.4), the comment header not needed.
    pub fn init(gpa: std.mem.Allocator, ident: []const u8, setup: []const u8) Error!Decoder {
        if (ident.len < 30 or !std.mem.eql(u8, ident[0..7], "\x01vorbis")) return error.Malformed;
        var r: Bits = .{ .b = ident[7..] };
        if (r.read(32) != 0) return error.Unsupported;
        const channels = r.read(8);
        const rate = r.read(32);
        _ = r.read(32);
        _ = r.read(32);
        _ = r.read(32);
        const b0 = r.read(4);
        const b1 = r.read(4);
        if (r.bit() != 1 or channels == 0 or rate == 0 or b0 < 6 or b1 > 13 or b0 > b1) return error.Malformed;
        var d: Decoder = .{ .gpa = gpa, .channels = @intCast(channels), .rate = rate, .block = .{ @as(u16, 1) << @intCast(b0), @as(u16, 1) << @intCast(b1) } };
        errdefer d.deinit();
        try d.readSetup(setup);
        const half: usize = d.block[1] / 2;
        d.carry = try gpa.alloc(f32, half * d.channels);
        @memset(d.carry, 0);
        d.work = try gpa.alloc(f32, half * d.channels);
        d.imdct = try gpa.alloc(f32, @as(usize, d.block[1]) * 2);
        d.interleaved = try gpa.alloc(f32, half * d.channels);
        d.classes = try gpa.alloc(u8, @as(usize, d.channels) * (half + 64));
        d.fft[0] = try Fft.init(gpa, d.block[0]);
        d.fft[1] = try Fft.init(gpa, d.block[1]);
        return d;
    }

    /// Frees all `init` allocated, with the allocator it was given.
    pub fn deinit(d: *Decoder) void {
        for (d.books) |*cb| {
            d.gpa.free(cb.tree);
            d.gpa.free(cb.values);
        }
        d.gpa.free(d.books);
        d.gpa.free(d.floors);
        d.gpa.free(d.residues);
        d.gpa.free(d.mappings);
        d.gpa.free(d.modes);
        d.gpa.free(d.carry);
        d.gpa.free(d.work);
        d.gpa.free(d.imdct);
        d.gpa.free(d.interleaved);
        d.gpa.free(d.classes);
        if (d.fft[0].n != 0) d.fft[0].deinit(d.gpa);
        if (d.fft[1].n != 0) d.fft[1].deinit(d.gpa);
        d.* = undefined;
    }

    /// Forgets the overlap: after a seek, the next packet primes again.
    pub fn reset(d: *Decoder) void {
        d.prev_n = 0;
        @memset(d.carry, 0);
    }

    fn readSetup(d: *Decoder, setup: []const u8) Error!void {
        if (setup.len < 7 or !std.mem.eql(u8, setup[0..7], "\x05vorbis")) return error.Malformed;
        var r: Bits = .{ .b = setup[7..] };
        var budget: Budget = .{ .gpa = d.gpa };
        const nbooks = r.read(8) + 1;
        d.books = try d.gpa.alloc(Codebook, nbooks);
        for (d.books) |*cb| cb.* = .{ .dims = 1, .entries = 0 };
        for (d.books) |*cb| cb.* = try readCodebook(&r, &budget);
        const times = r.read(6) + 1;
        for (0..times) |_| if (r.read(16) != 0) return error.Malformed;
        const nfloors = r.read(6) + 1;
        d.floors = try d.gpa.alloc(Floor1, nfloors);
        for (d.floors) |*f| {
            switch (r.read(16)) {
                0 => return error.Unsupported, // floor 0: see the header
                1 => f.* = try readFloor1(&r, d.books),
                else => return error.Malformed,
            }
        }
        const nres = r.read(6) + 1;
        d.residues = try d.gpa.alloc(Residue, nres);
        for (d.residues) |*res| {
            const kind: u16 = @intCast(r.read(16));
            if (kind > 2) return error.Malformed;
            res.* = try readResidue(&r, kind, d.books);
        }
        const nmaps = r.read(6) + 1;
        d.mappings = try d.gpa.alloc(Mapping, nmaps);
        for (d.mappings) |*m| {
            if (r.read(16) != 0) return error.Malformed;
            m.submaps = if (r.bit() == 1) @intCast(r.read(4) + 1) else 1;
            m.coupling = 0;
            if (r.bit() == 1) {
                m.coupling = @intCast(r.read(8) + 1);
                const bits = ilog(@as(u32, d.channels) - 1);
                for (0..m.coupling) |j| {
                    m.magnitude[j] = @intCast(r.read(bits));
                    m.angle[j] = @intCast(r.read(bits));
                    if (m.magnitude[j] == m.angle[j] or m.magnitude[j] >= d.channels or m.angle[j] >= d.channels) return error.Malformed;
                }
            }
            if (r.read(2) != 0) return error.Malformed;
            for (m.mux[0..d.channels]) |*x| {
                x.* = if (m.submaps > 1) @intCast(r.read(4)) else 0;
                if (x.* >= m.submaps) return error.Malformed;
            }
            for (0..m.submaps) |j| {
                _ = r.read(8);
                m.floor[j] = @intCast(r.read(8));
                m.residue[j] = @intCast(r.read(8));
                if (m.floor[j] >= d.floors.len or m.residue[j] >= d.residues.len) return error.Malformed;
            }
        }
        const nmodes = r.read(6) + 1;
        d.modes = try d.gpa.alloc(Mode, nmodes);
        for (d.modes) |*m| {
            m.long = r.bit() == 1;
            const window_type = r.read(16);
            const transform = r.read(16);
            m.mapping = @intCast(r.read(8));
            if (window_type != 0 or transform != 0 or m.mapping >= d.mappings.len) return error.Malformed;
        }
        if (r.bit() != 1 or r.eop) return error.Malformed;
    }

    /// The samples a packet of `n` (its block size) adds after one of `prev`: a quarter of each.
    pub fn blockSamples(d: *const Decoder, packet: []const u8) ?u32 {
        var r: Bits = .{ .b = packet };
        if (r.bit() != 0 or r.eop) return null;
        const mode = r.read(ilog(@intCast(d.modes.len - 1)));
        if (r.eop or mode >= d.modes.len) return null;
        return d.block[@intFromBool(d.modes[mode].long)];
    }

    /// An audio packet decoded (§4.3), its samples (interleaved, `out` holding at least `block[1]` a channel)
    /// written: how many a channel (0 for the first, which primes the overlap). Null: not an audio packet, or one
    /// whose mode doesn't read; such a packet is passed over, the overlap kept.
    pub fn decode(d: *Decoder, packet: []const u8, out: []f32) ?usize {
        var r: Bits = .{ .b = packet };
        if (r.bit() != 0 or r.eop) return null;
        const mode_n = r.read(ilog(@intCast(d.modes.len - 1)));
        if (r.eop or mode_n >= d.modes.len) return null;
        const mode = d.modes[mode_n];
        const n: usize = d.block[@intFromBool(mode.long)];
        var prev_long = true;
        var next_long = true;
        if (mode.long) {
            prev_long = r.bit() == 1;
            next_long = r.bit() == 1;
            if (r.eop) return null;
        }
        const half = n / 2;
        const map = &d.mappings[mode.mapping];
        const nch: usize = d.channels;
        const maxh: usize = d.block[1] / 2;

        // Floors, channel by channel (§4.3.2).
        var unused: [256]bool = @splat(false);
        var ys: [256][65]i32 = undefined;
        // A packet that ends here leaves every later read 0: later floors unused, residues empty, silence.
        for (0..nch) |ch| {
            const f = &d.floors[map.floor[map.mux[ch]]];
            unused[ch] = !decodeFloor(f, d.books, &r, &ys[ch]);
        }
        // Coupled channels decode residue when either has energy (§4.3.3).
        var no_residue = unused;
        for (0..map.coupling) |i| {
            if (!no_residue[map.magnitude[i]] or !no_residue[map.angle[i]]) {
                no_residue[map.magnitude[i]] = false;
                no_residue[map.angle[i]] = false;
            }
        }
        // Residues, submap by submap (§4.3.4).
        const spec = d.work[0 .. maxh * nch];
        for (0..nch) |ch| @memset(spec[ch * maxh ..][0..half], 0);
        for (0..map.submaps) |sm| {
            var chans: [256]usize = undefined;
            var skip: [256]bool = undefined;
            var count: usize = 0;
            for (0..nch) |ch| if (map.mux[ch] == sm) {
                chans[count] = ch;
                skip[count] = no_residue[ch];
                count += 1;
            };
            d.decodeResidue(&d.residues[map.residue[sm]], &r, chans[0..count], skip[0..count], half, maxh);
        }
        // Inverse coupling (§4.3.5).
        var i = map.coupling;
        while (i > 0) {
            i -= 1;
            const mv = spec[@as(usize, map.magnitude[i]) * maxh ..][0..half];
            const av = spec[@as(usize, map.angle[i]) * maxh ..][0..half];
            for (mv, av) |*m, *a| {
                const M = m.*;
                const A = a.*;
                if (M > 0) {
                    if (A > 0) {
                        a.* = M - A;
                    } else {
                        a.* = M;
                        m.* = M + A;
                    }
                } else {
                    if (A > 0) {
                        a.* = M + A;
                    } else {
                        a.* = M;
                        m.* = M - A;
                    }
                }
            }
        }
        // Floor times residue, then the inverse MDCT, window and overlap-add (§4.3.6 to §4.3.8).
        const prev_n: usize = d.prev_n;
        const returned: usize = if (prev_n == 0) 0 else prev_n / 4 + n / 4;
        const y = d.imdct[0..n];
        for (0..nch) |ch| {
            const v = spec[ch * maxh ..][0..half];
            if (unused[ch]) {
                @memset(v, 0);
            } else {
                floorCurve(&d.floors[map.floor[map.mux[ch]]], &ys[ch], v);
            }
            d.fft[@intFromBool(mode.long)].imdct(v, y, d.imdct[n..][0..n]);
            window(y, n, d.block[0], mode.long, prev_long, next_long);
            const carry = d.carry[ch * maxh ..][0..maxh];
            if (prev_n != 0) {
                const c0: isize = @as(isize, @intCast(n / 4)) - @as(isize, @intCast(prev_n / 4));
                for (0..returned) |j| {
                    const c = c0 + @as(isize, @intCast(j));
                    const a: f32 = if (c >= 0) y[@intCast(c)] else 0;
                    const b: f32 = if (j < prev_n / 2) carry[j] else 0;
                    out[j * nch + ch] = a + b;
                }
            }
            @memcpy(carry[0..half], y[half..n]);
        }
        d.prev_n = @intCast(n);
        return returned;
    }

    fn decodeResidue(d: *Decoder, res: *const Residue, r: *Bits, chans: []const usize, skip: []const bool, half: usize, maxh: usize) void {
        const spec = d.work;
        const ch = chans.len;
        if (ch == 0) return;
        if (res.kind == 2) {
            var any = false;
            for (skip) |s| any = any or !s;
            if (!any) return;
            // One vector of every channel interleaved, decoded as format 1, then spread out.
            const total = half * ch;
            const v = d.interleaved[0..total];
            @memset(v, 0);
            const one = [_]bool{false};
            residueVectors(res, d.books, r, &.{v}, &one, total, d.classes);
            for (0..half) |i| for (chans, 0..) |c, j| {
                spec[c * maxh + i] = v[i * ch + j];
            };
            return;
        }
        var vs: [256][]f32 = undefined;
        for (chans, 0..) |c, j| vs[j] = spec[c * maxh ..][0..half];
        residueVectors(res, d.books, r, vs[0..ch], skip, half, d.classes);
    }
};

/// Residue packet decode (§8.6.2) into `vs`, each `size` long (format 2: one vector of all of them).
fn residueVectors(res: *const Residue, books: []const Codebook, r: *Bits, vs: []const []f32, skip: []const bool, size: usize, classes: []u8) void {
    const begin = @min(res.begin, size);
    const end = @min(res.end, size);
    if (end <= begin) return;
    const psize = res.part_size;
    const parts = (end - begin) / psize;
    if (parts == 0) return;
    const cbook = &books[res.classbook];
    const per = cbook.dims;
    const ch = vs.len;
    // classes[j * parts + p]: a classword's values past the last partition read and dropped (review of #1108:
    // a classbook of more dimensions than partitions needs no more room).
    const stride = parts;
    if (stride * ch > classes.len) return;
    for (0..8) |pass| {
        var p: usize = 0;
        while (p < parts) {
            if (pass == 0) {
                for (0..ch) |j| {
                    if (skip[j]) continue;
                    var temp = cbook.entry(r) orelse return;
                    const left = @min(per, parts - p);
                    if (res.classifications == 1) {
                        // Every class 0, however many dimensions (only one class leaves `dims` unbounded by
                        // `entries`): no loop over them (review of #1108).
                        @memset(classes[j * stride + p ..][0..left], 0);
                        continue;
                    }
                    // Two or more classes: `powLe` held dims to 24 or under (entries are 24 bits).
                    var i = per;
                    while (i > 0) {
                        i -= 1;
                        if (i < left) classes[j * stride + p + i] = @intCast(temp % res.classifications);
                        temp /= res.classifications;
                    }
                }
            }
            var i: usize = 0;
            while (i < per and p < parts) : ({
                i += 1;
                p += 1;
            }) {
                for (0..ch) |j| {
                    if (skip[j]) continue;
                    const cls = classes[j * stride + p];
                    if (cls >= res.classifications) return;
                    const bk = res.books[cls][pass];
                    if (bk < 0) continue;
                    const book = &books[@intCast(bk)];
                    const off = begin + p * psize;
                    const v = vs[j][off..][0..psize];
                    if (res.kind == 0) {
                        const step = psize / book.dims;
                        for (0..step) |s| {
                            const e = book.vector(r) orelse return;
                            for (e, 0..) |x, k| v[s + k * step] += x;
                        }
                    } else {
                        var at: usize = 0;
                        while (at < psize) {
                            const e = book.vector(r) orelse return;
                            for (e) |x| {
                                if (at >= psize) break;
                                v[at] += x;
                                at += 1;
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Floor 1 packet decode (§7.2.3): false when the channel is unused (or the packet ended).
fn decodeFloor(f: *const Floor1, books: []const Codebook, r: *Bits, y: *[65]i32) bool {
    if (r.bit() == 0 or r.eop) return false;
    const ranges = [4]u32{ 256, 128, 86, 64 };
    const range = ranges[f.multiplier - 1];
    const bits = ilog(range - 1);
    y[0] = @intCast(r.read(bits));
    y[1] = @intCast(r.read(bits));
    var off: usize = 2;
    for (f.class_of[0..f.partitions]) |cls| {
        const cdim = f.class_dims[cls];
        const cbits: u5 = @intCast(f.class_sub[cls]);
        const csub = (@as(u32, 1) << cbits) - 1;
        var cval: u32 = 0;
        if (cbits > 0) cval = books[f.class_master[cls]].entry(r) orelse return false;
        for (0..cdim) |j| {
            const bk = f.sub_books[cls][cval & csub];
            cval >>= cbits;
            if (bk >= 0) {
                const e = books[@intCast(bk)].entry(r) orelse return false;
                y[off + j] = @intCast(e);
            } else y[off + j] = 0;
        }
        off += cdim;
    }
    return !r.eop;
}

/// render_point (§9.2.6).
fn renderPoint(x0: i32, y0: i32, x1: i32, y1: i32, x: i32) i32 {
    const dy = y1 - y0;
    const adx = x1 - x0;
    const ady: i32 = @intCast(@abs(dy));
    const err = ady * (x - x0);
    const off = @divTrunc(err, adx);
    return if (dy < 0) y0 - off else y0 + off;
}

/// render_line (§9.2.7), the inverse dB table's values into `v` (only below its length).
fn renderLine(x0: i32, y0: i32, x1: i32, y1: i32, v: []f32) void {
    const dy = y1 - y0;
    const adx = x1 - x0;
    var ady: i32 = @intCast(@abs(dy));
    const base = @divTrunc(dy, adx);
    var x = x0;
    var y = y0;
    var err: i32 = 0;
    const sy = if (dy < 0) base - 1 else base + 1;
    ady -= @as(i32, @intCast(@abs(base))) * adx;
    const n: i32 = @intCast(v.len);
    if (x < n) v[@intCast(x)] *= inverse_db[@intCast(std.math.clamp(y, 0, 255))];
    x += 1;
    // The slope is the whole line's; what falls past the block isn't drawn, so isn't walked.
    const stop = @min(x1, n);
    while (x < stop) : (x += 1) {
        err += ady;
        if (err >= adx) {
            err -= adx;
            y += sy;
        } else y += base;
        v[@intCast(x)] *= inverse_db[@intCast(std.math.clamp(y, 0, 255))];
    }
}

/// The floor curve (§7.2.4) multiplied into the residue `v` (n/2 long).
fn floorCurve(f: *const Floor1, y: *const [65]i32, v: []f32) void {
    const ranges = [4]i32{ 256, 128, 86, 64 };
    const range = ranges[f.multiplier - 1];
    var final: [65]i32 = undefined;
    var step2: [65]bool = @splat(false);
    step2[0] = true;
    step2[1] = true;
    // Each value held to the range as it's made (§7.2.4's note): a hostile book's entries reach 2^24, and every
    // value is a later one's neighbour.
    final[0] = std.math.clamp(y[0], 0, range - 1);
    final[1] = std.math.clamp(y[1], 0, range - 1);
    for (2..f.values) |i| {
        const lo = f.low[i];
        const hi = f.high[i];
        const pred = renderPoint(f.x[lo], final[lo], f.x[hi], final[hi], f.x[i]);
        const val = y[i];
        const highroom = range - pred;
        const lowroom = pred;
        const room = if (highroom < lowroom) highroom * 2 else lowroom * 2;
        if (val != 0) {
            step2[lo] = true;
            step2[hi] = true;
            step2[i] = true;
            if (val >= room) {
                final[i] = if (highroom > lowroom) val - lowroom + pred else pred - val + highroom - 1;
            } else {
                final[i] = if (val & 1 != 0) pred - @divTrunc(val + 1, 2) else pred + @divTrunc(val, 2);
            }
        } else {
            final[i] = pred;
        }
        final[i] = std.math.clamp(final[i], 0, range - 1);
    }
    const mult: i32 = f.multiplier;
    var lx: i32 = 0;
    var ly: i32 = final[f.sorted[0]] * mult;
    var hx: i32 = 0;
    var hy: i32 = ly;
    for (1..f.values) |k| {
        const idx = f.sorted[k];
        if (!step2[idx]) continue;
        hy = final[idx] * mult;
        hx = f.x[idx];
        renderLine(lx, ly, hx, hy, v);
        lx = hx;
        ly = hy;
    }
    const n: i32 = @intCast(v.len);
    if (hx < n) renderLine(hx, hy, n, hy, v);
}

/// The window (§4.3.1) applied to the block's `n` samples.
fn window(y: []f32, n: usize, short: usize, long: bool, prev_long: bool, next_long: bool) void {
    const left_start, const left_end, const left_n = if (long and !prev_long)
        .{ n / 4 - short / 4, n / 4 + short / 4, short / 2 }
    else
        .{ 0, n / 2, n / 2 };
    const right_start, const right_end, const right_n = if (long and !next_long)
        .{ n * 3 / 4 - short / 4, n * 3 / 4 + short / 4, short / 2 }
    else
        .{ n / 2, n, n / 2 };
    @memset(y[0..left_start], 0);
    for (left_start..left_end) |i| y[i] *= slope(i - left_start, left_n);
    for (right_start..right_end) |i| y[i] *= slope(right_n - 1 - (i - right_start), right_n);
    @memset(y[right_end..n], 0);
}

/// Vorbis's rising window slope: sin(π/2 · sin²((i + 0.5) / len · π/2)).
fn slope(i: usize, len: usize) f32 {
    const s = @sin((@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(len)) * std.math.pi / 2);
    return @floatCast(@sin(std.math.pi * 0.5 * s * s));
}

/// The inverse MDCT of a block of `n` (its n/2 coefficients) through a DCT-IV of n/2, itself through an n/4-point
/// complex FFT: v[k] = (x[2k] + i·x[m−1−2k])·e^(−iπ(4k+1)/4m), V = FFT(v)·e^(−iπk/m), u[2k] = Re V, u[m−1−2k] = −Im V.
pub const Fft = struct {
    n: usize = 0,
    /// The n/4-point FFT's twiddles, the DCT-IV's pre- and post-rotation, the bit reversal.
    tw: []f32 = &.{},
    rot: []f32 = &.{},
    post: []f32 = &.{},
    rev: []u16 = &.{},

    /// The tables for blocks of `n`, a power of two from 8 to 262144 (its n/4-point bit reversal 16 bits at
    /// most; Vorbis's 64 to 8192, AAC's 256 and 2048); the caller frees them with `deinit` and the same allocator.
    pub fn init(gpa: std.mem.Allocator, n: usize) Error!Fft {
        std.debug.assert(n >= 8 and n <= 1 << 18 and std.math.isPowerOfTwo(n));
        const m = n / 2;
        const p = m / 2;
        var f: Fft = .{ .n = n };
        f.tw = try gpa.alloc(f32, p);
        errdefer gpa.free(f.tw);
        f.rot = try gpa.alloc(f32, p * 2);
        errdefer gpa.free(f.rot);
        f.post = try gpa.alloc(f32, p * 2);
        errdefer gpa.free(f.post);
        f.rev = try gpa.alloc(u16, p);
        for (0..p / 2) |k| {
            const a = -2 * std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(p));
            f.tw[2 * k] = @floatCast(@cos(a));
            f.tw[2 * k + 1] = @floatCast(@sin(a));
        }
        for (0..p) |k| {
            const a = -std.math.pi * (4 * @as(f64, @floatFromInt(k)) + 1) / (4 * @as(f64, @floatFromInt(m)));
            f.rot[2 * k] = @floatCast(@cos(a));
            f.rot[2 * k + 1] = @floatCast(@sin(a));
            const b = -std.math.pi * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(m));
            f.post[2 * k] = @floatCast(@cos(b));
            f.post[2 * k + 1] = @floatCast(@sin(b));
        }
        const bits = std.math.log2_int(usize, p);
        for (0..p) |k| f.rev[k] = if (bits == 0) 0 else @intCast(@bitReverse(@as(u16, @intCast(k))) >> @intCast(16 - bits));
        return f;
    }

    /// Frees the tables, with `init`'s allocator.
    pub fn deinit(f: *Fft, gpa: std.mem.Allocator) void {
        gpa.free(f.tw);
        gpa.free(f.rot);
        gpa.free(f.post);
        gpa.free(f.rev);
    }

    /// `x` (n/2 coefficients) to `y` (n samples): y[i] = Σ x[k] cos(2π/n (i + 1/2 + n/4)(k + 1/2)).
    pub fn imdct(f: *const Fft, x: []const f32, y: []f32, scratch: []f32) void {
        const m = f.n / 2;
        const p = m / 2;
        const z = scratch[0 .. 2 * p];
        // Pre-rotation into bit-reversed order.
        for (0..p) |k| {
            const re = x[2 * k];
            const im = x[m - 1 - 2 * k];
            const c = f.rot[2 * k];
            const s = f.rot[2 * k + 1];
            const j: usize = f.rev[k];
            z[2 * j] = re * c - im * s;
            z[2 * j + 1] = re * s + im * c;
        }
        // Radix-2 decimation in time.
        var len: usize = 2;
        while (len <= p) : (len *= 2) {
            const half = len / 2;
            const step = p / len;
            var start: usize = 0;
            while (start < p) : (start += len) {
                for (0..half) |k| {
                    const wr = f.tw[2 * k * step];
                    const wi = f.tw[2 * k * step + 1];
                    const a = start + k;
                    const b = a + half;
                    const br = z[2 * b] * wr - z[2 * b + 1] * wi;
                    const bi = z[2 * b] * wi + z[2 * b + 1] * wr;
                    z[2 * b] = z[2 * a] - br;
                    z[2 * b + 1] = z[2 * a + 1] - bi;
                    z[2 * a] += br;
                    z[2 * a + 1] += bi;
                }
            }
        }
        // Post-rotation: the DCT-IV u[2k] = Re, u[m-1-2k] = -Im, written where the IMDCT's symmetries put it.
        for (0..p) |k| {
            const c = f.post[2 * k];
            const s = f.post[2 * k + 1];
            const re = z[2 * k] * c - z[2 * k + 1] * s;
            const im = z[2 * k] * s + z[2 * k + 1] * c;
            put(y, m, 2 * k, re);
            put(y, m, m - 1 - 2 * k, -im);
        }
    }

    /// DCT-IV value u[j] into the IMDCT's output: y[i] = U(i + m/2), U(m') = -U(2m-1-m') = -U(m'-2m).
    fn put(y: []f32, m: usize, j: usize, u: f32) void {
        // i = j - m/2 (j ≥ m/2); and U(j) = -U(2m-1-j) gives i = 3m/2 - 1 - j; U(j) = -U(j + 2m) gives i = j + 3m/2.
        if (j >= m / 2) y[j - m / 2] = u;
        if (3 * m / 2 - 1 >= j and 3 * m / 2 - 1 - j >= m / 2 and 3 * m / 2 - 1 - j < 3 * m / 2) y[3 * m / 2 - 1 - j] = -u;
        if (j + 3 * m / 2 < 2 * m) y[j + 3 * m / 2] = -u;
    }
};

/// floor1_inverse_dB_table (§10.1).
const inverse_db = [256]f32{
    1.0649863e-07, 1.1341951e-07, 1.2079015e-07, 1.2863978e-07, 1.3699951e-07, 1.4590251e-07, 1.5538408e-07, 1.6548181e-07,
    1.7623575e-07, 1.8768855e-07, 1.9988561e-07, 2.1287530e-07, 2.2670913e-07, 2.4144197e-07, 2.5713223e-07, 2.7384213e-07,
    2.9163793e-07, 3.1059021e-07, 3.3077411e-07, 3.5226968e-07, 3.7516214e-07, 3.9954229e-07, 4.2550680e-07, 4.5315863e-07,
    4.8260743e-07, 5.1396998e-07, 5.4737065e-07, 5.8294187e-07, 6.2082472e-07, 6.6116941e-07, 7.0413592e-07, 7.4989464e-07,
    7.9862701e-07, 8.5052630e-07, 9.0579828e-07, 9.6466216e-07, 1.0273513e-06, 1.0941144e-06, 1.1652161e-06, 1.2409384e-06,
    1.3215816e-06, 1.4074654e-06, 1.4989305e-06, 1.5963394e-06, 1.7000785e-06, 1.8105592e-06, 1.9282195e-06, 2.0535261e-06,
    2.1869758e-06, 2.3290978e-06, 2.4804557e-06, 2.6416497e-06, 2.8133190e-06, 2.9961443e-06, 3.1908506e-06, 3.3982101e-06,
    3.6190449e-06, 3.8542308e-06, 4.1047004e-06, 4.3714470e-06, 4.6555282e-06, 4.9580707e-06, 5.2802740e-06, 5.6234160e-06,
    5.9888572e-06, 6.3780469e-06, 6.7925283e-06, 7.2339451e-06, 7.7040476e-06, 8.2047000e-06, 8.7378876e-06, 9.3057248e-06,
    9.9104632e-06, 1.0554501e-05, 1.1240392e-05, 1.1970856e-05, 1.2748789e-05, 1.3577278e-05, 1.4459606e-05, 1.5399272e-05,
    1.6400004e-05, 1.7465768e-05, 1.8600792e-05, 1.9809576e-05, 2.1096914e-05, 2.2467911e-05, 2.3928002e-05, 2.5482978e-05,
    2.7139006e-05, 2.8902651e-05, 3.0780908e-05, 3.2781225e-05, 3.4911534e-05, 3.7180282e-05, 3.9596466e-05, 4.2169667e-05,
    4.4910090e-05, 4.7828601e-05, 5.0936773e-05, 5.4246931e-05, 5.7772202e-05, 6.1526565e-05, 6.5524908e-05, 6.9783085e-05,
    7.4317983e-05, 7.9147585e-05, 8.4291040e-05, 8.9768747e-05, 9.5602426e-05, 0.00010181521, 0.00010843174, 0.00011547824,
    0.00012298267, 0.00013097477, 0.00013948625, 0.00014855085, 0.00015820453, 0.00016848555, 0.00017943469, 0.00019109536,
    0.00020351382, 0.00021673929, 0.00023082423, 0.00024582449, 0.00026179955, 0.00027881276, 0.00029693158, 0.00031622787,
    0.00033677814, 0.00035866388, 0.00038197188, 0.00040679456, 0.00043323036, 0.00046138411, 0.00049136745, 0.00052329927,
    0.00055730621, 0.00059352311, 0.00063209358, 0.00067317058, 0.00071691700, 0.00076350630, 0.00081312324, 0.00086596457,
    0.00092223983, 0.00098217216, 0.0010459992,  0.0011139742,  0.0011863665,  0.0012634633,  0.0013455702,  0.0014330129,
    0.0015261382,  0.0016253153,  0.0017309374,  0.0018434235,  0.0019632195,  0.0020908006,  0.0022266726,  0.0023713743,
    0.0025254795,  0.0026895994,  0.0028643847,  0.0030505286,  0.0032487691,  0.0034598925,  0.0036847358,  0.0039241906,
    0.0041792066,  0.0044507950,  0.0047400328,  0.0050480668,  0.0053761186,  0.0057254891,  0.0060975636,  0.0064938176,
    0.0069158225,  0.0073652516,  0.0078438871,  0.0083536271,  0.0088964928,  0.009474637,   0.010090352,   0.010746080,
    0.011444421,   0.012188144,   0.012980198,   0.013823725,   0.014722068,   0.015678791,   0.016697687,   0.017782797,
    0.018938423,   0.020169149,   0.021479854,   0.022875735,   0.024362330,   0.025945531,   0.027631618,   0.029427276,
    0.031339626,   0.033376252,   0.035545228,   0.037855157,   0.040315199,   0.042935108,   0.045725273,   0.048696758,
    0.051861348,   0.055231591,   0.058820850,   0.062643361,   0.066714279,   0.071049749,   0.075666962,   0.080584227,
    0.085821044,   0.091398179,   0.097337747,   0.10366330,    0.11039993,    0.11757434,    0.12521498,    0.13335215,
    0.14201813,    0.15124727,    0.16107617,    0.17154380,    0.18269168,    0.19456402,    0.20720788,    0.22067342,
    0.23501402,    0.25028656,    0.26655159,    0.28387361,    0.30232132,    0.32196786,    0.34289114,    0.36517414,
    0.38890521,    0.41417847,    0.44109412,    0.46975890,    0.50028648,    0.53279791,    0.56742212,    0.60429640,
    0.64356699,    0.68538959,    0.72993007,    0.77736504,    0.82788260,    0.88168307,    0.9389798,     1.0,
};

const testing = std.testing;

test "#991: the inverse MDCT through the FFT is the direct sum" {
    const gpa = testing.allocator;
    for ([_]usize{ 64, 256, 2048 }) |n| {
        var f = try Fft.init(gpa, n);
        defer f.deinit(gpa);
        const x = try gpa.alloc(f32, n / 2);
        defer gpa.free(x);
        var prng: std.Random.DefaultPrng = .init(n);
        for (x) |*v| v.* = prng.random().float(f32) * 2 - 1;
        const y = try gpa.alloc(f32, n);
        defer gpa.free(y);
        const scratch = try gpa.alloc(f32, n);
        defer gpa.free(scratch);
        f.imdct(x, y, scratch);
        for (0..n) |i| {
            var sum: f64 = 0;
            for (0..n / 2) |k| sum += x[k] * @cos(2 * std.math.pi / @as(f64, @floatFromInt(n)) * (@as(f64, @floatFromInt(i)) + 0.5 + @as(f64, @floatFromInt(n)) / 4) * (@as(f64, @floatFromInt(k)) + 0.5));
            try testing.expectApproxEqAbs(@as(f32, @floatCast(sum)), y[i], 2e-3);
        }
    }
}

test "#991: Huffman trees as the spec assigns them; over- and under-specified lengths refused" {
    const gpa = testing.allocator;
    var b: Budget = .{ .gpa = gpa };
    // §3.2.1's example: 2 4 4 4 4 2 3 3 → 00 0100 0101 0110 0111 10 110 111.
    var cb: Codebook = .{ .dims = 1, .entries = 8 };
    try buildTree(&cb, &.{ 2, 4, 4, 4, 4, 2, 3, 3 }, &b);
    defer gpa.free(cb.tree);
    // The bits 0,1,0,1 (entry 2) then 1,1,0 (entry 6): least significant first in the bytes.
    const bits = [_]u1{ 0, 1, 0, 1, 1, 1, 0 };
    var byte: u8 = 0;
    for (bits, 0..) |v, i| byte |= @as(u8, v) << @intCast(i);
    var r: Bits = .{ .b = &.{byte} };
    try testing.expectEqual(@as(?u32, 2), cb.entry(&r));
    try testing.expectEqual(@as(?u32, 6), cb.entry(&r));
    var over: Codebook = .{ .dims = 1, .entries = 3 };
    try testing.expectError(error.Malformed, buildTree(&over, &.{ 1, 1, 1 }, &b));
    var under: Codebook = .{ .dims = 1, .entries = 2 };
    try testing.expectError(error.Malformed, buildTree(&under, &.{ 1, 2 }, &b));
    var single: Codebook = .{ .dims = 1, .entries = 3 };
    try buildTree(&single, &.{ 0, 1, 0 }, &b);
    try testing.expectEqual(@as(?u32, 1), single.single);
    var single2: Codebook = .{ .dims = 1, .entries = 1 };
    try testing.expectError(error.Malformed, buildTree(&single2, &.{2}, &b));
}

test "#991: lookup1_values, float32_unpack, ilog" {
    try testing.expectEqual(@as(u32, 3), lookup1Values(81, 4));
    try testing.expectEqual(@as(u32, 2), lookup1Values(80, 4));
    try testing.expectEqual(@as(u32, 1000), lookup1Values(1000, 1));
    try testing.expectEqual(@as(u6, 0), ilog(0));
    try testing.expectEqual(@as(u6, 3), ilog(7));
    // 1.0: mantissa 2^20, exponent 788 - 20.
    try testing.expectEqual(@as(f32, 1.0), unpackFloat((768 << 21) | (1 << 20)));
    try testing.expectEqual(@as(f32, -1.0), unpackFloat(0x80000000 | (768 << 21) | (1 << 20)));
}

test "#991: a stream's headers with another channel count decode or are refused, never out of bounds" {
    const gpa = testing.allocator;
    const ogg = @import("../ogg.zig");
    inline for (.{ "mono.ogg", "stereo.ogg", "surround.ogg" }) |name| {
        var d = try ogg.parse(gpa, @embedFile("../testdata/vorbis/" ++ name), .{});
        defer d.deinit();
        const t = d.tracks[0];
        var ident: [64]u8 = undefined;
        @memcpy(ident[0..t.head.len], t.head);
        for ([_]u8{ 1, 2, 3, 6, 8, 64, 255 }) |ch| {
            ident[11] = ch;
            var dec = Decoder.init(gpa, ident[0..t.head.len], t.setup) catch continue;
            defer dec.deinit();
            const out = try gpa.alloc(f32, @as(usize, dec.block[1]) * ch);
            defer gpa.free(out);
            for (d.packets) |p| _ = dec.decode(p.data, out);
            // Format 2 reads as format 1 does, over every channel at once.
            for (dec.residues) |*r| r.kind = 2;
            dec.reset();
            for (d.packets) |p| _ = dec.decode(p.data, out);
        }
    }
}

/// Bits written least significant first, as `Bits` reads them.
const TestWriter = struct {
    buf: [64]u8 = @splat(0),
    at: usize = 0,
    fn put(w: *TestWriter, v: u32, n: u6) void {
        for (0..n) |k| {
            if ((v >> @intCast(k)) & 1 != 0) w.buf[w.at >> 3] |= @as(u8, 1) << @intCast(w.at & 7);
            w.at += 1;
        }
    }
};

test "#991: an ordered codebook's lengths, counted in ilog(entries left) bits" {
    var w: TestWriter = .{};
    w.put(0x564342, 24);
    w.put(1, 16); // dims
    w.put(4, 24); // entries
    w.put(1, 1); // ordered
    w.put(0, 5); // first length 1
    w.put(1, 3); // one of length 1: ilog(4) bits
    w.put(1, 2); // one of length 2: ilog(3)
    w.put(2, 2); // two of length 3: ilog(2)
    w.put(0, 4); // no lookup
    // The codewords 0, 10, 110, 111, read from their top bit: entries 3, 0, 2.
    for ([_]u1{ 1, 1, 1, 0, 1, 1, 0 }) |b| w.put(b, 1);
    var b: Budget = .{ .gpa = testing.allocator };
    var r: Bits = .{ .b = &w.buf };
    const cb = try readCodebook(&r, &b);
    defer testing.allocator.free(cb.tree);
    try testing.expectEqual(@as(?u32, 3), cb.entry(&r));
    try testing.expectEqual(@as(?u32, 0), cb.entry(&r));
    try testing.expectEqual(@as(?u32, 2), cb.entry(&r));
}

test "#991: residue 0 interleaves a partition's vectors, residue 1 lays them in order" {
    var one = [_]f32{ 1, 2 };
    const books = [_]Codebook{
        .{ .dims = 1, .entries = 1, .single = 0 }, // the classifications
        .{ .dims = 2, .entries = 1, .single = 0, .values = &one },
    };
    var res: Residue = .{ .kind = 0, .begin = 0, .end = 4, .part_size = 4, .classifications = 1, .classbook = 0, .books = undefined };
    for (&res.books) |*row| row.* = @splat(-1);
    res.books[0][0] = 1;
    var classes: [16]u8 = undefined;
    const zeros: [8]u8 = @splat(0);
    for ([_]u2{ 0, 1 }, [_][4]f32{ .{ 1, 1, 2, 2 }, .{ 1, 2, 1, 2 } }) |kind, want| {
        res.kind = kind;
        var v: [4]f32 = @splat(0);
        var r: Bits = .{ .b = &zeros };
        residueVectors(&res, &books, &r, &.{&v}, &.{false}, 4, &classes);
        try testing.expectEqualSlices(f32, &want, &v);
    }
}

test "review of #1108: a classbook of more dimensions than partitions still reads the residue" {
    var one = [_]f32{1};
    const books = [_]Codebook{
        .{ .dims = 65, .entries = 1, .single = 0 },
        .{ .dims = 1, .entries = 1, .single = 0, .values = &one },
    };
    var res: Residue = .{ .kind = 1, .begin = 0, .end = 32, .part_size = 1, .classifications = 1, .classbook = 0, .books = undefined };
    for (&res.books) |*row| row.* = @splat(-1);
    res.books[0][0] = 1;
    // What `init` gives a mono stream of 64-sample blocks: half + 64.
    var classes: [32 + 64]u8 = undefined;
    const zeros: [64]u8 = @splat(0);
    var v: [32]f32 = @splat(0);
    var r: Bits = .{ .b = &zeros };
    residueVectors(&res, &books, &r, &.{&v}, &.{false}, 32, &classes);
    const want: [32]f32 = @splat(1);
    try testing.expectEqualSlices(f32, &want, &v);
}

test "review of #1108: a one-class classbook of 65535 dimensions costs a partition's worth, not its dimensions" {
    var one = [_]f32{1};
    const books = [_]Codebook{
        .{ .dims = 65535, .entries = 1, .single = 0 },
        .{ .dims = 1, .entries = 1, .single = 0, .values = &one },
    };
    var res: Residue = .{ .kind = 1, .begin = 0, .end = 32, .part_size = 1, .classifications = 1, .classbook = 0, .books = undefined };
    for (&res.books) |*row| row.* = @splat(-1);
    res.books[0][0] = 1;
    var classes: [255 * (32 + 64)]u8 = undefined;
    const zeros: [2048]u8 = @splat(0);
    var store: [255][32]f32 = undefined;
    var vs: [255][]f32 = undefined;
    for (&store, &vs) |*st, *v| {
        st.* = @splat(0);
        v.* = st;
    }
    const skip: [255]bool = @splat(false);
    var r: Bits = .{ .b = &zeros };
    residueVectors(&res, &books, &r, &vs, &skip, 32, &classes);
    for (store) |st| for (st) |x| try testing.expectEqual(@as(f32, 1), x);
}

test "#991: floor 1 values a hostile book makes huge are held to the range, never overflowing" {
    var f: Floor1 = undefined;
    f.multiplier = 1;
    f.values = 3;
    f.x[0] = 0;
    f.x[1] = 32768;
    f.x[2] = 16384;
    f.sorted[0..3].* = .{ 0, 2, 1 };
    f.low[2] = 0;
    f.high[2] = 1;
    var y: [65]i32 = @splat(0);
    y[1] = 1 << 24;
    y[2] = 1 << 24;
    var v: [128]f32 = @splat(1);
    floorCurve(&f, &y, &v);
    for (v) |x| try testing.expect(x >= inverse_db[0] and x <= 1);
}

test "#991: floor 1 amplitudes unwrapped as §7.2.4 says, past the room either side and within it" {
    var f: Floor1 = undefined;
    f.multiplier = 1;
    f.values = 3;
    f.x[0] = 0;
    f.x[1] = 128;
    f.x[2] = 64;
    f.sorted[0..3].* = .{ 0, 2, 1 };
    f.low[2] = 0;
    f.high[2] = 1;
    // Ends, the value read, the amplitude at x 64.
    for ([_][4]i32{ .{ 250, 250, 20, 235 }, .{ 5, 5, 20, 20 }, .{ 100, 100, 7, 96 }, .{ 100, 100, 8, 104 }, .{ 100, 100, 0, 100 } }) |c| {
        var y: [65]i32 = @splat(0);
        y[0] = c[0];
        y[1] = c[1];
        y[2] = c[2];
        var v: [128]f32 = @splat(1);
        floorCurve(&f, &y, &v);
        try testing.expectEqual(inverse_db[@intCast(c[3])], v[64]);
    }
}

test "#991: floor 1's line held past the last point to the block's end" {
    var f: Floor1 = undefined;
    f.multiplier = 1;
    f.values = 2;
    f.x[0] = 0;
    f.x[1] = 127;
    f.sorted[0..2].* = .{ 0, 1 };
    var y: [65]i32 = @splat(0);
    y[0] = 10;
    y[1] = 200;
    var v: [128]f32 = @splat(1);
    floorCurve(&f, &y, &v);
    try testing.expectEqual(inverse_db[10], v[0]);
    try testing.expectEqual(inverse_db[200], v[127]);
}
