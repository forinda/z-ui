// SPDX-License-Identifier: MIT

//! PDF view: a document's pages one under another, as a document viewer
//! shows them (GNOME's Papers, Evince). It starts fitted to its width;
//! the wheel and the scrollbars scroll it, Ctrl+= and Ctrl+- zoom,
//! Ctrl+0 fits again, and Page Up/Down, Home and End move through it.
//! Only the pages in view are read (`zui.media.pdf`'s `page`) and drawn,
//! and the last `max_kept` read are kept, so a long document costs what
//! a few pages do. Under `run` (`Frame.io`) they're read off the frame's
//! thread, by a task in the document's group: a page not in yet is a
//! blank sheet, its node busy, and the loop is woken as each comes in.
//! Its allocator is then used from that task too: it must be safe from
//! any thread (the app's gpa is). `Options.find` searches the whole
//! document (each page's text read as the pages are), marks where it
//! shows, and `PdfView.step` goes from match to match.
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
// ponytail: a selection stays on one page (#904).
// A read that ran out of memory is tried again in the next frame built
// for another reason.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;
const Store = @import("../core/store.zig").Store;
const pdf = @import("../media/pdf/pdf.zig");
const Scroll = @import("../core/scroll.zig").Scroll;
const common = @import("common.zig");
const Waker = @import("../core/wake.zig");
const progress = @import("progress.zig");
const edit = @import("edit.zig");
const find_bar = @import("find_bar.zig");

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
    held: std.atomic.Value(bool) = .init(false),
    /// What it was made for, when the caller tells (`zui.builder`: the
    /// media's `Media.id`): a document reloaded at the same address has
    /// another.
    source: u64 = 0,
    /// Pages read, on whatever thread (tests).
    pages_read: u64 = 0,
    /// Each page's text, read for find (#905; `Document.textOf`): null
    /// until read. Each page's matches of the find (`count_key`): null
    /// until counted.
    // ponytail: every page's text is kept while a find is on; a 10,000
    // page document keeps all of it.
    texts: []?[]u8 = &.{},
    counts: []?u32 = &.{},
    count_key: u64 = 0,
    /// The current match (`step`): its page and byte in that page's text.
    current_match: ?Match = null,
    steps: [max_steps]Direction = undefined,
    steps_len: usize = 0,
    /// The current match still to scroll into view (its page not read).
    reveal: bool = false,
    /// No reader could start (another run's Io, no threads): texts are
    /// read on the frame's thread.
    reader_refused: bool = false,
    /// The text selected, on one page (#904): bytes of its
    /// `pdf.TextLayout`'s text, the anchor where it began.
    // ponytail: a selection stays on one page; across pages, a
    // document-wide layout.
    selection: ?Selection = null,
    /// Presses in a row (1 to 3: caret, word, line), the last one's time
    /// and place; whether a drag is selecting; the selection last offered
    /// as the primary selection.
    clicks: u8 = 0,
    click_time: u32 = 0,
    click_at: [2]f32 = .{ 0, 0 },
    dragging: bool = false,
    primary: u64 = 0,
    /// Off the frame's thread (`Frame.io`): what its reader shares with
    /// the frames; made with the first frame given an Io.
    shared: ?*Shared = null,

    pub const Selection = struct { page: usize, anchor: usize, caret: usize };
    pub const Match = struct { page: usize, at: usize };

    const Kept = struct {
        /// Null: it couldn't be read.
        page: ?pdf.Page,
        /// The frame that last drew it.
        used: u64,

        const Landed = struct { k: usize, page: ?pdf.Page };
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

    /// Frees the pages read, once its reader stopped.
    pub fn deinit(v: *PdfView) void {
        if (v.shared) |sh| {
            sh.lock();
            sh.wanted_len = 0; // the reader stops after the page it's on
            sh.scan = false;
            sh.unlock();
            // Never given up on (a cancel): the reader still holds `sh`;
            // read under the lock, which it lets go last (`stop`).
            while (true) {
                sh.lock();
                const r = sh.reading.load(.acquire);
                sh.unlock();
                if (!r) break;
                sh.io.sleep(.fromMilliseconds(1), .awake) catch std.Thread.yield() catch {};
            }
            for (sh.landed.items) |*l| if (l.page) |*p| p.deinit();
            sh.landed.deinit(v.gpa);
            for (sh.texts_landed.items) |l| v.gpa.free(l.text);
            sh.texts_landed.deinit(v.gpa);
            v.gpa.destroy(sh);
        }
        for (v.texts) |t| if (t) |x| v.gpa.free(x);
        v.gpa.free(v.texts);
        v.gpa.free(v.counts);
        var it = v.kept.valueIterator();
        while (it.next()) |k| if (k.page) |*p| p.deinit();
        v.kept.deinit(v.gpa);
    }

    /// The text selected, in `a`; null when nothing is (or its page
    /// isn't read any more).
    pub fn selectedText(v: *const PdfView, a: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        const sel = v.selection orelse return null;
        const kp = v.kept.getPtr(sel.page) orelse return null;
        const page = if (kp.page) |*p| p else return null;
        const l = try page.layout(a);
        defer a.free(l.pieces);
        defer a.free(l.text);
        const lo = @min(sel.anchor, sel.caret, l.text.len);
        const hi = @min(@max(sel.anchor, sel.caret), l.text.len);
        return try a.dupe(u8, l.text[lo..hi]);
    }

    /// Steps to the next or previous match of the view's find, wrapping,
    /// and scrolls it into view: done by the next `pdfView` built, with
    /// that frame's query.
    /// Several in a frame are taken in order; past `max_steps` dropped.
    pub fn step(v: *PdfView, dir: Direction) void {
        if (v.steps_len == v.steps.len) return;
        v.steps[v.steps_len] = dir;
        v.steps_len += 1;
    }

    pub const Direction = enum { next, previous };

    pub const max_steps = 16;

    /// Tests: the reader waits before each page until `releaseReads`.
    pub fn holdReads(v: *PdfView) void {
        v.held.store(true, .release);
    }

    pub fn releaseReads(v: *PdfView) void {
        v.held.store(false, .release);
    }
};

/// What a view's reader (a task in its document's group) and its frames
/// share, under `mutex`.
const Shared = struct {
    mutex: std.Io.Mutex = .init,
    io: std.Io,
    waker: *Waker,
    /// The pages the last frame showed and didn't have, in order; the
    /// reader takes the first. A page gone from view before its turn is
    /// never read.
    wanted: [max_wanted]usize = undefined,
    wanted_len: usize = 0,
    /// The page being read.
    reading_page: ?usize = null,
    /// Pages read, for the next frame to keep.
    landed: std.ArrayList(PdfView.Kept.Landed) = .empty,
    /// Find (#905): read every page's text, from `scan_next` on, once
    /// no wanted page is left; the texts read for the next frame.
    scan: bool = false,
    scan_next: usize = 0,
    scanning_page: ?usize = null,
    texts_landed: std.ArrayList(struct { k: usize, text: []u8 }) = .empty,
    reading: std.atomic.Value(bool) = .init(false),

    const max_wanted = 64;

    fn lock(sh: *Shared) void {
        sh.mutex.lockUncancelable(sh.io);
    }
    fn unlock(sh: *Shared) void {
        sh.mutex.unlock(sh.io);
    }
};

/// The reader: the wanted pages, one at a time, until none is left or
/// memory runs out (then the next frame built asks again).
fn reader(v: *PdfView, sh: *Shared) void {
    var landed_any = false;
    const waker = sh.waker;
    while (true) {
        while (v.held.load(.acquire)) sh.io.sleep(.fromMilliseconds(1), .awake) catch std.Thread.yield() catch {};
        sh.lock();
        if (v.doc.stopping()) return stop(sh, waker, landed_any);
        if (sh.wanted_len == 0) {
            // No page to show: a page's text to find in.
            if (!sh.scan or sh.scan_next >= v.doc.pageCount()) return stop(sh, waker, landed_any);
            const k = sh.scan_next;
            sh.scan_next += 1;
            sh.scanning_page = k;
            sh.texts_landed.ensureUnusedCapacity(v.gpa, 1) catch return stop(sh, waker, landed_any);
            sh.unlock();
            const text: []u8 = v.doc.textOf(v.gpa, k) catch |e| switch (e) {
                error.OutOfMemory => {
                    sh.lock();
                    sh.scanning_page = null;
                    return stop(sh, waker, landed_any);
                },
                else => &.{},
            };
            sh.lock();
            sh.texts_landed.appendAssumeCapacity(.{ .k = k, .text = text });
            sh.scanning_page = null;
            sh.unlock();
            landed_any = true;
            waker.wake();
            continue;
        }
        const k = sh.wanted[0];
        std.mem.copyForwards(usize, sh.wanted[0 .. sh.wanted_len - 1], sh.wanted[1..sh.wanted_len]);
        sh.wanted_len -= 1;
        sh.reading_page = k;
        // Room for it before it's read: a page read is never dropped.
        sh.landed.ensureUnusedCapacity(v.gpa, 1) catch return stop(sh, waker, landed_any);
        sh.unlock();
        const page: ?pdf.Page = v.doc.page(v.gpa, k) catch |e| switch (e) {
            error.OutOfMemory => {
                sh.lock();
                return stop(sh, waker, landed_any);
            },
            else => null,
        };
        sh.lock();
        sh.landed.appendAssumeCapacity(.{ .k = k, .page = page });
        sh.reading_page = null;
        sh.unlock();
        landed_any = true;
        waker.wake(); // each as it comes
    }
}

