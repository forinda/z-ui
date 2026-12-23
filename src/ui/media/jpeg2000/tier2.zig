// SPDX-License-Identifier: MIT

//! Tier-2 of JPEG 2000 decoding (T.800 Annex B): a tile's precincts and
//! code-blocks, and the packets that carry the code-blocks' coded bytes.
//!
//! Each resolution of a tile-component is cut into precincts; each band
//! of a precinct into code-blocks (B.6, B.7). A packet holds one
//! precinct's contribution to one quality layer: a header of bits (B.10:
//! which code-blocks are included, by a tag tree the first time; their
//! zero bit-planes, by another; how many coding passes are new; each
//! codeword segment's length) then the bytes. The progression order says
//! in which order packets come (B.12).
//!
//! The position orders (RPCL, PCRL, CPRL) walk the tile's reference grid
//! in the spec; here each precinct gets its place on that grid once (its
//! corner, or the tile's when the precinct starts before it, B.12.1.3's
//! condition) and the precincts are sorted by the order's key, which is
//! the same order without walking every grid point.
//!
//! Spec: ITU-T T.800 (11/2015) B.6, B.7 (precincts, code-blocks), B.9,
//! B.10 (packet headers, tag trees, Table B.4), B.12 (progression),
//! Table D.9 (codeword segments by style).
//!
//! Untrusted input: precincts, code-blocks and their trees are counted
//! and charged to the budget before they're made; every packet takes at
//! least a byte, so the packets read are bounded by the data; each
//! code-block a packet header looks at costs a unit of `work`; a header
//! claiming more passes than a code-block's bit-planes allow, or lengths
//! past 32 bits, is `Malformed`. Data that runs out ends the tile there.

const std = @import("std");
const codestream = @import("codestream.zig");

const Error = codestream.Error;
const Rect = codestream.Rect;
const Orientation = codestream.Orientation;
const charge = codestream.charge;

/// A run of a code-block's coding passes coded together (D.4.1): its
/// bytes and how many passes it holds.
pub const Segment = struct {
    len: u32 = 0,
    passes: u8 = 0,
    /// The bytes the packet being read gives it.
    new_len: u32 = 0,
};

/// A code-block: its area in its band and what the packets gave it.
pub const Block = struct {
    rect: Rect,
    included: bool = false,
    lblock: u8 = 3,
    zero_planes: u8 = 0,
    passes: u8 = 0,
    data: std.ArrayList(u8) = .empty,
    segments: std.ArrayList(Segment) = .empty,
    /// The segments the packet being read adds to (from `first_new`).
    first_new: u32 = 0,
    new: u8 = 0,
};

/// The code-blocks of one band in one precinct, row by row.
pub const PrecinctBand = struct {
    cw: u32,
    ch: u32,
    blocks: []Block,
    inclusion: TagTree,
    zero: TagTree,
};

/// A precinct: its bands' code-blocks, and its place on the reference
/// grid for the position orders.
pub const Precinct = struct {
    bands: [3]PrecinctBand,
    x: u64,
    y: u64,
};

/// A band of a resolution.
pub const Band = struct {
    orientation: Orientation,
    rect: Rect,
    /// Its index in quantization order (0 LL, then HL, LH, HH a level).
    index: usize,
    /// Its bit-planes, Mb (E-2).
    planes: u8,
};

/// A resolution of a tile-component.
pub const Resolution = struct {
    rect: Rect,
    bands: []Band,
    pw: u32,
    ph: u32,
    precincts: []Precinct,
};

/// A component of a tile.
pub const Component = struct {
    rect: Rect,
    coding: codestream.Coding,
    resolutions: []Resolution,
};

/// A tile ready for its packets.
pub const Tile = struct {
    rect: Rect,
    cod: codestream.Cod,
    components: []Component,
};

/// The most bit-planes a band may have (coefficients stay in 32 bits).
pub const max_planes = 31;

