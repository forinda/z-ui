// SPDX-License-Identifier: MIT

//! Styles as data (#957): a theme and named styles read from a ZON file
//! at run time, so a look can be changed without building the app again
//! (a designer's file, the website's theme builder's export, a file
//! `zui.LiveStyles` reads again as it's saved).
//!
//!     .{
//!         .theme = .{ .scheme = .dark, .colors = .{ .background = "#1e1e2e", ... }, ... },
//!         .styles = .{
//!             .primary_button = .{ .background = .{ .solid = "#89b4fa" }, .radius = 8 },
//!             .card = .{ .shadows = .{ .{ .y = 2, .blur = 8, .color = "#00000040" } } },
//!         },
//!     }
//!
//! The file holds `Theme`'s and `Style`'s fields as their ZON, colors as
//! strings: `"#rgb"`, `"#rrggbb"` or `"#rrggbbaa"` (`FileOf`). Both parts
//! are optional; a style holds only what it sets, and so does a theme
//! (#1158): it's laid over a preset, `.base = .light` (the default) or
//! `.dark`, whose values fill in whatever it leaves out, nested fields
//! too (`.colors = .{ .accent = "#e01b24" }` alone is the preset with
//! that accent).
//!
//! Files are untrusted: `Styles.load` bounds their size, nesting, number
//! of styles, stops and shadows, and refuses numbers that aren't finite or
//! are past `max_magnitude`, colors that aren't one, a scale past
//! `max_scale`, a backdrop blur past `max_backdrop_blur`, an opacity
//! outside 0..1 and a keyboard focus's outline under 1 px wide (it
//! would hide where the focus is). What's wrong is said with its line
//! and column (`Problem`). What loads is audited for contrast
//! (`Theme.audit`; each style as the theme it makes) and every pair under
//! its minimum warned of with the style's name.
//!
//! `write` gives the file back, compact, fields at their defaults left
//! out, colors as `"#rrggbb"` (`"#rrggbbaa"` when translucent): a file
//! `write` made reads back to the same bytes.
//!
//! Spec: https://ziglang.org/documentation/master/#Zig-Object-Notation
// ponytail: no selectors or cascade between named styles (one can't
// extend another); an app lays two over each other itself.

const std = @import("std");
const Zoir = std.zig.Zoir;
const Serializer = std.zon.Serializer;
const theme_zig = @import("theme.zig");
const Theme = theme_zig.Theme;
const Style = theme_zig.Style;
const Color = @import("../render/color.zig").Color;
const path = @import("../render/path.zig");
const screen = @import("../builder/screen.zig");
const log = std.log.scoped(.core);

/// The most bytes `load` reads.
pub const max_bytes = 256 * 1024;
/// The deepest braces nest in a file.
pub const max_depth = 16;
/// The most styles a file names.
pub const max_styles = 256;
/// The longest style name, in bytes.
pub const max_name = 64;
/// The largest a number is, either way: logical pixels, a size, an angle.
pub const max_magnitude = 1e6;
/// The largest a transform scales, either way.
pub const max_scale = 16;
/// The most a backdrop is blurred, in logical pixels.
pub const max_backdrop_blur = 32;

/// Why `Styles.load` refused a file: past `max_bytes` (or a style's
/// stops or shadows past theirs), braces past
/// `max_depth`, more than `max_styles`, a token ZON lacks, a value out of
/// bounds, the ZON parser's errors (`Problem` says where), out of memory.
pub const LoadError = error{ TooLarge, TooDeep, TooMany, Malformed, InvalidStyle, ParseZon, OutOfMemory };

/// What was wrong with a file `load` refused, and where: as a screen
/// file's (`builder.screen.Problem`), `fmt` writes
/// `path:line:column: error: ...`.
pub const Problem = screen.Problem;

