// SPDX-License-Identifier: MIT

//! Type 1 font programs, as PDFs embed them (`FontFile`): the clear-text
//! part (its `Encoding` and `FontMatrix`), the eexec-encrypted private
//! part (`lenIV`, `Subrs`, `CharStrings`), and the Type 1 charstring
//! interpreter that turns a glyph's charstring into its outline: hints
//! skipped, `seac` accented characters, flex through OtherSubrs 0–2,
//! hint replacement (OtherSubr 3), `div`.
//!
//! Spec: Adobe Type 1 Font Format (1990), chapters 6 to 8; ISO 32000-1
//! (PDF 1.7), 9.9 Embedded font programs.
//!
//! Untrusted input: every count and length is checked; subroutine calls
//! nest at most `max_depth` deep and a glyph runs at most `max_ops`
//! operators (subroutines and `seac`'s two glyphs included); a malformed
//! charstring ends its glyph.
// ponytail: PFB segment headers and multiple master fonts aren't read;
// hints are skipped; the FontMatrix's first entry is taken as its scale
// (no skew or rotation).

const std = @import("std");
const encodings = @import("encodings.zig");
const testing = std.testing;

/// A point in glyph units, as pens take it (the font engine's).
pub const Point = @import("../../font/Font.zig").Point;

/// Why a program can't be used.
pub const Error = error{ Malformed, OutOfMemory };

/// Most glyphs and subroutines read.
pub const max_glyphs = 1 << 16;
pub const max_subrs = 1 << 16;
/// Most operators one glyph runs, its subroutines' included.
pub const max_ops = 1 << 16;
/// Most subroutine calls inside each other (the spec's limit is 10).
pub const max_depth = 10;

