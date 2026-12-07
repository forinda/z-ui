// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! PDF functions: numbers in, numbers out. Shadings take their colors
//! from them, and Separation and DeviceN color spaces their tints. Four
//! kinds: sampled (a table, interpolated), exponential (between two
//! values), stitching (other functions over pieces of the domain), and
//! PostScript calculator (a little stack program).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 7.10 Functions.
//!
//! Untrusted input: tables, programs and nesting are capped, and a
//! program runs a bounded number of steps on a bounded stack.
//! ponytail: a sampled function of several inputs takes the nearest
//! sample rather than interpolating; one input interpolates.

const std = @import("std");
const File = @import("File.zig");
const syntax = @import("syntax.zig");
const test_pdf = @import("test_pdf.zig");
const testing = std.testing;

/// Most inputs and outputs a function has.
pub const max_io = 16;
/// Deepest stitching nesting.
const max_depth = 8;
/// Most samples a sampled function's table may hold.
const max_samples = 1 << 20;
/// Most operators in a calculator program, and steps per evaluation.
const max_program = 1 << 14;
const max_steps = 1 << 16;
/// Calculator stack depth (the spec's limit is 100).
const max_stack = 100;

/// Why a function couldn't be read: only memory; a broken one is null.
pub const Error = File.Error;

/// A parsed function, in the memory `parse` was given.
pub const Function = struct {
    /// Each input's [min, max].
    domain: []const [2]f32,
    /// Each output's [min, max], if clipped.
    range: ?[]const [2]f32,
    outputs: usize,
    kind: union(enum) {
        sampled: struct { size: []const u32, bits: u8, encode: []const [2]f32, decode: []const [2]f32, data: []const u8 },
        exponential: struct { c0: []const f32, c1: []const f32, n: f32 },
        stitching: struct { fns: []const Function, bounds: []const f32, encode: []const [2]f32 },
        calculator: []const Op,
    },

    /// `in` (one per input) to `out` (at least `outputs` long). A
    /// calculator program that fails leaves zeros, clipped to the range.
    pub fn eval(f: *const Function, in: []const f32, out: []f32) void {
        var x: [max_io]f32 = @splat(0);
        for (f.domain, 0..) |d, i| x[i] = clip(if (i < in.len) in[i] else 0, d);
        const n = @min(f.outputs, out.len);
        switch (f.kind) {
            .exponential => |e| {
                const t = std.math.pow(f32, x[0], e.n);
                for (0..n) |i| out[i] = e.c0[i] + t * (e.c1[i] - e.c0[i]);
            },
            .stitching => |s| {
                var k: usize = 0;
                while (k < s.bounds.len and x[0] >= s.bounds[k]) k += 1;
                const lo = if (k == 0) f.domain[0][0] else s.bounds[k - 1];
                const hi = if (k == s.bounds.len) f.domain[0][1] else s.bounds[k];
                const y = interpolate(x[0], lo, hi, s.encode[k][0], s.encode[k][1]);
                s.fns[k].eval(&.{y}, out[0..n]);
            },
            .sampled => |s| sample(f, s, x[0..f.domain.len], out[0..n]),
            .calculator => |prog| {
                var stack: Stack = .{};
                for (x[0..f.domain.len]) |v| stack.push(.{ .num = v }) catch {};
                var steps: usize = 0;
                run(prog, &stack, &steps) catch {
                    stack.n = 0;
                };
                // The outputs are the stack's last values, bottom first.
                for (0..n) |i| {
                    const at = (stack.n + i) -| n;
                    out[i] = if (stack.n >= n and at < stack.n) stack.items[at].float() else 0;
                }
            },
        }
        if (f.range) |r| for (out[0..@min(n, r.len)], r[0..@min(n, r.len)]) |*o, rr| {
            o.* = clip(o.*, rr);
        };
    }
};

