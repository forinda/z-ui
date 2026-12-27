// SPDX-License-Identifier: MIT

//! JPEG XL's VarDCT frames (ISO/IEC 18181-1 Annex I): LfGlobal's
//! quantizer, block contexts and colour correlation; each LF group's LF
//! coefficients (smoothed) and HF metadata (varblocks, their transforms
//! and quantizers, chroma from luma, sharpness); HfGlobal's dequantization
//! matrices (the library's, parameterised or raw) and coefficient orders;
//! each pass group's coefficients; then dequantization, chroma from luma
//! and the inverse transforms into the frame's XYB samples, and each
//! block's EPF sigma. From J40 (public domain), read as a reference, its
//! LF-index radix, EPF sigma, one library constant and LF smoothing over
//! the whole frame (not each LF group) taken from libjxl's decodes.
// ponytail: one pass, no LF frames, no chroma subsampling.

const std = @import("std");
const bits = @import("bits.zig");
const entropy = @import("entropy.zig");
const modular = @import("modular.zig");
const dct = @import("dct.zig");

pub const Error = modular.Error;
const Reader = bits.Reader;

pub const Select = struct { log_rows: u4, log_cols: u4, param: u5, order: u4 };

fn sel(lr: u4, lc: u4, p: u5, o: u4) Select {
    return .{ .log_rows = lr, .log_cols = lc, .param = p, .order = o };
}

/// DctSelect: each varblock kind's size, dequantization parameters and
/// coefficient order.
pub const selects = [27]Select{
    sel(3, 3, 0, 0),   sel(3, 3, 1, 1),   sel(3, 3, 2, 1),   sel(3, 3, 3, 1),
    sel(4, 4, 4, 2),   sel(5, 5, 5, 3),   sel(4, 3, 6, 4),   sel(3, 4, 6, 4),
    sel(5, 3, 7, 5),   sel(3, 5, 7, 5),   sel(5, 4, 8, 6),   sel(4, 5, 8, 6),
    sel(3, 3, 9, 1),   sel(3, 3, 9, 1),   sel(3, 3, 10, 1),  sel(3, 3, 10, 1),
    sel(3, 3, 10, 1),  sel(3, 3, 10, 1),  sel(6, 6, 11, 7),  sel(6, 5, 12, 8),
    sel(5, 6, 12, 8),  sel(7, 7, 13, 9),  sel(7, 6, 14, 10), sel(6, 7, 14, 10),
    sel(8, 8, 15, 11), sel(8, 7, 16, 12), sel(7, 8, 16, 12),
};

const Mode = enum(u3) { library = 0, hornuss = 1, dct2 = 2, dct4 = 3, dct4x8 = 4, afv = 5, dct = 6, raw = 7 };

const ParamDef = struct { log_rows: u4, log_cols: u4, offset: u8, mode: Mode, n: u5, m: u5 };

fn pd(lr: u4, lc: u4, off: u8, mode: Mode, n: u5, m: u5) ParamDef {
    return .{ .log_rows = lr, .log_cols = lc, .offset = off, .mode = mode, .n = n, .m = m };
}

const param_defs = [17]ParamDef{
    pd(3, 3, 0, .dct, 6, 0),   pd(3, 3, 6, .hornuss, 0, 0), pd(3, 3, 9, .dct2, 0, 0),  pd(3, 3, 15, .dct4, 4, 0),
    pd(4, 4, 21, .dct, 7, 0),  pd(5, 5, 28, .dct, 8, 0),    pd(3, 4, 36, .dct, 7, 0),  pd(3, 5, 43, .dct, 8, 0),
    pd(4, 5, 51, .dct, 8, 0),  pd(3, 3, 59, .dct4x8, 4, 0), pd(3, 3, 64, .afv, 4, 4),  pd(6, 6, 81, .dct, 8, 0),
    pd(5, 6, 89, .dct, 8, 0),  pd(7, 7, 97, .dct, 8, 0),    pd(6, 7, 105, .dct, 8, 0), pd(8, 8, 113, .dct, 8, 0),
    pd(7, 8, 121, .dct, 8, 0),
};

const P = [3]f32;
const dct4x4_params = [4]P{ .{ 2200, 392, 112 }, .{ 0, 0, -0.25 }, .{ 0, 0, -0.25 }, .{ 0, 0, -0.5 } };
const dct4x8_params = [4]P{
    .{ 2198.050556016380522, 764.3655248643528689, 527.107573587542228 },
    .{ -0.96269623020744692, -0.92630200888366945, -1.4594385811273854 },
    .{ -0.76194253026666783, -0.9675229603596517, -1.450082094097871593 },
    .{ -0.6551140670773547, -0.27845290869168118, -1.5843722511996204 },
};
fn large(comptime mult: f32) [8]P {
    return .{
        .{ mult * 23629.073922049845, mult * 8611.3238710010046, mult * 4492.2486445538634 },
        .{ -1.025, -0.3041958212306401, -1.2 },
        // Y's second step down: J40 has it +0.3633, a bump libjxl's
        // decodes of 32×64 blocks disagree with.
        .{ -0.78, -0.3633036457487539, -1.2 },
        .{ -0.65012, -0.35660379990111464, -0.8 },
        .{ -0.19041574084286472, -0.3443074455424403, -0.7 },
        .{ -0.20819395464, -0.33699592683512467, -0.7 },
        .{ -0.421064, -0.30180866526242109, -0.4 },
        .{ -0.32733845535848671, -0.27321683125358037, -0.5 },
    };
}