/// A parsed Type 1 program; its slices are in the caller's arena.
pub const Type1 = struct {
    /// Each glyph's name and charstring (decrypted, lenIV bytes off).
    names: []const []const u8,
    charstrings: []const []const u8,
    subrs: []const []const u8,
    /// The built-in encoding: each code's glyph name.
    encoding: [256]?[]const u8 = @splat(null),
    /// Glyph units to text space (the FontMatrix's scale).
    scale: f32 = 0.001,

    /// Parses `data` (clear text, then the eexec part, binary or hex).
    /// `len1`: the clear part's length (the stream's `Length1`), taken
    /// when that part ends with `eexec`; else the first `eexec` outside a
    /// comment starts the encrypted part.
    pub fn parse(a: std.mem.Allocator, data: []const u8, len1: ?usize) Error!Type1 {
        var start: usize = undefined;
        var clear: []const u8 = undefined;
        if (len1 != null and len1.? > 0 and len1.? < data.len and
            std.mem.endsWith(u8, std.mem.trimEnd(u8, data[0..len1.?], " \t\r\n"), "eexec"))
        {
            clear = data[0..len1.?];
            start = len1.?;
            // A length that stops at eexec: the white space after it too.
            if (!isSpace(data[start - 1])) {
                while (start < data.len and isSpace(data[start])) start += 1;
            }
        } else {
            const at = eexecAt(data) orelse return error.Malformed;
            clear = data[0..at];
            start = at + "eexec".len;
            while (start < data.len and isSpace(data[start])) start += 1;
        }
        var t: Type1 = .{ .names = &.{}, .charstrings = &.{}, .subrs = &.{} };
        t.readClear(clear);
        const private = try decryptEexec(a, data[start..]);
        try t.readPrivate(a, private);
        return t;
    }

    fn readClear(t: *Type1, s: []const u8) void {
        var tk: Tokens = .{ .s = s };
        while (tk.next()) |tok| {
            if (std.mem.eql(u8, tok, "/FontMatrix")) {
                const open = tk.next() orelse return;
                if (!std.mem.eql(u8, open, "[") and !std.mem.eql(u8, open, "{")) continue;
                const v = std.fmt.parseFloat(f32, tk.next() orelse return) catch continue;
                if (std.math.isFinite(v) and @abs(v) > 1e-6 and @abs(v) < 1) t.scale = v;
            } else if (std.mem.eql(u8, tok, "/Encoding")) {
                const what = tk.next() orelse return;
                if (std.mem.eql(u8, what, "StandardEncoding")) {
                    for (&t.encoding, 0..) |*e, c| e.* = encodings.name(.standard, @intCast(c));
                    continue;
                }
                // `dup <code> /<name> put`, until `readonly` or `def`.
                while (tk.next()) |w| {
                    if (std.mem.eql(u8, w, "def") or std.mem.eql(u8, w, "readonly")) break;
                    if (!std.mem.eql(u8, w, "dup")) continue;
                    const code = std.fmt.parseInt(u8, tk.next() orelse return, 10) catch continue;
                    const n = tk.next() orelse return;
                    if (n.len > 1 and n[0] == '/') t.encoding[code] = n[1..];
                }
            }
        }
    }

    fn readPrivate(t: *Type1, a: std.mem.Allocator, s: []const u8) Error!void {
        var tk: Tokens = .{ .s = s };
        var len_iv: i64 = 4;
        var subrs: std.ArrayList([]const u8) = .empty;
        var names: std.ArrayList([]const u8) = .empty;
        var strings: std.ArrayList([]const u8) = .empty;
        const Mode = enum { none, subrs, chars };
        var mode: Mode = .none;
        while (tk.next()) |tok| {
            if (std.mem.eql(u8, tok, "/lenIV")) {
                len_iv = std.fmt.parseInt(i64, tk.next() orelse break, 10) catch 4;
            } else if (std.mem.eql(u8, tok, "/Subrs")) {
                const n = std.fmt.parseInt(usize, tk.next() orelse break, 10) catch continue;
                // One array: repeats would add up past the cap.
                if (n > max_subrs or mode != .none) return error.Malformed;
                try subrs.appendNTimes(a, "", n);
                mode = .subrs;
            } else if (std.mem.eql(u8, tok, "/CharStrings")) {
                mode = .chars;
            } else if (mode == .subrs and std.mem.eql(u8, tok, "dup")) {
                const i = std.fmt.parseInt(usize, tk.next() orelse break, 10) catch continue;
                const bin = try tk.binary() orelse continue;
                if (i < subrs.items.len) subrs.items[i] = try decryptCharstring(a, bin, len_iv);
            } else if (mode == .chars and tok.len > 1 and tok[0] == '/') {
                const bin = try tk.binary() orelse continue;
                // Room kept for a .notdef made below.
                if (names.items.len == max_glyphs - 1) return error.Malformed;
                try names.append(a, tok[1..]);
                try strings.append(a, try decryptCharstring(a, bin, len_iv));
            }
        }
        if (names.items.len == 0) return error.Malformed;
        // .notdef first, made when missing: glyph 0 is "no glyph"
        // everywhere (sfnt and CFF fonts' rule), never a real one.
        var notdef: ?usize = null;
        for (names.items, 0..) |n, i| if (std.mem.eql(u8, n, ".notdef")) {
            notdef = i;
            break;
        };
        if (notdef) |i| {
            std.mem.swap([]const u8, &names.items[0], &names.items[i]);
            std.mem.swap([]const u8, &strings.items[0], &strings.items[i]);
        } else {
            try names.insert(a, 0, ".notdef");
            try strings.insert(a, 0, "");
        }
        t.names = names.items;
        t.charstrings = strings.items;
        t.subrs = subrs.items;
    }

    /// The first `eexec` in `data` not in a comment, in one pass.
    fn eexecAt(data: []const u8) ?usize {
        var comment = false;
        for (data, 0..) |c, i| switch (c) {
            '\r', '\n' => comment = false,
            // ponytail: a % inside a string reads as a comment's start.
            '%' => comment = true,
            'e' => if (!comment and std.mem.startsWith(u8, data[i..], "eexec")) return i,
            else => {},
        };
        return null;
    }

    /// The glyph named `name`.
    pub fn glyphNamed(t: *const Type1, name: []const u8) ?u16 {
        for (t.names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        return null;
    }

    /// The glyph the built-in encoding gives `code`.
    pub fn glyphForCode(t: *const Type1, code: u8) ?u16 {
        return t.glyphNamed(t.encoding[code] orelse return null);
    }

    /// Glyph `g`'s name.
    pub fn glyphName(t: *const Type1, g: u16) ?[]const u8 {
        return if (g < t.names.len) t.names[g] else null;
    }

    /// Glyph `g`'s advance, in glyph units (its `hsbw` or `sbw`: the run
    /// stops there).
    pub fn advance(t: *const Type1, g: u16) f32 {
        var pen: NoPen = .{};
        var r: Run(NoPen) = .{ .t = t, .pen = &pen, .width_only = true };
        r.glyph(g, 0, 0, false) catch {};
        return r.width;
    }

    /// Draws glyph `g`'s outline with `pen` (`moveTo`, `lineTo`,
    /// `cubicTo`, `close`), in glyph units.
    pub fn outline(t: *const Type1, g: u16, pen: anytype) error{Malformed}!void {
        var r: Run(@TypeOf(pen.*)) = .{ .t = t, .pen = pen };
        try r.glyph(g, 0, 0, false);
        if (r.open) pen.close();
    }
};

const NoPen = struct {
    pub fn moveTo(_: *NoPen, _: Point) void {}
    pub fn lineTo(_: *NoPen, _: Point) void {}
    pub fn cubicTo(_: *NoPen, _: Point, _: Point, _: Point) void {}
    pub fn close(_: *NoPen) void {}
};

/// One glyph's charstring run (6.2 to 6.4 of the spec).
fn Run(comptime Pen: type) type {
    return struct {
        const R = @This();
        t: *const Type1,
        pen: *Pen,
        stack: [24]f32 = undefined,
        n: usize = 0,
        /// What OtherSubrs leave for `pop`.
        ps: [24]f32 = undefined,
        np: usize = 0,
        x: f32 = 0,
        y: f32 = 0,
        /// Where this glyph's origin is (seac's accent: moved).
        ox: f32 = 0,
        oy: f32 = 0,
        width: f32 = 0,
        open: bool = false,
        ops: usize = 0,
        flexing: bool = false,
        flex: [7]Point = undefined,
        nflex: usize = 0,
        done: bool = false,
        /// Inside seac: its glyphs may not use it again.
        in_seac: bool = false,
        /// Stop at the width (`advance`).
        width_only: bool = false,

        fn glyph(r: *R, g: u16, ox: f32, oy: f32, accent: bool) error{Malformed}!void {
            if (g >= r.t.charstrings.len) return error.Malformed;
            r.ox = ox;
            r.oy = oy;
            r.x = ox;
            r.y = oy;
            r.n = 0;
            r.done = false;
            const width = r.width;
            try r.exec(r.t.charstrings[g], 0, accent);
            // An accent's width isn't the character's.
            if (accent) r.width = width;
        }

        fn push(r: *R, v: f32) error{Malformed}!void {
            if (r.n == r.stack.len) return error.Malformed;
            r.stack[r.n] = v;
            r.n += 1;
        }

        fn args(r: *R, k: usize) error{Malformed}![]const f32 {
            if (r.n < k) return error.Malformed;
            return r.stack[0..k];
        }

        fn moveTo(r: *R, dx: f32, dy: f32) void {
            r.x += dx;
            r.y += dy;
            if (r.flexing) return;
            if (r.open) r.pen.close();
            r.pen.moveTo(.{ .x = r.x, .y = r.y });
            r.open = true;
        }

        fn lineTo(r: *R, dx: f32, dy: f32) void {
            r.x += dx;
            r.y += dy;
            r.pen.lineTo(.{ .x = r.x, .y = r.y });
        }

        fn curveTo(r: *R, d: [6]f32) void {
            const c1: Point = .{ .x = r.x + d[0], .y = r.y + d[1] };
            const c2: Point = .{ .x = c1.x + d[2], .y = c1.y + d[3] };
            r.x = c2.x + d[4];
            r.y = c2.y + d[5];
            r.pen.cubicTo(c1, c2, .{ .x = r.x, .y = r.y });
        }

        fn exec(r: *R, cs: []const u8, depth: usize, accent: bool) error{Malformed}!void {
            if (depth > max_depth) return error.Malformed;
            var i: usize = 0;
            while (i < cs.len and !r.done) {
                r.ops += 1;
                if (r.ops > max_ops) return error.Malformed;
                const v = cs[i];
                i += 1;
                if (v >= 32) {
                    const num: f32 = if (v <= 246) @floatFromInt(@as(i32, v) - 139) else if (v <= 250) blk: {
                        if (i >= cs.len) return error.Malformed;
                        const w: i32 = (@as(i32, v) - 247) * 256 + cs[i] + 108;
                        i += 1;
                        break :blk @floatFromInt(w);
                    } else if (v <= 254) blk: {
                        if (i >= cs.len) return error.Malformed;
                        const w: i32 = -(@as(i32, v) - 251) * 256 - cs[i] - 108;
                        i += 1;
                        break :blk @floatFromInt(w);
                    } else blk: {
                        if (i + 4 > cs.len) return error.Malformed;
                        const w = std.mem.readInt(i32, cs[i..][0..4], .big);
                        i += 4;
                        break :blk @floatFromInt(w);
                    };
                    try r.push(num);
                    continue;
                }
                switch (v) {
                    1, 3 => r.n = 0, // hstem, vstem
                    4 => { // vmoveto
                        r.moveTo(0, (try r.args(1))[0]);
                        r.n = 0;
                    },
                    5 => { // rlineto
                        const a = try r.args(2);
                        r.lineTo(a[0], a[1]);
                        r.n = 0;
                    },
                    6 => { // hlineto
                        r.lineTo((try r.args(1))[0], 0);
                        r.n = 0;
                    },
                    7 => { // vlineto
                        r.lineTo(0, (try r.args(1))[0]);
                        r.n = 0;
                    },
                    8 => { // rrcurveto
                        const a = try r.args(6);
                        r.curveTo(a[0..6].*);
                        r.n = 0;
                    },
                    9 => { // closepath
                        if (r.open) r.pen.close();
                        r.open = false;
                        r.n = 0;
                    },
                    10 => { // callsubr
                        if (r.n == 0) return error.Malformed;
                        r.n -= 1;
                        const k = r.stack[r.n];
                        if (!(k >= 0) or k >= @as(f32, @floatFromInt(r.t.subrs.len))) return error.Malformed;
                        try r.exec(r.t.subrs[@intFromFloat(k)], depth + 1, accent);
                    },
                    11 => return, // return
                    13 => { // hsbw
                        const a = try r.args(2);
                        r.x = r.ox + a[0];
                        r.y = r.oy;
                        r.width = a[1];
                        r.n = 0;
                        if (r.width_only) r.done = true;
                    },
                    14 => { // endchar
                        r.done = true;
                        r.n = 0;
                    },
                    21 => { // rmoveto
                        const a = try r.args(2);
                        r.moveTo(a[0], a[1]);
                        r.n = 0;
                    },
                    22 => { // hmoveto
                        r.moveTo((try r.args(1))[0], 0);
                        r.n = 0;
                    },
                    30 => { // vhcurveto
                        const a = try r.args(4);
                        r.curveTo(.{ 0, a[0], a[1], a[2], a[3], 0 });
                        r.n = 0;
                    },
                    31 => { // hvcurveto
                        const a = try r.args(4);
                        r.curveTo(.{ a[0], 0, a[1], a[2], 0, a[3] });
                        r.n = 0;
                    },
                    12 => {
                        if (i >= cs.len) return error.Malformed;
                        const e = cs[i];
                        i += 1;
                        try r.escape(e, accent);
                    },
                    else => r.n = 0, // reserved: ignored, as viewers do
                }
            }
        }

        fn escape(r: *R, e: u8, accent: bool) error{Malformed}!void {
            switch (e) {
                0, 1, 2 => r.n = 0, // dotsection, vstem3, hstem3
                6 => { // seac: asb adx ady bchar achar
                    if (accent or r.in_seac) return error.Malformed;
                    r.in_seac = true;
                    const a = (try r.args(5))[0..5].*;
                    const base = r.standardGlyph(a[3]) orelse return error.Malformed;
                    const acc = r.standardGlyph(a[4]) orelse return error.Malformed;
                    const ox = r.ox;
                    const oy = r.oy;
                    // The character's width is its own, not its base's.
                    const width = r.width;
                    try r.glyph(base, ox, oy, false);
                    if (r.open) r.pen.close();
                    r.open = false;
                    try r.glyph(acc, ox + a[1] - a[0], oy + a[2], true);
                    r.width = width;
                    r.done = true;
                },
                7 => { // sbw
                    const a = try r.args(4);
                    r.x = r.ox + a[0];
                    r.y = r.oy + a[1];
                    r.width = a[2];
                    r.n = 0;
                    if (r.width_only) r.done = true;
                },
                12 => { // div
                    if (r.n < 2) return error.Malformed;
                    const b = r.stack[r.n - 1];
                    r.n -= 1;
                    r.stack[r.n - 1] = if (b != 0) r.stack[r.n - 1] / b else 0;
                },
                16 => try r.callOther(),
                17 => { // pop: what an OtherSubr left
                    const v = if (r.np > 0) blk: {
                        r.np -= 1;
                        break :blk r.ps[r.np];
                    } else 0;
                    try r.push(v);
                },
                33 => { // setcurrentpoint
                    const a = try r.args(2);
                    r.x = a[0];
                    r.y = a[1];
                    r.n = 0;
                },
                else => r.n = 0,
            }
        }

        /// The glyph StandardEncoding gives a seac code.
        fn standardGlyph(r: *R, code: f32) ?u16 {
            if (!(code >= 0 and code <= 255)) return null;
            const name = encodings.name(.standard, @intFromFloat(code)) orelse return null;
            return r.t.glyphNamed(name);
        }

        /// callothersubr: `args... n othersubr`.
        fn callOther(r: *R) error{Malformed}!void {
            if (r.n < 2) return error.Malformed;
            const which = r.stack[r.n - 1];
            const count = r.stack[r.n - 2];
            r.n -= 2;
            if (!(count >= 0) or count > @as(f32, @floatFromInt(r.n))) return error.Malformed;
            const k: usize = @intFromFloat(count);
            const a = r.stack[r.n - k .. r.n];
            r.n -= k;
            switch (@as(i32, @intFromFloat(std.math.clamp(which, -1, 1000)))) {
                1 => { // flex starts
                    r.flexing = true;
                    r.nflex = 0;
                },
                2 => { // a flex point
                    if (r.flexing and r.nflex < r.flex.len) {
                        r.flex[r.nflex] = .{ .x = r.x, .y = r.y };
                        r.nflex += 1;
                    }
                },
                0 => { // flex ends: two curves through the points after the first
                    r.flexing = false;
                    if (r.nflex == 7) {
                        const p = r.flex;
                        r.pen.cubicTo(p[1], p[2], p[3]);
                        r.pen.cubicTo(p[4], p[5], p[6]);
                        r.x = p[6].x;
                        r.y = p[6].y;
                    }
                    r.np = 0;
                    r.ps[0] = r.y;
                    r.ps[1] = r.x;
                    r.np = 2;
                },
                else => {
                    // Hint replacement (3) and the rest: what they were
                    // given, for `pop` to take back.
                    r.np = 0;
                    for (a) |v| {
                        r.ps[r.np] = v;
                        r.np += 1;
                    }
                },
            }
        }
    };
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '\x0c' or c == 0;
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// The eexec part decrypted (7.2: r = 55665), its first four bytes off;
/// hex when its first four bytes are hex digits.
fn decryptEexec(a: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var bin = s;
    if (s.len >= 4 and hexVal(s[0]) != null and hexVal(s[1]) != null and hexVal(s[2]) != null and hexVal(s[3]) != null) {
        const out = try a.alloc(u8, s.len / 2);
        var n: usize = 0;
        var hi: ?u8 = null;
        for (s) |c| {
            const v = hexVal(c) orelse {
                if (isSpace(c)) continue;
                break;
            };
            if (hi) |h| {
                out[n] = h << 4 | v;
                n += 1;
                hi = null;
            } else hi = v;
        }
        bin = out[0..n];
    }
    if (bin.len < 4) return error.Malformed;
    const out = try a.alloc(u8, bin.len);
    decrypt(55665, bin, out);
    return out[4..];
}

/// A charstring decrypted (r = 4330) with its first `len_iv` bytes off;
/// lenIV -1: not encrypted.
fn decryptCharstring(a: std.mem.Allocator, s: []const u8, len_iv: i64) Error![]const u8 {
    if (len_iv < 0) return s;
    if (len_iv > s.len) return "";
    const out = try a.alloc(u8, s.len);
    decrypt(4330, s, out);
    return out[@intCast(len_iv)..];
}

fn decrypt(key: u16, in: []const u8, out: []u8) void {
    var r = key;
    for (in, out) |c, *o| {
        o.* = c ^ @as(u8, @truncate(r >> 8));
        r = (@as(u16, c) +% r) *% 52845 +% 22719;
    }
}

/// Tokens of the font's PostScript: names, numbers, words, brackets; and
/// a charstring's bytes after its `RD`.
const Tokens = struct {
    s: []const u8,
    i: usize = 0,

    fn next(t: *Tokens) ?[]const u8 {
        while (t.i < t.s.len) {
            const c = t.s[t.i];
            if (isSpace(c)) {
                t.i += 1;
            } else if (c == '%') {
                while (t.i < t.s.len and t.s[t.i] != '\n' and t.s[t.i] != '\r') t.i += 1;
            } else break;
        }
        if (t.i >= t.s.len) return null;
        const start = t.i;
        const c = t.s[t.i];
        if (c == '[' or c == ']' or c == '{' or c == '}') {
            t.i += 1;
            return t.s[start..t.i];
        }
        t.i += 1;
        while (t.i < t.s.len and !isSpace(t.s[t.i]) and std.mem.indexOfScalar(u8, "[]{}/%()<>", t.s[t.i]) == null) t.i += 1;
        return t.s[start..t.i];
    }

    /// `<length> <RD-word> <bytes>`: the bytes, null if it isn't one.
    fn binary(t: *Tokens) Error!?[]const u8 {
        const len_tok = t.next() orelse return null;
        const len = std.fmt.parseInt(usize, len_tok, 10) catch return null;
        _ = t.next() orelse return null; // RD, -|, or the font's own name
        // One space, then the bytes.
        const from = t.i + 1;
        if (from > t.s.len or len > t.s.len - from) return error.Malformed;
        t.i = from + len;
        return t.s[from..t.i];
    }
};

// Test fonts, written here: a clear part, then the private part
// eexec-encrypted, its charstrings encrypted too.

fn encrypt(key: u16, in: []const u8, out: []u8) void {
    var r = key;
    for (in, out) |p, *o| {
        const c = p ^ @as(u8, @truncate(r >> 8));
        o.* = c;
        r = (@as(u16, c) +% r) *% 52845 +% 22719;
    }
}

/// Test-only: a charstring: numbers and operators (an operator `12 x` as 0x0c00|x).
pub fn charstring(a: std.mem.Allocator, items: []const i32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 1, 2, 3, 4 }); // lenIV
    for (items) |v| {
        if (v >= 0x0c00 and v < 0x0d00) {
            try out.appendSlice(a, &.{ 12, @intCast(v & 0xff) });
        } else if (v >= 0x1000) {
            try out.append(a, @intCast(v - 0x1000)); // an operator
        } else if (v >= -107 and v <= 107) {
            try out.append(a, @intCast(v + 139));
        } else if (v >= 108 and v <= 1131) {
            const w = v - 108;
            try out.appendSlice(a, &.{ @intCast(247 + @divTrunc(w, 256)), @intCast(@mod(w, 256)) });
        } else if (v <= -108 and v >= -1131) {
            const w = -v - 108;
            try out.appendSlice(a, &.{ @intCast(251 + @divTrunc(w, 256)), @intCast(@mod(w, 256)) });
        } else {
            try out.append(a, 255);
            try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(i32, v)));
        }
    }
    const enc = try a.alloc(u8, out.items.len);
    encrypt(4330, out.items, enc);
    return enc;
}