fn clip(v: f32, r: [2]f32) f32 {
    if (!std.math.isFinite(v)) return r[0];
    return std.math.clamp(v, @min(r[0], r[1]), @max(r[0], r[1]));
}

fn interpolate(x: f32, x0: f32, x1: f32, y0: f32, y1: f32) f32 {
    if (x1 == x0) return y0;
    return y0 + (x - x0) * (y1 - y0) / (x1 - x0);
}

fn sample(f: *const Function, s: anytype, x: []const f32, out: []f32) void {
    // Each input to a place in the table; the first interpolates.
    var idx: [max_io]u32 = undefined;
    var frac: f32 = 0;
    for (x, 0..) |v, i| {
        const max: f32 = @floatFromInt(s.size[i] - 1);
        const e = std.math.clamp(interpolate(v, f.domain[i][0], f.domain[i][1], s.encode[i][0], s.encode[i][1]), 0, max);
        idx[i] = @intFromFloat(if (i == 0) @floor(e) else @round(e));
        if (i == 0) frac = e - @floor(e);
    }
    var base: u64 = 0;
    var stride: u64 = 1;
    for (0..x.len) |i| {
        base += idx[i] * stride;
        stride *= s.size[i];
    }
    const next: u64 = if (idx[0] + 1 < s.size[0]) base + 1 else base;
    const maxv: f32 = @floatFromInt((@as(u64, 1) << @intCast(s.bits)) - 1);
    for (out, 0..) |*o, j| {
        const a = read(s.data, (base * f.outputs + j) * s.bits, s.bits);
        const b = read(s.data, (next * f.outputs + j) * s.bits, s.bits);
        const v = (@as(f32, @floatFromInt(a)) * (1 - frac) + @as(f32, @floatFromInt(b)) * frac) / maxv;
        o.* = s.decode[j][0] + v * (s.decode[j][1] - s.decode[j][0]);
    }
}

/// `bits` bits at bit offset `at`, most significant first; 0 past the end.
fn read(data: []const u8, at: u64, bits: u8) u32 {
    var v: u32 = 0;
    for (0..bits) |k| {
        const bit = at + k;
        const byte = bit / 8;
        if (byte >= data.len) return 0;
        v = v << 1 | ((data[@intCast(byte)] >> @intCast(7 - bit % 8)) & 1);
    }
    return v;
}

fn numbers(file: *File, a: std.mem.Allocator, o: ?syntax.Object, out: *std.ArrayList(f32), max: usize) Error!bool {
    const arr = try file.resolve(o orelse return false);
    if (arr != .array or arr.array.len > max) return false;
    for (arr.array) |e| {
        const v = (try file.resolve(e)).number() orelse return false;
        if (!std.math.isFinite(v)) return false;
        try out.append(a, @floatCast(v));
    }
    return true;
}

fn pairs(file: *File, a: std.mem.Allocator, o: ?syntax.Object) Error!?[]const [2]f32 {
    var list: std.ArrayList(f32) = .empty;
    if (!try numbers(file, a, o, &list, 2 * max_io) or list.items.len % 2 != 0 or list.items.len == 0) return null;
    return @ptrCast(list.items);
}

/// Reads the function `o` (a dictionary or stream, or a reference to
/// one), allocating with `a`; null if it's broken or of an unknown type.
pub fn parse(file: *File, a: std.mem.Allocator, o: syntax.Object) Error!?Function {
    var nodes: usize = 0;
    return parseDepth(file, a, o, 0, &nodes);
}

/// Most functions one `parse` reads, stitched pieces included: shared
/// pieces are read again each time, so a tree could be vast.
const max_nodes = 1024;