/// The library's parameters (I.2.4), each set at its `ParamDef.offset`.
const library = [_]P{
    // DCT 8×8 (n 6)
    .{ 3150, 560, 512 }, .{ 0, 0, -2 },       .{ -0.4, -0.3, -1 },
    .{ -0.4, -0.3, 0 },  .{ -0.4, -0.3, -1 }, .{ -2, -0.3, -2 },
    // Hornuss (3)
    .{ 280, 60, 18 },    .{ 3160, 864, 200 }, .{ 3160, 864, 200 },
    // DCT 2×2 (6)
    .{ 3840, 960, 640 }, .{ 2560, 640, 320 }, .{ 1280, 320, 128 },
    .{ 640, 180, 64 },   .{ 480, 140, 32 },   .{ 300, 120, 16 },
    // DCT 4×4 (2 + 4)
    .{ 1, 1, 1 },        .{ 1, 1, 1 },
} ++ dct4x4_params ++ [_]P{
    // DCT 16×16 (7)
    .{ 8996.8725711814115328, 3191.48366296844234752, 1157.50408145487200256 },
    .{ -1.3000777393353804, -0.67424582104194355, -2.0531423165804414 },
    .{ -0.49424529824571225, -0.80745813428471001, -1.4 },
    .{ -0.439093774457103443, -0.44925837484843441, -0.50687130033378396 },
    .{ -0.6350101832695744, -0.35865440981033403, -0.42708730624733904 },
    .{ -0.90177264050827612, -0.31322389111877305, -1.4856834539296244 },
    .{ -1.6162099239887414, -0.37615025315725483, -4.9209142884401604 },
    // DCT 32×32 (8)
    .{ 15718.40830982518931456, 7305.7636810695983104, 3803.53173721215041536 },
    .{ -1.025, -0.8041958212306401, -3.060733579805728 },
    .{ -0.98, -0.7633036457487539, -2.0413270132490346 },
    .{ -0.9012, -0.55660379990111464, -2.0235650159727417 },
    .{ -0.4, -0.49785304658857626, -0.5495389509954993 },
    .{ -0.48819395464, -0.43699592683512467, -0.4 },
    .{ -0.421064, -0.40180866526242109, -0.4 },
    .{ -0.27, -0.27321683125358037, -0.3 },
    // DCT 8×16 (7)
    .{ 7240.7734393502, 1448.15468787004, 506.854140754517 },
    .{ -0.7, -0.5, -1.4 },
    .{ -0.7, -0.5, -0.2 },
    .{ -0.2, -0.5, -0.5 },
    .{ -0.2, -0.2, -0.5 },
    .{ -0.2, -0.2, -1.5 },
    .{ -0.5, -0.2, -3.6 },
    // DCT 8×32 (8)
    .{ 16283.2494710648897, 5089.15750884921511936, 3397.77603275308720128 },
    .{ -1.7812845336559429, -0.320049391452786891, -0.321327362693153371 },
    .{ -1.6309059012653515, -0.35362849922161446, -0.34507619223117997 },
    .{ -1.0382179034313539, -0.30340000000000003, -0.70340000000000003 },
    .{ -0.85, -0.61, -0.9 },
    .{ -0.7, -0.5, -1.0 },
    .{ -0.9, -0.5, -1.0 },
    .{ -1.2360638576849587, -0.6, -1.1754605576265209 },
    // DCT 16×32 (8)
    .{ 13844.97076442300573, 4798.964084220744293, 1807.236946760964614 },
    .{ -0.97113799999999995, -0.61125308982767057, -1.2 },
    .{ -0.658, -0.83770786552491361, -1.2 },
    .{ -0.42026, -0.79014862079498627, -0.7 },
    .{ -0.22712, -0.2692727459704829, -0.7 },
    .{ -0.2206, -0.38272769465388551, -0.7 },
    .{ -0.226, -0.22924222653091453, -0.4 },
    .{ -0.6, -0.20719098826199578, -0.5 },
    // DCT 4×8 (1 + 4)
    .{ 1, 1, 1 },
} ++ dct4x8_params ++ [_]P{
    // AFV (9 + 4 + 4)
    .{ 3072, 1024, 384 }, .{ 3072, 1024, 384 }, .{ 256, 50, 12 },
    .{ 256, 50, 12 },     .{ 256, 50, 12 },     .{ 414, 58, 22 },
    .{ 0, 0, -0.25 },     .{ 0, 0, -0.25 },     .{ 0, 0, -0.25 },
} ++ dct4x8_params ++ dct4x4_params ++ large(0.9) ++ large(0.65) ++ large(1.8) ++ large(1.3) ++ large(3.6) ++ large(2.6);

comptime {
    std.debug.assert(library.len == 129);
}

/// Each coefficient order's size (log rows, log columns).
const log_order_size = [13][2]u4{
    .{ 3, 3 }, .{ 3, 3 }, .{ 4, 4 }, .{ 5, 5 }, .{ 3, 4 }, .{ 3, 5 }, .{ 4, 5 },
    .{ 6, 6 }, .{ 5, 6 }, .{ 7, 7 }, .{ 6, 7 }, .{ 8, 8 }, .{ 7, 8 },
};

const DqParams = struct {
    mode: Mode = .library,
    n: u32 = 0,
    m: u32 = 0,
    params: []const P = &.{},
    raw: [3][]f32 = .{ &.{}, &.{}, &.{} },
};

/// LfGlobal's VarDCT part, and HfGlobal's.
pub const Global = struct {
    m_lf: [3]f32,
    global_scale: u32 = 1,
    quant_lf: u32 = 1,
    nb_lf_thr: [3]u32 = .{ 0, 0, 0 },
    lf_thr: [3][15]i32 = @splat(@splat(0)),
    nb_qf_thr: u32 = 0,
    qf_thr: [15]u32 = @splat(0),
    ctx_map: []const u8 = &default_ctx_map,
    nb_block_ctx: u32 = 15,
    inv_colour_factor: f32 = 1.0 / 84.0,
    base_corr_x: f32 = 0,
    base_corr_b: f32 = 1,
    x_factor_lf: i32 = 0,
    b_factor_lf: i32 = 0,
    dq_params: [17]DqParams = @splat(.{}),
    dq: [17]?[3][]f32 = @splat(null),
    num_hf_presets: u32 = 1,
    lehmer: [13][3][]const u32 = @splat(.{ &.{}, &.{}, &.{} }),
    orders: [13]?[3][]u32 = @splat(null),
    coeff_spec: ?*const entropy.Spec = null,
    tables: dct.Tables = .{},

    fn lfSize(g: *const Global) u32 {
        return (g.nb_lf_thr[0] + 1) * (g.nb_lf_thr[1] + 1) * (g.nb_lf_thr[2] + 1);
    }
};

const default_ctx_map = [39]u8{
    0, 1, 2, 2, 3,  3,  4,  5,  6,  6,  6,  6,  6,
    7, 8, 9, 9, 10, 11, 12, 13, 14, 14, 14, 14, 14,
    7, 8, 9, 9, 10, 11, 12, 13, 14, 14, 14, 14, 14,
};

