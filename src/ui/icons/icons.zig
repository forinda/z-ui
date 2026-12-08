// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Vector icons generated into Zig: `Icon` (shapes on the icon set's
//! grid), the path data they hold, and the bundled set, Lucide
//! (https://lucide.dev, ISC; `lucide.zig`).
//!
//! An icon set is read at build time, not at run time:
//! `tools/gen_icons.zig` takes an Iconify JSON set
//! (https://iconify.design/docs/types/iconify-json.html) or a folder of
//! SVG files, parses each icon with `media.svg`, and writes a Zig file
//! with one `pub const name: Icon` per icon. Zig compiles only the
//! declarations an app names, so an app pays for the icons it uses, not
//! the set. `zui.widgets.icon` draws one as paths, scaled from the grid
//! to its rectangle, tinted where the SVG said `currentColor`.
//!
//! Icons that exist only at run time (an icon theme a user installed,
//! an app's icon packs) load the same way from untrusted bytes:
//! `fromSvg` (an SVG file) or `fromIconify` (one entry of a set), an
//! owned `Loaded` holding an `Icon` that draws like a generated one;
//! within `media.svg`'s budgets, malformed input an error, what can't be
//! drawn `Unsupported` with the reason. Which icon goes with what (a
//! file type, a command) is the app's own table.
//!
//! Path data is a string, absolute coordinates on the grid:
//! `M x y` (move), `L x y` (line), `Q cx cy x y` (quadratic),
//! `C c1x c1y c2x c2y x y` (cubic), `Z` (close); numbers separated by
//! spaces. It's decoded into `path.Segment`s when drawn (`segments`):
//! a few bytes a point in the binary, not a segment's 28.

const std = @import("std");
const path = @import("../render/path.zig");
const Color = @import("../render/color.zig").Color;
const svg = @import("../media/svg.zig");
const xml = @import("../media/xml.zig");
const Allocator = std.mem.Allocator;

/// Iconify JSON sets: parsing, aliases, rotations and flips.
pub const iconify = @import("iconify.zig");

/// Lucide (https://lucide.dev), ISC (licenses/lucide.txt): 24 × 24,
/// stroked with `currentColor`. Names as Lucide's with `-` as `_`
/// (`lucide.folder_open`).
pub const lucide = @import("lucide.zig");

/// An icon: shapes on a grid (the set's viewBox), drawn into a
/// rectangle by `zui.widgets.icon`.
pub const Icon = struct {
    /// The grid's left and top edge (the viewBox's origin).
    x: f32 = 0,
    y: f32 = 0,
    /// The grid's size: 24 × 24 for Lucide.
    width: f32,
    height: f32,
    /// What to draw, in order.
    shapes: []const Shape,
};

/// One path of an icon, filled or stroked.
pub const Shape = struct {
    /// Path data on the grid (see the file's header).
    d: []const u8,
    /// Its own color; null for the tint (SVG's `currentColor`): the
    /// caller's color or the theme's text color.
    color: ?Color = null,
    /// The tint's opacity (0-255), for a tinted shape.
    tint_alpha: u8 = 255,
    rule: path.FillRule = .non_zero,
    /// Stroked when set: widths on the grid, scaled with the icon.
    stroke: ?path.Stroke = null,
    /// Maps `d` onto the grid (an SVG `transform`).
    transform: path.Transform = .identity,
};

/// Why path data couldn't be decoded.
pub const Error = error{
    /// Not path data as the header says.
    Malformed,
} || std.mem.Allocator.Error;

/// Decodes path data `d` into segments. Caller owns the slice (a frame
/// arena, when drawing).
pub fn segments(gpa: std.mem.Allocator, d: []const u8) Error![]path.Segment {
    var out: std.ArrayList(path.Segment) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (true) {
        while (i < d.len and d[i] == ' ') i += 1;
        if (i == d.len) break;
        const cmd = d[i];
        i += 1;
        var n: [6]f32 = undefined;
        const want: usize = switch (cmd) {
            'M', 'L' => 2,
            'Q' => 4,
            'C' => 6,
            'Z' => 0,
            else => return error.Malformed,
        };
        for (n[0..want]) |*v| v.* = try number(d, &i);
        try out.append(gpa, switch (cmd) {
            'M' => .{ .move = .{ .x = n[0], .y = n[1] } },
            'L' => .{ .line = .{ .x = n[0], .y = n[1] } },
            'Q' => .{ .quad = .{ .c = .{ .x = n[0], .y = n[1] }, .to = .{ .x = n[2], .y = n[3] } } },
            'C' => .{ .cubic = .{ .c1 = .{ .x = n[0], .y = n[1] }, .c2 = .{ .x = n[2], .y = n[3] }, .to = .{ .x = n[4], .y = n[5] } } },
            else => .close,
        });
    }
    return out.toOwnedSlice(gpa);
}

