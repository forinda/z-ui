// SPDX-License-Identifier: MIT

//! XPS and OpenXPS documents (#979): the XML Paper Specification's fixed
//! pages, read into what the PDF reader's pages hold (`content.Item`s and
//! `Span`s), so `media.pdf.Document`, `pdfView` and `preview` page
//! through them as they do a PDF's.
//!
//! Spec: ECMA-388 OpenXPS (and Microsoft's XPS 1.0, its namespace):
//! § 8 the package (OPC: `_rels/.rels`'s fixed representation, the
//! FixedDocumentSequence, its FixedDocuments, their PageContents), § 10
//! FixedPage markup (Canvas, Path, Glyphs; geometry and its abbreviated
//! syntax, § 11.2.3), § 13 brushes (solid, linear and radial gradients,
//! ImageBrush), § 14 resources, § 9.1.7.3 obfuscated fonts.
//!
//! `Package.open` reads the ZIP (`media.zip`), the root relationships, the
//! sequence and its documents' page lists (each part's root what it must
//! be, else `Malformed`; at most `Options.max_pages`). `Package.page`
//! parses a page (`media.xml`, its elements and depth bounded) and walks
//! it: Canvas (RenderTransform, Clip, Opacity, its resources) as groups,
//! Path (Data or PathGeometry: figures, polylines, Béziers, arcs; fill
//! rules) filled and stroked (thickness, joins, caps, dashes, miter),
//! Glyphs through `font/` (embedded TrueType and OpenType, an `.odttf`'s
//! first 32 bytes XORed with the GUID in its name; UnicodeString and
//! Indices: glyph indices, advances and offsets in hundredths of an em;
//! right to left by BidiLevel; italic and bold simulations), brushes
//! (`#AARRGGBB`, `sc#`, `{StaticResource}` up the scopes), ImageBrush
//! (PNG, JPEG, TIFF through their decoders; Viewbox to Viewport, its
//! Transform) clipped by its path, opacity masks' alpha as group masks.
//! Page space is the PDF reader's: points (an XPS unit is 1/96 inch, a
//! point 1/72), y up.
//!
//! Untrusted input: parts read within `Options.max_part`, a page's
//! decoded fonts and images within `limits.max_decoded`, items, spans,
//! text, segments and nested groups within `limits` (the renderer's
//! bounds); what's past a bound is left out, never a panic.
// ponytail: VisualBrush, tiled ImageBrushes (drawn once), digital
// signatures, ContextColor (drawn black), JPEG XR images (left out),
// remote resource dictionaries (left out), IsSideways glyphs (upright),
// images taken at 96 dpi, mc:AlternateContent (left out).

const std = @import("std");
const zip = @import("../zip.zig");
const xml = @import("../xml.zig");
const svg = @import("../svg.zig");
const png = @import("../png.zig");
const jpeg = @import("../jpeg.zig");
const tiff = @import("../tiff.zig");
const content = @import("../pdf/content.zig");
const path = @import("../../render/path.zig");
const color = @import("../../render/color.zig");
const DrawList = @import("../../render/DrawList.zig");
const Font = @import("../../font/Font.zig");

const Color = color.Color;
const Point = path.Point;
const Transform = path.Transform;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Not an XPS package, or a broken one.
    Malformed,
    /// What this reader doesn't: an encrypted part, a compression.
    Unsupported,
    /// Past a bound of `Options`.
    TooLarge,
} || Allocator.Error;

pub const Options = struct {
    /// The most pages all documents have together.
    max_pages: usize = 1 << 16,
    /// The most bytes a part (a page, a font, an image) may be.
    max_part: u64 = 64 << 20,
    /// The most bytes the parts `open` reads (relationships, sequence,
    /// documents, pages without their size) may come to together.
    max_open: u64 = 64 << 20,
    /// The most pixels an image may have.
    max_pixels: u64 = 1 << 26,
    limits: content.Limits = .{},
};

/// The fixed representation's relationship types (XPS 1.0, OpenXPS).
const fixed_types = [_][]const u8{
    "http://schemas.microsoft.com/xps/2005/06/fixedrepresentation",
    "http://schemas.openxps.org/oxps/v1.0/fixedrepresentation",
};

/// Whether `bytes` are a ZIP holding a fixed page or sequence, by the
/// names XPS writers give them (no allocation: the sniff).
pub fn isXps(bytes: []const u8) bool {
    return zip.hasName(bytes, isXpsName);
}

fn isXpsName(name: []const u8) bool {
    for ([_][]const u8{ ".fpage", ".fdseq", ".fdoc" }) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return std.ascii.findIgnoreCase(name, ".fpage/[") != null;
}

/// A page as its document lists it.
pub const PageRef = struct {
    /// Its part's name, absolute.
    part: []const u8,
    /// Its size in XPS units (1/96 inch).
    width: f32,
    height: f32,
};

/// What a page draws and the text it shows, in page space.
pub const Content = struct {
    items: []const content.Item,
    spans: []const content.Span,
    /// Bytes of fonts and pixels the page decoded, of `limits.max_decoded`.
    decoded: u64 = 0,
};

pub const Package = struct {
    gpa: Allocator,
    archive: zip.Archive,
    /// Names and sizes, kept until `deinit`.
    arena: std.heap.ArenaAllocator,
    pages: []const PageRef,
    opts: Options,

    /// Reads the package's page list; `bytes` are borrowed.
    pub fn open(gpa: Allocator, bytes: []const u8, opts: Options) Error!Package {
        var p: Package = .{ .gpa = gpa, .archive = try zip.Archive.open(gpa, bytes, .{}), .arena = .init(gpa), .pages = &.{}, .opts = opts };
        errdefer p.deinit();
        p.pages = try p.readPages();
        return p;
    }

    pub fn deinit(p: *Package) void {
        p.arena.deinit();
        p.archive.deinit(p.gpa);
    }

    pub fn pageCount(p: *const Package) usize {
        return p.pages.len;
    }

    /// Page `i`'s size in points.
    pub fn pageSize(p: *const Package, i: usize) [2]f32 {
        return .{ p.pages[i].width * unit, p.pages[i].height * unit };
    }

    /// A part's bytes, allocated with `gpa`; null when there's none.
    fn part(p: *const Package, gpa: Allocator, name: []const u8) Error!?[]u8 {
        return p.archive.part(gpa, name, p.opts.max_part);
    }

    /// A part parsed as XML whose root is `root`; null when it's missing.
    fn xmlPart(p: *const Package, name: []const u8, comptime root: []const u8, limits: xml.Options) Error!?Parsed {
        const raw = try p.part(p.gpa, name) orelse return null;
        // XML parts may be UTF-16 (§ 9.1.1): read as UTF-8, the tree's
        // strings borrowing the copy.
        const data = toUtf8(p.gpa, raw, p.opts.max_part) catch |e| {
            p.gpa.free(raw);
            return e;
        };
        if (data.ptr != raw.ptr) p.gpa.free(raw);
        errdefer p.gpa.free(data);
        var doc = xml.parse(p.gpa, data, limits) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            else => error.Malformed,
        };
        errdefer doc.deinit();
        if (doc.nodes.len == 0 or !std.mem.eql(u8, local(doc.nodes[0].name), root)) return error.Malformed;
        return .{ .data = data, .doc = doc };
    }

    /// `x`'s bytes added to what `open` read, `TooLarge` past `max_open`:
    /// a sequence naming one document many times reads it each time.
    fn counted(p: *const Package, read: *u64, x: Parsed) Error!void {
        read.* +|= x.data.len;
        if (read.* > p.opts.max_open) return error.TooLarge;
    }

    fn readPages(p: *Package) Error![]const PageRef {
        const a = p.arena.allocator();
        // The root relationships: the fixed representation's target.
        var read: u64 = 0;
        var rels = try p.xmlPart("/_rels/.rels", "Relationships", .{}) orelse return error.Malformed;
        defer rels.deinit(p.gpa);
        try p.counted(&read, rels);
        var seq_name: ?[]const u8 = null;
        for (rels.doc.nodes) |n| {
            if (!std.mem.eql(u8, local(n.name), "Relationship")) continue;
            const t = n.attr("Type") orelse continue;
            for (fixed_types) |ft| if (std.mem.eql(u8, t, ft)) {
                seq_name = try resolve(a, "/", n.attr("Target") orelse continue);
            };
            if (seq_name != null) break;
        }
        var seq = try p.xmlPart(seq_name orelse return error.Malformed, "FixedDocumentSequence", .{}) orelse return error.Malformed;
        defer seq.deinit(p.gpa);
        try p.counted(&read, seq);
        var pages: std.ArrayList(PageRef) = .empty;
        for (seq.doc.nodes) |d| {
            if (!std.mem.eql(u8, local(d.name), "DocumentReference")) continue;
            const doc_name = try resolve(a, dirOf(seq_name.?), d.attr("Source") orelse continue);
            // A reference to anything but a FixedDocument (the sequence
            // itself, a page) is `Malformed`: nothing loops.
            var fd = try p.xmlPart(doc_name, "FixedDocument", .{}) orelse return error.Malformed;
            defer fd.deinit(p.gpa);
            try p.counted(&read, fd);
            for (fd.doc.nodes) |pc| {
                if (!std.mem.eql(u8, local(pc.name), "PageContent")) continue;
                if (pages.items.len == p.opts.max_pages) return error.TooLarge;
                const name = try resolve(a, dirOf(doc_name), pc.attr("Source") orelse continue);
                var ref: PageRef = .{ .part = name, .width = number(pc.attr("Width")) orelse 0, .height = number(pc.attr("Height")) orelse 0 };
                // ponytail: a PageContent without its size has its page
                // read for it at open.
                if (!(ref.width > 0 and ref.height > 0)) {
                    var pg = try p.xmlPart(name, "FixedPage", .{}) orelse return error.Malformed;
                    defer pg.deinit(p.gpa);
                    try p.counted(&read, pg);
                    ref.width = number(pg.doc.nodes[0].attr("Width")) orelse 0;
                    ref.height = number(pg.doc.nodes[0].attr("Height")) orelse 0;
                }
                if (!(ref.width > 0 and ref.height > 0 and ref.width < 1e6 and ref.height < 1e6)) return error.Malformed;
                try pages.append(a, ref);
            }
        }
        return pages.items;
    }

    /// Page `i` (below `pageCount`): its items and spans in `a` (an arena
    /// the caller frees); with `text_only` its spans alone.
    pub fn page(p: *const Package, a: Allocator, i: usize, text_only: bool) Error!Content {
        const ref = p.pages[i];
        var pg = try p.xmlPart(ref.part, "FixedPage", .{ .max_elements = 1 << 18, .max_depth = 64 }) orelse return error.Malformed;
        defer pg.deinit(p.gpa);
        var w: Walker = .{
            .a = a,
            .pkg = p,
            .doc = &pg.doc,
            .dir = dirOf(ref.part),
            .text_only = text_only,
            .limits = p.opts.limits,
            .page_box = .{ .x = 0, .y = 0, .w = ref.width * unit, .h = ref.height * unit },
            // XPS units, y down, into points, y up.
            .root = .{ .a = unit, .d = -unit, .f = ref.height * unit },
            .segments_left = p.opts.limits.max_segments,
            .reads_left = p.opts.limits.max_scan,
            .scan_left = p.opts.limits.max_scan,
        };
        defer w.deinitCaches();
        try w.element(0, .identity, 0);
        return .{ .items = w.items.items, .spans = w.spans.items, .decoded = w.decoded };
    }
};

/// The most stops a gradient keeps.
const max_stops = 64;

/// The longest text a matrix, colour, point or box is read from (its
/// numbers and the space between them).
const max_short = 512;

/// Numbers in `s`, or null past `max_short` bytes.
fn shortNumbers(s: ?[]const u8) ?Numbers {
    const t = s orelse return null;
    return if (t.len > max_short) null else .{ .s = t };
}

/// The longest text a number is read from.
const max_number = 64;

/// Points an XPS unit.
const unit: f32 = 72.0 / 96.0;

const Parsed = struct {
    data: []u8,
    doc: xml.Document,

    fn deinit(x: *Parsed, gpa: Allocator) void {
        x.doc.deinit();
        gpa.free(x.data);
    }
};

/// `raw` as UTF-8: as it is unless it starts with a UTF-16 byte order mark,
/// then transcoded (unpaired surrogates `Malformed`, past `max` bytes
/// `TooLarge`) into a new buffer and `raw` left to the caller.
fn toUtf8(gpa: Allocator, raw: []u8, max: u64) Error![]u8 {
    if (raw.len < 2) return raw;
    const le = raw[0] == 0xff and raw[1] == 0xfe;
    const be = raw[0] == 0xfe and raw[1] == 0xff;
    if (!le and !be) return raw;
    // Code units are two bytes: one left over is no text.
    if (raw.len % 2 != 0) return error.Malformed;
    const units = (raw.len - 2) / 2;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var k: usize = 0;
    while (k < units) : (k += 1) {
        const unitAt = struct {
            fn f(bytes: []const u8, i: usize, little: bool) u16 {
                const b2 = bytes[2 + 2 * i ..][0..2];
                return if (little) std.mem.readInt(u16, b2, .little) else std.mem.readInt(u16, b2, .big);
            }
        }.f;
        const u = unitAt(raw, k, le);
        var cp: u21 = u;
        if (u >= 0xd800 and u < 0xdc00) {
            if (k + 1 >= units) return error.Malformed;
            const lo = unitAt(raw, k + 1, le);
            if (lo < 0xdc00 or lo >= 0xe000) return error.Malformed;
            cp = 0x10000 + ((@as(u21, u) - 0xd800) << 10) + (lo - 0xdc00);
            k += 1;
        } else if (u >= 0xdc00 and u < 0xe000) return error.Malformed;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.Malformed;
        if (out.items.len + n > max) return error.TooLarge;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

/// An element's name without its namespace prefix.
fn local(name: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, name, ':') orelse return name;
    return name[i + 1 ..];
}

/// The folder of a part's name, with its `/`.
fn dirOf(name: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, name, '/') orelse return "/";
    return name[0 .. i + 1];
}

/// `target` (absolute, or relative to `dir`) as an absolute part name: a
/// fragment or query dropped, `.` and `..` segments resolved (never above
/// the root).
fn resolve(a: Allocator, dir: []const u8, target: []const u8) Error![]const u8 {
    const cut = std.mem.indexOfAny(u8, target, "#?") orelse target.len;
    const t = target[0..cut];
    if (t.len == 0) return error.Malformed;
    const joined = if (t[0] == '/') t else try std.mem.concat(a, u8, &.{ dir, t });
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, joined, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(a, seg);
    }
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |seg| {
        try out.append(a, '/');
        try out.appendSlice(a, seg);
    }
    return out.items;
}