/// Makes tile `t`'s components, resolutions, precincts and code-blocks,
/// charging each to `budget`.
pub fn build(a: std.mem.Allocator, c: *const codestream.Codestream, t: *const codestream.Tile, budget: *usize) Error!Tile {
    const rect = c.tileRect(t.index);
    try charge(budget, @sizeOf(Component) * c.components.len);
    const comps = try a.alloc(Component, c.components.len);
    for (comps, c.components, 0..) |*tc, comp, i| {
        const coding = c.coding(t, i);
        const q = c.quant(t, i);
        tc.* = .{ .rect = codestream.componentRect(rect, comp), .coding = coding, .resolutions = &.{} };
        const levels = coding.levels;
        try charge(budget, @sizeOf(Resolution) * (@as(usize, levels) + 1));
        const res = try a.alloc(Resolution, levels + 1);
        for (res, 0..) |*re, r| {
            const rr: u8 = @intCast(r);
            const nb: usize = if (r == 0) 1 else 3;
            try charge(budget, @sizeOf(Band) * nb);
            const bands = try a.alloc(Band, nb);
            for (bands, 0..) |*b, k| {
                const o: Orientation = if (r == 0) .ll else @fromBackingInt(@intCast(k + 1));
                const level: u8 = if (r == 0) levels else levels - rr + 1;
                const index = if (r == 0) 0 else 3 * (r - 1) + k + 1;
                const st = q.step(levels, index) orelse return error.Malformed;
                const mb = @as(i32, q.guard) + st.exponent - 1;
                if (mb < 0) return error.Malformed;
                if (mb > max_planes) return error.Unsupported;
                b.* = .{ .orientation = o, .rect = codestream.bandRect(tc.rect, level, o), .index = index, .planes = @intCast(mb) };
            }
            re.* = try buildResolution(a, comp, rect, tc.rect, coding, rr, bands, budget);
        }
        tc.resolutions = res;
    }
    return .{ .rect = rect, .cod = c.cod(t), .components = comps };
}

fn buildResolution(a: std.mem.Allocator, comp: codestream.Component, tile: Rect, tc: Rect, coding: codestream.Coding, r: u8, bands: []Band, budget: *usize) Error!Resolution {
    const rect = codestream.resolutionRect(tc, coding.levels, r);
    const ppx: u5 = @intCast(coding.precincts[r] & 0xf);
    const ppy: u5 = @intCast(coding.precincts[r] >> 4);
    const pw: u32 = if (rect.width() == 0) 0 else @intCast(ceilShift64(rect.x1, ppx) - (rect.x0 >> ppx));
    const ph: u32 = if (rect.height() == 0) 0 else @intCast(ceilShift64(rect.y1, ppy) - (rect.y0 >> ppy));
    const count = @as(u64, pw) * ph;
    try charge(budget, std.math.cast(usize, count * @sizeOf(Precinct)) orelse return error.TooLarge);
    const precincts = try a.alloc(Precinct, @intCast(count));
    // The band-side exponents: a resolution above the lowest has its
    // precincts and code-blocks on bands half its size (B-17).
    const bx: u5 = if (r == 0) ppx else ppx - 1;
    const by: u5 = if (r == 0) ppy else ppy - 1;
    const cbw: u5 = @min(coding.cbw, bx);
    const cbh: u5 = @min(coding.cbh, by);
    const scale: u6 = @intCast(coding.levels - r);
    for (precincts, 0..) |*p, i| {
        const px = (rect.x0 >> ppx) + @as(u64, @intCast(i % pw));
        const py = (rect.y0 >> ppy) + @as(u64, @intCast(i / pw));
        p.x = @max(tile.x0, (px << ppx << scale) * comp.dx);
        p.y = @max(tile.y0, (py << ppy << scale) * comp.dy);
        for (&p.bands, 0..) |*pb, k| {
            if (k >= bands.len) {
                pb.* = .{ .cw = 0, .ch = 0, .blocks = &.{}, .inclusion = .{}, .zero = .{} };
                continue;
            }
            const band = bands[k].rect;
            const pr = intersect(.{ .x0 = px << bx, .y0 = py << by, .x1 = (px + 1) << bx, .y1 = (py + 1) << by }, band);
            const cw: u32 = if (pr.width() == 0 or pr.height() == 0) 0 else @intCast(ceilShift64(pr.x1, cbw) - (pr.x0 >> cbw));
            const ch: u32 = if (cw == 0) 0 else @intCast(ceilShift64(pr.y1, cbh) - (pr.y0 >> cbh));
            const n = @as(u64, cw) * ch;
            try charge(budget, std.math.cast(usize, n * @sizeOf(Block)) orelse return error.TooLarge);
            const blocks = try a.alloc(Block, @intCast(n));
            for (blocks, 0..) |*b, j| {
                const bxs = (pr.x0 >> cbw) + @as(u64, @intCast(j % cw));
                const bys = (pr.y0 >> cbh) + @as(u64, @intCast(j / cw));
                b.* = .{ .rect = intersect(.{ .x0 = bxs << cbw, .y0 = bys << cbh, .x1 = (bxs + 1) << cbw, .y1 = (bys + 1) << cbh }, pr) };
            }
            pb.* = .{
                .cw = cw,
                .ch = ch,
                .blocks = blocks,
                .inclusion = try .init(a, cw, ch, budget),
                .zero = try .init(a, cw, ch, budget),
            };
        }
    }
    return .{ .rect = rect, .bands = bands, .pw = pw, .ph = ph, .precincts = precincts };
}