fn parseDepth(file: *File, a: std.mem.Allocator, o: syntax.Object, depth: usize, nodes: *usize) Error!?Function {
    if (depth > max_depth or nodes.* >= max_nodes) return null;
    nodes.* += 1;
    const obj = try file.resolve(o);
    const d: syntax.Dict = switch (obj) {
        .dict => |d| d,
        .stream => |s| s.dict,
        else => return null,
    };
    const typ = (try file.resolve(d.get("FunctionType") orelse return null)).number() orelse return null;
    const domain = try pairs(file, a, d.get("Domain")) orelse return null;
    const range = try pairs(file, a, d.get("Range"));
    var f: Function = .{ .domain = domain, .range = range, .outputs = if (range) |r| r.len else 0, .kind = undefined };
    switch (@as(i64, @intFromFloat(std.math.clamp(typ, -1, 9)))) {
        0 => {
            if (obj != .stream or range == null) return null;
            const m = domain.len;
            const size = try a.alloc(u32, m);
            var sizes: std.ArrayList(f32) = .empty;
            if (!try numbers(file, a, d.get("Size"), &sizes, max_io) or sizes.items.len != m) return null;
            var total: u64 = f.outputs;
            for (size, sizes.items) |*s, v| {
                if (v < 1 or v > max_samples) return null;
                s.* = @intFromFloat(v);
                total *= s.*;
                if (total > max_samples) return null;
            }
            const bits_f = (try file.resolve(d.get("BitsPerSample") orelse return null)).number() orelse return null;
            const bits: u8 = switch (@as(i64, @intFromFloat(std.math.clamp(bits_f, 0, 64)))) {
                1, 2, 4, 8, 12, 16, 24, 32 => |b| @intCast(b),
                else => return null,
            };
            const encode = try pairs(file, a, d.get("Encode")) orelse enc: {
                const e = try a.alloc([2]f32, m);
                for (e, size) |*x, s| x.* = .{ 0, @floatFromInt(s - 1) };
                break :enc e;
            };
            const decode = try pairs(file, a, d.get("Decode")) orelse range.?;
            if (encode.len < m or decode.len < f.outputs) return null;
            const data = (file.decode(a, obj.stream, max_samples * 4) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            }).data;
            f.kind = .{ .sampled = .{ .size = size, .bits = bits, .encode = encode, .decode = decode, .data = data } };
        },
        2 => {
            if (domain.len != 1) return null;
            var c0: std.ArrayList(f32) = .empty;
            var c1: std.ArrayList(f32) = .empty;
            if (!try numbers(file, a, d.get("C0"), &c0, max_io)) try c0.append(a, 0);
            if (!try numbers(file, a, d.get("C1"), &c1, max_io)) try c1.append(a, 1);
            if (c0.items.len != c1.items.len or c0.items.len == 0) return null;
            const n = (try file.resolve(d.get("N") orelse return null)).number() orelse return null;
            if (!std.math.isFinite(n)) return null;
            f.outputs = c0.items.len;
            f.kind = .{ .exponential = .{ .c0 = c0.items, .c1 = c1.items, .n = @floatCast(n) } };
        },
        3 => {
            if (domain.len != 1) return null;
            const fns_obj = try file.resolve(d.get("Functions") orelse return null);
            if (fns_obj != .array or fns_obj.array.len == 0 or fns_obj.array.len > 256) return null;
            const fns = try a.alloc(Function, fns_obj.array.len);
            for (fns, fns_obj.array) |*x, e| {
                x.* = try parseDepth(file, a, e, depth + 1, nodes) orelse return null;
                if (x.outputs == 0 or x.outputs > max_io) return null;
            }
            var bounds: std.ArrayList(f32) = .empty;
            if (!try numbers(file, a, d.get("Bounds"), &bounds, 256) or bounds.items.len != fns.len - 1) return null;
            // A pair per piece: as many as there are functions (up to
            // 256), not held to the inputs' cap as Domain and Range are.
            var enc: std.ArrayList(f32) = .empty;
            if (!try numbers(file, a, d.get("Encode"), &enc, 2 * fns.len) or enc.items.len != 2 * fns.len) return null;
            const encode: []const [2]f32 = @ptrCast(enc.items);
            if (f.outputs == 0) f.outputs = fns[0].outputs;
            for (fns) |x| if (x.outputs < f.outputs) return null;
            f.kind = .{ .stitching = .{ .fns = fns, .bounds = bounds.items, .encode = encode } };
        },
        4 => {
            if (obj != .stream or range == null) return null;
            const text = (file.decode(a, obj.stream, 1 << 20) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            }).data;
            f.kind = .{ .calculator = try compile(a, text) orelse return null };
        },
        else => return null,
    }
    if (f.outputs == 0 or f.outputs > max_io or domain.len > max_io) return null;
    return f;
}

