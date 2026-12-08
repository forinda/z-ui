// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Icon sets into Zig: reads an Iconify JSON set
//! (https://iconify.design/docs/types/iconify-json.html) or a folder of
//! SVG files and writes a Zig file with one `pub const name: Icon` per
//! icon (`zui.icons.Icon`), which `zui.widgets.icon` draws.
//!
//!   zig build icons    # src/ui/icons/lucide.zig from tools/icons/lucide.json
//!
//! and, for an app's own icons, `iconSet` in zui's build.zig (a build
//! step running this tool on any set the app vendors).
//!
//! Each icon's body is wrapped in an `<svg viewBox>` (with the
//! rotation and flips Iconify gives it, `icons.iconify`) and loaded as
//! a run-time icon would be (`icons.fromSvg`: `media.svg` twice,
//! `currentColor` black then white, a shape whose paint changes
//! tinted); its shapes are written out as Zig, path data on the grid
//! (`icons.zig`'s header). Aliases become declarations
//! naming their icon; one with its own size, rotation or flips is
//! written as an icon of its own.
//!
//! Icons using what `media.svg` leaves out (masks, filters, text,
//! images, patterns, markers) or what an icon can't hold (gradients,
//! group opacity, clip paths) are skipped and reported, never half
//! drawn; so are aliases of them. Names are Iconify's with `-` as `_`;
//! two names that come out the same are an error (`NameClash`).
//!
//! The set's license (`info.license`) goes into the file's header and
//! the report; the tool prints it, so an app doesn't miss it.
// ponytail: gradients, group opacity and clip paths are skipped, not
// carried over; an `Icon` holding groups and gradient paints lifts it.

const std = @import("std");
const zui = @import("zui");
const icons = zui.icons;
const iconify = icons.iconify;
const path = zui.path;
const Allocator = std.mem.Allocator;

/// Why a set couldn't be generated.
pub const Error = error{
    /// Not an Iconify JSON set.
    MalformedSet,
    /// Two icons whose names come out as the same Zig name (or as
    /// `Icon`, the type the file declares).
    NameClash,
} || Allocator.Error || std.Io.Writer.Error;

/// What the generated file says about itself.
pub const Options = struct {
    /// The expression the file takes `Icon` from.
    icon_import: []const u8 = "@import(\"zui\").icons.Icon",
    /// Where the set came from, for the header (a file, a commit).
    source: []const u8 = "",
};

/// An icon left out, and why.
pub const Skipped = struct { name: []const u8, why: []const u8 };

/// What a run wrote. Caller frees with `deinit`.
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    /// Icons written (aliases written as icons of their own included).
    icons: usize = 0,
    /// Aliases written as declarations naming their icon.
    aliases: usize = 0,
    /// Icons and aliases left out, in the set's order.
    skipped: []const Skipped = &.{},
    /// The set's license ("title (spdx, url)"); empty when it says none.
    license: []const u8 = "",

    /// Frees the report.
    pub fn deinit(r: *Report) void {
        r.arena.deinit();
    }
};

/// An SVG file of a folder: its name (without `.svg`) and contents.
pub const SvgFile = struct { name: []const u8, bytes: []const u8 };

/// Writes the Zig file for the Iconify JSON set `json` to `out`.
pub fn fromIconify(gpa: Allocator, json: []const u8, out: *std.Io.Writer, opts: Options) Error!Report {
    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.deinit();
    const a = report.arena.allocator();
    const set = iconify.parse(a, json) catch |e| return switch (e) {
        error.Malformed => error.MalformedSet,
        error.OutOfMemory => error.OutOfMemory,
    };
    var w: Writer = .{ .a = a, .out = out, .report = &report };
    const info: iconify.Info = set.info orelse .{};
    if (info.license) |l| report.license = try std.fmt.allocPrint(a, "{s} ({s}, {s})", .{ l.title orelse "?", l.spdx orelse "?", l.url orelse "?" });
    const author = if (info.author) |au| au.name orelse "?" else "?";
    const about = try std.fmt.allocPrint(a, "{s} by {s}, {s}", .{ info.name orelse set.prefix, author, if (report.license.len > 0) report.license else "no license given" });
    try w.header(about, opts);

    for (set.icons.map.keys()) |name| {
        const p = iconify.props(set, name).?; // an icon of the set
        try w.icon(name, try iconify.document(a, p));
    }
    for (set.aliasMap().keys()) |name| {
        const p = iconify.props(set, name) orelse {
            try w.skip(name, "its parent isn't in the set");
            continue;
        };
        if (w.skipped.contains(p.icon)) {
            try w.skip(name, "its icon was skipped");
            continue;
        }
        if (iconify.props(set, p.icon).?.same(p)) {
            try w.claim(name);
            try out.print("pub const {f} = {f};\n", .{ std.zig.fmtId(try w.ident(name)), std.zig.fmtId(try w.ident(p.icon)) });
            report.aliases += 1;
        } else try w.icon(name, try iconify.document(a, p));
    }
    report.skipped = w.skips.items;
    return report;
}

