// SPDX-License-Identifier: MIT

//! Filter effects on a group's layer: the steps of `DrawList.FilterStep`
//! (SVG's feGaussianBlur, feOffset, feFlood, feDropShadow, feMerge,
//! feComposite) run in order over the layer's pixels.
//!
//! Spec: Filter Effects Module Level 1,
//! https://www.w3.org/TR/filter-effects-1/. Images are premultiplied
//! linear light in floats while filtered (`color-interpolation-filters`'
//! initial value, linearRGB); outside the layer is transparent black.
//! A blur of σ 2 or more is three box blurs (the spec's approximation,
//! as librsvg and browsers do), smaller ones a true Gaussian.
// ponytail: offsets move by whole pixels (rounded); fractional ones
// would resample.

const std = @import("std");
const builtin = @import("builtin");
const DrawList = @import("DrawList.zig");
const Bitmap = @import("Bitmap.zig");
const color = @import("color.zig");
const Color = color.Color;

const Step = DrawList.FilterStep;
const Input = DrawList.FilterInput;

/// Premultiplied linear light, r g b a, a pixel each.
pub const Px = [4]f32;

/// Runs `steps` over `pixels` (premultiplied ARGB8888, `w` × `h`, rows
/// `w` apart) and writes the last one's result back. The steps' lengths
/// are times `scale` in pixels.
pub fn apply(gpa: std.mem.Allocator, pixels: []u32, w: usize, h: usize, steps: []const Step, scale: f32) error{OutOfMemory}!void {
    if (steps.len == 0 or w == 0 or h == 0) return;
    const n = w * h;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try a.alloc(Px, n);
    for (source, pixels[0..n]) |*d, p| d.* = toLinear(p);
    var alpha: ?[]Px = null;
    const count = @min(steps.len, DrawList.max_filter_steps);
    var results: [DrawList.max_filter_steps][]Px = undefined;
    for (steps[0..count], 0..) |st, i| {
        const pick = struct {
            fn f(in: Input, src: []Px, al: *?[]Px, ar: std.mem.Allocator, done: []const []Px) ![]const Px {
                return switch (in) {
                    .source => src,
                    .source_alpha => al.* orelse blk: {
                        const out = try ar.alloc(Px, src.len);
                        for (out, src) |*o, s| o.* = .{ 0, 0, 0, s[3] };
                        al.* = out;
                        break :blk out;
                    },
                    // An unknown result is the one before, as SVG says.
                    .previous => if (done.len > 0) done[done.len - 1] else src,
                    .result => |k| if (k < done.len) done[k] else if (done.len > 0) done[done.len - 1] else src,
                };
            }
        }.f;
        const in = try pick(st.in, source, &alpha, a, results[0..i]);
        const out = try a.alloc(Px, n);
        switch (st.op) {
            .blur => |b| {
                @memcpy(out, in);
                try blur(a, out, w, h, b.x * scale, b.y * scale);
            },
            .offset => |o| shift(out, in, w, h, o.x * scale, o.y * scale),
            .flood => |c| @memset(out, premultiplied(c)),
            .drop_shadow => |d| {
                const tint = premultiplied(d.color);
                const shadow = try a.alloc(Px, n);
                for (shadow, in) |*s, p| s.* = .{ tint[0] * p[3], tint[1] * p[3], tint[2] * p[3], tint[3] * p[3] };
                try blur(a, shadow, w, h, d.x * scale, d.y * scale);
                shift(out, shadow, w, h, d.dx * scale, d.dy * scale);
                for (out, in) |*o, p| o.* = over(p, o.*);
            },
            .merge => |m| {
                @memset(out, .{ 0, 0, 0, 0 });
                for (m.inputs[0..@min(m.len, DrawList.max_merge)]) |mi| {
                    const layer = try pick(mi, source, &alpha, a, results[0..i]);
                    for (out, layer) |*o, p| o.* = over(p, o.*);
                }
            },
            .composite => |op| {
                const in2 = try pick(st.in2, source, &alpha, a, results[0..i]);
                for (out, in, in2) |*o, x, y| o.* = composite(op, x, y);
            },
            .saturate => |v| for (out, in) |*o, p| {
                o.* = p;
                const f = factor(v) orelse continue;
                // feColorMatrix's saturate rows (linear on premultiplied
                // values: alpha stays), then within 0..alpha.
                const r = (0.213 + 0.787 * f) * p[0] + (0.715 - 0.715 * f) * p[1] + (0.072 - 0.072 * f) * p[2];
                const g = (0.213 - 0.213 * f) * p[0] + (0.715 + 0.285 * f) * p[1] + (0.072 - 0.072 * f) * p[2];
                const b = (0.213 - 0.213 * f) * p[0] + (0.715 - 0.715 * f) * p[1] + (0.072 + 0.928 * f) * p[2];
                o.* = .{ std.math.clamp(r, 0, p[3]), std.math.clamp(g, 0, p[3]), std.math.clamp(b, 0, p[3]), p[3] };
            },
            .brightness => |v| for (out, in) |*o, p| {
                const f = factor(v) orelse 1;
                o.* = .{ @min(p[0] * f, p[3]), @min(p[1] * f, p[3]), @min(p[2] * f, p[3]), p[3] };
            },
        }
        results[i] = out;
    }
    for (pixels[0..n], results[count - 1]) |*p, v| p.* = fromLinear(v);
}