/// A calculator program's step: a number, an operator, or `if`/`ifelse`
/// with where their procedures end (`skip` steps past the jump).
const Op = union(enum) {
    num: f32,
    op: Operator,
    /// Pops a condition; false jumps over the next `then` steps.
    if_: u32,
    /// Jumps forward `n` steps (the end of a true branch).
    jump: u32,
};

const Operator = enum { abs, add, atan, ceiling, cos, cvi, cvr, div, exp, floor, idiv, ln, log, mod, mul, neg, round, sin, sqrt, sub, truncate, @"and", bitshift, eq, false, ge, gt, le, lt, ne, not, @"or", true, xor, copy, dup, exch, index, pop, roll };

/// Compiles `{ ... }` into steps; null if it doesn't read.
fn compile(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const Op {
    var ops: std.ArrayList(Op) = .empty;
    var i: usize = 0;
    // Skip to the program's opening brace.
    while (i < text.len and text[i] != '{') i += 1;
    if (i == text.len) return null;
    i += 1;
    if (!try block(a, text, &i, &ops, 0)) return null;
    return ops.items;
}

/// Compiles up to the matching `}`; then `if`/`ifelse` after procedures.
fn block(a: std.mem.Allocator, text: []const u8, i: *usize, ops: *std.ArrayList(Op), depth: usize) error{OutOfMemory}!bool {
    if (depth > 32) return false;
    // Procedures waiting for their if/ifelse: start and end in `ops`.
    var procs: [2]?[2]usize = .{ null, null };
    while (i.* < text.len) {
        const c = text[i.*];
        if (syntax.Parser.isSpaceByte(c)) {
            i.* += 1;
            continue;
        }
        if (ops.items.len >= max_program) return false;
        if (c == '}') {
            i.* += 1;
            return procs[0] == null;
        }
        if (c == '{') {
            i.* += 1;
            const start = ops.items.len;
            if (!try block(a, text, i, ops, depth + 1)) return false;
            if (procs[0] == null) procs[0] = .{ start, ops.items.len } else if (procs[1] == null) procs[1] = .{ start, ops.items.len } else return false;
            continue;
        }
        const start = i.*;
        while (i.* < text.len and !syntax.Parser.isSpaceByte(text[i.*]) and text[i.*] != '{' and text[i.*] != '}') i.* += 1;
        const word = text[start..i.*];
        if (std.mem.eql(u8, word, "if") or std.mem.eql(u8, word, "ifelse")) {
            const p0 = procs[0] orelse return false;
            const two = std.mem.eql(u8, word, "ifelse");
            if (two != (procs[1] != null)) return false;
            // The procedures are already compiled in place; put the
            // condition's jump in front of the first, and with ifelse a
            // jump over the second at the end of the first.
            const then_len = p0[1] - p0[0] + @intFromBool(two);
            try ops.insert(a, p0[0], .{ .if_ = @intCast(then_len) });
            if (procs[1]) |p1| try ops.insert(a, p0[1] + 1, .{ .jump = @intCast(p1[1] - p1[0]) });
            procs = .{ null, null };
            continue;
        }
        if (procs[0] != null) return false; // a procedure not used by if
        if (std.meta.stringToEnum(Operator, word)) |op| {
            try ops.append(a, .{ .op = op });
        } else {
            const v = std.fmt.parseFloat(f32, word) catch return false;
            if (!std.math.isFinite(v)) return false;
            try ops.append(a, .{ .num = v });
        }
    }
    return false;
}

const Value = union(enum) {
    num: f32,
    boolean: bool,
    fn float(v: Value) f32 {
        return switch (v) {
            .num => |n| n,
            .boolean => |b| @floatFromInt(@intFromBool(b)),
        };
    }
};

const Stack = struct {
    items: [max_stack]Value = undefined,
    n: usize = 0,
    fn push(s: *Stack, v: Value) !void {
        if (s.n == max_stack) return error.Overflow;
        s.items[s.n] = v;
        s.n += 1;
    }
    fn pop(s: *Stack) !Value {
        if (s.n == 0) return error.Underflow;
        s.n -= 1;
        return s.items[s.n];
    }
    fn num(s: *Stack) !f32 {
        return switch (try s.pop()) {
            .num => |n| n,
            .boolean => error.Type,
        };
    }
    fn int(s: *Stack) !i32 {
        const v = try s.num();
        if (!(@abs(v) < 1 << 30)) return error.Range;
        return @intFromFloat(@trunc(v));
    }
};

fn run(prog: []const Op, s: *Stack, steps: *usize) !void {
    var pc: usize = 0;
    while (pc < prog.len) : (pc += 1) {
        steps.* += 1;
        if (steps.* > max_steps) return error.TooLong;
        switch (prog[pc]) {
            .num => |v| try s.push(.{ .num = v }),
            .if_ => |skip| switch (try s.pop()) {
                .boolean => |b| if (!b) {
                    pc += skip;
                },
                .num => return error.Type,
            },
            .jump => |n| pc += n,
            .op => |op| try apply(op, s),
        }
    }
}

fn apply(op: Operator, s: *Stack) !void {
    switch (op) {
        .abs, .ceiling, .cos, .cvi, .cvr, .floor, .ln, .log, .neg, .round, .sin, .sqrt, .truncate => {
            const x = try s.num();
            const y: f32 = switch (op) {
                .abs => @abs(x),
                .ceiling => @ceil(x),
                .floor => @floor(x),
                .round => @floor(x + 0.5),
                .truncate, .cvi => @trunc(x),
                .cvr => x,
                .neg => -x,
                .sqrt => if (x < 0) return error.Range else @sqrt(x),
                .sin => @sin(x * std.math.pi / 180),
                .cos => @cos(x * std.math.pi / 180),
                .ln => if (x <= 0) return error.Range else @log(x),
                .log => if (x <= 0) return error.Range else @log10(x),
                else => unreachable,
            };
            try s.push(.{ .num = y });
        },
        .add, .sub, .mul, .div, .atan, .exp => {
            const b = try s.num();
            const a = try s.num();
            const y: f32 = switch (op) {
                .add => a + b,
                .sub => a - b,
                .mul => a * b,
                .div => if (b == 0) return error.Range else a / b,
                .exp => std.math.pow(f32, a, b),
                .atan => atan: {
                    var deg = std.math.atan2(a, b) * 180 / std.math.pi;
                    if (deg < 0) deg += 360;
                    break :atan deg;
                },
                else => unreachable,
            };
            if (!std.math.isFinite(y)) return error.Range;
            try s.push(.{ .num = y });
        },
        .idiv, .mod, .bitshift => {
            const b = try s.int();
            const a = try s.int();
            const y: i32 = switch (op) {
                .idiv => if (b == 0) return error.Range else @divTrunc(a, b),
                .mod => if (b == 0) return error.Range else @rem(a, b),
                .bitshift => if (b >= 0) (if (b > 31) 0 else a << @intCast(b)) else (if (b < -31) 0 else a >> @intCast(-b)),
                else => unreachable,
            };
            try s.push(.{ .num = @floatFromInt(y) });
        },
        .eq, .ne, .gt, .ge, .lt, .le => {
            const b = (try s.pop()).float();
            const a = (try s.pop()).float();
            try s.push(.{ .boolean = switch (op) {
                .eq => a == b,
                .ne => a != b,
                .gt => a > b,
                .ge => a >= b,
                .lt => a < b,
                .le => a <= b,
                else => unreachable,
            } });
        },
        .@"and", .@"or", .xor => {
            const b = try s.pop();
            const a = try s.pop();
            if (a == .boolean and b == .boolean) {
                try s.push(.{ .boolean = switch (op) {
                    .@"and" => a.boolean and b.boolean,
                    .@"or" => a.boolean or b.boolean,
                    else => a.boolean != b.boolean,
                } });
            } else {
                const x: i32 = @intFromFloat(std.math.clamp(@trunc(a.float()), -1e9, 1e9));
                const y: i32 = @intFromFloat(std.math.clamp(@trunc(b.float()), -1e9, 1e9));
                try s.push(.{ .num = @floatFromInt(switch (op) {
                    .@"and" => x & y,
                    .@"or" => x | y,
                    else => x ^ y,
                }) });
            }
        },
        .not => switch (try s.pop()) {
            .boolean => |b| try s.push(.{ .boolean = !b }),
            .num => |n| try s.push(.{ .num = @floatFromInt(~@as(i32, @intFromFloat(std.math.clamp(@trunc(n), -1e9, 1e9)))) }),
        },
        .true => try s.push(.{ .boolean = true }),
        .false => try s.push(.{ .boolean = false }),
        .dup => {
            const v = try s.pop();
            try s.push(v);
            try s.push(v);
        },
        .pop => _ = try s.pop(),
        .exch => {
            const b = try s.pop();
            const a = try s.pop();
            try s.push(b);
            try s.push(a);
        },
        .copy => {
            const n = try s.int();
            if (n < 0 or n > s.n) return error.Range;
            const from = s.n - @as(usize, @intCast(n));
            for (0..@intCast(n)) |k| try s.push(s.items[from + k]);
        },
        .index => {
            const n = try s.int();
            if (n < 0 or n >= s.n) return error.Range;
            try s.push(s.items[s.n - 1 - @as(usize, @intCast(n))]);
        },
        .roll => {
            const j = try s.int();
            const n = try s.int();
            if (n < 0 or n > s.n) return error.Range;
            if (n == 0) return;
            const un: usize = @intCast(n);
            const part = s.items[s.n - un .. s.n];
            const shift: usize = @intCast(@mod(j, n));
            std.mem.rotate(Value, part, un - shift);
        },
    }
}

fn testFunction(arena: *std.heap.ArenaAllocator, objects: []const []const u8) !Function {
    const a = arena.allocator();
    const all = try std.mem.concat(a, []const u8, &.{ &.{"<< /Type /Catalog /Pages 99 0 R >>"}, objects });
    const file = try a.create(File);
    file.* = try File.open(a, try test_pdf.build(a, .{ .objects = all }), .{});
    return (try parse(file, a, .{ .ref = .{ .num = 2, .gen = 0 } })) orelse error.TestNoFunction;
}

fn eval1(f: *const Function, x: f32) [max_io]f32 {
    var out: [max_io]f32 = @splat(0);
    f.eval(&.{x}, &out);
    return out;
}

test "exponential: between C0 and C1, with N" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try testFunction(&arena, &.{"<< /FunctionType 2 /Domain [0 1] /C0 [1 0 0] /C1 [0 0 1] /N 2 >>"});
    try testing.expectEqual(3, f.outputs);
    const y = eval1(&f, 0.5);
    try testing.expectApproxEqAbs(0.75, y[0], 1e-6);
    try testing.expectApproxEqAbs(0.25, y[2], 1e-6);
    try testing.expectEqual(1, eval1(&f, -3)[0]); // clipped to the domain
    // Defaults: C0 [0], C1 [1].
    const g = try testFunction(&arena, &.{"<< /FunctionType 2 /Domain [0 1] /N 1 >>"});
    try testing.expectApproxEqAbs(0.3, eval1(&g, 0.3)[0], 1e-6);
}