/// Test-only: Type 1 operators for `charstring`.
pub const op = struct {
    pub const hsbw = 0x1000 + 13;
    pub const rmoveto = 0x1000 + 21;
    pub const rlineto = 0x1000 + 5;
    pub const hlineto = 0x1000 + 6;
    pub const vlineto = 0x1000 + 7;
    pub const rrcurveto = 0x1000 + 8;
    pub const closepath = 0x1000 + 9;
    pub const callsubr = 0x1000 + 10;
    pub const @"return" = 0x1000 + 11;
    pub const endchar = 0x1000 + 14;
    pub const seac = 0x0c06;
    pub const div = 0x0c0c;
    pub const callothersubr = 0x0c10;
    pub const vhcurveto = 0x1000 + 30;
    pub const hvcurveto = 0x1000 + 31;
    pub const pop = 0x0c11;
    pub const setcurrentpoint = 0x0c21;
};

/// Test-only: a font program with these glyphs and subroutines, hex
/// eexec or not; its encoding names A and B at 65 and 66.
pub fn testProgram(a: std.mem.Allocator, glyphs: []const struct { []const u8, []const i32 }, subrs: []const []const i32, hex: bool) ![]u8 {
    var priv: std.ArrayList(u8) = .empty;
    // Four random bytes first: the last a comment's start, so reading
    // from one too early loses the line.
    try priv.appendSlice(a, "abc%");
    try priv.print(a, "/Private 8 dict dup begin /lenIV 4 def /Subrs {d} array\n", .{subrs.len});
    for (subrs, 0..) |s, i| {
        const cs = try charstring(a, s);
        try priv.print(a, "dup {d} {d} RD ", .{ i, cs.len });
        try priv.appendSlice(a, cs);
        try priv.appendSlice(a, " NP\n");
    }
    try priv.print(a, "ND\n2 index /CharStrings {d} dict dup begin\n", .{glyphs.len});
    for (glyphs) |g| {
        const cs = try charstring(a, g[1]);
        try priv.print(a, "/{s} {d} -| ", .{ g[0], cs.len });
        try priv.appendSlice(a, cs);
        try priv.appendSlice(a, " |-\n");
    }
    try priv.appendSlice(a, "end end\nmark currentfile closefile\n");
    const enc = try a.alloc(u8, priv.items.len);
    encrypt(55665, priv.items, enc);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%!PS-AdobeFont-1.0: Test\n/FontMatrix [0.001 0 0 0.001 0 0] readonly def\n/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\ndup 65 /A put\ndup 66 /B put\nreadonly def\ncurrentfile eexec\n");
    if (hex) {
        for (enc, 0..) |b, i| {
            try out.print(a, "{x:0>2}", .{b});
            if (i % 32 == 31) try out.append(a, '\n');
        }
    } else try out.appendSlice(a, enc);
    try out.appendSlice(a, "\n0000000000000000\ncleartomark\n");
    return out.items;
}