/// LfGlobal after its LF dequantization: the quantizer, the HF block
/// context and the LF channel correlation.
pub fn readGlobal(arena: std.mem.Allocator, r: *Reader, m_lf: [3]f32) Error!Global {
    var g: Global = .{ .m_lf = m_lf };
    g.global_scale = try r.u32of(1, 11, 2049, 11, 4097, 12, 8193, 16);
    g.quant_lf = try r.u32of(16, 0, 1, 5, 1, 8, 1, 16);
    if (!try r.flag()) {
        var size: u32 = 39;
        for (0..3) |c| {
            g.nb_lf_thr[c] = try r.u(4);
            for (g.lf_thr[c][0..g.nb_lf_thr[c]]) |*t| t.* = modular.unpackSigned(try r.u32of(0, 4, 16, 8, 272, 16, 65808, 32));
            size *= g.nb_lf_thr[c] + 1;
        }
        g.nb_qf_thr = try r.u(4);
        for (g.qf_thr[0..g.nb_qf_thr]) |*t| t.* = (try r.u32of(0, 2, 4, 3, 12, 5, 44, 8)) + 1;
        size *= g.nb_qf_thr + 1;
        if (size > 39 * 64) return error.Malformed;
        const cm = try entropy.clusterMap(arena, r, size, 16);
        g.ctx_map = cm.map;
        g.nb_block_ctx = @intCast(cm.count);
    }
    if (!try r.flag()) {
        g.inv_colour_factor = 1.0 / @as(f32, @floatFromInt(try r.u32of(84, 0, 256, 0, 2, 8, 258, 16)));
        g.base_corr_x = try r.f16v();
        g.base_corr_b = try r.f16v();
        g.x_factor_lf = @as(i32, @intCast(try r.u(8))) - 127;
        g.b_factor_lf = @as(i32, @intCast(try r.u(8))) - 127;
    }
    return g;
}

pub const Varblock = struct { coeffoff: u32, qf: u4, hfmul: i32 };

/// An LF group of a VarDCT frame, read.
pub const LfGroup = struct {
    left: u32,
    top: u32,
    w: u32,
    h: u32,
    w8: u32,
    h8: u32,
    w64: u32,
    xfromy: []const i32,
    bfromy: []const i32,
    sharpness: []const i32,
    /// Per 8×8 block: 0 none, else (DctSelect + 2) << 20 | varblock at a
    /// varblock's top-left block, 1 << 20 | varblock elsewhere in it.
    blocks: []u32,
    varblocks: []Varblock,
    /// The LF samples, dequantized: smoothed over the frame by `finishLf`.
    lf: [3][]f32,
    llf: [3][]f32,
    coeffs: [3][]f32,
    lfidx: []u8,
};

fn divCeil(a: u32, b: u32) u32 {
    return (a + b - 1) / b;
}

fn subImage(arena: std.mem.Allocator, r: *Reader, chans: []const modular.Channel, tree: ?*const modular.Tree, depth: u6, sidx: u32) Error![]modular.Channel {
    var img = try modular.Image.header(arena, r, chans, tree, depth);
    try img.allocate(arena);
    try img.decodeChannels(arena, r, 0, img.channels.len, sidx);
    try img.inverse(arena);
    if (img.channels.len != chans.len) return error.Malformed;
    for (img.channels, chans) |got, want| if (got.w != want.w or got.h != want.h) return error.Malformed;
    return img.channels;
}

/// LF group `idx` of a frame `fw` × `fh` with groups of `gsize`.
pub fn lfGroup(arena: std.mem.Allocator, r: *Reader, g: *Global, fw: u32, fh: u32, gsize: u32, lf_cols: u32, nlf: u32, idx: u32, tree: ?*const modular.Tree, depth: u6) Error!LfGroup {
    const span = gsize * 8;
    const left = (idx % lf_cols) * span;
    const top = (idx / lf_cols) * span;
    const w = @min(span, fw - left);
    const h = @min(span, fh - top);
    const w8 = divCeil(w, 8);
    const h8 = divCeil(h, 8);
    const w64 = divCeil(w, 64);
    const h64 = divCeil(h, 64);
    const n8 = @as(usize, w8) * h8;
    // LF coefficients, Y, X, B.
    const extra_prec: u5 = @intCast(try r.u(2));
    const lf_chans = [3]modular.Channel{ .{ .w = w8, .h = h8 }, .{ .w = w8, .h = h8 }, .{ .w = w8, .h = h8 } };
    const lfc = try subImage(arena, r, &lf_chans, tree, depth, 1 + idx);
    const yxb = [3]usize{ 1, 0, 2 };
    var lfq: [3][]f32 = undefined;
    const qs: f32 = @as(f32, @floatFromInt(g.global_scale)) * @as(f32, @floatFromInt(g.quant_lf));
    for (0..3) |c| {
        lfq[c] = try arena.alloc(f32, n8);
        const mult = g.m_lf[c] / qs * @as(f32, @floatFromInt(@as(u32, 65536) >> extra_prec));
        for (lfq[c], lfc[yxb[c]].data) |*o, v| o.* = @as(f32, @floatFromInt(v)) * mult;
    }
    // LF indices: X, B, Y as a mixed radix.
    const lfidx = try arena.alloc(u8, n8);
    for (lfidx, 0..) |*o, i| {
        var v: u32 = 0;
        for ([3]usize{ 0, 2, 1 }) |c| {
            var cnt: u32 = 0;
            for (g.lf_thr[c][0..g.nb_lf_thr[c]]) |t| cnt += @intFromBool(lfc[yxb[c]].data[i] > t);
            v = v * (g.nb_lf_thr[c] + 1) + cnt;
        }
        o.* = @intCast(v);
    }
    // Chroma from luma at LF (libjxl's DequantDC).
    const kx_lf = g.base_corr_x + @as(f32, @floatFromInt(g.x_factor_lf)) * g.inv_colour_factor;
    const kb_lf = g.base_corr_b + @as(f32, @floatFromInt(g.b_factor_lf)) * g.inv_colour_factor;
    for (lfq[0], lfq[1], lfq[2]) |*xv, yv, *bv| {
        xv.* += kx_lf * yv;
        bv.* += kb_lf * yv;
    }
    // HF metadata.
    const nb_bits = frameCeilLog2(n8);
    const nb_varblocks = (try r.u(@intCast(nb_bits))) + 1;
    if (nb_varblocks > n8) return error.Malformed;
    const hf_chans = [4]modular.Channel{ .{ .w = w64, .h = h64 }, .{ .w = w64, .h = h64 }, .{ .w = nb_varblocks, .h = 2 }, .{ .w = w8, .h = h8 } };
    const hf = try subImage(arena, r, &hf_chans, tree, depth, 1 + 2 * nlf + idx);
    for (hf[0].data) |*v| v.* = std.math.clamp(v.*, -128, 127);
    for (hf[1].data) |*v| v.* = std.math.clamp(v.*, -128, 127);
    for (hf[3].data) |v| if (v < 0 or v > 7) return error.Malformed;
    const blocks = try arena.alloc(u32, n8);
    @memset(blocks, 0);
    const vbs = try arena.alloc(Varblock, nb_varblocks);
    var llf: [3][]f32 = undefined;
    var coeffs: [3][]f32 = undefined;
    for (0..3) |c| {
        llf[c] = try arena.alloc(f32, n8);
        coeffs[c] = try arena.alloc(f32, n8 * 64);
        @memset(coeffs[c], 0);
    }
    const gsize8 = gsize / 8;
    var voff: u32 = 0;
    var coeffoff: u32 = 0;
    for (0..h8) |y0| for (0..w8) |x0| {
        if (blocks[y0 * w8 + x0] != 0) continue;
        if (voff >= nb_varblocks) return error.Malformed;
        const ds = hf[2].data[voff];
        if (ds < 0 or ds >= selects.len) return error.Malformed;
        const s = selects[@intCast(ds)];
        const vw8: usize = @as(usize, 1) << (s.log_cols - 3);
        const vh8: usize = @as(usize, 1) << (s.log_rows - 3);
        const x1 = x0 + vw8 - 1;
        const y1 = y0 + vh8 - 1;
        if (x1 >= w8 or x0 / gsize8 != x1 / gsize8) return error.Malformed;
        if (y1 >= h8 or y0 / gsize8 != y1 / gsize8) return error.Malformed;
        for (0..vh8) |i| for (0..vw8) |j| {
            if (blocks[(y0 + i) * w8 + x0 + j] != 0) return error.Malformed;
            blocks[(y0 + i) * w8 + x0 + j] = 1 << 20 | voff;
        };
        blocks[y0 * w8 + x0] = @as(u32, @intCast(ds + 2)) << 20 | voff;
        const hfm = std.math.clamp(hf[2].data[nb_varblocks + voff], 0, 255) + 1;
        var qf: u4 = 0;
        for (g.qf_thr[0..g.nb_qf_thr]) |t| qf += @intFromBool(hfm > t);
        vbs[voff] = .{ .coeffoff = coeffoff, .qf = qf, .hfmul = hfm };
        coeffoff += @as(u32, 1) << (@as(u5, s.log_rows) + s.log_cols);
        voff += 1;
    };
    if (voff != nb_varblocks) return error.Malformed;
    return .{
        .left = left,
        .top = top,
        .w = w,
        .h = h,
        .w8 = w8,
        .h8 = h8,
        .w64 = w64,
        .xfromy = hf[0].data,
        .bfromy = hf[1].data,
        .sharpness = hf[3].data,
        .blocks = blocks,
        .varblocks = vbs,
        .lf = lfq,
        .llf = llf,
        .coeffs = coeffs,
        .lfidx = lfidx,
    };
}

