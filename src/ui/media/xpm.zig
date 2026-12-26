// SPDX-License-Identifier: MIT

//! XPM and XBM decoding (#973): X11's pixmaps and bitmaps, C source
//! text read as data, never compiled.
//!
//! Spec: XPM Manual, version 3.4i (Arnaud Le Hors, Groupe Bull, 1996),
//! for XPM 3; X11's bitmap format (Xlib's XReadBitmapFile, the `bitmap`
//! program) for XBM, X10's 16-bit words too.
//!
//! XPM 3: `/* XPM */`, then a C array of strings: the values
//! (`width height ncolors chars_per_pixel`, maybe a hotspot and
//! `XPMEXT`), a string per colour (its characters, then keys and values:
//! `c` colour, `g` and `g4` gray, `m` mono, `s` a symbolic name; the
//! colour preferred), a string per row of pixels, then any extensions.
//! A colour is `None` (transparent), `#` and 1 to 4 hex digits a channel
//! (X's `XParseColor`: the most significant bits), or a name.
//!
//! XBM: `#define <name>_width` and `_height`, then a C array of bytes
//! (or X10's 16-bit words), each row padded to a whole one, the least
//! significant bit leftmost; a set bit is the foreground, black.
//!
//! Untrusted input: the text must be C-shaped (strings or numbers in
//! one array, nothing else around them); every number is bounded, the
//! size capped before pixel memory is taken; a row of the wrong length
//! or a pixel naming no colour is `Malformed`. A file cut short keeps
//! the rows it gave, the rest transparent.
// ponytail: colour names from CSS's table with X11's own gray, green,
// maroon and purple and its grayN/greyN levels; other X11 names (red3,
// navyblue...) draw black. Escapes in XPM strings, XPM 2 (`! XPM2`)
// and XPM 1 are Malformed.

const std = @import("std");
const png = @import("png.zig");
const svg = @import("svg.zig");
const Bitmap = @import("../render/Bitmap.zig");

/// Why an XPM or XBM couldn't be decoded.
pub const Error = error{
    /// Not one, or a broken one: text not C-shaped, a bad number, a row
    /// of the wrong length, a pixel naming no colour.
    Malformed,
    /// More characters a pixel than this decoder takes (8).
    Unsupported,
    /// Bigger than the caller allows (`Options.max_pixels`).
    TooLarge,
} || std.mem.Allocator.Error;

/// A decoded image: premultiplied 0xAARRGGBB pixels, rows top first.
pub const Image = png.Image;

/// How much a decode takes on.
pub const Options = struct {
    /// The most pixels an image may have (64 Mi: 8192 × 8192).
    max_pixels: u64 = 1 << 26,
};

/// The comment an XPM 3 file starts with.
pub const xpm_signature = "/* XPM */";

/// Whether `bytes` start as an XPM 3 file (white space first allowed).
pub fn isXpm(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len and std.ascii.isWhitespace(bytes[i])) i += 1;
    return std.mem.startsWith(u8, bytes[i..], xpm_signature);
}

/// Whether `bytes` start as an XBM file: past white space and comments,
/// `#define <name>_width`.
pub fn isXbm(bytes: []const u8) bool {
    var s: Scanner = .{ .text = bytes[0..@min(bytes.len, 4096)] };
    const hash = s.next() catch return false;
    const define = s.next() catch return false;
    const name = s.next() catch return false;
    return hash.is('#') and define.isWord("define") and name.kind == .word and std.mem.endsWith(u8, name.text, "_width");
}

/// The most a side may say (larger is past any budget).
const max_side = 1 << 24;