/// The finite number at `i` (after spaces), moving `i` past it.
fn number(d: []const u8, i: *usize) error{Malformed}!f32 {
    while (i.* < d.len and d[i.*] == ' ') i.* += 1;
    const start = i.*;
    while (i.* < d.len) switch (d[i.*]) {
        '0'...'9', '.', '-', '+', 'e' => i.* += 1,
        else => break,
    };
    const v = std.fmt.parseFloat(f32, d[start..i.*]) catch return error.Malformed;
    return if (std.math.isFinite(v)) v else error.Malformed;
}

/// Why an icon couldn't be loaded.
pub const LoadError = error{
    /// Not SVG (or the set isn't Iconify JSON).
    Malformed,
    /// Uses what icons can't draw: masks, filters, text, images,
    /// patterns, markers, gradients, group opacity, clip paths
    /// (`LoadOptions.why` says which).
    Unsupported,
    /// More than `LoadOptions.svg` allows.
    TooLarge,
    /// The set has no icon or alias by that name.
    NotFound,
} || Allocator.Error;

/// How an icon is loaded.
pub const LoadOptions = struct {
    /// `media.svg`'s budgets (elements, shapes, segments).
    svg: svg.Options = .{},
    /// On `Unsupported` or `Malformed`, set to why (a static string).
    why: ?*[]const u8 = null,
};

/// An icon loaded at run time, owning its memory. Free with `deinit`.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    /// The icon, valid until `deinit`.
    icon: Icon,

    /// Frees the icon.
    pub fn deinit(l: *Loaded) void {
        l.arena.deinit();
    }
};

/// Loads an icon from SVG `bytes` (untrusted), as the generator would
/// write it: shapes painted with `currentColor` tinted, other colors
/// kept, the viewBox its grid. Parse once and keep it: drawing it is
/// then as cheap as a generated icon.
pub fn fromSvg(gpa: Allocator, bytes: []const u8, opts: LoadOptions) LoadError!Loaded {
    var l: Loaded = .{ .arena = .init(gpa), .icon = undefined };
    errdefer l.arena.deinit();
    const a = l.arena.allocator();
    if (try unsupported(gpa, bytes)) |why| return refuse(opts, why, error.Unsupported);
    // Twice, currentColor black then white: a shape whose paint changed
    // is the tint.
    var dark = try parseSvg(gpa, bytes, .hex(0x000000), opts);
    defer dark.deinit();
    var light = try parseSvg(gpa, bytes, .hex(0xffffff), opts);
    defer light.deinit();
    if (dark.folded) return refuse(opts, "group opacity and clip paths aren't supported", error.Unsupported);
    for (dark.items) |it| switch (it) {
        .shape => |sh| if (sh.paint != .solid) return refuse(opts, "gradients aren't supported", error.Unsupported),
        else => return refuse(opts, "group opacity and clip paths aren't supported", error.Unsupported),
    };
    // The two parses differ only in color: same items, same order.
    if (dark.items.len != light.items.len) return refuse(opts, "malformed SVG", error.Malformed);
    const shapes = try a.alloc(Shape, dark.items.len);
    for (shapes, dark.items, light.items) |*out, d, li| {
        const sh = d.shape;
        var data: std.Io.Writer.Allocating = .init(a);
        writeData(&data.writer, sh.segments) catch return error.OutOfMemory;
        const c = sh.paint.solid;
        const tinted = !std.meta.eql(c, li.shape.paint.solid);
        out.* = .{
            .d = data.written(),
            .color = if (tinted) null else c,
            .tint_alpha = if (tinted) c.a else 255,
            .rule = sh.rule,
            .stroke = if (sh.stroke) |st| blk: {
                var copy = st;
                copy.dashes = try a.dupe(f32, st.dashes);
                break :blk copy;
            } else null,
            .transform = sh.transform,
        };
    }
    const vb = dark.view_box;
    l.icon = .{ .x = vb.x, .y = vb.y, .width = vb.w, .height = vb.h, .shapes = shapes };
    return l;
}