/// A finite number, or null; past `max_number` bytes (white space
/// around it too) none, so no attribute is scanned without bound.
fn number(s: ?[]const u8) ?f32 {
    const t = s orelse return null;
    if (t.len > max_number) return null;
    const v = std.fmt.parseFloat(f32, std.mem.trim(u8, t, " \t\r\n")) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

/// Numbers separated by commas and white space.
const Numbers = struct {
    s: []const u8,
    i: usize = 0,

    fn next(n: *Numbers) ?f32 {
        while (n.i < n.s.len and (std.ascii.isWhitespace(n.s[n.i]) or n.s[n.i] == ',')) n.i += 1;
        const start = n.i;
        while (n.i < n.s.len and !(std.ascii.isWhitespace(n.s[n.i]) or n.s[n.i] == ',')) n.i += 1;
        if (start == n.i) return null;
        return number(n.s[start..n.i]);
    }
};

/// The next `out.len` numbers into `out`; false when they run out first.
fn pointsInto(n: *Numbers, out: []f32) bool {
    for (out) |*v| v.* = n.next() orelse return false;
    return true;
}

/// "m11,m12,m21,m22,dx,dy": x' = m11·x + m21·y + dx, y' = m12·x + m22·y + dy.
fn matrix(s: []const u8) ?Transform {
    if (s.len > max_short) return null;
    var n: Numbers = .{ .s = s };
    var v: [6]f32 = undefined;
    for (&v) |*x| x.* = n.next() orelse return null;
    return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
}

/// `#AARRGGBB`, `#RRGGBB`, `sc#A,R,G,B` or `sc#R,G,B` (scRGB: linear);
/// null for what isn't one.
fn parseColor(s: []const u8) ?Color {
    if (s.len > max_short) return null;
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (std.mem.startsWith(u8, t, "sc#")) {
        var n: Numbers = .{ .s = t[3..] };
        var v: [4]f32 = undefined;
        var k: usize = 0;
        while (n.next()) |x| : (k += 1) {
            if (k == 4) return null;
            v[k] = x;
        }
        if (k < 3) return null;
        const al: f32 = if (k == 4) v[0] else 1;
        const rgb = if (k == 4) v[1..4] else v[0..3];
        var out: [3]u8 = undefined;
        for (rgb, &out) |c, *o| {
            const l = std.math.clamp(c, 0, 1);
            const e = if (l <= 0.0031308) 12.92 * l else 1.055 * std.math.pow(f32, l, 1.0 / 2.4) - 0.055;
            o.* = @intFromFloat(@round(std.math.clamp(e, 0, 1) * 255));
        }
        return .{ .r = out[0], .g = out[1], .b = out[2], .a = @intFromFloat(@round(std.math.clamp(al, 0, 1) * 255)) };
    }
    if (std.mem.startsWith(u8, t, "ContextColor")) return .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    if (t.len < 1 or t[0] != '#') return null;
    const v = std.fmt.parseInt(u32, t[1..], 16) catch return null;
    return switch (t.len) {
        9 => .{ .a = @truncate(v >> 24), .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) },
        7 => .{ .a = 255, .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) },
        else => null,
    };
}

/// A brush, resolved: a paint, or an image's.
const Brush = union(enum) {
    paint: path.Paint,
    image: struct { img: Img, transform: Transform, opacity: f32 },
};

const Img = struct { width: u32, height: u32, pixels: []const u32 };

const LoadedFont = struct { font: Font, data: []u8 };