test "stitching: pieces of the domain, each encoded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try testFunction(&arena, &.{
        "<< /FunctionType 3 /Domain [0 1] /Functions [3 0 R 3 0 R] /Bounds [0.5] /Encode [0 1 1 0] >>",
        "<< /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >>",
    });
    try testing.expectApproxEqAbs(0.5, eval1(&f, 0.25)[0], 1e-6);
    try testing.expectApproxEqAbs(1, eval1(&f, 0.5)[0], 1e-6);
    try testing.expectApproxEqAbs(0.5, eval1(&f, 0.75)[0], 1e-6);
}

test "sampled: a table interpolated, Encode and Decode, several bits per sample" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try testFunction(&arena, &.{
        "<< /FunctionType 0 /Domain [0 1] /Range [0 1 0 1] /Size [3] /BitsPerSample 8 /Length 6 >>\nstream\n\x00\xff\xff\x00\x00\xff\nendstream",
    });
    try testing.expectEqual(2, f.outputs);
    try testing.expectApproxEqAbs(0.5, eval1(&f, 0.25)[0], 1e-3);
    try testing.expectApproxEqAbs(0.5, eval1(&f, 0.25)[1], 1e-3);
    try testing.expectApproxEqAbs(0.5, eval1(&f, 0.75)[0], 1e-3);
    try testing.expectApproxEqAbs(1, eval1(&f, 1)[1], 1e-3);
    // 4 bits: 0x0f is samples 0 and 15.
    const g = try testFunction(&arena, &.{
        "<< /FunctionType 0 /Domain [0 1] /Range [0 1] /Size [2] /BitsPerSample 4 /Decode [1 0] /Length 1 >>\nstream\n\x0f\nendstream",
    });
    try testing.expectApproxEqAbs(1, eval1(&g, 0)[0], 1e-3);
    try testing.expectApproxEqAbs(0, eval1(&g, 1)[0], 1e-3);
}

