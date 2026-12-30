//! A preview of whatever file an app is given (#884): the viewer for
//! what it turned out to be, picked from the decoded media. A still or
//! animated image in an `imageView`, an SVG in the same view drawn sharp
//! at any zoom, a PDF in a `pdfView`. Anything `zui.media` can't read is
//! a quiet empty state: "Can't Preview This File", its type and size
//! when the app knows them, an icon. Never an error dialog.
//!
//!     var pv: zui.widgets.Preview = .init(gpa);
//!     defer pv.deinit();
//!     _ = try zui.widgets.preview(f, @src(), rect, f.asset("open-file"), &pv, .{ .label = "report.pdf" });
//!
//! One Tab stop. Its node says what's shown ("Image, 1920 × 1080",
//! "PDF, 12 pages", "XPS, 3 pages"). An asset reloaded in place (the file changed on
//! disk) shows its new contents. An image or SVG of the same size keeps
//! its zoom and place; a PDF keeps its zoom.
//!
//! Spec: https://developer.gnome.org/hig/patterns/feedback/placeholders.html

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Store = @import("../core/store.zig").Store;
const Assets = @import("../core/Assets.zig");
const Media = @import("../media/load.zig").Media;
const image_view = @import("image_view.zig");
const pdf_view = @import("pdf_view.zig");
const icon = @import("icon.zig");
const label = @import("label.zig");
const progress = @import("progress.zig");
const common = @import("common.zig");
const lucide = @import("../icons/lucide.zig");
const measure = @import("../text/measure.zig");
const Id = @import("../core/id.zig").Id;

/// A preview's state, the app's: the PDF view it made, and what it last
/// showed (so a reload of the same size keeps the zoom).
pub const Preview = struct {
    gpa: std.mem.Allocator,
    pdf: ?pdf_view.PdfView = null,
    /// The size last shown and a count of changes to it: an image view's
    /// state is keyed by it, so a new size starts fitted.
    size: Media.Size = .{ .w = 0, .h = 0 },
    generation: u64 = 0,
    /// The widget last built for it: the focus follows to the next.
    shown: Id = .none,

    pub fn init(gpa: std.mem.Allocator) Preview {
        return .{ .gpa = gpa };
    }

    /// Frees the PDF view's pages.
    pub fn deinit(p: *Preview) void {
        if (p.pdf) |*v| v.deinit();
        p.pdf = null;
    }
};

/// How a preview is built.
pub const Options = struct {
    /// What it shows (the file's name), for the semantic tree.
    label: []const u8 = "",
    /// Tells apart previews built by the same call.
    key: u64 = 0,
    /// The file's size in bytes and its type in words ("ZIP archive"),
    /// when the app knows them: shown by the empty state.
    file_size: ?u64 = null,
    file_type: []const u8 = "",
};

/// What a preview showed.
pub const Result = struct {
    pub const Shown = enum { loading, image, animation, vector, document, video, nothing };
    shown: Shown = .nothing,
};

/// A preview of `what` (an asset as `Frame.asset` gives it) over `rect`.
pub fn preview(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, what: Assets.Asset, p: *Preview, opts: Options) Error!Result {
    // A PDF view goes the first frame something else shows: its document
    // may go with what replaced it.
    if (what != .ready or what.ready.value != .document) try release(p, f);
    switch (what) {
        .loading => {
            const id = f.id(src, opts.key);
            keep(f, p, id);
            const i = try f.interact(id, rect, .{ .focus = true });
            try f.describe(.{ .id = id, .role = .image, .label = if (opts.label.len > 0) opts.label else "Loading", .bounds = rect, .busy = true });
            const d = @min(@round(24 * f.scale), @min(rect.w, rect.h));
            try progress.spinner(f, .{ .x = @round(rect.x + (rect.w - d) / 2), .y = @round(rect.y + (rect.h - d) / 2), .w = d, .h = d }, .{ .label = "Loading" });
            if (i.focused) try common.focusRing(f, rect, 0);
            return .{ .shown = .loading };
        },
        .failed => {
            try nothing(f, src, rect, p, opts);
            return .{ .shown = .nothing };
        },
        // A sound has nothing to look at: the empty state, its kind in words (#815).
        .ready => |m| if (m.value == .sound) {
            try nothing(f, src, rect, p, opts);
            return .{ .shown = .nothing };
        } else return shown(f, src, rect, m, p, opts),
    }
}