/// Tokens of C text: words, numbers, strings and punctuation, past
/// white space and comments.
const Scanner = struct {
    text: []const u8,
    at: usize = 0,

    const Kind = enum { word, number, string, punct, end };
    const Token = struct {
        kind: Kind,
        /// A string's inside, without its quotes.
        text: []const u8 = "",

        fn is(t: Token, c: u8) bool {
            return t.kind == .punct and t.text[0] == c;
        }

        fn isWord(t: Token, w: []const u8) bool {
            return t.kind == .word and std.mem.eql(u8, t.text, w);
        }
    };

    fn next(s: *Scanner) Error!Token {
        const t = s.text;
        while (s.at < t.len) {
            if (std.ascii.isWhitespace(t[s.at])) {
                s.at += 1;
            } else if (std.mem.startsWith(u8, t[s.at..], "/*")) {
                const end = std.mem.indexOfPos(u8, t, s.at + 2, "*/") orelse t.len - 2;
                s.at = end + 2;
            } else if (std.mem.startsWith(u8, t[s.at..], "//")) {
                s.at = std.mem.indexOfScalarPos(u8, t, s.at, '\n') orelse t.len;
            } else break;
        }
        if (s.at >= t.len) return .{ .kind = .end };
        const start = s.at;
        const c = t[start];
        if (c == '"') {
            // A string cut off by the end is the file's end.
            const end = std.mem.indexOfAnyPos(u8, t, start + 1, "\"\\\n") orelse return .{ .kind = .end };
            if (t[end] != '"') return error.Malformed;
            s.at = end + 1;
            return .{ .kind = .string, .text = t[start + 1 .. end] };
        }
        const kind: Kind = if (std.ascii.isDigit(c)) .number else if (std.ascii.isAlphabetic(c) or c == '_') .word else {
            s.at += 1;
            return .{ .kind = .punct, .text = t[start .. start + 1] };
        };
        while (s.at < t.len and (std.ascii.isAlphanumeric(t[s.at]) or t[s.at] == '_')) s.at += 1;
        return .{ .kind = kind, .text = t[start..s.at] };
    }
};

/// A C number (decimal or `0x` hex), at most `limit`.
fn numberOf(text: []const u8, limit: u32) Error!u32 {
    const hex = text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X');
    const v = std.fmt.parseInt(u32, if (hex) text[2..] else text, if (hex) 16 else 10) catch return error.Malformed;
    if (v > limit) return error.Malformed;
    return v;
}

/// Steps over an array's declaration (`static const char *name[] =`)
/// to its `{`; anything else there is not C-shaped. `short` is noted.
fn declaration(s: *Scanner, first: Scanner.Token) Error!bool {
    var t = first;
    var short = false;
    while (true) : (t = try s.next()) switch (t.kind) {
        .word => short = short or std.mem.eql(u8, t.text, "short"),
        .punct => switch (t.text[0]) {
            '{' => return short,
            '*', '[', ']', '=' => {},
            else => return error.Malformed,
        },
        .number => {}, // an array's declared length
        .string, .end => return error.Malformed,
    };
}