test "PostScript calculator: arithmetic, stack operators, if and ifelse" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // CMYK from a tint: 0 0 0 t, then cyan = t / 2 when t > 0.5.
    const f = try testFunction(&arena, &.{
        "<< /FunctionType 4 /Domain [0 1] /Range [0 1 0 1 0 1 0 1] /Length 61 >>\nstream\n{ dup 0.5 gt { dup 2 div } { 0 } ifelse exch 0 exch 0 exch }\nendstream",
    });
    try testing.expectEqual(4, f.outputs);
    const y = eval1(&f, 0.8);
    try testing.expectApproxEqAbs(0.4, y[0], 1e-6);
    try testing.expectApproxEqAbs(0.8, y[3], 1e-6);
    try testing.expectApproxEqAbs(0, eval1(&f, 0.2)[0], 1e-6);
    const g = try testFunction(&arena, &.{
        "<< /FunctionType 4 /Domain [0 10] /Range [-100 100 -100 100] /Length 63 >>\nstream\n{ 3 1 roll pop 2 copy add 4 1 roll sub abs sqrt exch pop 7 3 mod }\nendstream",
    });
    // 3 1 roll on [x] needs three: an error leaves the outputs at 0.
    try testing.expectEqual(0, eval1(&g, 4)[0]);
    const h = try testFunction(&arena, &.{
        "<< /FunctionType 4 /Domain [0 10] /Range [-100 100 -100 100] /Length 46 >>\nstream\n{ dup 3 mul exch 2 exp 1 index 2 idiv add }\nendstream",
    });
    const z = eval1(&h, 4);
    try testing.expectApproxEqAbs(12, z[0], 1e-6);
    try testing.expectApproxEqAbs(22, z[1], 1e-6); // 16 + 12 idiv 2
}