/// The intersection of a 64-bit rectangle with `b`.
fn intersect(r: struct { x0: u64, y0: u64, x1: u64, y1: u64 }, b: Rect) Rect {
    const x0: u32 = @intCast(@min(@max(r.x0, b.x0), b.x1));
    const y0: u32 = @intCast(@min(@max(r.y0, b.y0), b.y1));
    return .{ .x0 = x0, .y0 = y0, .x1 = @intCast(@max(@min(r.x1, b.x1), x0)), .y1 = @intCast(@max(@min(r.y1, b.y1), y0)) };
}

fn ceilShift64(v: u64, s: u5) u64 {
    return (v + (@as(u64, 1) << s) - 1) >> s;
}

/// A tag tree (B.10.2): a quadtree of minimums over a grid of values,
/// each node's value sent as how far it is past its parent's.
pub const TagTree = struct {
    nodes: []Node = &.{},
    widths: [max_tree_levels]u32 = @splat(0),
    offsets: [max_tree_levels]u32 = @splat(0),
    levels: u8 = 0,

    const max_tree_levels = 34;
    /// A value not known yet.
    const unknown = std.math.maxInt(u32);

    const Node = struct { value: u32 = unknown, low: u32 = 0 };

    /// A tree over `w` × `h` leaves (none when either is 0).
    pub fn init(a: std.mem.Allocator, w: u32, h: u32, budget: *usize) Error!TagTree {
        var t: TagTree = .{};
        if (w == 0 or h == 0) return t;
        var lw: u64 = w;
        var lh: u64 = h;
        var total: u64 = 0;
        while (true) {
            t.widths[t.levels] = @intCast(lw);
            t.offsets[t.levels] = @intCast(total);
            total += lw * lh;
            t.levels += 1;
            if (lw == 1 and lh == 1) break;
            lw = (lw + 1) / 2;
            lh = (lh + 1) / 2;
        }
        try charge(budget, std.math.cast(usize, total * @sizeOf(Node)) orelse return error.TooLarge);
        t.nodes = try a.alloc(Node, @intCast(total));
        @memset(t.nodes, .{});
        return t;
    }

    /// Whether leaf (x, y)'s value is below `threshold`, reading the bits
    /// that tell it.
    pub fn decode(t: *TagTree, bits: *Bits, x: u32, y: u32, threshold: u32) error{EndOfData}!bool {
        var low: u32 = 0;
        var level = t.levels;
        var leaf: *Node = undefined;
        while (level > 0) {
            level -= 1;
            const l: u5 = @intCast(level);
            leaf = &t.nodes[t.offsets[level] + (y >> l) * t.widths[level] + (x >> l)];
            if (low > leaf.low) leaf.low = low else low = leaf.low;
            while (low < threshold and low < leaf.value) {
                if (try bits.bit() == 1) leaf.value = low else low += 1;
            }
            leaf.low = low;
        }
        return leaf.value < threshold;
    }
};

/// Packet header bits (B.10.1): most significant first, and after a
/// 0xFF byte the next one gives only its 7 low bits.
pub const Bits = struct {
    data: []const u8,
    at: usize,
    byte: u8 = 0,
    left: u4 = 0,

    pub fn bit(b: *Bits) error{EndOfData}!u1 {
        if (b.left == 0) {
            if (b.at >= b.data.len) return error.EndOfData;
            b.left = if (b.byte == 0xff) 7 else 8;
            b.byte = b.data[b.at];
            b.at += 1;
        }
        b.left -= 1;
        return @intCast(b.byte >> @intCast(b.left) & 1);
    }

    pub fn bitsOf(b: *Bits, n: u6) error{EndOfData}!u64 {
        var v: u64 = 0;
        for (0..n) |_| v = v << 1 | try b.bit();
        return v;
    }

    /// The header's end: the rest of the byte, and the 0 byte stuffed
    /// after a final 0xFF.
    pub fn alignEnd(b: *Bits) void {
        if (b.byte == 0xff and b.at < b.data.len) b.at += 1;
        b.left = 0;
        b.byte = 0;
    }
};

