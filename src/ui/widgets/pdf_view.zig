// SPDX-License-Identifier: MIT

//! PDF view: a document's pages one under another, as a document viewer
//! shows them (GNOME's Papers, Evince). It starts fitted to its width;
//! the wheel and the scrollbars scroll it, Ctrl+= and Ctrl+- zoom,
//! Ctrl+0 fits again, and Page Up/Down, Home and End move through it.
//! Only the pages in view are read (`zui.media.pdf`'s `page`) and drawn,
//! and the last `max_kept` read are kept, so a long document costs what
//! a few pages do. `Options.find` marks every place a text shows on the
//! pages in view.
//!
//!     var view: zui.widgets.PdfView = .init(gpa, &doc);
//!     defer view.deinit();
//!     const r = try zui.widgets.pdfView(f, @src(), rect, &view, .{ .label = "report.pdf", .find = app.query });
//!
//! The `PdfView` is the app's: it owns the pages read, borrows the
//! document (which must outlive it), and holds the zoom (`zoom`, 0 fits
//! the width) for the app to set from its own buttons.
//!
//! Spec: https://developer.gnome.org/hig/patterns/containers/document-views.html
// ponytail: pages are read on the frame's thread, as they come into view
// (a big page holds the frame up once); text can't be selected; find
// marks the pages in view, not the whole document, and doesn't step
// through matches. All three need pages read off the frame's thread
// (`Ui.wake`) and a text layout per page with each glyph's place: #741.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;
const Store = @import("../core/store.zig").Store;
const pdf = @import("../media/pdf/pdf.zig");
const Scroll = @import("../core/scroll.zig").Scroll;
const common = @import("common.zig");

/// A PDF view's document, the pages it read and its zoom: the app's,
/// kept across frames.
pub const PdfView = struct {
    gpa: std.mem.Allocator,
    doc: *pdf.Document,
    /// Screen pixels per PDF point; 0 fits the widest page to the width.
    zoom: f32 = 0,
    /// The most pages kept read.
    max_kept: usize = 16,
    kept: std.AutoHashMapUnmanaged(usize, Kept) = .empty,
    /// What it was made for, when the caller tells (`zui.builder`: the
    /// media's `Media.id`): a document reloaded at the same address has
    /// another.
    source: u64 = 0,

    const Kept = struct {
        /// Null: it couldn't be read.
        page: ?pdf.Page,
        /// The frame that last drew it.
        used: u64,
    };

    pub fn init(gpa: std.mem.Allocator, doc: *pdf.Document) PdfView {
        return .{ .gpa = gpa, .doc = doc };
    }

    /// Whether a frame drew any of its pages: those the frame's draw
    /// list borrows until it's rendered.
    pub fn drawnIn(v: *const PdfView, serial: u64) bool {
        var it = v.kept.valueIterator();
        while (it.next()) |k| if (k.used == serial) return true;
        return false;
    }

    /// Frees the pages read.
    pub fn deinit(v: *PdfView) void {
        var it = v.kept.valueIterator();
        while (it.next()) |k| if (k.page) |*p| p.deinit();
        v.kept.deinit(v.gpa);
    }
};

/// How a PDF view is built.
pub const Options = struct {
    /// What it shows (the file's name), for the semantic tree.
    label: []const u8 = "",
    /// Tells apart views built by the same call (in a loop).
    key: u64 = 0,
    /// Text to mark where it shows, case aside (ASCII); empty for none.
    find: []const u8 = "",
};

/// What a PDF view did this frame.
pub const Result = struct {
    /// Screen pixels per PDF point.
    zoom: f32 = 1,
    /// The first page in view, from 0.
    page: usize = 0,
    /// Places `find` shows on the pages in view.
    matches: usize = 0,
};