/// The most `reach` gives, in pixels.
pub const max_reach: f32 = 1 << 16;

/// How far past each side of its region `steps` read, in pixels (a
/// backdrop's copy margin, #956).
pub fn reach(steps: []const Step) f32 {
    const len = struct {
        fn f(v: f32) f32 {
            return if (std.math.isFinite(v)) @min(@abs(v), max_reach) else if (std.math.isNan(v)) 0 else max_reach;
        }
        fn sigma(v: f32) f32 {
            return if (v > 0) 3 * f(v) else 0;
        }
        /// An offset as `shift` moves it: by whole pixels.
        fn moved(v: f32) f32 {
            return @round(f(v));
        }
    };
    var r: f32 = 0;
    for (steps[0..@min(steps.len, DrawList.max_filter_steps)]) |st| r += switch (st.op) {
        .blur => |b| @max(len.sigma(b.x), len.sigma(b.y)),
        .offset => |o| @max(len.moved(o.x), len.moved(o.y)),
        .drop_shadow => |d| @max(len.moved(d.dx), len.moved(d.dy)) + @max(len.sigma(d.x), len.sigma(d.y)),
        else => 0,
    };
    return @min(r, max_reach);
}

/// The most a saturate or brightness factor counts as.
pub const max_factor: f32 = 100;

/// A saturate or brightness factor within 0..`max_factor`; null (as it
/// is) when it isn't a finite number.
fn factor(v: f32) ?f32 {
    if (!std.math.isFinite(v)) return null;
    return std.math.clamp(v, 0, max_factor);
}

/// A premultiplied sRGB ARGB8888 pixel as `Px`: premultiplied
/// linear-light channels and alpha, 0..1.
pub fn toLinear(p: u32) Px {
    const a8: u8 = @truncate(p >> 24);
    if (a8 == 0) return .{ 0, 0, 0, 0 };
    const al = @as(f32, @floatFromInt(a8)) / 255;
    var out: Px = .{ 0, 0, 0, al };
    for (0..3) |k| {
        const pre: u32 = (p >> @intCast(16 - 8 * k)) & 0xff;
        const straight: u8 = @intCast(@min(255, (pre * 255 + a8 / 2) / a8));
        out[k] = @as(f32, @floatFromInt(color.decode(straight))) / color.linear_max * al;
    }
    return out;
}

/// `toLinear` back: premultiplied linear light to a premultiplied sRGB
/// ARGB8888 pixel, held to 0..1.
pub fn fromLinear(v: Px) u32 {
    const al = std.math.clamp(v[3], 0, 1);
    const a8: u8 = @intFromFloat(@round(al * 255));
    if (a8 == 0) return 0;
    var c: Color = .{ .r = 0, .g = 0, .b = 0, .a = a8 };
    var ch: [3]u8 = undefined;
    for (0..3) |k| {
        const l = std.math.clamp(v[k] / al, 0, 1);
        ch[k] = color.encode(@intFromFloat(@round(l * color.linear_max)));
    }
    c.r = ch[0];
    c.g = ch[1];
    c.b = ch[2];
    return Bitmap.pack(c);
}

fn premultiplied(c: Color) Px {
    const al = @as(f32, @floatFromInt(c.a)) / 255;
    const lin = struct {
        fn f(v: u8) f32 {
            return @as(f32, @floatFromInt(color.decode(v))) / color.linear_max;
        }
    }.f;
    return .{ lin(c.r) * al, lin(c.g) * al, lin(c.b) * al, al };
}

