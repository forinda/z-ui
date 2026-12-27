// SPDX-License-Identifier: MIT

//! A JPEG XL frame (ISO/IEC 18181-1 §F, §G): its header (type, encoding,
//! crop, blending, duration, restoration filters), the table of contents
//! (section sizes, permuted or not), LfGlobal and the groups' sections,
//! decoded from the codestream held whole. Modular frames here; VarDCT's
//! sections are `vardct.zig`'s.
//!
//! Written from J40 (Kang Seonghoon's public-domain decoder,
//! https://github.com/lifthrasiir/j40), read as a reference to the spec.
// ponytail: patches, splines, noise, upsampling, LF frames, several
// passes of a Modular frame and Modular frames in XYB are `Unsupported`
// (J40 has none of them to check against).

const std = @import("std");
const bits = @import("bits.zig");
const headers = @import("headers.zig");
const entropy = @import("entropy.zig");
const modular = @import("modular.zig");

pub const Error = modular.Error;
const Reader = bits.Reader;
const Metadata = headers.Metadata;

pub const Type = enum(u2) { regular = 0, lf = 1, reference_only = 2, skip_progressive = 3 };

pub const BlendMode = enum(u3) { replace = 0, add = 1, blend = 2, mul_add = 3, mul = 4 };

pub const Blend = struct {
    mode: BlendMode = .replace,
    alpha: u32 = 0,
    clamp: bool = false,
    source: u2 = 0,
};

pub const Gabor = struct {
    enabled: bool = true,
    weights: [3][2]f32 = .{ .{ 0.115169525, 0.061248592 }, .{ 0.115169525, 0.061248592 }, .{ 0.115169525, 0.061248592 } },
};

pub const Epf = struct {
    iters: u2 = 2,
    sharp_lut: [8]f32 = .{ 0, 1.0 / 7.0, 2.0 / 7.0, 3.0 / 7.0, 4.0 / 7.0, 5.0 / 7.0, 6.0 / 7.0, 1 },
    channel_scale: [3]f32 = .{ 40, 5, 3.5 },
    quant_mul: f32 = 0.46,
    pass0_sigma_scale: f32 = 0.9,
    pass2_sigma_scale: f32 = 6.5,
    border_sad_mul: f32 = 2.0 / 3.0,
    sigma_for_modular: f32 = 1,
};

pub const Header = struct {
    type: Type = .regular,
    modular: bool = false,
    noise: bool = false,
    patches: bool = false,
    splines: bool = false,
    use_lf_frame: bool = false,
    skip_adaptive_lf_smoothing: bool = false,
    ycbcr: bool = false,
    jpeg_upsampling: [3]u2 = .{ 0, 0, 0 },
    log_upsampling: u2 = 0,
    group_size_shift: u4 = 8,
    x_qm_scale: u3 = 3,
    b_qm_scale: u3 = 2,
    passes: u32 = 1,
    lf_level: u32 = 0,
    x0: i32 = 0,
    y0: i32 = 0,
    width: u32,
    height: u32,
    full_frame: bool = true,
    blend: Blend = .{},
    ec_blend: []Blend = &.{},
    duration: u32 = 0,
    is_last: bool = true,
    save_as_ref: u2 = 0,
    save_before_ct: bool = true,
    gab: Gabor = .{},
    epf: Epf = .{},

    pub fn groupSize(h: Header) u32 {
        return @as(u32, 1) << h.group_size_shift;
    }
    pub fn groupsX(h: Header) u32 {
        return std.math.divCeil(u32, h.width, h.groupSize()) catch unreachable;
    }
    pub fn groupsY(h: Header) u32 {
        return std.math.divCeil(u32, h.height, h.groupSize()) catch unreachable;
    }
    pub fn lfGroupsX(h: Header) u32 {
        return std.math.divCeil(u32, h.width, 8 * h.groupSize()) catch unreachable;
    }
    pub fn lfGroupsY(h: Header) u32 {
        return std.math.divCeil(u32, h.height, 8 * h.groupSize()) catch unreachable;
    }
    pub fn numGroups(h: Header) u64 {
        return @as(u64, h.groupsX()) * h.groupsY();
    }
    pub fn numLfGroups(h: Header) u64 {
        return @as(u64, h.lfGroupsX()) * h.lfGroupsY();
    }
};