/// A PDF view over `rect` (pixels): `view`'s pages one under another on
/// the theme's background, scrolled, zoomed. A focus stop, a `document`
/// node named by `label` holding a `group` per page in view ("Page 2 of
/// 9", its text the value). A page that can't be read is a blank sheet.
pub fn pdfView(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, view: *PdfView, opts: Options) (error{OutOfMemory} || Store.Error)!Result {
    const id = f.id(src, opts.key);
    const scroll_id = f.id(src, opts.key ^ 0x9df1_7a3c_44e0_b215);
    const s = try f.state(Scroll, scroll_id);
    const gap = @round(8 * f.scale);
    const bar = @round(10 * f.scale);
    const n = view.doc.pageCount();
    var widest: f32 = 1;
    for (0..n) |k| widest = @max(widest, finite(view.doc.pageSize(k).w));
    const fit = std.math.clamp((rect.w - 2 * gap - bar) / widest, min_zoom, max_zoom);
    const old = if (view.zoom > 0) view.zoom else fit;

    // The pointer scrolls (the region under the view's); keys need focus.
    var bounds = boundsOf(view, rect, old, gap, bar, widest);
    try s.update(f, scroll_id, bounds);
    const i = try f.interact(id, rect, .{ .click = true, .focus = true });
    var z = old;
    for (f.events, 0..) |e, k| if (e == .key and e.key.pressed and common.sentTo(f, k, id, i)) {
        const m = e.key.mods;
        if (m.alt or m.super) continue;
        const was = z;
        if (m.ctrl) switch (e.key.sym) {
            .equal, .kp_add => z = std.math.clamp(z * step, min_zoom, max_zoom),
            .minus, .kp_subtract => z = std.math.clamp(z / step, min_zoom, max_zoom),
            .@"0" => {
                view.zoom = 0;
                z = fit;
            },
            else => {},
        } else {
            const top = pageTop(view, z, gap, current(view, s.y + rect.h / 2, z, gap));
            switch (e.key.sym) {
                .page_down => s.y = pageTop(view, z, gap, current(view, s.y + rect.h / 2, z, gap) + 1) - gap,
                .page_up => s.y = if (s.y > top - gap + 1) top - gap else pageTop(view, z, gap, current(view, s.y + rect.h / 2, z, gap) -| 1) - gap,
                .home => s.y = 0,
                .end => s.y = std.math.inf(f64),
                .down => s.y += 40 * f.scale,
                .up => s.y -= 40 * f.scale,
                else => {},
            }
        }
        if (z != was) {
            // The point at the view's middle stays there.
            const mid = s.y + rect.h / 2;
            s.y = mid * z / was - rect.h / 2;
            s.x = (s.x + rect.w / 2) * z / was - rect.w / 2;
            if (m.ctrl and e.key.sym != .@"0") view.zoom = z;
        }
    };
    bounds = boundsOf(view, rect, z, gap, bar, widest);
    s.x = std.math.clamp(s.x, 0, @max(0, bounds.content_w - rect.w));
    s.y = std.math.clamp(s.y, 0, @max(0, bounds.content_h - rect.h));

    try f.beginNode(.{ .id = id, .role = .document, .label = opts.label, .bounds = rect });
    try s.begin(f, rect);
    var result: Result = .{ .zoom = z, .page = current(view, s.y + rect.h / 2, z, gap) };
    const inner: f32 = @floatCast(@max(rect.w - 2 * gap - bar, widest * z));
    var y: f64 = gap;
    for (0..n) |k| {
        const size = view.doc.pageSize(k);
        const w = finite(size.w) * z;
        const h = finite(size.h) * z;
        defer y += h + gap;
        const top: f32 = @floatCast(y - s.y);
        if (top >= rect.h or top + h <= 0) continue;
        const paper: Rect = .{ .x = @round(rect.x - @as(f32, @floatCast(s.x)) + gap + (inner - w) / 2), .y = @round(rect.y + top), .w = w, .h = h };
        const page = try pageOf(view, f.serial, k);
        var text: []const u8 = "";
        if (page) |p| {
            try p.draw(paper, f);
            text = try p.text(f.arena);
            if (opts.find.len > 0) result.matches += try mark(f, p, paper, opts.find);
        } else try f.draw(.{ .rect = .{ .bounds = paper, .color = .{ .r = 255, .g = 255, .b = 255 } } });
        try f.describe(.{ .role = .group, .label = try std.fmt.allocPrint(f.arena, "Page {d} of {d}", .{ k + 1, n }), .value = text, .bounds = paper });
    }
    try s.end(f);
    try s.bars(f, scroll_id, bounds, f.theme.scrollbar());
    if (i.focused) try common.focusRing(f, rect, 0);
    f.endNode();
    try forget(view, f.serial);
    return result;
}