/// `s` over `d`.
fn over(s: Px, d: Px) Px {
    const k = 1 - s[3];
    return .{ s[0] + d[0] * k, s[1] + d[1] * k, s[2] + d[2] * k, s[3] + d[3] * k };
}

fn composite(op: DrawList.CompositeOp, x: Px, y: Px) Px {
    // Porter-Duff: x's share and y's share.
    const fx: f32, const fy: f32 = switch (op) {
        .over => .{ 1, 1 - x[3] },
        .in => .{ y[3], 0 },
        .out => .{ 1 - y[3], 0 },
        .atop => .{ y[3], 1 - x[3] },
        .xor => .{ 1 - y[3], 1 - x[3] },
    };
    var o: Px = undefined;
    for (0..4) |k| o[k] = x[k] * fx + y[k] * fy;
    return o;
}

/// `in` moved by `dx`, `dy` (rounded to whole pixels) into `out`.
fn shift(out: []Px, in: []const Px, w: usize, h: usize, dx: f32, dy: f32) void {
    @memset(out, .{ 0, 0, 0, 0 });
    const ox = whole(dx, w);
    const oy = whole(dy, h);
    for (0..h) |y| {
        const sy = @as(i64, @intCast(y)) - oy;
        if (sy < 0 or sy >= h) continue;
        for (0..w) |x| {
            const sx = @as(i64, @intCast(x)) - ox;
            if (sx < 0 or sx >= w) continue;
            out[y * w + x] = in[@as(usize, @intCast(sy)) * w + @as(usize, @intCast(sx))];
        }
    }
}

/// `v` rounded, within the layer's size either way (not a number: 0).
fn whole(v: f32, size: usize) i64 {
    if (!std.math.isFinite(v)) return 0;
    const lim: f32 = @floatFromInt(size);
    return @intFromFloat(@round(std.math.clamp(v, -lim, lim)));
}

/// Blurs `px` (`w` × `h`) in place, standard deviations `sx`, `sy`; an
/// axis with none (0, negative, not a number) isn't blurred.
fn blur(a: std.mem.Allocator, px: []Px, w: usize, h: usize, sx: f32, sy: f32) !void {
    const line = try a.alloc(Px, @max(w, h));
    const work = try a.alloc(Px, @max(workLen(w, sx), workLen(h, sy)));
    // A narrow layer's lines through the blur's kernel, worked out once.
    const kx: ?[]f32 = if (w > 0 and direct(w, sx)) try kernelOf(a, w, sx) else null;
    const ky: ?[]f32 = if (h > 0 and direct(h, sy)) try kernelOf(a, h, sy) else null;
    if (sx > 0 and std.math.isFinite(sx)) for (0..h) |y| {
        for (0..w) |x| line[x] = px[y * w + x];
        if (kx) |k| blurDirect(line[0..w], work, k) else blurLine(line[0..w], work, sx);
        for (0..w) |x| px[y * w + x] = line[x];
    };
    if (sy > 0 and std.math.isFinite(sy)) for (0..w) |x| {
        for (0..h) |y| line[y] = px[y * w + x];
        if (ky) |k| blurDirect(line[0..h], work, k) else blurLine(line[0..h], work, sy);
        for (0..h) |y| px[y * w + x] = line[y];
    };
}