fn refuse(opts: LoadOptions, why: []const u8, err: LoadError) LoadError {
    if (opts.why) |w| w.* = why;
    return err;
}

fn parseSvg(gpa: Allocator, bytes: []const u8, color: Color, opts: LoadOptions) LoadError!svg.Document {
    var o = opts.svg;
    o.color = color;
    return svg.parse(gpa, bytes, o) catch |e| switch (e) {
        error.Malformed => refuse(opts, "malformed SVG", error.Malformed),
        error.TooLarge => error.TooLarge,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// What in `doc` media.svg would leave out (a static string), or null.
/// Checked on the document, not on what media.svg made of it: it drops
/// some clips without a trace (an objectBoundingBox clip on a group, a
/// clip past `svg.Options.max_groups`).
fn unsupported(gpa: Allocator, doc: []const u8) Allocator.Error!?[]const u8 {
    var x = xml.parse(gpa, doc, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null, // svg.parse says what's wrong
    };
    defer x.deinit();
    const elements = [_][]const u8{ "mask", "filter", "text", "image", "pattern", "marker", "foreignObject", "switch" };
    const why_elements = [_][]const u8{ "mask isn't supported", "filter isn't supported", "text isn't supported", "image isn't supported", "pattern isn't supported", "marker isn't supported", "foreignObject isn't supported", "switch isn't supported" };
    const why_props = "clip paths, masks, filters and markers aren't supported";
    for (x.nodes) |n| {
        const local = if (std.mem.lastIndexOfScalar(u8, n.name, ':')) |i| n.name[i + 1 ..] else n.name;
        for (elements, why_elements) |e, why| if (std.mem.eql(u8, local, e)) return why;
        if (std.mem.eql(u8, local, "style") and usesUnsupported(n.text)) return why_props;
        for (n.attrs) |at| {
            if (unsupportedProperty(at.name, at.value)) return why_props;
            if (std.mem.eql(u8, at.name, "style") and usesUnsupported(at.value)) return why_props;
        }
    }
    return null;
}

/// Whether property `name` set to `value` is one media.svg leaves out
/// (`none` is the same as leaving it out).
fn unsupportedProperty(name: []const u8, value: []const u8) bool {
    const props = [_][]const u8{ "clip-path", "mask", "filter", "marker", "marker-start", "marker-mid", "marker-end" };
    for (props) |p| if (std.mem.eql(u8, name, p))
        return !std.mem.eql(u8, std.mem.trim(u8, value, " \t\r\n"), "none");
    return false;
}

/// Whether CSS `css` (a `style` attribute's declarations or a style
/// sheet's rules) declares a property `unsupportedProperty` refuses.
// ponytail: a selector with a pseudo-class named like one (`mask:hover`)
// counts too, and `none !important` doesn't count as none: a refusal,
// never a wrong icon.
fn usesUnsupported(css: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, css, "{};");
    while (it.next()) |decl| {
        const colon = std.mem.indexOfScalar(u8, decl, ':') orelse continue;
        var name = decl[0..colon];
        // After a comment: `/* c */ filter: ...`.
        if (std.mem.lastIndexOf(u8, name, "*/")) |i| name = name[i + 2 ..];
        if (unsupportedProperty(std.mem.trim(u8, name, " \t\r\n"), decl[colon + 1 ..])) return true;
    }
    return false;
}

/// Loads icon or alias `name` from an Iconify JSON set (untrusted).
// ponytail: reads the whole set per call; apps loading many icons of
// one set would want a parsed set to look names up in.
pub fn fromIconify(gpa: Allocator, json: []const u8, name: []const u8, opts: LoadOptions) LoadError!Loaded {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const set = iconify.parse(a, json) catch |e| return switch (e) {
        error.Malformed => refuse(opts, "not an Iconify JSON set", error.Malformed),
        error.OutOfMemory => error.OutOfMemory,
    };
    const p = iconify.props(set, name) orelse return error.NotFound;
    return fromSvg(gpa, try iconify.document(a, p), opts);
}

/// Writes `segs` as path data (the file's header), numbers to a
/// thousandth (a hair on a 24-unit grid at any size).
pub fn writeData(out: *std.Io.Writer, segs: []const path.Segment) std.Io.Writer.Error!void {
    for (segs) |seg| switch (seg) {
        .move => |p| try points(out, "M", &.{p}),
        .line => |p| try points(out, "L", &.{p}),
        .quad => |q| try points(out, "Q", &.{ q.c, q.to }),
        .cubic => |c| try points(out, "C", &.{ c.c1, c.c2, c.to }),
        .close => try out.writeAll("Z"),
    };
}

fn points(out: *std.Io.Writer, cmd: []const u8, ps: []const path.Point) std.Io.Writer.Error!void {
    try out.writeAll(cmd);
    for (ps, 0..) |p, i| {
        if (i > 0) try out.writeByte(' ');
        try writeNumber(out, p.x);
        try out.writeByte(' ');
        try writeNumber(out, p.y);
    }
}

/// Writes `v` to a thousandth, as path data holds it.
pub fn writeNumber(out: *std.Io.Writer, v: f32) std.Io.Writer.Error!void {
    // In f64: any finite f32 times 1000 stays finite.
    var r = @round(@as(f64, v) * 1000) / 1000;
    if (r == 0) r = 0; // no "-0"
    try out.print("{d}", .{r});
}

/// Path data decoded once and kept across frames (`Ui.icon_paths`,
/// `Frame.iconPath`), keyed by the data itself, dropped when a frame
/// doesn't draw it.
// ponytail: the outline (segments) is cached, not the coverage: each
// render still rasterizes the paths it redraws; a mask cache keyed by
// icon and size, as glyphs have, if icon-heavy frames show it.
pub const Cache = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(Entry) = .empty,
    /// Found cached, and decoded: for tests and `stats`.
    hits: u64 = 0,
    misses: u64 = 0,
    /// Dropped since the table was last rebuilt (`hash_map.compact`).
    removed: usize = 0,

    const Entry = struct { segments: []path.Segment, used: bool };

    /// An empty cache.
    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa };
    }

    /// Frees what it keeps.
    pub fn deinit(c: *Cache) void {
        var it = c.map.iterator();
        while (it.next()) |kv| c.free(kv.key_ptr.*, kv.value_ptr.*);
        c.map.deinit(c.gpa);
    }

    fn free(c: *Cache, key: []const u8, e: Entry) void {
        c.gpa.free(e.segments);
        c.gpa.free(key);
    }

    /// `d`'s segments, decoded on first use; valid until a `beginFrame`
    /// finds them unused. Malformed data is an error, not kept.
    pub fn get(c: *Cache, d: []const u8) Error![]const path.Segment {
        if (c.map.getPtr(d)) |e| {
            c.hits += 1;
            e.used = true;
            return e.segments;
        }
        const segs = try segments(c.gpa, d);
        errdefer c.gpa.free(segs);
        const key = try c.gpa.dupe(u8, d);
        errdefer c.gpa.free(key);
        try c.map.put(c.gpa, key, .{ .segments = segs, .used = true });
        c.misses += 1;
        return segs;
    }

    /// Starts a frame: drops what the last frame didn't use.
    pub fn beginFrame(c: *Cache) void {
        var it = c.map.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.used) {
                kv.value_ptr.used = false;
                continue;
            }
            const key = kv.key_ptr.*;
            const e = kv.value_ptr.*;
            c.map.removeByPtr(kv.key_ptr);
            c.free(key, e);
            c.removed += 1;
        }
        @import("../hash_map.zig").compact(&c.map, c.gpa, &c.removed);
    }

    /// How many are kept.
    pub fn count(c: *const Cache) usize {
        return c.map.count();
    }
};