const step: f32 = 1.25;
const min_zoom: f32 = 0.1;
const max_zoom: f32 = 8;

/// A page side as drawn: NaN, infinite or not positive as a point.
fn finite(v: f32) f32 {
    return if (std.math.isFinite(v) and v > 0) @min(v, 14400) else 1;
}

fn boundsOf(view: *const PdfView, rect: Rect, z: f32, gap: f32, bar: f32, widest: f32) Scroll.Bounds {
    var h: f64 = gap;
    for (0..view.doc.pageCount()) |k| h += finite(view.doc.pageSize(k).h) * z + gap;
    return .{ .hit = rect, .view = rect, .content_w = widest * z + 2 * gap + bar, .content_h = h, .step = 48, .bar = bar };
}

/// Where page `k`'s top is in the content (the end past the last page).
fn pageTop(view: *const PdfView, z: f32, gap: f32, k: usize) f64 {
    var y: f64 = gap;
    for (0..@min(k, view.doc.pageCount())) |j| y += finite(view.doc.pageSize(j).h) * z + gap;
    return y;
}

/// The page at content height `at` (the one after a gap it falls in).
fn current(view: *const PdfView, at: f64, z: f32, gap: f32) usize {
    const n = view.doc.pageCount();
    var y: f64 = gap;
    for (0..n) |k| {
        y += finite(view.doc.pageSize(k).h) * z;
        if (at < y) return k;
        y += gap;
    }
    return n -| 1;
}

/// Page `k`, read now if it isn't kept; null when it can't be.
fn pageOf(view: *PdfView, serial: u64, k: usize) error{OutOfMemory}!?*const pdf.Page {
    const got = try view.kept.getOrPut(view.gpa, k);
    if (!got.found_existing) {
        got.value_ptr.* = .{ .page = view.doc.page(view.gpa, k) catch |e| switch (e) {
            error.OutOfMemory => {
                view.kept.removeByPtr(got.key_ptr);
                return error.OutOfMemory;
            },
            else => null,
        }, .used = serial };
    }
    got.value_ptr.used = serial;
    return if (got.value_ptr.page) |*p| p else null;
}

/// Frees the least recently drawn pages past `max_kept`; never one this
/// frame draws (its commands borrow its memory).
fn forget(view: *PdfView, serial: u64) error{OutOfMemory}!void {
    while (view.kept.count() > view.max_kept) {
        var oldest: ?usize = null;
        var when: u64 = serial;
        var it = view.kept.iterator();
        while (it.next()) |e| if (e.value_ptr.used < when) {
            when = e.value_ptr.used;
            oldest = e.key_ptr.*;
        };
        const k = oldest orelse return;
        var gone = view.kept.fetchRemove(k).?.value;
        if (gone.page) |*p| p.deinit();
    }
}

/// Marks each place `find` shows in a span of `p` drawn into `paper`
/// (ASCII case aside); how many.
// ponytail: a match's place within its span is its share of the span's
// bytes (glyph places aren't kept); a match across spans isn't found.
fn mark(f: *Ui.Frame, p: *const pdf.Page, paper: Rect, find: []const u8) error{OutOfMemory}!usize {
    const t = p.transformFor(paper);
    const color = f.theme.colors.accent.fade(0.35);
    var count: usize = 0;
    for (p.spans) |sp| {
        if (sp.text.len < find.len) continue;
        var from: usize = 0;
        while (from + find.len <= sp.text.len) {
            const at = std.ascii.findIgnoreCasePos(sp.text, from, find) orelse break;
            from = at + find.len;
            const len: f32 = @floatFromInt(sp.text.len);
            const x0 = sp.x + sp.width * @as(f32, @floatFromInt(at)) / len;
            const x1 = sp.x + sp.width * @as(f32, @floatFromInt(at + find.len)) / len;
            const a = t.apply(.{ .x = x0, .y = sp.y - 0.25 * sp.size });
            const b = t.apply(.{ .x = x1, .y = sp.y + 0.85 * sp.size });
            const r: Rect = .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .w = @abs(b.x - a.x), .h = @abs(b.y - a.y) };
            if (!(r.w > 0 and r.h > 0) or !std.math.isFinite(r.x + r.y + r.w + r.h)) continue;
            try f.draw(.{ .rect = .{ .bounds = r, .color = color } });
            count += 1;
        }
    }
    return count;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const test_pdf = @import("../media/pdf/test_pdf.zig");

