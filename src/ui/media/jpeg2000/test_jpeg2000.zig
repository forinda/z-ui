// SPDX-License-Identifier: MIT

//! Test-only: writes the pieces of JPEG 2000 codestreams from the spec,
//! apart from the decoder, so its tests check one against the other:
//! packet header bits with their stuffing, tag trees, packets of
//! code-blocks over layers, the spec's packet order walked over the
//! reference grid as B.12 writes it, a tier-1 encoder for every
//! code-block style, and whole one-tile codestreams.
//!
//! Spec: ITU-T T.800 (11/2015) B.10, B.12, Annex D (the encoder's side of
//! each pass), C.2 (the MQ encoder, `media/test_mq.zig`).

const std = @import("std");
const codestream = @import("codestream.zig");
const tier2 = @import("tier2.zig");

/// Header bits (B.10.1): after a 0xFF byte, a byte of 7 bits.
pub const BitWriter = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    cur: u8 = 0,
    n: u4 = 0,
    cap: u4 = 8,

    pub fn put(w: *BitWriter, bit: u1) !void {
        w.cur = w.cur << 1 | bit;
        w.n += 1;
        if (w.n == w.cap) {
            try w.out.append(w.gpa, w.cur);
            w.cap = if (w.cur == 0xff) 7 else 8;
            w.cur = 0;
            w.n = 0;
        }
    }

    pub fn putBits(w: *BitWriter, v: u64, n: u6) !void {
        var i = n;
        while (i > 0) {
            i -= 1;
            try w.put(@intCast(v >> i & 1));
        }
    }

    /// Pads to a byte, and stuffs a 0 after a final 0xFF.
    pub fn flush(w: *BitWriter) !void {
        if (w.n > 0) {
            try w.out.append(w.gpa, w.cur << @intCast(w.cap - w.n));
            w.cur = 0;
            w.n = 0;
        }
        if (w.out.items.len > 0 and w.out.items[w.out.items.len - 1] == 0xff) try w.out.append(w.gpa, 0);
        w.cap = 8;
    }
};

/// A tag tree encoder (B.10.2), each node's value known once sent.
pub const TagTreeEncoder = struct {
    w: u32,
    h: u32,
    levels: std.ArrayList([]Node) = .empty,

    const Node = struct { value: u32, low: u32 = 0, known: bool = false };

    pub fn init(gpa: std.mem.Allocator, w: u32, h: u32, values: []const u32) !TagTreeEncoder {
        var t: TagTreeEncoder = .{ .w = w, .h = h };
        var lw = w;
        var lh = h;
        var level = try gpa.alloc(Node, w * h);
        for (level, values) |*n, v| n.* = .{ .value = v };
        try t.levels.append(gpa, level);
        while (lw > 1 or lh > 1) {
            const nw = (lw + 1) / 2;
            const nh = (lh + 1) / 2;
            const up = try gpa.alloc(Node, nw * nh);
            for (up, 0..) |*n, i| {
                const x = i % nw;
                const y = i / nw;
                var m: u32 = std.math.maxInt(u32);
                for (0..2) |dy| for (0..2) |dx| {
                    const cx = 2 * x + dx;
                    const cy = 2 * y + dy;
                    if (cx < lw and cy < lh) m = @min(m, level[cy * lw + cx].value);
                };
                n.* = .{ .value = m };
            }
            try t.levels.append(gpa, up);
            level = up;
            lw = nw;
            lh = nh;
        }
        return t;
    }

    pub fn deinit(t: *TagTreeEncoder, gpa: std.mem.Allocator) void {
        for (t.levels.items) |l| gpa.free(l);
        t.levels.deinit(gpa);
    }

    /// Sends what tells whether leaf (x, y) is below `threshold`.
    pub fn encode(t: *TagTreeEncoder, bits: *BitWriter, x: u32, y: u32, threshold: u32) !void {
        var low: u32 = 0;
        var i = t.levels.items.len;
        var lw = t.w;
        var widths: [40]u32 = undefined;
        for (0..t.levels.items.len) |k| {
            widths[k] = lw;
            lw = (lw + 1) / 2;
        }
        while (i > 0) {
            i -= 1;
            const s: u5 = @intCast(i);
            const node = &t.levels.items[i][(y >> s) * widths[i] + (x >> s)];
            if (low > node.low) node.low = low else low = node.low;
            while (low < threshold) {
                if (low >= node.value) {
                    if (!node.known) {
                        try bits.put(1);
                        node.known = true;
                    }
                    break;
                }
                try bits.put(0);
                low += 1;
            }
            node.low = low;
        }
    }
};