/// Decodes an XPM 3 file.
pub fn decodeXpm(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (!isXpm(bytes)) return error.Malformed;
    var s: Scanner = .{ .text = bytes };
    _ = try declaration(&s, try s.next());
    var strings: Strings = .{ .s = &s };
    const values = try strings.next() orelse return error.Malformed;
    var it = std.mem.tokenizeAny(u8, values, " \t");
    var v: [4]u32 = undefined;
    for (&v) |*n| n.* = try numberOf(it.next() orelse return error.Malformed, max_side);
    const width, const height, const ncolors, const cpp = v;
    if (width == 0 or height == 0 or ncolors == 0 or cpp == 0) return error.Malformed;
    if (cpp > 8) return error.Unsupported;
    if (@as(u64, width) * height > opts.max_pixels) return error.TooLarge;

    var colors: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer colors.deinit(gpa);
    for (0..ncolors) |_| {
        const line = try strings.next() orelse return error.Malformed;
        if (line.len < cpp) return error.Malformed;
        try colors.put(gpa, keyOf(line[0..cpp]), colorLine(line[cpp..]) orelse return error.Malformed);
    }
    const pixels = try gpa.alloc(u32, @as(usize, width) * height);
    @memset(pixels, 0);
    errdefer gpa.free(pixels);
    for (0..height) |y| {
        const row = try strings.next() orelse break;
        if (row.len != @as(usize, width) * cpp) return error.Malformed;
        for (0..width) |x| {
            pixels[y * width + x] = colors.get(keyOf(row[x * cpp ..][0..cpp])) orelse return error.Malformed;
        }
    }
    // Extensions, or nothing: still strings to the array's end.
    while (try strings.next()) |_| {}
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// The strings of the array, in order; null at its `}` or the file's end.
const Strings = struct {
    s: *Scanner,
    done: bool = false,
    first: bool = true,

    fn next(st: *Strings) Error!?[]const u8 {
        if (st.done) return null;
        var t = try st.s.next();
        if (!st.first) {
            if (t.is(',')) t = try st.s.next() else if (!t.is('}') and t.kind != .end) return error.Malformed;
        }
        st.first = false;
        switch (t.kind) {
            .string => return t.text,
            .end => {},
            else => if (!t.is('}')) return error.Malformed,
        }
        st.done = true;
        return null;
    }
};

fn keyOf(chars: []const u8) u64 {
    var k: u64 = 0;
    for (chars) |c| k = k << 8 | c;
    return k;
}

/// A colour line's colour, past its characters: `c`, else `g`, `g4`,
/// `m`; null when none is there or one doesn't read.
fn colorLine(rest: []const u8) ?u32 {
    const keys = [_][]const u8{ "c", "g", "g4", "m" };
    var values: [keys.len]?[]const u8 = @splat(null);
    var it = std.mem.tokenizeAny(u8, rest, " \t");
    var current: ?usize = null;
    var start: usize = 0;
    var end: usize = 0;
    while (true) {
        const tok = it.next();
        // A key's name is a value while the key before still has none:
        // `s c c red` names the symbol "c".
        const at_key = if (tok) |t| isKey(t) and (current == null or end > start) else true;
        if (at_key) {
            if (current) |k| {
                if (end <= start) return null; // a key with no value, `s` too
                if (k < keys.len) values[k] = rest[start..end];
            }
            const t = tok orelse break;
            current = for (keys, 0..) |key, i| {
                if (std.mem.eql(u8, t, key)) break i;
            } else keys.len; // `s`: kept out
            start = it.index;
            end = start;
        } else {
            if (current == null) return null; // a value before any key
            if (end == start) start = it.index - tok.?.len;
            end = it.index;
        }
    }
    for (values) |val| if (val) |text| return colorOf(text);
    return null;
}

fn isKey(t: []const u8) bool {
    for ([_][]const u8{ "c", "g", "g4", "m", "s" }) |k| if (std.mem.eql(u8, t, k)) return true;
    return false;
}

/// `None`, `#` hex or a name; null when it doesn't read.
fn colorOf(text: []const u8) ?u32 {
    if (std.ascii.eqlIgnoreCase(text, "none")) return 0;
    if (text[0] == '#') {
        const digits = text[1..];
        if (digits.len == 0 or digits.len % 3 != 0 or digits.len > 12) return null;
        const d = digits.len / 3;
        var c: [3]u8 = undefined;
        for (&c, 0..) |*ch, i| {
            const v = std.fmt.parseInt(u16, digits[i * d ..][0..d], 16) catch return null;
            // The most significant bits, as XParseColor takes them.
            ch.* = @truncate(switch (d) {
                1 => v << 4,
                2 => v,
                3 => v >> 4,
                else => v >> 8,
            });
        }
        return Bitmap.pack(.{ .r = c[0], .g = c[1], .b = c[2], .a = 255 });
    }
    return Bitmap.pack(.{ .r = 0, .g = 0, .b = 0, .a = 255 }) | named(text);
}

/// A colour name's RGB (spaces, tabs and case aside): X11's where it differs
/// from CSS, its gray levels, CSS's; unknown ones black.
fn named(text: []const u8) u24 {
    var buf: [48]u8 = undefined;
    var n: usize = 0;
    for (text) |c| if (c != ' ' and c != '\t') {
        if (n == buf.len) return 0;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    };
    const name = buf[0..n];
    const x11 = std.StaticStringMap(u24).initComptime(.{
        .{ "gray", 0xbebebe },   .{ "grey", 0xbebebe },   .{ "green", 0x00ff00 },
        .{ "maroon", 0xb03060 }, .{ "purple", 0xa020f0 },
    });
    if (x11.get(name)) |c| return c;
    for ([_][]const u8{ "gray", "grey" }) |g| if (name.len > g.len and std.mem.startsWith(u8, name, g)) {
        const level = std.fmt.parseInt(u8, name[g.len..], 10) catch break;
        if (level > 100) break;
        // rgb.txt's levels: N% of 255, a half rounded down.
        const v: u24 = (@as(u24, level) * 255 + 49) / 100;
        return v << 16 | v << 8 | v;
    };
    return svg.named.get(name) orelse 0;
}

/// Decodes an XBM file.
pub fn decodeXbm(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Image {
    if (!isXbm(bytes)) return error.Malformed;
    var s: Scanner = .{ .text = bytes };
    var width: ?u32 = null;
    var height: ?u32 = null;
    var t = try s.next();
    while (t.is('#')) : (t = try s.next()) {
        if (!(try s.next()).isWord("define")) return error.Malformed;
        const name = try s.next();
        const value = try s.next();
        if (name.kind != .word or value.kind != .number) return error.Malformed;
        const n = try numberOf(value.text, max_side);
        if (std.mem.endsWith(u8, name.text, "_width")) width = n;
        if (std.mem.endsWith(u8, name.text, "_height")) height = n;
    }
    const w = width orelse return error.Malformed;
    const h = height orelse return error.Malformed;
    if (w == 0 or h == 0) return error.Malformed;
    if (@as(u64, w) * h > opts.max_pixels) return error.TooLarge;
    const short = try declaration(&s, t);
    const bits: u32 = if (short) 16 else 8;
    const per_row = (w + bits - 1) / bits;
    const pixels = try gpa.alloc(u32, @as(usize, w) * h);
    @memset(pixels, 0);
    errdefer gpa.free(pixels);
    const black = Bitmap.pack(.{ .r = 0, .g = 0, .b = 0, .a = 255 });
    const white = Bitmap.pack(.{ .r = 255, .g = 255, .b = 255, .a = 255 });
    const limit: u32 = if (short) 0xffff else 0xff;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (i > 0) {
            const sep = try s.next();
            if (sep.is('}') or sep.kind == .end) break;
            if (!sep.is(',')) return error.Malformed;
        }
        const tok = try s.next();
        if (tok.is('}') or tok.kind == .end) break;
        if (tok.kind != .number) return error.Malformed;
        const word = try numberOf(tok.text, limit);
        // Values past the bitmap's: read, not drawn.
        if (i >= @as(usize, per_row) * h) continue;
        const y = i / per_row;
        const x0 = (i % per_row) * bits;
        for (0..bits) |b| {
            const x = x0 + b;
            if (x >= w) break;
            pixels[y * w + x] = if (word >> @intCast(b) & 1 != 0) black else white;
        }
    }
    return .{ .width = w, .height = h, .pixels = pixels };
}

const testing = std.testing;

fn pix(r: u8, g: u8, b: u8, a: u8) u32 {
    return Bitmap.pack(.{ .r = r, .g = g, .b = b, .a = a });
}

test "#973: an XPM of two characters a pixel (a space among them), as Pillow decodes it" {
    const got = try decodeXpm(testing.allocator, @embedFile("testdata/xpm/hex2.xpm"), .{});
    defer got.deinit(testing.allocator);
    const want = try png.decode(testing.allocator, @embedFile("testdata/xpm/hex2.png"), .{});
    defer want.deinit(testing.allocator);
    try testing.expectEqual(want.width, got.width);
    try testing.expectEqualSlices(u32, want.pixels, got.pixels);
}

test "#973: XPM keys: c preferred in any order, g, mono, names with spaces, #rgb as X's top bits, 16 bits, a symbolic name" {
    const img = try decodeXpm(testing.allocator, @embedFile("testdata/xpm/keys.xpm"), .{});
    defer img.deinit(testing.allocator);
    // rgb.txt: light slate gray 119 136 153, LightSkyBlue 135 206 250, gray50 127.
    try testing.expectEqualSlices(u32, &.{
        pix(119, 136, 153, 255), pix(135, 206, 250, 255), pix(127, 127, 127, 255),
        pix(255, 255, 255, 255), pix(240, 240, 240, 255), pix(255, 0, 0, 255),
    }, img.pixels);
}

test "#973: XPM keys taken as values while the key before has none; tabs inside a colour's name" {
    // `s c`: the symbolic name is "c"; then `c red`.
    try testing.expectEqual(colorLine("c red"), colorLine("s c c red"));
    try testing.expectEqual(colorLine("c red"), colorLine("s s c red"));
    try testing.expect(colorLine("c red").? != Bitmap.pack(.{ .r = 0, .g = 0, .b = 0, .a = 255 }));
    // A key with no value still refused.
    try testing.expectEqual(@as(?u32, null), colorLine("s sym c"));
    try testing.expectEqual(@as(?u32, null), colorLine("c red s"));
    // light<TAB>slate gray, as lightslategray.
    try testing.expectEqual(colorLine("c lightslategray"), colorLine("c light\tslate gray"));
    try testing.expect(colorLine("c lightslategray").? != Bitmap.pack(.{ .r = 0, .g = 0, .b = 0, .a = 255 }));
}

test "#973: XPM: None transparent, comments anywhere, a file cut short keeps its rows" {
    const text =
        \\/* XPM */
        \\static char *x[] = {
        \\/* values */ "2 2 2 1",
        \\"a c None", // a comment
        \\"b c green",
        \\"ab", /* row */ "ba"
        \\};
    ;
    const img = try decodeXpm(testing.allocator, text, .{});
    defer img.deinit(testing.allocator);
    const g = pix(0, 255, 0, 255);
    try testing.expectEqualSlices(u32, &.{ 0, g, g, 0 }, img.pixels);
    const cut = try decodeXpm(testing.allocator, text[0 .. std.mem.indexOf(u8, text, "\"ba").? + 2], .{});
    defer cut.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{ 0, g, 0, 0 }, cut.pixels);
}