/// A theme and named styles read from a file, in an arena of their own.
pub const Styles = struct {
    arena: std.heap.ArenaAllocator,
    /// The file's theme; null when it has none.
    theme: ?Theme = null,
    /// The styles' names, in the file's order, beside `styles`.
    names: []const []const u8 = &.{},
    styles: []const Style = &.{},
    /// #1152: a widget kind's default style (`.kinds = .{ .button =
    /// .{...} }`), by the builder's kind names, beside `kind_styles`.
    kind_names: []const []const u8 = &.{},
    kind_styles: []const Style = &.{},

    /// Frees the set: its theme, names and styles go with it.
    pub fn deinit(s: *Styles) void {
        s.arena.deinit();
        s.* = undefined;
    }

    /// The style named `name`; null when the file has none of it.
    // ponytail: a scan of at most `max_styles` names; a map if a frame
    // asks for many.
    /// #1152: names apart by spaces compose, left to right, each laid
    /// over the ones before (`Style.over`): `"card activatable"`; null
    /// when any is missing.
    pub fn get(s: *const Styles, name: []const u8) ?Style {
        var it = std.mem.tokenizeScalar(u8, name, ' ');
        var out: ?Style = null;
        while (it.next()) |word| {
            const st = s.byName(word) orelse return null;
            out = if (out) |o| o.over(st) else st;
        }
        return out;
    }

    fn byName(s: *const Styles, name: []const u8) ?Style {
        for (s.names, s.styles) |n, st| if (std.mem.eql(u8, n, name)) return st;
        return null;
    }

    /// #1152: the default style of widget kind `kind` (the builder's
    /// names: `button`, `panel`...); null for one the file doesn't give.
    pub fn forKind(s: *const Styles, kind: []const u8) ?Style {
        for (s.kind_names, s.kind_styles) |n, st| if (std.mem.eql(u8, n, kind)) return st;
        return null;
    }

    /// Reads a styles file's `bytes` (untrusted). Refused: past
    /// `max_bytes` `TooLarge`, anything ZON doesn't have `Malformed`,
    /// braces nested past `max_depth` `TooDeep`, more than `max_styles`
    /// `TooMany`, a paint of more than `Style.max_stops` stops or more
    /// than `Style.max_shadows` shadows `TooLarge`, a value out of bounds
    /// (see the file's header) `InvalidStyle`, else what ZON couldn't
    /// read `ParseZon`; `problem`, when given, says what and where. What
    /// loads is audited (`audit`), each finding warned of.
    pub fn load(gpa: std.mem.Allocator, bytes: []const u8, problem: ?*Problem) LoadError!Styles {
        @setEvalBranchQuota(100_000); // std.zon's checks of the file's types
        if (bytes.len > max_bytes) return error.TooLarge;
        var s: Styles = .{ .arena = .init(gpa) };
        var kept = false;
        errdefer if (!kept) s.arena.deinit();
        const a = s.arena.allocator();
        const source = try a.dupeSentinel(u8, bytes, 0);
        try screen.shallow(source, max_depth);
        var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
        defer ast.deinit(gpa);
        var zoir = try std.zig.ZonGen.generate(gpa, ast, .{});
        defer zoir.deinit(gpa);
        // Each error's place is found from the file's start: only the
        // first few.
        var shown = zoir;
        shown.compile_errors = zoir.compile_errors[0..@min(zoir.compile_errors.len, screen.max_errors)];
        var cx: Cx = .{ .a = a, .ast = &ast, .zoir = &shown };
        cx.read(&s) catch |e| {
            // The errors live in the arena: it goes to the problem.
            if (e != error.OutOfMemory and cx.diag.errors.len > 0) if (problem) |p| {
                p.deinit();
                p.* = .{ .arena = s.arena, .diag = cx.diag };
                kept = true;
            };
            return e;
        };
        s.warn();
        return s;
    }

    /// Writes the set as a file `load` reads back: compact, fields at
    /// their defaults left out, colors as `"#rrggbb"` or `"#rrggbbaa"`.
    pub fn write(s: *const Styles, w: *std.Io.Writer) std.Io.Writer.Error!void {
        @setEvalBranchQuota(100_000);
        var ser: Serializer = .{ .writer = w, .options = .{ .whitespace = false } };
        var top = try ser.beginStruct(.{});
        if (s.theme) |t| {
            try top.fieldPrefix("theme");
            // #1158: over the preset of its scheme, what equals it left out.
            const base: Theme = if (t.scheme == .dark) .dark else .light;
            var th = try ser.beginStruct(.{});
            if (t.scheme == .dark) {
                try th.fieldPrefix("base");
                try ser.ident("dark");
            }
            try putFields(&ser, &th, t, base);
            try th.end();
        }
        if (s.names.len > 0) {
            try top.fieldPrefix("styles");
            var all = try ser.beginStruct(.{});
            for (s.names, s.styles) |n, st| {
                try all.fieldPrefix(n);
                try put(&ser, st);
            }
            try all.end();
        }
        if (s.kind_names.len > 0) {
            try top.fieldPrefix("kinds");
            var all = try ser.beginStruct(.{});
            for (s.kind_names, s.kind_styles) |n, st| {
                try all.fieldPrefix(n);
                try put(&ser, st);
            }
            try all.end();
        }
        try top.end();
        try w.writeByte('\n');
    }

    /// Writes a line for every contrast pair under its minimum: the
    /// theme's (`theme: ...`), then each style's as the theme it makes
    /// over it (`style card: ...`; with no theme in the file, over both
    /// presets, `style card (over dark): ...`), a style's own findings
    /// only (those its theme has too left out), then its paints and the
    /// looks its states make (`Theme.auditStyle`, text on what's beneath
    /// a background, `.{}`'s use). Returns how many.
    pub fn audit(s: *const Styles, w: *std.Io.Writer) std.Io.Writer.Error!usize {
        var n: usize = 0;
        var buf: [Theme.max_findings]Theme.Finding = undefined;
        var base_buf: [Theme.max_findings]Theme.Finding = undefined;
        var look_buf: [64]Theme.StyleFinding = undefined;
        var name_buf: [max_name + 8]u8 = undefined;
        if (s.theme) |*t| for (t.audit(&buf)) |x| {
            try w.print("theme: {f}\n", .{t.describe(x)});
            n += 1;
        };
        const presets = [_]Theme{ .dark, .light };
        const one = [_]Theme{s.theme orelse .dark};
        const bases: []const Theme = if (s.theme != null) &one else &presets;
        // Named styles, then the kinds' defaults (`kind button`).
        for (0..s.names.len + s.kind_names.len) |i| {
            const kind = i >= s.names.len;
            const name = if (kind) std.fmt.bufPrint(&name_buf, "kind {s}", .{s.kind_names[i - s.names.len]}) catch unreachable else s.names[i];
            const st = if (kind) s.kind_styles[i - s.names.len] else s.styles[i];
            for (bases) |*base| {
                for (base.auditStyle(st, .{}, &look_buf)) |x| {
                    if (s.theme == null)
                        try w.print("style {s} (over {t}): {f}\n", .{ name, base.scheme, x })
                    else
                        try w.print("style {s}: {f}\n", .{ name, x });
                    n += 1;
                }
                if (!st.hasTokens()) continue;
                const own = base.audit(&base_buf);
                const made = base.styled(st);
                for (made.audit(&buf)) |x| {
                    const inherited = for (own) |b| {
                        if (std.meta.eql(b.pair, x.pair) and b.ratio == x.ratio) break true;
                    } else false;
                    if (inherited) continue;
                    if (s.theme == null)
                        try w.print("style {s} (over {t}): {f}\n", .{ name, base.scheme, made.describe(x) })
                    else
                        try w.print("style {s}: {f}\n", .{ name, made.describe(x) });
                    n += 1;
                }
            }
        }
        return n;
    }

    /// `audit`'s lines as `core` warnings.
    // ponytail: the first 8 KiB of findings.
    fn warn(s: *const Styles) void {
        var buf: [8192]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        _ = s.audit(&w) catch {};
        var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
        while (lines.next()) |l| if (l.len > 0) log.warn("styles: {s}", .{l});
    }
};

/// Reads a file that must hold a theme (`Styles.load`; one without is
/// `InvalidStyle`): its `theme` set, its styles too when it has some.
pub fn loadTheme(gpa: std.mem.Allocator, bytes: []const u8, problem: ?*Problem) LoadError!Styles {
    var s = try Styles.load(gpa, bytes, problem);
    if (s.theme == null) {
        s.deinit();
        return error.InvalidStyle;
    }
    return s;
}

/// `T` as a file spells it: every `Color` a string (`"#rrggbb"`),
/// `std.EnumArray`s (a theme's `syntax`) a struct of a field per key.
/// What the website's theme builder writes.
pub fn FileOf(comptime T: type) type {
    return Mirror(T, []const u8);
}

/// `T` with each `Color` as `C`: the file's shape. A field holding a color
/// with a default other than null or empty is optional here, null the
/// default.
fn Mirror(comptime T: type, comptime C: type) type {
    @setEvalBranchQuota(1_000_000);
    if (T == Color) return C;
    if (!hasColor(T)) return T;
    return switch (@typeInfo(T)) {
        .optional => |o| ?Mirror(o.child, C),
        .pointer => |p| []const Mirror(p.child, C),
        .array => |arr| [arr.len]Mirror(arr.child, C),
        .@"struct" => |st| blk: {
            if (isEnumArray(T)) {
                const keys = std.meta.fieldNames(T.Key);
                var types: [keys.len]type = undefined;
                for (&types) |*t| t.* = Mirror(T.Value, C);
                break :blk @Struct(.auto, null, keys, &types, &@splat(.{}));
            }
            var types: [st.field_names.len]type = undefined;
            var attrs: [st.field_names.len]std.lang.Type.Struct.FieldAttributes = undefined;
            for (st.field_names, st.field_types, st.field_attrs, &types, &attrs) |_, F, fa, *t, *at| {
                const mode = modeOf(F, fa);
                t.* = switch (mode) {
                    .same => F,
                    .mapped => Mirror(F, C),
                    .wrapped => ?Mirror(F, C),
                };
                at.* = switch (mode) {
                    .same => fa,
                    .mapped => if (fa.default_value_ptr == null) .{} else switch (@typeInfo(F)) {
                        .optional => .{ .default_value_ptr = @ptrCast(&@as(Mirror(F, C), null)) },
                        else => .{ .default_value_ptr = @ptrCast(&@as(Mirror(F, C), &.{})) },
                    },
                    .wrapped => .{ .default_value_ptr = @ptrCast(&@as(?Mirror(F, C), null)) },
                };
            }
            break :blk @Struct(.auto, null, st.field_names, &types, &attrs);
        },
        .@"union" => |u| blk: {
            var types: [u.field_names.len]type = undefined;
            for (u.field_types, &types) |F, *t| t.* = Mirror(F, C);
            break :blk @Union(.auto, u.tag_type, u.field_names, &types, &@splat(.{}));
        },
        else => @compileError("styles: no file form for " ++ @typeName(T)),
    };
}

