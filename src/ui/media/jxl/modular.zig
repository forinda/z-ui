// SPDX-License-Identifier: MIT

//! JPEG XL's Modular mode (ISO/IEC 18181-1 §H): integer channels, each
//! sample predicted (14 predictors, the self-correcting weighted one
//! among them) and its residual coded in the context a meta-adaptive
//! tree picks from its neighbours; then the inverse transforms (RCT,
//! palette). Untrusted: the tree's size and depth, channel counts and
//! sizes bounded, every sample checked to fit.
//!
//! Written from J40 (Kang Seonghoon's public-domain decoder,
//! https://github.com/lifthrasiir/j40), read as a reference to the spec.
// ponytail: the squeeze transform (lossy Modular, libjxl's progressive
// modes) is `Unsupported`, as in J40; it needs a reference to check
// against before it's written.

const std = @import("std");
const bits = @import("bits.zig");
const entropy = @import("entropy.zig");

pub const Error = entropy.Error || error{Unsupported};
const Reader = bits.Reader;

/// A tree's nodes at most; the format's limit is 2^20.
pub const max_tree_nodes = 1 << 20;
/// A tree's depth at most (J40's limit; libjxl's is 2048).
pub const max_tree_depth = 2048;
/// Channels during transforms at most.
pub const max_channels = 4096;

pub const Channel = struct {
    w: u32,
    h: u32,
    /// Subsampling: -1 for meta channels (a palette).
    hshift: i8 = 0,
    vshift: i8 = 0,
    data: []i32 = &.{},

    pub fn row(c: *const Channel, y: usize) []i32 {
        return c.data[y * c.w ..][0..c.w];
    }
};

pub const Node = union(enum) {
    branch: struct { prop: u32, value: i32, left: u32, right: u32 },
    leaf: struct { ctx: u32, predictor: u4, offset: i32, multiplier: u32 },
};

pub fn unpackSigned(v: u32) i32 {
    const half: i64 = v >> 1;
    return @intCast(if (v & 1 != 0) -half - 1 else half);
}

/// A tree and the spec its leaves' contexts are coded with.
pub const Tree = struct {
    nodes: []const Node,
    spec: entropy.Spec,

    pub fn read(arena: std.mem.Allocator, r: *Reader, max_size: u32) Error!Tree {
        const tspec = try entropy.Spec.read(arena, r, 6, true);
        var code: entropy.Code = .init(&tspec);
        var nodes: std.ArrayList(Node) = .empty;
        var ctx: u32 = 0;
        var left: u32 = 1;
        var depth: u32 = 0;
        var upto: usize = 1;
        while (left > 0) {
            left -= 1;
            if (nodes.items.len == upto) {
                depth += 1;
                if (depth > max_tree_depth) return error.Unsupported;
                upto += left + 1;
            }
            const prop = try code.read(arena, r, 1, 0);
            const at: u32 = @intCast(nodes.items.len);
            if (prop > 0) {
                const value = unpackSigned(try code.read(arena, r, 0, 0));
                // Children follow in breadth-first order: their indexes.
                const l = at + left + 1;
                try nodes.append(arena, .{ .branch = .{ .prop = prop - 1, .value = value, .left = l, .right = l + 1 } });
                left += 2;
            } else {
                const pred = try code.read(arena, r, 2, 0);
                if (pred >= 14) return error.Malformed;
                const offset = unpackSigned(try code.read(arena, r, 3, 0));
                const shift = try code.read(arena, r, 4, 0);
                if (shift >= 31) return error.Malformed;
                const val = try code.read(arena, r, 5, 0);
                if ((@as(u64, val) + 1) >> @intCast(31 - shift) != 0) return error.Malformed;
                try nodes.append(arena, .{ .leaf = .{ .ctx = ctx, .predictor = @intCast(pred), .offset = offset, .multiplier = (val + 1) << @intCast(shift) } });
                ctx += 1;
            }
            if (nodes.items.len + left > max_size) return error.Unsupported;
        }
        try code.finish(r);
        return .{ .nodes = nodes.items, .spec = try entropy.Spec.read(arena, r, ctx, true) };
    }
};