/// A leaf asked at a threshold.
pub const Ask = struct { x: u32, y: u32, threshold: u32 };

/// The bits a decoder reads for `asks`, in order. Caller frees.
pub fn tagTreeBits(gpa: std.mem.Allocator, w: u32, h: u32, values: []const u32, asks: []const Ask) ![]u8 {
    var t: TagTreeEncoder = try .init(gpa, w, h, values);
    defer t.deinit(gpa);
    var bits: BitWriter = .{ .gpa = gpa };
    errdefer bits.out.deinit(gpa);
    for (asks) |ask| try t.encode(&bits, ask.x, ask.y, ask.threshold);
    try bits.flush();
    return bits.out.toOwnedSlice(gpa);
}

/// A code-block as packets carry it over two layers.
pub const PacketBlock = struct {
    /// The layer it's first in (past the last: never).
    layer: u32,
    zero_planes: u32,
    passes: [2]u8,
    /// Its bytes in each layer, shared out over the segments it adds to.
    lengths: [2]u32,
};

/// A tile of one component at one resolution, one precinct of `cw` x
/// `ch` 4x4 code-blocks in its LL band of `planes` bit-planes.
pub fn oneBandTile(a: std.mem.Allocator, cw: u32, ch: u32, style: u8, layers: u16, planes: u5, budget: *usize) !tier2.Tile {
    var q: codestream.Quant = .{ .style = 0, .guard = 1, .steps = @splat(0), .count = 1 };
    q.steps[0] = @as(u16, planes) << 11;
    const coding: codestream.Coding = .{ .levels = 0, .cbw = 2, .cbh = 2, .style = style, .reversible = true, .precincts = @splat(0xff) };
    const comps = try a.dupe(codestream.Component, &.{.{ .bits = 8, .signed = false, .dx = 1, .dy = 1 }});
    const tiles = try a.alloc(codestream.Tile, 1);
    tiles[0] = .{ .index = 0 };
    const c: codestream.Codestream = .{
        .image = .{ .x0 = 0, .y0 = 0, .x1 = cw * 4, .y1 = ch * 4 },
        .tx0 = 0,
        .ty0 = 0,
        .tw = cw * 4,
        .th = ch * 4,
        .tiles_x = 1,
        .tiles_y = 1,
        .components = comps,
        .main = .{ .cod = .{ .sop = false, .eph = false, .progression = .lrcp, .layers = layers, .mct = false, .coding = coding }, .qcd = q },
        .tiles = tiles,
    };
    return tier2.build(a, &c, &tiles[0], budget);
}

/// The packets of `blocks` (a `cw` x `ch` grid, one precinct) over
/// `layers` layers, each block's bytes counting up from its x.
pub fn packets(a: std.mem.Allocator, blocks: []const PacketBlock, cw: u32, ch: u32, style: u8, layers: u16) ![]u8 {
    return packetsWith(a, blocks, cw, ch, style, layers, false);
}