/// #1158: `T` as a theme in a file may write it: every field optional,
/// a struct's fields too (an `EnumArray`'s by key), so what it leaves out
/// is the preset's; leaves (colors, numbers, slices, unions) as `In`.
fn Partial(comptime T: type) type {
    @setEvalBranchQuota(1_000_000);
    if (T == Color) return Zoir.Node.Index;
    const info = @typeInfo(T);
    if (info != .@"struct") return In(T);
    const names = if (isEnumArray(T)) std.meta.fieldNames(T.Key) else info.@"struct".field_names;
    var types: [names.len]type = undefined;
    var attrs: [names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (names, &types, &attrs) |n, *t, *a| {
        const F = if (isEnumArray(T)) T.Value else @FieldType(T, n);
        // Already optional: null keeps the preset's (ZON has no `??T`).
        const P = if (@typeInfo(F) == .optional) Partial(F) else ?Partial(F);
        t.* = P;
        a.* = .{ .default_value_ptr = @ptrCast(&@as(P, null)) };
    }
    return @Struct(.auto, null, names, &types, &attrs);
}

/// A file's theme: `Partial(Theme)` and the preset it's laid over.
const ThemeIn = blk: {
    const P = @typeInfo(Partial(Theme)).@"struct";
    const Base = enum { light, dark };
    break :blk @Struct(.auto, null, P.field_names ++ .{"base"}, P.field_types ++ .{?Base}, P.field_attrs ++ .{std.lang.Type.Struct.FieldAttributes{ .default_value_ptr = @ptrCast(&@as(?Base, null)) }});
};

/// What the file read before its colors are: each a node, so a wrong
/// one is said where it is.
fn In(comptime T: type) type {
    return Mirror(T, Zoir.Node.Index);
}

const Mode = enum {
    /// No color inside: as it is.
    same,
    /// Mirrored; a default (none, null, empty) as the type's own.
    mapped,
    /// Mirrored and made optional: null is the field's default.
    wrapped,
};

fn modeOf(comptime F: type, comptime fa: std.lang.Type.Struct.FieldAttributes) Mode {
    if (!hasColor(F)) return .same;
    const d = fa.defaultValue(F) orelse return .mapped;
    switch (@typeInfo(F)) {
        .optional => {
            if (d != null) @compileError("styles: a color field's default must be null");
            return .mapped;
        },
        .pointer => {
            if (d.len != 0) @compileError("styles: a color list's default must be empty");
            return .mapped;
        },
        else => return .wrapped,
    }
}

fn isEnumArray(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "Key") and @hasDecl(T, "Value") and
        @TypeOf(T.Key) == type and @TypeOf(T.Value) == type and T == std.EnumArray(T.Key, T.Value);
}

fn hasColor(comptime T: type) bool {
    @setEvalBranchQuota(1_000_000);
    if (T == Color) return true;
    return switch (@typeInfo(T)) {
        .optional => |o| hasColor(o.child),
        .pointer => |p| p.size == .slice and hasColor(p.child),
        .array => |arr| hasColor(arr.child),
        .@"struct" => |st| for (st.field_types) |F| {
            if (hasColor(F)) break true;
        } else false,
        .@"union" => |u| for (u.field_types) |F| {
            if (hasColor(F)) break true;
        } else false,
        else => false,
    };
}

/// A color as a file writes it: `"#rrggbb"`, `"#rrggbbaa"` when not
/// opaque.
fn hexOf(c: Color, buf: *[9]u8) []const u8 {
    const digits = "0123456789abcdef";
    buf[0] = '#';
    const parts = [4]u8{ c.r, c.g, c.b, c.a };
    for (parts, 0..) |p, i| {
        buf[1 + 2 * i] = digits[p >> 4];
        buf[2 + 2 * i] = digits[p & 15];
    }
    return if (c.a == 255) buf[0..7] else buf[0..9];
}

/// `"#rgb"`, `"#rrggbb"` or `"#rrggbbaa"` (either case), or (#1150)
/// `"oklch(L C H)"` and `"oklab(L a b)"` as CSS Color 4 writes them (L
/// 0..1 or a percent, H degrees, `/ alpha` 0..1 or a percent; gamut
/// mapped by chroma); else null.
fn parseColor(s: []const u8) ?Color {
    if (std.mem.startsWith(u8, s, "oklch(") or std.mem.startsWith(u8, s, "oklab(")) return parseOk(s);
    if (s.len < 1 or s[0] != '#') return null;
    const h = s[1..];
    var v: [8]u8 = undefined;
    switch (h.len) {
        3 => for (h, 0..) |c, i| {
            v[2 * i] = c;
            v[2 * i + 1] = c;
        },
        6, 8 => @memcpy(v[0..h.len], h),
        else => return null,
    }
    const n: usize = if (h.len == 8) 8 else 6;
    var out: [4]u8 = .{ 0, 0, 0, 255 };
    for (0..n / 2) |i| {
        // Digits only: `parseInt` would take a sign.
        const hi = std.fmt.charToDigit(v[2 * i], 16) catch return null;
        const lo = std.fmt.charToDigit(v[2 * i + 1], 16) catch return null;
        out[i] = hi << 4 | lo;
    }
    return .{ .r = out[0], .g = out[1], .b = out[2], .a = out[3] };
}

fn parseOk(s: []const u8) ?Color {
    if (s.len > 64 or s[s.len - 1] != ')') return null;
    const lch = s[3] == 'c';
    var parts = std.mem.tokenizeAny(u8, s[6 .. s.len - 1], " \t");
    var v: [3]f32 = undefined;
    for (&v, 0..) |*x, i| {
        var t = parts.next() orelse return null;
        var scale: f32 = 1;
        if (std.mem.endsWith(u8, t, "%")) {
            t = t[0 .. t.len - 1];
            // L 100% is 1; a percent chroma 100% is 0.4, a/b 0.4 (CSS).
            scale = if (i == 0) 0.01 else 0.004;
        } else if (i == 2 and lch and std.mem.endsWith(u8, t, "deg")) t = t[0 .. t.len - 3];
        x.* = (std.fmt.parseFloat(f32, t) catch return null) * scale;
        if (!std.math.isFinite(x.*) or @abs(x.*) > 1e4) return null;
    }
    var alpha: f32 = 1;
    if (parts.next()) |slash| {
        if (!std.mem.eql(u8, slash, "/")) return null;
        var t = parts.next() orelse return null;
        var scale: f32 = 1;
        if (std.mem.endsWith(u8, t, "%")) {
            t = t[0 .. t.len - 1];
            scale = 0.01;
        }
        alpha = (std.fmt.parseFloat(f32, t) catch return null) * scale;
        if (!std.math.isFinite(alpha)) return null;
        if (parts.next() != null) return null;
    }
    const a: u8 = @intFromFloat(@round(std.math.clamp(alpha, 0, 1) * 255));
    return if (lch) Color.fromOklch(.{ .l = v[0], .c = v[1], .h = v[2] }, a) else Color.fromOklab(.{ .l = v[0], .a = v[1], .b = v[2] }, a);
}

test "#1156: a conic background and layers read from a styles file and written back" {
    var s = try Styles.load(testing.allocator,
        \\.{ .styles = .{ .ring = .{ .shadows = .{.{ .blur = 2, .color = "#000000" }}, .layers = .{ .{ .conic = .{ .angle = 90, .stops = .{ .{ .offset = 0, .color = "#ff0000" }, .{ .offset = 1, .color = "#0000ff" } } } } } } } }
    , null);
    defer s.deinit();
    const r = s.get("ring").?;
    try testing.expectEqual(@as(usize, 1), r.layers.len);
    try testing.expectEqual(@as(f32, 90), r.layers[0].conic.angle);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try s.write(&out.writer);
    var again = try Styles.load(testing.allocator, out.written(), null);
    defer again.deinit();
    try testing.expectEqual(@as(f32, 90), again.get("ring").?.layers[0].conic.angle);
}