pub const Wp = struct {
    p1: i64 = 16,
    p2: i64 = 10,
    p3: [5]i64 = .{ 7, 7, 7, 0, 0 },
    w: [4]i64 = .{ 13, 12, 12, 12 },

    fn read(r: *Reader) Error!Wp {
        if (try r.flag()) return .{};
        var p: Wp = .{};
        p.p1 = try r.u(5);
        p.p2 = try r.u(5);
        for (&p.p3) |*v| v.* = try r.u(5);
        for (&p.w) |*v| v.* = try r.u(4);
        return p;
    }
};

pub const Transform = union(enum) {
    rct: struct { begin: u32, type: u32 },
    palette: struct { begin: u32, num: u32, colours: u32, deltas: u32, pred: u4 },
};

/// A Modular image: its channels (sized, filled by `decodeChannels`),
/// transforms and how its samples are coded.
pub const Image = struct {
    channels: []Channel,
    nb_meta: u32 = 0,
    transforms: []const Transform = &.{},
    wp: Wp = .{},
    tree: *const Tree,
    code: entropy.Code,
    dist_mult: u32 = 0,
    /// The image's bit depth, for palette deltas and synthetic colours.
    bit_depth: u6 = 8,

    /// `ModularHeader` over channels of the sizes given (`chans`, their
    /// data unset), with the global tree when the header asks for it.
    pub fn header(arena: std.mem.Allocator, r: *Reader, chans: []const Channel, global: ?*const Tree, bit_depth: u6) Error!Image {
        const use_global = try r.flag();
        if (use_global and global == null) return error.Malformed;
        const wp = try Wp.read(r);
        const nb = try r.u32of(0, 0, 1, 0, 2, 4, 18, 8);
        var list: std.ArrayList(Channel) = .empty;
        try list.appendSlice(arena, chans);
        var nb_meta: u32 = 0;
        const transforms = try arena.alloc(Transform, nb);
        for (transforms) |*t| {
            switch (try r.u(2)) {
                0 => {
                    const begin = try r.u32of(0, 3, 8, 6, 72, 10, 1096, 13);
                    const ty = try r.u32of(6, 0, 0, 2, 2, 4, 10, 6);
                    if (ty >= 42) return error.Malformed;
                    if (@as(u64, begin) + 3 > list.items.len) return error.Malformed;
                    if (!(begin >= nb_meta or begin + 3 <= nb_meta)) return error.Malformed;
                    try sameSized(list.items[begin..][0..3]);
                    t.* = .{ .rct = .{ .begin = begin, .type = ty } };
                },
                1 => {
                    const begin = try r.u32of(0, 3, 8, 6, 72, 10, 1096, 13);
                    const num = try r.u32of(1, 0, 3, 0, 4, 0, 1, 13);
                    const colours = try r.u32of(0, 8, 256, 10, 1280, 12, 5376, 16);
                    const deltas = try r.u32of(0, 0, 1, 8, 257, 10, 1281, 16);
                    const pred = try r.u(4);
                    if (pred >= 14) return error.Malformed;
                    const end = @as(u64, begin) + num;
                    if (end > list.items.len) return error.Malformed;
                    if (begin < nb_meta) {
                        if (end > nb_meta) return error.Malformed;
                        nb_meta = nb_meta + 2 - num;
                    } else nb_meta += 1;
                    try sameSized(list.items[begin..@intCast(end)]);
                    const input = list.items[begin];
                    // [palette (meta), ...before, index, ...after]
                    try list.replaceRange(arena, begin, num, &.{input});
                    try list.insert(arena, 0, .{ .w = colours, .h = num, .hshift = -1, .vshift = -1 });
                    t.* = .{ .palette = .{ .begin = begin, .num = num, .colours = colours, .deltas = deltas, .pred = @intCast(pred) } };
                },
                2 => return error.Unsupported, // squeeze
                else => return error.Malformed,
            }
            if (list.items.len > max_channels) return error.Unsupported;
        }
        var tree: *const Tree = undefined;
        if (use_global) tree = global.? else {
            var size: u64 = 1024;
            for (list.items) |c| size += @as(u64, c.w) * c.h;
            const t = try arena.create(Tree);
            t.* = try Tree.read(arena, r, @intCast(@min(size, max_tree_nodes)));
            tree = t;
        }
        var dm: u32 = 0;
        for (list.items[nb_meta..]) |c| dm = @max(dm, c.w);
        return .{
            .channels = list.items,
            .nb_meta = nb_meta,
            .transforms = transforms,
            .wp = wp,
            .tree = tree,
            .code = .init(&tree.spec),
            .dist_mult = @min(dm, entropy.max_dist_mult),
            .bit_depth = bit_depth,
        };
    }

    /// Allocates every channel's samples, charged to `arena`.
    pub fn allocate(m: *Image, arena: std.mem.Allocator) Error!void {
        for (m.channels) |*c| {
            const n = std.math.mul(usize, c.w, c.h) catch return error.Unsupported;
            c.data = try arena.alloc(i32, n);
            @memset(c.data, 0);
        }
    }

    /// Decodes channels `from..to` of the stream (`sidx` the stream's
    /// index, a tree property), then checks the stream's end.
    pub fn decodeChannels(m: *Image, arena: std.mem.Allocator, r: *Reader, from: usize, to: usize, sidx: u32) Error!void {
        for (from..to) |i| {
            const c = &m.channels[i];
            if (c.w == 0 or c.h == 0) continue;
            try m.decodeChannel(arena, r, i, sidx);
        }
        try m.code.finish(r);
    }

    fn decodeChannel(m: *Image, arena: std.mem.Allocator, r: *Reader, ci: usize, sidx: u32) Error!void {
        const c = &m.channels[ci];
        const nodes = m.tree.nodes;
        var use_wp = false;
        for (nodes) |n| switch (n) {
            .branch => |b| use_wp = use_wp or b.prop == 15,
            .leaf => |l| use_wp = use_wp or l.predictor == 6,
        };
        var wp: WpState = if (use_wp) try .init(arena, m.wp, c.w) else .{};
        // Earlier channels of the same size, nearest first: properties 16+.
        var refs: std.ArrayList(usize) = .empty;
        var k = ci;
        while (k > 0) {
            k -= 1;
            const o = &m.channels[k];
            if (o.w == c.w and o.h == c.h and o.hshift == c.hshift and o.vshift == c.vshift) try refs.append(arena, k);
        }
        for (0..c.h) |y| {
            for (0..c.w) |x| {
                const p = neighbours(c, x, y);
                wp.before(x, y, p);
                var at: usize = 0;
                while (true) {
                    switch (nodes[at]) {
                        .branch => |b| {
                            const v = try property(m, c, refs.items, &wp, p, b.prop, ci, sidx, x, y);
                            at = if (v > b.value) b.left else b.right;
                            if (at >= nodes.len) return error.Malformed;
                        },
                        .leaf => break,
                    }
                }
                const leaf = nodes[at].leaf;
                const raw = try m.code.read(arena, r, leaf.ctx, m.dist_mult);
                const v: i64 = @as(i64, unpackSigned(raw)) * leaf.multiplier + leaf.offset + predict(leaf.predictor, &wp, p);
                if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) return error.Malformed;
                c.data[y * c.w + x] = @intCast(v);
                wp.after(x, y, v);
            }
        }
    }

    /// Undoes the transforms, last first; the channels left are the
    /// image's (meta channels gone).
    pub fn inverse(m: *Image, arena: std.mem.Allocator) Error!void {
        var list: std.ArrayList(Channel) = .fromOwnedSlice(m.channels);
        var i = m.transforms.len;
        while (i > 0) {
            i -= 1;
            switch (m.transforms[i]) {
                .rct => |t| inverseRct(list.items[t.begin..][0..3], t.type),
                .palette => |t| try inversePalette(arena, &list, t, m.wp, m.bit_depth),
            }
        }
        m.channels = list.items;
        m.nb_meta = 0;
    }
};