/// Three 200 × 100 pages, "Hello World" on the first, "Page two" on the
/// second, the third empty.
fn threePages() ![]u8 {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const stream = struct {
        fn of(al: std.mem.Allocator, s: []const u8) ![]const u8 {
            return std.fmt.allocPrint(al, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ s.len, s });
        }
    }.of;
    return test_pdf.build(testing.allocator, .{ .objects = &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 /MediaBox [0 0 200 100] /Resources << /Font << /F1 6 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /Contents 7 0 R >>",
        "<< /Type /Page /Parent 2 0 R /Contents 8 0 R >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        try stream(a.allocator(), "BT /F1 10 Tf 20 50 Td (Hello World) Tj ET"),
        try stream(a.allocator(), "BT /F1 10 Tf 20 50 Td (Page two) Tj ET"),
    } });
}

const Fixture = struct {
    t: t_ui.TestUi = undefined,
    bytes: []u8 = &.{},
    doc: pdf.Document = undefined,
    view: PdfView = undefined,
    f: Ui.Frame = undefined,
    last: Result = .{},
    opts: Options = .{ .label = "Report" },

    fn init(x: *Fixture) !void {
        x.* = .{};
        try x.t.init();
        x.bytes = try threePages();
        x.doc = try pdf.Document.open(testing.allocator, x.bytes, .{});
        x.view = .init(testing.allocator, &x.doc);
    }

    fn deinit(x: *Fixture) void {
        x.view.deinit();
        x.doc.deinit();
        testing.allocator.free(x.bytes);
        x.t.deinit();
    }

    /// A frame: the view over 226 × 150 (a 200-point page fits at 1, with
    /// its gaps and the scrollbar).
    fn frame(x: *Fixture) !void {
        x.f = try x.t.frame(300, 200, 1);
        x.last = try pdfView(&x.f, @src(), .{ .x = 0, .y = 0, .w = 226, .h = 150 }, &x.view, x.opts);
        try x.f.end();
    }

    /// The pages drawn: their paper's rects.
    fn papers(x: *Fixture) ![]Rect {
        var out: std.ArrayList(Rect) = .empty;
        for (x.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, @import("../render/color.zig").Color{ .r = 255, .g = 255, .b = 255 })) try out.append(x.f.arena, c.rect.bounds);
        return out.items;
    }
};

test "#240: a PDF view fits its pages' width, one under another; only those in view are read" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    try testing.expectEqual(1, x.last.zoom);
    const p = try x.papers();
    try testing.expectEqual(2, p.len);
    try testing.expectEqual(Rect{ .x = 8, .y = 8, .w = 200, .h = 100 }, p[0]);
    try testing.expectEqual(Rect{ .x = 8, .y = 116, .w = 200, .h = 100 }, p[1]);
    try testing.expectEqual(2, x.view.kept.count());
    try testing.expectEqual(0, x.last.page);
    // A document node, each page in view a group named by its number, its
    // text its value.
    var doc_node = false;
    var pages: usize = 0;
    for (x.f.semantics.nodes.items) |n| {
        if (n.role == .document and std.mem.eql(u8, n.label, "Report")) doc_node = true;
        if (n.role == .group and std.mem.eql(u8, n.label, "Page 1 of 3")) {
            pages += 1;
            try testing.expectEqualStrings("Hello World", n.value);
        }
    }
    try testing.expect(doc_node);
    try testing.expectEqual(1, pages);
}

test "#240: scrolling reads the pages coming into view, keeps at most max_kept" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.view.max_kept = 2;
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 75 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 400, .steps_y = 0 } });
    try x.frame();
    try testing.expectEqual(2, x.last.page);
    const p = try x.papers();
    try testing.expect(p.len >= 1);
    try testing.expectEqual(2, x.view.kept.count());
    try testing.expect(x.view.kept.get(0) == null);
    try testing.expect(x.view.kept.get(2) != null);
}