/// The reader stops, `sh` locked: decided under the lock a frame hands
/// pages over under (one it doesn't see stopping starts another), and
/// `deinit` reads `reading` under it too, so `sh` outlives the unlock.
fn stop(sh: *Shared, waker: *Waker, landed_any: bool) void {
    sh.reading_page = null;
    sh.scanning_page = null;
    sh.reading.store(false, .release);
    sh.unlock();
    waker.done(landed_any);
}

/// With `f.io`: the pages read since the last frame kept; the ones in
/// view it lacks (`want`) handed to the reader, which starts if it isn't
/// going. Null `f.io`: nothing (pages are read as drawn).
fn exchange(view: *PdfView, f: *Ui.Frame, want: []const usize, scan: bool) error{OutOfMemory}!bool {
    const io = f.io orelse return false;
    const waker = f.waker orelse return false;
    const sh = view.shared orelse blk: {
        const sh = try view.gpa.create(Shared);
        sh.* = .{ .io = io, .waker = waker };
        view.shared = sh;
        break :blk sh;
    };
    // Another run's Io and waker, once the last reader stopped: under the
    // lock (taken through this frame's Io), which `stop` lets go last.
    sh.mutex.lockUncancelable(io);
    if (!sh.reading.load(.acquire)) {
        sh.io = io;
        sh.waker = waker;
    }
    defer sh.unlock();
    try view.kept.ensureUnusedCapacity(view.gpa, @intCast(sh.landed.items.len));
    for (sh.landed.items) |l| {
        view.pages_read += 1;
        const got = view.kept.getOrPutAssumeCapacity(l.k);
        if (got.found_existing) if (got.value_ptr.page) |*p| p.deinit();
        got.value_ptr.* = .{ .page = l.page, .used = f.serial };
    }
    sh.landed.clearRetainingCapacity();
    // Texts in after this frame counted: another frame counts them.
    if (sh.texts_landed.items.len > 0) f.redrawIn(0);
    for (sh.texts_landed.items) |l| {
        if (l.k < view.texts.len and view.texts[l.k] == null) view.texts[l.k] = l.text else view.gpa.free(l.text);
    }
    sh.texts_landed.clearRetainingCapacity();
    // The first page whose text isn't in, but the one being read.
    sh.scan = scan and view.texts.len == view.doc.pageCount();
    if (sh.scan) {
        sh.scan_next = view.texts.len;
        for (view.texts, 0..) |t, k| if (t == null and sh.scanning_page != k) {
            sh.scan_next = k;
            break;
        };
    }
    sh.wanted_len = 0;
    for (want) |k| {
        if (sh.wanted_len == Shared.max_wanted) break;
        if (view.kept.contains(k) or sh.reading_page == k) continue;
        sh.wanted[sh.wanted_len] = k;
        sh.wanted_len += 1;
    }
    const scanning = sh.scan and sh.scan_next < view.texts.len;
    if ((sh.wanted_len == 0 and !scanning) or sh.reading.load(.acquire)) return true;
    sh.reading.store(true, .release);
    waker.begin();
    view.doc.spawn(io, reader, .{ view, sh }) catch {
        // No thread: read here, as without an Io.
        sh.reading.store(false, .release);
        waker.done(false);
        sh.wanted_len = 0;
        view.reader_refused = true;
        return false;
    };
    view.reader_refused = false;
    return true;
}

/// How a PDF view is built.
pub const Options = struct {
    /// What it shows (the file's name), for the semantic tree.
    label: []const u8 = "",
    /// Tells apart views built by the same call (in a loop).
    key: u64 = 0,
    /// Text to find, through the whole document (#905); empty for none.
    find: []const u8 = "",
    /// Upper and lower case apart (else ASCII case aside).
    match_case: bool = false,
    /// Only where it's a whole word.
    whole_word: bool = false,
};

/// What a PDF view did this frame.
pub const Result = struct {
    /// Screen pixels per PDF point.
    zoom: f32 = 1,
    /// The first page in view, from 0.
    page: usize = 0,
    /// Places `find` shows on the pages in view.
    matches: usize = 0,
    /// Matches through the document, the current one (`step`) among
    /// them, `searching` while pages are still being read: a find bar's.
    count: find_bar.Count = .{},
    /// Pages in view still being read (off the frame's thread): `matches`
    /// may grow (a find bar's `Count.searching`).
    pending: usize = 0,
};