pub fn header(arena: std.mem.Allocator, r: *Reader, m: *const Metadata) Error!Header {
    var h: Header = .{ .width = m.width, .height = m.height };
    const nec = m.extra.len;
    h.ec_blend = try arena.alloc(Blend, nec);
    for (h.ec_blend) |*b| b.* = .{};
    try r.padToByte();
    if (try r.flag()) return finish(h, m);
    h.type = @fromBackingInt(@intCast(try r.u(2)));
    h.modular = try r.flag();
    const flags = try r.u64v();
    h.noise = flags & 1 != 0;
    h.patches = flags >> 1 & 1 != 0;
    h.splines = flags >> 4 & 1 != 0;
    h.use_lf_frame = flags >> 5 & 1 != 0;
    h.skip_adaptive_lf_smoothing = flags >> 7 & 1 != 0;
    if (!m.xyb) h.ycbcr = try r.flag();
    if (!h.use_lf_frame) {
        if (h.ycbcr) for (&h.jpeg_upsampling) |*j| {
            j.* = @intCast(try r.u(2));
        };
        h.log_upsampling = @intCast(try r.u(2));
        for (0..nec) |_| if (try r.u(2) != 0) return error.Unsupported;
    }
    if (h.modular) {
        h.group_size_shift = @intCast(7 + try r.u(2));
    } else if (m.xyb) {
        h.x_qm_scale = @intCast(try r.u(3));
        h.b_qm_scale = @intCast(try r.u(3));
    }
    if (h.type != .reference_only) {
        h.passes = try r.u32of(1, 0, 2, 0, 3, 0, 4, 3);
        if (h.passes > 1) {
            const num_ds = try r.u32of(0, 0, 1, 0, 2, 0, 3, 1);
            if (num_ds >= h.passes) return error.Malformed;
            for (0..h.passes - 1) |_| _ = try r.u(2); // shift
            for (0..num_ds) |_| _ = try r.u(2); // downsample
            for (0..num_ds) |_| _ = try r.u32of(0, 0, 1, 0, 2, 0, 0, 3); // last pass
        }
    }
    if (h.type == .lf) {
        h.lf_level = try r.u(2) + 1;
    } else if (try r.flag()) {
        if (h.type != .reference_only) {
            h.x0 = modular.unpackSigned(try r.u32of(0, 8, 256, 11, 2304, 14, 18688, 30));
            h.y0 = modular.unpackSigned(try r.u32of(0, 8, 256, 11, 2304, 14, 18688, 30));
        }
        h.width = try r.u32of(0, 8, 256, 11, 2304, 14, 18688, 30);
        h.height = try r.u32of(0, 8, 256, 11, 2304, 14, 18688, 30);
        if (h.width > headers.max_side or h.height > headers.max_side) return error.Unsupported;
        const w: i64 = h.width;
        const hh: i64 = h.height;
        h.full_frame = h.x0 <= 0 and h.y0 <= 0 and w + h.x0 >= m.width and hh + h.y0 >= m.height;
    }
    if (h.type == .regular or h.type == .skip_progressive) {
        for (0..nec + 1) |i| {
            const b = if (i == 0) &h.blend else &h.ec_blend[i - 1];
            const mode = try r.u32of(0, 0, 1, 0, 2, 0, 3, 2);
            if (mode > 4) return error.Malformed;
            b.mode = @fromBackingInt(@intCast(mode));
            if (nec > 0) {
                if (b.mode == .blend or b.mode == .mul_add) {
                    b.alpha = try r.u32of(0, 0, 1, 0, 2, 0, 3, 3);
                    if (b.alpha >= nec) return error.Malformed;
                    b.clamp = try r.flag();
                } else if (b.mode == .mul) b.clamp = try r.flag();
            }
            if (!h.full_frame or b.mode != .replace) b.source = @intCast(try r.u(2));
        }
        if (m.animation) |a| {
            h.duration = try r.u32of(0, 0, 1, 0, 0, 8, 0, 32);
            if (a.have_timecodes) _ = try r.u(32);
        }
        h.is_last = try r.flag();
    } else h.is_last = false;
    if (h.type != .lf and !h.is_last) h.save_as_ref = @intCast(try r.u(2));
    if (h.type == .reference_only or (h.full_frame and (h.type == .regular or h.type == .skip_progressive) and
        h.blend.mode == .replace and (h.duration == 0 or h.save_as_ref != 0) and !h.is_last))
    {
        h.save_before_ct = try r.flag();
    } else h.save_before_ct = h.type == .lf;
    // The frame's name, skipped.
    const name_len = try r.u32of(0, 0, 0, 4, 16, 5, 48, 10);
    try r.skip(@as(usize, name_len) * 8);
    // RestorationFilter.
    const all_default = try r.flag();
    h.gab.enabled = if (all_default) true else try r.flag();
    if (h.gab.enabled and !all_default and try r.flag()) {
        for (&h.gab.weights) |*w| for (w) |*v| {
            v.* = try r.f16v();
        };
    }
    h.epf.iters = if (all_default) 2 else @intCast(try r.u(2));
    if (h.epf.iters != 0 and !all_default) {
        if (!h.modular and try r.flag()) for (&h.epf.sharp_lut) |*v| {
            v.* = try r.f16v();
        };
        if (try r.flag()) {
            for (&h.epf.channel_scale) |*v| v.* = try r.f16v();
            try r.skip(32);
        }
        if (try r.flag()) {
            if (!h.modular) h.epf.quant_mul = try r.f16v();
            h.epf.pass0_sigma_scale = try r.f16v();
            h.epf.pass2_sigma_scale = try r.f16v();
            h.epf.border_sad_mul = try r.f16v();
        }
        if (h.modular) h.epf.sigma_for_modular = try r.f16v();
    }
    if (!all_default) try headers.extensions(r);
    try headers.extensions(r);
    return finish(h, m);
}