/// `packets`, with SOP before each and EPH after each header when
/// `markers`.
pub fn packetsWith(a: std.mem.Allocator, blocks: []const PacketBlock, cw: u32, ch: u32, style: u8, layers: u16, markers: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    const firsts = try a.alloc(u32, blocks.len);
    const zeros = try a.alloc(u32, blocks.len);
    for (blocks, firsts, zeros) |b, *f, *z| {
        f.* = b.layer;
        z.* = b.zero_planes;
    }
    var incl: TagTreeEncoder = try .init(a, cw, ch, firsts);
    var zero: TagTreeEncoder = try .init(a, cw, ch, zeros);
    const State = struct { lblock: u32 = 3, segs: u32 = 0, room: u32 = 0, sent: u32 = 0 };
    const states = try a.alloc(State, blocks.len);
    @memset(states, .{});
    for (0..layers) |l| {
        if (markers) try out.appendSlice(a, &.{ 0xff, 0x91, 0, 4, 0, @intCast(l) });
        var bits: BitWriter = .{ .gpa = a };
        var any = false;
        for (blocks) |b| any = any or (b.layer <= l and b.passes[l] > 0);
        try bits.put(@intFromBool(any));
        // Each block's pieces this layer: passes and bytes.
        var pieces: std.ArrayList(struct { passes: u32, len: u32 }) = .empty;
        const counts = try a.alloc(u32, blocks.len);
        for (blocks, states, counts, 0..) |b, *st, *count, i| {
            count.* = 0;
            if (!any) continue;
            const x: u32 = @intCast(i % cw);
            const y: u32 = @intCast(i / cw);
            if (b.layer >= l) {
                try incl.encode(&bits, x, y, @intCast(l + 1));
            } else try bits.put(@intFromBool(b.passes[l] > 0));
            if (b.layer > l or b.passes[l] == 0) continue;
            if (b.layer == l) {
                var t: u32 = 1;
                while (true) : (t += 1) {
                    try zero.encode(&bits, x, y, t);
                    if (b.zero_planes < t) break;
                }
            }
            const n = b.passes[l];
            try putPasses(&bits, n);
            // Share the passes out over segments, then the bytes.
            const start = pieces.items.len;
            var left: u32 = n;
            while (left > 0) {
                if (st.room == 0) {
                    st.segs += 1;
                    st.room = tier2.segmentPasses(style, st.segs - 1);
                }
                const take = @min(st.room, left);
                try pieces.append(a, .{ .passes = take, .len = 0 });
                st.room -= take;
                left -= take;
            }
            const k: u32 = @intCast(pieces.items.len - start);
            for (pieces.items[start..], 0..) |*p, j| p.len = b.lengths[l] / k + if (j == k - 1) b.lengths[l] % k else 0;
            var need = st.lblock;
            for (pieces.items[start..]) |p| {
                const len_bits: u32 = if (p.len == 0) 1 else 32 - @clz(p.len);
                need = @max(need, len_bits -| std.math.log2_int(u32, p.passes));
            }
            for (st.lblock..need) |_| try bits.put(1);
            try bits.put(0);
            st.lblock = need;
            for (pieces.items[start..]) |p| try bits.putBits(p.len, @intCast(st.lblock + std.math.log2_int(u32, p.passes)));
            count.* = k;
        }
        try bits.flush();
        try out.appendSlice(a, bits.out.items);
        if (markers) try out.appendSlice(a, &.{ 0xff, 0x92 });
        var next: usize = 0;
        for (blocks, states, counts, 0..) |_, *st, count, i| {
            for (pieces.items[next..][0..count]) |p| for (0..p.len) |_| {
                const bx: u32 = @intCast(i % cw * 4);
                try out.append(a, @truncate(st.sent * 7 + bx));
                st.sent += 1;
            };
            next += count;
        }
    }
    return out.items;
}

/// Table B.4's codes.
pub fn putPasses(bits: *BitWriter, n: u32) !void {
    switch (n) {
        1 => try bits.put(0),
        2 => try bits.putBits(0b10, 2),
        3...5 => try bits.putBits(0b1100 | (n - 3), 4),
        6...36 => try bits.putBits(0b1111 << 5 | (n - 6), 9),
        else => try bits.putBits(0b1111_11111 << 7 | (n - 37), 16),
    }
}

/// A codestream struct (not bytes) for the packet order test: two
/// components, the second subsampled 2x1, 2 levels, small precincts,
/// an odd image origin, two layers.
pub fn orderStream(a: std.mem.Allocator, prog: codestream.Progression) !codestream.Codestream {
    var q: codestream.Quant = .{ .style = 1, .guard = 2, .steps = @splat(0), .count = 1 };
    q.steps[0] = 8 << 11;
    var precincts: [codestream.max_levels + 1]u8 = @splat(0xff);
    precincts[0] = 0x11;
    precincts[1] = 0x22;
    precincts[2] = 0x32;
    const coding: codestream.Coding = .{ .levels = 2, .cbw = 2, .cbh = 2, .style = 0, .reversible = true, .precincts = precincts };
    var second = coding;
    second.precincts[2] = 0x23;
    second.precincts[1] = 0x12;
    const comps = try a.dupe(codestream.Component, &.{ .{ .bits = 8, .signed = false, .dx = 1, .dy = 1 }, .{ .bits = 8, .signed = false, .dx = 2, .dy = 1 } });
    const tiles = try a.alloc(codestream.Tile, 1);
    tiles[0] = .{ .index = 0 };
    var main: codestream.Defaults = .{ .cod = .{ .sop = false, .eph = false, .progression = prog, .layers = 2, .mct = false, .coding = coding }, .qcd = q };
    main.coc[1] = second;
    return .{
        .image = .{ .x0 = 5, .y0 = 1, .x1 = 37, .y1 = 21 },
        .tx0 = 0,
        .ty0 = 0,
        .tw = 40,
        .th = 24,
        .tiles_x = 1,
        .tiles_y = 1,
        .components = comps,
        .main = main,
        .tiles = tiles,
    };
}