const Rec = struct {
    a: std.mem.Allocator,
    ops: std.ArrayList(u8) = .empty,
    pts: std.ArrayList(Point) = .empty,
    pub fn moveTo(r: *Rec, p: Point) void {
        r.ops.append(r.a, 'M') catch {};
        r.pts.append(r.a, p) catch {};
    }
    pub fn lineTo(r: *Rec, p: Point) void {
        r.ops.append(r.a, 'L') catch {};
        r.pts.append(r.a, p) catch {};
    }
    pub fn cubicTo(r: *Rec, c1: Point, c2: Point, p: Point) void {
        r.ops.append(r.a, 'C') catch {};
        r.pts.appendSlice(r.a, &.{ c1, c2, p }) catch {};
    }
    pub fn close(r: *Rec) void {
        r.ops.append(r.a, 'Z') catch {};
    }
};

test "eexec and charstring decryption undo the spec's encryption" {
    var buf: [11]u8 = undefined;
    var back: [11]u8 = undefined;
    encrypt(55665, "hello world", &buf);
    decrypt(55665, &buf, &back);
    try testing.expectEqualStrings("hello world", &back);
    // The spec's example (7.2): the first bytes of an eexec part.
    var one: [1]u8 = undefined;
    decrypt(55665, &.{0xe9}, &one);
    try testing.expectEqual(@as(u8, 0xe9 ^ (55665 >> 8)), one[0]);
}