/// The room a box blur reaches past each end of the line and still
/// brings back by its later passes (two windows' reach).
// ponytail: at most `max_pad` a side; what a wider blur spreads past it
// is lost (a little fainter there than a Gaussian over a longer line).
fn padOf(sigma: f32) usize {
    const s = @min(sigma, max_sigma);
    if (!(s >= 2)) return 0;
    const d: usize = @intFromFloat(@floor(s * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
    return @min(2 * (d / 2 + 1), max_pad);
}

const max_pad = 4096;

/// The weights of a blur of `sigma` (2 or more) at offsets -(n-1)..n-1
/// (`n - 1` the middle): a unit's spread by the box passes.
fn kernelOf(a: std.mem.Allocator, n: usize, sigma: f32) ![]f32 {
    const len = 2 * n - 1;
    const line = try a.alloc(Px, len);
    defer a.free(line);
    const work = try a.alloc(Px, workLen(len, sigma));
    defer a.free(work);
    @memset(line, .{ 0, 0, 0, 0 });
    line[n - 1] = .{ 1, 0, 0, 0 };
    blurLine(line, work, sigma);
    const k = try a.alloc(f32, len);
    for (k, line) |*x, p| x.* = p[0];
    return k;
}

/// `v` blurred through `kernel` (from `kernelOf(v.len, ..)`); `work`
/// at least `v.len` long.
fn blurDirect(v: []Px, work: []Px, kernel: []const f32) void {
    const tmp = work[0..v.len];
    @memcpy(tmp, v);
    for (v, 0..) |*o, i| {
        var acc: Px = .{ 0, 0, 0, 0 };
        for (tmp, 0..) |p, j| add(&acc, p, kernel[i + v.len - 1 - j]);
        o.* = acc;
    }
}

/// Whether a line of `n` is cheaper blurred through its kernel (n² a
/// line) than by the box passes over its room past the ends.
// ponytail: between the two, a line of ~160 still visits ~160 values a
// pixel at the widest room; a closed form of the three boxes would make
// every line O(n).
fn direct(n: usize, sigma: f32) bool {
    if (!(sigma >= 2) or !std.math.isFinite(sigma)) return false;
    return n * n < 3 * (n + 2 * padOf(sigma));
}

/// What `blurLine` needs as `work` for a line of `n` at `sigma`.
fn workLen(n: usize, sigma: f32) usize {
    const s = if (std.math.isFinite(sigma) and sigma > 0) sigma else 0;
    return 2 * (n + 2 * padOf(s));
}

/// The largest standard deviation blurred as asked.
const max_sigma = 1e6;

/// Blurs one row or column in place, `work` at least `workLen(v.len,
/// sigma)` long.
fn blurLine(v: []Px, work: []Px, sigma: f32) void {
    // Capped only so the windows' sizes fit; past it every value is near
    // nothing anyway.
    const s = @min(sigma, max_sigma);
    // Too small to move anything (and its square would underflow).
    if (s < 0.01) return;
    if (s >= 2) {
        // The three boxes over the line with room past its ends, so what
        // one pass spreads there the next brings back, as over a longer
        // line (the layer's outside transparent).
        const pad = padOf(s);
        const n = v.len + 2 * pad;
        const buf = work[0..n];
        const tmp = work[n..][0..n];
        @memset(buf, .{ 0, 0, 0, 0 });
        @memcpy(buf[pad..][0..v.len], v);
        const d: usize = @intFromFloat(@floor(s * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
        if (d % 2 == 1) {
            for (0..3) |_| box(buf, tmp, d / 2, d / 2);
        } else {
            box(buf, tmp, d / 2, d / 2 - 1);
            box(buf, tmp, d / 2 - 1, d / 2);
            box(buf, tmp, d / 2, d / 2);
        }
        @memcpy(v, buf[pad..][0..v.len]);
        return;
    }
    const tmp = work[0..v.len];
    // A true Gaussian, out to 3σ.
    const r: usize = @intFromFloat(@ceil(3 * s));
    var weights: [7]f32 = undefined; // r ≤ 6 for σ < 2
    var total: f32 = 0;
    for (0..r + 1) |k| {
        const x: f32 = @floatFromInt(k);
        weights[k] = @exp(-x * x / (2 * s * s));
        total += if (k == 0) weights[k] else 2 * weights[k];
    }
    @memcpy(tmp, v);
    for (v, 0..) |*o, i| {
        var acc: Px = .{ 0, 0, 0, 0 };
        for (0..r + 1) |k| {
            const wk = weights[k] / total;
            if (i >= k) add(&acc, tmp[i - k], wk);
            if (k > 0 and i + k < tmp.len) add(&acc, tmp[i + k], wk);
        }
        o.* = acc;
    }
}

fn add(acc: *Px, p: Px, wk: f32) void {
    for (0..4) |c| acc[c] += p[c] * wk;
}

/// A box blur in place: each value the mean of `left` before it,
/// itself and `right` after it (outside: transparent).
/// Values a box pass visits, for tests.
var box_visits: usize = 0;

fn box(v: []Px, tmp: []Px, left: usize, right: usize) void {
    if (builtin.is_test) box_visits += v.len;
    @memcpy(tmp, v);
    const n = left + right + 1;
    const inv = 1 / @as(f32, @floatFromInt(n));
    var acc: Px = .{ 0, 0, 0, 0 };
    // The window for i = 0: [-left, right].
    for (0..@min(right + 1, tmp.len)) |k| add(&acc, tmp[k], 1);
    for (v, 0..) |*o, i| {
        for (0..4) |c| o[c] = acc[c] * inv;
        // Slide: add i + right + 1, drop i - left.
        if (i + right + 1 < tmp.len) add(&acc, tmp[i + right + 1], 1);
        if (i >= left) add(&acc, tmp[i - left], -1);
    }
}

const testing = std.testing;

test "a box blur of an impulse spreads it evenly over its window" {
    var v: [9]Px = @splat(.{ 0, 0, 0, 0 });
    v[4] = .{ 0, 0, 0, 1 };
    var tmp: [9]Px = undefined;
    box(&v, &tmp, 1, 1);
    for (v, 0..) |p, i| try testing.expectApproxEqAbs(@as(f32, if (i >= 3 and i <= 5) 1.0 / 3.0 else 0), p[3], 1e-6);
}

test "blurs keep what they spread: the sum stays when nothing falls off the ends" {
    for ([_]f32{ 0.5, 1, 1.9, 2, 3.3, 6 }) |sigma| {
        var v: [64]Px = @splat(.{ 0, 0, 0, 0 });
        v[32] = .{ 0.5, 0.25, 0, 1 };
        const work = try testing.allocator.alloc(Px, workLen(v.len, sigma));
        defer testing.allocator.free(work);
        blurLine(&v, work, sigma);
        var sum: f32 = 0;
        for (v) |p| sum += p[3];
        try testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-4);
        try testing.expect(v[32][3] < 1);
    }
}

test "a blur far wider than a narrow layer does no work across room past its ends, line by line" {
    // 1 × 2048, σ 3000 across: each line one pixel, its room 4096 a side.
    const px = try testing.allocator.alloc(Px, 2048);
    defer testing.allocator.free(px);
    for (px, 0..) |*p, i| p.* = .{ 0, 0, 0, if (i % 2 == 0) 1 else 0 };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    box_visits = 0;
    try blur(arena.allocator(), px, 1, 2048, 3000, 0);
    try testing.expect(box_visits < 100_000);
    // As the box passes give it.
    var one = [1]Px{.{ 0, 0, 0, 1 }};
    const work = try testing.allocator.alloc(Px, workLen(1, 3000));
    defer testing.allocator.free(work);
    blurLine(&one, work, 3000);
    try testing.expectApproxEqAbs(one[0][3], px[0][3], 1e-6);
}

test "a narrow line blurred through its kernel blurs as the box passes do" {
    const v0 = [5]Px{ .{ 0, 0, 0, 1 }, .{ 0.2, 0, 0, 0.5 }, .{ 0, 0, 0, 0 }, .{ 0, 0.3, 0, 0.3 }, .{ 0, 0, 0, 1 } };
    for ([_]f32{ 2, 3.3, 10, 40 }) |sigma| {
        var a = v0;
        const work = try testing.allocator.alloc(Px, workLen(a.len, sigma));
        defer testing.allocator.free(work);
        blurLine(&a, work, sigma);
        const k = try kernelOf(testing.allocator, a.len, sigma);
        defer testing.allocator.free(k);
        var b = v0;
        blurDirect(&b, work, k);
        for (a, b) |x, y| for (0..4) |c| try testing.expectApproxEqAbs(x[c], y[c], 1e-5);
    }
}

test "pixels through linear light and back are as they were" {
    for ([_]u32{ 0, 0xff000000, 0xffffffff, 0xff336699, 0x80402010, 0x01010101 }) |p| {
        try testing.expectEqual(p, fromLinear(toLinear(p)));
    }
}

test "a blur wider than its line keeps its strength; one too small to show leaves the line as it is" {
    // A one-pixel line, σ 10: the pixel spread as over a long line, not as σ 1.
    var one = [1]Px{.{ 0, 0, 0, 1 }};
    const work = try testing.allocator.alloc(Px, workLen(201, 10));
    defer testing.allocator.free(work);
    blurLine(&one, work, 10);
    var long: [201]Px = @splat(.{ 0, 0, 0, 0 });
    long[100] = .{ 0, 0, 0, 1 };
    blurLine(&long, work, 10);
    // As the long line's middle: what spread past the ends between the
    // passes comes back (271/6859; it was 1/6859 cut at each pass).
    try testing.expectApproxEqAbs(long[100][3], one[0][3], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 271.0 / 6859.0), one[0][3], 1e-6);
    // σ 1e-30: no NaN, the line unchanged.
    var v = [3]Px{ .{ 0, 0, 0, 0 }, .{ 0.5, 0.25, 0, 1 }, .{ 0, 0, 0, 0 } };
    blurLine(&v, work, 1e-30);
    try testing.expectEqual(Px{ 0.5, 0.25, 0, 1 }, v[1]);
    try testing.expectEqual(Px{ 0, 0, 0, 0 }, v[0]);
}

test "hostile values: not a number, huge offsets and blurs, a result named before it's made" {
    var px: [16]u32 = @splat(0xffffffff);
    const nan = std.math.nan(f32);
    const steps = [_]Step{
        .{ .op = .{ .blur = .{ .x = nan, .y = std.math.inf(f32) } } },
        .{ .op = .{ .offset = .{ .x = 1e30, .y = nan } } },
        .{ .in = .{ .result = 9 }, .op = .{ .blur = .{ .x = 1e9, .y = 1e9 } } },
        .{ .op = .{ .drop_shadow = .{ .dx = -1e30, .dy = 0, .x = nan, .y = 3, .color = .hex(0xff0000) } } },
    };
    try apply(testing.allocator, &px, 4, 4, &steps, 1);
}

test "lengths are times the scale in pixels" {
    var px: [16]u32 = @splat(0);
    px[0] = 0xffffffff;
    const steps = [_]Step{.{ .op = .{ .offset = .{ .x = 1, .y = 1 } } }};
    try apply(testing.allocator, &px, 4, 4, &steps, 2);
    try testing.expectEqual(0xffffffff, px[2 * 4 + 2]);
    try testing.expectEqual(0, px[0]);
}

test "#956: saturate 0 makes gray, 1 leaves colors, 2 makes them richer" {
    var px = [_]u32{ 0xffff0000, 0xff336699 };
    try apply(testing.allocator, &px, 2, 1, &.{.{ .op = .{ .saturate = 0 } }}, 1);
    for (px) |p| {
        try testing.expectEqual(p >> 16 & 0xff, p >> 8 & 0xff);
        try testing.expectEqual(p >> 8 & 0xff, p & 0xff);
        try testing.expectEqual(0xff, p >> 24);
    }
    // Pure red's luminance (0.213 of linear white) as gray.
    try testing.expectApproxEqAbs(@as(f32, 0.213), toLinear(px[0])[0], 0.004);
    var same = [_]u32{ 0xff336699, 0x80402010 };
    try apply(testing.allocator, &same, 2, 1, &.{.{ .op = .{ .saturate = 1 } }}, 1);
    try testing.expectEqualSlices(u32, &.{ 0xff336699, 0x80402010 }, &same);
    var rich = [_]u32{0xff6080a0};
    try apply(testing.allocator, &rich, 1, 1, &.{.{ .op = .{ .saturate = 2 } }}, 1);
    try testing.expect((rich[0] & 0xff) > 0xa0 and (rich[0] >> 16 & 0xff) < 0x60);
}

test "#956: brightness scales colors in linear light; alpha stays" {
    var px = [_]u32{ 0xffffffff, 0xff336699, 0x80402010 };
    const before = [_]Px{ toLinear(px[0]), toLinear(px[1]), toLinear(px[2]) };
    try apply(testing.allocator, &px, 3, 1, &.{.{ .op = .{ .brightness = 0.5 } }}, 1);
    for (px, before) |p, b| {
        const v = toLinear(p);
        for (0..3) |k| try testing.expectApproxEqAbs(b[k] / 2, v[k], 0.004);
        try testing.expectEqual(b[3], v[3]);
    }
    var black_ = [_]u32{0xff336699};
    try apply(testing.allocator, &black_, 1, 1, &.{.{ .op = .{ .brightness = 0 } }}, 1);
    try testing.expectEqual(0xff000000, black_[0]);
    // Past 1 clipped at white, never past the alpha.
    var bright = [_]u32{0x80808080};
    try apply(testing.allocator, &bright, 1, 1, &.{.{ .op = .{ .brightness = 50 } }}, 1);
    try testing.expectEqual(0x80808080, bright[0]);
    // Held to the alpha within the chain too: white (as it was), then
    // halved.
    var chained = [_]u32{0x80808080};
    var held = [_]u32{0x80808080};
    try apply(testing.allocator, &chained, 1, 1, &.{ .{ .op = .{ .brightness = 50 } }, .{ .op = .{ .brightness = 0.5 } } }, 1);
    try apply(testing.allocator, &held, 1, 1, &.{.{ .op = .{ .brightness = 0.5 } }}, 1);
    try testing.expectEqual(held[0], chained[0]);
}

test "#956: saturate and brightness that aren't numbers, infinite or negative change nothing or clamp" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    for ([_]f32{ nan, inf, -inf }) |v| {
        var px = [_]u32{ 0xff336699, 0x80402010 };
        try apply(testing.allocator, &px, 2, 1, &.{ .{ .op = .{ .saturate = v } }, .{ .op = .{ .brightness = v } } }, 1);
        try testing.expectEqualSlices(u32, &.{ 0xff336699, 0x80402010 }, &px);
    }
    // Negative: as 0.
    var neg = [_]u32{0xff336699};
    try apply(testing.allocator, &neg, 1, 1, &.{.{ .op = .{ .brightness = -3 } }}, 1);
    try testing.expectEqual(0xff000000, neg[0]);
    var neg_sat = [_]u32{0xff336699};
    var gray = [_]u32{0xff336699};
    try apply(testing.allocator, &neg_sat, 1, 1, &.{.{ .op = .{ .saturate = -1 } }}, 1);
    try apply(testing.allocator, &gray, 1, 1, &.{.{ .op = .{ .saturate = 0 } }}, 1);
    try testing.expectEqual(gray[0], neg_sat[0]);
    // Huge: held to `max_factor`, no NaN.
    var huge = [_]u32{ 0xff808080, 0xff336699 };
    try apply(testing.allocator, &huge, 2, 1, &.{.{ .op = .{ .saturate = 1e30 } }}, 1);
    try testing.expectEqual(0xff808080, huge[0]);
    // A richer color held to the alpha before the next step reads it.
    var rich = [_]u32{0x80802010};
    var capped = [_]u32{0x80802010};
    try apply(testing.allocator, &rich, 1, 1, &.{ .{ .op = .{ .saturate = 3 } }, .{ .op = .{ .brightness = 0.25 } } }, 1);
    try apply(testing.allocator, &capped, 1, 1, &.{ .{ .op = .{ .saturate = 3 } }, .{ .op = .{ .brightness = 1 } }, .{ .op = .{ .brightness = 0.25 } } }, 1);
    try testing.expectEqual(capped[0], rich[0]);
}

test "#956: how far a filter reads past its region" {
    try testing.expectEqual(@as(f32, 0), reach(&.{}));
    try testing.expectEqual(@as(f32, 12), reach(&.{.{ .op = .{ .blur = .{ .x = 4, .y = 2 } } }}));
    try testing.expectEqual(@as(f32, 12 + 5), reach(&.{ .{ .op = .{ .blur = .{ .x = 4, .y = 2 } } }, .{ .op = .{ .saturate = 0 } }, .{ .op = .{ .offset = .{ .x = -5, .y = 1 } } } }));
    try testing.expectEqual(@as(f32, 3 + 6), reach(&.{.{ .op = .{ .drop_shadow = .{ .dx = 3, .dy = 0, .x = 0, .y = 2, .color = .hex(0) } } }}));
    // Not numbers nothing; huge held.
    try testing.expectEqual(@as(f32, 0), reach(&.{.{ .op = .{ .blur = .{ .x = std.math.nan(f32), .y = -1 } } }}));
    try testing.expectEqual(max_reach, reach(&.{.{ .op = .{ .blur = .{ .x = 1e30, .y = std.math.inf(f32) } } }}));
    try testing.expectEqual(@as(f32, 7), reach(&.{.{ .op = .{ .offset = .{ .x = 2, .y = -7 } } }}));
    try testing.expectEqual(max_reach, reach(&.{.{ .op = .{ .offset = .{ .x = 0, .y = std.math.inf(f32) } } }}));
    // Each offset moves by whole pixels: sixteen half-pixel steps move 16.
    const half: Step = .{ .op = .{ .offset = .{ .x = 0.5, .y = 0 } } };
    const halves: [16]Step = @splat(half);
    try testing.expectEqual(@as(f32, 16), reach(&halves));
    try testing.expectEqual(@as(f32, 1 + 6), reach(&.{.{ .op = .{ .drop_shadow = .{ .dx = 0.5, .dy = 0, .x = 0, .y = 2, .color = .hex(0) } } }}));
}
