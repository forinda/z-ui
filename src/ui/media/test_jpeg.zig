// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: writes JPEG files from quantized DCT coefficients, as
//! baseline or progressive scans, with restart markers if asked, so the
//! decoder's tests can write the same image both ways and compare.
//!
//! Spec: ITU-T T.81 (JPEG), https://www.w3.org/Graphics/JPEG/itu-t81.pdf;
//! the progressive encoding follows libjpeg's jcphuff.c (Annex G).
//!
//! Huffman tables are made per scan from the symbols it uses, every code
//! the same length (no all-ones code), so any symbol can be written.

const std = @import("std");

/// A component in the frame: its id, sampling factors and quantization
/// table.
pub const Comp = struct { id: u8, h: u8 = 1, v: u8 = 1, tq: u8 = 0 };

/// A progressive scan: the components in it (indices into `comps`), the
/// spectral band `ss`..`se`, and the bit positions `ah` (the last scan's
/// `al`, 0 for a first scan) and `al`.
pub const Scan = struct { comps: []const u8, ss: u8 = 0, se: u8 = 63, ah: u8 = 0, al: u8 = 0 };

/// What to write.
pub const Options = struct {
    width: u16,
    height: u16,
    comps: []const Comp,
    /// Quantization tables by id, in zigzag order.
    qt: []const [64]u16,
    /// Each component's quantized coefficients, zigzag order, 64 a block,
    /// blocks row by row over its grid padded to whole MCUs (`grid`).
    coefs: []const []const i16,
    /// Progressive scans in order; null writes one baseline scan.
    scans: ?[]const Scan = null,
    /// MCUs between restart markers (0: none).
    restart: u16 = 0,
    /// Segments put right after SOI (APP1 Exif, APP14 Adobe…), whole.
    prefix: []const u8 = "",
    /// Write 16-bit quantization tables.
    qt16: bool = false,
};

/// A component's block grid: `w`×`h` blocks stored (padded to whole
/// MCUs), `cw`×`ch` holding the image (a lone component's scan).
pub const Grid = struct { w: usize, h: usize, cw: usize, ch: usize };

/// The block grid of component `i`.
pub fn grid(o: Options, i: usize) Grid {
    var hmax: usize = 1;
    var vmax: usize = 1;
    for (o.comps) |c| {
        hmax = @max(hmax, c.h);
        vmax = @max(vmax, c.v);
    }
    const c = o.comps[i];
    const mx = (@as(usize, o.width) + 8 * hmax - 1) / (8 * hmax);
    const my = (@as(usize, o.height) + 8 * vmax - 1) / (8 * vmax);
    const pw = (@as(usize, o.width) * c.h + hmax - 1) / hmax;
    const ph = (@as(usize, o.height) * c.v + vmax - 1) / vmax;
    return .{ .w = mx * c.h, .h = my * c.v, .cw = (pw + 7) / 8, .ch = (ph + 7) / 8 };
}

/// Writes the file; the caller frees it.
pub fn encode(gpa: std.mem.Allocator, o: Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\xff\xd8");
    try out.appendSlice(gpa, o.prefix);
    for (o.qt, 0..) |t, id| {
        try marker(gpa, &out, 0xdb, if (o.qt16) 1 + 128 else 1 + 64);
        try out.append(gpa, @as(u8, @intCast(id)) | if (o.qt16) @as(u8, 0x10) else 0);
        for (t) |q| if (o.qt16) {
            try out.append(gpa, @intCast(q >> 8));
            try out.append(gpa, @truncate(q));
        } else try out.append(gpa, @intCast(q));
    }
    try marker(gpa, &out, if (o.scans == null) 0xc0 else 0xc2, 6 + 3 * o.comps.len);
    try out.appendSlice(gpa, &.{ 8, @intCast(o.height >> 8), @truncate(o.height), @intCast(o.width >> 8), @truncate(o.width), @intCast(o.comps.len) });
    for (o.comps) |c| try out.appendSlice(gpa, &.{ c.id, c.h << 4 | c.v, c.tq });
    if (o.restart > 0) {
        try marker(gpa, &out, 0xdd, 2);
        try out.appendSlice(gpa, &.{ @intCast(o.restart >> 8), @truncate(o.restart) });
    }
    var all: [4]u8 = undefined;
    for (0..o.comps.len) |i| all[i] = @intCast(i);
    const scans = o.scans orelse &[_]Scan{.{ .comps = all[0..o.comps.len] }};
    for (scans) |s| try scan(gpa, &out, o, s, o.scans != null);
    try out.appendSlice(gpa, "\xff\xd9");
    return out.toOwnedSlice(gpa);
}