/// Once every LF group is read: the LF samples smoothed over the whole
/// frame (libjxl's AdaptiveDCSmoothing runs on the frame's LF image,
/// across groups), then each varblock's lowest frequencies from them.
pub fn finishLf(arena: std.mem.Allocator, g: *Global, lfs: []LfGroup, lf_cols: u32, smooth: bool) Error!void {
    if (smooth and lfs.len > 0) {
        var fw8: u32 = 0;
        var fh8: u32 = 0;
        for (lfs[0..@min(lf_cols, lfs.len)]) |lf| fw8 += lf.w8;
        var i: usize = 0;
        while (i < lfs.len) : (i += lf_cols) fh8 += lfs[i].h8;
        if (fw8 > 2 and fh8 > 2) {
            var whole: [3][]f32 = undefined;
            for (0..3) |c| whole[c] = try arena.alloc(f32, @as(usize, fw8) * fh8);
            for (lfs) |*lf| for (0..lf.h8) |y| {
                const at = (lf.top / 8 + y) * fw8 + lf.left / 8;
                for (0..3) |c| @memcpy(whole[c][at..][0..lf.w8], lf.lf[c][y * lf.w8 ..][0..lf.w8]);
            };
            try smoothLf(arena, g, &whole, fw8, fh8);
            for (lfs) |*lf| for (0..lf.h8) |y| {
                const at = (lf.top / 8 + y) * fw8 + lf.left / 8;
                for (0..3) |c| @memcpy(lf.lf[c][y * lf.w8 ..][0..lf.w8], whole[c][at..][0..lf.w8]);
            };
        }
    }
    var scratch: [1024]f32 = undefined;
    var buf: [1024]f32 = undefined;
    for (lfs) |*lf| for (0..lf.h8) |y0| for (0..lf.w8) |x0| {
        const b = lf.blocks[y0 * lf.w8 + x0];
        if (b >> 20 < 2) continue;
        const s = selects[(b >> 20) - 2];
        const vb = lf.varblocks[b & 0xfffff];
        const vw8: usize = @as(usize, 1) << (s.log_cols - 3);
        const vh8: usize = @as(usize, 1) << (s.log_rows - 3);
        const llf_at = vb.coeffoff >> 6;
        for (0..3) |c| {
            if (vw8 == 1 and vh8 == 1) {
                lf.llf[c][llf_at] = lf.lf[c][y0 * lf.w8 + x0];
            } else {
                for (0..vh8) |i| for (0..vw8) |j| {
                    buf[i * vw8 + j] = lf.lf[c][(y0 + i) * lf.w8 + x0 + j];
                };
                try dct.llfFromLf(&g.tables, arena, &buf, &scratch, s.log_rows - 3, s.log_cols - 3);
                @memcpy(lf.llf[c][llf_at..][0 .. vw8 * vh8], buf[0 .. vw8 * vh8]);
            }
        }
    };
}

fn frameCeilLog2(v: usize) u32 {
    if (v <= 1) return 0;
    return @intCast(@bitSizeOf(usize) - @clz(v - 1));
}

/// Adaptive LF smoothing (I.4.3): each inner LF sample moves toward its
/// neighbours' weighted mean as far as the channels' differences allow.
fn smoothLf(arena: std.mem.Allocator, g: *const Global, lfq: *[3][]f32, w8: u32, h8: u32) Error!void {
    const w0: f32 = 0.05226273532324128;
    const w1: f32 = 0.20345139757231578;
    const w2: f32 = 0.0334829185968739;
    const qs: f32 = @as(f32, @floatFromInt(g.global_scale)) * @as(f32, @floatFromInt(g.quant_lf));
    var inv: [3]f32 = undefined;
    var src: [3][]f32 = undefined;
    for (0..3) |c| {
        inv[c] = qs / g.m_lf[c] / 65536.0;
        src[c] = try arena.dupe(f32, lfq[c]);
    }
    const w: usize = w8;
    for (1..h8 - 1) |y| for (1..w8 - 1) |x| {
        var wa: [3]f32 = undefined;
        var gap: f32 = 0.5;
        for (0..3) |c| {
            const s = src[c];
            const n = (y - 1) * w;
            const l = y * w;
            const d = (y + 1) * w;
            wa[c] = (s[n + x - 1] * w2 + s[n + x] * w1 + s[n + x + 1] * w2) +
                (s[l + x - 1] * w1 + s[l + x] * w0 + s[l + x + 1] * w1) +
                (s[d + x - 1] * w2 + s[d + x] * w1 + s[d + x + 1] * w2);
            gap = @max(gap, @abs(wa[c] - s[l + x]) * inv[c]);
        }
        gap = @max(0, 3 - 4 * gap);
        for (0..3) |c| {
            const v = src[c][y * w + x];
            lfq[c][y * w + x] = (wa[c] - v) * gap + v;
        }
    };
}