const Walker = struct {
    a: Allocator,
    pkg: *const Package,
    doc: *const xml.Document,
    dir: []const u8,
    text_only: bool,
    limits: content.Limits,
    page_box: content.Box,
    root: Transform,
    items: std.ArrayList(content.Item) = .empty,
    spans: std.ArrayList(content.Span) = .empty,
    /// Groups and clips open now.
    groups: usize = 0,
    /// Path segments the page may still make (`limits.max_segments` in
    /// all: every path, clip and glyph outline charged).
    segments_left: usize = 0,
    /// Ends (`end_mask`, `end_group`) the groups open now still owe:
    /// room kept for them under `limits.max_items`.
    owed: usize = 0,
    /// Bytes the page may still read out of the archive, and scan in
    /// geometry text (`limits.max_scan` each): a part or a resource named
    /// many times costs each time.
    reads_left: u64 = 0,
    scan_left: usize = 0,
    /// Resource dictionary entries the page may still look through.
    lookups_left: usize = 1 << 24,
    text_bytes: usize = 0,
    /// Bytes of fonts and pixels decoded for the page.
    decoded: u64 = 0,
    fonts: std.StringHashMapUnmanaged(?LoadedFont) = .empty,
    images: std.StringHashMapUnmanaged(?Img) = .empty,
    /// Brushes by node, resolved once a page.
    brushes: std.AutoHashMapUnmanaged(u32, ?Brush) = .empty,
    /// The resource dictionaries in scope, innermost last: each the node
    /// holding its resources.
    scopes: std.ArrayList(u32) = .empty,

    fn deinitCaches(w: *Walker) void {
        // Fonts and images live in the page's arena with what draws them.
        w.fonts.deinit(w.a);
        w.images.deinit(w.a);
        w.brushes.deinit(w.a);
    }

    fn node(w: *const Walker, i: u32) *const xml.Node {
        return &w.doc.nodes[i];
    }

    /// The child of `n` named `name` (a property element, `Path.Fill`).
    fn child(w: *const Walker, n: u32, name: []const u8) ?u32 {
        for (w.node(n).kids) |k| if (std.mem.eql(u8, local(w.node(k).name), name)) return k;
        return null;
    }

    /// The first child of property element `n`'s own (a brush, a geometry).
    fn first(w: *const Walker, n: u32) ?u32 {
        const kids = w.node(n).kids;
        return if (kids.len == 0) null else kids[0];
    }

    /// `{StaticResource key}`'s node, found in the scopes innermost first.
    fn resource(w: *Walker, ref: []const u8) ?u32 {
        const t = std.mem.trim(u8, ref, " ");
        if (!std.mem.startsWith(u8, t, "{StaticResource ") or !std.mem.endsWith(u8, t, "}")) return null;
        const key = std.mem.trim(u8, t["{StaticResource ".len .. t.len - 1], " ");
        var s = w.scopes.items.len;
        while (s > 0) {
            s -= 1;
            for (w.node(w.scopes.items[s]).kids) |dict| {
                if (w.lookups_left == 0) return null;
                w.lookups_left -= 1;
                if (!std.mem.eql(u8, local(w.node(dict).name), "ResourceDictionary")) continue;
                for (w.node(dict).kids) |r| {
                    if (w.lookups_left == 0) return null;
                    w.lookups_left -= 1;
                    const k = w.node(r).attr("x:Key") orelse w.node(r).attr("Key") orelse continue;
                    if (std.mem.eql(u8, k, key)) return r;
                }
            }
        }
        return null;
    }

    fn add(w: *Walker, it: content.Item) Error!void {
        if (w.items.items.len + w.owed >= w.limits.max_items) return;
        try w.items.append(w.a, it);
    }

    /// An item whatever the cap: a group's own items, room for them
    /// checked as it opened.
    fn put(w: *Walker, it: content.Item) Error!void {
        try w.items.append(w.a, it);
    }

    /// An element and what's inside it, under transform `t` (its parent's
    /// space into XPS page space).
    fn element(w: *Walker, i: u32, t: Transform, depth: usize) Error!void {
        const n = w.node(i);
        const name = local(n.name);
        if (std.mem.eql(u8, name, "FixedPage")) {
            const scoped = w.child(i, "FixedPage.Resources");
            if (scoped) |r| try w.scopes.append(w.a, r);
            defer if (scoped != null) {
                _ = w.scopes.pop();
            };
            for (n.kids) |k| try w.element(k, t, depth + 1);
        } else if (std.mem.eql(u8, name, "Canvas")) {
            const m = (try w.renderTransform(i, "Canvas.RenderTransform")).then(t);
            const scoped = w.child(i, "Canvas.Resources");
            if (scoped) |r| try w.scopes.append(w.a, r);
            defer if (scoped != null) {
                _ = w.scopes.pop();
            };
            const opened = try w.openGroup(i, "Canvas", m, w.page_box);
            if (opened == .refused) return;
            for (n.kids) |k| try w.element(k, m, depth + 1);
            // Closed here, not deferred: an end that can't be added fails
            // the page rather than leave the group open.
            try w.closeGroup(opened);
        } else if (std.mem.eql(u8, name, "Path")) {
            try w.pathElement(i, t);
        } else if (std.mem.eql(u8, name, "Glyphs")) {
            try w.glyphs(i, t);
        }
        // Property elements (`Path.Fill`) are their owner's; others
        // (VisualBrush's visuals, mc:AlternateContent) are left out.
    }

    /// An element's RenderTransform: its attribute, or its property
    /// element's MatrixTransform; times nothing when it has neither.
    fn renderTransform(w: *Walker, i: u32, comptime prop: []const u8) Error!Transform {
        if (w.node(i).attr("RenderTransform")) |s| return matrix(s) orelse (if (w.resource(s)) |r| matrixNode(w.node(r)) else null) orelse .identity;
        if (w.child(i, prop)) |p| if (w.first(p)) |m| return matrixNode(w.node(m)) orelse .identity;
        return .identity;
    }

    fn matrixNode(n: *const xml.Node) ?Transform {
        if (!std.mem.eql(u8, local(n.name), "MatrixTransform")) return null;
        return matrix(n.attr("Matrix") orelse return null);
    }

    const Opened = enum { none, group, refused };

    /// A group for an element's Clip, Opacity and OpacityMask, when it
    /// has any, within `box` (page space); `refused` past the renderer's
    /// nesting (what's inside left out).
    fn openGroup(w: *Walker, i: u32, comptime owner: []const u8, t: Transform, box: content.Box) Error!Opened {
        const n = w.node(i);
        const opacity = std.math.clamp(number(n.attr("Opacity")) orelse 1, 0, 1);
        var clip_geo: ?Geometry = null;
        if (n.attr("Clip")) |s| clip_geo = try w.geometryFrom(s) else if (w.child(i, owner ++ ".Clip")) |c| if (w.first(c)) |g| {
            clip_geo = try w.geometryNode(g);
        };
        const mask_brush: ?u32 = if (w.child(i, owner ++ ".OpacityMask")) |m| w.first(m) else null;
        if (opacity >= 1 and clip_geo == null and mask_brush == null) return .none;
        if (w.text_only) return .none;
        if (w.groups >= w.limits.max_groups) return .refused;
        // Room for the group, its mask's end and its own end: those are
        // added past the cap (`put`), so every group opened closes.
        const ends = @as(usize, 1) + @intFromBool(mask_brush != null);
        if (w.items.items.len + w.owed + 1 + ends > w.limits.max_items) return .refused;
        // A mask's coverage is a rectangle's five segments, charged first.
        if (mask_brush != null) {
            if (w.segments_left < 5) return .refused;
            w.segments_left -= 5;
        }
        w.groups += 1;
        w.owed += ends;
        const clip: ?path.Path = if (clip_geo) |g| .{ .segments = g.fill, .paint = .{ .solid = .{ .r = 0, .g = 0, .b = 0, .a = 255 } }, .rule = g.rule, .transform = t.then(w.root) } else null;
        try w.put(.{ .group = .{ .box = box, .clip = clip, .opacity = @intFromFloat(@round(opacity * 255)), .mask = if (mask_brush != null) .alpha else .none } });
        if (mask_brush) |b| {
            // The mask: the brush over the whole page, its alpha the
            // group's. The page's corners taken back into the element's
            // space, as `fill` draws through `t`.
            const brush = try w.brushNode(b, t);
            const pw = w.page_box.w / unit;
            const ph = w.page_box.h / unit;
            const back = t.inverse() orelse Transform.identity;
            const page_quad = try quadSegments(w.a, .{ back.apply(.{ .x = 0, .y = 0 }), back.apply(.{ .x = pw, .y = 0 }), back.apply(.{ .x = pw, .y = ph }), back.apply(.{ .x = 0, .y = ph }) });
            try w.fill(.{ .segments = page_quad, .fill = page_quad, .rule = .non_zero }, brush, t);
            w.owed -= 1;
            try w.put(.end_mask);
        }
        return .group;
    }

    fn closeGroup(w: *Walker, o: Opened) Error!void {
        if (o != .group) return;
        w.groups -= 1;
        w.owed -= 1;
        try w.put(.end_group);
    }

    /// `segments` are stroked; `fill` (the same, or the figures that
    /// aren't `IsFilled="false"`) filled and clipped by.
    const Geometry = struct { segments: []const path.Segment, fill: []const path.Segment, rule: path.FillRule };

    /// Abbreviated geometry (`F1 M 0,0 L ...`; F0, even-odd, by default),
    /// or `{StaticResource}` naming a PathGeometry.
    fn geometryFrom(w: *Walker, s: []const u8) Error!?Geometry {
        if (w.resource(s)) |r| return try w.geometryNode(r);
        return w.abbreviated(s);
    }

    /// Whether `s` (and a little for the element holding it) fits what the
    /// page may still scan, charged if so.
    fn scanned(w: *Walker, s: []const u8) bool {
        const cost = s.len + 16;
        if (cost > w.scan_left) {
            w.scan_left = 0;
            return false;
        }
        w.scan_left -= cost;
        return true;
    }

    /// Abbreviated geometry alone: never a resource (a PathGeometry's
    /// Figures), so nothing names itself.
    fn abbreviated(w: *Walker, s: []const u8) Error!?Geometry {
        // Its bytes charged before they're read: a long resource named
        // many times can't be scanned without end.
        if (!w.scanned(s)) return null;
        var t = std.mem.trim(u8, s, " \t\r\n");
        var rule: path.FillRule = .even_odd;
        if (t.len >= 2 and t[0] == 'F' and (t[1] == '0' or t[1] == '1')) {
            rule = if (t[1] == '1') .non_zero else .even_odd;
            t = t[2..];
        }
        var b: path.Builder = .init(w.a);
        svg.pathData(&b, t, w.segments_left) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // Refused for its length: what was read still spent, so a
                // resource named again and again can't be read each time.
                w.segments_left -|= b.segments.items.len;
                return null;
            },
        };
        w.segments_left -|= b.segments.items.len;
        return .{ .segments = b.segments.items, .fill = b.segments.items, .rule = rule };
    }

    /// A PathGeometry element: its Figures (abbreviated), or PathFigures
    /// with their segments; its Transform applied to the points.
    fn geometryNode(w: *Walker, g: u32) Error!?Geometry {
        const n = w.node(g);
        if (!std.mem.eql(u8, local(n.name), "PathGeometry")) return null;
        const rule: path.FillRule = if (std.mem.eql(u8, n.attr("FillRule") orelse "EvenOdd", "NonZero")) .non_zero else .even_odd;
        if (!w.scanned(n.attr("Transform") orelse "")) return null;
        const tr: Transform = matrix(n.attr("Transform") orelse "") orelse .identity;
        var b: path.Builder = .init(w.a);
        if (n.attr("Figures")) |f| {
            const got = try w.abbreviated(f) orelse return null;
            try b.segments.appendSlice(w.a, got.segments);
        }
        const charged = b.segments.items.len;
        // Each figure's first segment and whether it's filled.
        var figures: std.ArrayList(struct { start: usize, filled: bool }) = .empty;
        var unfilled = false;
        figs: for (n.kids) |fig| {
            if (!w.scanned(local(w.node(fig).name))) break;
            if (!std.mem.eql(u8, local(w.node(fig).name), "PathFigure")) continue;
            const fnode = w.node(fig);
            if (!w.scanned(fnode.attr("StartPoint") orelse "")) break;
            var sp: Numbers = .{ .s = fnode.attr("StartPoint") orelse continue };
            const start: Point = .{ .x = sp.next() orelse continue, .y = sp.next() orelse continue };
            // Every segment checked against what's left before it's made
            // (an arc is up to four cubics; the figure's close one more).
            if (b.segments.items.len - charged + 1 > w.segments_left) break;
            const filled = !std.mem.eql(u8, fnode.attr("IsFilled") orelse "true", "false");
            unfilled = unfilled or !filled;
            try figures.append(w.a, .{ .start = b.segments.items.len, .filled = filled });
            try b.moveTo(start);
            for (fnode.kids) |seg| {
                const sn = w.node(seg);
                const kind = local(sn.name);
                // Every attribute read charged as it's scanned, and the
                // element itself: a resource named again scans again.
                if (!w.scanned(kind) or !w.scanned(sn.attr("Points") orelse sn.attr("Point") orelse "") or !w.scanned(sn.attr("Size") orelse "")) break :figs;
                var pts: Numbers = .{ .s = sn.attr("Points") orelse sn.attr("Point") orelse "" };
                if (std.mem.eql(u8, kind, "PolyLineSegment")) {
                    while (pts.next()) |x| {
                        if (b.segments.items.len - charged + 1 > w.segments_left) break :figs;
                        try b.lineTo(.{ .x = x, .y = pts.next() orelse break });
                    }
                } else if (std.mem.eql(u8, kind, "PolyBezierSegment")) {
                    var p: [6]f32 = undefined;
                    while (pointsInto(&pts, &p)) {
                        if (b.segments.items.len - charged + 1 > w.segments_left) break :figs;
                        try b.cubicTo(.{ .x = p[0], .y = p[1] }, .{ .x = p[2], .y = p[3] }, .{ .x = p[4], .y = p[5] });
                    }
                } else if (std.mem.eql(u8, kind, "PolyQuadraticBezierSegment")) {
                    var p: [4]f32 = undefined;
                    while (pointsInto(&pts, &p)) {
                        if (b.segments.items.len - charged + 1 > w.segments_left) break :figs;
                        try b.quadTo(.{ .x = p[0], .y = p[1] }, .{ .x = p[2], .y = p[3] });
                    }
                } else if (std.mem.eql(u8, kind, "ArcSegment")) {
                    if (b.segments.items.len - charged + 4 > w.segments_left) break :figs;
                    var size: Numbers = .{ .s = sn.attr("Size") orelse continue };
                    const rx = size.next() orelse continue;
                    const ry = size.next() orelse continue;
                    const to: Point = .{ .x = pts.next() orelse continue, .y = pts.next() orelse continue };
                    try b.arcTo(rx, ry, number(sn.attr("RotationAngle")) orelse 0, std.mem.eql(u8, sn.attr("IsLargeArc") orelse "false", "true"), std.mem.eql(u8, sn.attr("SweepDirection") orelse "Counterclockwise", "Clockwise"), to);
                }
            }
            if (std.mem.eql(u8, fnode.attr("IsClosed") orelse "false", "true")) {
                if (b.segments.items.len - charged + 1 > w.segments_left) break;
                try b.close();
            }
        }
        if (!std.meta.eql(tr, Transform.identity)) for (b.segments.items) |*s| switch (s.*) {
            .move => |*p| p.* = tr.apply(p.*),
            .line => |*p| p.* = tr.apply(p.*),
            .quad => |*q| {
                q.c = tr.apply(q.c);
                q.to = tr.apply(q.to);
            },
            .cubic => |*c| {
                c.c1 = tr.apply(c.c1);
                c.c2 = tr.apply(c.c2);
                c.to = tr.apply(c.to);
            },
            .close => {},
        };
        w.segments_left -|= b.segments.items.len - charged;
        // Figures marked IsFilled="false" are stroked only (§ 11.2.1.1):
        // the fill keeps the others (and the Figures attribute's).
        var fill_segs = b.segments.items;
        if (unfilled) {
            var kept: std.ArrayList(path.Segment) = .empty;
            try kept.appendSlice(w.a, b.segments.items[0..charged]);
            for (figures.items, 0..) |f, k| {
                const end = if (k + 1 < figures.items.len) figures.items[k + 1].start else b.segments.items.len;
                if (f.filled) try kept.appendSlice(w.a, b.segments.items[f.start..end]);
            }
            fill_segs = kept.items;
        }
        return .{ .segments = b.segments.items, .fill = fill_segs, .rule = rule };
    }

    /// A brush attribute (a colour or `{StaticResource}`) or property
    /// element's brush; null for none.
    fn brushOf(w: *Walker, i: u32, comptime attr: []const u8, comptime prop: []const u8, t: Transform) Error!?Brush {
        if (w.node(i).attr(attr)) |s| {
            if (parseColor(s)) |c| return .{ .paint = .{ .solid = c } };
            if (w.resource(s)) |r| return try w.brushNode(r, t);
            return null;
        }
        if (w.child(i, prop)) |p| if (w.first(p)) |b| return try w.brushNode(b, t);
        return null;
    }

    /// A brush element, in the space of an element drawn through `t`;
    /// resolved once a page (it doesn't depend on `t`), so a brush named
    /// many times reads its stops and attributes once.
    fn brushNode(w: *Walker, b: u32, t: Transform) Error!?Brush {
        _ = t;
        const gop = try w.brushes.getOrPut(w.a, b);
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
            const got = try w.resolveBrush(b);
            // The map may have grown meanwhile (an opacity mask's image).
            w.brushes.getPtr(b).?.* = got;
            return got;
        }
        return gop.value_ptr.*;
    }

    fn resolveBrush(w: *Walker, b: u32) Error!?Brush {
        const n = w.node(b);
        const kind = local(n.name);
        const opacity = std.math.clamp(number(n.attr("Opacity")) orelse 1, 0, 1);
        const bt = matrix(n.attr("Transform") orelse "") orelse (if (w.child(b, std.mem.concat(w.a, u8, &.{ kind, ".Transform" }) catch return error.OutOfMemory)) |p| (if (w.first(p)) |m| matrixNode(w.node(m)) else null) else null) orelse Transform.identity;
        if (std.mem.eql(u8, kind, "SolidColorBrush")) {
            var c = parseColor(n.attr("Color") orelse return null) orelse return null;
            c.a = @intFromFloat(@round(@as(f32, @floatFromInt(c.a)) * opacity));
            return .{ .paint = .{ .solid = c } };
        }
        if (std.mem.eql(u8, kind, "LinearGradientBrush") or std.mem.eql(u8, kind, "RadialGradientBrush")) {
            const list = try w.stops(b, kind, opacity) orelse return null;
            const spread: path.Spread = blk: {
                const s = n.attr("SpreadMethod") orelse "Pad";
                break :blk if (std.mem.eql(u8, s, "Reflect")) .reflect else if (std.mem.eql(u8, s, "Repeat")) .repeat else .pad;
            };
            if (kind[0] == 'L') {
                var sp = shortNumbers(n.attr("StartPoint")) orelse return null;
                var ep = shortNumbers(n.attr("EndPoint")) orelse return null;
                const from: Point = .{ .x = sp.next() orelse return null, .y = sp.next() orelse return null };
                const to: Point = .{ .x = ep.next() orelse return null, .y = ep.next() orelse return null };
                return .{ .paint = .{ .linear = .{ .from = from, .to = to, .gradient = .{ .stops = list, .spread = spread, .transform = bt } } } };
            }
            var cp = shortNumbers(n.attr("Center")) orelse return null;
            const center: Point = .{ .x = cp.next() orelse return null, .y = cp.next() orelse return null };
            var op = shortNumbers(n.attr("GradientOrigin")) orelse cp;
            const origin: Point = .{ .x = op.next() orelse center.x, .y = op.next() orelse center.y };
            const rx = number(n.attr("RadiusX")) orelse return null;
            const ry = number(n.attr("RadiusY")) orelse return null;
            if (!(rx > 0 and ry > 0)) return null;
            // An ellipse: a circle of rx squashed about the centre.
            const squash: Transform = .{ .d = ry / rx, .f = center.y - center.y * ry / rx };
            return .{ .paint = .{ .radial = .{ .center = center, .radius = rx, .focus = origin, .gradient = .{ .stops = list, .spread = spread, .transform = squash.then(bt) } } } };
        }
        if (std.mem.eql(u8, kind, "ImageBrush")) {
            const img = try w.image(n.attr("ImageSource") orelse return null) orelse return null;
            var vb = shortNumbers(n.attr("Viewbox")) orelse return null;
            var vp = shortNumbers(n.attr("Viewport")) orelse return null;
            var box: [4]f32 = undefined;
            var port: [4]f32 = undefined;
            for (&box) |*v| v.* = vb.next() orelse return null;
            for (&port) |*v| v.* = vp.next() orelse return null;
            if (!(box[2] > 0 and box[3] > 0 and port[2] > 0 and port[3] > 0)) return null;
            // The image's pixels (96 dpi) through the viewbox into the
            // viewport: the unit square (row 0 at v = 1) to brush space.
            const sx = port[2] / box[2];
            const sy = port[3] / box[3];
            const iw: f32 = @floatFromInt(img.width);
            const ih: f32 = @floatFromInt(img.height);
            const unit_sq: Transform = .{ .a = iw * sx, .d = -ih * sy, .e = port[0] - box[0] * sx, .f = port[1] - box[1] * sy + ih * sy };
            return .{ .image = .{ .img = img, .transform = unit_sq.then(bt), .opacity = opacity } };
        }
        // ponytail: VisualBrush.
        return null;
    }

    fn stops(w: *Walker, b: u32, kind: []const u8, opacity: f32) Error!?[]const path.Stop {
        const prop = try std.mem.concat(w.a, u8, &.{ kind, ".GradientStops" });
        const holder = w.child(b, prop) orelse return null;
        var list: std.ArrayList(path.Stop) = .empty;
        for (w.node(holder).kids) |s| {
            const sn = w.node(s);
            // Every child charged, a stop taken or not: a gradient named
            // many times scans its list each time.
            if (!w.scanned(sn.name) or !w.scanned(sn.attr("Color") orelse "")) break;
            if (!std.mem.eql(u8, local(sn.name), "GradientStop")) continue;
            var c = parseColor(sn.attr("Color") orelse continue) orelse continue;
            c.a = @intFromFloat(@round(@as(f32, @floatFromInt(c.a)) * opacity));
            try list.append(w.a, .{ .offset = std.math.clamp(number(sn.attr("Offset")) orelse 0, 0, 1), .color = c });
            if (list.items.len == max_stops) break;
        }
        if (list.items.len == 0) return null;
        std.sort.insertion(path.Stop, list.items, {}, struct {
            fn lt(_: void, x: path.Stop, y: path.Stop) bool {
                return x.offset < y.offset;
            }
        }.lt);
        return list.items;
    }

    /// A part's bytes, at most `limit`, read within what the page may
    /// still inflate (`limits.max_scan` in all, each part's bytes charged
    /// whether it decodes or not, a refused one at its limit); null when
    /// it's missing, broken or past either.
    fn readPart(w: *Walker, a: Allocator, name: []const u8, limit: u64) Error!?[]u8 {
        // Each read a little, and an entry the larger of its stored and
        // inflated sizes before it's inflated; pieces once they're in.
        const fixed = 4096;
        if (w.reads_left < fixed) return null;
        w.reads_left -= fixed;
        // Pieces as an entry: each piece's sizes, summed, before any.
        const cost = w.pkg.archive.partCost(name, w.reads_left) orelse return null;
        if (cost > w.reads_left) {
            w.reads_left = 0;
            return null;
        }
        w.reads_left -= cost;
        return w.pkg.archive.part(a, name, limit) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    /// An image part, decoded once a page (PNG, JPEG, TIFF); null when it
    /// can't be (JPEG XR, broken, over the budget).
    fn image(w: *Walker, src: []const u8) Error!?Img {
        if (w.text_only) return null;
        const name = try resolve(w.a, w.dir, src);
        // Part names are ASCII case aside (OPC): one entry each.
        const gop = try w.images.getOrPut(w.a, try std.ascii.allocLowerString(w.a, name));
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
            const data = try w.readPart(w.pkg.gpa, name, w.pkg.opts.max_part) orelse return null;
            defer w.pkg.gpa.free(data);
            // Held to what the page's budget has left before decoding.
            const opts = @min(w.pkg.opts.max_pixels, (w.limits.max_decoded -| w.decoded) / 4);
            // Decoded aside, so a broken one's memory goes with it; kept
            // in the page's arena only once it's whole.
            const gpa = w.pkg.gpa;
            const img: ?png.Image = blk: {
                if (std.mem.startsWith(u8, data, "\x89PNG")) break :blk png.decode(gpa, data, .{ .max_pixels = opts }) catch |e| if (e == error.OutOfMemory) return e else null;
                if (std.mem.startsWith(u8, data, "\xff\xd8")) break :blk jpeg.decode(gpa, data, .{ .max_pixels = opts }) catch |e| if (e == error.OutOfMemory) return e else null;
                if (tiff.isTiff(data)) break :blk tiff.decode(gpa, data, .{ .max_pixels = opts }) catch |e| if (e == error.OutOfMemory) return e else null;
                break :blk null;
            };
            if (img) |m| {
                defer m.deinit(gpa);
                const cost = @as(u64, m.width) * m.height * 4;
                if (cost <= w.limits.max_decoded -| w.decoded) {
                    w.decoded += cost;
                    gop.value_ptr.* = .{ .width = m.width, .height = m.height, .pixels = try w.a.dupe(u32, m.pixels) };
                }
            }
        }
        // A copy: the map may grow under a brush holding it.
        return gop.value_ptr.*;
    }

    /// Fills `geo` (in an element's space, drawn through `t`) with `brush`.
    fn fill(w: *Walker, geo: Geometry, brush: ?Brush, t: Transform) Error!void {
        const b = brush orelse return;
        const to_page = t.then(w.root);
        switch (b) {
            .paint => |p| try w.add(.{ .shape = .{ .segments = geo.fill, .paint = p, .rule = geo.rule, .transform = to_page } }),
            .image => |im| {
                if (w.groups >= w.limits.max_groups or w.items.items.len + w.owed + 3 > w.limits.max_items) return;
                w.groups += 1;
                defer w.groups -= 1;
                const clip: path.Path = .{ .segments = geo.fill, .paint = .{ .solid = .{ .r = 0, .g = 0, .b = 0, .a = 255 } }, .rule = geo.rule, .transform = to_page };
                try w.put(.{ .group = .{ .box = boundsOf(geo.fill, to_page, w.page_box, 0), .clip = clip, .opacity = @intFromFloat(@round(im.opacity * 255)) } });
                try w.put(.{ .image = .{ .transform = im.transform.then(to_page), .width = im.img.width, .height = im.img.height, .pixels = im.img.pixels } });
                try w.put(.end_group);
            },
        }
    }

    fn pathElement(w: *Walker, i: u32, parent: Transform) Error!void {
        if (w.text_only) return;
        const n = w.node(i);
        const t = (try w.renderTransform(i, "Path.RenderTransform")).then(parent);
        const geo = (if (n.attr("Data")) |d| try w.geometryFrom(d) else if (w.child(i, "Path.Data")) |p| (if (w.first(p)) |g| try w.geometryNode(g) else null) else null) orelse return;
        if (geo.segments.len == 0) return;
        const width = number(n.attr("StrokeThickness")) orelse 1;
        const join: path.Join = blk: {
            const j = n.attr("StrokeLineJoin") orelse "Miter";
            break :blk if (std.mem.eql(u8, j, "Round")) .round else if (std.mem.eql(u8, j, "Bevel")) .bevel else .miter;
        };
        const miter = std.math.clamp(number(n.attr("StrokeMiterLimit")) orelse 10, 1, 1000);
        const has_stroke = n.attr("Stroke") != null or w.child(i, "Path.Stroke") != null;
        // The group holds the stroke too: half its width, past a corner a
        // miter's reach (a square cap's √2 at least), out from the line.
        const reach: f32 = if (has_stroke and width > 0) width / 2 * @max(if (join == .miter) miter else 1, std.math.sqrt2) else 0;
        const opened = try w.openGroup(i, "Path", t, boundsOf(geo.segments, t.then(w.root), w.page_box, reach));
        if (opened == .refused) return;
        try w.pathPaint(i, geo, t, width, join, miter);
        try w.closeGroup(opened);
    }

    /// A Path's fill and stroke, inside its group.
    fn pathPaint(w: *Walker, i: u32, geo: Geometry, t: Transform, width: f32, join: path.Join, miter: f32) Error!void {
        const n = w.node(i);
        try w.fill(geo, try w.brushOf(i, "Fill", "Path.Fill", t), t);
        const stroke = try w.brushOf(i, "Stroke", "Path.Stroke", t) orelse return;
        if (stroke != .paint) return; // ponytail: image strokes
        if (!(width > 0)) return;
        var dashes: []const f32 = &.{};
        if (n.attr("StrokeDashArray")) |s| {
            var list: std.ArrayList(f32) = .empty;
            var nums: Numbers = .{ .s = s };
            while (nums.next()) |v| {
                if (!(v >= 0) or list.items.len == 64) break;
                try list.append(w.a, v * width);
            }
            dashes = list.items;
        }
        const cap: path.Cap = blk: {
            const c = n.attr("StrokeStartLineCap") orelse "Flat";
            break :blk if (std.mem.eql(u8, c, "Round") or std.mem.eql(u8, c, "Triangle")) .round else if (std.mem.eql(u8, c, "Square")) .square else .butt;
        };
        try w.add(.{ .shape = .{ .segments = geo.segments, .paint = stroke.paint, .stroke = .{
            .width = width,
            .join = join,
            .cap = cap,
            .miter_limit = miter,
            .dashes = dashes,
            .dash_offset = (number(n.attr("StrokeDashOffset")) orelse 0) * width,
        }, .transform = t.then(w.root) } });
    }

    /// The font `uri` names (`#n` a collection's face), once a page;
    /// null when it can't be read.
    fn fontOf(w: *Walker, uri: []const u8) Error!?*const Font {
        const name = try resolve(w.a, w.dir, uri);
        const face: u32 = if (std.mem.indexOfScalar(u8, uri, '#')) |h| std.fmt.parseInt(u32, uri[h + 1 ..], 10) catch 0 else 0;
        // Keyed by part and face: a collection's faces are fonts apart.
        const key = try std.fmt.allocPrint(w.a, "{s}#{d}", .{ try std.ascii.allocLowerString(w.a, name), face });
        const gop = try w.fonts.getOrPut(w.a, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = null;
            // Read only within what the page's budget has left.
            const data = try w.readPart(w.a, name, @min(w.pkg.opts.max_part, w.limits.max_decoded -| w.decoded)) orelse return null;
            w.decoded += data.len;
            if (std.ascii.endsWithIgnoreCase(name, ".odttf")) deobfuscate(data, name) orelse return null;
            const font = Font.parseFace(data, face) catch return null;
            gop.value_ptr.* = .{ .font = font, .data = data };
        }
        return if (gop.value_ptr.*) |*f| &f.font else null;
    }

    fn glyphs(w: *Walker, i: u32, parent: Transform) Error!void {
        const n = w.node(i);
        const t = (try w.renderTransform(i, "Glyphs.RenderTransform")).then(parent);
        const font = try w.fontOf(n.attr("FontUri") orelse return) orelse return;
        const em = number(n.attr("FontRenderingEmSize")) orelse return;
        if (!(em > 0 and em < 1e5)) return;
        const ox = number(n.attr("OriginX")) orelse return;
        const oy = number(n.attr("OriginY")) orelse return;
        var text = n.attr("UnicodeString") orelse "";
        if (std.mem.startsWith(u8, text, "{}")) text = text[2..];
        // Text that isn't UTF-8 is none: the glyphs come from Indices alone.
        if (!std.unicode.utf8ValidateSlice(text)) text = "";
        const rtl = (std.fmt.parseInt(u8, n.attr("BidiLevel") orelse "0", 10) catch 0) % 2 == 1;
        const sim = n.attr("StyleSimulations") orelse "None";
        const italic = std.mem.indexOf(u8, sim, "Italic") != null;
        const bold = std.mem.indexOf(u8, sim, "Bold") != null;
        const upm: f32 = @floatFromInt(@max(1, font.units_per_em));
        const scale = em / upm;
        var b: path.Builder = .init(w.a);
        // Each character's start along the baseline, and the end.
        var carets: std.ArrayList(f32) = .empty;
        var x: f32 = 0;
        var it = Mapping.init(text, n.attr("Indices") orelse "");
        // Nothing left: no outline made at all. Carets only for text the
        // page will keep (`span`'s limits), so text past them costs none.
        var cut = w.segments_left == 0;
        const keep_text = text.len > 0 and text.len <= w.limits.max_text -| w.text_bytes and w.spans.items.len < w.limits.max_spans;
        while (it.next()) |g| {
            const glyph: u16 = g.index orelse font.glyphIndex(g.cp orelse break);
            const adv = if (g.advance) |a| a * em / 100 else @as(f32, @floatFromInt(font.hMetric(glyph).advance)) * scale;
            // Neither outline nor text to keep: the rest of the run is
            // nothing the page holds.
            if ((cut or w.text_only) and !keep_text) break;
            if (keep_text) for (0..g.cps) |_| try carets.append(w.a, x);
            const gx = (if (rtl) x - adv else x) + (g.u orelse 0) * em / 100;
            const gy = -(g.v orelse 0) * em / 100;
            if (!w.text_only and !cut) {
                // Font units (y up) into the element's space at the origin;
                // a glyph past what the page has left dropped whole, and
                // none drawn after it (the text still kept).
                const before = b.segments.items.len;
                var sink: Sink = .{ .b = &b, .limit = w.segments_left, .t = .{ .a = scale, .c = if (italic) scale * 0.364 else 0, .d = -scale, .e = ox + gx, .f = oy + gy } };
                font.outline(w.a, glyph, &sink) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
                if (sink.failed) return error.OutOfMemory;
                if (sink.out) {
                    b.segments.shrinkRetainingCapacity(before);
                    cut = true;
                }
            }
            x = if (rtl) x - adv else x + adv;
        }
        // A glyph that didn't fit spends what was left: no later Glyphs
        // outlines one to drop it again.
        w.segments_left = if (cut) 0 else w.segments_left -| b.segments.items.len;
        const fill_brush = try w.brushOf(i, "Fill", "Glyphs.Fill", t);
        if (!w.text_only and b.segments.items.len > 0) {
            const opened = try w.openGroup(i, "Glyphs", t, boundsOf(b.segments.items, t.then(w.root), w.page_box, if (bold) em / 48 else 0));
            if (opened != .refused) {
                const geo: Geometry = .{ .segments = b.segments.items, .fill = b.segments.items, .rule = .non_zero };
                try w.fill(geo, fill_brush, t);
                // Bold made up: the outline stroked too, an em/24 across.
                if (bold) if (fill_brush) |fb| if (fb == .paint) try w.add(.{ .shape = .{ .segments = geo.segments, .paint = fb.paint, .stroke = .{ .width = em / 24, .join = .round }, .transform = t.then(w.root) } });
                try w.closeGroup(opened);
            }
        }
        try w.span(text, carets.items, x, ox, oy, em, t);
    }

    /// The text a Glyphs element shows, as the PDF reader keeps it: its
    /// baseline in page space, each byte's caret.
    fn span(w: *Walker, text: []const u8, chars: []const f32, end: f32, ox: f32, oy: f32, em: f32, t: Transform) Error!void {
        if (text.len == 0 or w.spans.items.len >= w.limits.max_spans) return;
        if (text.len > w.limits.max_text -| w.text_bytes) return;
        w.text_bytes += text.len;
        const m = t.then(w.root);
        const o = m.apply(.{ .x = ox, .y = oy });
        const along = m.apply(.{ .x = ox + 1, .y = oy });
        const dx = along.x - o.x;
        const dy = along.y - o.y;
        const len = @sqrt(dx * dx + dy * dy);
        if (!(len > 0) or !std.math.isFinite(len)) return;
        // Bytes take their character's caret; past the characters mapped,
        // the end.
        const carets = try w.a.alloc(f32, text.len + 1);
        const ends = try w.a.alloc(f32, text.len);
        var k: usize = 0;
        var view = std.unicode.Utf8View.initUnchecked(text);
        var cps = view.iterator();
        var pos: usize = 0;
        while (cps.nextCodepointSlice()) |cs| : (k += 1) {
            const start = if (k < chars.len) chars[k] else end;
            const next = if (k + 1 < chars.len) chars[k + 1] else end;
            for (0..cs.len) |j| {
                carets[pos + j] = start * len;
                ends[pos + j] = next * len;
            }
            pos += cs.len;
        }
        carets[text.len] = end * len;
        const up = m.apply(.{ .x = ox, .y = oy - 1 });
        const ux = up.x - o.x;
        const uy = up.y - o.y;
        const ul = @sqrt(ux * ux + uy * uy);
        try w.spans.append(w.a, .{
            .text = try w.a.dupe(u8, text),
            .x = o.x,
            .y = o.y,
            .size = em * len,
            .width = @abs(end) * len,
            .carets = carets,
            .ends = ends,
            .dir = .{ .x = dx / len, .y = dy / len },
            .up = if (ul > 0) .{ .x = ux / ul, .y = uy / ul } else .{ .x = 0, .y = 1 },
        });
    }
};