fn shown(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, m: *const Media, p: *Preview, opts: Options) Error!Result {
    if (m.value == .document) {
        const doc: *@TypeOf(m.value.document) = @constCast(&m.value.document);
        // Made again for another document (a reload lands in place: told
        // by its id), the zoom kept.
        if (p.pdf) |*v| if (v.doc != doc or v.source != m.id) {
            const zoom = v.zoom;
            if (v.drawnIn(f.serial)) return error.PreviewShared;
            v.deinit();
            p.pdf = pdf_view.PdfView.init(p.gpa, doc);
            p.pdf.?.zoom = zoom;
        };
        if (p.pdf == null) p.pdf = pdf_view.PdfView.init(p.gpa, doc);
        p.pdf.?.source = m.id;
        const key = opts.key ^ 0x5d1c_0e7a_33b2_9f41;
        keep(f, p, f.id(src, key));
        const first = f.semantics.nodes.items.len;
        _ = try pdf_view.pdfView(f, src, rect, &p.pdf.?, .{ .label = opts.label, .key = key });
        const pages = doc.pageCount();
        try say(f, first, try std.fmt.allocPrint(f.arena, "{s}, {d} page{s}", .{ m.kind.name(), pages, if (pages == 1) "" else "s" }));
        return .{ .shown = .document };
    }
    // An image's view starts fitted when the size changes (its state is
    // keyed by it); the same size (a file saved again) keeps its zoom.
    const size = m.size();
    if (size.w != p.size.w or size.h != p.size.h) {
        p.size = size;
        p.generation +%= 1;
    }
    const key = std.hash.Wyhash.hash(opts.key, std.mem.asBytes(&p.generation));
    keep(f, p, f.id(src, key));
    const vopts: image_view.Options = .{ .label = opts.label, .key = key };
    const first = f.semantics.nodes.items.len;
    const kind: Result.Shown, const word: []const u8 = switch (m.value) {
        .image => |img| blk: {
            _ = try image_view.imageView(f, src, rect, .{ .still = .{ .pixels = img.pixels, .width = img.width, .height = img.height } }, vopts);
            break :blk .{ .image, "Image" };
        },
        .animation => |*an| blk: {
            _ = try image_view.imageView(f, src, rect, .{ .animated = an }, vopts);
            break :blk .{ .animation, "Animation" };
        },
        .vector => |*doc| blk: {
            _ = try image_view.imageView(f, src, rect, .{ .vector = .{ .doc = doc, .w = size.w, .h = size.h } }, vopts);
            break :blk .{ .vector, "Image" };
        },
        // #982: a video's poster, its length said with its size.
        .video => |*v| blk: {
            _ = try image_view.imageView(f, src, rect, .{ .still = .{ .pixels = v.poster.pixels, .width = v.poster.width, .height = v.poster.height } }, vopts);
            break :blk .{ .video, "Video" };
        },
        .document, .sound => unreachable,
    };
    const dims = try std.fmt.allocPrint(f.arena, "{s}, {d} × {d}", .{ word, @as(u64, @intFromFloat(@min(1e9, @max(0, @round(size.w))))), @as(u64, @intFromFloat(@min(1e9, @max(0, @round(size.h))))) });
    try say(f, first, if (m.value == .video) try std.fmt.allocPrint(f.arena, "{s}, {f}", .{ dims, Length{ .ns = m.value.video.duration_ns } }) else dims);
    return .{ .shown = kind };
}