test "a glyph's outline: hsbw's side bearing, lines, curves, closed; its width; encoding and names" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |hex| {
        const data = try testProgram(a, &.{
            .{ ".notdef", &.{ 0, 250, op.hsbw, op.endchar } },
            .{ "A", &.{ 50, 600, op.hsbw, 0, 0, op.rmoveto, 500, op.hlineto, 700, op.vlineto, 0, 100, 100, 0, 100, -100, op.rrcurveto, op.closepath, op.endchar } },
            // Two-byte negatives, vhcurveto and hvcurveto.
            .{ "N", &.{ 0, 250, op.hsbw, -500, -1000, op.rmoveto, 10, 20, 30, 40, op.vhcurveto, 50, 60, 70, 80, op.hvcurveto, op.endchar } },
        }, &.{}, hex);
        const t = try Type1.parse(a, data, null);
        try testing.expectEqual(@as(f32, 0.001), t.scale);
        const g = t.glyphForCode('A').?;
        try testing.expectEqualStrings("A", t.glyphName(g).?);
        try testing.expectEqual(null, t.glyphForCode('B')); // named, but no such glyph
        try testing.expectEqual(@as(f32, 600), t.advance(g));
        var rec: Rec = .{ .a = a };
        try t.outline(g, &rec);
        try testing.expectEqualStrings("MLLCZ", rec.ops.items);
        try testing.expectEqual(Point{ .x = 50, .y = 0 }, rec.pts.items[0]);
        try testing.expectEqual(Point{ .x = 550, .y = 700 }, rec.pts.items[2]);
        try testing.expectEqual(Point{ .x = 750, .y = 700 }, rec.pts.items[5]);
        rec = .{ .a = a };
        try t.outline(t.glyphNamed("N").?, &rec);
        try testing.expectEqualStrings("MCCZ", rec.ops.items);
        try testing.expectEqualSlices(Point, &.{
            .{ .x = -500, .y = -1000 }, .{ .x = -500, .y = -990 }, .{ .x = -480, .y = -960 }, .{ .x = -440, .y = -960 },
            .{ .x = -390, .y = -960 },  .{ .x = -330, .y = -890 }, .{ .x = -330, .y = -810 },
        }, rec.pts.items);
        // StandardEncoding names A at 65 too.
        const std_enc = try std.mem.replaceOwned(u8, a, data, "/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\ndup 65 /A put\ndup 66 /B put\nreadonly def", "/Encoding StandardEncoding def");
        try testing.expect(std_enc.len < data.len);
        try testing.expectEqual(g, (try Type1.parse(a, std_enc, null)).glyphForCode('A').?);
    }
    // lenIV -1: charstrings in the clear.
    try testing.expectEqualStrings("xyz", try decryptCharstring(a, "xyz", -1));
}