/// The packet order as B.12 writes it: nested loops, the position
/// orders over every point of the tile on the reference grid.
pub fn specOrder(a: std.mem.Allocator, c: *const codestream.Codestream, tile: *const tier2.Tile) ![]tier2.PacketId {
    var out: std.ArrayList(tier2.PacketId) = .empty;
    const layers = tile.cod.layers;
    var max_r: u8 = 0;
    for (tile.components) |tc| max_r = @max(max_r, tc.coding.levels);
    const rect = tile.rect;
    const Walk = struct {
        c: *const codestream.Codestream,
        tile: *const tier2.Tile,
        /// The precinct of (comp, r) at reference point (x, y), if
        /// B.12.1.3's conditions put one there.
        fn at(w: @This(), comp: usize, r: u8, x: u32, y: u32) ?u32 {
            const tc = w.tile.components[comp];
            if (r > tc.coding.levels) return null;
            const res = tc.resolutions[r];
            if (res.pw == 0 or res.ph == 0) return null;
            const ppx: u6 = @intCast(tc.coding.precincts[r] & 0xf);
            const ppy: u6 = @intCast(tc.coding.precincts[r] >> 4);
            const s: u6 = @intCast(tc.coding.levels - r);
            const dx: u64 = w.c.components[comp].dx;
            const dy: u64 = w.c.components[comp].dy;
            const okx = x % (dx << (ppx + s)) == 0 or (x == w.tile.rect.x0 and (@as(u64, res.rect.x0) << s) % (@as(u64, 1) << (ppx + s)) != 0);
            const oky = y % (dy << (ppy + s)) == 0 or (y == w.tile.rect.y0 and (@as(u64, res.rect.y0) << s) % (@as(u64, 1) << (ppy + s)) != 0);
            if (!okx or !oky) return null;
            const kx = (std.math.divCeil(u64, x, dx << s) catch unreachable) >> ppx;
            const ky = (std.math.divCeil(u64, y, dy << s) catch unreachable) >> ppy;
            const i = kx - (@as(u64, res.rect.x0) >> ppx);
            const j = ky - (@as(u64, res.rect.y0) >> ppy);
            return @intCast(j * res.pw + i);
        }
    };
    const walk: Walk = .{ .c = c, .tile = tile };
    const nc = tile.components.len;
    switch (tile.cod.progression) {
        .lrcp => for (0..layers) |l| for (0..max_r + 1) |r| for (0..nc) |comp| {
            if (r > tile.components[comp].coding.levels) continue;
            for (0..tile.components[comp].resolutions[r].precincts.len) |p| try out.append(a, .{ .c = @intCast(comp), .r = @intCast(r), .p = @intCast(p), .l = @intCast(l) });
        },
        .rlcp => for (0..max_r + 1) |r| for (0..layers) |l| for (0..nc) |comp| {
            if (r > tile.components[comp].coding.levels) continue;
            for (0..tile.components[comp].resolutions[r].precincts.len) |p| try out.append(a, .{ .c = @intCast(comp), .r = @intCast(r), .p = @intCast(p), .l = @intCast(l) });
        },
        .rpcl => for (0..max_r + 1) |r| for (rect.y0..rect.y1) |y| for (rect.x0..rect.x1) |x| for (0..nc) |comp| {
            if (walk.at(comp, @intCast(r), @intCast(x), @intCast(y))) |p| for (0..layers) |l| try out.append(a, .{ .c = @intCast(comp), .r = @intCast(r), .p = p, .l = @intCast(l) });
        },
        .pcrl => for (rect.y0..rect.y1) |y| for (rect.x0..rect.x1) |x| for (0..nc) |comp| for (0..max_r + 1) |r| {
            if (walk.at(comp, @intCast(r), @intCast(x), @intCast(y))) |p| for (0..layers) |l| try out.append(a, .{ .c = @intCast(comp), .r = @intCast(r), .p = p, .l = @intCast(l) });
        },
        .cprl => for (0..nc) |comp| for (rect.y0..rect.y1) |y| for (rect.x0..rect.x1) |x| for (0..max_r + 1) |r| {
            if (walk.at(comp, @intCast(r), @intCast(x), @intCast(y))) |p| for (0..layers) |l| try out.append(a, .{ .c = @intCast(comp), .r = @intCast(r), .p = p, .l = @intCast(l) });
        },
    }
    return out.items;
}

const MqEncoder = @import("../test_mq.zig").MqEncoder;
const Style = codestream.Style;
const Orientation = codestream.Orientation;