/// A video's length as people read it: "0:07", "12:30", "1:02:03" (whole seconds, rounded down).
pub const Length = struct {
    ns: i64,

    pub fn format(l: Length, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s: u64 = @intCast(@divFloor(@max(0, l.ns), std.time.ns_per_s));
        if (s >= 3600) return w.print("{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 });
        try w.print("{d}:{d:0>2}", .{ s / 60, s % 60 });
    }
};

/// Why a preview couldn't be built.
pub const Error = error{
    OutOfMemory,
    /// One `Preview` given two documents in a frame: the pages the first
    /// drew are the draw list's until it's rendered.
    PreviewShared,
} || Store.Error;

/// Lets the PDF view go, unless this frame drew its pages.
fn release(p: *Preview, f: *const Ui.Frame) error{PreviewShared}!void {
    const v = &(p.pdf orelse return);
    if (v.drawnIn(f.serial)) return error.PreviewShared;
    v.deinit();
    p.pdf = null;
}

/// Each kind of view is a widget of its own: the focus goes along to
/// the one built now when the one before had it.
fn keep(f: *Ui.Frame, p: *Preview, id: Id) void {
    if (p.shown != .none and id != p.shown and f.input != null and f.input.?.focused == p.shown) f.focus(id);
    p.shown = id;
}

/// Describes the view's own node (the first built from `first` on),
/// named by it too when the app gave no name.
fn say(f: *Ui.Frame, first: usize, what: []const u8) error{OutOfMemory}!void {
    if (first >= f.semantics.nodes.items.len) return;
    const n = &f.semantics.nodes.items[first];
    if (n.label.len == 0) n.label = what else n.description = what;
}

/// The quiet empty state: an icon, "Can't Preview This File", the
/// file's type and size under it, kept inside `rect` (the icon left out
/// first). A Tab stop, its node an image named by the file.
fn nothing(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, p: *Preview, opts: Options) error{OutOfMemory}!void {
    const id = f.id(src, opts.key);
    keep(f, p, id);
    const i = try f.interact(id, rect, .{ .focus = true });
    var detail: std.ArrayList(u8) = .empty;
    if (opts.file_type.len > 0) try detail.appendSlice(f.arena, opts.file_type);
    if (opts.file_size) |n| {
        if (detail.items.len > 0) try detail.appendSlice(f.arena, ", ");
        try sizeText(f.arena, &detail, n);
    }
    const title = "Can't Preview This File";
    const named = opts.label.len > 0;
    const description = if (!named) detail.items else if (detail.items.len == 0) title else try std.fmt.allocPrint(f.arena, "{s}. {s}", .{ title, detail.items });
    try f.describe(.{ .id = id, .role = .image, .label = if (named) opts.label else title, .bounds = rect });
    try say(f, f.semantics.nodes.items.len - 1, description);

    const s = f.scale;
    const t = f.theme;
    const head_size = t.textStyle(.heading).size * s;
    const cap_size = t.textStyle(.caption).size * s;
    const head_h = @ceil(measure.lineMetricsFor(f.faces, title, head_size).height);
    const cap_h = if (detail.items.len > 0) @ceil(measure.lineMetricsFor(f.faces, detail.items, cap_size).height) else 0;
    const big = @round(48 * s);
    const gap = @round(t.spacing.lg * s);
    const text_h = head_h + cap_h;
    const with_icon = text_h + gap + big <= rect.h;
    const total = if (with_icon) text_h + gap + big else text_h;
    var y = @round(rect.y + @max(0, rect.h - total) / 2);
    try f.draw(.{ .push_clip = rect });
    if (with_icon) {
        try icon.icon(f, .{ .x = @round(rect.x + (rect.w - big) / 2), .y = y, .w = big, .h = big }, lucide.file_question_mark, .{ .color = t.colors.text_muted });
        y += big + gap;
    }
    try label.draw(f, .{ .x = rect.x, .y = y, .w = rect.w, .h = head_h }, title, .{ .@"align" = .center, .role = .heading });
    y += head_h;
    if (detail.items.len > 0) try label.draw(f, .{ .x = rect.x, .y = y, .w = rect.w, .h = cap_h }, detail.items, .{ .@"align" = .center, .role = .caption });
    try f.draw(.pop_clip);
    if (i.focused) try common.focusRing(f, rect, 0);
}

/// `n` bytes in words: "512 bytes", "12 KB", "3.4 MB", "1.2 GB".
fn sizeText(a: std.mem.Allocator, out: *std.ArrayList(u8), n: u64) error{OutOfMemory}!void {
    const k: f64 = 1024;
    const v: f64 = @floatFromInt(n);
    if (n < 1024) return out.print(a, "{d} byte{s}", .{ n, if (n == 1) "" else "s" });
    if (v < k * k) return out.print(a, "{d} KB", .{@round(v / k)});
    if (v < k * k * k) return out.print(a, "{d:.1} MB", .{v / (k * k)});
    return out.print(a, "{d:.1} GB", .{v / (k * k * k)});
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const media_load = @import("../media/load.zig");
const Bitmap = @import("../render/Bitmap.zig");

fn pngOf(w: usize, h: usize) ![]u8 {
    const px = try testing.allocator.alloc(u32, w * h);
    defer testing.allocator.free(px);
    @memset(px, 0xff336699);
    return @import("../render/png.zig").encode(testing.allocator, .{ .pixels = px, .width = @intCast(w), .height = @intCast(h), .stride = w });
}

const Scene = struct {
    t: t_ui.TestUi = undefined,
    pv: Preview = undefined,
    f: Ui.Frame = undefined,
    last: Result = .{},

    fn init(s: *Scene) !void {
        s.* = .{};
        try s.t.init();
        s.pv = .init(testing.allocator);
    }

    fn deinit(s: *Scene) void {
        s.pv.deinit();
        s.t.deinit();
    }

    fn frame(s: *Scene, what: Assets.Asset, opts: Options) !void {
        s.f = try s.t.frame(320, 240, 1);
        s.last = try preview(&s.f, @src(), .{ .x = 0, .y = 0, .w = 320, .h = 240 }, what, &s.pv, opts);
        try s.f.end();
    }

    /// The node named `name`.
    fn node(s: *Scene, name: []const u8) ?@import("../core/semantics.zig").Node {
        for (s.f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, name)) return n;
        return null;
    }
};

fn loaded(bytes: []const u8) !Media {
    return media_load.load(testing.allocator, bytes, .{});
}

test "#884: an image in an image view, its node saying what it is; one Tab stop" {
    const png = try pngOf(4, 3);
    defer testing.allocator.free(png);
    var m = try loaded(png);
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .ready = &m }, .{ .label = "photo.png" });
    try testing.expectEqual(.image, s.last.shown);
    const n = s.node("photo.png").?;
    try testing.expectEqual(.image, n.role);
    try testing.expectEqualStrings("Image, 4 × 3", n.description);
    t_ui.key(&s.t.ui, .tab);
    try s.frame(.{ .ready = &m }, .{ .label = "photo.png" });
    try testing.expect(s.node("photo.png").?.state.focused);
}