/// The number of new coding passes (Table B.4).
pub fn passCount(bits: *Bits) error{EndOfData}!u8 {
    if (try bits.bit() == 0) return 1;
    if (try bits.bit() == 0) return 2;
    const two = try bits.bitsOf(2);
    if (two != 3) return @intCast(3 + two);
    const five = try bits.bitsOf(5);
    if (five != 31) return @intCast(6 + five);
    return @intCast(37 + try bits.bitsOf(7));
}

/// How many passes codeword segment `i` of a code-block holds at most
/// (Table D.9): one with termall, else with bypass the first 10 passes,
/// then each raw significance and refinement pair and each cleanup.
pub fn segmentPasses(style: u8, i: usize) u8 {
    if (style & codestream.Style.termall != 0) return 1;
    if (style & codestream.Style.bypass != 0) return if (i == 0) 10 else if (i % 2 == 1) 2 else 1;
    return 255;
}

/// A packet's place: component, resolution, precinct, layer.
pub const PacketId = struct { c: u16, r: u8, p: u32, l: u16 };

/// The order packets come in: each precinct once (component,
/// resolution, index), sorted as the tile's progression orders them.
pub const Order = struct {
    slots: []Slot,
    layers: u16,
    progression: codestream.Progression,
    /// RLCP's resolution groups: where each run of one resolution in the
    /// sorted slots ends (at most 33), found once, so `at` is O(groups).
    ends: [max_groups]u32 = undefined,
    groups: u8 = 0,

    const max_groups = 33;

    pub const Slot = struct { c: u16, r: u8, p: u32, x: u64, y: u64 };

    pub fn init(a: std.mem.Allocator, tile: *const Tile, budget: *usize) Error!Order {
        var n: u64 = 0;
        for (tile.components) |tc| for (tc.resolutions) |res| {
            n += res.precincts.len;
        };
        try charge(budget, std.math.cast(usize, n * @sizeOf(Slot)) orelse return error.TooLarge);
        const slots = try a.alloc(Slot, @intCast(n));
        var i: usize = 0;
        for (tile.components, 0..) |tc, c| for (tc.resolutions, 0..) |res, r| for (res.precincts, 0..) |p, k| {
            slots[i] = .{ .c = @intCast(c), .r = @intCast(r), .p = @intCast(k), .x = p.x, .y = p.y };
            i += 1;
        };
        const prog = tile.cod.progression;
        std.sort.pdq(Slot, slots, prog, less);
        var o: Order = .{ .slots = slots, .layers = tile.cod.layers, .progression = prog };
        if (prog == .rlcp) for (slots, 0..) |s, j| if (j + 1 == slots.len or slots[j + 1].r != s.r) {
            if (o.groups == max_groups) return error.Malformed; // more resolutions than 32 levels give
            o.ends[o.groups] = @intCast(j + 1);
            o.groups += 1;
        };
        return o;
    }

    fn less(prog: codestream.Progression, a: Slot, b: Slot) bool {
        const ka: [5]u64, const kb: [5]u64 = switch (prog) {
            .lrcp, .rlcp => .{ .{ a.r, a.c, a.p, 0, 0 }, .{ b.r, b.c, b.p, 0, 0 } },
            .rpcl => .{ .{ a.r, a.y, a.x, a.c, 0 }, .{ b.r, b.y, b.x, b.c, 0 } },
            .pcrl => .{ .{ a.y, a.x, a.c, a.r, 0 }, .{ b.y, b.x, b.c, b.r, 0 } },
            .cprl => .{ .{ a.c, a.y, a.x, a.r, 0 }, .{ b.c, b.y, b.x, b.r, 0 } },
        };
        return std.mem.order(u64, &ka, &kb) == .lt;
    }

    /// Packet `n` of the tile, or null past the last.
    pub fn at(o: *const Order, n: u64) ?PacketId {
        const per = o.slots.len;
        if (per == 0 or n >= @as(u64, per) * o.layers) return null;
        switch (o.progression) {
            .lrcp => {
                const s = o.slots[@intCast(n % per)];
                return .{ .c = s.c, .r = s.r, .p = s.p, .l = @intCast(n / per) };
            },
            .rlcp => {
                // Resolution groups are runs of the sorted slots; within
                // one, layer by layer.
                var start: usize = 0;
                var left = n;
                for (o.ends[0..o.groups]) |end_| {
                    const end: usize = end_;
                    const group = @as(u64, end - start) * o.layers;
                    if (left < group) {
                        const s = o.slots[start + @as(usize, @intCast(left % (end - start)))];
                        return .{ .c = s.c, .r = s.r, .p = s.p, .l = @intCast(left / (end - start)) };
                    }
                    left -= group;
                    start = end;
                }
                return null;
            },
            else => {
                const s = o.slots[@intCast(n / o.layers)];
                return .{ .c = s.c, .r = s.r, .p = s.p, .l = @intCast(n % o.layers) };
            },
        }
    }
};