fn marker(gpa: std.mem.Allocator, out: *std.ArrayList(u8), code: u8, len: usize) !void {
    try out.appendSlice(gpa, &.{ 0xff, code, @intCast((len + 2) >> 8), @truncate(len + 2) });
}

/// Counts symbols on the first pass, writes them on the second.
const Sink = struct {
    gpa: std.mem.Allocator,
    out: ?*std.ArrayList(u8),
    /// Symbols seen, per table (0: DC, 1: AC).
    used: [2][256]bool = @splat(@splat(false)),
    /// Each table's code per symbol, and its length.
    code: [2][256]u16 = undefined,
    len: [2]u4 = .{ 0, 0 },
    acc: u32 = 0,
    n: u5 = 0,

    fn sym(s: *Sink, t: u1, v: u8) !void {
        if (s.out == null) {
            s.used[t][v] = true;
            return;
        }
        try s.bits(s.code[t][v], s.len[t]);
    }

    fn bits(s: *Sink, v: u32, n: u5) !void {
        const out = s.out orelse return;
        var i: u5 = n;
        while (i > 0) {
            i -= 1;
            s.acc = s.acc << 1 | ((v >> i) & 1);
            s.n += 1;
            if (s.n == 8) {
                try out.append(s.gpa, @intCast(s.acc));
                if (s.acc == 0xff) try out.append(s.gpa, 0);
                s.acc = 0;
                s.n = 0;
            }
        }
    }

    /// Pads the last byte with ones (T.81 F.1.2.3).
    fn flush(s: *Sink) !void {
        if (s.n > 0) try s.bits(0xff, 8 - s.n);
    }
};

/// A coefficient's magnitude category and its extra bits.
fn category(v: i32) struct { s: u5, bits: u32 } {
    const a: u32 = @abs(v);
    const s: u5 = @intCast(32 - @clz(a));
    const b: u32 = if (v < 0) @bitCast(v - 1) else @bitCast(v);
    return .{ .s = s, .bits = if (s == 0) 0 else b & ((@as(u32, 1) << s) - 1) };
}

/// Where scan state lives between blocks.
const State = struct {
    pred: [4]i32 = @splat(0),
    eobrun: u32 = 0,
    /// Correction bits of the blocks in the EOB run (AC refinement).
    pending: std.ArrayList(u1) = .empty,
};

fn scan(gpa: std.mem.Allocator, out: *std.ArrayList(u8), o: Options, s: Scan, progressive: bool) !void {
    var sink: Sink = .{ .gpa = gpa, .out = null };
    try entropy(gpa, o, s, progressive, &sink);
    // Tables: the used symbols, all codes one length.
    for (0..2) |t| {
        var n: usize = 0;
        for (sink.used[t]) |u| n += @intFromBool(u);
        if (n == 0) continue;
        var l: u4 = 1;
        while ((@as(usize, 1) << l) < n + 1) l += 1;
        sink.len[t] = l;
        try marker(gpa, out, 0xc4, 17 + n);
        try out.append(gpa, @as(u8, @intCast(t)) << 4);
        for (1..17) |i| try out.append(gpa, if (i == l) @intCast(n) else 0);
        var code: u16 = 0;
        for (0..256) |v| if (sink.used[t][v]) {
            try out.append(gpa, @intCast(v));
            sink.code[t][v] = code;
            code += 1;
        };
    }
    try marker(gpa, out, 0xda, 4 + 2 * s.comps.len);
    try out.append(gpa, @intCast(s.comps.len));
    for (s.comps) |c| try out.appendSlice(gpa, &.{ o.comps[c].id, 0x00 });
    try out.appendSlice(gpa, &.{ s.ss, s.se, s.ah << 4 | s.al });
    sink.out = out;
    try entropy(gpa, o, s, progressive, &sink);
}