test "#884: an SVG in the image view, drawn sharp: paths, zoomed by its keys" {
    const svg_text = "<svg xmlns='http://www.w3.org/2000/svg' width='20' height='10'><rect width='20' height='10' fill='red'/></svg>";
    var m = try loaded(svg_text);
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .ready = &m }, .{ .label = "logo.svg" });
    try testing.expectEqual(.vector, s.last.shown);
    try testing.expectEqualStrings("Image, 20 × 10", s.node("logo.svg").?.description);
    var paths: usize = 0;
    for (s.f.list.commands.items) |c| paths += @intFromBool(c == .path);
    try testing.expect(paths > 0);
    for (s.f.list.commands.items) |c| try testing.expect(c != .image);
    t_ui.click(&s.t.ui, 160, 120);
    try s.frame(.{ .ready = &m }, .{ .label = "logo.svg" });
    t_ui.key(&s.t.ui, .equal);
    try s.frame(.{ .ready = &m }, .{ .label = "logo.svg" });
    try testing.expectEqualStrings("125%", s.node("logo.svg").?.value);
}

test "golden: a preview of a file it can't read, dark, light and high contrast; audited" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "preview_nothing_dark", "preview_nothing_light", "preview_nothing_high_contrast" }, 0..) |gname, k| {
        s.t.ui.theme = themes[k];
        var f = try s.t.frame(320, 200, 1);
        _ = try preview(&f, @src(), .{ .x = 0, .y = 0, .w = 320, .h = 200 }, .{ .failed = .{ .err = error.Unsupported } }, &s.pv, .{ .label = "notes.zip", .file_size = 12 * 1024, .file_type = "ZIP archive" });
        const bm = try s.t.render(&f);
        defer testing.allocator.free(bm.pixels);
        try @import("../render/golden.zig").expectMatches(bm, gname);
        const audit = @import("../core/audit.zig");
        var found = try audit.audit(testing.allocator, audit.Input.fromFrame(&f, bm));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "#979: an XPS document in a PDF view, named as what it is" {
    var m = try loaded(@embedFile("../media/testdata/xps/oxps.oxps"));
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .ready = &m }, .{ .label = "report.oxps" });
    try testing.expectEqual(.document, s.last.shown);
    try testing.expectEqualStrings("XPS, 3 pages", s.node("report.oxps").?.description);
}