const testing = std.testing;

test "path data decodes into its segments" {
    const s = try segments(testing.allocator, "M1 2L3 -4.5Q5 6 7 8C.5 1e1 11 12 13 14Z M0 0");
    defer testing.allocator.free(s);
    try testing.expectEqual(6, s.len);
    try testing.expectEqual(path.Segment{ .move = .{ .x = 1, .y = 2 } }, s[0]);
    try testing.expectEqual(path.Segment{ .line = .{ .x = 3, .y = -4.5 } }, s[1]);
    try testing.expectEqual(path.Segment{ .quad = .{ .c = .{ .x = 5, .y = 6 }, .to = .{ .x = 7, .y = 8 } } }, s[2]);
    try testing.expectEqual(path.Segment{ .cubic = .{ .c1 = .{ .x = 0.5, .y = 10 }, .c2 = .{ .x = 11, .y = 12 }, .to = .{ .x = 13, .y = 14 } } }, s[3]);
    try testing.expectEqual(path.Segment.close, s[4]);
    try testing.expectEqual(path.Segment{ .move = .{ .x = 0, .y = 0 } }, s[5]);
    const empty = try segments(testing.allocator, "");
    defer testing.allocator.free(empty);
    try testing.expectEqual(0, empty.len);
}

test "malformed path data is an error, every prefix of good data decodes or is one" {
    for ([_][]const u8{ "X1 2", "M1", "M1 2 3", "L1 x", "M1 nan", "M1 inf", "1 2", "M1e40 0" }) |bad|
        try testing.expectError(error.Malformed, segments(testing.allocator, bad));
    const good = "M1 2L3 4Q5 6 7 8C9 10 11 12 13 14Z";
    for (0..good.len + 1) |n| if (segments(testing.allocator, good[0..n])) |s| testing.allocator.free(s) else |e| try testing.expectEqual(error.Malformed, e);
}