test "subroutines, flex through OtherSubrs, hint replacement, div; seac puts the accent on its base" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Subrs 0-3 as every font has them; 4 draws a line.
    const subrs = [_][]const i32{
        &.{ 3, 0, op.callothersubr, op.pop, op.pop, op.setcurrentpoint, op.@"return" },
        &.{ 0, 1, op.callothersubr, op.@"return" },
        &.{ 0, 2, op.callothersubr, op.@"return" },
        &.{op.@"return"},
        &.{ 100, 0, op.rlineto, op.@"return" },
    };
    const data = try testProgram(a, &.{
        .{ ".notdef", &.{ 0, 250, op.hsbw, op.endchar } },
        // A line by subroutine, then a flex: the reference point and six
        // more, each recorded by subr 2, ended by subr 0.
        .{ "A", &.{ 0, 1000, op.hsbw, 0, 0, op.rmoveto, 4, op.callsubr, 1, op.callsubr, 50, 0, op.rmoveto, 2, op.callsubr, 10, 10, op.rmoveto, 2, op.callsubr, 10, 10, op.rmoveto, 2, op.callsubr, 10, 0, op.rmoveto, 2, op.callsubr, 10, 0, op.rmoveto, 2, op.callsubr, 10, -10, op.rmoveto, 2, op.callsubr, 10, -10, op.rmoveto, 2, op.callsubr, 50, 160, 0, 0, op.callsubr, 3000, 10, op.div, 0, op.rlineto, op.closepath, op.endchar } },
        // An accented character: B under A (codes 66 and 65), the accent
        // moved by adx - asb = 300 - 0, ady = 200.
        .{ "B", &.{ 10, 400, op.hsbw, 0, 0, op.rmoveto, 100, op.hlineto, op.closepath, op.endchar } },
        .{ "C", &.{ 0, 900, op.hsbw, 50, 350, 200, 66, 65, op.seac } },
        // A seac whose base is a seac (C, code 67): refused.
        .{ "E", &.{ 0, 900, op.hsbw, 0, 0, 0, 67, 65, op.seac } },
    }, &subrs, false);
    const t = try Type1.parse(a, data, null);
    var rec: Rec = .{ .a = a };
    try t.outline(t.glyphNamed("A").?, &rec);
    // Move, the subroutine's line, two flex curves, div's line (300), closed.
    try testing.expectEqualStrings("MLCCLZ", rec.ops.items);
    const p = rec.pts.items;
    try testing.expectEqual(Point{ .x = 100, .y = 0 }, p[1]);
    try testing.expectEqual(Point{ .x = 160, .y = 10 }, p[2]); // first control: point 2
    try testing.expectEqual(Point{ .x = 210, .y = 0 }, p[7]); // the flex's end
    try testing.expectEqual(Point{ .x = 510, .y = 0 }, p[8]); // div: 3000 / 10
    rec = .{ .a = a };
    try t.outline(t.glyphNamed("C").?, &rec);
    try testing.expectEqualStrings("MLZMLCCLZ", rec.ops.items);
    try testing.expectEqual(Point{ .x = 10, .y = 0 }, rec.pts.items[0]); // B at its side bearing
    try testing.expectEqual(Point{ .x = 300, .y = 200 }, rec.pts.items[2]); // A, moved
    try testing.expectEqual(@as(f32, 900), t.advance(t.glyphNamed("C").?));
    rec = .{ .a = a };
    try testing.expectError(error.Malformed, t.outline(t.glyphNamed("E").?, &rec));
}