/// Random coefficients: a third zero, the rest of random lengths below
/// 2^`bits`, either sign. Caller frees.
pub fn randomCoefficients(gpa: std.mem.Allocator, rand: std.Random, n: usize, bits: u5) ![]i32 {
    const out = try gpa.alloc(i32, n);
    for (out) |*c| {
        if (rand.uintLessThan(u8, 3) == 0) {
            c.* = 0;
            continue;
        }
        const len = rand.intRangeAtMost(u5, 1, bits);
        const m = rand.int(u32) & ((@as(u32, 1) << len) - 1);
        c.* = if (rand.boolean()) -@as(i32, @intCast(m)) else @intCast(m);
    }
    out[0] = (@as(i32, 1) << bits) - 1; // the top plane used
    return out;
}

/// A code-block coded by `encodeBlock`, and what its decode must give.
pub const Coded = struct {
    data: []u8,
    segments: []tier2.Segment,
    zero_planes: u8,
    passes: u8,
    /// Each coefficient as the decoder reconstructs it after those
    /// passes: twice its interval's midpoint, signed.
    want: []i64,

    pub fn deinit(c: Coded, gpa: std.mem.Allocator) void {
        gpa.free(c.data);
        gpa.free(c.segments);
        gpa.free(c.want);
    }
};

/// Tier-1 codes `coefs` (`w` x `h`, row by row) in a band of `planes`
/// bit-planes with code-block `style`, all passes or the first
/// `max_passes`.
pub fn encodeBlock(gpa: std.mem.Allocator, coefs: []const i32, w: u32, h: u32, planes: u8, o: Orientation, style: u8, max_passes: ?u32) !Coded {
    return encodeBlockWith(gpa, coefs, w, h, planes, o, style, max_passes, null);
}

/// `encodeBlock`, writing the segmentation symbol after pass
/// `bad_symbol_after` (a cleanup) wrong.
pub fn encodeBlockWith(gpa: std.mem.Allocator, coefs: []const i32, w: u32, h: u32, planes: u8, o: Orientation, style: u8, max_passes: ?u32, bad_symbol_after: ?u32) !Coded {
    var e: BlockEncoder = try .init(gpa, coefs, w, h, o, style);
    defer e.deinit();
    var top: u32 = 0;
    for (coefs) |c| top = @max(top, @abs(c));
    const nbits: u8 = @intCast(32 - @clz(top));
    std.debug.assert(nbits <= planes);
    const total: u32 = if (nbits == 0) 0 else 3 * @as(u32, nbits) - 2;
    const k = @min(total, max_passes orelse total);
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(gpa);
    var segs: std.ArrayList(tier2.Segment) = .empty;
    errdefer segs.deinit(gpa);
    var p: i32 = @as(i32, nbits) - 1;
    var i: u32 = 0;
    while (i < k) {
        // This segment's passes (Table D.9).
        var n: u32 = 1;
        if (style & Style.termall == 0) {
            if (style & Style.bypass == 0) n = k else if (i < 10) n = @min(10, k) - i else n = if (i % 3 == 1) @min(2, k - i) else 1;
        }
        const raw = style & Style.bypass != 0 and i >= 10 and i % 3 != 0;
        if (raw) e.coder = .{ .raw = .{ .gpa = gpa } } else e.coder = .{ .mq = try .init(gpa) };
        for (0..n) |_| {
            const pl: u5 = @intCast(p);
            switch (i % 3) {
                1 => try e.significance(pl),
                2 => try e.refinement(pl),
                else => {
                    try e.cleanup(pl);
                    p -= 1;
                    if (style & Style.segmentation != 0) {
                        const sym: u4 = if (bad_symbol_after != null and bad_symbol_after.? == i + 1) 0x5 else 0xa;
                        for (0..4) |b| try e.code(&e.cx[18], @intCast(sym >> @intCast(3 - b) & 1));
                    }
                },
            }
            if (style & Style.reset != 0) e.resetContexts();
            i += 1;
        }
        const bytes = switch (e.coder) {
            .mq => |*m| try m.finishSegment(),
            .raw => |*r| blk: {
                try r.flush();
                break :blk try r.out.toOwnedSlice(gpa);
            },
            .none => unreachable,
        };
        defer gpa.free(bytes);
        try data.appendSlice(gpa, bytes);
        try segs.append(gpa, .{ .len = @intCast(bytes.len), .passes = @intCast(n) });
    }
    const want = try gpa.alloc(i64, coefs.len);
    for (want, coefs, e.low, e.sig) |*v, c, low, s| {
        if (!s) {
            v.* = 0;
            continue;
        }
        const m: i64 = @abs(c);
        const one = @as(i64, 1) << @intCast(low);
        const d = 2 * (m & ~(one - 1)) + one;
        v.* = if (c < 0) -d else d;
    }
    return .{ .data = try data.toOwnedSlice(gpa), .segments = try segs.toOwnedSlice(gpa), .zero_planes = planes - nbits, .passes = @intCast(k), .want = want };
}