fn readDq(arena: std.mem.Allocator, r: *Reader, rows: u32, cols: u32, sidx: u32, tree: ?*const modular.Tree, depth: u6) Error!DqParams {
    const mode: Mode = @fromBackingInt(@intCast(try r.u(3)));
    var d: DqParams = .{ .mode = mode };
    switch (mode) {
        .library => {},
        .raw => {
            const denom = try r.f16v();
            if (@abs(denom) < 1e-8) return error.Malformed;
            const chans = [3]modular.Channel{ .{ .w = cols, .h = rows }, .{ .w = cols, .h = rows }, .{ .w = cols, .h = rows } };
            const got = try subImage(arena, r, &chans, tree, depth, sidx);
            for (0..3) |c| {
                d.raw[c] = try arena.alloc(f32, rows * cols);
                // The weight divided by, as libjxl's quant_weights.cc:
                // 1 / (denom * sample) (J40 has sample / denom).
                for (d.raw[c], got[c].data) |*o, v| {
                    if (v == 0) return error.Malformed;
                    o.* = 1 / (denom * @as(f32, @floatFromInt(v)));
                }
            }
        },
        else => {
            // requires 8×8 (modes 1-5 only: mode 6, DCT, any size),
            // fixed parameters, of them scaled by 64, DCT parameter sets
            const how = [7][4]u8{ .{ 0, 0, 0, 0 }, .{ 1, 3, 3, 0 }, .{ 1, 6, 6, 0 }, .{ 1, 2, 2, 1 }, .{ 1, 1, 0, 1 }, .{ 1, 9, 6, 2 }, .{ 0, 0, 0, 1 } };
            const hw = how[@backingInt(mode)];
            if (hw[0] == 1 and !(rows == 8 and cols == 8)) return error.Malformed;
            const params = try arena.alloc(P, hw[1] + @as(usize, hw[3]) * 16);
            for (0..3) |c| for (0..hw[1]) |j| {
                params[j][c] = (try r.f16v()) * @as(f32, if (j < hw[2]) 64 else 1);
            };
            var at: usize = hw[1];
            for (0..hw[3]) |i| {
                const n = (try r.u(4)) + 1;
                if (i == 0) d.n = n else d.m = n;
                for (0..3) |c| for (0..n) |j| {
                    params[at + j][c] = (try r.f16v()) * @as(f32, if (j == 0) 64 else 1);
                };
                at += n;
            }
            d.params = params[0..at];
        },
    }
    return d;
}

/// HfGlobal and the pass's HfPass: dequantization matrices, coefficient
/// orders and the coefficients' entropy code.
pub fn hfGlobal(arena: std.mem.Allocator, r: *Reader, g: *Global, num_groups: u64, nlf: u32, tree: ?*const modular.Tree, depth: u6) Error!void {
    if (!try r.flag()) {
        for (&g.dq_params, param_defs, 0..) |*d, def, i| {
            d.* = try readDq(arena, r, @as(u32, 1) << def.log_rows, @as(u32, 1) << def.log_cols, 1 + 3 * nlf + @as(u32, @intCast(i)), tree, depth);
        }
    }
    const pbits = frameCeilLog2(@intCast(num_groups));
    if (pbits > 32) return error.Unsupported;
    g.num_hf_presets = (try r.u(@intCast(pbits))) + 1;
    const used = try r.u32of(0x5f, 0, 0x13, 0, 0, 0, 0, 13);
    if (used != 0) {
        const spec = try entropy.Spec.read(arena, r, 8, true);
        var code: entropy.Code = .init(&spec);
        for (0..13) |j| {
            if (used >> @intCast(j) & 1 == 0) continue;
            const size = @as(usize, 1) << (@as(u5, log_order_size[j][0]) + log_order_size[j][1]);
            for (0..3) |c| g.lehmer[j][c] = try @import("frame.zig").permutation(arena, r, &code, size, size / 64);
        }
        try code.finish(r);
    }
    const num_dist = @as(u64, 495) * g.nb_block_ctx * g.num_hf_presets;
    if (num_dist > 1 << 26) return error.Unsupported;
    const spec = try arena.create(entropy.Spec);
    spec.* = try entropy.Spec.read(arena, r, @intCast(num_dist), true);
    g.coeff_spec = spec;
}

/// Piecewise exponential interpolation: pos in [0, 1) over `bands`.
fn interpolate(pos: f32, c: usize, bands: []const P) f32 {
    if (bands.len == 1) return bands[0][c];
    const scaled = pos * @as(f32, @floatFromInt(bands.len - 1));
    const i: usize = @min(@as(usize, @intFromFloat(@max(0, scaled))), bands.len - 2);
    const frac = scaled - @as(f32, @floatFromInt(i));
    const a = bands[i][c];
    const b = bands[i + 1][c];
    return a * std.math.pow(f32, b / a, frac);
}

fn bandsOf(params: []const P, out: []P) Error![]P {
    if (params.len > out.len or params.len == 0) return error.Malformed;
    for (0..3) |c| {
        out[0][c] = params[0][c];
        if (!(out[0][c] > 0)) return error.Malformed;
        for (1..params.len) |i| {
            const v = params[i][c];
            out[i][c] = if (v > 0) out[i - 1][c] * (1 + v) else out[i - 1][c] / (1 - v);
            if (!(out[i][c] > 0) or !std.math.isFinite(out[i][c])) return error.Malformed;
        }
    }
    return out[0..params.len];
}

fn weights(rows: usize, cols: usize, bands: []const P, out: [][3]f32) void {
    const inv_r = 1.0 / @as(f32, @floatFromInt(rows - 1));
    const inv_c = 1.0 / @as(f32, @floatFromInt(cols - 1));
    const inv_sqrt2: f32 = 1.0 / 1.414214562373095;
    for (0..3) |c| for (0..rows) |y| for (0..cols) |x| {
        const d = std.math.hypot(@as(f32, @floatFromInt(x)) * inv_c, @as(f32, @floatFromInt(y)) * inv_r);
        out[y * cols + x][c] = interpolate(d * inv_sqrt2, c, bands);
    };
}