test "broken and hostile functions: null, or bounded work" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.TestNoFunction, testFunction(&arena, &.{"<< /FunctionType 9 >>"}));
    try testing.expectError(error.TestNoFunction, testFunction(&arena, &.{"<< /FunctionType 0 /Domain [0 1] /Range [0 1] /Size [99999999] /BitsPerSample 8 /Length 1 >>\nstream\n\x00\nendstream"}));
    // A stitching function that contains itself.
    try testing.expectError(error.TestNoFunction, testFunction(&arena, &.{"<< /FunctionType 3 /Domain [0 1] /Functions [2 0 R] /Bounds [] /Encode [0 1] >>"}));
    var prng: std.Random.DefaultPrng = .init(2395);
    const r = prng.random();
    const seeds = [_][]const u8{
        "<< /FunctionType 4 /Domain [0 1] /Range [0 1 0 1] /Length 40 >>\nstream\n{ dup { 1 } { 2 3 } ifelse 4 roll copy }\nendstream",
        "<< /FunctionType 0 /Domain [0 1 0 1] /Range [0 1] /Size [2 2] /BitsPerSample 16 /Length 8 >>\nstream\n\x00\x01\x02\x03\x04\x05\x06\x07\nendstream",
        "<< /FunctionType 3 /Domain [0 1] /Functions [<< /FunctionType 2 /N 1 /Domain [0 1] >>] /Bounds [] /Encode [0 1] >>",
    };
    for (0..3000) |k| {
        _ = arena.reset(.retain_capacity);
        const body = try arena.allocator().dupe(u8, seeds[k % seeds.len]);
        for (0..1 + r.uintLessThan(usize, 3)) |_| body[r.uintLessThan(usize, body.len)] = "{}[]/ 0129-.R dupinx"[r.uintLessThan(usize, 20)];
        const f = testFunction(&arena, &.{body}) catch continue;
        var out: [max_io]f32 = undefined;
        f.eval(&.{ r.float(f32) * 3 - 1, r.float(f32) }, &out);
    }
}