/// A font outline's segments, each point through `t`, into a builder
/// holding at most `limit`; `out` once one more wouldn't fit, `failed`
/// once memory ran out (nothing more added after either). `full` tells
/// the font, so a composite stops decoding there.
const Sink = struct {
    b: *path.Builder,
    t: Transform,
    limit: usize,
    out: bool = false,
    failed: bool = false,

    pub fn full(s: *const Sink) bool {
        return s.out or s.failed;
    }
    fn room(s: *Sink) bool {
        if (s.out or s.failed) return false;
        if (s.b.segments.items.len >= s.limit) {
            s.out = true;
            return false;
        }
        return true;
    }
    pub fn moveTo(s: *Sink, p: Font.Point) void {
        if (s.room()) s.b.moveTo(s.t.apply(.{ .x = p.x, .y = p.y })) catch {
            s.failed = true;
        };
    }
    pub fn lineTo(s: *Sink, p: Font.Point) void {
        if (s.room()) s.b.lineTo(s.t.apply(.{ .x = p.x, .y = p.y })) catch {
            s.failed = true;
        };
    }
    pub fn quadTo(s: *Sink, c: Font.Point, p: Font.Point) void {
        if (s.room()) s.b.quadTo(s.t.apply(.{ .x = c.x, .y = c.y }), s.t.apply(.{ .x = p.x, .y = p.y })) catch {
            s.failed = true;
        };
    }
    pub fn close(s: *Sink) void {
        if (s.room()) s.b.close() catch {
            s.failed = true;
        };
    }
};

/// Glyphs' UnicodeString and Indices taken together (§ 12.1.3): each
/// glyph its index, advance and offsets where given, and the characters
/// its cluster holds.
const Mapping = struct {
    text: std.unicode.Utf8Iterator,
    indices: std.mem.SplitIterator(u8, .scalar),
    more: bool,
    /// Glyphs left in the current cluster after this one.
    cluster_glyphs: usize = 0,

    /// `chars`: the cluster's length in UTF-16 code units, as Indices
    /// counts; `cps`: the code points it took from the text.
    const Glyph = struct { cp: ?u21, index: ?u16, advance: ?f32, u: ?f32, v: ?f32, chars: usize, cps: usize = 0 };

    fn init(text: []const u8, indices: []const u8) Mapping {
        const valid = std.unicode.utf8ValidateSlice(text);
        return .{
            .text = (std.unicode.Utf8View.initUnchecked(if (valid) text else "")).iterator(),
            .indices = std.mem.splitScalar(u8, indices, ';'),
            .more = indices.len > 0,
        };
    }

    fn next(m: *Mapping) ?Glyph {
        const entry: ?[]const u8 = if (m.more) m.indices.next() else null;
        var g: Glyph = .{ .cp = null, .index = null, .advance = null, .u = null, .v = null, .chars = 1 };
        var e = entry orelse "";
        if (std.mem.startsWith(u8, e, "(")) {
            // (chars:glyphs)
            const close = std.mem.indexOfScalar(u8, e, ')') orelse return null;
            var f = std.mem.splitScalar(u8, e[1..close], ':');
            g.chars = std.fmt.parseInt(usize, f.next() orelse "1", 10) catch 1;
            m.cluster_glyphs = (std.fmt.parseInt(usize, f.next() orelse "1", 10) catch 1) -| 1;
            g.chars = @min(g.chars, 64);
            e = e[close + 1 ..];
        } else if (m.cluster_glyphs > 0) {
            m.cluster_glyphs -= 1;
            g.chars = 0;
        }
        var fields = std.mem.splitScalar(u8, e, ',');
        const idx = std.mem.trim(u8, fields.next() orelse "", " ");
        if (idx.len > 0) g.index = std.fmt.parseInt(u16, idx, 10) catch null;
        g.advance = number(fields.next());
        g.u = number(fields.next());
        g.v = number(fields.next());
        if (g.chars > 0) {
            // Code points taken until their UTF-16 units make the count:
            // a character past U+FFFF is two.
            var units: usize = 0;
            while (units < g.chars) {
                const cp = m.text.nextCodepoint() orelse break;
                if (g.cps == 0) g.cp = cp;
                g.cps += 1;
                units += if (cp > 0xffff) 2 else 1;
            }
        }
        if (g.cp == null and g.index == null) return null;
        if (g.cp == null) g.chars = 0;
        return g;
    }
};