fn sameSized(cs: []const Channel) Error!void {
    for (cs[1..]) |c| if (c.w != cs[0].w or c.h != cs[0].h or c.hshift != cs[0].hshift or c.vshift != cs[0].vshift) return error.Malformed;
}

const Neighbours = struct { w: i64, n: i64, nw: i64, ne: i64, nn: i64, nee: i64, ww: i64, nww: i64 };

fn neighbours(c: *const Channel, x: usize, y: usize) Neighbours {
    const d = c.data;
    const s = c.w;
    const i = y * s + x;
    var p: Neighbours = undefined;
    p.w = if (x > 0) d[i - 1] else if (y > 0) d[i - s] else 0;
    p.n = if (y > 0) d[i - s] else p.w;
    p.nw = if (x > 0 and y > 0) d[i - s - 1] else p.w;
    p.ne = if (x + 1 < s and y > 0) d[i - s + 1] else p.n;
    p.nn = if (y > 1) d[i - 2 * s] else p.n;
    p.nee = if (x + 2 < s and y > 0) d[i - s + 2] else p.ne;
    p.ww = if (x > 1) d[i - 2] else p.w;
    p.nww = if (x > 1 and y > 0) d[i - s - 2] else p.ww;
    return p;
}

fn gradient(w: i64, n: i64, nw: i64) i64 {
    const lo = @min(w, n);
    const hi = @max(w, n);
    return @min(@max(lo, w + n - nw), hi);
}