/// Parameter set `idx`'s matrix (rows × cols, the wider across), worked
/// out once.
fn matrix(g: *Global, arena: std.mem.Allocator, idx: usize) Error![3][]f32 {
    if (g.dq[idx]) |w| return w;
    const def = param_defs[idx];
    const d = g.dq_params[idx];
    const rows = @as(usize, 1) << def.log_rows;
    const cols = @as(usize, 1) << def.log_cols;
    var out: [3][]f32 = undefined;
    if (d.mode == .raw) {
        out = d.raw;
    } else {
        var mode = d.mode;
        var n = d.n;
        var m = d.m;
        var params = d.params;
        if (mode == .library) {
            mode = def.mode;
            n = def.n;
            m = def.m;
            params = library[def.offset..];
        }
        const raw = try arena.alloc([3]f32, rows * cols);
        var bands_buf: [16]P = undefined;
        var s: [64][3]f32 = undefined;
        const need: usize = switch (mode) {
            .dct => n,
            .dct4 => 2 + n,
            .dct2 => 6,
            .hornuss => 3,
            .dct4x8 => 1 + n,
            .afv => 9 + n + m,
            else => unreachable,
        };
        if (params.len < need) return error.Malformed;
        switch (mode) {
            .dct => weights(rows, cols, try bandsOf(params[0..n], &bands_buf), raw),
            .dct4 => {
                weights(4, 4, try bandsOf(params[2..][0..n], &bands_buf), s[0..16]);
                for (0..3) |c| {
                    for (0..8) |y| for (0..8) |x| {
                        raw[y * 8 + x][c] = s[(y / 2) * 4 + x / 2][c];
                    };
                    raw[1][c] /= params[0][c];
                    raw[8][c] /= params[0][c];
                    raw[9][c] /= params[1][c];
                }
            },
            .dct2 => {
                const map = [64]u8{
                    0, 0, 2, 2, 4, 4, 4, 4, 0, 1, 2, 2, 4, 4, 4, 4,
                    2, 2, 3, 3, 4, 4, 4, 4, 2, 2, 3, 3, 4, 4, 4, 4,
                    4, 4, 4, 4, 5, 5, 5, 5, 4, 4, 4, 4, 5, 5, 5, 5,
                    4, 4, 4, 4, 5, 5, 5, 5, 4, 4, 4, 4, 5, 5, 5, 5,
                };
                for (0..3) |c| {
                    for (0..64) |i| raw[i][c] = params[map[i]][c];
                    raw[0][c] = -1;
                }
            },
            .hornuss => for (0..3) |c| {
                for (0..64) |i| raw[i][c] = params[0][c];
                raw[0][c] = 1;
                raw[1][c] = params[1][c];
                raw[8][c] = params[1][c];
                raw[9][c] = params[2][c];
            },
            .dct4x8 => {
                weights(4, 8, try bandsOf(params[1..][0..n], &bands_buf), s[0..32]);
                for (0..3) |c| {
                    for (0..8) |y| for (0..8) |x| {
                        raw[y * 8 + x][c] = s[(y / 2) * 8 + x][c];
                    };
                    raw[1][c] /= params[0][c];
                }
            },
            .afv => {
                weights(4, 8, try bandsOf(params[9..][0..n], &bands_buf), s[0..32]);
                weights(4, 4, try bandsOf(params[9 + n ..][0..m], &bands_buf), s[32..48]);
                const b4 = try bandsOf(params[5..9], &bands_buf);
                const freqs = [12]f32{ 0.000000000, 0.373436417, 0.320380100, 0.379332596, 0.066671353, 0.259756761, 0.530035651, 0.789731061, 0.149436598, 0.559318823, 0.669198646, 0.999999917 };
                for (0..3) |c| {
                    s[0][c] = params[0][c];
                    s[32][c] = params[1][c];
                    for (0..12) |i| s[48 + i][c] = interpolate(freqs[i], c, b4);
                    s[60][c] = 1;
                    for (0..3) |i| s[61 + i][c] = params[2 + i][c];
                }
                const map = [64]u8{
                    60, 32, 62, 33, 48, 34, 49, 35, 0,  1,  2,  3,  4,  5,  6,  7,
                    61, 36, 63, 37, 50, 38, 51, 39, 8,  9,  10, 11, 12, 13, 14, 15,
                    52, 40, 53, 41, 54, 42, 55, 43, 16, 17, 18, 19, 20, 21, 22, 23,
                    56, 44, 57, 45, 58, 46, 59, 47, 24, 25, 26, 27, 28, 29, 30, 31,
                };
                for (0..3) |c| for (0..64) |i| {
                    raw[i][c] = s[map[i]][c];
                };
            },
            else => unreachable,
        }
        for (0..3) |c| {
            out[c] = try arena.alloc(f32, rows * cols);
            for (out[c], raw) |*o, v| o.* = v[c];
        }
    }
    // Every weight but the LLF ones divides: they must be positive.
    const llf_rows = rows / 8;
    const llf_cols = cols / 8;
    for (0..3) |c| for (out[c], 0..) |v, i| {
        if (i / cols < llf_rows and i % cols < llf_cols) continue;
        if (!(v > 0) or !std.math.isFinite(v)) return error.Malformed;
    };
    g.dq[idx] = out;
    return out;
}

/// The natural coefficient order of a block (I.3.2): its LLF corner,
/// then diagonals zigzagging, scaled to the block's shape.
fn naturalOrder(arena: std.mem.Allocator, lr: u4, lc: u4) Error![]u32 {
    const size = @as(usize, 1) << (@as(u5, lr) + lc);
    const slope: u5 = lc - lr;
    const rows8: i64 = @as(i64, 1) << (lr - 3);
    const cols8: i64 = @as(i64, 1) << (lc - 3);
    const order = try arena.alloc(u32, size);
    var o: usize = 0;
    for (0..@intCast(rows8)) |y| for (0..@intCast(cols8)) |x| {
        order[o] = @intCast(y << lc | x);
        o += 1;
    };
    const ncols: i64 = @as(i64, 1) << lc;
    const nrows: i64 = @as(i64, 1) << lr;
    const step: i64 = @as(i64, 1) << slope;
    var key: i64 = cols8;
    while (o < size) : (key += 1) {
        var x0: i64 = key & (step - 1);
        var y0: i64 = key >> slope;
        var x1: i64 = key;
        var y1: i64 = 0;
        if (x1 >= ncols) {
            const excess = @divFloor(x1 - (ncols - 1) + step - 1, step);
            x1 -= excess << slope;
            y1 += excess;
        }
        if (y0 >= nrows) {
            const excess = y0 - (nrows - 1);
            x0 += excess << slope;
            y0 -= excess;
        }
        if (key & 1 != 0) {
            var x = x1;
            var y = y1;
            while (x >= x0) : ({
                x -= step;
                y += 1;
            }) {
                if (y >= rows8 or x >= cols8) {
                    if (o >= size) return error.Malformed;
                    order[o] = @intCast(y << lc | x);
                    o += 1;
                }
            }
        } else {
            var x = x0;
            var y = y0;
            while (x <= x1) : ({
                x += step;
                y -= 1;
            }) {
                if (y >= rows8 or x >= cols8) {
                    if (o >= size) return error.Malformed;
                    order[o] = @intCast(y << lc | x);
                    o += 1;
                }
            }
        }
    }
    return order;
}