test ".notdef is always glyph 0, so 0 never names a real glyph; one is made when the program has none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try Type1.parse(a, try testProgram(a, &.{
        .{ "B", &.{ 0, 450, op.hsbw, op.endchar } },
        .{ ".notdef", &.{ 0, 250, op.hsbw, op.endchar } },
        .{ "A", &.{ 0, 600, op.hsbw, op.endchar } },
    }, &.{}, false), null);
    try testing.expectEqual(0, first.glyphNamed(".notdef"));
    try testing.expect(first.glyphNamed("B").? != 0);
    try testing.expectEqual(450, first.advance(first.glyphNamed("B").?));
    const none = try Type1.parse(a, try testProgram(a, &.{.{ "B", &.{ 0, 450, op.hsbw, op.endchar } }}, &.{}, false), null);
    try testing.expectEqual(0, none.glyphNamed(".notdef"));
    try testing.expectEqual(1, none.glyphNamed("B"));
}

test "a glyph's width is its first hsbw's: nothing after it is run for it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try Type1.parse(a, try testProgram(a, &.{.{ "A", &.{ 0, 600, op.hsbw, 0, 700, op.hsbw, op.endchar } }}, &.{}, false), null);
    try testing.expectEqual(600, t.advance(t.glyphNamed("A").?));
}