test "#884: a PDF in a PDF view, the page count said" {
    const pdf_bytes = try @import("../media/pdf/test_pdf.zig").build(testing.allocator, .{ .objects = &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Page /Parent 2 0 R >>",
    } });
    defer testing.allocator.free(pdf_bytes);
    var m = try loaded(pdf_bytes);
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .ready = &m }, .{ .label = "report.pdf" });
    try testing.expectEqual(.document, s.last.shown);
    const n = s.node("report.pdf").?;
    try testing.expectEqual(.document, n.role);
    try testing.expectEqualStrings("PDF, 2 pages", n.description);
    // Reloaded in place (same address, another load): a new view, zoom kept.
    s.pv.pdf.?.zoom = 2;
    const first = s.pv.pdf.?.source;
    m.id += 1000;
    try s.frame(.{ .ready = &m }, .{ .label = "report.pdf" });
    try testing.expect(s.pv.pdf.?.source != first);
    try testing.expectEqual(2, s.pv.pdf.?.zoom);
    // Something else shown: the PDF view goes.
    try s.frame(.loading, .{ .label = "report.pdf" });
    try testing.expect(s.pv.pdf == null);
}

test "#884: one Preview given a PDF then something else in one frame is refused, the pages drawn kept" {
    const pdf_bytes = try @import("../media/pdf/test_pdf.zig").build(testing.allocator, .{ .objects = &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R >>",
    } });
    defer testing.allocator.free(pdf_bytes);
    var m = try loaded(pdf_bytes);
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.f = try s.t.frame(320, 240, 1);
    _ = try preview(&s.f, @src(), .{ .x = 0, .y = 0, .w = 320, .h = 120 }, .{ .ready = &m }, &s.pv, .{ .label = "a" });
    try testing.expectError(error.PreviewShared, preview(&s.f, @src(), .{ .x = 0, .y = 120, .w = 320, .h = 120 }, .loading, &s.pv, .{ .label = "b" }));
    try testing.expect(s.pv.pdf != null);
    try s.f.end();
}