test "a Range shorter than the outputs; a stitching tree fanning out: bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const f = try testFunction(&arena, &.{"<< /FunctionType 2 /Domain [0 1] /Range [0 1] /C0 [0 0 0] /C1 [1 1 1] /N 1 >>"});
    try testing.expectEqualSlices(f32, &.{ 0.5, 0.5, 0.5 }, eval1(&f, 0.5)[0..3]);
    // Eight levels, each sixteen copies of the next: 16^8 functions.
    var objs: std.ArrayList([]const u8) = .empty;
    const a = arena.allocator();
    for (0..8) |k| {
        var b: std.ArrayList(u8) = .empty;
        try b.appendSlice(a, "<< /FunctionType 3 /Domain [0 1] /Functions [");
        for (0..16) |_| try b.print(a, "{d} 0 R ", .{k + 3});
        try b.appendSlice(a, "] /Bounds [");
        for (1..16) |j| try b.print(a, "{d} ", .{@as(f32, @floatFromInt(j)) / 16});
        try b.appendSlice(a, "] /Encode [");
        for (0..16) |_| try b.appendSlice(a, "0 1 ");
        try b.appendSlice(a, "] >>");
        try objs.append(a, b.items);
    }
    try objs.append(a, "<< /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >>");
    try testing.expectError(error.TestNoFunction, testFunction(&arena, objs.items));
}

test "review of #369: a stitching function of more than 16 pieces takes its Encode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "<< /FunctionType 3 /Domain [0 17] /Functions [");
    for (0..17) |_| try src.appendSlice(a, "<< /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >> ");
    try src.appendSlice(a, "] /Bounds [");
    for (1..17) |k| try src.print(a, "{d} ", .{k});
    try src.appendSlice(a, "] /Encode [");
    for (0..17) |_| try src.appendSlice(a, "0 1 ");
    try src.appendSlice(a, "] >>");
    const f = try testFunction(&arena, &.{src.items});
    try testing.expectApproxEqAbs(0.5, eval1(&f, 16.5)[0], 1e-6);
}