test "#1152: tokens named in colors, styles composed by name, a default style per kind; a missing token refused" {
    var s = try Styles.load(testing.allocator,
        \\.{ .tokens = .{ .brand = "#3584e4" },
        \\  .styles = .{ .card = .{ .radius = 12, .shadows = .{.{ .blur = 4, .color = "$brand" }} }, .loud = .{ .control_height = 40 } },
        \\  .kinds = .{ .button = .{ .radius = 4 } } }
    , null);
    defer s.deinit();
    const both = s.get("card loud").?;
    try testing.expectEqual(@as(?f32, 12), both.radius);
    try testing.expectEqual(Color.hex(0x3584e4), both.shadows[0].color);
    try testing.expectEqual(@as(?f32, 40), both.control_height);
    try testing.expect(s.get("card nope") == null);
    try testing.expectEqual(@as(?f32, 4), s.forKind("button").?.radius);
    try testing.expect(s.forKind("label") == null);
    // Written and read back: the kinds kept (tokens written as colors).
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try s.write(&out.writer);
    var again = try Styles.load(testing.allocator, out.written(), null);
    defer again.deinit();
    try testing.expectEqual(@as(?f32, 4), again.forKind("button").?.radius);
    try refused(".{ .styles = .{ .card = .{ .colors = .{ .surface = \"$nope\" } } } }", error.InvalidStyle, "no token");
    try refused(".{ .tokens = .{ .brand = \"blue\" } }", error.InvalidStyle, "a token is a color");
}

test "#1150: oklch() and oklab() colors in a styles file" {
    try std.testing.expectEqual(Color.hex(0xffffff), parseColor("oklch(1 0 0)").?);
    const red = parseColor("oklch(62.8% 0.2577 29.23deg)").?;
    try std.testing.expect(red.r >= 253 and red.g <= 3 and red.b <= 3);
    try std.testing.expectEqual(@as(u8, 128), parseColor("oklab(0.5 0 0 / 50%)").?.a);
    for ([_][]const u8{ "oklch(1 0)", "oklch(a b c)", "oklch(1 0 0 0)", "oklch(1 0 0 / )", "oklch(nan 0 0)", "oklab(1 0 0 / 1 2)", "oklch(" }) |bad| {
        try std.testing.expect(parseColor(bad) == null);
    }
}

/// Whether `n` is a style's name: 1 to `max_name` letters, digits and
/// underscores, not starting with a digit.
fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > max_name or std.ascii.isDigit(n[0])) return false;
    for (n) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// Whether `a` and `b` are the same value, slices by their contents.
fn same(comptime T: type, a: T, b: T) bool {
    return switch (@typeInfo(T)) {
        .optional => |o| if (a) |x| (if (b) |y| same(o.child, x, y) else false) else b == null,
        .pointer => |p| a.len == b.len and for (a, b) |x, y| {
            if (!same(p.child, x, y)) break false;
        } else true,
        .array => |arr| for (a, b) |x, y| {
            if (!same(arr.child, x, y)) break false;
        } else true,
        .@"struct" => |st| blk: {
            inline for (st.field_names, st.field_types) |n, F| if (!same(F, @field(a, n), @field(b, n))) break :blk false;
            break :blk true;
        },
        .@"union" => std.meta.activeTag(a) == std.meta.activeTag(b) and switch (a) {
            inline else => |x, tag| same(@TypeOf(x), x, @field(b, @tagName(tag))),
        },
        else => a == b,
    };
}

/// Writes `v` as ZON: colors as strings, enum arrays by key, struct
/// fields at their defaults left out.
/// `v`'s fields that differ from `base`'s into `s`: structs (not
/// `EnumArray`s) by their own fields again, so a theme's file holds only
/// what it changes of its preset.
// ponytail: an optional the preset sets can't be written back as null
// (null is "the preset's" when read); a `none` value if a theme needs it.
fn putFields(ser: *Serializer, s: *Serializer.Struct, v: anytype, base: @TypeOf(v)) Serializer.Error!void {
    const T = @TypeOf(v);
    inline for (@typeInfo(T).@"struct".field_names) |n| {
        const F = @FieldType(T, n);
        const x = @field(v, n);
        const b = @field(base, n);
        if (!same(F, x, b)) {
            try s.fieldPrefix(n);
            if (comptime @typeInfo(F) == .@"struct" and !isEnumArray(F) and F != Color) {
                var inner = try ser.beginStruct(.{});
                try putFields(ser, &inner, x, b);
                try inner.end();
            } else if (comptime isEnumArray(F)) {
                var inner = try ser.beginStruct(.{});
                inline for (comptime std.meta.fieldNames(F.Key)) |k| {
                    const key = @field(F.Key, k);
                    if (!same(F.Value, x.get(key), b.get(key))) {
                        try inner.fieldPrefix(k);
                        // An entry of fields (a syntax token's style)
                        // against the preset's own: `bold = false` over a
                        // bold preset is written.
                        if (comptime @typeInfo(F.Value) == .@"struct" and F.Value != Color) {
                            var entry = try ser.beginStruct(.{});
                            try putFields(ser, &entry, x.get(key), b.get(key));
                            try entry.end();
                        } else try put(ser, x.get(key));
                    }
                }
                try inner.end();
            } else try put(ser, x);
        }
    }
}

fn put(ser: *Serializer, v: anytype) Serializer.Error!void {
    const T = @TypeOf(v);
    if (T == Color) {
        var buf: [9]u8 = undefined;
        return ser.string(hexOf(v, &buf), .{});
    }
    switch (@typeInfo(T)) {
        .optional => if (v) |x| try put(ser, x) else try ser.writer.writeAll("null"),
        .pointer => {
            var t = try ser.beginTuple(.{});
            for (v) |x| {
                try t.fieldPrefix();
                try put(ser, x);
            }
            try t.end();
        },
        .array => {
            var t = try ser.beginTuple(.{});
            for (v) |x| {
                try t.fieldPrefix();
                try put(ser, x);
            }
            try t.end();
        },
        .@"struct" => |st| {
            var s = try ser.beginStruct(.{});
            if (comptime isEnumArray(T)) {
                inline for (comptime std.meta.fieldNames(T.Key)) |n| {
                    try s.fieldPrefix(n);
                    try put(ser, v.get(@field(T.Key, n)));
                }
            } else inline for (st.field_names, st.field_types, st.field_attrs) |n, F, fa| {
                const x = @field(v, n);
                const skip = if (comptime fa.defaultValue(F)) |d| same(F, x, d) else false;
                if (!skip) {
                    try s.fieldPrefix(n);
                    try put(ser, x);
                }
            }
            try s.end();
        },
        .@"union" => switch (v) {
            inline else => |x, tag| {
                var s = try ser.beginStruct(.{});
                try s.fieldPrefix(@tagName(tag));
                try put(ser, x);
                try s.end();
            },
        },
        else => try ser.value(v, .{}),
    }
}