/// An `.odttf`'s first 32 bytes XORed with the GUID its name holds (the
/// 32 hex digits of its last segment, read as GUID bytes from the last):
/// § 9.1.7.3. Null when the name holds no GUID.
fn deobfuscate(data: []u8, name: []const u8) ?void {
    const base = name[(std.mem.lastIndexOfScalar(u8, name, '/') orelse 0)..];
    var hex: [32]u8 = undefined;
    var k: usize = 0;
    for (base) |c| {
        if (c == '.') break;
        if (std.ascii.isHex(c)) {
            if (k == 32) return null;
            hex[k] = c;
            k += 1;
        }
    }
    if (k != 32 or data.len < 32) return null;
    var key: [16]u8 = undefined;
    for (0..16) |j| key[15 - j] = std.fmt.parseInt(u8, hex[2 * j ..][0..2], 16) catch return null;
    for (data[0..32], 0..) |*b, j| b.* ^= key[j % 16];
}

/// A quadrilateral's outline.
fn quadSegments(a: Allocator, p: [4]Point) Error![]const path.Segment {
    const s = try a.alloc(path.Segment, 5);
    s[0] = .{ .move = p[0] };
    for (p[1..], s[1..4]) |q, *x| x.* = .{ .line = q };
    s[4] = .close;
    return s;
}

/// The box holding `segments` through `t` (control points too), grown by
/// `reach` (a length in the segments' space: a stroke's), within the page.
fn boundsOf(segments: []const path.Segment, t: Transform, page: content.Box, reach: f32) content.Box {
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    const grow = struct {
        fn by(p: Point, b: *[4]f32) void {
            if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return;
            b[0] = @min(b[0], p.x);
            b[1] = @min(b[1], p.y);
            b[2] = @max(b[2], p.x);
            b[3] = @max(b[3], p.y);
        }
    }.by;
    var b = [4]f32{ x0, y0, x1, y1 };
    for (segments) |s| switch (s) {
        .move, .line => |p| grow(t.apply(p), &b),
        .quad => |q| {
            grow(t.apply(q.c), &b);
            grow(t.apply(q.to), &b);
        },
        .cubic => |c| {
            grow(t.apply(c.c1), &b);
            grow(t.apply(c.c2), &b);
            grow(t.apply(c.to), &b);
        },
        .close => {},
    };
    // `reach` through `t` at its most: the larger of its columns' lengths
    // bounds it within √2.
    const stretch = @max(@sqrt(t.a * t.a + t.b * t.b), @sqrt(t.c * t.c + t.d * t.d)) * std.math.sqrt2;
    const pad = if (std.math.isFinite(reach * stretch)) reach * stretch else 0;
    x0 = @max(b[0] - pad, page.x);
    y0 = @max(b[1] - pad, page.y);
    x1 = @min(b[2] + pad, page.x + page.w);
    y1 = @min(b[3] + pad, page.y + page.h);
    if (!(x1 > x0 and y1 > y0)) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

const testing = std.testing;
const pdf = @import("../pdf/pdf.zig");
const software = @import("../../render/software.zig");
const Bitmap = @import("../../render/Bitmap.zig");
const Rasterizer = @import("../../render/Rasterizer.zig");
const GlyphCache = @import("../../font/GlyphCache.zig");
const test_font = @import("../../font/test_font.zig");

/// Page `i` of `file` drawn at a pixel an XPS unit (`w` × `h`), its pixels
/// (0xAARRGGBB, opaque on white paper).
fn rendered(file: []const u8, i: usize, w: u32, h: u32) ![]u32 {
    const gpa = testing.allocator;
    var d = try pdf.Document.openXps(gpa, file, .{});
    defer d.deinit();
    var p = try d.page(gpa, i);
    defer p.deinit();
    var list: DrawList = .{};
    defer list.deinit(gpa);
    try p.draw(.{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h) }, Sink2{ .list = &list });
    const px = try gpa.alloc(u32, w * h);
    @memset(px, 0xff000000);
    var b: Bitmap = .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w };
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cache = GlyphCache.init(gpa, 1 << 16);
    defer cache.deinit();
    try software.render(gpa, list.commands.items, &b, &r, &cache);
    return px;
}

const Sink2 = struct {
    list: *DrawList,
    pub fn draw(s: Sink2, c: DrawList.Command) !void {
        try s.list.add(testing.allocator, c);
    }
};

/// The channels of `px` at (`x`, `y`) of a `w`-wide picture: r, g, b.
fn at(px: []const u32, w: u32, x: u32, y: u32) [3]u8 {
    const v = px[y * w + x];
    return .{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v) };
}

fn near(got: [3]u8, want: [3]u8, tol: u8) !void {
    for (got, want) |g, wv| if (@max(g, wv) - @min(g, wv) > tol) {
        std.debug.print("got {any}, want {any}\n", .{ got, want });
        return error.TestUnexpectedResult;
    };
}

test "xps (#979): shapes: fills, a stroke, a translucent canvas moved, a clip, a resource's brush, a linear gradient over PathGeometry" {
    const gpa = testing.allocator;
    const file = @embedFile("../testdata/xps/shapes.xps");
    var d = try pdf.Document.openXps(gpa, file, .{});
    defer d.deinit();
    try testing.expectEqual(@as(usize, 1), d.pageCount());
    try testing.expectEqual(pdf.Size{ .w = 150, .h = 75 }, d.pageSize(0));
    const px = try rendered(file, 0, 200, 100);
    defer gpa.free(px);
    try near(at(px, 200, 35, 25), .{ 255, 0, 0 }, 0);
    try near(at(px, 200, 50, 60), .{ 0, 0, 255 }, 0);
    try near(at(px, 200, 5, 5), .{ 255, 255, 255 }, 0);
    // Green at half over white, blended in linear light.
    const g = at(px, 200, 120, 25);
    try testing.expect(g[1] == 255 and g[0] > 150 and g[0] < 200 and g[0] == g[2]);
    try near(at(px, 200, 160, 25), .{ 0, 0, 0 }, 0);
    try near(at(px, 200, 185, 25), .{ 255, 255, 255 }, 0); // clipped away
    try near(at(px, 200, 20, 80), .{ 0, 128, 128 }, 0);
    // The gradient: black at its start, white at its end, grey between.
    try testing.expect(at(px, 200, 101, 70)[0] < 16);
    try testing.expect(at(px, 200, 178, 70)[0] > 240);
    const mid = at(px, 200, 140, 70)[0];
    try testing.expect(mid > 60 and mid < 200);
}

test "xps (#979): text: an embedded font plain and obfuscated, advances from the font and Indices, the text kept" {
    const gpa = testing.allocator;
    const file = @embedFile("../testdata/xps/text.xps");
    const px = try rendered(file, 0, 200, 100);
    defer gpa.free(px);
    // "H" at 20 em from (10, 30): its box 11..21 across, 16..30 down.
    try near(at(px, 200, 16, 23), .{ 0, 0, 0 }, 0);
    try near(at(px, 200, 8, 23), .{ 255, 255, 255 }, 0);
    // "i" after it: 12 on, its stem 24..26.
    try near(at(px, 200, 25, 25), .{ 0, 0, 0 }, 0);
    try near(at(px, 200, 23, 25), .{ 255, 255, 255 }, 32);
    // The obfuscated font at 40: "i" 14..18 across, 60..80 down; "H"
    // after the i's 300 units (12), its box 24..44.
    try near(at(px, 200, 16, 70), .{ 0, 0, 255 }, 0);
    try near(at(px, 200, 30, 65), .{ 0, 0, 255 }, 0);
    var d = try pdf.Document.openXps(gpa, file, .{});
    defer d.deinit();
    const text = try d.textOf(gpa, 0);
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "HiH") != null);
    try testing.expect(std.mem.indexOf(u8, text, "iH") != null);
}

test "xps (#979): an ImageBrush's PNG through its viewbox into its viewport, clipped by its path" {
    const gpa = testing.allocator;
    const px = try rendered(@embedFile("../testdata/xps/image.xps"), 0, 120, 80);
    defer gpa.free(px);
    try near(at(px, 120, 30, 40), .{ 255, 0, 0 }, 8);
    try near(at(px, 120, 90, 40), .{ 0, 0, 255 }, 8);
    try near(at(px, 120, 10, 10), .{ 255, 255, 255 }, 0);
    try near(at(px, 120, 110, 70), .{ 255, 255, 255 }, 0);
}

test "xps (#979): OpenXPS, two documents, three pages in order; a sequence naming itself refused" {
    const gpa = testing.allocator;
    const file = @embedFile("../testdata/xps/oxps.oxps");
    var d = try pdf.Document.openXps(gpa, file, .{});
    defer d.deinit();
    try testing.expectEqual(@as(usize, 3), d.pageCount());
    for ([_][3]u8{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 } }, 0..) |c, i| {
        const px = try rendered(file, i, 50, 50);
        defer gpa.free(px);
        try near(at(px, 50, 25, 25), c, 0);
    }
    try testing.expectError(error.Malformed, pdf.Document.openXps(gpa, @embedFile("../testdata/xps/cycle.xps"), .{}));
    try testing.expect(isXps(file) and !isXps(@embedFile("../testdata/zip/plain.zip")));
}

/// Opens `file` and reads every page and its text: what a viewer does.
fn readAll(gpa: Allocator, file: []const u8) !void {
    var d = try pdf.Document.openXps(gpa, file, .{});
    defer d.deinit();
    for (0..d.pageCount()) |i| {
        var p = try d.page(gpa, i);
        defer p.deinit();
        var list: DrawList = .{};
        defer list.deinit(gpa);
        try p.draw(.{ .x = 0, .y = 0, .w = 64, .h = 64 }, CountSink{});
        const t = try d.textOf(gpa, i);
        gpa.free(t);
    }
}

const CountSink = struct {
    pub fn draw(_: CountSink, _: DrawList.Command) !void {}
};

test "xps (#979): every prefix, byte flips and out of memory: an error or pages, never a panic or a leak" {
    const gpa = testing.allocator;
    const files = [_][]const u8{
        @embedFile("../testdata/xps/shapes.xps"),
        @embedFile("../testdata/xps/text.xps"),
        @embedFile("../testdata/xps/image.xps"),
        @embedFile("../testdata/xps/oxps.oxps"),
    };
    for (files) |file| {
        var n: usize = 0;
        while (n < file.len) : (n += 7) readAll(gpa, file[0..n]) catch {};
        const copy = try gpa.dupe(u8, file);
        defer gpa.free(copy);
        var rng: std.Random.DefaultPrng = .init(979);
        for (0..400) |_| {
            const at_byte = rng.random().uintLessThan(usize, copy.len);
            const old = copy[at_byte];
            copy[at_byte] ^= @as(u8, 1) << rng.random().int(u3);
            readAll(gpa, copy) catch {};
            copy[at_byte] = old;
        }
        var no_resize: std.testing.FailingAllocator = .init(gpa, .{ .resize_fail_index = 0 });
        try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
            fn run(a: Allocator, f: []const u8) !void {
                readAll(a, f) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        }.run, .{file});
    }
}

test "xps (#979): part names resolved, colours, matrices, glyph indices, a GUID's key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("/Documents/1/Pages/1.fpage", try resolve(a, "/Documents/1/", "Pages/1.fpage"));
    try testing.expectEqualStrings("/r/x.png", try resolve(a, "/Documents/1/Pages/", "../../../../r/./x.png#frag"));
    try testing.expectError(error.Malformed, resolve(a, "/", "#only"));
    try testing.expectEqual(Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 0x80 }, parseColor("#80112233").?);
    try testing.expectEqual(Color{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 255 }, parseColor(" #112233 ").?);
    try testing.expectEqual(Color{ .r = 255, .g = 188, .b = 0, .a = 128 }, parseColor("sc#0.5,1,0.5,0").?);
    try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 255, .a = 255 }, parseColor("sc#0,0,1").?);
    try testing.expect(parseColor("#12345") == null and parseColor("sc#1") == null and parseColor("red") == null);
    try testing.expectEqual(Transform{ .a = 1, .b = 2, .c = 3, .d = 4, .e = 5, .f = 6 }, matrix("1,2 3, 4,5,6").?);
    try testing.expect(matrix("1,2,3") == null and matrix("1,2,3,4,5,nan") == null);
    var m = Mapping.init("abc", "(2:1)7,50;;9,,1,2");
    const g0 = m.next().?;
    try testing.expect(g0.chars == 2 and g0.index.? == 7 and g0.advance.? == 50 and g0.cp.? == 'a');
    const g1 = m.next().?;
    try testing.expect(g1.chars == 1 and g1.index == null and g1.cp.? == 'c');
    const g2 = m.next().?;
    try testing.expect(g2.chars == 0 and g2.index.? == 9 and g2.u.? == 1 and g2.v.? == 2);
    try testing.expect(m.next() == null);
    var data: [40]u8 = @splat(0);
    deobfuscate(&data, "/Resources/0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0.odttf").?;
    try testing.expectEqual(@as(u8, 0xf0), data[0]);
    try testing.expectEqual(@as(u8, 0x0b), data[15]);
    try testing.expectEqual(@as(u8, 0xf0), data[16]);
    try testing.expectEqual(@as(u8, 0), data[32]);
    try testing.expect(deobfuscate(&data, "/font.odttf") == null);
}

/// An XPS package of one page, `page` the FixedPage's insides (200 × 100),
/// with text.xps' plain font at /f.ttf: stored entries.
fn testPackage(gpa: Allocator, page: []const u8) ![]u8 {
    return testPackageWith(gpa, page, "");
}