fn finish(h0: Header, m: *const Metadata) Error!Header {
    var h = h0;
    if (m.xyb and m.colour.want_icc) h.save_before_ct = true;
    if (h.width == 0 or h.height == 0) return error.Malformed;
    return h;
}

/// A section's bytes within the codestream.
pub const Section = struct { start: usize, len: usize };

/// The table of contents: LfGlobal, the LF groups, HfGlobal, then each
/// pass's groups, in that logical order; a single section holds them
/// all when the frame is one group of one pass.
pub const Toc = struct {
    single: bool,
    sections: []Section,
    /// The codestream's position after the frame.
    end: usize,
};

/// `r` is at the TOC; `codestream` is what `r` reads.
pub fn toc(arena: std.mem.Allocator, r: *Reader, h: *const Header) Error!Toc {
    const single = h.passes == 1 and h.numGroups() == 1;
    const n64: u64 = if (single) 1 else 1 + h.numLfGroups() + 1 + h.passes * h.numGroups();
    // Each size takes at least 12 bits: more than the bytes allow is a lie.
    if (n64 > r.left() / 12 + 1) return error.Truncated;
    const n: usize = @intCast(n64);
    var lehmer: []u32 = &.{};
    if (try r.flag()) {
        const spec = try entropy.Spec.read(arena, r, 8, true);
        var code: entropy.Code = .init(&spec);
        lehmer = try permutation(arena, r, &code, n);
        try code.finish(r);
    }
    try r.padToByte();
    const sizes = try arena.alloc(u32, n);
    for (sizes) |*s| s.* = try r.u32of(0, 10, 1024, 14, 17408, 22, 4211712, 30);
    try r.padToByte();
    const base = r.pos / 8;
    const sections = try arena.alloc(Section, n);
    var at: usize = base;
    for (sections, sizes) |*s, z| {
        s.* = .{ .start = at, .len = z };
        at = std.math.add(usize, at, z) catch return error.Truncated;
    }
    if (at > r.bytes.len) return error.Truncated;
    // A permutation names, for each logical section in turn, which of
    // those left comes next.
    var rest = sections;
    for (lehmer) |x| {
        if (x >= rest.len) return error.Malformed;
        const t = rest[x];
        var k: usize = x;
        while (k > 0) : (k -= 1) rest[k] = rest[k - 1];
        rest[0] = t;
        rest = rest[1..];
    }
    return .{ .single = single, .sections = sections, .end = at };
}

/// A Lehmer code of `size` entries: how many, then each index.
pub fn permutation(arena: std.mem.Allocator, r: *Reader, code: *entropy.Code, size: usize) Error![]u32 {
    const end = try code.read(arena, r, @min(7, ceilLog2(size + 1)), 0);
    if (end > size) return error.Malformed;
    const out = try arena.alloc(u32, end);
    var prev: u32 = 0;
    for (out, 0..) |*o, i| {
        prev = try code.read(arena, r, @min(7, ceilLog2(@as(usize, prev) + 1)), 0);
        if (prev >= size - i) return error.Malformed;
        o.* = prev;
    }
    return out;
}

pub fn ceilLog2(v: usize) u32 {
    if (v <= 1) return 0;
    return @intCast(@bitSizeOf(usize) - @clz(v - 1));
}

/// A decoded Modular frame: its channels in the frame's size, colour
/// first (one or three), then the extra channels.
pub const Decoded = struct {
    header: Header,
    channels: []modular.Channel,
};

/// The global modular image's channels before its header: colour (one
/// for grey, else three) when the frame is Modular, then extra channels.
fn globalChannels(arena: std.mem.Allocator, h: *const Header, m: *const Metadata) Error![]modular.Channel {
    const colour: usize = if (!h.modular) 0 else if (!h.ycbcr and !m.xyb and m.colour.space == .grey) 1 else 3;
    const out = try arena.alloc(modular.Channel, colour + m.extra.len);
    for (out) |*c| c.* = .{ .w = h.width, .h = h.height };
    for (m.extra) |e| if (e.dim_shift != 0) return error.Unsupported;
    return out;
}