test "#884: an animation plays in the image view" {
    const gif = try @import("../media/test_gif.zig").encode(testing.allocator, .{ .width = 2, .height = 2, .palette = &.{ .{ 0, 0, 0 }, .{ 255, 255, 255 } }, .frames = &.{
        .{ .w = 2, .h = 2, .indices = &.{ 0, 1, 1, 0 }, .control = .{ .delay = 10 } },
        .{ .w = 2, .h = 2, .indices = &.{ 1, 0, 0, 1 }, .control = .{ .delay = 10 } },
    } });
    defer testing.allocator.free(gif);
    var m = try loaded(gif);
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .ready = &m }, .{ .label = "spin.gif" });
    try testing.expectEqual(.animation, s.last.shown);
    try testing.expectEqualStrings("Animation, 2 × 2", s.node("spin.gif").?.description);
    try testing.expect(s.f.redraw_in != null);
}

test "#884: a file it can't read: a quiet empty state with its type and size, one Tab stop, no dialog" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .failed = .{ .err = error.Unsupported } }, .{ .label = "notes.zip", .file_size = 12 * 1024, .file_type = "ZIP archive" });
    try testing.expectEqual(.nothing, s.last.shown);
    const n = s.node("notes.zip").?;
    try testing.expectEqual(.image, n.role);
    try testing.expectEqualStrings("Can't Preview This File. ZIP archive, 12 KB", n.description);
    // Its words drawn, not repeated as nodes of their own.
    try testing.expectEqual(1, s.f.semantics.nodes.items.len);
    for (s.f.semantics.nodes.items) |x| try testing.expect(x.role != .dialog and x.role != .alert);
    t_ui.key(&s.t.ui, .tab);
    try s.frame(.{ .failed = .{ .err = error.Unsupported } }, .{ .label = "notes.zip", .file_size = 12 * 1024, .file_type = "ZIP archive" });
    try testing.expect(s.node("notes.zip").?.state.focused);
    // Loading: busy, a spinner, the focus kept and ringed.
    try s.frame(.loading, .{ .label = "notes.zip" });
    try testing.expectEqual(.loading, s.last.shown);
    try testing.expect(s.node("notes.zip").?.state.busy);
    try s.frame(.loading, .{ .label = "notes.zip" });
    try testing.expect(s.node("notes.zip").?.state.focused);
    var ring = false;
    for (s.f.list.commands.items) |c| ring = ring or (c == .border and std.meta.eql(c.border.color, s.f.theme.colors.accent));
    try testing.expect(ring);
}

test "#884 review: the focus stays on the preview as it loads, changes size or kind" {
    const png = try pngOf(4, 3);
    defer testing.allocator.free(png);
    var a = try loaded(png);
    defer a.deinit(testing.allocator);
    const other = try pngOf(5, 3);
    defer testing.allocator.free(other);
    var b = try loaded(other);
    defer b.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.loading, .{ .label = "p" });
    t_ui.key(&s.t.ui, .tab);
    try s.frame(.loading, .{ .label = "p" });
    try testing.expect(s.node("p").?.state.focused);
    for ([_]Assets.Asset{ .{ .ready = &a }, .{ .ready = &a }, .{ .ready = &b }, .{ .failed = .{ .err = error.Unsupported } }, .{ .ready = &a } }) |what| {
        try s.frame(what, .{ .label = "p" });
        try s.frame(what, .{ .label = "p" });
        try testing.expect(s.node("p").?.state.focused);
    }
}