/// Reads tile `tile`'s packets from `data` into its code-blocks, until
/// the data or the packets run out. Each packet, and each code-block a
/// header looks at, takes one from `work` (`TooLarge` past it); what code-blocks gain is
/// charged to `budget`.
pub fn readPackets(a: std.mem.Allocator, tile: *Tile, data: []const u8, budget: *usize, work: *u64) Error!void {
    const order: Order = try .init(a, tile, budget);
    var pos: usize = 0;
    var n: u64 = 0;
    // ponytail: RLCP finds its packet by walking resolution groups each
    // time (resolutions are few); keep a cursor if it shows.
    while (order.at(n)) |id| : (n += 1) {
        pos = readPacket(a, tile, id, data, pos, budget, work) catch |e| switch (e) {
            error.EndOfData => return,
            else => |f| return f,
        };
        if (pos >= data.len) return;
    }
}

fn readPacket(a: std.mem.Allocator, tile: *Tile, id: PacketId, data: []const u8, start: usize, budget: *usize, work: *u64) (Error || error{EndOfData})!usize {
    const tc = &tile.components[id.c];
    const res = &tc.resolutions[id.r];
    const prec = &res.precincts[id.p];
    const style = tc.coding.style;
    // A packet takes work even when empty, as every code-block it
    // looks at does.
    if (work.* == 0) return error.TooLarge;
    work.* -= 1;
    var pos = start;
    if (tile.cod.sop and data.len - pos >= 6 and data[pos] == 0xff and data[pos + 1] == 0x91) pos += 6;
    var bits: Bits = .{ .data = data, .at = pos };
    const present = try bits.bit();
    if (present == 1) for (prec.bands[0..res.bands.len], res.bands) |*pb, band| for (pb.blocks, 0..) |*blk, j| {
        if (work.* == 0) return error.TooLarge;
        work.* -= 1;
        blk.new = 0;
        const x: u32 = @intCast(j % pb.cw);
        const y: u32 = @intCast(j / pb.cw);
        const first = !blk.included;
        const in = if (first) try pb.inclusion.decode(&bits, x, y, @as(u32, id.l) + 1) else try bits.bit() == 1;
        if (!in) continue;
        if (first) {
            var zb: u32 = 1;
            while (!try pb.zero.decode(&bits, x, y, zb)) : (zb += 1) {
                if (zb > band.planes) return error.Malformed;
            }
            blk.zero_planes = @intCast(zb - 1);
            blk.included = true;
        }
        const planes = band.planes - blk.zero_planes;
        var passes = try passCount(&bits);
        if (planes == 0 or @as(u32, blk.passes) + passes > 3 * @as(u32, planes) - 2) return error.Malformed;
        while (try bits.bit() == 1) {
            blk.lblock += 1;
            if (blk.lblock > 32) return error.Malformed;
        }
        // The new passes fill the last segment, then new ones.
        var segs = blk.segments.items.len;
        var room: u8 = if (segs == 0) 0 else segmentPasses(style, segs - 1) - blk.segments.items[segs - 1].passes;
        blk.first_new = @intCast(if (room > 0) segs - 1 else segs);
        while (passes > 0) {
            if (room == 0) {
                try codestream.reserve(Segment, &blk.segments, a, 1, budget);
                blk.segments.appendAssumeCapacity(.{});
                segs += 1;
                room = segmentPasses(style, segs - 1);
            }
            const take = @min(room, passes);
            const seg = &blk.segments.items[segs - 1];
            const len_bits = @as(u32, blk.lblock) + std.math.log2_int(u8, take);
            if (len_bits > 32) return error.Malformed;
            seg.new_len = @intCast(try bits.bitsOf(@intCast(len_bits)));
            seg.passes += take;
            blk.passes += take;
            blk.new += 1;
            passes -= take;
            room -= take;
        }
    };
    bits.alignEnd();
    pos = bits.at;
    if (tile.cod.eph and data.len - pos >= 2 and data[pos] == 0xff and data[pos + 1] == 0x92) pos += 2;
    if (present == 0) return pos;
    for (prec.bands[0..res.bands.len]) |*pb| for (pb.blocks) |*blk| {
        for (blk.segments.items[blk.first_new..][0..blk.new]) |*seg| {
            const take = @min(seg.new_len, data.len - pos);
            try codestream.reserve(u8, &blk.data, a, take, budget);
            blk.data.appendSliceAssumeCapacity(data[pos..][0..take]);
            seg.len += @intCast(take);
            pos += take;
        }
        blk.new = 0;
    };
    return pos;
}