fn entropy(gpa: std.mem.Allocator, o: Options, s: Scan, progressive: bool, sink: *Sink) !void {
    var st: State = .{};
    defer st.pending.deinit(gpa);
    var cur: std.ArrayList(u1) = .empty;
    defer cur.deinit(gpa);
    const one = s.comps.len == 1;
    // MCUs: blocks of one component alone, else whole MCUs.
    const g0 = grid(o, s.comps[0]);
    const c0 = o.comps[s.comps[0]];
    const mx = if (one) g0.cw else g0.w / c0.h;
    const my = if (one) g0.ch else g0.h / c0.v;
    var count: usize = 0;
    var rst: u8 = 0;
    for (0..my) |y| for (0..mx) |x| {
        if (o.restart > 0 and count == o.restart) {
            try flushEob(sink, &st, s.ah > 0);
            try sink.flush();
            if (sink.out) |out| try out.appendSlice(gpa, &.{ 0xff, 0xd0 + rst });
            rst = (rst + 1) % 8;
            st.pred = @splat(0);
            count = 0;
        }
        count += 1;
        for (s.comps, 0..) |ci, slot| {
            const c = o.comps[ci];
            const g = grid(o, ci);
            const bh: usize = if (one) 1 else c.v;
            const bw: usize = if (one) 1 else c.h;
            for (0..bh) |by| for (0..bw) |bx| {
                const row = if (one) y else y * c.v + by;
                const col = if (one) x else x * c.h + bx;
                const blk = o.coefs[ci][(row * g.w + col) * 64 ..][0..64];
                if (!progressive) {
                    try sequential(sink, &st.pred[slot], blk);
                } else if (s.ss == 0) {
                    if (s.ah == 0) {
                        const v = @as(i32, blk[0]) >> @intCast(s.al);
                        const cat = category(v - st.pred[slot]);
                        st.pred[slot] = v;
                        try sink.sym(0, cat.s);
                        try sink.bits(cat.bits, cat.s);
                    } else try sink.bits(@intCast((@as(i32, blk[0]) >> @intCast(s.al)) & 1), 1);
                } else if (s.ah == 0) {
                    try acFirst(sink, &st, blk, s);
                } else try acRefine(gpa, sink, &st, &cur, blk, s);
            };
        }
    };
    try flushEob(sink, &st, s.ah > 0);
    try sink.flush();
}

fn sequential(sink: *Sink, pred: *i32, blk: *const [64]i16) !void {
    const dc = category(blk[0] - pred.*);
    pred.* = blk[0];
    try sink.sym(0, dc.s);
    try sink.bits(dc.bits, dc.s);
    var r: u8 = 0;
    for (blk[1..]) |c| {
        if (c == 0) {
            r += 1;
            continue;
        }
        while (r > 15) : (r -= 16) try sink.sym(1, 0xf0);
        const a = category(c);
        try sink.sym(1, r << 4 | a.s);
        try sink.bits(a.bits, a.s);
        r = 0;
    }
    if (r > 0) try sink.sym(1, 0x00);
}

/// Writes the pending EOB run, and in a refinement its blocks'
/// correction bits.
fn flushEob(sink: *Sink, st: *State, refine: bool) !void {
    if (st.eobrun > 0) {
        const n: u5 = @intCast(31 - @clz(st.eobrun));
        try sink.sym(1, @as(u8, n) << 4);
        try sink.bits(st.eobrun, n);
        st.eobrun = 0;
    }
    if (refine) {
        for (st.pending.items) |b| try sink.bits(b, 1);
        st.pending.clearRetainingCapacity();
    }
}

fn shifted(c: i16, al: u8) i32 {
    const a: i32 = @as(i32, @abs(c)) >> @intCast(al);
    return if (c < 0) -a else a;
}

fn acFirst(sink: *Sink, st: *State, blk: *const [64]i16, s: Scan) !void {
    var r: u8 = 0;
    for (blk[s.ss .. @as(usize, s.se) + 1]) |c| {
        const v = shifted(c, s.al);
        if (v == 0) {
            r += 1;
            continue;
        }
        try flushEob(sink, st, false);
        while (r > 15) : (r -= 16) try sink.sym(1, 0xf0);
        const a = category(v);
        try sink.sym(1, r << 4 | a.s);
        try sink.bits(a.bits, a.s);
        r = 0;
    }
    if (r > 0) {
        st.eobrun += 1;
        if (st.eobrun == 0x7fff) try flushEob(sink, st, false);
    }
}