/// A PDF view over `rect` (pixels): `view`'s pages one under another on
/// the theme's background, scrolled, zoomed; text selected by the
/// pointer (`PdfView.selection`, #904). A focus stop, a read-only
/// `document` node named by `label` (the selected page's text and caret,
/// else the page in view's) holding a read-only `document` per page in
/// view ("Page 2 of 9", its text the value, the selection's page its
/// caret). A page that can't be read is a blank sheet.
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
    // The page in view as each event came: Ctrl+A selects that one.
    const in_view_at = try f.arena.alloc(usize, f.events.len);
    for (f.events, 0..) |e, k| {
        const room = boundsOf(view, rect, z, gap, bar, widest).content_h - rect.h;
        in_view_at[k] = current(view, std.math.clamp(s.y, 0, @max(0, room)) + rect.h / 2, z, gap);
        if (!(e == .key and e.key.pressed and common.sentTo(f, k, id, i))) continue;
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
    }
    const counted = try findIn(f, view, opts, rect, s, z, gap);
    bounds = boundsOf(view, rect, z, gap, bar, widest);
    s.x = std.math.clamp(s.x, 0, @max(0, bounds.content_w - rect.w));
    s.y = std.math.clamp(s.y, 0, @max(0, bounds.content_h - rect.h));

    var result: Result = .{ .zoom = z, .page = current(view, s.y + rect.h / 2, z, gap), .count = counted };
    const inner: f32 = @floatCast(@max(rect.w - 2 * gap - bar, widest * z));
    // The pages in view, and their paper.
    var shown: std.ArrayList(struct { k: usize, paper: Rect }) = .empty;
    var y: f64 = gap;
    for (0..n) |k| {
        const size = view.doc.pageSize(k);
        const w = finite(size.w) * z;
        const h = finite(size.h) * z;
        defer y += h + gap;
        const top: f32 = @floatCast(y - s.y);
        if (top >= rect.h or top + h <= 0) continue;
        try shown.append(f.arena, .{ .k = k, .paper = .{ .x = @round(rect.x - @as(f32, @floatCast(s.x)) + gap + (inner - w) / 2), .y = @round(rect.y + top), .w = w, .h = h } });
    }
    const want = try f.arena.alloc(usize, shown.items.len);
    for (shown.items, want) |sp, *k| k.* = sp.k;
    const off_thread = try exchange(view, f, want, opts.find.len > 0);
    const pages = try f.arena.alloc(Shown, shown.items.len);
    // Room for every page shown: `pageOf` doesn't grow the map, so the
    // pointers taken stay where the pages are.
    if (!off_thread) try view.kept.ensureUnusedCapacity(view.gpa, @intCast(shown.items.len));
    for (shown.items, pages) |sp, *pg| {
        // Off the frame's thread a page not in yet is a blank sheet.
        var waiting = false;
        const page = if (!off_thread) try pageOf(view, f.serial, sp.k) else if (view.kept.getPtr(sp.k)) |kp| blk: {
            kp.used = f.serial;
            break :blk if (kp.page) |*p| p else null;
        } else blk: {
            waiting = true;
            break :blk null;
        };
        pg.* = .{ .k = sp.k, .paper = sp.paper, .page = page, .waiting = waiting, .layout = if (page) |p| try p.layout(f.arena) else null };
    }
    try select(f, id, i, view, pages, in_view_at);
    // The view holds the selected page's text and caret (else the page
    // in view's): what the Edit menu and screen readers read from the
    // focused node.
    // ponytail: zui has no page role (AT-SPI's ROLE_PAGE, Evince's); a
    // page is a read-only document inside the view's.
    var outer_text: []const u8 = "";
    var outer_caret: ?@import("../core/semantics.zig").Caret = null;
    for (pages) |pg| if (pg.layout) |l| {
        if (view.selection) |sel| if (sel.page == pg.k) {
            outer_text = l.text;
            outer_caret = .of(sel.caret, sel.anchor, l.text.len);
            break;
        };
        if (pg.k == result.page and outer_caret == null) outer_text = l.text;
    };
    // Its page out of view but kept: read from there.
    if (outer_caret == null) if (view.selection) |sel| if (try keptText(view, f.arena, sel.page)) |t| {
        outer_text = t;
        outer_caret = .of(sel.caret, sel.anchor, t.len);
    };
    try f.beginNode(.{ .id = id, .role = .document, .label = opts.label, .value = outer_text, .bounds = rect, .read_only = true, .caret = outer_caret });
    try s.begin(f, rect);
    for (pages) |pg| {
        const k = pg.k;
        const paper = pg.paper;
        const waiting = pg.waiting;
        var text: []const u8 = "";
        var caret: ?@import("../core/semantics.zig").Caret = null;
        if (pg.page) |p| {
            const l = pg.layout.?;
            text = l.text;
            var under: std.ArrayList(DrawList.Command) = .empty;
            if (view.selection) |sel| if (sel.page == k) {
                caret = .of(sel.caret, sel.anchor, text.len);
                // Paper is white whatever the theme: the light theme's
                // selection color (high contrast's at high contrast),
                // under the text.
                const Theme = @import("../core/theme.zig").Theme;
                const color = if (f.theme.level == .aaa) Theme.light.highContrast().colors.selection else Theme.light.colors.selection;
                const onto = p.fitFor(paper);
                for (try l.boxes(f.arena, @min(sel.anchor, sel.caret), @max(sel.anchor, sel.caret))) |b| {
                    const a = onto.apply(.{ .x = b.x, .y = b.y });
                    const z2 = onto.apply(.{ .x = b.x + b.w, .y = b.y + b.h });
                    try under.append(f.arena, .{ .rect = .{ .bounds = .{ .x = @min(a.x, z2.x), .y = @min(a.y, z2.y), .w = @abs(z2.x - a.x), .h = @abs(z2.y - a.y) }, .color = color } });
                }
            };
            if (opts.find.len > 0) result.matches += try mark(f, view, k, p, l, paper, opts, &under);
            try p.drawOver(paper, f, under.items);
        } else try f.draw(.{ .rect = .{ .bounds = paper, .color = .{ .r = 255, .g = 255, .b = 255 } } });
        try f.beginNode(.{ .role = .document, .label = try std.fmt.allocPrint(f.arena, "Page {d} of {d}", .{ k + 1, n }), .value = text, .bounds = paper, .busy = waiting, .caret = caret orelse matchCaret(view, k, opts, text.len), .read_only = true });
        if (waiting) {
            // Coming: a spinner on its sheet, so it isn't taken for empty.
            result.pending += 1;
            const d = @min(@round(24 * f.scale), @min(paper.w, paper.h));
            try progress.spinner(f, .{ .x = @round(paper.x + (paper.w - d) / 2), .y = @round(paper.y + (paper.h - d) / 2), .w = d, .h = d }, .{ .label = "Loading" });
        }
        f.endNode();
    }
    try s.end(f);
    try s.bars(f, scroll_id, bounds, f.theme.scrollbar());
    if (i.focused) try common.focusRing(f, rect, 0);
    f.endNode();
    try forget(view, f.serial);
    return result;
}

/// A page in view this frame: its paper, the page read (null: not yet,
/// or it can't be) and its text's layout.
const Shown = struct { k: usize, paper: Rect, page: ?*const pdf.Page, waiting: bool, layout: ?pdf.TextLayout };

/// Page `pg`'s text byte nearest the window point (`x`, `y`); null
/// without text.
fn hitOn(pg: Shown, x: f32, y: f32) ?usize {
    const l = pg.layout orelse return null;
    const back = pg.page.?.fitFor(pg.paper).inverse() orelse return null;
    return l.hit(back.apply(.{ .x = x, .y = y }));
}

/// Whether the window point (`x`, `y`) is over page `pg`'s text.
fn overText(f: *Ui.Frame, pg: Shown, x: f32, y: f32) error{OutOfMemory}!bool {
    const l = pg.layout orelse return false;
    if (!inside(pg.paper, x, y)) return false;
    const back = pg.page.?.fitFor(pg.paper).inverse() orelse return false;
    const at = back.apply(.{ .x = x, .y = y });
    for (try l.boxes(f.arena, 0, l.text.len)) |b| if (inside(b, at.x, at.y)) return true;
    return false;
}