test "#973: XPM refused: not C-shaped, quoting tricks, rows and colours that don't fit, sizes past the cap" {
    const gpa = testing.allocator;
    const cases = [_][]const u8{
        "/* XPM */ int x = 3; { \"1 1 1 1\", \"a c red\", \"a\" };", // a `;` before the array
        "/* XPM */ char *x[] = { \"1 1 1 1\" \"a c red\" \"a\" };", // no commas
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c \\\"red\", \"a\" };", // an escape
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c red\nb\", \"a\" };", // a newline in a string
        "/* XPM */ char *x[] = { \"2 1 1 1\", \"a c red\", \"a\" };", // a short row
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c red\", \"aa\" };", // a long one
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c red\", \"a\n\" };", // a newline ending the last
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a red c blue\", \"a\" };", // a value before the first key
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c red\", \"b\" };", // no such colour
        "/* XPM */ char *x[] = { \"1 1 2 1\", \"a c red\" };", // fewer colours than said
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a\", \"a\" };", // a colour of no key
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c\", \"a\" };", // a key of no value
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a red\", \"a\" };", // a value before any key
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c #12\", \"a\" };", // hex not three channels
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c #gg0000\", \"a\" };",
        "/* XPM */ char *x[] = { \"1 1\", \"a c red\", \"a\" };", // values cut
        "/* XPM */ char *x[] = { \"0 1 1 1\", \"a c red\", \"\" };",
        "/* XPM */ char *x[] = { \"1 1 1 1\", \"a c red\", \"a\", 3 };",
        "/* XPM */ char *x[] = { 4 };",
    };
    for (cases) |c| try testing.expectError(error.Malformed, decodeXpm(gpa, c, .{}));
    try testing.expectError(error.Unsupported, decodeXpm(gpa, "/* XPM */ char *x[] = { \"1 1 1 9\", \"aaaaaaaaa c red\", \"aaaaaaaaa\" };", .{}));
    try testing.expectError(error.TooLarge, decodeXpm(testing.failing_allocator, "/* XPM */ char *x[] = { \"16777216 16777216 1 1\" };", .{}));
    try testing.expectError(error.Malformed, decodeXpm(gpa, "/* XPM */ char *x[] = { \"99999999999 1 1 1\" };", .{}));
    try testing.expect(isXpm("  \n/* XPM */"));
    try testing.expect(!isXpm("! XPM2"));
}