/// A load's reading of the file: its tree, and the error it found.
const Cx = struct {
    a: std.mem.Allocator,
    ast: *const std.zig.Ast,
    zoir: *Zoir,
    diag: std.zon.parse.Diagnostics = .{ .errors = &.{} },

    /// #1152: the file's tokens, `"$name"` in any color (names as a
    /// style's).
    tokens: []const Token = &.{},

    const Token = struct { name: []const u8, color: Color };
    const Top = struct { theme: ?Zoir.Node.Index = null, styles: ?Zoir.Node.Index = null, tokens: ?Zoir.Node.Index = null, kinds: ?Zoir.Node.Index = null };

    fn read(cx: *Cx, s: *Styles) LoadError!void {
        const top = try cx.parse(Top, .root);
        if (top.tokens) |n| try cx.readTokens(n);
        if (top.theme) |n| {
            const tin = try cx.parse(ThemeIn, n);
            var part: Partial(Theme) = undefined;
            inline for (@typeInfo(Partial(Theme)).@"struct".field_names) |name| @field(part, name) = @field(tin, name);
            const base: Theme = switch (tin.base orelse .light) {
                .light => .light,
                .dark => .dark,
            };
            const t = try cx.overlay(Theme, base, part);
            var at: Path = .{};
            try cx.check(Theme, t, n, &at);
            s.theme = t;
        }
        if (top.kinds) |k| {
            const got = try cx.named(k);
            s.kind_names = got.names;
            s.kind_styles = got.styles;
        }
        const n = top.styles orelse return;
        const got = try cx.named(n);
        s.names = got.names;
        s.styles = got.styles;
    }

    /// #1152: `.tokens = .{ .brand = "oklch(...)" }`: colors by name.
    fn readTokens(cx: *Cx, n: Zoir.Node.Index) LoadError!void {
        const lit = switch (n.get(cx.zoir)) {
            .empty_literal => return,
            .struct_literal => |l| l,
            else => return cx.fail(n, error.Malformed, "expected tokens by name: .{{ .brand = \"#3584e4\" }}", .{}),
        };
        if (lit.names.len > max_styles) return cx.fail(n, error.TooMany, "more than {d} tokens", .{max_styles});
        const out = try cx.a.alloc(Token, lit.names.len);
        for (lit.names, out, 0..) |nm, *t, i| {
            const node = lit.vals.at(@intCast(i));
            const text = nm.get(cx.zoir);
            if (!validName(text)) return cx.fail(node, error.InvalidStyle, "a token's name is 1 to {d} letters, digits and underscores, not starting with a digit", .{max_name});
            const v = switch (node.get(cx.zoir)) {
                .string_literal => |x| x,
                else => "",
            };
            t.* = .{ .name = try cx.a.dupe(u8, text), .color = parseColor(v) orelse return cx.fail(node, error.InvalidStyle, "a token is a color: \"#rrggbb\", \"oklch(...)\"", .{}) };
        }
        cx.tokens = out;
    }

    /// Styles by name, as `.styles` and `.kinds` hold them.
    fn named(cx: *Cx, n: Zoir.Node.Index) LoadError!struct { names: []const []const u8, styles: []const Style } {
        const lit = switch (n.get(cx.zoir)) {
            .empty_literal => return .{ .names = &.{}, .styles = &.{} },
            .struct_literal => |l| l,
            else => return cx.fail(n, error.Malformed, "expected styles by name: .{{ .card = .{{ ... }} }}", .{}),
        };
        if (lit.names.len > max_styles) return cx.fail(n, error.TooMany, "more than {d} styles", .{max_styles});
        const names = try cx.a.alloc([]const u8, lit.names.len);
        const styles = try cx.a.alloc(Style, lit.names.len);
        for (lit.names, names, styles, 0..) |nm, *name, *st, i| {
            const node = lit.vals.at(@intCast(i));
            const text = nm.get(cx.zoir);
            if (!validName(text)) return cx.fail(node, error.InvalidStyle, "a style's name is 1 to {d} letters, digits and underscores, not starting with a digit", .{max_name});
            name.* = try cx.a.dupe(u8, text);
            st.* = try cx.real(Style, try cx.parse(In(Style), node));
            var at: Path = .{};
            _ = at.push(text);
            try cx.check(Style, st.*, node, &at);
        }
        return .{ .names = names, .styles = styles };
    }

    /// `base` with what `v` gives laid over it, field by field, nested
    /// structs too; a leaf it gives read as `real` does.
    fn overlay(cx: *Cx, comptime T: type, base: T, v: Partial(T)) LoadError!T {
        if (T == Color) return cx.real(Color, v);
        switch (@typeInfo(T)) {
            .@"struct" => |st| {
                var out = base;
                if (comptime isEnumArray(T)) {
                    inline for (comptime std.meta.fieldNames(T.Key)) |n| if (@field(v, n)) |x| {
                        const k = @field(T.Key, n);
                        out.set(k, try cx.overlay(T.Value, base.get(k), x));
                    };
                    return out;
                }
                inline for (st.field_names) |n| {
                    const F = @FieldType(T, n);
                    if (comptime @typeInfo(F) == .optional) {
                        if (@field(v, n) != null) @field(out, n) = try cx.real(F, @field(v, n));
                    } else if (@field(v, n)) |x| {
                        @field(out, n) = try cx.overlay(F, @field(base, n), x);
                    }
                }
                return out;
            },
            else => return cx.real(T, v),
        }
    }

    /// `node` read as a `T`.
    fn parse(cx: *Cx, comptime T: type, node: Zoir.Node.Index) LoadError!T {
        // Zig 0.17's `fromZoir` reads the root whatever its `node` says:
        // `node` put at the root for the call.
        if (node != .root) {
            const root = cx.zoir.nodes.get(0);
            cx.zoir.nodes.set(0, cx.zoir.nodes.get(@backingInt(node)));
            defer cx.zoir.nodes.set(0, root);
            return std.zon.parse.fromZoir(T, .{ .arena = cx.a, .ast = cx.ast, .zoir = cx.zoir, .diagnostics = &cx.diag });
        }
        return std.zon.parse.fromZoir(T, .{ .arena = cx.a, .ast = cx.ast, .zoir = cx.zoir, .diagnostics = &cx.diag });
    }

    /// Records `err` at `node` with a message: `problem`'s one error.
    fn fail(cx: *Cx, node: Zoir.Node.Index, err: LoadError, comptime fmt: []const u8, args: anytype) LoadError {
        const ast_node = node.getAstNode(cx.zoir);
        const msg = try std.fmt.allocPrint(cx.a, fmt, args);
        const one = try cx.a.alloc(std.zon.parse.Diagnostics.Error, 1);
        one[0] = .{
            .msg = msg,
            .loc = cx.ast.tokenLocation(0, cx.ast.nodeMainToken(ast_node)),
            .token = .none,
            .node_or_offset = @backingInt(ast_node),
            .notes = &.{},
        };
        cx.diag = .{ .errors = one };
        return err;
    }

    /// `v` with its colors read.
    fn real(cx: *Cx, comptime T: type, v: In(T)) LoadError!T {
        if (T == Color) {
            const text = switch (v.get(cx.zoir)) {
                .string_literal => |t| t,
                else => "",
            };
            if (text.len > 1 and text[0] == '$') {
                for (cx.tokens) |t| if (std.mem.eql(u8, t.name, text[1..])) return t.color;
                return cx.fail(v, error.InvalidStyle, "no token of that name: {s}", .{text});
            }
            return parseColor(text) orelse cx.fail(v, error.InvalidStyle, "expected a color: \"#rgb\", \"#rrggbb\", \"#rrggbbaa\", \"oklch(...)\" or a token, \"$name\"", .{});
        }
        if (comptime !hasColor(T)) return v;
        switch (@typeInfo(T)) {
            .optional => |o| return if (v) |x| try cx.real(o.child, x) else null,
            .pointer => |p| {
                const out = try cx.a.alloc(p.child, v.len);
                for (out, v) |*o, x| o.* = try cx.real(p.child, x);
                return out;
            },
            .array => |arr| {
                var out: T = undefined;
                for (&out, v) |*o, x| o.* = try cx.real(arr.child, x);
                return out;
            },
            .@"struct" => |st| {
                var out: T = undefined;
                if (comptime isEnumArray(T)) {
                    inline for (comptime std.meta.fieldNames(T.Key)) |n| out.set(@field(T.Key, n), try cx.real(T.Value, @field(v, n)));
                    return out;
                }
                inline for (st.field_names, st.field_types, st.field_attrs) |n, F, fa| {
                    const x = @field(v, n);
                    @field(out, n) = switch (comptime modeOf(F, fa)) {
                        .same => x,
                        .mapped => try cx.real(F, x),
                        .wrapped => if (x) |y| try cx.real(F, y) else comptime fa.defaultValue(F).?,
                    };
                }
                return out;
            },
            .@"union" => switch (v) {
                inline else => |x, tag| return @unionInit(T, @tagName(tag), try cx.real(@FieldType(T, @tagName(tag)), x)),
            },
            else => comptime unreachable,
        }
    }

    /// Refuses what `v` holds out of bounds, said at `at` (the style's or
    /// theme's node) by its field path.
    fn check(cx: *Cx, comptime T: type, v: T, node: Zoir.Node.Index, at: *Path) LoadError!void {
        switch (@typeInfo(T)) {
            .float => if (!std.math.isFinite(v) or @abs(v) > max_magnitude)
                return cx.fail(node, error.InvalidStyle, "{s}: not a number within ±{d}", .{ at.text(), max_magnitude }),
            .optional => if (v) |x| try cx.check(@typeInfo(T).optional.child, x, node, at),
            .pointer => |p| {
                if (p.child == path.Stop and v.len > Style.max_stops)
                    return cx.fail(node, error.TooLarge, "{s}: more than {d} stops", .{ at.text(), Style.max_stops });
                if (p.child == Style.Shadow and v.len > Style.max_shadows)
                    return cx.fail(node, error.TooLarge, "{s}: more than {d} shadows", .{ at.text(), Style.max_shadows });
                if (p.child == Theme.Exempt and v.len > Theme.max_findings)
                    return cx.fail(node, error.TooLarge, "{s}: more than {d} pairs", .{ at.text(), Theme.max_findings });
                for (v) |x| try cx.check(p.child, x, node, at);
            },
            .array => |arr| for (v) |x| try cx.check(arr.child, x, node, at),
            .@"struct" => |st| {
                inline for (st.field_names, st.field_types) |n, F| {
                    const mark = at.push(n);
                    defer at.len = mark;
                    try cx.check(F, @field(v, n), node, at);
                }
                if (T == Style.Transform) for (v.scale) |x| if (@abs(x) > max_scale)
                    return cx.fail(node, error.InvalidStyle, "{s}.scale: past ±{d}", .{ at.text(), max_scale });
                if (T == Style.Backdrop and !(v.blur >= 0 and v.blur <= max_backdrop_blur))
                    return cx.fail(node, error.InvalidStyle, "{s}.blur: not within 0 and {d}", .{ at.text(), max_backdrop_blur });
                if (T == Style.Variant) if (v.opacity) |o| if (!(o >= 0 and o <= 1))
                    return cx.fail(node, error.InvalidStyle, "{s}.opacity: not within 0 and 1", .{at.text()});
                if (T == Style.States) if (v.focused) |fv| if (fv.outline) |o| if (!(o.width >= 1))
                    return cx.fail(node, error.InvalidStyle, "{s}.focused.outline.width: under 1, the focus wouldn't show", .{at.text()});
            },
            .@"union" => switch (v) {
                inline else => |x, tag| {
                    const mark = at.push(@tagName(tag));
                    defer at.len = mark;
                    try cx.check(@TypeOf(x), x, node, at);
                },
            },
            else => {},
        }
    }
};