/// floor(2^24 / (i + 1)).
const div_p1 = blk: {
    var t: [64]i64 = undefined;
    for (&t, 0..) |*v, i| v.* = @divFloor(1 << 24, i + 1);
    break :blk t;
};

fn floorLog2(v: u64) i64 {
    return 63 - @as(i64, @clz(v));
}

/// The weighted predictor's running errors (two rows).
const WpState = struct {
    width: usize = 0,
    params: Wp = .{},
    errors: [][5]i64 = &.{},
    pred: [5]i64 = @splat(0),
    true_w: i64 = 0,
    true_n: i64 = 0,
    true_nw: i64 = 0,
    true_ne: i64 = 0,

    fn init(arena: std.mem.Allocator, params: Wp, width: usize) Error!WpState {
        const e = try arena.alloc([5]i64, width * 2);
        @memset(e, @splat(0));
        return .{ .width = width, .params = params, .errors = e };
    }

    fn reset(s: *WpState) void {
        @memset(s.errors, @splat(0));
        s.pred = @splat(0);
        s.true_w = 0;
        s.true_n = 0;
        s.true_nw = 0;
        s.true_ne = 0;
    }

    fn before(s: *WpState, x: usize, y: usize, p: Neighbours) void {
        if (s.errors.len == 0) return;
        const zero: [5]i64 = @splat(0);
        const cur = s.errors[if (y & 1 != 0) s.width else 0..][0..s.width];
        const prev = s.errors[if (y & 1 != 0) 0 else s.width..][0..s.width];
        const ew = if (x > 0) cur[x - 1] else zero;
        const en = if (y > 0) prev[x] else zero;
        const enw = if (x > 0 and y > 0) prev[x - 1] else en;
        const ene = if (x + 1 < s.width and y > 0) prev[x + 1] else en;
        const eww = if (x > 1) cur[x - 2] else zero;
        const ew2 = if (x + 1 < s.width) zero else ew;
        s.true_w = if (x > 0) cur[x - 1][4] else 0;
        s.true_n = if (y > 0) prev[x][4] else 0;
        s.true_nw = if (x > 0 and y > 0) prev[x - 1][4] else s.true_n;
        s.true_ne = if (x + 1 < s.width and y > 0) prev[x + 1][4] else s.true_n;
        const pr = s.params;
        s.pred[0] = (p.w + p.ne - p.n) * 8;
        s.pred[1] = p.n * 8 - (((s.true_w + s.true_n + s.true_ne) * pr.p1) >> 5);
        s.pred[2] = p.w * 8 - (((s.true_w + s.true_n + s.true_nw) * pr.p2) >> 5);
        s.pred[3] = p.n * 8 - ((s.true_nw * pr.p3[0] + s.true_n * pr.p3[1] + s.true_ne * pr.p3[2] +
            (p.nn - p.n) * 8 * pr.p3[3] + (p.nw - p.w) * 8 * pr.p3[4]) >> 5);
        var w: [4]i64 = undefined;
        for (0..4) |i| {
            const sum = en[i] + ew[i] + enw[i] + eww[i] + ene[i] + ew2[i];
            const shift: u6 = @intCast(@max(floorLog2(@as(u64, @bitCast(sum)) +% 1) - 5, 0));
            w[i] = 4 + ((pr.w[i] * div_p1[@intCast(sum >> shift)]) >> shift);
        }
        const logw: u6 = @intCast(@max(floorLog2(@intCast(w[0] + w[1] + w[2] + w[3])) - 4, 0));
        var wsum: i64 = 0;
        var sum: i64 = 0;
        for (0..4) |i| {
            w[i] >>= logw;
            wsum += w[i];
            sum += s.pred[i] * w[i];
        }
        s.pred[4] = ((sum + (wsum >> 1) - 1) * div_p1[@intCast(wsum - 1)]) >> 24;
        if (((s.true_n ^ s.true_w) | (s.true_n ^ s.true_nw)) <= 0) {
            const lo = @min(p.w, p.n, p.ne) * 8;
            const hi = @max(p.w, p.n, p.ne) * 8;
            s.pred[4] = @min(@max(lo, s.pred[4]), hi);
        }
    }

    fn after(s: *WpState, x: usize, y: usize, v: i64) void {
        if (s.errors.len == 0) return;
        const e = &s.errors[(if (y & 1 != 0) s.width else 0) + x];
        for (0..4) |i| e[i] = (@as(i64, @intCast(@abs(s.pred[i] - v * 8))) + 3) >> 3;
        e[4] = s.pred[4] - v * 8;
    }
};