/// libjpeg's encode_mcu_AC_refine: newly nonzero coefficients coded
/// like a first scan (with a sign bit), the bits of those already
/// nonzero sent after the next symbol.
fn acRefine(gpa: std.mem.Allocator, sink: *Sink, st: *State, cur: *std.ArrayList(u1), blk: *const [64]i16, s: Scan) !void {
    var abs: [64]u32 = undefined;
    var eob: usize = 0;
    for (s.ss..@as(usize, s.se) + 1) |k| {
        abs[k] = @as(u32, @abs(blk[k])) >> @intCast(s.al);
        if (abs[k] == 1) eob = k;
    }
    cur.clearRetainingCapacity();
    var r: u8 = 0;
    for (s.ss..@as(usize, s.se) + 1) |k| {
        const t = abs[k];
        if (t == 0) {
            r += 1;
            continue;
        }
        while (r > 15 and k <= eob) {
            try flushEob(sink, st, true);
            try sink.sym(1, 0xf0);
            r -= 16;
            for (cur.items) |b| try sink.bits(b, 1);
            cur.clearRetainingCapacity();
        }
        if (t > 1) {
            try cur.append(gpa, @intCast(t & 1));
            continue;
        }
        try flushEob(sink, st, true);
        try sink.sym(1, r << 4 | 1);
        try sink.bits(if (blk[k] < 0) 0 else 1, 1);
        for (cur.items) |b| try sink.bits(b, 1);
        cur.clearRetainingCapacity();
        r = 0;
    }
    if (r > 0 or cur.items.len > 0) {
        st.eobrun += 1;
        try st.pending.appendSlice(gpa, cur.items);
        if (st.eobrun == 0x7fff or st.pending.items.len > 1000 - 64 + 1) try flushEob(sink, st, true);
    }
}

/// libjpeg's progression for its own files (jpeg_simple_progression):
/// DC first, low then high AC bands, then each refined bit by bit.
pub fn simpleProgression(ncomps: usize) []const Scan {
    if (ncomps == 1) return &.{
        .{ .comps = &.{0}, .ss = 0, .se = 0, .al = 1 },
        .{ .comps = &.{0}, .ss = 1, .se = 5, .al = 2 },
        .{ .comps = &.{0}, .ss = 6, .se = 63, .al = 2 },
        .{ .comps = &.{0}, .ss = 1, .se = 63, .ah = 2, .al = 1 },
        .{ .comps = &.{0}, .ss = 0, .se = 0, .ah = 1, .al = 0 },
        .{ .comps = &.{0}, .ss = 1, .se = 63, .ah = 1, .al = 0 },
    };
    return &.{
        .{ .comps = &.{ 0, 1, 2 }, .ss = 0, .se = 0, .al = 1 },
        .{ .comps = &.{0}, .ss = 1, .se = 5, .al = 2 },
        .{ .comps = &.{2}, .ss = 1, .se = 63, .al = 1 },
        .{ .comps = &.{1}, .ss = 1, .se = 63, .al = 1 },
        .{ .comps = &.{0}, .ss = 6, .se = 63, .al = 2 },
        .{ .comps = &.{0}, .ss = 1, .se = 63, .ah = 2, .al = 1 },
        .{ .comps = &.{ 0, 1, 2 }, .ss = 0, .se = 0, .ah = 1, .al = 0 },
        .{ .comps = &.{2}, .ss = 1, .se = 63, .ah = 1, .al = 0 },
        .{ .comps = &.{1}, .ss = 1, .se = 63, .ah = 1, .al = 0 },
        .{ .comps = &.{0}, .ss = 1, .se = 63, .ah = 1, .al = 0 },
    };
}

/// An Exif APP1 segment saying `orientation`, in either byte order.
pub fn exif(buf: []u8, orientation: u16, big: bool) []const u8 {
    const tiff_len = 8 + 2 + 12 + 4;
    const len = 2 + 6 + tiff_len;
    var w: std.Io.Writer = .fixed(buf);
    const e: std.builtin.Endian = if (big) .big else .little;
    w.writeAll(&.{ 0xff, 0xe1 }) catch unreachable;
    w.writeInt(u16, len, .big) catch unreachable;
    w.writeAll("Exif\x00\x00") catch unreachable;
    w.writeAll(if (big) "MM\x00\x2a" else "II\x2a\x00") catch unreachable;
    w.writeInt(u32, 8, e) catch unreachable;
    w.writeInt(u16, 1, e) catch unreachable;
    w.writeInt(u16, 0x0112, e) catch unreachable;
    w.writeInt(u16, 3, e) catch unreachable;
    w.writeInt(u32, 1, e) catch unreachable;
    w.writeInt(u16, orientation, e) catch unreachable;
    w.writeInt(u16, 0, e) catch unreachable;
    w.writeInt(u32, 0, e) catch unreachable;
    return w.buffered();
}