fn inside(r: Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

/// The frame's selecting, in event order (#904): presses on a page's
/// text place the caret, double and triple ones a word and a line, Shift
/// extends, a drag moves the caret; keys sent to the view: Ctrl+A the
// ponytail: no caret navigation (Evince's F7, Shift+arrows): part of a
// page is selected with the pointer only; a drag past the view's edge
// doesn't scroll.
/// page in view (`in_view`), Ctrl+C copies, Escape clears.
/// Page `k`'s text when it's kept and read, in `a`; null otherwise.
fn keptText(view: *const PdfView, a: std.mem.Allocator, k: usize) error{OutOfMemory}!?[]const u8 {
    const kp = view.kept.getPtr(k) orelse return null;
    const page = if (kp.page) |*p| p else return null;
    return (try page.layout(a)).text;
}

fn select(f: *Ui.Frame, id: @import("../core/id.zig").Id, i: @import("../core/input.zig").Interaction, view: *PdfView, pages: []const Shown, in_view_at: []const usize) error{OutOfMemory}!void {
    for (f.events, 0..) |e, n| switch (e) {
        .pointer_button => |raw| if (raw.button == .left) {
            if (!raw.pressed) {
                view.dragging = false;
                continue;
            }
            const ours = if (f.targets.len == f.events.len) f.targets[n] == id else i.pressed;
            if (!ours) continue;
            // In the space the pages are laid out in (review of #997).
            const q = f.layoutPoint(.{ .x = raw.x, .y = raw.y }) orelse continue;
            var b = raw;
            b.x = q.x;
            b.y = q.y;
            const pg = for (pages) |pg| {
                if (inside(pg.paper, b.x, b.y)) break pg;
            } else null;
            const at = if (pg) |p| hitOn(p, b.x, b.y) else null;
            if (at == null) {
                view.selection = null;
                view.dragging = false;
                view.clicks = 0;
                continue;
            }
            const text = pg.?.layout.?.text;
            const near = 3 * f.scale;
            const again = !b.mods.shift and view.clicks > 0 and b.time != 0 and b.time -% view.click_time <= common.doubleClickMs(f) and
                @abs(b.x - view.click_at[0]) <= near and @abs(b.y - view.click_at[1]) <= near;
            view.clicks = if (again) view.clicks % 3 + 1 else 1;
            view.click_time = b.time;
            view.click_at = .{ b.x, b.y };
            // ponytail: a drag after a double or triple click keeps the
            // selection, as the text field's.
            view.dragging = view.clicks == 1;
            const k = pg.?.k;
            view.selection = switch (view.clicks) {
                1 => .{ .page = k, .caret = at.?, .anchor = if (b.mods.shift) if (view.selection) |s| (if (s.page == k) s.anchor else at.?) else at.? else at.? },
                2 => blk: {
                    const w = edit.wordAround(text, at.?);
                    break :blk .{ .page = k, .anchor = w[0], .caret = w[1] };
                },
                else => blk: {
                    const lo = if (std.mem.lastIndexOfScalar(u8, text[0..at.?], '\n')) |j| j + 1 else 0;
                    const hi = std.mem.indexOfScalarPos(u8, text, at.?, '\n') orelse text.len;
                    break :blk .{ .page = k, .anchor = lo, .caret = hi };
                },
            };
        },
        .pointer_motion => |raw| if (view.dragging) if (view.selection) |*sel| {
            const m = f.layoutPoint(raw) orelse continue;
            for (pages) |pg| if (pg.k == sel.page) {
                if (hitOn(pg, m.x, m.y)) |at| sel.caret = at;
            };
        },
        .key => |k| if (k.pressed and common.sentTo(f, n, id, i)) {
            const m = k.mods;
            if (m.ctrl and !m.alt and !m.shift and !m.super and k.sym == .a) {
                const k_in = in_view_at[n];
                const shown_len: ?usize = for (pages) |pg| {
                    if (pg.k == k_in) if (pg.layout) |l| break l.text.len;
                } else null;
                const len = shown_len orelse if (try keptText(view, f.arena, k_in)) |t| t.len else null;
                if (len) |l| view.selection = .{ .page = k_in, .anchor = 0, .caret = l };
            } else if (m.ctrl and !m.alt and !m.shift and !m.super and k.sym == .c) {
                if (try view.selectedText(f.arena)) |t| if (t.len > 0) {
                    _ = try f.copy(t);
                };
            } else if (k.sym == .escape and !m.ctrl and !m.alt and !m.shift and !m.super and !f.escape_taken) {
                const t = try view.selectedText(f.arena);
                if (t != null and t.?.len > 0) {
                    view.selection = null;
                    f.escape_taken = true;
                }
            }
        },
        else => {},
    };
    if (!i.active) view.dragging = false;
    if (!view.dragging) if (view.selection) |sel| {
        const t = (try view.selectedText(f.arena)) orelse "";
        try common.offerPrimary(f, &view.primary, t, @min(sel.anchor, sel.caret));
    } else {
        // None: the same text selected again is offered again.
        view.primary = 0;
    };
    // An I-beam over text.
    if (view.dragging) {
        f.cursor = .text;
    } else if (i.hovered) if (f.pointer) |raw| if (f.layoutPoint(raw)) |p| for (pages) |pg| if (try overText(f, pg, p.x, p.y)) {
        f.cursor = .text;
        break;
    };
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
        view.pages_read += 1;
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

/// Adds a mark under each place the find shows on page `k` (`p`, its
/// text laid out as `l`, drawn into `paper`) to `under`: a box per span
/// it covers, the current match stronger. How many.
fn mark(f: *Ui.Frame, view: *const PdfView, k: usize, p: *const pdf.Page, l: pdf.TextLayout, paper: Rect, opts: Options, under: *std.ArrayList(DrawList.Command)) error{OutOfMemory}!usize {
    const onto = p.fitFor(paper);
    var count: usize = 0;
    var from: usize = 0;
    // Paper is white whatever the theme: the light theme's accent (high
    // contrast's at high contrast); the current match outlined too.
    const Theme = @import("../core/theme.zig").Theme;
    const accent = if (f.theme.level == .aaa) Theme.light.highContrast().colors.accent else Theme.light.colors.accent;
    // Matches and pieces both in the text's order: walked together.
    var first: usize = 0;
    while (nextMatch(l.text, opts, from)) |at| : (from = at + opts.find.len) {
        count += 1;
        const now = if (view.current_match) |c| c.page == k and c.at == at else false;
        while (first < l.pieces.len and l.pieces[first].start + l.pieces[first].len <= at) first += 1;
        const rest: pdf.TextLayout = .{ .text = l.text, .pieces = l.pieces[first..] };
        for (try rest.boxes(f.arena, at, at + opts.find.len)) |b| {
            const a = onto.apply(.{ .x = b.x, .y = b.y });
            const e = onto.apply(.{ .x = b.x + b.w, .y = b.y + b.h });
            const r: Rect = .{ .x = @min(a.x, e.x), .y = @min(a.y, e.y), .w = @abs(e.x - a.x), .h = @abs(e.y - a.y) };
            try under.append(f.arena, .{ .rect = .{ .bounds = r, .color = accent.fade(if (now) 0.7 else 0.35) } });
            if (now) try under.append(f.arena, .{ .border = .{ .bounds = r, .color = accent, .width = @max(1, @round(f.scale)) } });
        }
    }
    return count;
}

/// Pages counted a frame (a query changed recounts them all).
const counts_a_frame = 64;

/// The current match as page `k`'s caret, for screen readers (as GTK's
/// search selects it).
fn matchCaret(view: *const PdfView, k: usize, opts: Options, len: usize) ?@import("../core/semantics.zig").Caret {
    const m = view.current_match orelse return null;
    if (m.page != k or opts.find.len == 0) return null;
    return .of(m.at + opts.find.len, m.at, len);
}

/// The most matches counted through a document.
// ponytail: past it the count stops; ASCII case folding, no regex, no
// match across lines (the query has no newline).
pub const max_matches = 100_000;

/// Pages whose text a frame reads for find without an Io.
const texts_a_frame = 4;

/// Where the find next shows in `text` from byte `from`, as `opts` asks
/// (case, whole word).
fn nextMatch(text: []const u8, opts: Options, from: usize) ?usize {
    const q = opts.find;
    if (q.len == 0) return null;
    var i = from;
    while (i + q.len <= text.len) {
        const at = (if (opts.match_case) std.mem.indexOfPos(u8, text, i, q) else std.ascii.findIgnoreCasePos(text, i, q)) orelse return null;
        if (!opts.whole_word or ((at == 0 or !wordByte(text[at - 1])) and (at + q.len == text.len or !wordByte(text[at + q.len])))) return at;
        i = at + 1;
    }
    return null;
}

fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn countIn(text: []const u8, opts: Options) u32 {
    var n: u32 = 0;
    var from: usize = 0;
    while (nextMatch(text, opts, from)) |at| : (from = at + opts.find.len) {
        n += 1;
        if (n == max_matches) break;
    }
    return n;
}

/// The find through the whole document (#905): pages' texts read (here
/// a few a frame without an Io), counted, a step taken and its match
/// scrolled into view. The count for a find bar.
fn findIn(f: *Ui.Frame, view: *PdfView, opts: Options, rect: Rect, s: *Scroll, z: f32, gap: f32) error{OutOfMemory}!find_bar.Count {
    if (opts.find.len == 0) {
        view.current_match = null;
        view.steps_len = 0;
        view.reveal = false;
        // The texts go with the find.
        for (view.texts) |t| if (t) |x| view.gpa.free(x);
        view.gpa.free(view.texts);
        view.gpa.free(view.counts);
        view.texts = &.{};
        view.counts = &.{};
        return .{};
    }
    const n = view.doc.pageCount();
    if (view.texts.len != n) {
        const texts = try view.gpa.alloc(?[]u8, n);
        errdefer view.gpa.free(texts);
        const counts = try view.gpa.alloc(?u32, n);
        @memset(texts, null);
        @memset(counts, null);
        view.texts = texts;
        view.counts = counts;
        view.count_key = 0;
    }
    // The pages read already give their text: a step starts where one is.
    var kept = view.kept.iterator();
    while (kept.next()) |e| if (e.key_ptr.* < n and view.texts[e.key_ptr.*] == null) if (e.value_ptr.page) |*p| {
        const t = try p.text(view.gpa);
        view.texts[e.key_ptr.*] = t;
    };
    if (f.io == null or f.waker == null or view.reader_refused) {
        var read: usize = 0;
        for (view.texts, 0..) |*t, k| if (t.* == null) {
            if (read == texts_a_frame) {
                f.redrawIn(0);
                break;
            }
            read += 1;
            t.* = view.doc.textOf(view.gpa, k) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => &.{},
            };
        };
    }
    var h = std.hash.Wyhash.init(0);
    h.update(opts.find);
    h.update(&.{ @intFromBool(opts.match_case), @intFromBool(opts.whole_word) });
    const key = h.final() | 1;
    if (key != view.count_key) {
        @memset(view.counts, null);
        view.count_key = key;
        view.current_match = null;
    }
    var count: find_bar.Count = .{};
    var counted: usize = 0;
    for (view.texts, view.counts) |t, *c| {
        const text = t orelse {
            count.searching = true;
            continue;
        };
        if (c.* == null) {
            if (counted == counts_a_frame) {
                count.searching = true;
                f.redrawIn(0);
                continue;
            }
            counted += 1;
            c.* = countIn(text, opts);
        }
        count.total += c.*.?;
    }
    count.total = @min(count.total, max_matches);
    // A step finding nothing while pages are still read waits for them,
    // and those after it; once all are in, nothing is nothing.
    var stepped: usize = 0;
    for (view.steps[0..view.steps_len]) |dir| {
        const start: PdfView.Match = view.current_match orelse .{ .page = current(view, s.y + rect.h / 2, z, gap), .at = 0 };
        if (stepFrom(view, opts, start, dir, view.current_match != null)) |m| {
            view.current_match = m;
            view.reveal = true;
        } else if (count.searching) break;
        stepped += 1;
    }
    std.mem.copyForwards(PdfView.Direction, view.steps[0..], view.steps[stepped..view.steps_len]);
    view.steps_len -= stepped;
    // Into view: its line a third of the way down; its page's top till
    // that page is read, then its line.
    if (view.reveal) if (view.current_match) |m| {
        s.y = pageTop(view, z, gap, m.page) - gap;
        if (view.kept.getPtr(m.page)) |kp| {
            view.reveal = false;
            if (kp.page) |*p| {
                const l = try p.layout(f.arena);
                const b = try l.boxes(f.arena, m.at, m.at + opts.find.len);
                if (b.len > 0) {
                    s.y = pageTop(view, z, gap, m.page) + b[0].y * z - rect.h / 3;
                    s.x = gap + (b[0].x + b[0].w / 2) * z - rect.w / 2;
                }
            }
        }
    };
    if (view.current_match) |m| {
        var at: usize = 0;
        for (view.counts[0..m.page]) |c| at += c orelse 0;
        var from: usize = 0;
        const text = view.texts[m.page].?;
        while (nextMatch(text, opts, from)) |x| : (from = x + opts.find.len) {
            if (x >= m.at) break;
            at += 1;
        }
        count.current = if (count.total > 0) @min(at, count.total - 1) else null;
    }
    return count;
}

/// The match after (or before) `start`, through the pages read, wrapping;
/// `strict`: not `start` itself.
fn stepFrom(view: *const PdfView, opts: Options, start: PdfView.Match, dir: PdfView.Direction, strict: bool) ?PdfView.Match {
    const n = view.texts.len;
    if (n == 0) return null;
    var k: usize = 0;
    while (k <= n) : (k += 1) {
        const page = switch (dir) {
            .next => (start.page + k) % n,
            .previous => (start.page + n - k % n) % n,
        };
        const text = view.texts[page] orelse continue;
        switch (dir) {
            .next => {
                const from = if (k == 0) start.at + (if (strict) opts.find.len else 0) else 0;
                if (nextMatch(text, opts, from)) |at| {
                    if (k == n and at >= start.at + @intFromBool(strict)) return null;
                    return .{ .page = page, .at = at };
                }
            },
            .previous => {
                var last: ?usize = null;
                var from: usize = 0;
                while (nextMatch(text, opts, from)) |at| : (from = at + opts.find.len) {
                    if (k == 0 and (at > start.at or (strict and at == start.at))) break;
                    last = at;
                }
                if (last) |at| return .{ .page = page, .at = at };
            },
        }
    }
    return null;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const test_pdf = @import("../media/pdf/test_pdf.zig");
const golden = @import("../render/golden.zig");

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

/// `n` short pages, each with a line of text: many in view at once.
fn shortPages(n: usize) ![]u8 {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const al = a.allocator();
    var objs: std.ArrayList([]const u8) = .empty;
    var kids: std.ArrayList(u8) = .empty;
    for (0..n) |i| try kids.print(al, "{d} 0 R ", .{4 + i});
    try objs.append(al, "<< /Type /Catalog /Pages 2 0 R >>");
    try objs.append(al, try std.fmt.allocPrint(al, "<< /Type /Pages /Kids [{s}] /Count {d} /MediaBox [0 0 200 4] /Resources << /Font << /F1 3 0 R >> >> >>", .{ kids.items, n }));
    try objs.append(al, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
    for (0..n) |i| try objs.append(al, try std.fmt.allocPrint(al, "<< /Type /Page /Parent 2 0 R /Contents {d} 0 R >>", .{4 + n + i}));
    const body = "BT /F1 3 Tf 2 1 Td (x) Tj ET";
    for (0..n) |_| try objs.append(al, try std.fmt.allocPrint(al, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ body.len, body }));
    return test_pdf.build(testing.allocator, .{ .objects = objs.items });
}

const Fixture = struct {
    t: t_ui.TestUi = undefined,
    bytes: []u8 = &.{},
    doc: pdf.Document = undefined,
    view: PdfView = undefined,
    f: Ui.Frame = undefined,
    last: Result = .{},
    opts: Options = .{ .label = "Report" },
    /// Frames given an Io, as `run`'s are: pages read off the frame's
    /// thread.
    io: bool = false,
    clip: t_ui.FakeClipboard = .{},
    prim: t_ui.FakeClipboard = .{},
    /// The view built through this (review of #997), in a wider window.
    moved: ?@import("../render/path.zig").Transform = null,

    fn init(x: *Fixture) !void {
        return x.initWith(try threePages());
    }

    /// Over `bytes` (the fixture's to free).
    fn initWith(x: *Fixture, bytes: []u8) !void {
        x.* = .{};
        try x.t.init();
        x.bytes = bytes;
        x.doc = try pdf.Document.open(testing.allocator, x.bytes, .{});
        x.view = .init(testing.allocator, &x.doc);
    }

    fn deinit(x: *Fixture) void {
        x.view.deinit();
        x.doc.deinit();
        testing.allocator.free(x.bytes);
        x.clip.deinit();
        x.prim.deinit();
        x.t.deinit();
    }

    /// A frame: the view over 226 × 150 (a 200-point page fits at 1, with
    /// its gaps and the scrollbar).
    fn frame(x: *Fixture) !void {
        x.f = try x.t.frame(if (x.moved != null) 600 else 300, 200, 1);
        if (x.moved) |tr| try x.f.pushTransform(tr);
        if (x.io) {
            x.f.io = testing.io;
            x.f.waker = &x.t.ui.waker;
        }
        x.f.clipboard = x.clip.clipboard();
        x.f.primary = x.prim.clipboard();
        x.last = try pdfView(&x.f, @src(), .{ .x = 0, .y = 0, .w = 226, .h = 150 }, &x.view, x.opts);
        if (x.moved != null) try x.f.popTransform();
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
    // A document node, each page in view a document named by its number, its
    // text its value.
    var doc_node = false;
    var pages: usize = 0;
    for (x.f.semantics.nodes.items) |n| {
        if (n.role == .document and std.mem.eql(u8, n.label, "Report")) doc_node = true;
        if (n.role == .document and std.mem.eql(u8, n.label, "Page 1 of 3")) {
            pages += 1;
            try testing.expectEqualStrings("Hello World", n.value);
        }
    }
    try testing.expect(doc_node);
    try testing.expectEqual(1, pages);
}

fn pressAt(ui: *Ui, x: f32, y: f32, time: u32, mods: @import("../platform/key.zig").Mods) void {
    ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y, .time = time, .mods = mods } });
}