test "#884 review: a short rect keeps the empty state inside it; no label: named by what it shows" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.f = try s.t.frame(320, 240, 1);
    const r: Rect = .{ .x = 0, .y = 100, .w = 320, .h = 40 };
    _ = try preview(&s.f, @src(), r, .{ .failed = .{ .err = error.Unsupported } }, &s.pv, .{ .file_type = "ZIP archive" });
    var depth: i32 = 0;
    var clipped = false;
    for (s.f.list.commands.items) |c| switch (c) {
        .push_clip => |cr| {
            depth += 1;
            clipped = clipped or std.meta.eql(cr, r);
        },
        .pop_clip => depth -= 1,
        .glyph, .path => try testing.expect(depth > 0),
        else => {},
    };
    try testing.expect(clipped);
    for (s.f.list.commands.items) |c| try testing.expect(c != .path); // no room: no icon
    try testing.expectEqualStrings("Can't Preview This File", s.f.semantics.nodes.items[0].label);
    try s.f.end();
    const png = try pngOf(4, 3);
    defer testing.allocator.free(png);
    var m = try loaded(png);
    defer m.deinit(testing.allocator);
    var q: Preview = .init(testing.allocator);
    defer q.deinit();
    s.f = try s.t.frame(320, 240, 1);
    _ = try preview(&s.f, @src(), r, .{ .ready = &m }, &q, .{});
    try testing.expectEqualStrings("Image, 4 × 3", s.f.semantics.nodes.items[0].label);
    try s.f.end();
}

test "#884: a file changed on disk shows its new contents; the same size keeps the zoom, another starts fitted" {
    const png = try pngOf(40, 30);
    defer testing.allocator.free(png);
    var a = try loaded(png);
    defer a.deinit(testing.allocator);
    var b = try loaded(png);
    defer b.deinit(testing.allocator);
    const other = try pngOf(50, 30);
    defer testing.allocator.free(other);
    var c = try loaded(other);
    defer c.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .ready = &a }, .{ .label = "p.png" });
    t_ui.click(&s.t.ui, 160, 120);
    try s.frame(.{ .ready = &a }, .{ .label = "p.png" });
    t_ui.key(&s.t.ui, .equal);
    try s.frame(.{ .ready = &a }, .{ .label = "p.png" });
    const zoomed = s.node("p.png").?.value;
    try testing.expect(!std.mem.eql(u8, zoomed, "100%"));
    const kept = try testing.allocator.dupe(u8, zoomed);
    defer testing.allocator.free(kept);
    try s.frame(.{ .ready = &b }, .{ .label = "p.png" });
    try testing.expectEqualStrings(kept, s.node("p.png").?.value);
    try s.frame(.{ .ready = &c }, .{ .label = "p.png" });
    try testing.expectEqualStrings("100%", s.node("p.png").?.value);
}

test "#982: a video previewed as its poster, its size and length said" {
    const tv = @import("../media/test_video.zig");
    var packets: [30]tv.Packet = undefined;
    for (&packets, 0..) |*pk, i| pk.* = .{ .pts_ms = @intCast(i * 40), .keyframe = i == 0, .data = if (i == 0) &.{ 200, 10, 10 } else &.{ 0, 1, 0 } };
    const bytes = try tv.encode(testing.allocator, 4, 3, &packets);
    defer testing.allocator.free(bytes);
    var m = try loaded(bytes);
    defer m.deinit(testing.allocator);
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame(.{ .ready = &m }, .{ .label = "clip.ztv" });
    try testing.expectEqual(.video, s.last.shown);
    try testing.expectEqualStrings("Video, 4 × 3, 0:01", s.node("clip.ztv").?.description);
}

test "#982: a video's length in words" {
    var buf: [32]u8 = undefined;
    const ns = std.time.ns_per_s;
    try testing.expectEqualStrings("0:07", try std.fmt.bufPrint(&buf, "{f}", .{Length{ .ns = 7 * ns + ns / 2 }}));
    try testing.expectEqualStrings("12:30", try std.fmt.bufPrint(&buf, "{f}", .{Length{ .ns = 750 * ns }}));
    try testing.expectEqualStrings("1:02:03", try std.fmt.bufPrint(&buf, "{f}", .{Length{ .ns = 3723 * ns }}));
    try testing.expectEqualStrings("0:00", try std.fmt.bufPrint(&buf, "{f}", .{Length{ .ns = -5 }}));
}