/// `testPackage` with `extra` at /x.png too.
fn testPackageWith(gpa: Allocator, page: []const u8, extra: []const u8) ![]u8 {
    var fixture = try zip.Archive.open(gpa, @embedFile("../testdata/xps/text.xps"), .{});
    defer fixture.deinit(gpa);
    const font = (try fixture.part(gpa, "/Resources/Fonts/font.ttf", 1 << 20)).?;
    defer gpa.free(font);
    // A page starting with a UTF-16 byte order mark is the part as it is.
    const page_xml = if (std.mem.startsWith(u8, page, "\xff\xfe")) try gpa.dupe(u8, page) else try std.mem.concat(gpa, u8, &.{ "<FixedPage xmlns=\"" ++ "http://schemas.microsoft.com/xps/2005/06" ++ "\" Width=\"200\" Height=\"100\">", page, "</FixedPage>" });
    defer gpa.free(page_xml);
    const parts = [_][2][]const u8{
        .{ "_rels/.rels", "<Relationships><Relationship Type=\"" ++ fixed_types[0] ++ "\" Target=\"/s.fdseq\"/></Relationships>" },
        .{ "s.fdseq", "<FixedDocumentSequence><DocumentReference Source=\"d.fdoc\"/></FixedDocumentSequence>" },
        .{ "d.fdoc", "<FixedDocument><PageContent Source=\"p.fpage\"/></FixedDocument>" },
        .{ "p.fpage", page_xml },
        .{ "f.ttf", font },
        .{ "x.png", extra },
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var dir: std.ArrayList(u8) = .empty;
    defer dir.deinit(gpa);
    for (parts) |p| {
        const crc = std.hash.Crc32.hash(p[1]);
        var h: [46]u8 = @splat(0);
        std.mem.writeInt(u32, h[0..4], 0x02014b50, .little);
        std.mem.writeInt(u16, h[6..8], 20, .little);
        std.mem.writeInt(u32, h[16..20], crc, .little);
        std.mem.writeInt(u32, h[20..24], @intCast(p[1].len), .little);
        std.mem.writeInt(u32, h[24..28], @intCast(p[1].len), .little);
        std.mem.writeInt(u16, h[28..30], @intCast(p[0].len), .little);
        std.mem.writeInt(u32, h[42..46], @intCast(out.items.len), .little);
        try dir.appendSlice(gpa, &h);
        try dir.appendSlice(gpa, p[0]);
        var l: [30]u8 = @splat(0);
        std.mem.writeInt(u32, l[0..4], 0x04034b50, .little);
        std.mem.writeInt(u16, l[4..6], 20, .little);
        @memcpy(l[14..26], h[16..28]);
        std.mem.writeInt(u16, l[26..28], @intCast(p[0].len), .little);
        try out.appendSlice(gpa, &l);
        try out.appendSlice(gpa, p[0]);
        try out.appendSlice(gpa, p[1]);
    }
    var e: [22]u8 = @splat(0);
    std.mem.writeInt(u32, e[0..4], 0x06054b50, .little);
    std.mem.writeInt(u16, e[8..10], parts.len, .little);
    std.mem.writeInt(u16, e[10..12], parts.len, .little);
    std.mem.writeInt(u32, e[12..16], @intCast(dir.items.len), .little);
    std.mem.writeInt(u32, e[16..20], @intCast(out.items.len), .little);
    try out.appendSlice(gpa, dir.items);
    try out.appendSlice(gpa, &e);
    return out.toOwnedSlice(gpa);
}

/// `page` drawn at a pixel a unit.
fn renderedPage(page: []const u8) ![]u32 {
    const file = try testPackage(testing.allocator, page);
    defer testing.allocator.free(file);
    return rendered(file, 0, 200, 100);
}

test "xps (#979): fill rules: abbreviated syntax even-odd unless F1, PathGeometry's FillRule" {
    const gpa = testing.allocator;
    const rings = "M10,10 L40,10 L40,40 L10,40 Z M20,20 L30,20 L30,30 L20,30 Z";
    const px = try renderedPage("<Path Fill=\"#FF000000\" Data=\"" ++ rings ++ "\"/>" ++
        "<Path Fill=\"#FF000000\" RenderTransform=\"1,0,0,1,50,0\" Data=\"F1 " ++ rings ++ "\"/>" ++
        "<Path Fill=\"#FF000000\" RenderTransform=\"1,0,0,1,100,0\"><Path.Data><PathGeometry FillRule=\"NonZero\" Figures=\"" ++ rings ++ "\"/></Path.Data></Path>" ++
        "<Path Fill=\"#FF000000\" RenderTransform=\"1,0,0,1,150,0\"><Path.Data><PathGeometry Figures=\"F1 " ++ rings ++ "\"/></Path.Data></Path>");
    defer gpa.free(px);
    for ([_]u32{ 25, 75, 125, 175 }, [_]u8{ 255, 0, 0, 255 }) |x, want| {
        try near(at(px, 200, x, 25), .{ want, want, want }, 0);
        try near(at(px, 200, x - 12, 15), .{ 0, 0, 0 }, 0);
    }
}

test "xps (#979): Indices advances, a cluster of two glyphs for one character, bold simulated, the text cap" {
    const gpa = testing.allocator;
    {
        // The first H advanced 2 em (40) rather than the font's.
        const px = try renderedPage("<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"10\" OriginY=\"30\" UnicodeString=\"HH\" Indices=\",200\" Fill=\"#FF000000\"/>");
        defer gpa.free(px);
        try near(at(px, 200, 55, 23), .{ 0, 0, 0 }, 0);
        try near(at(px, 200, 27, 23), .{ 255, 255, 255 }, 0);
    }
    {
        // Bold made up: H's right edge (36.4 at 48 em) widened a pixel.
        const page = "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"48\" OriginX=\"10\" OriginY=\"80\" UnicodeString=\"H\" Fill=\"#FF000000\"";
        const plain = try renderedPage(page ++ "/>");
        defer gpa.free(plain);
        const bold = try renderedPage(page ++ " StyleSimulations=\"BoldSimulation\"/>");
        defer gpa.free(bold);
        try testing.expect(at(plain, 200, 36, 60)[0] > 100);
        try testing.expect(at(bold, 200, 36, 60)[0] < 40);
    }
    // H's character two glyphs (H and i), the second H after both.
    const file = try testPackage(gpa, "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"10\" OriginY=\"30\" UnicodeString=\"HH\" Indices=\"(1:2)1;2;1\" Fill=\"#FF000000\"/>");
    defer gpa.free(file);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    {
        var p = try Package.open(gpa, file, .{});
        defer p.deinit();
        const c = try p.page(arena.allocator(), 0, true);
        try testing.expectEqual(@as(usize, 1), c.spans.len);
        const carets = c.spans[0].carets;
        try testing.expect(carets[1] > carets[2] - carets[1]);
        try testing.expectEqual(@as(usize, 0), c.items.len);
    }
    {
        var p = try Package.open(gpa, file, .{ .limits = .{ .max_text = 1 } });
        defer p.deinit();
        try testing.expectEqual(@as(usize, 0), (try p.page(arena.allocator(), 0, true)).spans.len);
    }
}

test "xps (#979): a clip and a translucent canvas, a resource found by its key among others" {
    const gpa = testing.allocator;
    const px = try renderedPage(
        \\<FixedPage.Resources><ResourceDictionary><SolidColorBrush x:Key="a" Color="#FF00FF00"/><SolidColorBrush x:Key="b" Color="#FF0000FF"/></ResourceDictionary></FixedPage.Resources>
        \\<Canvas Clip="M0,0 L50,0 L50,100 L0,100 Z"><Path Fill="#FFFF0000" Data="M0,0 L100,0 L100,50 L0,50 Z"/></Canvas>
        \\<Canvas Opacity="0"><Path Fill="#FF000000" Data="M100,0 L200,0 L200,50 L100,50 Z"/></Canvas>
        \\<Path Fill="{StaticResource b}" Data="M0,60 L50,60 L50,100 L0,100 Z"/>
    );
    defer gpa.free(px);
    try near(at(px, 200, 25, 25), .{ 255, 0, 0 }, 0);
    try near(at(px, 200, 75, 25), .{ 255, 255, 255 }, 0);
    try near(at(px, 200, 150, 25), .{ 255, 255, 255 }, 0);
    try near(at(px, 200, 25, 80), .{ 0, 0, 255 }, 0);
}

test "xps (#979): italic simulated leans right: H's top 30 units up moved 0.364 × 30 on" {
    const gpa = testing.allocator;
    const page = "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"48\" OriginX=\"10\" OriginY=\"80\" UnicodeString=\"H\" Fill=\"#FF000000\"";
    const plain = try renderedPage(page ++ "/>");
    defer gpa.free(plain);
    const italic = try renderedPage(page ++ " StyleSimulations=\"ItalicSimulation\"/>");
    defer gpa.free(italic);
    try near(at(plain, 200, 13, 50), .{ 0, 0, 0 }, 0);
    try near(at(plain, 200, 40, 50), .{ 255, 255, 255 }, 0);
    try near(at(italic, 200, 13, 50), .{ 255, 255, 255 }, 0);
    try near(at(italic, 200, 40, 50), .{ 0, 0, 0 }, 0);
}

test "xps (#979): an odd BidiLevel lays glyphs out leftwards from the origin" {
    const gpa = testing.allocator;
    const px = try renderedPage("<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"100\" OriginY=\"30\" BidiLevel=\"1\" UnicodeString=\"HH\" Fill=\"#FF000000\"/>");
    defer gpa.free(px);
    try near(at(px, 200, 95, 23), .{ 0, 0, 0 }, 0);
    try near(at(px, 200, 105, 23), .{ 255, 255, 255 }, 0);
}

test "xps (#979): what's past the page's budget never decoded first: an image refused at its header" {
    const gpa = testing.allocator;
    const side = 512;
    const pixels = try gpa.alloc(u32, side * side);
    defer gpa.free(pixels);
    @memset(pixels, 0xffff0000);
    const png_file = try @import("../../render/png.zig").encode(gpa, .{ .pixels = pixels, .width = side, .height = side, .stride = side });
    defer gpa.free(png_file);
    const file = try testPackageWith(gpa,
        \\<Path Data="M0,0 L100,0 L100,100 L0,100 Z"><Path.Fill><ImageBrush ImageSource="/x.png" Viewbox="0,0,512,512" Viewport="0,0,100,100" ViewboxUnits="Absolute" ViewportUnits="Absolute"/></Path.Fill></Path>
    , png_file);
    defer gpa.free(file);
    var counting: @import("../../core/stats.zig").Counting = .{ .child = gpa };
    var p = try Package.open(gpa, file, .{ .limits = .{ .max_decoded = 4096 } });
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    for (c.items) |it| try testing.expect(it != .image);
    try testing.expect(counting.peak < 256 << 10);
}

test "xps (#979 review): UnicodeString not UTF-8, a PathGeometry naming itself, a page's segments in all, groups balanced when items run out" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const file = try testPackage(gpa, "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"10\" OriginY=\"30\" UnicodeString=\"H\xff\xf0\" Indices=\"1;1;1\" Fill=\"#FF000000\"/>");
        defer gpa.free(file);
        var p = try Package.open(gpa, file, .{});
        defer p.deinit();
        _ = try p.page(a, 0, false);
    }
    {
        const file = try testPackage(gpa,
            \\<FixedPage.Resources><ResourceDictionary><PathGeometry x:Key="g" Figures="{StaticResource g}"/></ResourceDictionary></FixedPage.Resources>
            \\<Path Fill="#FF000000" Data="{StaticResource g}"/>
        );
        defer gpa.free(file);
        var p = try Package.open(gpa, file, .{});
        defer p.deinit();
        _ = try p.page(a, 0, false);
    }
    {
        var markup: std.ArrayList(u8) = .empty;
        defer markup.deinit(gpa);
        for (0..50) |_| try markup.appendSlice(gpa, "<Path Fill=\"#FF000000\" Data=\"M0,0 L1,0 L1,1 L0,1 L0,2 L1,2 L1,3 L0,3 L0,4 Z\"/>");
        const file = try testPackage(gpa, markup.items);
        defer gpa.free(file);
        var p = try Package.open(gpa, file, .{ .limits = .{ .max_segments = 100 } });
        defer p.deinit();
        const c = try p.page(a, 0, false);
        var total: usize = 0;
        for (c.items) |it| if (it == .shape) {
            total += it.shape.segments.len;
        };
        try testing.expect(total > 0 and total <= 100);
    }
    {
        var markup: std.ArrayList(u8) = .empty;
        defer markup.deinit(gpa);
        for (0..3) |_| try markup.appendSlice(gpa, "<Canvas Opacity=\"0.5\">");
        for (0..20) |_| try markup.appendSlice(gpa, "<Path Fill=\"#FF000000\" Data=\"M0,0 L1,0 L1,1 Z\"/>");
        for (0..3) |_| try markup.appendSlice(gpa, "</Canvas>");
        const file = try testPackage(gpa, markup.items);
        defer gpa.free(file);
        for (1..12) |max| {
            var p = try Package.open(gpa, file, .{ .limits = .{ .max_items = max } });
            defer p.deinit();
            const c = try p.page(a, 0, false);
            var depth: isize = 0;
            for (c.items) |it| switch (it) {
                .group => depth += 1,
                .end_group => depth -= 1,
                else => {},
            };
            try testing.expectEqual(@as(isize, 0), depth);
            try testing.expect(c.items.len <= max);
        }
    }
}

test "xps (#979 review): the parts read at open held to max_open" {
    const gpa = testing.allocator;
    const file = try testPackage(gpa, "<Path Fill=\"#FF000000\" Data=\"M0,0 L1,0 L1,1 Z\"/>");
    defer gpa.free(file);
    try testing.expectError(error.TooLarge, Package.open(gpa, file, .{ .max_open = 64 }));
    var p = try Package.open(gpa, file, .{});
    p.deinit();
}

test "xps (#979 review): geometry refused for its length still spends the page's segments: one long resource named many times" {
    const gpa = testing.allocator;
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    try markup.appendSlice(gpa, "<FixedPage.Resources><ResourceDictionary><PathGeometry x:Key=\"g\" Figures=\"M0,0");
    for (0..6000) |_| try markup.appendSlice(gpa, " L1,1");
    try markup.appendSlice(gpa, "\"/></ResourceDictionary></FixedPage.Resources>");
    for (0..200) |_| try markup.appendSlice(gpa, "<Path Fill=\"#FF000000\" Data=\"{StaticResource g}\"/>");
    const file = try testPackage(gpa, markup.items);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{ .limits = .{ .max_segments = 10_000 } });
    defer p.deinit();
    var counting: @import("../../core/stats.zig").Counting = .{ .child = gpa };
    var arena: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    var shapes: usize = 0;
    for (c.items) |it| shapes += @intFromBool(it == .shape);
    try testing.expectEqual(@as(usize, 1), shapes);
    try testing.expect(counting.peak < 4 << 20);
}