fn releaseAt(ui: *Ui, x: f32, y: f32, time: u32) void {
    ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y, .time = time } });
}

/// The first page's "Hello World": its baseline 58 down the view.
const line_y = 56;

fn selected(x: *Fixture) ![]const u8 {
    return (try x.view.selectedText(x.f.arena)) orelse "";
}

test "#904: a drag selects a page's text, Ctrl+C in the same frame copies it; offered as the primary selection, drawn in the selection color" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    pressAt(&x.t.ui, 20, line_y, 1000, .{});
    releaseAt(&x.t.ui, 205, line_y, 1100);
    t_ui.keyWith(&x.t.ui, .c, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqualStrings("Hello World", try selected(&x));
    try testing.expectEqualStrings("Hello World", x.clip.text.items);
    try testing.expectEqualStrings("Hello World", x.prim.text.items);
    var marked = false;
    for (x.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, @import("../core/theme.zig").Theme.light.colors.selection)) {
        marked = true;
        try testing.expect(c.rect.bounds.x >= 8 + 19 and c.rect.bounds.y > 8 and c.rect.bounds.y + c.rect.bounds.h < 8 + 100);
    };
    try testing.expect(marked);
    // The page a document with its caret: AT-SPI's Text.
    var page = false;
    for (x.f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Page 1 of 3")) {
        page = true;
        try testing.expectEqual(.document, n.role);
        try testing.expectEqual(11, n.caret.?.at);
        try testing.expectEqual(0, n.caret.?.anchor);
    };
    try testing.expect(page);
    // Part of it: from inside "World" back to its start.
    pressAt(&x.t.ui, 200, line_y, 5000, .{});
    releaseAt(&x.t.ui, 20, line_y, 5100);
    try x.frame();
    try testing.expectEqualStrings("Hello World", try selected(&x));
}

test "#920 review: two steps in one frame go two matches on, in order" {
    var x: Fixture = undefined;
    try x.initWith(try findPages());
    defer x.deinit();
    x.opts.find = "hello";
    try x.frame();
    x.view.step(.next);
    try x.frame();
    const first = x.view.current_match.?;
    x.view.step(.next);
    x.view.step(.next);
    try x.frame();
    const third = x.view.current_match.?;
    x.view.step(.previous);
    x.view.step(.previous);
    try x.frame();
    try testing.expectEqual(first, x.view.current_match.?);
    try testing.expect(!std.meta.eql(first, third));
    x.view.step(.next);
    try x.frame();
    try testing.expect(!std.meta.eql(third, x.view.current_match.?)); // one on from the first
}