const testing = std.testing;
const test_jpeg2000 = @import("test_jpeg2000.zig");

test "a tag tree's bits: a lone node of value 2 takes 0, 0, 1 at thresholds 1, 2, 3" {
    var budget: usize = 1 << 16;
    var t: TagTree = try .init(testing.allocator, 1, 1, &budget);
    defer testing.allocator.free(t.nodes);
    var bits: Bits = .{ .data = &.{0b0010_0000}, .at = 0 };
    try testing.expect(!try t.decode(&bits, 0, 0, 1));
    try testing.expect(!try t.decode(&bits, 0, 0, 2));
    try testing.expect(try t.decode(&bits, 0, 0, 3));
    try testing.expectEqual(5, bits.left);
    // Known now: no more bits read.
    try testing.expect(try t.decode(&bits, 0, 0, 7));
    try testing.expectEqual(5, bits.left);
}

test "tag trees round-trip over random grids and thresholds" {
    var prng: std.Random.DefaultPrng = .init(1);
    const rand = prng.random();
    for (0..200) |_| {
        const w = rand.intRangeAtMost(u32, 1, 9);
        const h = rand.intRangeAtMost(u32, 1, 9);
        var values: [81]u32 = undefined;
        for (values[0 .. w * h]) |*v| v.* = rand.intRangeAtMost(u32, 0, 6);
        // The order a decoder asks: by threshold, then by leaf.
        var asks: std.ArrayList(test_jpeg2000.Ask) = .empty;
        defer asks.deinit(testing.allocator);
        for (1..8) |th| for (0..w * h) |i| if (rand.boolean()) try asks.append(testing.allocator, .{ .x = @intCast(i % w), .y = @intCast(i / w), .threshold = @intCast(th) });
        const coded = try test_jpeg2000.tagTreeBits(testing.allocator, w, h, values[0 .. w * h], asks.items);
        defer testing.allocator.free(coded);
        var budget: usize = 1 << 16;
        var t: TagTree = try .init(testing.allocator, w, h, &budget);
        defer testing.allocator.free(t.nodes);
        var bits: Bits = .{ .data = coded, .at = 0 };
        for (asks.items) |ask| try testing.expectEqual(values[ask.y * w + ask.x] < ask.threshold, try t.decode(&bits, ask.x, ask.y, ask.threshold));
    }
}

test "header bits skip the stuffed bit after 0xFF, and a final 0xFF takes the byte after it" {
    var bits: Bits = .{ .data = &.{ 0xff, 0x7f, 0x80, 0xff, 0x00, 0xaa }, .at = 0 };
    try testing.expectEqual(0xff, try bits.bitsOf(8));
    try testing.expectEqual(0x7f, try bits.bitsOf(7)); // 7 bits of 0x7f
    try testing.expectEqual(1, try bits.bit());
    bits.alignEnd();
    try testing.expectEqual(3, bits.at);
    try testing.expectEqual(0xff, try bits.bitsOf(8));
    bits.alignEnd();
    try testing.expectEqual(5, bits.at); // the 0x00 after it skipped
    try testing.expectEqual(0xaa, try bits.bitsOf(8));
    try testing.expectError(error.EndOfData, bits.bit());
}

test "pass counts follow Table B.4" {
    const cases = [_]struct { u8, []const u8 }{
        .{ 1, "0" },                             .{ 2, "10" },                             .{ 3, "1100" },
        .{ 5, "1110" },                          .{ 6, "1111" ++ "00000" },                .{ 36, "1111" ++ "11110" },
        .{ 37, "1111" ++ "11111" ++ "0000000" }, .{ 164, "1111" ++ "11111" ++ "1111111" },
    };
    for (cases) |case| {
        // Written with the stuffing after 0xFF.
        var w: test_jpeg2000.BitWriter = .{ .gpa = testing.allocator };
        defer w.out.deinit(testing.allocator);
        for (case[1]) |ch| try w.put(@intFromBool(ch == '1'));
        try w.flush();
        var bits: Bits = .{ .data = w.out.items, .at = 0 };
        try testing.expectEqual(case[0], try passCount(&bits));
        var again: test_jpeg2000.BitWriter = .{ .gpa = testing.allocator };
        defer again.out.deinit(testing.allocator);
        try test_jpeg2000.putPasses(&again, case[0]);
        try again.flush();
        try testing.expectEqualSlices(u8, w.out.items, again.out.items);
    }
}