test "xps (#979 review): brushes keep their image whole while other images are decoded after them" {
    const gpa = testing.allocator;
    const pixels = try gpa.alloc(u32, 4 * 3);
    defer gpa.free(pixels);
    @memset(pixels, 0xffff0000);
    const png_file = try @import("../../render/png.zig").encode(gpa, .{ .pixels = pixels, .width = 4, .height = 3, .stride = 4 });
    defer gpa.free(png_file);
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    // The same part under names that differ in case: an entry each.
    const names = [_][]const u8{ "/x.png", "/X.png", "/x.Png", "/x.pNg", "/x.pnG", "/X.PNG", "/x.PNG", "/X.Png", "/X.pNg", "/X.pnG", "/x.PNg", "/x.pNG" };
    for (names[0..10]) |n| try markup.print(gpa, "<Path Data=\"M0,0 L10,0 L10,10 Z\"><Path.Fill><ImageBrush ImageSource=\"{s}\" Viewbox=\"0,0,4,3\" Viewport=\"0,0,10,10\" ViewboxUnits=\"Absolute\" ViewportUnits=\"Absolute\"/></Path.Fill></Path>", .{n});
    try markup.print(gpa, "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"10\" OriginY=\"30\" UnicodeString=\"H\"><Glyphs.Fill><ImageBrush ImageSource=\"{s}\" Viewbox=\"0,0,4,3\" Viewport=\"0,0,10,10\" ViewboxUnits=\"Absolute\" ViewportUnits=\"Absolute\"/></Glyphs.Fill><Glyphs.OpacityMask><ImageBrush ImageSource=\"{s}\" Viewbox=\"0,0,4,3\" Viewport=\"0,0,10,10\" ViewboxUnits=\"Absolute\" ViewportUnits=\"Absolute\"/></Glyphs.OpacityMask></Glyphs>", .{ names[10], names[11] });
    const file = try testPackageWith(gpa, markup.items, png_file);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{});
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    var images: usize = 0;
    for (c.items) |it| if (it == .image) {
        images += 1;
        try testing.expectEqual(@as(u32, 4), it.image.width);
        try testing.expectEqual(@as(u32, 3), it.image.height);
    };
    try testing.expect(images >= 11);
}

/// An allocator whose allocation number `fail_at` fails, and only it;
/// nothing grows in place, so every growth is an allocation counted.
const OnceFailing = struct {
    child: Allocator,
    fail_at: usize,
    count: usize = 0,
    failed: bool = false,

    fn allocator(o: *OnceFailing) Allocator {
        return .{ .ptr = o, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        defer o.count += 1;
        if (o.count == o.fail_at) {
            o.failed = true;
            return null;
        }
        return o.child.rawAlloc(len, al, ra);
    }
    fn resize(_: *anyopaque, m: []u8, _: std.mem.Alignment, n: usize, _: usize) bool {
        return n <= m.len;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const o: *OnceFailing = @ptrCast(@alignCast(ctx));
        o.child.rawFree(m, al, ra);
    }
};

/// The page's groups opened and closed in turn, and its shape segments.
fn checkPage(c: Content) !usize {
    var depth: isize = 0;
    var segs: usize = 0;
    for (c.items) |it| switch (it) {
        .group => depth += 1,
        .end_group => {
            depth -= 1;
            try testing.expect(depth >= 0);
        },
        .shape => |sh| segs += sh.segments.len,
        else => {},
    };
    try testing.expectEqual(@as(isize, 0), depth);
    return segs;
}

test "xps (#979 review 2): out of memory anywhere in a page fails it: never a page with a group left open or a glyph missing" {
    const gpa = testing.allocator;
    const file = try testPackage(gpa,
        \\<Canvas Opacity="0.5"><Canvas Opacity="0.5"><Path Fill="#FF000000" Stroke="#FF00FF00" Data="M0,0 L10,0 L10,10 Z" Opacity="0.5"/>
        \\<Glyphs FontUri="/f.ttf" FontRenderingEmSize="20" OriginX="10" OriginY="30" UnicodeString="HH" Fill="#FF000000" Opacity="0.5"/></Canvas></Canvas>
    );
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{});
    defer p.deinit();
    var whole_arena: std.heap.ArenaAllocator = .init(gpa);
    defer whole_arena.deinit();
    const whole = try p.page(whole_arena.allocator(), 0, false);
    const whole_segs = try checkPage(whole);
    // Each allocation failed alone in turn (the ones after it given):
    // an error swallowed would leave a page that came through short.
    var k: usize = 0;
    while (true) : (k += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var once: OnceFailing = .{ .child = arena.allocator(), .fail_at = k };
        const c = p.page(once.allocator(), 0, false) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        if (!once.failed) break;
        // A page that came through is the whole page.
        try testing.expectEqual(whole.items.len, c.items.len);
        try testing.expectEqual(whole_segs, try checkPage(c));
    }
}

test "xps (#979 review 2): an opacity mask's rectangle charged to the page's segments, and covering the page in the element's space" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const masked =
        \\<Canvas RenderTransform="1,0,0,1,100,0"><Canvas.OpacityMask><SolidColorBrush Color="#FFFFFFFF"/></Canvas.OpacityMask>
        \\<Path Fill="#FFFF0000" Data="M-80,20 L-40,20 L-40,60 L-80,60 Z"/></Canvas>
    ;
    const file = try testPackage(gpa, masked);
    defer gpa.free(file);
    {
        // Four segments left can't hold the mask's five: no mask group.
        var p = try Package.open(gpa, file, .{ .limits = .{ .max_segments = 4 } });
        defer p.deinit();
        const c = try p.page(arena.allocator(), 0, false);
        for (c.items) |it| if (it == .group) try testing.expect(it.group.mask == .none);
        try testing.expect(try checkPage(c) <= 4);
    }
    // The child at x = 20..60 shows through a white mask.
    const px = try rendered(file, 0, 200, 100);
    defer gpa.free(px);
    try near(at(px, 200, 40, 40), .{ 255, 0, 0 }, 8);
}

test "xps (#979 review 2): a PolyLineSegment held to the page's segments point by point; IsFilled=\"false\" figures stroked, not filled" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    {
        var markup: std.ArrayList(u8) = .empty;
        defer markup.deinit(gpa);
        try markup.appendSlice(gpa, "<Path Fill=\"#FF000000\"><Path.Data><PathGeometry><PathFigure StartPoint=\"0,0\"><PolyLineSegment Points=\"");
        for (0..1000) |_| try markup.appendSlice(gpa, "1,1 ");
        try markup.appendSlice(gpa, "\"/></PathFigure></PathGeometry></Path.Data></Path>");
        const file = try testPackage(gpa, markup.items);
        defer gpa.free(file);
        var p = try Package.open(gpa, file, .{ .limits = .{ .max_segments = 100 } });
        defer p.deinit();
        const c = try p.page(arena.allocator(), 0, false);
        try testing.expect(try checkPage(c) <= 100);
    }
    const file = try testPackage(gpa,
        \\<Path Fill="#FFFF0000" Stroke="#FF000000" StrokeThickness="2"><Path.Data><PathGeometry>
        \\<PathFigure StartPoint="20,20" IsClosed="true" IsFilled="false"><PolyLineSegment Points="80,20 80,80 20,80"/></PathFigure>
        \\<PathFigure StartPoint="120,20" IsClosed="true"><PolyLineSegment Points="180,20 180,80 120,80"/></PathFigure>
        \\</PathGeometry></Path.Data></Path>
    );
    defer gpa.free(file);
    const px = try rendered(file, 0, 200, 100);
    defer gpa.free(px);
    try near(at(px, 200, 50, 50), .{ 255, 255, 255 }, 8);
    try near(at(px, 200, 150, 50), .{ 255, 0, 0 }, 8);
    try near(at(px, 200, 50, 20), .{ 0, 0, 0 }, 40);
}

test "xps (#979 review 2): a translucent stroked line keeps its stroke inside its group" {
    const gpa = testing.allocator;
    const file = try testPackage(gpa,
        \\<Path Stroke="#FF000000" StrokeThickness="10" Opacity="0.5" Data="M20,50 L180,50"/>
    );
    defer gpa.free(file);
    const px = try rendered(file, 0, 200, 100);
    defer gpa.free(px);
    try near(at(px, 200, 100, 48), .{ 187, 187, 187 }, 16);
}

test "xps (#979 review 2): a collection's faces read apart" {
    const gpa = testing.allocator;
    var one: test_font.TestFont = .{};
    defer one.deinit();
    var none: test_font.TestFont = .{ .no_outlines = true };
    defer none.deinit();
    const ttc = try test_font.collection(&.{ try one.build(false), try none.build(false) });
    defer gpa.free(ttc);
    const file = try testPackageWith(gpa,
        \\<Glyphs FontUri="/x.png#0" FontRenderingEmSize="20" OriginX="10" OriginY="30" Indices="1" Fill="#FF000000"/>
        \\<Glyphs FontUri="/x.png#1" FontRenderingEmSize="20" OriginX="10" OriginY="60" Indices="1" Fill="#FF000000"/>
    , ttc);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{});
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    var shapes: usize = 0;
    for (c.items) |it| shapes += @intFromBool(it == .shape);
    try testing.expectEqual(@as(usize, 1), shapes);
}

test "xps (#979 review 2): a glyph past the page's segments dropped whole; cluster counts in UTF-16 units" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const file = try testPackage(gpa, "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"10\" OriginY=\"30\" UnicodeString=\"H\" Fill=\"#FF000000\"/>");
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{ .limits = .{ .max_segments = 1 } });
    defer p.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    try testing.expectEqual(@as(usize, 0), try checkPage(c));
    try testing.expectEqual(@as(usize, 1), c.spans.len);
    var m = Mapping.init("\u{1F600}A", "(2:1)1;2");
    const g0 = m.next().?;
    try testing.expect(g0.cp.? == 0x1F600 and g0.cps == 1);
    const g1 = m.next().?;
    try testing.expect(g1.cp.? == 'A' and g1.cps == 1);
}

test "xps (#979 review 2): UTF-16 XML parts read; unpaired surrogates refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.Malformed, toUtf8(gpa, @constCast("\xff\xfe\x00\xd8"), 1 << 20));
    try testing.expectError(error.TooLarge, toUtf8(gpa, @constCast("\xff\xfea\x00b\x00"), 1));
    const be = try toUtf8(gpa, @constCast("\xfe\xff\x00a\xd8\x3d\xde\x00"), 1 << 20);
    defer gpa.free(be);
    try testing.expectEqualStrings("a\u{1F600}", be);
    // A whole package whose page is UTF-16LE.
    const page = "<FixedPage xmlns=\"http://schemas.microsoft.com/xps/2005/06\" Width=\"200\" Height=\"100\"><Path Fill=\"#FF000000\" Data=\"M0,0 L1,0 L1,1 Z\"/></FixedPage>";
    var utf16: std.ArrayList(u8) = .empty;
    defer utf16.deinit(gpa);
    try utf16.appendSlice(gpa, "\xff\xfe");
    for (page) |ch| try utf16.appendSlice(gpa, &.{ ch, 0 });
    const file = try testPackage(gpa, utf16.items);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{});
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    try testing.expectEqual(@as(usize, 1), c.items.len);
}

test "xps (#979 review 2): geometry scanned and parts read within the page's budgets, however often named" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    {
        var markup: std.ArrayList(u8) = .empty;
        defer markup.deinit(gpa);
        try markup.appendSlice(gpa, "<FixedPage.Resources><ResourceDictionary><PathGeometry x:Key=\"g\" Figures=\"");
        try markup.appendNTimes(gpa, ' ', 100_000);
        try markup.appendSlice(gpa, "M0,0 L1,0 L1,1 Z\"/></ResourceDictionary></FixedPage.Resources>");
        for (0..100) |_| try markup.appendSlice(gpa, "<Path Fill=\"#FF000000\" Data=\"{StaticResource g}\"/>");
        const file = try testPackage(gpa, markup.items);
        defer gpa.free(file);
        var p = try Package.open(gpa, file, .{ .limits = .{ .max_scan = 250_000 } });
        defer p.deinit();
        const c = try p.page(arena.allocator(), 0, false);
        var shapes: usize = 0;
        for (c.items) |it| shapes += @intFromBool(it == .shape);
        try testing.expectEqual(@as(usize, 2), shapes);
    }
    const pixels = try gpa.alloc(u32, 64 * 64);
    defer gpa.free(pixels);
    @memset(pixels, 0xffff0000);
    const png_file = try @import("../../render/png.zig").encode(gpa, .{ .pixels = pixels, .width = 64, .height = 64, .stride = 64 });
    defer gpa.free(png_file);
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    for ([_][]const u8{ "/x.png", "/X.png", "/x.Png", "/x.pNg" }) |n| try markup.print(gpa, "<Path Data=\"M0,0 L10,0 L10,10 Z\"><Path.Fill><ImageBrush ImageSource=\"{s}\" Viewbox=\"0,0,64,64\" Viewport=\"0,0,10,10\" ViewboxUnits=\"Absolute\" ViewportUnits=\"Absolute\"/></Path.Fill></Path>", .{n});
    const file = try testPackageWith(gpa, markup.items, png_file);
    defer gpa.free(file);
    // One part under four names: read once (names are case aside), and
    // not at all when the page can't read it.
    for ([_]struct { scan: usize, want: usize }{ .{ .scan = png_file.len + 8192, .want = 4 }, .{ .scan = png_file.len, .want = 0 } }) |case| {
        var p = try Package.open(gpa, file, .{ .limits = .{ .max_scan = case.scan } });
        defer p.deinit();
        const c = try p.page(arena.allocator(), 0, false);
        var images: usize = 0;
        for (c.items) |it| images += @intFromBool(it == .image);
        try testing.expectEqual(case.want, images);
    }
}

test "xps (#979 review 3): PathFigure attributes scanned within the page's budget however often named" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    try markup.appendSlice(gpa, "<FixedPage.Resources><ResourceDictionary><PathGeometry x:Key=\"g\"><PathFigure StartPoint=\"0,0\"><PolyLineSegment Points=\"");
    try markup.appendNTimes(gpa, ' ', 100_000);
    try markup.appendSlice(gpa, "1,0 1,1\"/></PathFigure></PathGeometry></ResourceDictionary></FixedPage.Resources>");
    for (0..100) |_| try markup.appendSlice(gpa, "<Path Fill=\"#FF000000\"><Path.Data><StaticResourceHolder/></Path.Data></Path>");
    const page = try std.mem.replaceOwned(u8, gpa, markup.items, "<Path.Data><StaticResourceHolder/></Path.Data></Path>", "</Path>");
    defer gpa.free(page);
    const refs = try std.mem.replaceOwned(u8, gpa, page, "<Path Fill=\"#FF000000\"></Path>", "<Path Fill=\"#FF000000\" Data=\"{StaticResource g}\"/>");
    defer gpa.free(refs);
    const file = try testPackage(gpa, refs);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{ .limits = .{ .max_scan = 250_000 } });
    defer p.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    var shapes: usize = 0;
    for (c.items) |it| shapes += @intFromBool(it == .shape);
    // Two read whole, a third cut where the budget ran out.
    try testing.expect(shapes >= 2 and shapes <= 3);
}