fn predict(pred: u4, wp: *const WpState, p: Neighbours) i64 {
    return switch (pred) {
        0 => 0,
        1 => p.w,
        2 => p.n,
        3 => @divTrunc(p.w + p.n, 2),
        4 => if (@abs(p.n - p.nw) < @abs(p.w - p.nw)) p.w else p.n,
        5 => gradient(p.w, p.n, p.nw),
        6 => (wp.pred[4] + 3) >> 3,
        7 => p.ne,
        8 => p.nw,
        9 => p.ww,
        10 => @divTrunc(p.w + p.nw, 2),
        11 => @divTrunc(p.n + p.nw, 2),
        12 => @divTrunc(p.n + p.ne, 2),
        13 => @divTrunc(6 * p.n - 2 * p.nn + 7 * p.w + p.ww + p.nee + 3 * p.ne + 8, 16),
        else => 0,
    };
}

fn property(m: *const Image, c: *const Channel, refs: []const usize, wp: *const WpState, p: Neighbours, prop: u32, ci: usize, sidx: u32, x: usize, y: usize) Error!i64 {
    return switch (prop) {
        0 => @intCast(ci),
        1 => sidx,
        2 => @intCast(y),
        3 => @intCast(x),
        4 => @intCast(@abs(p.n)),
        5 => @intCast(@abs(p.w)),
        6 => p.n,
        7 => p.w,
        8 => if (x > 0) p.w - (p.ww + p.nw - p.nww) else p.w,
        9 => p.w + p.n - p.nw,
        10 => p.w - p.nw,
        11 => p.nw - p.n,
        12 => p.n - p.ne,
        13 => p.n - p.nn,
        14 => p.w - p.ww,
        15 => blk: {
            var v = wp.true_w;
            if (@abs(v) < @abs(wp.true_n)) v = wp.true_n;
            if (@abs(v) < @abs(wp.true_nw)) v = wp.true_nw;
            if (@abs(v) < @abs(wp.true_ne)) v = wp.true_ne;
            break :blk v;
        },
        else => blk: {
            const ri = (prop - 16) / 4;
            // No earlier channel to look at: the property is 0.
            if (ri >= refs.len) break :blk 0;
            const rc = &m.channels[refs[ri]];
            const i = y * rc.w + x;
            var v: i64 = rc.data[i];
            // libjxl's order (PrecomputeReferences): |rC|, rC,
            // |rC - gradient|, rC - gradient (J40 has the magnitudes on
            // the odd ones).
            if (prop & 2 != 0) {
                const rw: i64 = if (x > 0) rc.data[i - 1] else 0;
                const rn: i64 = if (y > 0) rc.data[i - rc.w] else rw;
                const rnw: i64 = if (x > 0 and y > 0) rc.data[i - rc.w - 1] else rw;
                v -= gradient(rw, rn, rnw);
            }
            if (prop & 1 == 0) v = @intCast(@abs(v));
            _ = c;
            break :blk v;
        },
    };
}

fn clampI32(v: i64) i32 {
    return @intCast(std.math.clamp(v, std.math.minInt(i32), std.math.maxInt(i32)));
}