test "codeword segments by style (Table D.9)" {
    try testing.expectEqual(255, segmentPasses(0, 0));
    try testing.expectEqual(1, segmentPasses(codestream.Style.termall, 0));
    try testing.expectEqual(1, segmentPasses(codestream.Style.termall | codestream.Style.bypass, 3));
    try testing.expectEqual(10, segmentPasses(codestream.Style.bypass, 0));
    try testing.expectEqual(2, segmentPasses(codestream.Style.bypass, 1));
    try testing.expectEqual(1, segmentPasses(codestream.Style.bypass, 2));
    try testing.expectEqual(2, segmentPasses(codestream.Style.bypass, 3));
}

test "packet headers: inclusion, zero bit-planes, passes, Lblock and a length per segment" {
    const cases = [_]u8{ 0, codestream.Style.termall, codestream.Style.bypass, codestream.Style.bypass | codestream.Style.termall };
    for (cases) |style| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Two layers over a 2x2 grid of code-blocks in one precinct.
        const blocks = [_]test_jpeg2000.PacketBlock{
            .{ .layer = 0, .zero_planes = 2, .passes = .{ 3, 12 }, .lengths = .{ 30, 200 } },
            .{ .layer = 1, .zero_planes = 0, .passes = .{ 0, 1 }, .lengths = .{ 0, 5 } },
            .{ .layer = 9, .zero_planes = 0, .passes = .{ 0, 0 }, .lengths = .{ 0, 0 } },
            .{ .layer = 0, .zero_planes = 2, .passes = .{ 13, 1 }, .lengths = .{ 1000, 1 } },
        };
        var budget: usize = 1 << 20;
        var tile = try test_jpeg2000.oneBandTile(a, 2, 2, style, 2, 9, &budget);
        const data = try test_jpeg2000.packets(a, &blocks, 2, 2, style, 2);
        var work: u64 = 1000;
        try readPackets(a, &tile, data, &budget, &work);
        const got = tile.components[0].resolutions[0].precincts[0].bands[0].blocks;
        for (blocks, got) |want, blk| {
            const passes = want.passes[0] + want.passes[1];
            try testing.expectEqual(passes, blk.passes);
            try testing.expectEqual(want.lengths[0] + want.lengths[1], blk.data.items.len);
            if (passes > 0) try testing.expectEqual(want.zero_planes, blk.zero_planes);
            var seen: u32 = 0;
            for (blk.segments.items, 0..) |seg, i| {
                try testing.expect(seg.passes <= segmentPasses(style, i));
                seen += seg.passes;
            }
            try testing.expectEqual(passes, seen);
            for (blk.data.items, 0..) |b, i| try testing.expectEqual(@as(u8, @truncate(i * 7 + blk.rect.x0)), b);
        }
        try testing.expectEqual(990, work); // 2 packets, 4 blocks in each
    }
}

test "SOP and EPH markers around packets are skipped; data running out ends the tile" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = [_]test_jpeg2000.PacketBlock{
        .{ .layer = 0, .zero_planes = 1, .passes = .{ 1, 2 }, .lengths = .{ 4, 3 } },
    };
    var budget: usize = 1 << 20;
    var tile = try test_jpeg2000.oneBandTile(a, 1, 1, 0, 2, 9, &budget);
    tile.cod.sop = true;
    tile.cod.eph = true;
    const data = try test_jpeg2000.packetsWith(a, &blocks, 1, 1, 0, 2, true);
    var work: u64 = 1000;
    try readPackets(a, &tile, data, &budget, &work);
    const blk = &tile.components[0].resolutions[0].precincts[0].bands[0].blocks[0];
    try testing.expectEqual(3, blk.passes);
    try testing.expectEqual(7, blk.data.items.len);
    // Cut short in the second packet's body: what came is kept.
    var t2 = try test_jpeg2000.oneBandTile(a, 1, 1, 0, 2, 9, &budget);
    t2.cod.sop = true;
    t2.cod.eph = true;
    try readPackets(a, &t2, data[0 .. data.len - 1], &budget, &work);
    try testing.expectEqual(6, t2.components[0].resolutions[0].precincts[0].bands[0].blocks[0].data.items.len);
}