test "xps (#979 review 3): a glyph that didn't fit spends the page's segments; an image drawn many times mirrored shares one copy; a broken image's memory goes" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    {
        var counts: [2]usize = undefined;
        for ([_][]const u8{ "H", "i" }, &counts) |ch, *n| {
            const one = try testPackage(gpa, try std.fmt.allocPrint(arena.allocator(), "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"10\" OriginY=\"30\" UnicodeString=\"{s}\" Fill=\"#FF000000\"/>", .{ch}));
            defer gpa.free(one);
            var p1 = try Package.open(gpa, one, .{});
            defer p1.deinit();
            n.* = try checkPage(try p1.page(arena.allocator(), 0, false));
        }
        // The larger glyph twice, then the smaller in another element:
        // room for one of each, the second large one dropped, and the
        // small one after it not drawn either.
        const big_first = counts[0] > counts[1];
        const big: []const u8 = if (big_first) "H" else "i";
        const small: []const u8 = if (big_first) "i" else "H";
        const h = @max(counts[0], counts[1]);
        try testing.expect(counts[0] != counts[1]);
        const file = try testPackage(gpa, try std.fmt.allocPrint(arena.allocator(),
            \\<Glyphs FontUri="/f.ttf" FontRenderingEmSize="20" OriginX="10" OriginY="30" UnicodeString="{s}{s}" Fill="#FF000000"/>
            \\<Glyphs FontUri="/f.ttf" FontRenderingEmSize="20" OriginX="10" OriginY="60" UnicodeString="{s}" Fill="#FF000000"/>
        , .{ big, big, small }));
        defer gpa.free(file);
        var p = try Package.open(gpa, file, .{ .limits = .{ .max_segments = counts[0] + counts[1] } });
        defer p.deinit();
        const c = try p.page(arena.allocator(), 0, false);
        try testing.expectEqual(h, try checkPage(c));
    }
    const side = 256;
    const pixels = try gpa.alloc(u32, side * side);
    defer gpa.free(pixels);
    @memset(pixels, 0xffff0000);
    const png_file = try @import("../../render/png.zig").encode(gpa, .{ .pixels = pixels, .width = side, .height = side, .stride = side });
    defer gpa.free(png_file);
    {
        var markup: std.ArrayList(u8) = .empty;
        defer markup.deinit(gpa);
        for (0..200) |_| try markup.appendSlice(gpa, "<Path Data=\"M0,0 L10,0 L10,10 Z\"><Path.Fill><ImageBrush ImageSource=\"/x.png\" Viewbox=\"0,0,256,256\" Viewport=\"0,0,10,10\" ViewboxUnits=\"Absolute\" ViewportUnits=\"Absolute\" Transform=\"-1,0,0,1,10,0\"/></Path.Fill></Path>");
        const file = try testPackageWith(gpa, markup.items, png_file);
        defer gpa.free(file);
        var d = try pdf.Document.openXps(gpa, file, .{});
        defer d.deinit();
        var counting: @import("../../core/stats.zig").Counting = .{ .child = gpa };
        var pg = try d.page(counting.allocator(), 0);
        defer pg.deinit();
        try testing.expect(counting.peak < 4 << 20);
    }
    {
        // A PNG cut short: decoded aside and dropped, nothing kept.
        const file = try testPackageWith(gpa, "<Path Data=\"M0,0 L10,0 L10,10 Z\"><Path.Fill><ImageBrush ImageSource=\"/x.png\" Viewbox=\"0,0,256,256\" Viewport=\"0,0,10,10\" ViewboxUnits=\"Absolute\" ViewportUnits=\"Absolute\"/></Path.Fill></Path>", png_file[0 .. png_file.len / 2]);
        defer gpa.free(file);
        var p = try Package.open(gpa, file, .{});
        defer p.deinit();
        var counting: @import("../../core/stats.zig").Counting = .{ .child = gpa };
        var page_arena: std.heap.ArenaAllocator = .init(counting.allocator());
        defer page_arena.deinit();
        _ = try p.page(page_arena.allocator(), 0, false);
        try testing.expect(counting.in_use < 128 << 10);
    }
}

test "xps (#979 review 2): through pdf.Document: the image pixel limit forwarded, a mirrored image's pixels drawn mirrored" {
    const gpa = testing.allocator;
    const pixels = [_]u32{ 0xffff0000, 0xff0000ff };
    const png_file = try @import("../../render/png.zig").encode(gpa, .{ .pixels = @constCast(&pixels), .width = 2, .height = 1, .stride = 2 });
    defer gpa.free(png_file);
    const file = try testPackageWith(gpa,
        \\<Path Data="M0,0 L200,0 L200,100 L0,100 Z"><Path.Fill><ImageBrush ImageSource="/x.png" Viewbox="0,0,2,1" Viewport="0,0,200,100" ViewboxUnits="Absolute" ViewportUnits="Absolute" Transform="-1,0,0,1,200,0"/></Path.Fill></Path>
    , png_file);
    defer gpa.free(file);
    {
        var d = try pdf.Document.openXps(gpa, file, .{ .limits = .{ .image = .{ .max_pixels = 1 } } });
        defer d.deinit();
        var p = try d.page(gpa, 0);
        defer p.deinit();
        for (p.items) |it| try testing.expect(it != .image);
    }
    const px = try rendered(file, 0, 200, 100);
    defer gpa.free(px);
    try near(at(px, 200, 10, 50), .{ 0, 0, 255 }, 8);
    try near(at(px, 200, 190, 50), .{ 255, 0, 0 }, 8);
}

test "xps (#979 review 4): numbers past their length read as none; a PathGeometry's Transform charged before it's read" {
    try testing.expectEqual(@as(?f32, 1.5), number("1.5"));
    var long: [max_number + 1]u8 = @splat(' ');
    long[0] = '1';
    try testing.expect(number(&long) == null);
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    try markup.appendSlice(gpa, "<FixedPage.Resources><ResourceDictionary><PathGeometry x:Key=\"g\" Figures=\"M0,0 L1,0 L1,1 Z\" Transform=\"1,0,0,1,0,0");
    try markup.appendNTimes(gpa, ' ', 100_000);
    try markup.appendSlice(gpa, "\"/></ResourceDictionary></FixedPage.Resources>");
    for (0..100) |_| try markup.appendSlice(gpa, "<Path Fill=\"#FF000000\" Data=\"{StaticResource g}\"/>");
    const file = try testPackage(gpa, markup.items);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{ .limits = .{ .max_scan = 250_000 } });
    defer p.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    var shapes: usize = 0;
    for (c.items) |it| shapes += @intFromBool(it == .shape);
    try testing.expect(shapes <= 2);
}

test "xps (#979 review 5): matrices, colours, points and boxes past their length read as none; each piece of a part costs" {
    var long: [max_short + 1]u8 = @splat(' ');
    @memcpy(long[0..11], "1,0,0,1,0,0");
    try testing.expect(matrix(long[0..11]) != null);
    try testing.expect(matrix(&long) == null);
    @memset(&long, ' ');
    @memcpy(long[0..9], "#FF000000");
    try testing.expect(parseColor(long[0..9]) != null);
    try testing.expect(parseColor(&long) == null);
    try testing.expect(shortNumbers(&long) == null);
    try testing.expect(shortNumbers("0,0,1,1") != null);
    const gpa = testing.allocator;
    var a = try zip.Archive.open(gpa, @embedFile("../testdata/zip/pieces.zip"), .{});
    defer a.deinit(gpa);
    try testing.expect(a.partCost("/Documents/1/Pages/1.fpage", std.math.maxInt(u64)).? >= 2 * zip.piece_cost);
}

test "xps (#979 review 6): a gradient's stops charged to the page's scan, taken or not, and read once a page however often named" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    try markup.appendSlice(gpa, "<FixedPage.Resources><ResourceDictionary><LinearGradientBrush x:Key=\"b\" StartPoint=\"0,0\" EndPoint=\"1,0\"><LinearGradientBrush.GradientStops>");
    for (0..2000) |_| try markup.appendSlice(gpa, "<GradientStop Color=\"bad\" Offset=\"0\"/>");
    try markup.appendSlice(gpa, "<GradientStop Color=\"#FF000000\" Offset=\"0\"/></LinearGradientBrush.GradientStops></LinearGradientBrush></ResourceDictionary></FixedPage.Resources>");
    for (0..20) |_| try markup.appendSlice(gpa, "<Path Fill=\"{StaticResource b}\" Data=\"M0,0 L1,0 L1,1 Z\"/>");
    const file = try testPackage(gpa, markup.items);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{ .limits = .{ .max_scan = 100_000 } });
    defer p.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    var shapes: usize = 0;
    for (c.items) |it| shapes += @intFromBool(it == .shape);
    // Read once a page: the budget holds one read of the list, and every
    // path named the brush.
    try testing.expectEqual(@as(usize, 20), shapes);
}

test "xps (#979 review 7): a UTF-16 part of an odd length refused; carets only for text the page keeps" {
    const gpa = testing.allocator;
    try testing.expectError(error.Malformed, toUtf8(gpa, @constCast("\xff\xfea\x00b"), 1 << 20));
    // Text past the page's text limit, outlines out: no carets made.
    var markup: std.ArrayList(u8) = .empty;
    defer markup.deinit(gpa);
    try markup.appendSlice(gpa, "<Glyphs FontUri=\"/f.ttf\" FontRenderingEmSize=\"20\" OriginX=\"10\" OriginY=\"30\" Fill=\"#FF000000\" UnicodeString=\"");
    try markup.appendNTimes(gpa, 'H', 200_000);
    try markup.appendSlice(gpa, "\"/>");
    const file = try testPackage(gpa, markup.items);
    defer gpa.free(file);
    var p = try Package.open(gpa, file, .{ .limits = .{ .max_segments = 100, .max_text = 1000 } });
    defer p.deinit();
    var counting: @import("../../core/stats.zig").Counting = .{ .child = gpa };
    var arena: std.heap.ArenaAllocator = .init(counting.allocator());
    defer arena.deinit();
    const c = try p.page(arena.allocator(), 0, false);
    try testing.expectEqual(@as(usize, 0), c.spans.len);
    try testing.expect(counting.peak < 256 << 10);
}

test "xps (#979 review 7): through pdf.Document: two mirrors of one image kept apart; an image that can't be turned in budget left out" {
    const gpa = testing.allocator;
    // Red, blue over green, white.
    const pixels = [_]u32{ 0xffff0000, 0xff0000ff, 0xff00ff00, 0xffffffff };
    const png_file = try @import("../../render/png.zig").encode(gpa, .{ .pixels = @constCast(&pixels), .width = 2, .height = 2, .stride = 2 });
    defer gpa.free(png_file);
    // Mirrored left to right, then top to bottom, through the same
    // pixels: each its own copy; then sheared, drawn as stored.
    const file = try testPackageWith(gpa,
        \\<Path Data="M0,0 L100,0 L100,100 L0,100 Z"><Path.Fill><ImageBrush ImageSource="/x.png" Viewbox="0,0,2,2" Viewport="0,0,100,100" ViewboxUnits="Absolute" ViewportUnits="Absolute" Transform="-1,0,0,1,100,0"/></Path.Fill></Path>
        \\<Path Data="M100,0 L200,0 L200,100 L100,100 Z"><Path.Fill><ImageBrush ImageSource="/x.png" Viewbox="0,0,2,2" Viewport="0,0,100,100" ViewboxUnits="Absolute" ViewportUnits="Absolute" Transform="1,0,0,-1,0,100"/></Path.Fill></Path>
        \\<Path Data="M0,0 L100,0 L100,100 L0,100 Z"><Path.Fill><ImageBrush ImageSource="/x.png" Viewbox="0,0,2,2" Viewport="0,0,100,100" ViewboxUnits="Absolute" ViewportUnits="Absolute" Transform="-1,0.2,0,1,100,0"/></Path.Fill></Path>
    , png_file);
    defer gpa.free(file);
    {
        var d = try pdf.Document.openXps(gpa, file, .{});
        defer d.deinit();
        var pg = try d.page(gpa, 0);
        defer pg.deinit();
        var got: [3][]const u32 = undefined;
        var k: usize = 0;
        for (pg.items) |it| if (it == .image) {
            got[k] = it.image.pixels;
            k += 1;
        };
        try testing.expectEqual(@as(usize, 3), k);
        try testing.expectEqual(@as(u32, 0xff0000ff), got[0][0]);
        try testing.expectEqual(@as(u32, 0xff00ff00), got[1][0]);
        try testing.expectEqual(@as(u32, 0xffff0000), got[2][0]);
    }
    {
        // A budget the decode fits and no copy does: the mirrored
        // images kept as stored, drawn through their transforms.
        var d = try pdf.Document.openXps(gpa, file, .{ .limits = .{ .max_decoded = 4 * 4 } });
        defer d.deinit();
        var pg = try d.page(gpa, 0);
        defer pg.deinit();
        var unturned: usize = 0;
        for (pg.items) |it| if (it == .image) {
            try testing.expectEqual(@as(u32, 0xffff0000), it.image.pixels[0]);
            unturned += @intFromBool(!it.image.oriented);
        };
        try testing.expectEqual(@as(usize, 2), unturned);
    }
    // Drawn so, the left-to-right mirror still shows blue at the left.
    var d = try pdf.Document.openXps(gpa, file, .{ .limits = .{ .max_decoded = 4 * 4 } });
    defer d.deinit();
    var pg = try d.page(gpa, 0);
    defer pg.deinit();
    var list: DrawList = .{};
    defer list.deinit(gpa);
    try pg.draw(.{ .x = 0, .y = 0, .w = 200, .h = 100 }, Sink2{ .list = &list });
    const px = try gpa.alloc(u32, 200 * 100);
    defer gpa.free(px);
    @memset(px, 0xff000000);
    var b: Bitmap = .{ .pixels = px, .width = 200, .height = 100, .stride = 200 };
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cache = GlyphCache.init(gpa, 1 << 16);
    defer cache.deinit();
    try software.render(gpa, list.commands.items, &b, &r, &cache);
    try near(at(px, 200, 10, 10), .{ 0, 0, 255 }, 24);
}
