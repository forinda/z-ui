// SPDX-License-Identifier: MIT

//! Numbers as a language writes them: "1,234.5" in English, "1.234,5" in
//! German, "1 234,5" in French, "12,34,567" in Hindi. A `Symbols` is one
//! language's (CLDR's `symbols` and its decimal and percent patterns,
//! `zui.cldr`); `format` writes an integer or a float with it.
//!
//! Grouping follows the pattern's sizes: the first group from the right
//! `primary` digits, the rest `secondary` ("#,##,##0": 3 then 2). CLDR's
//! `minimumGroupingDigits` leaves short numbers ungrouped: Spanish writes
//! "1234" but "12.345".
//!
//! ponytail: Latin digits only (CLDR 49 defaults every zui locale to
//! them); no compact ("1.2K"), scientific or currency formats, and a
//! negative number is the minus sign before it (no negative subpatterns).
//!
//! Spec: https://www.unicode.org/reports/tr35/tr35-numbers.html.

const std = @import("std");

/// A language's number symbols and grouping.
pub const Symbols = struct {
    decimal: []const u8 = ".",
    group: []const u8 = ",",
    minus: []const u8 = "-",
    plus: []const u8 = "+",
    /// What goes before and after a percent: "%" after in English,
    /// " %" (a no-break space) in German, "%" before in Turkish.
    percent_prefix: []const u8 = "",
    percent_suffix: []const u8 = "%",
    infinity: []const u8 = "∞",
    nan: []const u8 = "NaN",
    /// Digits in the group nearest the decimal sign.
    primary: u8 = 3,
    /// Digits in each group after it.
    secondary: u8 = 3,
    /// Digits a number needs past `primary` before it is grouped.
    min_grouping: u8 = 1,
};

/// English's (CLDR's root).
pub const english: Symbols = .{};

/// How a number is written.
pub const Options = struct {
    /// Fraction digits always shown ("1.50" with 2).
    min_fraction: u8 = 0,
    /// Fraction digits at most: rounded half to even there.
    max_fraction: u8 = 3,
    /// Group the integer digits.
    grouping: bool = true,
    /// A fraction of one shown as a percent (0.25 is "25%").
    percent: bool = false,
    /// A plus sign before positive numbers.
    sign: bool = false,
};

/// The largest `max_fraction`.
pub const max_fraction = 17;

/// Writes `value` (an integer or a float) with `sym`.
pub fn format(w: *std.Io.Writer, value: anytype, opts: Options, sym: *const Symbols) std.Io.Writer.Error!void {
    const min_f = @min(opts.min_fraction, max_fraction);
    const max_f = @max(min_f, @min(opts.max_fraction, max_fraction));
    // The digits, without sign: integer part, then fraction.
    var buf: [400]u8 = undefined;
    var negative = false;
    var digits: []const u8 = undefined;
    switch (@typeInfo(@TypeOf(value))) {
        .int, .comptime_int => {
            const v: i128 = value;
            negative = v < 0;
            const a: u128 = @abs(v) * @as(u128, if (opts.percent) 100 else 1);
            digits = std.fmt.bufPrint(&buf, "{d}", .{a}) catch unreachable;
        },
        .float, .comptime_float => {
            var f: f64 = value;
            if (std.math.isNan(f)) return w.writeAll(sym.nan);
            negative = std.math.signbit(f);
            f = @abs(f);
            if (std.math.isInf(f)) {
                if (negative) try w.writeAll(sym.minus);
                return w.writeAll(sym.infinity);
            }
            if (opts.percent) f *= 100;
            digits = roundHalfEven(&buf, f, max_f);
        },
        else => @compileError("zui.number.format takes an integer or a float, not " ++ @typeName(@TypeOf(value))),
    }
    const dot = std.mem.indexOfScalar(u8, digits, '.');
    const int = digits[0 .. dot orelse digits.len];
    var frac: []const u8 = if (dot) |d| digits[d + 1 ..] else "";
    // Trailing zeros past min_fraction go.
    while (frac.len > min_f and frac[frac.len - 1] == '0') frac = frac[0 .. frac.len - 1];
    const zero = std.mem.allEqual(u8, int, '0') and std.mem.allEqual(u8, frac, '0');
    if (negative and !zero) try w.writeAll(sym.minus) else if (opts.sign and !zero) try w.writeAll(sym.plus);
    if (opts.percent) try w.writeAll(sym.percent_prefix);
    // Grouped from the right: primary, then secondary.
    const grouped = opts.grouping and sym.primary > 0 and int.len >= @as(usize, sym.primary) + sym.min_grouping;
    for (int, 0..) |c, i| {
        const left = int.len - i; // digits from here to the decimal sign
        if (grouped and i > 0 and left >= sym.primary and (left == sym.primary or
            (sym.secondary > 0 and (left - sym.primary) % sym.secondary == 0)))
            try w.writeAll(sym.group);
        try w.writeByte(c);
    }
    if (frac.len > 0) {
        try w.writeAll(sym.decimal);
        try w.writeAll(frac);
    }
    if (frac.len < min_f) {
        if (frac.len == 0) try w.writeAll(sym.decimal);
        for (frac.len..min_f) |_| try w.writeByte('0');
    }
    if (opts.percent) try w.writeAll(sym.percent_suffix);
}