/// Writes the Zig file for the SVG files `files` (one icon each) to
/// `out`.
pub fn fromSvgs(gpa: Allocator, files: []const SvgFile, out: *std.Io.Writer, opts: Options) Error!Report {
    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.deinit();
    var w: Writer = .{ .a = report.arena.allocator(), .out = out, .report = &report };
    try w.header("SVG files", opts);
    for (files) |file| try w.icon(file.name, file.bytes);
    report.skipped = w.skips.items;
    return report;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const usage = "usage: gen_icons [--svg-dir] [--quiet] [--import <expr>] [--source <text>] <set.json | svg dir> <out.zig>\n";
    var opts: Options = .{};
    var svg_dir = false;
    var quiet = false;
    var files: [2][]const u8 = undefined;
    var n: usize = 0;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--svg-dir")) {
            svg_dir = true;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            quiet = true;
        } else if ((std.mem.eql(u8, arg, "--import") or std.mem.eql(u8, arg, "--source")) and i + 1 < args.len) {
            i += 1;
            if (arg[2] == 'i') opts.icon_import = args[i] else opts.source = args[i];
        } else if (n < 2) {
            files[n] = arg;
            n += 1;
        } else return fail(usage);
    }
    if (n != 2) return fail(usage);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(64 << 20);
    var out: std.Io.Writer.Allocating = .init(a);
    var report = if (svg_dir) blk: {
        var dir = try cwd.openDir(io, files[0], .{ .iterate = true });
        defer dir.close(io);
        var list: std.ArrayList(SvgFile) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".svg")) continue;
            try list.append(a, .{ .name = try a.dupe(u8, e.name[0 .. e.name.len - 4]), .bytes = try dir.readFileAlloc(io, e.name, a, limit) });
        }
        // Directory order isn't stable: by name, for the same file every time.
        std.mem.sort(SvgFile, list.items, {}, struct {
            fn lt(_: void, x: SvgFile, y: SvgFile) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
        break :blk try fromSvgs(gpa, list.items, &out.writer, opts);
    } else try fromIconify(gpa, try cwd.readFileAlloc(io, files[0], a, limit), &out.writer, opts);
    defer report.deinit();
    try cwd.writeFile(io, .{ .sub_path = files[1], .data = out.written() });
    if (quiet and report.skipped.len == 0) return;
    std.debug.print("{s}: {d} icons, {d} aliases, {d} skipped; license: {s}\n", .{ files[0], report.icons, report.aliases, report.skipped.len, if (report.license.len > 0) report.license else "none given (SVG files: see their source)" });
    for (report.skipped) |sk| std.debug.print("  skipped {s}: {s}\n", .{ sk.name, sk.why });
}

fn fail(msg: []const u8) error{Usage} {
    std.debug.print("{s}", .{msg});
    return error.Usage;
}