test "#920 review: the selected text is the caller's own, freed with its allocator" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    pressAt(&x.t.ui, 20, line_y, 1000, .{});
    releaseAt(&x.t.ui, 205, line_y, 1100);
    try x.frame();
    const t = (try x.view.selectedText(testing.allocator)).?;
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Hello World", t);
}

test "#920 review: many pages read in one frame draw from where they're kept, not where they were before the map grew" {
    var x: Fixture = undefined;
    try x.initWith(try shortPages(14));
    defer x.deinit();
    try x.frame();
    var papers: usize = 0;
    for (x.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, @import("../render/color.zig").Color{ .r = 255, .g = 255, .b = 255 })) {
        papers += 1;
    };
    try testing.expect(x.view.kept.count() >= 10);
    try testing.expectEqual(x.view.kept.count(), papers);
}

test "#920 review: the same text selected again after the selection was cleared is offered as the primary selection again" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    pressAt(&x.t.ui, 20, line_y, 1000, .{});
    releaseAt(&x.t.ui, 205, line_y, 1100);
    try x.frame();
    try testing.expectEqualStrings("Hello World", x.prim.text.items);
    x.view.selection = null;
    try x.frame();
    x.prim.text.clearRetainingCapacity(); // another app took it meanwhile
    pressAt(&x.t.ui, 20, line_y, 5000, .{});
    releaseAt(&x.t.ui, 205, line_y, 5100);
    try x.frame();
    try testing.expectEqualStrings("Hello World", x.prim.text.items);
}

test "review of #997: a view moved by a transform selects the text drawn under a drag and a double click, the I-beam over it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.moved = .translation(100, 0);
    try x.frame();
    // Drawn 100 px right of where it's laid out.
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 140, .y = line_y } });
    try x.frame();
    try testing.expectEqual(.text, x.f.cursor);
    pressAt(&x.t.ui, 120, line_y, 1000, .{});
    releaseAt(&x.t.ui, 305, line_y, 1100);
    try x.frame();
    try testing.expectEqualStrings("Hello World", try selected(&x));
    for ([_]u32{ 2000, 2100 }) |time| {
        pressAt(&x.t.ui, 175, line_y, time, .{});
        releaseAt(&x.t.ui, 175, line_y, time + 10);
        try x.frame();
    }
    try testing.expectEqualStrings("World", try selected(&x));
}

test "#904: a double click picks a word, a triple the line; Shift+click extends; Ctrl+A the page in view; Escape clears" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    t_ui.click(&x.t.ui, 75, line_y);
    try x.frame();
    const at = x.view.selection.?.caret;
    // A click a frame (#534).
    for ([_]u32{ 1000, 1100 }) |time| {
        pressAt(&x.t.ui, 75, line_y, time, .{});
        releaseAt(&x.t.ui, 75, line_y, time + 10);
        try x.frame();
    }
    try testing.expectEqualStrings("World", try selected(&x));
    pressAt(&x.t.ui, 75, line_y, 1200, .{});
    releaseAt(&x.t.ui, 75, line_y, 1210);
    try x.frame();
    try testing.expectEqualStrings("Hello World", try selected(&x));
    t_ui.key(&x.t.ui, .escape);
    try x.frame();
    try testing.expectEqualStrings("", try selected(&x));
    try testing.expect(x.f.escape_taken);
    // Escape again isn't the view's.
    t_ui.key(&x.t.ui, .escape);
    try x.frame();
    try testing.expect(!x.f.escape_taken);
    pressAt(&x.t.ui, 20, line_y, 5000, .{});
    releaseAt(&x.t.ui, 20, line_y, 5010);
    pressAt(&x.t.ui, 75, line_y, 8000, .{ .shift = true });
    releaseAt(&x.t.ui, 75, line_y, 8010);
    try x.frame();
    try x.frame();
    try testing.expectEqualStrings("Hello World"[0..at], try selected(&x));
    t_ui.keyWith(&x.t.ui, .a, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqualStrings("Hello World", try selected(&x));
    // A press on a page with no text, or off the pages, clears it.
    t_ui.click(&x.t.ui, 4, 4);
    try x.frame();
    try testing.expectEqualStrings("", try selected(&x));
}

test "golden: a PDF view with a word selected, dark, light and high contrast" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    x.view.selection = .{ .page = 0, .anchor = 0, .caret = 5 };
    const Theme = @import("../core/theme.zig").Theme;
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "pdf_view_selection_dark", "pdf_view_selection_light", "pdf_view_selection_high_contrast" }, 0..) |gname, k| {
        x.t.ui.theme = themes[k];
        var f = try x.t.frame(226, 116, 1);
        _ = try pdfView(&f, @src(), .{ .x = 0, .y = 0, .w = 226, .h = 116 }, &x.view, x.opts);
        const bm = try x.t.render(&f);
        defer testing.allocator.free(bm.pixels);
        try golden.expectMatches(bm, gname);
    }
}

test "review of #904: the view and its pages are read-only; the focused view holds the selected page's text and caret, so the Edit menu reads it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    pressAt(&x.t.ui, 20, line_y, 1000, .{});
    releaseAt(&x.t.ui, 205, line_y, 1100);
    try x.frame();
    try x.frame();
    for (x.f.semantics.nodes.items) |n| if (n.role == .document) try testing.expect(n.state.read_only);
    const outer = for (x.f.semantics.nodes.items) |n| {
        if (std.mem.eql(u8, n.label, "Report")) break n;
    } else unreachable;
    try testing.expectEqualStrings("Hello World", outer.value);
    try testing.expectEqual(11, outer.caret.?.at);
    // `Ui.editCaps` reads that: a read-only document with a selection
    // copies and selects all, takes no paste (its own test).
}

test "review of #904: Ctrl+C copies a selection scrolled out of view; a quick Shift+click extends, never a double click" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    pressAt(&x.t.ui, 20, line_y, 1000, .{});
    releaseAt(&x.t.ui, 20, line_y, 1010);
    try x.frame();
    pressAt(&x.t.ui, 205, line_y, 1100, .{ .shift = true });
    releaseAt(&x.t.ui, 205, line_y, 1110);
    try x.frame();
    try testing.expectEqualStrings("Hello World", try selected(&x));
    // Shift at the same place soon after: still a caret, not a word.
    pressAt(&x.t.ui, 75, line_y, 2000, .{});
    releaseAt(&x.t.ui, 75, line_y, 2010);
    try x.frame();
    pressAt(&x.t.ui, 76, line_y, 2100, .{ .shift = true });
    releaseAt(&x.t.ui, 76, line_y, 2110);
    try x.frame();
    try testing.expect((try selected(&x)).len <= 1);
    t_ui.keyWith(&x.t.ui, .a, .{ .ctrl = true });
    try x.frame();
    t_ui.key(&x.t.ui, .end);
    try x.frame();
    try testing.expectEqual(2, x.last.page);
    t_ui.keyWith(&x.t.ui, .c, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqualStrings("Hello World", x.clip.text.items);
}

test "#920 review: Ctrl+A then End in one frame selects the page in view at Ctrl+A; Ctrl+C after copies it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    t_ui.click(&x.t.ui, 75, line_y);
    try x.frame();
    t_ui.keyWith(&x.t.ui, .a, .{ .ctrl = true });
    t_ui.key(&x.t.ui, .end);
    t_ui.keyWith(&x.t.ui, .c, .{ .ctrl = true });
    try x.frame();
    try testing.expectEqual(2, x.last.page);
    try testing.expectEqualStrings("Hello World", try selected(&x));
    try testing.expectEqualStrings("Hello World", x.clip.text.items);
}

test "#920 review: a selection scrolled out of view, its page kept, is still the focused view's text and caret" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    pressAt(&x.t.ui, 20, line_y, 1000, .{});
    releaseAt(&x.t.ui, 205, line_y, 1100);
    try x.frame();
    t_ui.key(&x.t.ui, .end);
    try x.frame();
    try x.frame();
    try testing.expectEqual(2, x.last.page);
    const outer = for (x.f.semantics.nodes.items) |n| {
        if (std.mem.eql(u8, n.label, "Report")) break n;
    } else unreachable;
    try testing.expectEqualStrings("Hello World", outer.value);
    try testing.expectEqual(11, outer.caret.?.at);
}

test "#904: the I-beam over a page's text, not over its blank paper" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 40, .y = line_y } });
    try x.frame();
    try testing.expectEqual(.text, x.f.cursor);
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 150, .y = 100 } });
    try x.frame();
    try testing.expectEqual(.default, x.f.cursor);
}