/// `f`'s digits ("123.45"), rounded half to even at `places`: the
/// shortest decimal that reads back as `f`, then rounded as a decimal,
/// as ICU does (2.675 is "2.68", though the float is a hair under).
fn roundHalfEven(buf: *[400]u8, f: f64, places: u8) []const u8 {
    // One byte in front for a carry.
    const exact = std.fmt.float.render(buf[1..], f, .{ .mode = .decimal }) catch unreachable;
    const dot = std.mem.indexOfScalar(u8, exact, '.') orelse return exact;
    if (exact.len - dot - 1 <= places) return exact;
    const keep = dot + 1 + places; // index of the first digit dropped
    const rest = exact[keep..];
    const up = rest.len > 0 and (rest[0] > '5' or (rest[0] == '5' and
        (std.mem.indexOfNone(u8, rest[1..], "0") != null or lastDigit(exact[0..keep]) % 2 == 1)));
    var out = buf[0 .. keep + 1];
    out[0] = '0';
    if (up) {
        var i = out.len - 1;
        while (true) : (i -= 1) {
            if (out[i] == '.') continue;
            if (out[i] == '9') {
                out[i] = '0';
            } else {
                out[i] += 1;
                break;
            }
        }
    }
    return if (out[0] == '0' and out.len > 1 and out[1] != '.') out[1..] else out;
}

fn lastDigit(s: []const u8) u8 {
    const c = if (s[s.len - 1] == '.') s[s.len - 2] else s[s.len - 1];
    return c - '0';
}

const testing = std.testing;

fn expectNumber(expected: []const u8, value: anytype, opts: Options, sym: *const Symbols) !void {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try format(&w, value, opts, sym);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "integers and floats grouped and rounded as a language writes them" {
    const de: Symbols = .{ .decimal = ",", .group = ".", .percent_suffix = "\u{a0}%" };
    const fr: Symbols = .{ .decimal = ",", .group = "\u{202f}", .percent_suffix = "\u{202f}%" };
    const hi: Symbols = .{ .secondary = 2 };
    const es: Symbols = .{ .decimal = ",", .group = ".", .min_grouping = 2 };
    const tr: Symbols = .{ .decimal = ",", .group = ".", .percent_prefix = "%", .percent_suffix = "" };
    try expectNumber("1,234,567.891", 1234567.891, .{}, &english);
    try expectNumber("1.234.567,891", 1234567.891, .{}, &de);
    try expectNumber("1\u{202f}234\u{202f}567,891", 1234567.891, .{}, &fr);
    try expectNumber("12,34,567.891", 1234567.891, .{}, &hi);
    try expectNumber("1,23,45,67,890", @as(u64, 1234567890), .{}, &hi);
    try expectNumber("1234", @as(i32, 1234), .{}, &es);
    try expectNumber("12.345", @as(i32, 12345), .{}, &es);
    try expectNumber("999", @as(i32, 999), .{}, &english);
    try expectNumber("1,000", @as(i32, 1000), .{}, &english);
    try expectNumber("-1,000", @as(i32, -1000), .{}, &english);
    try expectNumber("-9,223,372,036,854,775,808", @as(i64, std.math.minInt(i64)), .{}, &english);
    try expectNumber("18446744073709551615", std.math.maxInt(u64), .{ .grouping = false }, &english);
    try expectNumber("+5", @as(u8, 5), .{ .sign = true }, &english);
    try expectNumber("0", @as(u8, 0), .{ .sign = true }, &english);
    // Fractions: trailing zeros to `min_fraction`, rounded at `max_fraction`.
    try expectNumber("1.5", 1.5, .{}, &english);
    try expectNumber("1.50", 1.5, .{ .min_fraction = 2 }, &english);
    try expectNumber("2", 1.9996, .{}, &english);
    try expectNumber("0.12", 0.125, .{ .max_fraction = 2 }, &english); // half to even
    try expectNumber("2", 2.5, .{ .max_fraction = 0 }, &english); // half to even, as ICU
    try expectNumber("4", 3.5, .{ .max_fraction = 0 }, &english);
    try expectNumber("0.13", 0.1251, .{ .max_fraction = 2 }, &english); // past half: up
    try expectNumber("-0.5", -0.5, .{}, &english);
    try expectNumber("0", -0.0001, .{}, &english); // no "-0"
    try expectNumber("7.00", @as(u8, 7), .{ .min_fraction = 2 }, &english);
    try expectNumber("1.2346", 1.23456, .{ .min_fraction = 4, .max_fraction = 2 }, &english); // the minimum wins
    // Percents.
    try expectNumber("25%", 0.25, .{ .percent = true }, &english);
    try expectNumber("12,5\u{a0}%", 0.125, .{ .percent = true, .max_fraction = 1 }, &de);
    try expectNumber("%50", 0.5, .{ .percent = true }, &tr);
    try expectNumber("1,200%", @as(u8, 12), .{ .percent = true }, &english);
    // Not numbers.
    try expectNumber("∞", std.math.inf(f64), .{}, &english);
    try expectNumber("-∞", -std.math.inf(f64), .{}, &english);
    try expectNumber("NaN", std.math.nan(f64), .{}, &english);
    // Past the largest fraction: clamped; huge floats grouped whole.
    try expectNumber("0.3333333333333333", 1.0 / 3.0, .{ .max_fraction = 40 }, &english);
    try expectNumber("2.68", 2.675, .{ .max_fraction = 2 }, &english);
    try expectNumber("10", 9.96, .{ .max_fraction = 1 }, &english);
    try expectNumber("1,000", 999.96, .{ .max_fraction = 1 }, &english);
    try expectNumber("100,000,000,000,000,000,000", 1e20, .{}, &english);
}