fn orderOf(g: *Global, arena: std.mem.Allocator, idx: usize) Error![3][]u32 {
    if (g.orders[idx]) |o| return o;
    var out: [3][]u32 = undefined;
    const lr = log_order_size[idx][0];
    const lc = log_order_size[idx][1];
    const skip = (@as(usize, 1) << (@as(u5, lr) + lc)) / 64;
    for (0..3) |c| {
        out[c] = try naturalOrder(arena, lr, lc);
        try @import("frame.zig").applyLehmer(u32, arena, out[c][skip..], g.lehmer[idx][c]);
    }
    g.orders[idx] = out;
    return out;
}

const freq_ctx = [64]u8{
    0,  0,  2,  4,  6,  8,  10, 12, 14, 16, 18, 20, 22, 24, 26, 28,
    30, 30, 32, 32, 34, 34, 36, 36, 38, 38, 40, 40, 42, 42, 44, 44,
    46, 46, 46, 46, 48, 48, 48, 48, 50, 50, 50, 50, 52, 52, 52, 52,
    54, 54, 54, 54, 56, 56, 56, 56, 58, 58, 58, 58, 60, 60, 60, 60,
};
const nnz_ctx = [64]u16{
    0,   0,   62,  124, 124, 186, 186, 186, 186, 246, 246, 246, 246, 304, 304, 304,
    304, 304, 304, 304, 304, 360, 360, 360, 360, 360, 360, 360, 360, 360, 360, 360,
    360, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412,
    412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412, 412,
};

/// A pass group's HF coefficients (I.3.4), at (`gx`, `gy`) in its LF
/// group, `gw` × `gh` pixels, added into the LF group's coefficients.
pub fn passGroup(arena: std.mem.Allocator, r: *Reader, g: *Global, lf: *LfGroup, gx: u32, gy: u32, gw: u32, gh: u32) Error!void {
    const pbits = frameCeilLog2(g.num_hf_presets);
    const preset = try r.u(@intCast(pbits));
    if (preset >= g.num_hf_presets) return error.Malformed;
    const nb = g.nb_block_ctx;
    const ctxoff = 495 * nb * preset;
    const spec = g.coeff_spec orelse return error.Malformed;
    var code: entropy.Code = .init(spec);
    const gw8 = divCeil(gw, 8);
    const gh8 = divCeil(gh, 8);
    const nonzeros = try arena.alloc([3]u8, @as(usize, gw8) * gh8);
    @memset(nonzeros, .{ 0, 0, 0 });
    const lfsize = g.lfSize();
    const nqf = g.nb_qf_thr + 1;
    for (0..gh8) |y8| for (0..gw8) |x8| {
        const bx = gx / 8 + x8;
        const by = gy / 8 + y8;
        const packed_ = lf.blocks[by * lf.w8 + bx];
        const ds = packed_ >> 20;
        if (ds < 2) continue;
        const s = selects[ds - 2];
        const vb = lf.varblocks[packed_ & 0xfffff];
        const log_size: u5 = @as(u5, s.log_rows) + s.log_cols;
        const size = @as(usize, 1) << log_size;
        const shift: u5 = log_size - 6;
        const lfidx = lf.lfidx[by * lf.w8 + bx];
        const bctx0 = (@as(u32, s.order) * nqf + vb.qf) * lfsize + lfidx;
        const bctxc = 13 * nqf * lfsize;
        const nzpos = y8 * gw8 + x8;
        const orders = try orderOf(g, arena, s.order);
        const yxb = [3]usize{ 1, 0, 2 };
        for (0..3) |c_yxb| {
            const c = yxb[c_yxb];
            const at = bctx0 + bctxc * @as(u32, @intCast(c_yxb));
            if (at >= g.ctx_map.len) return error.Malformed;
            const bctx: u32 = g.ctx_map[at];
            if (bctx >= nb) return error.Malformed;
            var nz: u32 = if (x8 > 0)
                (if (y8 > 0) (@as(u32, nonzeros[nzpos - 1][c]) + nonzeros[nzpos - gw8][c] + 1) >> 1 else nonzeros[nzpos - 1][c])
            else if (y8 > 0) nonzeros[nzpos - gw8][c] else 32;
            const nzctx = ctxoff + bctx + (if (nz < 8) nz else 4 + nz / 2) * nb;
            nz = try code.read(arena, r, nzctx, 0);
            if (nz > @as(u32, 63) << shift) return error.Malformed;
            const qnz: u8 = @intCast((nz + (@as(u32, 1) << shift) - 1) >> shift);
            for (0..@as(usize, 1) << (s.log_rows - 3)) |i| for (0..@as(usize, 1) << (s.log_cols - 3)) |j| {
                nonzeros[nzpos + i * gw8 + j][c] = qnz;
            };
            const cctx = ctxoff + 458 * bctx + 37 * nb;
            var prev: u32 = @intFromBool(nz <= (@as(u32, 1) << (log_size - 4)));
            const coeffs = lf.coeffs[c][vb.coeffoff..][0..size];
            const order = orders[c];
            var i: usize = @as(usize, 1) << shift;
            while (nz > 0 and i < size) : (i += 1) {
                const ctx = cctx + nnz_ctx[(nz + (@as(u32, 1) << shift) - 1) >> shift] + freq_ctx[i >> shift] + prev;
                const u = try code.read(arena, r, ctx, 0);
                coeffs[order[i]] += @floatFromInt(modular.unpackSigned(u));
                prev = @intFromBool(u != 0);
                nz -= prev;
            }
            if (nz != 0) return error.Malformed;
        }
    };
    try code.finish(r);
}

const k_inv_sigma_num: f32 = -1.1715728752538099024;
const k_min_sigma: f32 = -3.90625;