/// The encoder's side of each pass, written from D.3 to D.5 and the
/// tables as the spec prints them.
const BlockEncoder = struct {
    gpa: std.mem.Allocator,
    coefs: []const i32,
    w: u32,
    h: u32,
    o: Orientation,
    causal: bool,
    sig: []bool,
    visited: []bool,
    refined: []bool,
    /// The lowest plane each significant coefficient was coded at.
    low: []u8,
    cx: [19]u8 = undefined,
    coder: union(enum) { none, mq: MqEncoder, raw: BitWriter } = .none,

    fn init(gpa: std.mem.Allocator, coefs: []const i32, w: u32, h: u32, o: Orientation, style: u8) !BlockEncoder {
        const n = coefs.len;
        var e: BlockEncoder = .{
            .gpa = gpa,
            .coefs = coefs,
            .w = w,
            .h = h,
            .o = o,
            .causal = style & Style.causal != 0,
            .sig = try gpa.alloc(bool, n),
            .visited = try gpa.alloc(bool, n),
            .refined = try gpa.alloc(bool, n),
            .low = try gpa.alloc(u8, n),
        };
        @memset(e.sig, false);
        @memset(e.visited, false);
        @memset(e.refined, false);
        @memset(e.low, 0);
        e.resetContexts();
        return e;
    }

    fn deinit(e: *BlockEncoder) void {
        e.gpa.free(e.sig);
        e.gpa.free(e.visited);
        e.gpa.free(e.refined);
        e.gpa.free(e.low);
    }

    /// Table D.7's initial states.
    fn resetContexts(e: *BlockEncoder) void {
        for (&e.cx, 0..) |*c, i| c.* = switch (i) {
            0 => 4 << 1,
            17 => 3 << 1,
            18 => 46 << 1,
            else => 0,
        };
    }

    fn code(e: *BlockEncoder, cx: *u8, bit: u1) !void {
        switch (e.coder) {
            .mq => |*m| try m.bit(cx, bit),
            .raw => |*r| try r.put(bit),
            .none => unreachable,
        }
    }

    /// Whether neighbour (x + dx, y + dy) counts as significant, and its
    /// sign: outside the block, or the next stripe in causal mode, not.
    fn neighbour(e: *const BlockEncoder, x: u32, y: u32, dx: i32, dy: i32) ?bool {
        const nx = @as(i64, x) + dx;
        const ny = @as(i64, y) + dy;
        if (nx < 0 or ny < 0 or nx >= e.w or ny >= e.h) return null;
        if (e.causal and dy == 1 and y % 4 == 3) return null;
        const i: usize = @intCast(ny * e.w + nx);
        if (!e.sig[i]) return null;
        return e.coefs[i] < 0;
    }

    fn count(e: *const BlockEncoder, x: u32, y: u32, offsets: []const [2]i32) u32 {
        var n: u32 = 0;
        for (offsets) |off| n += @intFromBool(e.neighbour(x, y, off[0], off[1]) != null);
        return n;
    }

    fn zeroContext(e: *const BlockEncoder, x: u32, y: u32) usize {
        var hh = e.count(x, y, &.{ .{ -1, 0 }, .{ 1, 0 } });
        var vv = e.count(x, y, &.{ .{ 0, -1 }, .{ 0, 1 } });
        const dd = e.count(x, y, &.{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } });
        if (e.o == .hh) {
            const hv = hh + vv;
            if (dd >= 3) return 8;
            if (dd == 2) return if (hv >= 1) 7 else 6;
            if (dd == 1) return if (hv >= 2) 5 else if (hv == 1) 4 else 3;
            return if (hv >= 2) 2 else if (hv == 1) 1 else 0;
        }
        if (e.o == .hl) std.mem.swap(u32, &hh, &vv);
        if (hh == 2) return 8;
        if (hh == 1 and vv >= 1) return 7;
        if (hh == 1 and dd >= 1) return 6;
        if (hh == 1) return 5;
        if (vv == 2) return 4;
        if (vv == 1) return 3;
        if (dd >= 2) return 2;
        return dd;
    }

    fn quiet(e: *const BlockEncoder, x: u32, y: u32) bool {
        return e.count(x, y, &.{ .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 }, .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } }) == 0;
    }

    /// Table D.2's contribution of two neighbours, -1 to 1.
    fn signs(e: *const BlockEncoder, x: u32, y: u32, a: [2]i32, b: [2]i32) i32 {
        var s: i32 = 0;
        for ([_][2]i32{ a, b }) |off| if (e.neighbour(x, y, off[0], off[1])) |neg| {
            s += if (neg) -1 else 1;
        };
        return std.math.clamp(s, -1, 1);
    }

    /// Table D.3: [horizontal + 1][vertical + 1] → context, XOR bit.
    const sign_table = [3][3][2]u8{
        .{ .{ 13, 1 }, .{ 12, 1 }, .{ 11, 1 } },
        .{ .{ 10, 1 }, .{ 9, 0 }, .{ 10, 0 } },
        .{ .{ 11, 0 }, .{ 12, 0 }, .{ 13, 0 } },
    };

    fn codeSign(e: *BlockEncoder, x: u32, y: u32, p: u5) !void {
        const i = y * e.w + x;
        const neg: u1 = @intFromBool(e.coefs[i] < 0);
        if (e.coder == .raw) try e.code(undefined, neg) else {
            const hs = e.signs(x, y, .{ -1, 0 }, .{ 1, 0 });
            const vs = e.signs(x, y, .{ 0, -1 }, .{ 0, 1 });
            const entry = sign_table[@intCast(hs + 1)][@intCast(vs + 1)];
            try e.code(&e.cx[entry[0]], neg ^ @as(u1, @intCast(entry[1])));
        }
        e.sig[i] = true;
        e.low[i] = p;
    }

    fn bitOf(e: *const BlockEncoder, i: usize, p: u5) u1 {
        return @intCast(@abs(e.coefs[i]) >> p & 1);
    }

    fn significance(e: *BlockEncoder, p: u5) !void {
        var y0: u32 = 0;
        while (y0 < e.h) : (y0 += 4) for (0..e.w) |xs| for (y0..@min(y0 + 4, e.h)) |ys| {
            const x: u32 = @intCast(xs);
            const y: u32 = @intCast(ys);
            const i = y * e.w + x;
            if (e.sig[i] or e.quiet(x, y)) continue;
            e.visited[i] = true;
            const bit = e.bitOf(i, p);
            if (e.coder == .raw) try e.code(undefined, bit) else try e.code(&e.cx[e.zeroContext(x, y)], bit);
            if (bit == 1) try e.codeSign(x, y, p);
        };
    }

    fn refinement(e: *BlockEncoder, p: u5) !void {
        var y0: u32 = 0;
        while (y0 < e.h) : (y0 += 4) for (0..e.w) |xs| for (y0..@min(y0 + 4, e.h)) |ys| {
            const x: u32 = @intCast(xs);
            const y: u32 = @intCast(ys);
            const i = y * e.w + x;
            if (!e.sig[i] or e.visited[i]) continue;
            const ctx: usize = if (e.refined[i]) 16 else if (e.quiet(x, y)) 14 else 15;
            if (e.coder == .raw) try e.code(undefined, e.bitOf(i, p)) else try e.code(&e.cx[ctx], e.bitOf(i, p));
            e.refined[i] = true;
            e.low[i] = p;
        };
    }

    fn cleanup(e: *BlockEncoder, p: u5) !void {
        var y0: u32 = 0;
        while (y0 < e.h) : (y0 += 4) {
            for (0..e.w) |xs| {
                const x: u32 = @intCast(xs);
                var y = y0;
                const end = @min(y0 + 4, e.h);
                var run = end - y0 == 4;
                if (run) for (y0..end) |ys| {
                    const i = ys * e.w + x;
                    if (e.sig[i] or e.visited[i] or !e.quiet(x, @intCast(ys))) run = false;
                };
                if (run) {
                    var first: ?u32 = null;
                    for (0..4) |r| if (first == null and e.bitOf((y0 + r) * e.w + x, p) == 1) {
                        first = @intCast(r);
                    };
                    try e.code(&e.cx[17], @intFromBool(first != null));
                    if (first == null) continue;
                    try e.code(&e.cx[18], @intCast(first.? >> 1));
                    try e.code(&e.cx[18], @intCast(first.? & 1));
                    y = y0 + first.?;
                    try e.codeSign(x, y, p);
                    y += 1;
                }
                while (y < end) : (y += 1) {
                    const i = y * e.w + x;
                    if (e.sig[i] or e.visited[i]) continue;
                    const bit = e.bitOf(i, p);
                    try e.code(&e.cx[e.zeroContext(x, y)], bit);
                    if (bit == 1) try e.codeSign(x, y, p);
                }
            }
        }
        @memset(e.visited, false);
    }
};