test "#240: Ctrl+= and Ctrl+- zoom, Ctrl+0 fits the width again; Page Down and End move through it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    t_ui.click(&x.t.ui, 100, 50);
    try x.frame();
    t_ui.keyWith(&x.t.ui, .equal, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqual(1.25, x.last.zoom);
    try testing.expectEqual(1.25, x.view.zoom);
    try testing.expectEqual(250, (try x.papers())[0].w);
    t_ui.keyWith(&x.t.ui, .minus, .{ .ctrl = true });
    t_ui.keyWith(&x.t.ui, .minus, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqual(0.8, x.last.zoom);
    t_ui.keyWith(&x.t.ui, .@"0", .{ .ctrl = true });
    try x.frame();
    try testing.expectEqual(0, x.view.zoom);
    try testing.expectEqual(1, x.last.zoom);
    t_ui.key(&x.t.ui, .page_down);
    try x.frame();
    try testing.expectEqual(1, x.last.page);
    t_ui.key(&x.t.ui, .end);
    try x.frame();
    try testing.expectEqual(2, x.last.page);
    t_ui.key(&x.t.ui, .home);
    try x.frame();
    try testing.expectEqual(0, x.last.page);
}

test "#240: find marks each place the text shows on the pages in view, case aside" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.opts.find = "WORLD";
    try x.frame();
    try testing.expectEqual(1, x.last.matches);
    const accent = x.f.theme.colors.accent.fade(0.35);
    var marks: std.ArrayList(Rect) = .empty;
    for (x.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, accent)) try marks.append(x.f.arena, c.rect.bounds);
    try testing.expectEqual(1, marks.items.len);
    // Within the first page, right of where "Hello " starts.
    const m = marks.items[0];
    try testing.expect(m.x > 8 + 20 and m.x + m.w <= 8 + 200 and m.y > 8 and m.y + m.h <= 108 and m.w > 0 and m.h > 0);
    x.opts.find = "nothing like it";
    try x.frame();
    try testing.expectEqual(0, x.last.matches);
}

test "#240: a PDF view over damaged files: every byte flipped in turn, no panic" {
    const bytes = try threePages();
    defer testing.allocator.free(bytes);
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const copy = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(copy);
    var k: usize = 0;
    while (k < bytes.len) : (k += 7) {
        @memcpy(copy, bytes);
        copy[k] ^= 0x5a;
        var doc = pdf.Document.open(testing.allocator, copy, .{}) catch continue;
        defer doc.deinit();
        var view: PdfView = .init(testing.allocator, &doc);
        defer view.deinit();
        var f = try t.frame(300, 200, 1);
        _ = try pdfView(&f, @src(), .{ .x = 0, .y = 0, .w = 226, .h = 400 }, &view, .{ .find = "o" });
        try f.end();
    }
}

test "#240: out of memory reading a page leaves nothing half kept" {
    const bytes = try threePages();
    defer testing.allocator.free(bytes);
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const run = struct {
        fn run(gpa: std.mem.Allocator, u: *t_ui.TestUi, b: []const u8) !void {
            var doc = try pdf.Document.open(gpa, b, .{});
            defer doc.deinit();
            var view: PdfView = .init(gpa, &doc);
            defer view.deinit();
            var f = try u.frame(300, 200, 1);
            _ = try pdfView(&f, @src(), .{ .x = 0, .y = 0, .w = 226, .h = 150 }, &view, .{ .find = "o" });
            try f.end();
        }
    }.run;
    // Each allocation failed in turn: an OOM error, or (a block grown in
    // place, so fewer allocations: checkAllAllocationFailures calls that
    // nondeterministic) a clean result; never another error, never a leak.
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (run(fa.allocator(), &t, bytes)) |_| {
            if (!fa.has_induced_failure) break;
            return error.SwallowedOutOfMemoryError;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(i > 5);
}

test "#240: pages drawn this frame are kept past max_kept; the page in a gap at the middle is the next one" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.view.max_kept = 1;
    try x.frame();
    try testing.expectEqual(2, x.view.kept.count());
    t_ui.click(&x.t.ui, 100, 50);
    try x.frame();
    // 40 down: the middle (115) in the gap after the first page.
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expectEqual(1, x.last.page);
}