test "#973: XPM colour names: X11's gray, green, maroon, purple, gray levels as rgb.txt, CSS names, unknown ones black" {
    try testing.expectEqual(@as(u24, 0xbebebe), named("Gray"));
    try testing.expectEqual(@as(u24, 0x00ff00), named("green"));
    try testing.expectEqual(@as(u24, 0xb03060), named("maroon"));
    try testing.expectEqual(@as(u24, 0xa020f0), named("purple"));
    // rgb.txt: gray0 0, grey1 3, gray49 125, gray50 127, gray51 130, gray99 252, gray100 255.
    for ([_][2]u8{ .{ 0, 0 }, .{ 1, 3 }, .{ 49, 125 }, .{ 50, 127 }, .{ 51, 130 }, .{ 99, 252 }, .{ 100, 255 } }) |c| {
        var buf: [8]u8 = undefined;
        const v: u24 = c[1];
        try testing.expectEqual(v << 16 | v << 8 | v, named(try std.fmt.bufPrint(&buf, "grey{d}", .{c[0]})));
    }
    try testing.expectEqual(@as(u24, 0), named("gray101"));
    // 1 to 4 hex digits a channel: the most significant 8 bits of each.
    try testing.expectEqual(pix(0x12, 0x56, 0x9a, 255), colorOf("#123456789ABC").?);
    try testing.expectEqual(pix(0x12, 0x45, 0x78, 255), colorOf("#123456789").?);
    try testing.expectEqual(pix(0x10, 0x20, 0x30, 255), colorOf("#123").?);
    try testing.expectEqual(@as(u24, 0x778899), named("Light Slate Gray"));
    try testing.expectEqual(@as(u24, 0), named("red3"));
    try testing.expectEqual(@as(u24, 0), named("a very long colour name that fits no table at all"));
}