test "a header claiming more passes than the bit-planes allow is Malformed; work is bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 3 planes, zero planes 1: at most 3 * 2 - 2 = 4 passes.
    const blocks = [_]test_jpeg2000.PacketBlock{.{ .layer = 0, .zero_planes = 1, .passes = .{ 5, 0 }, .lengths = .{ 1, 0 } }};
    var budget: usize = 1 << 20;
    var tile = try test_jpeg2000.oneBandTile(a, 1, 1, 0, 1, 3, &budget);
    const data = try test_jpeg2000.packets(a, &blocks, 1, 1, 0, 1);
    var work: u64 = 1000;
    try testing.expectError(error.Malformed, readPackets(a, &tile, data, &budget, &work));
    var ok = try test_jpeg2000.oneBandTile(a, 1, 1, 0, 1, 3, &budget);
    const fine = try test_jpeg2000.packets(a, &.{.{ .layer = 0, .zero_planes = 1, .passes = .{ 4, 0 }, .lengths = .{ 1, 0 } }}, 1, 1, 0, 1);
    var none: u64 = 0;
    try testing.expectError(error.TooLarge, readPackets(a, &ok, fine, &budget, &none));
}

test "every packet takes work, an empty one too: a run of empty packets over 1x1 precincts ends TooLarge" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try test_jpeg2000.orderStream(a, .rlcp);
    c.main.cod.?.layers = 50;
    c.main.cod.?.coding.levels = 0;
    c.main.cod.?.coding.precincts = @splat(0);
    c.main.coc[1] = null;
    c.components = c.components[0..1];
    var budget: usize = 1 << 26;
    var tile = try build(a, &c, &c.tiles[0], &budget);
    // 32 x 20 precincts of one sample, 50 layers: 32,000 empty packets.
    try testing.expectEqual(32 * 20, tile.components[0].resolutions[0].precincts.len);
    const data = try a.alloc(u8, 32 * 20 * 50);
    @memset(data, 0);
    var work: u64 = 1000;
    try testing.expectError(error.TooLarge, readPackets(a, &tile, data, &budget, &work));
    var enough: u64 = 32 * 20 * 50;
    try readPackets(a, &tile, data, &budget, &enough);
}

test "#800 review: what a code-block's data and segments grow into is charged" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var counting = std.testing.FailingAllocator.init(arena.allocator(), .{});
    const a = counting.allocator();
    // Termall: a segment a pass, each layer's bytes added to the last.
    const style = codestream.Style.termall;
    const blocks = [_]test_jpeg2000.PacketBlock{.{ .layer = 0, .zero_planes = 1, .passes = .{ 3, 4 }, .lengths = .{ 7, 9 } }};
    const data = try test_jpeg2000.packets(arena.allocator(), &blocks, 1, 1, style, 2);
    var budget: usize = 1 << 20;
    var tile = try test_jpeg2000.oneBandTile(arena.allocator(), 1, 1, style, 2, 8, &budget);
    const start = budget;
    var work: u64 = 1000;
    try readPackets(a, &tile, data, &budget, &work);
    const blk = tile.components[0].resolutions[0].precincts[0].bands[0].blocks[0];
    try testing.expectEqual(7, blk.segments.items.len);
    try testing.expectEqual(16, blk.data.items.len);
    try testing.expect(counting.allocated_bytes <= start - budget);
}

test "packet order: the sorted precincts give the spec's grid walk in all five progressions" {
    // Two components, the second subsampled 2x1; 3 resolutions; small
    // precincts; an odd tile origin.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    inline for (.{ .lrcp, .rlcp, .rpcl, .pcrl, .cprl }) |prog| {
        var budget: usize = 1 << 22;
        const c = try test_jpeg2000.orderStream(a, prog);
        const tile = try build(a, &c, &c.tiles[0], &budget);
        const order: Order = try .init(a, &tile, &budget);
        const want = try test_jpeg2000.specOrder(a, &c, &tile);
        var n: u64 = 0;
        while (order.at(n)) |id| : (n += 1) {
            try testing.expect(n < want.len);
            try testing.expectEqual(want[@intCast(n)], id);
        }
        try testing.expectEqual(want.len, n);
        try testing.expect(n > 20);
    }
}