fn inverseRct(cs: []Channel, ty: u32) void {
    const perms = [6][3]u8{ .{ 0, 1, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 2, 1, 0 } };
    const a = cs[0].data;
    const b = cs[1].data;
    const c = cs[2].data;
    for (a, b, c) |*p0, *p1, *p2| {
        const v0: i64 = p0.*;
        const v1: i64 = p1.*;
        const v2: i64 = p2.*;
        switch (ty % 7) {
            0 => {},
            1 => p2.* = clampI32(v2 + v0),
            2 => p1.* = clampI32(v1 + v0),
            3 => {
                p1.* = clampI32(v1 + v0);
                p2.* = clampI32(v2 + v0);
            },
            4 => p1.* = clampI32(v1 + ((v0 + v2) >> 1)),
            5 => {
                p1.* = clampI32(v1 + v0 + (v2 >> 1));
                p2.* = clampI32(v2 + v0);
            },
            else => {
                const tmp = v0 - (v2 >> 1);
                const q1 = v2 + tmp;
                const q2 = tmp - (v1 >> 1);
                p0.* = clampI32(q2 + v1);
                p1.* = clampI32(q1);
                p2.* = clampI32(q2);
            },
        }
    }
    const old = [3]Channel{ cs[0], cs[1], cs[2] };
    for (0..3) |i| cs[perms[ty / 7][i]] = old[i];
}

const palette_deltas = blk: {
    const base = [72][3]i16{
        .{ 0, 0, 0 },       .{ 4, 4, 4 },       .{ 11, 0, 0 },      .{ 0, 0, -13 },     .{ 0, -12, 0 },     .{ -10, -10, -10 },
        .{ -18, -18, -18 }, .{ -27, -27, -27 }, .{ -18, -18, 0 },   .{ 0, 0, -32 },     .{ -32, 0, 0 },     .{ -37, -37, -37 },
        .{ 0, -32, -32 },   .{ 24, 24, 45 },    .{ 50, 50, 50 },    .{ -45, -24, -24 }, .{ -24, -45, -45 }, .{ 0, -24, -24 },
        .{ -34, -34, 0 },   .{ -24, 0, -24 },   .{ -45, -45, -24 }, .{ 64, 64, 64 },    .{ -32, 0, -32 },   .{ 0, -32, 0 },
        .{ -32, 0, 32 },    .{ -24, -45, -24 }, .{ 45, 24, 45 },    .{ 24, -24, -45 },  .{ -45, -24, 24 },  .{ 80, 80, 80 },
        .{ 64, 0, 0 },      .{ 0, 0, -64 },     .{ 0, -64, -64 },   .{ -24, -24, 45 },  .{ 96, 96, 96 },    .{ 64, 64, 0 },
        .{ 45, -24, -24 },  .{ 34, -34, 0 },    .{ 112, 112, 112 }, .{ 24, -45, -45 },  .{ 45, 45, -24 },   .{ 0, -32, 32 },
        .{ 24, -24, 45 },   .{ 0, 96, 96 },     .{ 45, -24, 24 },   .{ 24, -45, -24 },  .{ -24, -45, 24 },  .{ 0, -64, 0 },
        .{ 96, 0, 0 },      .{ 128, 128, 128 }, .{ 64, 0, 64 },     .{ 144, 144, 144 }, .{ 96, 96, 0 },     .{ -36, -36, 36 },
        .{ 45, -24, -45 },  .{ 45, -45, -24 },  .{ 0, 0, -96 },     .{ 0, 128, 128 },   .{ 0, 96, 0 },      .{ 45, 24, -45 },
        .{ -128, 0, 0 },    .{ 24, -45, 24 },   .{ -45, 24, -45 },  .{ 64, 0, -64 },    .{ 64, -64, -64 },  .{ 96, 0, 96 },
        .{ 45, -45, 24 },   .{ 24, 45, -45 },   .{ 64, 64, -64 },   .{ 128, 128, 0 },   .{ 0, 0, -128 },    .{ -24, 45, -45 },
    };
    // Each entry, then its negation; the first (zero, twice) skipped.
    var t: [144][3]i16 = undefined;
    for (base, 0..) |e, i| {
        t[2 * i] = e;
        t[2 * i + 1] = .{ -e[0], -e[1], -e[2] };
    }
    break :blk t;
};