/// Three pages to search: "hello" and " world" two spans of one line
/// over "Hello again"; "say hello"; "worldly HELLO".
fn findPages() ![]u8 {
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
        "<< /Type /Page /Parent 2 0 R /Contents 9 0 R >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        try stream(a.allocator(), "BT /F1 10 Tf 20 50 Td (hello) Tj ( world) Tj 0 -20 Td (Hello again) Tj ET"),
        try stream(a.allocator(), "BT /F1 10 Tf 20 50 Td (say hello) Tj ET"),
        try stream(a.allocator(), "BT /F1 10 Tf 20 50 Td (worldly HELLO) Tj ET"),
    } });
}

const semantics_Caret = @import("../core/semantics.zig").Caret;

fn markColor(f: *const Ui.Frame) @import("../render/color.zig").Color {
    const Theme = @import("../core/theme.zig").Theme;
    return if (f.theme.level == .aaa) Theme.light.highContrast().colors.accent else Theme.light.colors.accent;
}

test "#905 review: matches don't overlap" {
    try testing.expectEqual(1, countIn("aaa", .{ .find = "aa" }));
    try testing.expectEqual(2, countIn("aaaa", .{ .find = "aa" }));
}

fn marksOf(f: *const Ui.Frame, alpha: f32) usize {
    var n: usize = 0;
    for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, markColor(f).fade(alpha))) {
        n += 1;
    };
    return n;
}

test "#905: find counts through the whole document, pages not in view too; case and whole word" {
    var x: Fixture = undefined;
    try x.initWith(try findPages());
    defer x.deinit();
    x.opts.find = "hello";
    try x.frame();
    try testing.expectEqual(find_bar.Count{ .total = 4 }, x.last.count);
    x.opts.match_case = true;
    try x.frame();
    try testing.expectEqual(find_bar.Count{ .total = 2 }, x.last.count);
    x.opts.match_case = false;
    x.opts.find = "world";
    try x.frame();
    try testing.expectEqual(2, x.last.count.total);
    x.opts.whole_word = true;
    try x.frame();
    try testing.expectEqual(1, x.last.count.total);
    x.opts.find = "orld"; // "w" before it
    try x.frame();
    try testing.expectEqual(0, x.last.count.total);
}

test "#905: without an Io a few pages' text a frame, another frame asked till all are in" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var objects: std.ArrayList([]const u8) = .empty;
    try objects.append(a.allocator(), "<< /Type /Catalog /Pages 2 0 R >>");
    try objects.append(a.allocator(), "<< /Type /Pages /Kids [4 0 R 5 0 R 6 0 R 7 0 R 8 0 R 9 0 R] /Count 6 /MediaBox [0 0 200 100] /Resources << /Font << /F1 3 0 R >> >> >>");
    try objects.append(a.allocator(), "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
    for (0..6) |_| try objects.append(a.allocator(), "<< /Type /Page /Parent 2 0 R /Contents 10 0 R >>");
    try objects.append(a.allocator(), "<< /Length 38 >>\nstream\nBT /F1 10 Tf 20 50 Td (hello) Tj ET\nendstream");
    var x: Fixture = undefined;
    try x.initWith(try test_pdf.build(testing.allocator, .{ .objects = objects.items }));
    defer x.deinit();
    x.opts.find = "hello";
    try x.frame();
    try testing.expectEqual(find_bar.Count{ .total = 4, .searching = true }, x.last.count);
    try testing.expectEqual(0, x.f.redraw_in.?);
    try x.frame();
    try testing.expectEqual(find_bar.Count{ .total = 6 }, x.last.count);
}

test "#905 review: a step starts at the page in view, its text taken from the page read, before the rest is in" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var objects: std.ArrayList([]const u8) = .empty;
    try objects.append(a.allocator(), "<< /Type /Catalog /Pages 2 0 R >>");
    try objects.append(a.allocator(), "<< /Type /Pages /Kids [4 0 R 5 0 R 6 0 R 7 0 R 8 0 R 9 0 R] /Count 6 /MediaBox [0 0 200 100] /Resources << /Font << /F1 3 0 R >> >> >>");
    try objects.append(a.allocator(), "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
    for (0..6) |_| try objects.append(a.allocator(), "<< /Type /Page /Parent 2 0 R /Contents 10 0 R >>");
    try objects.append(a.allocator(), "<< /Length 38 >>\nstream\nBT /F1 10 Tf 20 50 Td (hello) Tj ET\nendstream");
    var x: Fixture = undefined;
    try x.initWith(try test_pdf.build(testing.allocator, .{ .objects = objects.items }));
    defer x.deinit();
    try x.frame();
    t_ui.click(&x.t.ui, 100, 50);
    try x.frame();
    t_ui.key(&x.t.ui, .end);
    try x.frame();
    x.opts.find = "hello";
    x.view.step(.next);
    try x.frame();
    try testing.expect(x.view.current_match.?.page >= 4);
}

test "#920 review: a step before the page with the match is read waits for it, not dropped" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var objects: std.ArrayList([]const u8) = .empty;
    try objects.append(a.allocator(), "<< /Type /Catalog /Pages 2 0 R >>");
    try objects.append(a.allocator(), "<< /Type /Pages /Kids [4 0 R 5 0 R 6 0 R 7 0 R 8 0 R 9 0 R] /Count 6 /MediaBox [0 0 200 100] /Resources << /Font << /F1 3 0 R >> >> >>");
    try objects.append(a.allocator(), "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
    for (0..5) |_| try objects.append(a.allocator(), "<< /Type /Page /Parent 2 0 R /Contents 10 0 R >>");
    try objects.append(a.allocator(), "<< /Type /Page /Parent 2 0 R /Contents 11 0 R >>");
    try objects.append(a.allocator(), "<< /Length 38 >>\nstream\nBT /F1 10 Tf 20 50 Td (hello) Tj ET\nendstream");
    try objects.append(a.allocator(), "<< /Length 38 >>\nstream\nBT /F1 10 Tf 20 50 Td (world) Tj ET\nendstream");
    var x: Fixture = undefined;
    try x.initWith(try test_pdf.build(testing.allocator, .{ .objects = objects.items }));
    defer x.deinit();
    x.opts.find = "world";
    x.view.step(.next);
    try x.frame();
    try testing.expect(x.last.count.searching); // the last pages not in yet
    try x.frame();
    try testing.expectEqual(5, x.view.current_match.?.page);
}

test "#905: a match across two spans is marked on its glyphs, on both; the current one stronger" {
    var x: Fixture = undefined;
    try x.initWith(try findPages());
    defer x.deinit();
    x.opts.find = "o w";
    try x.frame();
    try testing.expectEqual(1, x.last.count.total);
    try testing.expectEqual(2, marksOf(&x.f, 0.35)); // a box on each span
    x.view.step(.next);
    try x.frame();
    try testing.expectEqual(0, x.last.count.current.?);
    try testing.expectEqual(0, marksOf(&x.f, 0.35));
    try testing.expectEqual(2, marksOf(&x.f, 0.7));
    // Not by shade alone: outlined too.
    var outlined: usize = 0;
    for (x.f.list.commands.items) |c| if (c == .border and std.meta.eql(c.border.color, markColor(&x.f))) {
        outlined += 1;
    };
    try testing.expectEqual(2, outlined);
    // A find cleared lets the texts go.
    // On the first line, right of "hell": past x = 8 + 20 + 15.
    for (x.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, markColor(&x.f).fade(0.7))) {
        try testing.expect(c.rect.bounds.x > 8 + 20 + 15 and c.rect.bounds.y > 8 + 35 and c.rect.bounds.y + c.rect.bounds.h < 8 + 55);
    };
    x.opts.find = "";
    try x.frame();
    try testing.expectEqual(0, x.view.texts.len);
}

test "#905: step goes through the matches in document order and wraps both ways, scrolling each into view" {
    var x: Fixture = undefined;
    try x.initWith(try findPages());
    defer x.deinit();
    x.opts.find = "hello";
    try x.frame();
    const want = [_]usize{ 0, 1, 2, 3, 0 };
    for (want) |k| {
        x.view.step(.next);
        try x.frame();
        try testing.expectEqual(k, x.last.count.current.?);
    }
    x.view.step(.previous);
    try x.frame();
    try testing.expectEqual(3, x.last.count.current.?);
    try testing.expectEqual(2, x.last.page); // scrolled to its page
    // Screen readers: the match is the page's caret ("worldly HELLO").
    var told = false;
    for (x.f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Page 3 of 3")) {
        told = true;
        try testing.expectEqual(semantics_Caret{ .at = 13, .anchor = 8 }, n.caret.?);
    };
    try testing.expect(told);
    // Another query: no current one.
    x.opts.find = "say";
    try x.frame();
    try testing.expectEqual(find_bar.Count{ .total = 1 }, x.last.count);
}