/// A field path for messages: `card.states.hover.border.width`.
const Path = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    /// Adds `.name` (`name` first), cut at the buffer's end; returns the
    /// length to go back to.
    fn push(p: *Path, name: []const u8) usize {
        const mark = p.len;
        if (p.len > 0 and p.len < p.buf.len) {
            p.buf[p.len] = '.';
            p.len += 1;
        }
        const n = @min(name.len, p.buf.len - p.len);
        @memcpy(p.buf[p.len..][0..n], name[0..n]);
        p.len += n;
        return mark;
    }

    fn text(p: *const Path) []const u8 {
        return if (p.len == 0) "theme" else p.buf[0..p.len];
    }
};

const testing = std.testing;

/// A style setting every kind of field a file spells.
const every: Style = .{
    .colors = .{ .text = .hex(0x101010), .accent = .hexa(0x0b3d91f0) },
    .radius = 8,
    .padding = 12.5,
    .text_size = 15,
    .control_height = 34,
    .line_height = 1.5,
    .background = .{ .linear = .{ .angle = 90, .stops = &.{ .{ .offset = 0, .color = .hex(0xffffff) }, .{ .offset = 1, .color = .hexa(0xeeeeee80) } } } },
    .border = .{ .width = 2, .sides = .{ 1, 2, 3, 4 }, .paint = .{ .radial = .{ .center = .{ .x = 0.25, .y = 0.75 }, .radius = 0.5, .stops = &.{.{ .offset = 0.5, .color = .hex(0x123456) }} } } },
    .shadows = &.{ .{ .y = 2, .blur = 8, .color = .hexa(0x00000040) }, .{ .x = -1, .spread = 1, .color = .hex(0xff0000), .inset = true } },
    .outline = .{ .width = 0, .offset = -2 },
    .states = .{
        .hover = .{ .background = .{ .solid = .hex(0xdddddd) }, .transform = .{ .scale = .{ 1.04, 1.04 } } },
        .pressed = .{ .shadows = &.{}, .opacity = 0.8 },
        .focused = .{ .outline = .{ .width = 3, .color = .hex(0x0000ff) } },
        .disabled = .{ .colors = .{ .text = .hex(0x777777) } },
        .checked = .{ .border = .{ .paint = .{ .solid = .hex(0x00ff00) } } },
    },
    .transform = .{ .rotate = 3, .skew = .{ 1, 0 }, .translate = .{ 0, -2 }, .origin = .{ 0, 1 } },
    .transition = .{ .curve = .spring(300), .shadows = false },
    .backdrop = .{ .blur = 12, .saturate = 1.8, .brightness = 0.9 },
};

/// A set made in code, for `write`.
fn madeOf(theme: ?Theme, names: []const []const u8, styles: []const Style) Styles {
    return .{ .arena = .init(testing.allocator), .theme = theme, .names = names, .styles = styles };
}

fn written(s: *const Styles) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    errdefer out.deinit();
    try s.write(&out.writer);
    return out.toOwnedSlice();
}