const Writer = struct {
    a: Allocator,
    out: *std.Io.Writer,
    report: *Report,
    skips: std.ArrayList(Skipped) = .empty,
    /// Names skipped, for their aliases.
    skipped: std.StringHashMapUnmanaged(void) = .empty,
    /// Zig names written.
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn header(w: *Writer, about: []const u8, opts: Options) Error!void {
        try w.out.print(
            \\//! GENERATED by tools/gen_icons.zig{s}{s}; do not edit.
            \\//! {s}.
            \\
            \\const Icon = {s};
            \\
            \\
        , .{ if (opts.source.len > 0) " from " else "", try oneLine(w.a, opts.source), try oneLine(w.a, about), opts.icon_import });
    }

    /// `n` as a Zig name: `-` as `_`.
    fn ident(w: *Writer, n: []const u8) Allocator.Error![]const u8 {
        const id = try w.a.dupe(u8, n);
        std.mem.replaceScalar(u8, id, '-', '_');
        return id;
    }

    /// Claims `n`'s Zig name: an error if it's taken.
    fn claim(w: *Writer, n: []const u8) Error!void {
        const id = try w.ident(n);
        if (std.mem.eql(u8, id, "Icon")) return error.NameClash;
        const gop = try w.names.getOrPut(w.a, id);
        if (gop.found_existing) return error.NameClash;
    }

    fn skip(w: *Writer, n: []const u8, why: []const u8) Error!void {
        try w.skips.append(w.a, .{ .name = n, .why = why });
        try w.skipped.put(w.a, n, {});
    }

    /// Writes the SVG document `doc` as icon `n`, or skips it.
    fn icon(w: *Writer, n: []const u8, doc: []const u8) Error!void {
        var why: []const u8 = "";
        var l = icons.fromSvg(w.a, doc, .{ .why = &why }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => w.skip(n, "too large"),
            else => w.skip(n, why),
        };
        defer l.deinit();
        try w.claim(n);
        const ic = l.icon;
        const out = w.out;
        try out.print("pub const {f}: Icon = .{{ ", .{std.zig.fmtId(try w.ident(n))});
        if (ic.x != 0) try out.print(".x = {d}, ", .{ic.x});
        if (ic.y != 0) try out.print(".y = {d}, ", .{ic.y});
        try out.print(".width = {d}, .height = {d}, .shapes = &.{{\n", .{ ic.width, ic.height });
        for (ic.shapes) |sh| try shape(out, sh);
        try out.writeAll("} };\n");
        w.report.icons += 1;
    }
};

/// Writes one shape as a Zig literal, defaults left out.
fn shape(out: *std.Io.Writer, s: icons.Shape) std.Io.Writer.Error!void {
    try out.print("    .{{ .d = \"{s}\"", .{s.d});
    if (s.color) |c| try out.print(", .color = .hexa(0x{x:0>2}{x:0>2}{x:0>2}{x:0>2})", .{ c.r, c.g, c.b, c.a });
    if (s.tint_alpha != 255) try out.print(", .tint_alpha = {d}", .{s.tint_alpha});
    if (s.rule != .non_zero) try out.writeAll(", .rule = .even_odd");
    if (s.stroke) |st| {
        try out.writeAll(", .stroke = .{");
        var first = true;
        if (st.width != 1) try field(out, &first, ".width = ", st.width);
        if (st.join != .miter) {
            try sep(out, &first);
            try out.print(".join = .{t}", .{st.join});
        }
        if (st.cap != .butt) {
            try sep(out, &first);
            try out.print(".cap = .{t}", .{st.cap});
        }
        if (st.miter_limit != 4) try field(out, &first, ".miter_limit = ", st.miter_limit);
        if (st.dashes.len > 0) {
            try sep(out, &first);
            try out.writeAll(".dashes = &.{");
            for (st.dashes, 0..) |v, i| {
                try out.writeAll(if (i == 0) " " else ", ");
                try exact(out, v);
            }
            try out.writeAll(" }");
        }
        if (st.dash_offset != 0) try field(out, &first, ".dash_offset = ", st.dash_offset);
        try out.writeAll(if (first) "}" else " }");
    }
    const t = s.transform;
    if (!std.meta.eql(t, path.Transform.identity)) {
        try out.writeAll(", .transform = .{");
        var first = true;
        // Exactly, not to a thousandth as coordinates: a scale of .0001
        // is no hair.
        inline for (.{ "a", "b", "c", "d", "e", "f" }) |name| {
            try sep(out, &first);
            try out.writeAll("." ++ name ++ " = ");
            try exact(out, @field(t, name));
        }
        try out.writeAll(" }");
    }
    try out.writeAll(" },\n");
}