test "the eexec part starts where Length1 says, or else at an eexec outside comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try testProgram(a, &.{.{ "A", &.{ 0, 600, op.hsbw, op.endchar } }}, &.{}, false);
    const nl = std.mem.indexOfScalar(u8, plain, '\n').? + 1;
    const data = try std.mem.concat(a, u8, &.{ plain[0..nl], "% decrypted by eexec below\n", plain[nl..] });
    const len1 = std.mem.indexOf(u8, data, "currentfile eexec\n").? + "currentfile eexec\n".len;
    for ([_]?usize{ len1, null }) |l| {
        const t = try Type1.parse(a, data, l);
        try testing.expectEqual(600, t.advance(t.glyphNamed("A").?));
    }
}

test "broken programs and hostile charstrings: an error or a partial outline, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Malformed, Type1.parse(a, "no encrypted part", null));
    try testing.expectError(error.Malformed, Type1.parse(a, "eexec\nab", null));
    // A second Subrs array: refused, so repeats can't add up past max_subrs.
    {
        var priv: std.ArrayList(u8) = .empty;
        try priv.appendSlice(a, "abcd/Subrs 4 array /Subrs 4 array /CharStrings 1 dict dup begin\n");
        const cs = try charstring(a, &.{ 0, 250, op.hsbw, op.endchar });
        try priv.print(a, "/A {d} RD ", .{cs.len});
        try priv.appendSlice(a, cs);
        try priv.appendSlice(a, " ND\nend\n");
        const enc = try a.alloc(u8, priv.items.len);
        encrypt(55665, priv.items, enc);
        const two = try std.mem.concat(a, u8, &.{ "currentfile eexec\n", enc });
        try testing.expectError(error.Malformed, Type1.parse(a, two, null));
        // One array reads.
        const one = try std.mem.replaceOwned(u8, a, priv.items, "/Subrs 4 array /Subrs 4 array", "/Subrs 4 array               ");
        encrypt(55665, one, enc);
        _ = try Type1.parse(a, try std.mem.concat(a, u8, &.{ "currentfile eexec\n", enc }), null);
    }
    // A subroutine calling itself, a seac inside a seac, a callsubr out of
    // range, a stack overflow, a count past the stack.
    const subrs = [_][]const i32{&.{ 0, op.callsubr }};
    var overflow: [30]i32 = @splat(1);
    overflow[29] = op.endchar;
    const data = try testProgram(a, &.{
        .{ ".notdef", &.{ 0, 250, op.hsbw, 0, op.callsubr } },
        .{ "A", &.{ 0, 250, op.hsbw, 0, 0, 0, 65, 65, op.seac } },
        .{ "B", &.{ 0, 250, op.hsbw, 99, op.callsubr } },
        .{ "C", &overflow },
        .{ "D", &.{ 1, 2, 30, 4, op.callothersubr } },
    }, &subrs, false);
    const t = try Type1.parse(a, data, null);
    for (0..t.names.len) |g| {
        var rec: Rec = .{ .a = a };
        try testing.expectError(error.Malformed, t.outline(@intCast(g), &rec));
    }
    // Every prefix and byte flips of a program: parsed or refused.
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    const good = try testProgram(a, &.{.{ "A", &.{ 50, 600, op.hsbw, 0, 0, op.rmoveto, 500, op.hlineto, op.closepath, op.endchar } }}, &subrs, false);
    const work = try a.alloc(u8, good.len);
    for (0..good.len + 2000) |i| {
        const bytes = if (i < good.len) good[0..i] else blk: {
            @memcpy(work, good);
            for (0..1 + r.uintLessThan(usize, 3)) |_| work[r.uintLessThan(usize, good.len)] = r.int(u8);
            break :blk work;
        };
        const tf = Type1.parse(a, bytes, null) catch continue;
        for (0..tf.names.len) |g| {
            var rec: Rec = .{ .a = a };
            tf.outline(@intCast(g), &rec) catch {};
            _ = tf.advance(@intCast(g));
        }
    }
}