test "#957: a style of every field kind and a whole theme read back from what write wrote, the same bytes again" {
    var made = madeOf(Theme.light, &.{ "every", "plain" }, &.{ every, .{} });
    defer made.deinit();
    const text = try written(&made);
    defer testing.allocator.free(text);
    var s = try Styles.load(testing.allocator, text, null);
    defer s.deinit();
    try testing.expect(same(Theme, Theme.light, s.theme.?));
    try testing.expect(same(Style, every, s.get("every").?));
    try testing.expect(same(Style, .{}, s.get("plain").?));
    try testing.expect(s.get("missing") == null);
    const again = try written(&s);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(text, again);
    // Dark's theme, other values.
    var dark = madeOf(Theme.dark, &.{}, &.{});
    defer dark.deinit();
    const dtext = try written(&dark);
    defer testing.allocator.free(dtext);
    var d = try Styles.load(testing.allocator, dtext, null);
    defer d.deinit();
    try testing.expect(same(Theme, Theme.dark, d.theme.?));
}

test "#957: a hand-written file: short colors, defaults left out, written back compact" {
    const file =
        \\.{
        \\    .styles = .{
        \\        .card = .{ .radius = 8, .background = .{ .solid = "#AbC" }, .shadows = .{ .{ .y = 2, .color = "#00000040" } } },
        \\        .quiet = .{},
        \\    },
        \\}
    ;
    var s = try Styles.load(testing.allocator, file, null);
    defer s.deinit();
    const card = s.get("card").?;
    try testing.expectEqual(Color.hex(0xaabbcc), card.background.?.solid);
    try testing.expectEqual(Color.hexa(0x00000040), card.shadows[0].color);
    try testing.expectEqual(@as(f32, 0), card.shadows[0].blur);
    const text = try written(&s);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(".{.styles=.{.card=.{.radius=8,.background=.{.solid=\"#aabbcc\"},.shadows=.{.{.y=2,.color=\"#00000040\"}}},.quiet=.{}}}\n", text);
    var back = try Styles.load(testing.allocator, text, null);
    defer back.deinit();
    const again = try written(&back);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(text, again);
    // An empty file, and a theme alone.
    var empty = try Styles.load(testing.allocator, ".{}", null);
    defer empty.deinit();
    try testing.expectEqual(0, empty.names.len);
    try testing.expectError(error.InvalidStyle, loadTheme(testing.allocator, ".{}", null));
}

/// `s` `n` times.
fn rep(comptime s: []const u8, comptime n: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..n) |_| out = out ++ s;
    return out;
}

/// What `load` refuses `bytes` with, and the problem's text.
fn refused(bytes: []const u8, expected: LoadError, says: ?[]const u8) !void {
    var problem: Problem = .{};
    defer problem.deinit();
    try testing.expectError(expected, Styles.load(testing.allocator, bytes, &problem));
    if (says) |words| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try out.writer.print("{f}", .{problem.fmt("look.zon")});
        if (std.mem.indexOf(u8, out.written(), words) == null) {
            std.debug.print("expected \"{s}\" in: {s}\n", .{ words, out.written() });
            return error.TestUnexpectedResult;
        }
    }
}

test "#957: hostile values are refused, each said where it is" {
    try refused(".{ .styles = .{ .a = .{ .radius = nan } } }", error.InvalidStyle, "look.zon:1:23: error: a.radius: not a number");
    try refused(".{ .styles = .{ .a = .{ .radius = inf } } }", error.InvalidStyle, "a.radius");
    try refused(".{ .styles = .{ .a = .{ .radius = -inf } } }", error.InvalidStyle, "a.radius");
    try refused(".{ .styles = .{ .a = .{ .radius = 1e7 } } }", error.InvalidStyle, "a.radius");
    try refused(".{ .styles = .{ .a = .{ .states = .{ .hover = .{ .border = .{ .width = nan, .paint = .{ .solid = \"#fff\" } } } } } } }", error.InvalidStyle, "a.states.hover.border.width");
    // Colors, on line 3.
    for ([_][]const u8{ "\"#12345\"", "\"#gggggg\"", "\"#+f+f+f\"", "\"# f f f\"", "\"red\"", "\"\"", "\"#1234\"", "5", "\"#ffffff0\"" }) |c| {
        var buf: [256]u8 = undefined;
        const file = try std.fmt.bufPrint(&buf, ".{{ .styles = .{{\n    .a = .{{}},\n    .b = .{{ .background = .{{ .solid = {s} }} }},\n}} }}", .{c});
        try refused(file, error.InvalidStyle, "look.zon:3:");
    }
    // Bounds.
    try refused(".{ .styles = .{ .a = .{ .transform = .{ .scale = .{ 17, 1 } } } } }", error.InvalidStyle, "a.transform.scale");
    try refused(".{ .styles = .{ .a = .{ .backdrop = .{ .blur = 33 } } } }", error.InvalidStyle, "a.backdrop.blur");
    try refused(".{ .styles = .{ .a = .{ .backdrop = .{ .blur = -1 } } } }", error.InvalidStyle, "a.backdrop.blur");
    try refused(".{ .styles = .{ .a = .{ .states = .{ .pressed = .{ .opacity = 2 } } } } }", error.InvalidStyle, "opacity");
    try refused(".{ .styles = .{ .a = .{ .states = .{ .focused = .{ .outline = .{ .width = 0 } } } } } }", error.InvalidStyle, "a.states.focused.outline.width");
    try refused(".{ .styles = .{ .a = .{ .states = .{ .focused = .{ .outline = .{ .width = 0.5 } } } } } }", error.InvalidStyle, null);
    var ok = try Styles.load(testing.allocator, ".{ .styles = .{ .a = .{ .outline = .{ .width = 0 }, .states = .{ .focused = .{ .outline = .{ .width = 1 } } } } } }", null);
    ok.deinit();
    try refused(".{ .styles = .{ .@\"two words\" = .{} } }", error.InvalidStyle, "name");
    try refused(".{ .styles = .{ .@\"9lives\" = .{} } }", error.InvalidStyle, "name");
    try refused(".{ .styles = 5 }", error.Malformed, "look.zon:1:14:");
    // What ZON reads wrong: an unknown field, a wrong type, with their place.
    try refused(".{ .styles = .{ .a = .{\n .radiuss = 1 } } }", error.ParseZon, "look.zon:2:3:");
    try refused(".{ .styles = .{ .a = .{ .radius = \"big\" } } }", error.ParseZon, "look.zon:1:");
    try refused(".{ .styles = .{ .a = .{}, .a = .{} } }", error.ParseZon, null);
    try refused(".{ .colour = 1 }", error.ParseZon, null);
    // Not ZON at all.
    try refused(".{ .styles = .{ .a = .{ .radius = 1 + 1 } } }", error.Malformed, null);
    try refused("const x = 1;", error.Malformed, null);
}