/// `s` as text in one `//!` line: line breaks and other control
/// characters (U+0085, U+2028 and U+2029 too, which Zig refuses in
/// source) as spaces, bytes that aren't UTF-8 as `?`.
fn oneLine(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len); // never longer
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp = if (i + n <= s.len) std.unicode.utf8Decode(s[i .. i + n]) catch null else null;
        const c = cp orelse {
            out.appendAssumeCapacity('?');
            i += 1;
            continue;
        };
        if (c < 0x20 or (c >= 0x7f and c <= 0x9f) or c == 0x2028 or c == 0x2029) out.appendAssumeCapacity(' ') else out.appendSliceAssumeCapacity(s[i .. i + n]);
        i += n;
    }
    return out.items;
}

fn sep(out: *std.Io.Writer, first: *bool) std.Io.Writer.Error!void {
    try out.writeAll(if (first.*) " " else ", ");
    first.* = false;
}

fn field(out: *std.Io.Writer, first: *bool, name: []const u8, v: f32) std.Io.Writer.Error!void {
    try sep(out, first);
    try out.writeAll(name);
    try exact(out, v);
}

/// `v` exactly (it reads back as the same f32), "-0" as 0. Stroke fields
/// and transforms, unlike path coordinates, aren't rounded to a
/// thousandth: a transform can scale a hair up to a line.
fn exact(out: *std.Io.Writer, v: f32) std.Io.Writer.Error!void {
    try out.print("{d}", .{if (v == 0) 0 else v});
}

const testing = std.testing;

const small_set =
    \\{
    \\  "prefix": "t",
    \\  "info": { "name": "Test", "author": { "name": "Someone" }, "license": { "title": "MIT", "spdx": "MIT", "url": "https://example.com/l" } },
    \\  "width": 24, "height": 24,
    \\  "icons": {
    \\    "line": { "body": "<path fill=\"none\" stroke=\"currentColor\" stroke-linecap=\"round\" stroke-linejoin=\"round\" stroke-width=\"2\" d=\"M2 3h3v4\"/>" },
    \\    "dot": { "body": "<g fill=\"#f00\"><circle cx=\"8\" cy=\"8\" r=\"4\" fill-opacity=\".5\"/></g><rect width=\"2\" height=\"2\" fill=\"currentColor\" fill-rule=\"evenodd\" fill-opacity=\"0.5\"/>", "width": 16, "height": 16 },
    \\    "masked": { "body": "<mask id=\"m\"><rect width=\"9\" height=\"9\" fill=\"#fff\"/></mask><path d=\"M0 0h9v9z\" mask=\"url(#m)\"/>" },
    \\    "words": { "body": "<text x=\"1\" y=\"9\">Hi</text>" },
    \\    "for": { "body": "<path d=\"M0 0L1 1\" stroke=\"#000\"/>" }
    \\  },
    \\  "aliases": {
    \\    "line-2": { "parent": "line" },
    \\    "line-again": { "parent": "line-2" },
    \\    "line-turned": { "parent": "line", "rotate": 1 },
    \\    "masked-2": { "parent": "masked" },
    \\    "nowhere": { "parent": "missing" }
    \\  }
    \\}
;

fn generateSmall(gpa: Allocator) !struct { []u8, Report } {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    // An allocating writer out of memory says WriteFailed.
    var report = fromIconify(gpa, small_set, &out.writer, .{ .icon_import = "@import(\"icons.zig\").Icon", .source = "a test" }) catch |e|
        return if (e == error.WriteFailed) error.OutOfMemory else e;
    errdefer report.deinit();
    return .{ try out.toOwnedSlice(), report };
}