test "#905: off the frame's thread the count grows as pages come in, searching till all are; a query changed meanwhile counts anew" {
    var x: Fixture = undefined;
    try x.initWith(try findPages());
    defer x.deinit();
    x.io = true;
    x.view.holdReads();
    x.opts.find = "world";
    try x.frame();
    try testing.expect(x.last.count.searching);
    try testing.expectEqual(0, x.last.count.total);
    x.opts.find = "hello";
    try x.frame();
    x.view.releaseReads();
    var frames: usize = 0;
    while (x.last.count.searching) : (frames += 1) {
        try testing.expect(frames < 50);
        x.t.ui.waker.settle(testing.io);
        _ = x.t.ui.waker.take();
        try x.frame();
    }
    try testing.expectEqual(4, x.last.count.total);
}

test "#905: out of memory reading or counting: an error, nothing kept half, the count right once memory is back" {
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var x: Fixture = undefined;
        try x.initWith(try findPages());
        defer x.deinit();
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        x.view.gpa = failing.allocator();
        x.opts.find = "hello";
        const failed = if (x.frame()) false else |e| blk: {
            try testing.expectEqual(error.OutOfMemory, e);
            break :blk true;
        };
        if (failed) x.f.end() catch {};
        failing.fail_index = std.math.maxInt(usize);
        try x.frame();
        try testing.expectEqual(find_bar.Count{ .total = 4 }, x.last.count);
        if (!failed) break;
    }
}

test "#905: the view freed while a long document's text is read: it waits, nothing leaked" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var objects: std.ArrayList([]const u8) = .empty;
    try objects.append(a.allocator(), "<< /Type /Catalog /Pages 2 0 R >>");
    var kids: std.ArrayList(u8) = .empty;
    for (0..500) |k| try kids.print(a.allocator(), "{d} 0 R ", .{k + 4});
    try objects.append(a.allocator(), try std.fmt.allocPrint(a.allocator(), "<< /Type /Pages /Kids [{s}] /Count 500 /MediaBox [0 0 200 100] /Resources << /Font << /F1 3 0 R >> >> >>", .{kids.items}));
    try objects.append(a.allocator(), "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
    for (0..500) |_| try objects.append(a.allocator(), "<< /Type /Page /Parent 2 0 R /Contents 504 0 R >>");
    try objects.append(a.allocator(), "<< /Length 38 >>\nstream\nBT /F1 10 Tf 20 50 Td (hello) Tj ET\nendstream");
    var x: Fixture = undefined;
    try x.initWith(try test_pdf.build(testing.allocator, .{ .objects = objects.items }));
    defer x.deinit();
    x.io = true;
    x.opts.find = "hello";
    try x.frame();
    try testing.expect(x.last.count.searching);
}

test "#905: typing in a find bar and Enter in one frame finds and steps to the first match" {
    var x: Fixture = undefined;
    try x.initWith(try findPages());
    defer x.deinit();
    var find: find_bar.Find = .{};
    defer find.deinit(testing.allocator);
    const bar_src = @src();
    const view_src = @src();
    find.show(false);
    var f: Ui.Frame = undefined;
    for (0..2) |_| { // the field focused a frame on (#631)
        f = try x.t.frame(300, 260, 1);
        _ = try find_bar.findBar(&f, bar_src, .{ .x = 0, .y = 220, .w = 300, .h = 40 }, testing.allocator, &find, .{});
        _ = try pdfView(&f, view_src, .{ .x = 0, .y = 0, .w = 226, .h = 150 }, &x.view, .{ .find = find.query.items });
        try f.end();
        x.t.ui.clock_ms += 16;
    }
    t_ui.typeText(&x.t.ui, "hello");
    t_ui.key(&x.t.ui, .enter);
    f = try x.t.frame(300, 260, 1);
    const r = try find_bar.findBar(&f, bar_src, .{ .x = 0, .y = 220, .w = 300, .h = 40 }, testing.allocator, &find, .{});
    for (r.changes) |c| if (c == .next) x.view.step(.next);
    const got = try pdfView(&f, view_src, .{ .x = 0, .y = 0, .w = 226, .h = 150 }, &x.view, .{ .find = find.query.items });
    try f.end();
    try testing.expectEqual(find_bar.Count{ .current = 0, .total = 4 }, got.count);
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
    const accent = markColor(&x.f).fade(0.35);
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

fn busyPages(f: *const Ui.Frame) usize {
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| if (node.role == .document and node.state.busy) {
        n += 1;
    };
    return n;
}

test "#741: with an Io, pages are read off the frame's thread: a blank, busy sheet until they're in" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    x.io = true;
    try x.frame();
    try testing.expectEqual(0, x.view.pages_read); // none on the frame's thread
    try testing.expectEqual(2, (try x.papers()).len); // blank sheets
    try testing.expectEqual(2, busyPages(&x.f));
    try testing.expectEqual(2, x.last.pending); // matches may grow
    var spinners: usize = 0;
    for (x.f.semantics.nodes.items) |node| if (node.role == .progressbar and std.mem.eql(u8, node.label, "Loading")) {
        spinners += 1;
    };
    try testing.expectEqual(2, spinners); // not taken for empty pages
    x.t.ui.waker.settle(testing.io);
    try testing.expect(x.t.ui.waker.take()); // woken: they're in
    try x.frame();
    try testing.expectEqual(2, x.view.pages_read);
    try testing.expectEqual(0, busyPages(&x.f));
    try testing.expectEqual(0, x.last.pending);
    var text = false;
    for (x.f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Page 1 of 3")) {
        text = std.mem.eql(u8, n.value, "Hello World");
    };
    try testing.expect(text);
}

test "#741: a page that leaves view before its read starts isn't read" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    x.io = true;
    x.view.holdReads(); // the reader waits until let go
    try x.frame(); // the first two pages wanted
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 75 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 400, .steps_y = 0 } });
    try x.frame(); // the last two
    x.view.releaseReads();
    x.t.ui.waker.settle(testing.io);
    try x.frame();
    try testing.expect(x.view.kept.get(2) != null);
    try testing.expect(x.view.kept.get(0) == null); // scrolled past before its turn
    try testing.expectEqual(2, x.view.pages_read);
}

test "#741: the view freed with a read in flight waits for it, nothing leaked" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    x.io = true;
    x.view.holdReads();
    try x.frame();
    x.view.releaseReads();
    // `deinit` (in the fixture's) waits for the reader.
}

test "#741: out of memory off the frame's thread: nothing kept half, no frame asked, read again later" {
    const bytes = try threePages();
    defer testing.allocator.free(bytes);
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        // Used from the reader too: thread-safe, as the view asks.
        var locked: @import("../render/software.zig").Locked = .{ .child = fa.allocator() };
        var view: PdfView = .init(locked.allocator(), &doc);
        defer view.deinit();
        var res: anyerror!void = {};
        for (0..3) |_| {
            var f = try t.frame(300, 200, 1);
            f.io = testing.io;
            f.waker = &t.ui.waker;
            if (pdfView(&f, @src(), .{ .x = 0, .y = 0, .w = 226, .h = 150 }, &view, .{})) |_| {} else |err| res = err;
            try f.end();
            t.ui.waker.settle(testing.io);
        }
        if (res) |_| {} else |err| try testing.expectEqual(error.OutOfMemory, err);
        if (!fa.has_induced_failure) break;
    }
    try testing.expect(i > 5);
}

test "#741: under run, pages read off the frame's thread land in a later frame on their own" {
    const bytes = try threePages();
    defer testing.allocator.free(bytes);
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var w: @import("../platform/headless/Window.zig") = try .open(testing.allocator, 300, 200, 1);
    defer w.close();
    const App = struct {
        view: PdfView,
        busy_first: usize = 0,
        busy_last: usize = 0,
        frames: usize = 0,
        fn build(app: *@This(), f: *Ui.Frame) !void {
            _ = try pdfView(f, @src(), .{ .x = 0, .y = 0, .w = 226, .h = 150 }, &app.view, .{});
            app.frames += 1;
            if (app.frames == 1) app.busy_first = busyPages(f);
            app.busy_last = busyPages(f);
        }
    };
    var app: App = .{ .view = .init(testing.allocator, &doc) };
    defer app.view.deinit();
    ui.reduced_motion = true;
    // No time given: only the reader's wake asks for the frame they show in.
    try ui.run(testing.io, &w, &app, App.build);
    try testing.expectEqual(2, app.busy_first);
    try testing.expectEqual(0, app.busy_last);
    try testing.expectEqual(2, app.view.pages_read);
    try testing.expect(!ui.waker.busy()); // run returned with none on its Io
}