test "#957: too large, too deep, too many styles, stops or shadows are refused" {
    const big = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try refused(big, error.TooLarge, null);
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..max_depth + 1) |_| try deep.appendSlice(testing.allocator, ".{");
    for (0..max_depth + 1) |_| try deep.appendSlice(testing.allocator, "}");
    try refused(deep.items, error.TooDeep, null);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    try many.appendSlice(testing.allocator, ".{ .styles = .{");
    for (0..max_styles + 1) |i| try many.print(testing.allocator, " .s{d} = .{{}},", .{i});
    try many.appendSlice(testing.allocator, " } }");
    try refused(many.items, error.TooMany, "more than 256 styles");
    // 256 is fine.
    many.clearRetainingCapacity();
    try many.appendSlice(testing.allocator, ".{ .styles = .{");
    for (0..max_styles) |i| try many.print(testing.allocator, " .s{d} = .{{}},", .{i});
    try many.appendSlice(testing.allocator, " } }");
    var full = try Styles.load(testing.allocator, many.items, null);
    full.deinit();
    const stop = ".{ .offset = 0, .color = \"#fff\" },";
    try refused(".{ .styles = .{ .a = .{ .background = .{ .linear = .{ .stops = .{" ++ comptime rep(stop, 9) ++ "} } } } } }", error.TooLarge, "a.background.linear.stops: more than 8 stops");
    const shadow = ".{ .color = \"#000\" },";
    try refused(".{ .styles = .{ .a = .{ .shadows = .{" ++ comptime rep(shadow, 5) ++ "} } } }", error.TooLarge, "a.shadows: more than 4");
    try refused(".{ .styles = .{ .a = .{ .states = .{ .hover = .{ .shadows = .{" ++ comptime rep(shadow, 5) ++ "} } } } } }", error.TooLarge, "a.states.hover.shadows");
    var four = try Styles.load(testing.allocator, ".{ .styles = .{ .a = .{ .shadows = .{" ++ comptime rep(shadow, 4) ++ "} } } }", null);
    four.deinit();
}

test "#957: every prefix and byte flip of a file is read or refused, never more" {
    var made = madeOf(Theme.dark, &.{ "every", "card" }, &.{ every, .{ .radius = 4 } });
    defer made.deinit();
    const text = try written(&made);
    defer testing.allocator.free(text);
    // Every prefix (every byte of the theme's long middle is alike: a
    // step through it).
    var i: usize = 0;
    while (i < text.len) : (i += if (i < 64 or i + 1200 > text.len) 1 else 7) {
        if (Styles.load(testing.allocator, text[0..i], null)) |s| {
            var x = s;
            x.deinit();
        } else |_| {}
    }
    const copy = try testing.allocator.dupe(u8, text);
    defer testing.allocator.free(copy);
    var j: usize = 0;
    while (j < copy.len) : (j += 3) {
        for ([_]u8{ 0x01, 0x20, 0x80, 0xff }) |flip| {
            copy[j] ^= flip;
            var problem: Problem = .{};
            if (Styles.load(testing.allocator, copy, &problem)) |s| {
                var x = s;
                x.deinit();
            } else |_| {}
            problem.deinit();
            copy[j] ^= flip;
        }
    }
}

test "#957: out of memory anywhere in a load leaks nothing" {
    var made = madeOf(Theme.light, &.{"every"}, &.{every});
    defer made.deinit();
    const text = try written(&made);
    defer testing.allocator.free(text);
    const S = struct {
        fn run(gpa: std.mem.Allocator, bytes: []const u8) !void {
            var s = try Styles.load(gpa, bytes, null);
            s.deinit();
            var problem: Problem = .{};
            defer problem.deinit();
            if (Styles.load(gpa, ".{ .styles = .{ .a = .{ .radius = nan } } }", &problem)) |x| {
                var y = x;
                y.deinit();
                return error.TestUnexpectedResult;
            } else |e| if (e != error.InvalidStyle) return e;
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.run, .{text});
}

test "#957: a style whose tokens fall under a pair's minimum is named in the audit; the theme's own failures once, as the theme's" {
    var s = try Styles.load(testing.allocator,
        \\.{ .styles = .{
        \\    .fine = .{ .radius = 4 },
        \\    .dim = .{ .colors = .{ .text = "#2a2a3a" } },
        \\} }
    , null);
    defer s.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const n = try s.audit(&out.writer);
    try testing.expect(n >= 1);
    try testing.expect(std.mem.indexOf(u8, out.written(), "style dim (over dark): text on background") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "fine") == null);
    // Over a theme of its own: findings of the theme said as the theme's.
    var bad = Theme.dark;
    bad.colors.text_muted = .hex(0x45475a);
    var made = madeOf(bad, &.{"dim"}, &.{.{ .colors = .{ .text = .hex(0x2a2a3a) } }});
    defer made.deinit();
    const text = try written(&made);
    defer testing.allocator.free(text);
    var t = try Styles.load(testing.allocator, text, null);
    defer t.deinit();
    out.clearRetainingCapacity();
    _ = try t.audit(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "theme: text_muted on") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "style dim: text on background") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "style dim: text_muted") == null);
}

test "review of #997: a style's paints and states are audited too, a style with no tokens as well" {
    var s = try Styles.load(testing.allocator,
        \\.{ .styles = .{
        \\    .pale = .{ .background = .{ .solid = "#cdd6f4" } },
        \\    .lit = .{ .states = .{ .hover = .{ .background = .{ .solid = "#cdd6f4" } } } },
        \\} }
    , null);
    defer s.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    _ = try s.audit(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "style pale (over dark): text on a style's own background") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "style lit (over dark): text on a style's hover background") != null);
}

test "#957: bounds at their edges: a 64-byte name taken, 65 refused; a scale or opacity past either end refused" {
    const long: [max_name]u8 = @splat('a');
    var ok = try Styles.load(testing.allocator, ".{ .styles = .{ ." ++ long ++ " = .{} } }", null);
    ok.deinit();
    try refused(".{ .styles = .{ ." ++ long ++ "a = .{} } }", error.InvalidStyle, null);
    try refused(".{ .styles = .{ .s = .{ .transform = .{ .scale = .{ -17, 1 } } } } }", error.InvalidStyle, "scale");
    try refused(".{ .styles = .{ .s = .{ .states = .{ .hover = .{ .opacity = -0.5 } } } } }", error.InvalidStyle, "opacity");
}

test "#1158: a theme names what it changes of a preset: the rest is the preset's, light by default, nested fields too" {
    var s = try Styles.load(testing.allocator, ".{ .theme = .{ .colors = .{ .accent = \"#e01b24\" } } }", null);
    defer s.deinit();
    var want = Theme.light;
    want.colors.accent = .hex(0xe01b24);
    try testing.expect(same(Theme, want, s.theme.?));
    // Its spacing and code colors the preset's, not zero or missing.
    try testing.expectEqual(Theme.light.spacing, s.theme.?.spacing);

    var d = try Styles.load(testing.allocator, ".{ .theme = .{ .base = .dark, .spacing = .{ .md = 12 }, .syntax = .{ .keyword = .{ .bold = true } } } }", null);
    defer d.deinit();
    var dw = Theme.dark;
    dw.spacing.md = 12;
    dw.syntax.getPtr(.keyword).bold = true;
    try testing.expect(same(Theme, dw, d.theme.?));

    // Written back: the base named, only what differs from it.
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try d.write(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), ".base=.dark") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), ".background") == null);
    var again = try Styles.load(testing.allocator, out.written(), null);
    defer again.deinit();
    try testing.expect(same(Theme, dw, again.theme.?));

    // A preset's bold heading turned off survives writing and reading.
    var h = try Styles.load(testing.allocator, ".{ .theme = .{ .base = .dark, .syntax = .{ .heading = .{ .bold = false } } } }", null);
    defer h.deinit();
    try testing.expect(!h.theme.?.syntax.get(.heading).bold);
    var hout: std.Io.Writer.Allocating = .init(testing.allocator);
    defer hout.deinit();
    try h.write(&hout.writer);
    var hagain = try Styles.load(testing.allocator, hout.written(), null);
    defer hagain.deinit();
    try testing.expect(!hagain.theme.?.syntax.get(.heading).bold);

    // A base that isn't one is refused.
    try testing.expectError(error.ParseZon, Styles.load(testing.allocator, ".{ .theme = .{ .base = .sepia } }", null));
}