test "an Iconify set becomes one declaration per icon: strokes tinted, own colors kept, the grid per icon" {
    const text, var report = try generateSmall(testing.allocator);
    defer testing.allocator.free(text);
    defer report.deinit();
    try testing.expect(std.mem.indexOf(u8, text, "const Icon = @import(\"icons.zig\").Icon;") != null);
    try testing.expect(std.mem.indexOf(u8, text,
        \\pub const line: Icon = .{ .width = 24, .height = 24, .shapes = &.{
        \\    .{ .d = "M2 3L5 3L5 7", .stroke = .{ .width = 2, .join = .round, .cap = .round } },
        \\} };
    ) != null);
    // Own color, its fill-opacity in the alpha; currentColor as the tint at half.
    try testing.expect(std.mem.indexOf(u8, text,
        \\pub const dot: Icon = .{ .width = 16, .height = 16, .shapes = &.{
        \\    .{ .d = "M12 8C12 10.209 10.209 12 8 12C5.791 12 4 10.209 4 8C4 5.791 5.791 4 8 4C10.209 4 12 5.791 12 8Z", .color = .hexa(0xff000080) },
        \\    .{ .d = "M0 0L2 0L2 2L0 2Z", .tint_alpha = 128, .rule = .even_odd },
        \\} };
    ) != null);
    // A keyword as a name is quoted.
    try testing.expect(std.mem.indexOf(u8, text, "pub const @\"for\": Icon") != null);
    try testing.expectEqual(4, report.icons); // line_turned too
    try testing.expectEqualStrings("MIT (MIT, https://example.com/l)", report.license);
    try testing.expect(std.mem.indexOf(u8, text, "Test by Someone, MIT (MIT, https://example.com/l)") != null);
}

test "aliases point at their icon; one with its own rotation is an icon of its own" {
    const text, var report = try generateSmall(testing.allocator);
    defer testing.allocator.free(text);
    defer report.deinit();
    try testing.expect(std.mem.indexOf(u8, text, "pub const line_2 = line;\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "pub const line_again = line;\n") != null);
    // Turned a quarter about the grid's center: (2, 3) goes to (21, 2).
    try testing.expect(std.mem.indexOf(u8, text, "pub const line_turned: Icon = .{ .width = 24, .height = 24, .shapes = &.{\n    .{ .d = \"M2 3L5 3L5 7\", .stroke = .{ .width = 2, .join = .round, .cap = .round }, .transform = .{ .a = 0, .b = 1, .c = -1, .d = 0, .e = 24, .f = 0 } },") != null);
    try testing.expectEqual(2, report.aliases);
}

test "icons using what media.svg lacks are skipped and reported, as are aliases of them or of nothing" {
    const text, var report = try generateSmall(testing.allocator);
    defer testing.allocator.free(text);
    defer report.deinit();
    try testing.expect(std.mem.indexOf(u8, text, "masked") == null);
    try testing.expect(std.mem.indexOf(u8, text, "words") == null);
    var names: [4][]const u8 = undefined;
    try testing.expectEqual(4, report.skipped.len);
    for (report.skipped, &names) |s, *n| n.* = s.name;
    try testing.expectEqualStrings("masked", names[0]);
    try testing.expectEqualStrings("words", names[1]);
    try testing.expectEqualStrings("masked-2", names[2]);
    try testing.expectEqualStrings("nowhere", names[3]);
    try testing.expectEqualStrings("mask isn't supported", report.skipped[0].why);
    try testing.expectEqualStrings("text isn't supported", report.skipped[1].why);
}

test "malformed sets are an error: not JSON, missing fields, names that clash" {
    for ([_][]const u8{
        "{",
        "[]",
        "{\"prefix\":\"t\"}",
        "{\"prefix\":\"t\",\"icons\":{\"a\":{}}}",
        "{\"prefix\":\"t\",\"icons\":{\"a\":{\"body\":1}}}",
    }) |bad| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try testing.expectError(error.MalformedSet, fromIconify(testing.allocator, bad, &out.writer, .{}));
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.NameClash, fromIconify(testing.allocator,
        \\{"prefix":"t","icons":{"a-b":{"body":""},"a_b":{"body":""}}}
    , &out.writer, .{}));
    try testing.expectError(error.NameClash, fromIconify(testing.allocator,
        \\{"prefix":"t","icons":{"Icon":{"body":""}}}
    , &out.writer, .{}));
}

test "a folder of SVG files becomes a set, named after the files" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var report = try fromSvgs(testing.allocator, &.{
        .{ .name = "arrow-up", .bytes = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'><path d='M5 1V9' fill='none' stroke='currentColor'/></svg>" },
        .{ .name = "bad", .bytes = "<svg" },
    }, &out.writer, .{});
    defer report.deinit();
    try testing.expect(std.mem.indexOf(u8, out.written(),
        \\pub const arrow_up: Icon = .{ .width = 10, .height = 10, .shapes = &.{
        \\    .{ .d = "M5 1L5 9", .stroke = .{} },
        \\} };
    ) != null);
    try testing.expectEqual(1, report.icons);
    try testing.expectEqualStrings("bad", report.skipped[0].name);
}

test "line breaks in a set's metadata stay inside the header's comments" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var report = try fromIconify(testing.allocator,
        \\{"prefix":"t","info":{"name":"N\nconst x = 1;","author":{"name":"A\r\nB\u2028C"},"license":{"title":"L\u0085M","spdx":"\u0007"}},
        \\ "icons":{"a":{"body":"<path d=\"M0 0h1v1z\"/>"}}}
    , &out.writer, .{ .source = "x\ny" });
    defer report.deinit();
    const text = try testing.allocator.dupeSentinel(u8, out.written(), 0);
    defer testing.allocator.free(text);
    var tree = try std.zig.Ast.parse(testing.allocator, text, .{});
    defer tree.deinit(testing.allocator);
    try testing.expectEqual(0, tree.errors.len);
    try testing.expect(std.mem.indexOf(u8, text, "from x y;") != null);
    try testing.expect(std.mem.indexOf(u8, text, "N const x = 1; by A  B C") != null);
}