fn inversePalette(arena: std.mem.Allocator, list: *std.ArrayList(Channel), t: anytype, params: Wp, bit_depth: u6) Error!void {
    // [palette, ...before (begin), index, ...]: the index at begin + 1.
    const first = t.begin + 1;
    const idxc = list.items[first];
    const pal = list.items[0];
    const n = std.math.mul(usize, idxc.w, idxc.h) catch return error.Unsupported;
    var outs = try arena.alloc(Channel, t.num);
    for (outs) |*o| {
        o.* = idxc;
        o.data = try arena.alloc(i32, n);
    }
    const use_pred = t.deltas > 0;
    var wp: WpState = if (use_pred and t.pred == 6) try .init(arena, params, idxc.w) else .{};
    const bd: u6 = bit_depth;
    for (outs, 0..) |*o, i| {
        for (0..idxc.h) |y| {
            for (0..idxc.w) |x| {
                var idx: i64 = idxc.data[y * idxc.w + x];
                const is_delta = idx < t.deltas;
                var v: i64 = 0;
                if (idx < 0) {
                    if (i < 3) {
                        idx = @mod(-idx - 1, 143);
                        v = palette_deltas[@intCast(idx + 1)][i];
                        if (bd > 8) v <<= @intCast(@min(bd, 24) - 8);
                    }
                } else if (idx < t.colours) {
                    v = pal.data[@as(usize, @intCast(i)) * pal.w + @as(usize, @intCast(idx))];
                } else if (i < 3) {
                    // Synthetic colours: the RGB cube; components past
                    // it (alpha) are 0.
                    idx -= t.colours;
                    const maxv: i64 = (@as(i64, 1) << bd) - 1;
                    if (idx < 64) {
                        const part: i64 = @mod(idx >> @intCast(2 * i), 4);
                        v = @divTrunc(part * maxv, 4) + (@as(i64, 1) << @intCast(@max(0, @as(i32, bd) - 3)));
                    } else {
                        v = idx - 64;
                        for (0..i) |_| v = @divTrunc(v, 5);
                        v = @divTrunc(@mod(v, 5) * maxv, 4);
                    }
                }
                if (use_pred) {
                    const p = neighbours(o, x, y);
                    wp.before(x, y, p);
                    if (is_delta) v += predict(t.pred, &wp, p);
                    wp.after(x, y, v);
                }
                if (v < std.math.minInt(i32) or v > std.math.maxInt(i32)) return error.Malformed;
                o.data[y * idxc.w + x] = @intCast(v);
            }
        }
        if (wp.errors.len != 0) wp.reset();
    }
    // [palette, before..., index, after...] → [before..., outs..., after...]
    try list.replaceRange(arena, first, 1, outs);
    _ = list.orderedRemove(0);
    outs = &.{};
}

const testing = std.testing;

test "jxl modular: unpacked signs, gradient, predictors" {
    try testing.expectEqual(@as(i32, 0), unpackSigned(0));
    try testing.expectEqual(@as(i32, -1), unpackSigned(1));
    try testing.expectEqual(@as(i32, 1), unpackSigned(2));
    try testing.expectEqual(@as(i32, -2), unpackSigned(3));
    try testing.expectEqual(@as(i64, 7), gradient(5, 7, 3)); // clamped to max(w, n)
    try testing.expectEqual(@as(i64, 6), gradient(5, 7, 6)); // in range
    try testing.expectEqual(@as(i64, 5), gradient(5, 7, 9)); // clamped to min
    const p: Neighbours = .{ .w = 3, .n = -4, .nw = 0, .ne = 1, .nn = 2, .nee = 5, .ww = 6, .nww = 0 };
    try testing.expectEqual(@as(i64, 0), predict(3, &.{}, p)); // (3 - 4) / 2 truncated
}

test "jxl modular: RCT type 6 (YCgCo) undoes the forward transform" {
    var a = [_]i32{100};
    var b = [_]i32{0};
    var c = [_]i32{0};
    // Forward YCoCg-R of (r, g, b) = (100, 50, 25).
    const r: i32 = 100;
    const g: i32 = 50;
    const bl: i32 = 25;
    const co = r - bl;
    const tmp = bl + (co >> 1);
    const cg = g - tmp;
    const y = tmp + (cg >> 1);
    a[0] = y;
    b[0] = co;
    c[0] = cg;
    var cs = [3]Channel{ .{ .w = 1, .h = 1, .data = &a }, .{ .w = 1, .h = 1, .data = &b }, .{ .w = 1, .h = 1, .data = &c } };
    inverseRct(&cs, 6);
    try testing.expectEqual([3]i32{ r, g, bl }, .{ cs[0].data[0], cs[1].data[0], cs[2].data[0] });
}