test "out of memory while decoding is an error, leaking nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            gpa.free(try segments(gpa, "M1 2L3 4Z"));
        }
    }.run, .{});
}

test "an SVG loaded at run time keeps its own colors and tints currentColor" {
    var l = try fromSvg(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><path d="M1 1h14v14H1z" fill="#3178c6"/><path d="M4 4h8" stroke="currentColor" stroke-width="2" fill="none"/></svg>
    , .{});
    defer l.deinit();
    try testing.expectEqual(16, l.icon.width);
    try testing.expectEqual(2, l.icon.shapes.len);
    try testing.expectEqual(Color.hex(0x3178c6), l.icon.shapes[0].color.?);
    try testing.expectEqualStrings("M1 1L15 1L15 15L1 15Z", l.icon.shapes[0].d);
    try testing.expectEqual(null, l.icon.shapes[1].color);
    try testing.expectEqual(2, l.icon.shapes[1].stroke.?.width);
}

test "malformed or unsupported SVG is refused, saying why" {
    var why: []const u8 = "";
    try testing.expectError(error.Malformed, fromSvg(testing.allocator, "<svg", .{ .why = &why }));
    try testing.expectError(error.Malformed, fromSvg(testing.allocator, "<html/>", .{}));
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg><text>Hi</text></svg>", .{ .why = &why }));
    try testing.expectEqualStrings("text isn't supported", why);
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg><defs><linearGradient id='g'><stop offset='0' stop-color='red'/><stop offset='1' stop-color='blue'/></linearGradient></defs><rect width='1' height='1' fill='url(#g)'/></svg>", .{ .why = &why }));
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg><g opacity='.5'><rect width='1' height='1'/><rect width='1' height='1'/></g></svg>", .{ .why = &why }));
    try testing.expectError(error.TooLarge, fromSvg(testing.allocator, "<svg><rect width='1' height='1'/><rect width='1' height='1'/></svg>", .{ .svg = .{ .max_shapes = 1 } }));
    const good = "<svg viewBox='0 0 4 4'><rect width='2' height='2'/></svg>";
    for (0..good.len) |n| if (fromSvg(testing.allocator, good[0..n], .{})) |l| {
        var k = l;
        k.deinit();
    } else |_| {};
}