/// Dequantizes an LF group's coefficients, applies chroma from luma and
/// the inverse transforms into `planes` (XYB, `fw` wide), and writes its
/// blocks' 1/sigma into `sigma` (`fw8` wide; EPF's, below `k_min_sigma`
/// for blocks left alone).
pub fn reconstruct(arena: std.mem.Allocator, g: *Global, lf: *const LfGroup, quant_bias: [3]f32, quant_bias_num: f32, x_qm: u3, b_qm: u3, epf_quant_mul: f32, sharp_lut: [8]f32, planes: [3][]f32, fw: usize, sigma: []f32, fw8: usize) Error!void {
    const qm_scale = [8]f32{ 1.5625, 1.25, 1.0, 0.8, 0.64, 0.512, 0.4096, 0.32768 };
    const t2 = try g.tables.get(arena, 2);
    const t3 = try g.tables.get(arena, 3);
    const buf = try arena.alloc(f32, 65536);
    const scratch = try arena.alloc(f32, 65536);
    const quant_scale = @as(f32, @floatFromInt(g.global_scale)) / 65536.0;
    for (0..lf.h8) |y8| for (0..lf.w8) |x8| {
        const packed_ = lf.blocks[y8 * lf.w8 + x8];
        const vb = lf.varblocks[packed_ & 0xfffff];
        // EPF's sigma for every block, as libjxl's ComputeSigma.
        {
            const sharp: usize = @intCast(lf.sharpness[y8 * lf.w8 + x8]);
            var sg = epf_quant_mul * sharp_lut[sharp] / (quant_scale * @as(f32, @floatFromInt(vb.hfmul)) * k_inv_sigma_num);
            if (!(sg <= -1e-4)) sg = -1e-4;
            sigma[(lf.top / 8 + y8) * fw8 + lf.left / 8 + x8] = 1.0 / sg;
        }
        const ds = packed_ >> 20;
        if (ds < 2) continue;
        const s = selects[ds - 2];
        const size = @as(usize, 1) << (@as(u5, s.log_rows) + s.log_cols);
        const dq = try matrix(g, arena, s.param);
        var mult: [3]f32 = undefined;
        mult[1] = 65536.0 / @as(f32, @floatFromInt(g.global_scale)) / @as(f32, @floatFromInt(vb.hfmul));
        mult[0] = mult[1] * qm_scale[x_qm];
        mult[2] = mult[1] * qm_scale[b_qm];
        var co: [3][]f32 = undefined;
        for (0..3) |c| {
            co[c] = lf.coeffs[c][vb.coeffoff..][0..size];
            for (co[c], dq[c]) |*v, w| {
                if (v.* >= -1 and v.* <= 1) v.* *= quant_bias[c] else v.* -= quant_bias_num / v.*;
                v.* *= mult[c] / w;
            }
        }
        const tx = x8 / 8;
        const ty = y8 / 8;
        const kx_hf = g.base_corr_x + g.inv_colour_factor * @as(f32, @floatFromInt(lf.xfromy[ty * lf.w64 + tx]));
        const kb_hf = g.base_corr_b + g.inv_colour_factor * @as(f32, @floatFromInt(lf.bfromy[ty * lf.w64 + tx]));
        const effh = @min(lf.h - y8 * 8, @as(usize, 1) << s.log_rows);
        const effw = @min(lf.w - x8 * 8, @as(usize, 1) << s.log_cols);
        const vh8 = @as(usize, 1) << (@min(s.log_rows, s.log_cols) - 3);
        const vw8 = @as(usize, 1) << (@max(s.log_rows, s.log_cols) - 3);
        const llf_at = vb.coeffoff >> 6;
        for (0..3) |c| {
            const k_hf: f32 = switch (c) {
                0 => kx_hf,
                1 => 0,
                else => kb_hf,
            };
            for (0..size) |i| buf[i] = if (c == 1) co[1][i] else co[c][i] + co[1][i] * k_hf;
            for (0..vh8) |y| for (0..vw8) |x| {
                const l = llf_at + y * vw8 + x;
                buf[y * vw8 * 8 + x] = lf.llf[c][l];
            };
            const b64: *[64]f32 = buf[0..64];
            switch (ds - 2) {
                1 => dct.hornuss(b64),
                2 => dct.idct11(b64),
                3 => dct.idct22(b64, t2),
                12 => dct.idct23(b64, t2, t3),
                13 => dct.idct32(b64, t2, t3),
                14 => dct.afv(b64, t2, t3, false, false),
                15 => dct.afv(b64, t2, t3, true, false),
                16 => dct.afv(b64, t2, t3, false, true),
                17 => dct.afv(b64, t2, t3, true, true),
                else => try dct.idct2d(&g.tables, arena, buf, scratch, s.log_rows, s.log_cols),
            }
            const cols = @as(usize, 1) << s.log_cols;
            for (0..effh) |y| {
                const dst = planes[c][(lf.top + y8 * 8 + y) * fw + lf.left + x8 * 8 ..][0..effw];
                @memcpy(dst, buf[y * cols ..][0..effw]);
            }
        }
    };
}

const testing = std.testing;

test "jxl vardct: natural orders are permutations, the LLF corner first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (log_order_size) |ls| {
        const o = try naturalOrder(a, ls[0], ls[1]);
        var seen = try a.alloc(bool, o.len);
        @memset(seen, false);
        for (o) |v| {
            try testing.expect(!seen[v]);
            seen[v] = true;
        }
    }
    // 8×8: the zigzag of JPEG.
    const o8 = try naturalOrder(a, 3, 3);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 8, 16, 9, 2, 3, 10, 17, 24 }, o8[0..10]);
}

test "jxl vardct: the library's matrices are positive where they divide" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var g: Global = .{ .m_lf = .{ 1, 1, 1 } };
    for (0..17) |i| _ = try matrix(&g, arena_state.allocator(), i);
    // DCT 8×8's first weight is the band's start.
    try testing.expectApproxEqAbs(@as(f32, 3150), g.dq[0].?[0][0], 1e-3);
}

test "jxl vardct: review of #974: a DCT parameter set (mode 6) for a 16×16 matrix is read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var w: @import("headers.zig").TestWriter = .{};
    w.put(6, 3); // mode 6, DCT
    w.put(0, 4); // one band
    for (0..3) |_| w.put(0x3c00, 16); // 1.0 each
    var r: Reader = .init(w.bytes());
    const d = try readDq(arena_state.allocator(), &r, 16, 16, 0, null, 0);
    try testing.expectEqual(@as(usize, 1), d.params.len);
    try testing.expectEqual(@as(f32, 64), d.params[0][0]);
}