/// Decodes a Modular frame from the codestream at `r` (just after its
/// header).
pub fn decodeModular(arena: std.mem.Allocator, r: *Reader, h: Header, m: *const Metadata) Error!Decoded {
    if (!h.modular) return error.Unsupported;
    if (h.patches or h.splines or h.noise or h.use_lf_frame) return error.Unsupported;
    if (h.log_upsampling != 0 or h.passes != 1 or m.xyb or h.ycbcr) return error.Unsupported;
    if (m.depth.float()) return error.Unsupported;
    const t = try toc(arena, r, &h);
    const bytes = r.bytes;
    const lf_global = t.sections[0];
    var lr: Reader = .init(bytes[lf_global.start..][0..lf_global.len]);
    if (t.single) lr = .init(bytes[lf_global.start..][0..lf_global.len]);
    // LfGlobal: the LF dequantization (unused by Modular), the global
    // tree and the global modular image.
    if (!try lr.flag()) for (0..3) |_| {
        _ = try lr.f16v();
    };
    const chans = try globalChannels(arena, &h, m);
    var global_tree: ?*const modular.Tree = null;
    if (try lr.flag()) {
        var size: u64 = 1024 + (@as(u64, h.width) * h.height * chans.len) / 16;
        size = @min(size, 1 << 22);
        const tr = try arena.create(modular.Tree);
        tr.* = try modular.Tree.read(arena, &lr, @intCast(@min(size, modular.max_tree_nodes)));
        global_tree = tr;
    }
    var gm = try modular.Image.header(arena, &lr, chans, global_tree, m.depth.bits);
    try gm.allocate(arena);
    const gs = h.groupSize();
    const one_group = h.width <= gs and h.height <= gs;
    const num_gm: usize = if (one_group) gm.channels.len else gm.nb_meta;
    try gm.decodeChannels(arena, &lr, 0, num_gm, 0);
    if (!t.single) {
        // LF groups: Modular frames without squeeze have nothing there,
        // but each section must still read as its stream's end.
        const nlf: usize = @intCast(h.numLfGroups());
        const ngroups: usize = @intCast(h.numGroups());
        // Pass groups (one pass).
        for (0..ngroups) |g| {
            const sec = t.sections[1 + nlf + 1 + g];
            var gr: Reader = .init(bytes[sec.start..][0..sec.len]);
            const gx = @as(u32, @intCast(g % h.groupsX())) * gs;
            const gy = @as(u32, @intCast(g / h.groupsX())) * gs;
            const gw = @min(gs, h.width - gx);
            const gh = @min(gs, h.height - gy);
            const sidx: u32 = @intCast(1 + 3 * nlf + 17 + g);
            try passGroup(arena, &gr, &gm, num_gm, gx, gy, gw, gh, global_tree, sidx, m.depth.bits);
        }
    } else if (!one_group) return error.Malformed;
    try gm.inverse(arena);
    return .{ .header = h, .channels = gm.channels };
}

fn passGroup(arena: std.mem.Allocator, r: *Reader, gm: *modular.Image, num_gm: usize, gx: u32, gy: u32, gw: u32, gh: u32, tree: ?*const modular.Tree, sidx: u32, depth: u6) Error!void {
    var list: std.ArrayList(modular.Channel) = .empty;
    var which: std.ArrayList(usize) = .empty;
    for (gm.channels[num_gm..], num_gm..) |c, i| {
        if (c.hshift >= 3 and c.vshift >= 3) continue;
        if (c.hshift < 0) continue;
        try list.append(arena, .{ .w = gw >> @intCast(c.hshift), .h = gh >> @intCast(c.vshift), .hshift = c.hshift, .vshift = c.vshift });
        try which.append(arena, i);
    }
    if (list.items.len == 0) return;
    var m = try modular.Image.header(arena, r, list.items, tree, depth);
    try m.allocate(arena);
    try m.decodeChannels(arena, r, 0, m.channels.len, sidx);
    try m.inverse(arena);
    if (m.channels.len != which.items.len) return error.Malformed;
    for (m.channels, which.items) |c, gi| {
        const dst = &gm.channels[gi];
        const x0 = gx >> @intCast(c.hshift);
        const y0 = gy >> @intCast(c.vshift);
        if (x0 + c.w > dst.w or y0 + c.h > dst.h) return error.Malformed;
        for (0..c.h) |y| @memcpy(dst.data[(y0 + y) * dst.w + x0 ..][0..c.w], c.data[y * c.w ..][0..c.w]);
    }
}

const testing = std.testing;

test "jxl frame: ceilLog2" {
    try testing.expectEqual(@as(u32, 0), ceilLog2(1));
    try testing.expectEqual(@as(u32, 1), ceilLog2(2));
    try testing.expectEqual(@as(u32, 2), ceilLog2(3));
    try testing.expectEqual(@as(u32, 3), ceilLog2(8));
    try testing.expectEqual(@as(u32, 4), ceilLog2(9));
}