test "#973: XBM: set bits black (X11's foreground), the least significant leftmost, rows padded; X10's 16-bit words" {
    const gpa = testing.allocator;
    const b = pix(0, 0, 0, 255);
    const w = pix(255, 255, 255, 255);
    {
        // Pillow wrote its white as set bits: X11 draws them black.
        const img = try decodeXbm(gpa, @embedFile("testdata/xpm/pillow.xbm"), .{});
        defer img.deinit(gpa);
        try testing.expectEqualSlices(u32, &.{
            w, b, b, b, b, b, b, b, b, b,
            b, b, b, b, w, b, b, b, b, b,
            b, b, b, b, b, b, b, b, b, w,
        }, img.pixels);
    }
    {
        const img = try decodeXbm(gpa, @embedFile("testdata/xpm/x10.xbm"), .{});
        defer img.deinit(gpa);
        // Two words a row: 0x0001 0x0002, then 0x8003 0x0001.
        var want: [36]u32 = @splat(w);
        for ([_]usize{ 0, 17, 18, 19, 18 + 15, 18 + 16 }) |i| want[i] = b;
        try testing.expectEqualSlices(u32, &want, img.pixels);
    }
}

test "#973: XBM: cut short keeps what came; refused: values past a byte, no height, not C-shaped" {
    const gpa = testing.allocator;
    {
        const img = try decodeXbm(gpa, "#define a_width 8\n#define a_height 2\nstatic char a_bits[] = { 0x01", .{});
        defer img.deinit(gpa);
        try testing.expectEqual(pix(0, 0, 0, 255), img.pixels[0]);
        try testing.expectEqual(@as(u32, 0), img.pixels[8]);
    }
    const cases = [_][]const u8{
        "#define a_width 8\n#define a_height 1\nstatic char a_bits[] = { 0x100 };",
        "#define a_width 8\nstatic char a_bits[] = { 0x01 };",
        "#define a_width 8\n#define a_height 1\nstatic char a_bits[] = { 0x01; };",
        "#define a_width 8\n#define a_height 1\nstatic char a_bits[] = ( 0x01 );",
        "#define a_width 8\n#define a_height 1\nstatic char a_bits[] = { \"x\" };",
        "#define a_width 8\n#define a_height 1\n#undef x\n",
        "#define a_width 0\n#define a_height 1\nstatic char a_bits[] = { 0 };",
        "#define a_width 8\n#define a_height 1\nstatic char a_bits[] = { 0x01 0x02 };",
    };
    for (cases) |c| try testing.expectError(error.Malformed, decodeXbm(gpa, c, .{}));
    try testing.expectError(error.TooLarge, decodeXbm(testing.failing_allocator, "#define a_width 16777216\n#define a_height 16777216\n", .{}));
    try testing.expect(isXbm("/* hi */\n#define x_width 3"));
    try testing.expect(!isXbm("#define x_height 3"));
    try testing.expect(!isXbm("#include <x>"));
}

test "#973: every prefix and byte flips of the fixtures never crash; out of memory cleanly" {
    const seeds = [_][]const u8{
        @embedFile("testdata/xpm/hex2.xpm"),   @embedFile("testdata/xpm/keys.xpm"),
        @embedFile("testdata/xpm/pillow.xbm"), @embedFile("testdata/xpm/x10.xbm"),
    };
    var buf: [2048]u8 = undefined;
    for (seeds) |seed| {
        for (0..seed.len) |n| {
            if (decodeXpm(testing.allocator, seed[0..n], .{})) |img| img.deinit(testing.allocator) else |_| {}
            if (decodeXbm(testing.allocator, seed[0..n], .{})) |img| img.deinit(testing.allocator) else |_| {}
        }
        for (0..seed.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
            @memcpy(buf[0..seed.len], seed);
            buf[i] ^= x;
            if (decodeXpm(testing.allocator, buf[0..seed.len], .{ .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
            if (decodeXbm(testing.allocator, buf[0..seed.len], .{ .max_pixels = 1 << 16 })) |img| img.deinit(testing.allocator) else |_| {}
        };
    }
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const img = try decodeXpm(gpa, @embedFile("testdata/xpm/hex2.xpm"), .{});
            img.deinit(gpa);
            const bm = try decodeXbm(gpa, @embedFile("testdata/xpm/x10.xbm"), .{});
            bm.deinit(gpa);
        }
    }.run, .{});
}