/// A one-tile, one-component, 8-bit lossless codestream with no wavelet
/// levels: `samples` (`w` x `h`, `w` and `h` multiples of 16) as 16x16
/// code-blocks of `style` in one layer, one precinct. Caller frees.
pub fn styleStream(gpa: std.mem.Allocator, samples: []const u8, w: u32, h: u32, style: u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cw = w / 16;
    const ch = h / 16;
    const planes = 9; // guard 2, exponent 8: Mb = 9
    var coded = try a.alloc(Coded, cw * ch);
    for (0..cw * ch) |b| {
        var coefs: [256]i32 = undefined;
        const bx = b % cw * 16;
        const by = b / cw * 16;
        for (0..256) |i| coefs[i] = @as(i32, samples[(by + i / 16) * w + bx + i % 16]) - 128;
        coded[b] = try encodeBlock(a, &coefs, 16, 16, planes, .ll, style, null);
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\xff\x4f\xff\x51\x00\x29\x00\x00");
    for ([_]u32{ w, h, 0, 0, w, h, 0, 0 }) |v| try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    try out.appendSlice(a, "\x00\x01\x07\x01\x01");
    try out.appendSlice(a, &.{ 0xff, 0x52, 0, 12, 0, 0, 0, 1, 0, 0, 2, 2, style, 1 });
    try out.appendSlice(a, &.{ 0xff, 0x5c, 0, 4, 0x40, 8 << 3 });
    // The packet: every block in layer 0.
    var bits: BitWriter = .{ .gpa = a };
    try bits.put(1);
    const firsts = try a.alloc(u32, cw * ch);
    const zeros = try a.alloc(u32, cw * ch);
    for (coded, firsts, zeros) |c, *f, *z| {
        f.* = if (c.passes == 0) 1 else 0;
        z.* = c.zero_planes;
    }
    var incl: TagTreeEncoder = try .init(a, cw, ch, firsts);
    var zero: TagTreeEncoder = try .init(a, cw, ch, zeros);
    for (coded, 0..) |c, i| {
        const x: u32 = @intCast(i % cw);
        const y: u32 = @intCast(i / cw);
        try incl.encode(&bits, x, y, 1);
        if (c.passes == 0) continue;
        var t: u32 = 1;
        while (true) : (t += 1) {
            try zero.encode(&bits, x, y, t);
            if (c.zero_planes < t) break;
        }
        try putPasses(&bits, c.passes);
        var lblock: u32 = 3;
        for (c.segments) |s| {
            const len_bits: u32 = if (s.len == 0) 1 else 32 - @clz(s.len);
            lblock = @max(lblock, len_bits -| std.math.log2_int(u32, s.passes));
        }
        for (3..lblock) |_| try bits.put(1);
        try bits.put(0);
        for (c.segments) |s| try bits.putBits(s.len, @intCast(lblock + std.math.log2_int(u32, s.passes)));
    }
    try bits.flush();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, bits.out.items);
    for (coded) |c| try body.appendSlice(a, c.data);
    const psot: u32 = @intCast(14 + body.items.len);
    try out.appendSlice(a, &.{ 0xff, 0x90, 0, 10, 0, 0 });
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, psot)));
    try out.appendSlice(a, &.{ 0, 1, 0xff, 0x93 });
    try out.appendSlice(a, body.items);
    try out.appendSlice(a, "\xff\xd9");
    return gpa.dupe(u8, out.items);
}

/// The picture the style fixtures code: a gradient, edges and noise.
pub fn stylePicture(buf: *[32 * 32]u8) void {
    var seed: u32 = 2026;
    for (buf, 0..) |*p, i| {
        seed = seed *% 1103515245 +% 12345;
        const x = i % 32;
        const y = i / 32;
        const edge: u32 = if ((x / 5 + y / 3) % 2 == 0) 70 else 0;
        p.* = @intCast((x * 5 + y * 2 + edge + (seed >> 16) % 40) % 256);
    }
}

/// The code-block styles the fixtures cover, with their file names.
pub const style_fixtures = [_]struct { []const u8, u8 }{
    .{ "bypass", Style.bypass },
    .{ "reset", Style.reset },
    .{ "termall", Style.termall },
    .{ "causal", Style.causal },
    .{ "segmentation", Style.segmentation },
    .{ "bypass_termall", Style.bypass | Style.termall },
    .{ "all", 0x3f },
};