test "transform coefficients are written exactly, not to a thousandth" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var report = try fromSvgs(testing.allocator, &.{
        .{ .name = "tiny", .bytes = "<svg viewBox='0 0 24 24'><path transform='scale(.0001)' d='M0 0L240000 0L0 240000Z'/></svg>" },
    }, &out.writer, .{});
    defer report.deinit();
    try testing.expect(std.mem.indexOf(u8, out.written(), ".transform = .{ .a = 0.0001, .b = 0, .c = 0, .d = 0.0001, .e = 0, .f = 0 }") != null);
}

test "stroke fields are written exactly, not to a thousandth" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var report = try fromSvgs(testing.allocator, &.{
        .{ .name = "hair", .bytes = "<svg viewBox='0 0 24 24'><path transform='scale(10000)' d='M0 0L.002 .002' stroke='#000' stroke-width='.0002' stroke-dasharray='.0003 .0001'/></svg>" },
    }, &out.writer, .{});
    defer report.deinit();
    try testing.expect(std.mem.indexOf(u8, out.written(), ".stroke = .{ .width = 0.0002, .dashes = &.{ 0.0003, 0.0001 } }") != null);
}

test "the generated path data decodes" {
    const text, var report = try generateSmall(testing.allocator);
    defer testing.allocator.free(text);
    defer report.deinit();
    var it = std.mem.splitSequence(u8, text, ".d = \"");
    _ = it.next();
    var n: usize = 0;
    while (it.next()) |rest| : (n += 1) {
        const d = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
        testing.allocator.free(try zui.icons.segments(testing.allocator, d));
    }
    try testing.expect(n >= 4);
}

test "out of memory anywhere while generating is an error, leaking nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            const text, var report = try generateSmall(gpa);
            gpa.free(text);
            report.deinit();
        }
    }.run, .{});
}

test "the bundled Lucide is what the tool makes of the vendored set, and all of it decodes" {
    const gpa = testing.allocator;
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const json = try cwd.readFileAlloc(io, "tools/icons/lucide.json", gpa, .limited(16 << 20));
    defer gpa.free(json);
    const committed = try cwd.readFileAlloc(io, "src/ui/icons/lucide.zig", gpa, .limited(16 << 20));
    defer gpa.free(committed);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var report = try fromIconify(gpa, json, &out.writer, .{ .icon_import = "@import(\"icons.zig\").Icon" });
    defer report.deinit();
    try testing.expectEqual(0, report.skipped.len);
    // All but the first line, which names the commit (build.zig's
    // `lucide_source`): stale, `zig build icons`.
    const line = std.mem.indexOfScalar(u8, committed, '\n').?;
    const made = out.written();
    try testing.expectEqualStrings(committed[line..], made[std.mem.indexOfScalar(u8, made, '\n').?..]);
    var it = std.mem.splitSequence(u8, committed, ".d = \"");
    _ = it.next();
    var n: usize = 0;
    while (it.next()) |rest| : (n += 1) {
        const d = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
        gpa.free(try zui.icons.segments(gpa, d));
    }
    try testing.expect(n > 2000);
}