test "clip paths are refused before media.svg can drop them" {
    var why: []const u8 = "";
    const clip = "<clipPath id='c' clipPathUnits='objectBoundingBox'><rect width='.5' height='.5'/></clipPath>";
    // On a group media.svg ignores an objectBoundingBox clip.
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg>" ++ clip ++ "<g clip-path='url(#c)'><rect width='1' height='1'/></g></svg>", .{ .why = &why }));
    try testing.expectEqualStrings("clip paths, masks, filters and markers aren't supported", why);
    // No groups allowed: the clip would be dropped.
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg><clipPath id='c'><rect width='.5' height='.5'/></clipPath><rect width='1' height='1' style='clip-path:url(#c)'/></svg>", .{ .svg = .{ .max_groups = 0 } }));
    var l = try fromSvg(testing.allocator, "<svg><rect width='1' height='1' clip-path='none'/></svg>", .{});
    l.deinit();
}

test "group opacity past the group budget is refused, not folded into each shape" {
    var why: []const u8 = "";
    // Folded, the overlap would be drawn half opaque twice.
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg><g opacity='.5'><rect width='2' height='2'/><rect x='1' width='2' height='2'/></g></svg>", .{ .why = &why, .svg = .{ .max_groups = 0 } }));
    try testing.expectEqualStrings("group opacity and clip paths aren't supported", why);
    // One shape painted once takes its opacity in its paint: fine.
    var l = try fromSvg(testing.allocator, "<svg><rect width='1' height='1' opacity='.5'/></svg>", .{ .svg = .{ .max_groups = 0 } });
    l.deinit();
}

test "a style sheet using what icons can't draw is refused; one using what they can isn't" {
    var why: []const u8 = "";
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg><style>rect{filter:blur(2px)}</style><rect width='1' height='1'/></svg>", .{ .why = &why }));
    try testing.expectEqualStrings("clip paths, masks, filters and markers aren't supported", why);
    try testing.expectError(error.Unsupported, fromSvg(testing.allocator, "<svg><style><![CDATA[ .a { fill: red ; /* m */ mask : url(#m) } ]]></style><rect width='1' height='1'/></svg>", .{}));
    // A class named like a property, a property's value naming one: fine.
    var l = try fromSvg(testing.allocator, "<svg><style>.filter{fill:red}.m{font-family:mask;filter:none}</style><rect class='filter m' width='1' height='1'/></svg>", .{});
    defer l.deinit();
    try testing.expectEqual(Color.hex(0xff0000), l.icon.shapes[0].color.?);
}

test "huge finite coordinates are written finite" {
    var l = try fromSvg(testing.allocator, "<svg viewBox='0 0 1e36 1e36'><path d='M0 0L1e36 0L0 1e36Z'/></svg>", .{});
    defer l.deinit();
    const segs = try segments(testing.allocator, l.icon.shapes[0].d);
    defer testing.allocator.free(segs);
    try testing.expectApproxEqRel(@as(f32, 1e36), segs[1].line.x, 1e-6);
}

test "an Iconify entry loads by name or alias; an unknown name is NotFound" {
    const set =
        \\{"prefix":"t","width":24,"height":24,"icons":{"dash":{"body":"<path d='M2 12h20' stroke='currentColor'/>"}},"aliases":{"minus":{"parent":"dash"}}}
    ;
    var l = try fromIconify(testing.allocator, set, "minus", .{});
    defer l.deinit();
    try testing.expectEqual(24, l.icon.height);
    try testing.expectEqualStrings("M2 12L22 12", l.icon.shapes[1].d);
    try testing.expectError(error.NotFound, fromIconify(testing.allocator, set, "plus", .{}));
    try testing.expectError(error.Malformed, fromIconify(testing.allocator, "{", "dash", .{}));
}

test "out of memory while loading is an error, leaking nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var l = try fromSvg(gpa, "<svg viewBox='0 0 4 4'><rect width='2' height='2' fill='red'/><circle r='1' fill='currentColor'/></svg>", .{});
            l.deinit();
        }
    }.run, .{});
}

test "the cache decodes path data once and drops what a frame didn't use" {
    var c: Cache = .init(testing.allocator);
    defer c.deinit();
    const a = try c.get("M0 0L1 1");
    try testing.expectEqual(2, a.len);
    _ = try c.get("M0 0L1 1");
    try testing.expectEqual(1, c.hits);
    try testing.expectEqual(1, c.misses);
    try testing.expectError(error.Malformed, c.get("M0"));
    c.beginFrame(); // used: kept
    try testing.expectEqual(1, c.count());
    c.beginFrame(); // not used since: dropped
    try testing.expectEqual(0, c.count());
}
