// SPDX-License-Identifier: MIT

//! `zui.media.pdf`: reads PDF documents and draws their pages. Open a
//! document, ask its pages' sizes, run a page into a `Page` (what it
//! draws and the text it shows), and draw that into any rectangle as
//! draw list commands, at any zoom: pages are paths, not pixels.
//!
//! The layers below: `syntax` (objects), `filters` (stream encodings),
//! `File` (cross-references, objects, the page tree), `font`, `cmap`,
//! `encodings`, `function`, `colorspace`, `image`, `content` (the
//! operators), `crypt` (encryption).
//!
//! Spec: ISO 32000-1 (PDF 1.7), 12.5 Annotations; https://pdfa.org/resource/iso-32000-pdf/
//! (ISO 32000-2, PDF 2.0, reads the same for what is drawn here).
//!
//! Annotations are drawn by their normal appearance streams (form
//! fields, links' looks, stamps); encrypted documents open with the
//! empty user password (`crypt`).
//!
//! ponytail: documents that need a password are refused
//! (`error.Encrypted`); optional content (layers) is drawn as if on;
//! annotations without an appearance stream aren't drawn, nor are
//! NoZoom/NoRotate kept at their size; the limits of each layer are in
//! its file.

const std = @import("std");
const File = @import("File.zig");
const content = @import("content.zig");
const syntax = @import("syntax.zig");
const DrawList = @import("../../render/DrawList.zig");
const path = @import("../../render/path.zig");
const test_pdf = @import("test_pdf.zig");
const testing = std.testing;

const Transform = path.Transform;
const xps = @import("../xps/xps.zig");
const djvu = @import("../djvu/djvu.zig");
const ps = @import("../ps/ps.zig");

/// Why a document or page couldn't be read.
pub const Error = File.Error || error{NoSuchPage};

/// What `open` and `page` take on.
pub const Options = struct {
    file: File.Options = .{},
    limits: content.Limits = .{},
};

/// A page's size as shown, in points (1/72 inch).
pub const Size = struct { w: f32, h: f32 };

const Shown = struct {
    /// The crop box (x0, y0, x1, y1), and its clockwise turn.
    box: [4]f32,
    rotate: u16,

    fn size(s: Shown) Size {
        const w = s.box[2] - s.box[0];
        const h = s.box[3] - s.box[1];
        return if (s.rotate % 180 == 90) .{ .w = h, .h = w } else .{ .w = w, .h = h };
    }

    /// Page space to screen space (y down) at one pixel a point, the
    /// page turned, its top left corner at the origin.
    fn screen(s: Shown) Transform {
        const w = s.box[2] - s.box[0];
        const h = s.box[3] - s.box[1];
        const flip: Transform = .{ .d = -1, .e = -s.box[0], .f = s.box[3] };
        const turn: Transform = switch (s.rotate) {
            90 => .{ .a = 0, .b = 1, .c = -1, .d = 0, .e = h },
            180 => .{ .a = -1, .d = -1, .e = w, .f = h },
            270 => .{ .a = 0, .b = -1, .c = 1, .d = 0, .f = w },
            else => .identity,
        };
        return flip.then(turn);
    }

    /// Page space into `rect`: the page scaled to fit, centered.
    fn transformFor(s: Shown, rect: DrawList.Rect) Transform {
        return s.screen().then(s.fitFor(rect));
    }

    /// Screen space into `rect`: scaled to fit, centered.
    fn fitFor(s: Shown, rect: DrawList.Rect) Transform {
        const sz = s.size();
        if (!(sz.w > 0 and sz.h > 0)) return .translation(rect.x, rect.y);
        const k = @min(rect.w / sz.w, rect.h / sz.h);
        return .{ .a = k, .d = k, .e = rect.x + (rect.w - sz.w * k) / 2, .f = rect.y + (rect.h - sz.h * k) / 2 };
    }
};

fn shownOf(p: File.Page) Shown {
    return .{ .box = .{ @floatCast(p.crop[0]), @floatCast(p.crop[1]), @floatCast(p.crop[2]), @floatCast(p.crop[3]) }, .rotate = p.rotate };
}

/// An open document. The bytes it was opened from must outlive it.
pub const Document = struct {
    gpa: std.mem.Allocator,
    /// The file's objects, fonts and glyph outlines, kept until deinit.
    arena: *std.heap.ArenaAllocator,
    file: *File,
    cache: *content.Cache,
    pages: []const File.Page,
    opts: Options,
    /// Bytes `deinit` frees with `gpa`, if the document was given them.
    owned: ?[]const u8 = null,
    /// Readers on other threads (`spawn`): its lock and their group.
    sync: *Sync,
    /// #979: an XPS package's pages in place of a PDF's (`openXps`):
    /// `file`, `cache` and `pages` then unused.
    xps: ?*xps.Package = null,
    /// #980: a DjVu document's pages in place of a PDF's (`openDjvu`): each
    /// page one image over its box (its INFO's size at its dpi), its text
    /// layer's words as spans.
    djvu: ?*djvu.Document = null,
    /// Each DjVu page's box and turn, read once by `openDjvu`.
    djvu_shown: []const Shown = &.{},
    /// #978: a PostScript program run for its one page (`openPs`), and
    /// that page's box from its bounding box comment.
    ps_program: ?[]const u8 = null,
    ps_shown: Shown = .{ .box = .{ 0, 0, 612, 792 }, .rotate = 0 },

    /// The document's caches (fonts, forms, images) are shared by every
    /// page read: once a task reads it, reads take this lock in turn.
    // ponytail: one lock a document: a page read on the frame's thread
    // (a builder picture of the same document, a reload freeing it)
    // waits for one a task is reading. Reads that share no caches would
    // run side by side.
    const Sync = struct {
        mutex: std.Io.Mutex = .init,
        group: std.Io.Group = .init,
        io: ?std.Io = null,
        /// Set by `deinit`: tasks stop taking more work (`stopping`).
        stop: std.atomic.Value(bool) = .init(false),
    };

    /// Whether `deinit` has begun: a task stops taking more work, so the
    /// free waits for one page at most.
    pub fn stopping(d: *const Document) bool {
        return d.sync.stop.load(.acquire);
    }

    /// Opens the document in `bytes`.
    pub fn open(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Document {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const a = arena.allocator();
        const file = try a.create(File);
        file.* = try File.open(a, bytes, opts.file);
        const cache = try a.create(content.Cache);
        cache.* = .{};
        const sync = try a.create(Sync);
        sync.* = .{};
        return .{ .gpa = gpa, .arena = arena, .file = file, .cache = cache, .pages = try file.pages(), .opts = opts, .sync = sync };
    }

    /// #979: opens the XPS or OpenXPS package in `bytes` (borrowed, as
    /// `open`'s): its pages are paged through as a PDF's.
    pub fn openXps(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Document {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const a = arena.allocator();
        const pkg = try a.create(xps.Package);
        pkg.* = try xps.Package.open(gpa, bytes, .{ .limits = opts.limits, .max_pixels = opts.limits.image.max_pixels });
        errdefer pkg.deinit();
        const sync = try a.create(Sync);
        sync.* = .{};
        return .{ .gpa = gpa, .arena = arena, .file = undefined, .cache = undefined, .pages = &.{}, .opts = opts, .sync = sync, .xps = pkg };
    }

    /// #980: opens the DjVu document in `bytes` (borrowed, as `open`'s): its
    /// pages are paged through as a PDF's.
    pub fn openDjvu(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Document {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const a = arena.allocator();
        const doc = try a.create(djvu.Document);
        doc.* = djvu.Document.open(gpa, bytes, .{ .max_pixels = opts.limits.image.max_pixels }) catch |e| return djvuError(e);
        errdefer doc.deinit();
        const shown = try a.alloc(Shown, doc.pageCount());
        for (shown, 0..) |*sh, i| {
            const info = doc.info(i) catch |e| return djvuError(e);
            // Pixels at the page's dpi to points.
            const k = 72 / @as(f32, @floatFromInt(info.dpi));
            sh.* = .{ .box = .{ 0, 0, @as(f32, @floatFromInt(info.width)) * k, @as(f32, @floatFromInt(info.height)) * k }, .rotate = @as(u16, info.turns) * 90 };
        }
        const sync = try a.create(Sync);
        sync.* = .{};
        return .{ .gpa = gpa, .arena = arena, .file = undefined, .cache = undefined, .pages = &.{}, .opts = opts, .sync = sync, .djvu = doc, .djvu_shown = shown };
    }

    /// #978: a PostScript program or EPS (its DOS header's program) in
    /// `bytes` (borrowed, as `open`'s): one page, run each time it's asked
    /// for, its box the bounding box its comments give.
    pub fn openPs(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Document {
        const program = (ps.parts(bytes) catch return error.Malformed).program;
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const sync = try arena.allocator().create(Sync);
        sync.* = .{};
        return .{ .gpa = gpa, .arena = arena, .file = undefined, .cache = undefined, .pages = &.{}, .opts = opts, .sync = sync, .ps_program = program, .ps_shown = .{ .box = ps.box(program), .rotate = 0 } };
    }

    fn djvuError(e: djvu.Error) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            error.Unsupported => error.Unsupported,
            error.Malformed => error.Malformed,
        };
    }

    /// Frees the document (and the pages' fonts, which it keeps).
    /// Waits for its tasks first (`spawn`).
    pub fn deinit(d: *Document) void {
        d.sync.stop.store(true, .release);
        if (d.sync.io) |io| d.sync.group.await(io) catch {};
        if (d.xps) |p| p.deinit();
        if (d.djvu) |p| p.deinit();
        if (d.owned) |b| d.gpa.free(b);
        d.arena.deinit();
        d.gpa.destroy(d.arena);
    }

    /// Runs `func(args)` on `io` in the document's own group: `deinit`
    /// waits for it. From then on `page` takes the document's lock, so
    /// readers on several threads take turns.
    /// Every task on the same `io`.
    pub fn spawn(d: *Document, io: std.Io, comptime func: anytype, args: anytype) error{ConcurrencyUnavailable}!void {
        // Set once, before any task reads it (`page`). Another Io (a
        // second `run` on a document that outlived the first) is refused:
        // the first may be gone, and the group's tasks are its. The caller
        // reads on its own thread then.
        // ponytail: one Io a document; a group per Io if apps need more.
        if (d.sync.io) |old| {
            if (old.userdata != io.userdata or old.vtable != io.vtable) return error.ConcurrencyUnavailable;
        } else d.sync.io = io;
        try d.sync.group.concurrent(io, func, args);
    }

    /// How many pages it has.
    pub fn pageCount(d: *const Document) usize {
        if (d.xps) |p| return p.pageCount();
        if (d.djvu != null) return d.djvu_shown.len;
        if (d.ps_program != null) return 1;
        return d.pages.len;
    }

    /// Page `i`'s box as shown.
    fn shownAt(d: *const Document, i: usize) Shown {
        if (d.xps) |p| {
            const sz = p.pageSize(i);
            return .{ .box = .{ 0, 0, sz[0], sz[1] }, .rotate = 0 };
        }
        if (d.djvu != null) return d.djvu_shown[i];
        if (d.ps_program != null) return d.ps_shown;
        return shownOf(d.pages[i]);
    }

    /// Page `i` (below `pageCount`)'s size as shown: its crop box,
    /// turned by its Rotate.
    pub fn pageSize(d: *const Document, i: usize) Size {
        return d.shownAt(i).size();
    }

    /// Page `i` (below `pageCount`)'s space into `rect` (pixels, y down):
    /// the page scaled to fit, centered.
    pub fn transformFor(d: *const Document, i: usize, rect: DrawList.Rect) Transform {
        return d.shownAt(i).transformFor(rect);
    }

    /// How a page is run (`pageWith`).
    pub const PageOptions = struct {
        /// Its text alone: nothing drawn, no image decoded (#905).
        text_only: bool = false,
    };

    /// #980: a DjVu page: its composed pixels as one image over the box, its
    /// words as spans (baselines at their boxes' bottoms, their bytes spread
    /// evenly across them, a character's later bytes at its start).
    fn djvuPage(d: *Document, doc: *djvu.Document, gpa: std.mem.Allocator, i: usize, how: PageOptions) Error!Page {
        var p: Page = .{ .arena = .init(gpa), .shown = d.djvu_shown[i] };
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        const box = p.shown.box;
        const info = doc.info(i) catch |e| return djvuError(e);
        const k = box[2] / @as(f32, @floatFromInt(info.width));
        const all = doc.words(a, i) catch |e| return djvuError(e);
        // The page's text held to what a PDF page's may keep: spans, then bytes (each a caret).
        var words = all[0..@min(all.len, d.opts.limits.max_spans)];
        var bytes: usize = 0;
        for (words, 0..) |w, cut| {
            bytes += w.text.len;
            if (bytes > d.opts.limits.max_text) {
                words = words[0..cut];
                break;
            }
        }
        const spans = try a.alloc(content.Span, words.len);
        for (spans, words) |*sp, w| {
            const x0 = @as(f32, @floatFromInt(w.x0)) * k;
            const width = @as(f32, @floatFromInt(@max(w.x1 - w.x0, 0))) * k;
            const carets = try a.alloc(f32, w.text.len + 1);
            var chars: usize = 0;
            for (w.text) |c| chars += @intFromBool(c & 0xc0 != 0x80);
            var seen: usize = 0;
            for (w.text, 0..) |c, b| {
                if (c & 0xc0 != 0x80) seen += 1;
                // A character's later bytes at its start (the text is UTF-8: a word starts on a character).
                carets[b] = width * @as(f32, @floatFromInt(seen -| 1)) / @as(f32, @floatFromInt(@max(chars, 1)));
            }
            carets[w.text.len] = width;
            sp.* = .{ .text = w.text, .x = x0, .y = @as(f32, @floatFromInt(w.y0)) * k, .size = @as(f32, @floatFromInt(@max(w.y1 - w.y0, 1))) * k, .width = width, .carets = carets };
        }
        p.spans = spans;
        if (how.text_only) return p;
        const img = doc.render(d.gpa, i) catch |e| return djvuError(e);
        defer img.deinit(d.gpa);
        const items = try a.alloc(content.Item, 1);
        // The unit square onto the box, the image's first row along its top.
        items[0] = .{ .image = .{ .transform = .{ .a = box[2], .d = box[3] }, .width = img.width, .height = img.height, .pixels = try a.dupe(u32, img.pixels) } };
        try orientAll(a, items, p.shown.screen(), d.opts.limits.max_decoded);
        p.items = items;
        return p;
    }

    /// Page `i`'s text (`Page.text`), read with `text_only`; the caller
    /// owns it (`gpa`).
    pub fn textOf(d: *Document, gpa: std.mem.Allocator, i: usize) Error![]u8 {
        var p = try d.pageWith(gpa, i, .{ .text_only = true });
        defer p.deinit();
        return p.text(gpa);
    }

    /// Each image turned as it's shown. One image drawn many times the
    /// same way shares one copy (by its pixels and the turn `orient`
    /// makes, `orientOp`); copies together within `budget` bytes, past it
    /// the image kept as stored and marked not `oriented`: drawn through
    /// its transform instead.
    fn orientAll(a: std.mem.Allocator, items: []content.Item, screen: anytype, budget: usize) Error!void {
        const Key = struct { ptr: usize, w: u32, h: u32, op: u8 };
        var seen: std.AutoHashMapUnmanaged(Key, Oriented) = .empty;
        var spent: usize = 0;
        for (items) |*it| if (it.* == .image) {
            const img = &it.image;
            const m = img.transform.then(screen);
            const op = orientOp(m);
            if (op == 0) continue;
            const key: Key = .{ .ptr = @intFromPtr(img.pixels.ptr), .w = img.width, .h = img.height, .op = op };
            const o = seen.get(key) orelse blk: {
                const cost = img.pixels.len * 4;
                if (cost > budget -| spent) {
                    img.oriented = false;
                    continue;
                }
                const got = try orient(a, img.pixels, img.width, img.height, m);
                if (got.pixels.ptr != img.pixels.ptr) spent += cost;
                try seen.put(a, key, got);
                break :blk got;
            };
            img.pixels = o.pixels;
            img.width = o.w;
            img.height = o.h;
        };
    }

    /// Runs page `i`: what it draws and the text it shows, allocated with
    /// `gpa` (freed by `Page.deinit`).
    pub fn page(d: *Document, gpa: std.mem.Allocator, i: usize) Error!Page {
        return d.pageWith(gpa, i, .{});
    }

    /// `page`, run as `how` says.
    pub fn pageWith(d: *Document, gpa: std.mem.Allocator, i: usize, how: PageOptions) Error!Page {
        if (i >= d.pageCount()) return error.NoSuchPage;
        if (d.sync.io) |io| d.sync.mutex.lockUncancelable(io);
        defer if (d.sync.io) |io| d.sync.mutex.unlock(io);
        if (d.xps) |pkg| {
            var p: Page = .{ .arena = .init(gpa), .shown = d.shownAt(i) };
            errdefer p.arena.deinit();
            const a = p.arena.allocator();
            const got = try pkg.page(a, i, how.text_only);
            // Images turned to how they're shown, as a PDF page's are: a
            // copy of the items, in the page's arena, holding them.
            const items = try a.dupe(content.Item, got.items);
            try orientAll(a, items, p.shown.screen(), d.opts.limits.max_decoded -| got.decoded);
            p.items = items;
            p.spans = got.spans;
            return p;
        }
        if (d.djvu) |doc| return djvuPage(d, doc, gpa, i, how);
        if (d.ps_program) |program| {
            var p: Page = .{ .arena = .init(gpa), .shown = d.ps_shown };
            errdefer p.arena.deinit();
            var out: content.Output = .{};
            var limits = d.opts.limits;
            limits.text_only = how.text_only;
            try ps.render(d.gpa, p.arena.allocator(), &out, program, .{ .out = limits });
            try orientAll(p.arena.allocator(), out.items.items, p.shown.screen(), d.opts.limits.max_decoded);
            p.items = out.items.items;
            p.spans = out.spans.items;
            return p;
        }
        const pg = d.pages[i];
        var p: Page = .{ .arena = .init(gpa), .shown = shownOf(pg) };
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        // What the page decodes is budgeted, all told.
        d.file.beginPage(d.opts.limits.max_decoded);
        defer d.file.endPage();
        // Contents: a stream, or an array of them read as one. A stream
        // with no filters is the file's own bytes and cost nothing to
        // decode, so joining it (a copy) is charged to the page's budget:
        // one stream listed many times can't multiply past it. A lone
        // stream is used as it is.
        var data: std.ArrayList(u8) = .empty;
        var single: ?[]const u8 = null;
        const c = try d.file.resolve(pg.dict.get("Contents") orelse .null);
        const parts: []const syntax.Object = switch (c) {
            .array => |arr| arr,
            .stream => &.{c},
            else => &.{},
        };
        for (parts) |part| {
            const s = try d.file.resolve(part);
            if (s != .stream) continue;
            const decoded = d.file.decode(a, s.stream, 64 << 20) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (parts.len == 1) {
                single = decoded.data;
                break;
            }
            const borrowed = @intFromPtr(decoded.data.ptr) >= @intFromPtr(d.file.bytes.ptr) and
                @intFromPtr(decoded.data.ptr) < @intFromPtr(d.file.bytes.ptr) + d.file.bytes.len;
            if (borrowed) {
                if (decoded.data.len + 1 > d.file.page_left) continue;
                d.file.page_left -= decoded.data.len + 1;
            }
            try data.appendSlice(a, decoded.data);
            try data.append(a, '\n');
        }
        var out: content.Output = .{};
        const forms = try appearances(d.file, a, pg.dict);
        var limits = d.opts.limits;
        limits.text_only = how.text_only;
        try content.runWith(d.file, d.cache, a, pg.resources, single orelse data.items, forms, .identity, &out, limits);
        // Images turned to how they're shown, so drawing needn't.
        try orientAll(a, out.items.items, p.shown.screen(), d.file.page_left);
        p.items = out.items.items;
        p.spans = out.spans.items;
        return p;
    }
};

/// Most annotations a page draws.
pub const max_annotations = 1 << 14;

/// A page's annotations' appearances (12.5.5): each one's normal
/// appearance (`/AP /N`, the state `/AS` names when it has several),
/// mapped into its `Rect` by Algorithm 8.1; none Hidden or NoView.
fn appearances(file: *File, a: std.mem.Allocator, page_dict: syntax.Dict) File.Error![]const content.Form {
    const annots = try file.resolve(page_dict.get("Annots") orelse .null);
    if (annots != .array) return &.{};
    var forms: std.ArrayList(content.Form) = .empty;
    for (annots.array[0..@min(annots.array.len, max_annotations)]) |ao| {
        const ad = try file.dictOf(ao) orelse continue;
        const flags = (try file.resolve(ad.get("F") orelse .null)).number() orelse 0;
        // Hidden (bit 2) and NoView (bit 6).
        if (std.math.isFinite(flags) and @abs(flags) < 1 << 31 and @as(i64, @intFromFloat(flags)) & (2 | 32) != 0) continue;
        const ap = try file.dictOf(ad.get("AP")) orelse continue;
        var n = try file.resolve(ap.get("N") orelse continue);
        if (n == .dict) {
            const as = try file.resolve(ad.get("AS") orelse continue);
            if (as != .name) continue;
            n = try file.resolve(n.dict.get(as.name) orelse continue);
        }
        if (n != .stream) continue;
        const r = try file.rect(ad.get("Rect")) orelse continue;
        const bb = try file.rect(n.stream.dict.get("BBox")) orelse continue;
        const m = try content.matrixOf(file, n.stream.dict.get("Matrix")) orelse Transform.identity;
        // The box through the form's matrix, then that onto Rect.
        const corners = [4]path.Point{
            m.apply(.{ .x = @floatCast(bb[0]), .y = @floatCast(bb[1]) }), m.apply(.{ .x = @floatCast(bb[2]), .y = @floatCast(bb[1]) }),
            m.apply(.{ .x = @floatCast(bb[2]), .y = @floatCast(bb[3]) }), m.apply(.{ .x = @floatCast(bb[0]), .y = @floatCast(bb[3]) }),
        };
        var x0 = corners[0].x;
        var y0 = corners[0].y;
        var x1 = x0;
        var y1 = y0;
        for (corners[1..]) |c| {
            x0 = @min(x0, c.x);
            y0 = @min(y0, c.y);
            x1 = @max(x1, c.x);
            y1 = @max(y1, c.y);
        }
        if (!(x1 - x0 > 0) or !(y1 - y0 > 0)) continue;
        const sx: f32 = @floatCast((r[2] - r[0]) / (x1 - x0));
        const sy: f32 = @floatCast((r[3] - r[1]) / (y1 - y0));
        const fit: Transform = .{ .a = sx, .d = sy, .e = @as(f32, @floatCast(r[0])) - x0 * sx, .f = @as(f32, @floatCast(r[1])) - y0 * sy };
        if (!std.math.isFinite(fit.a) or !std.math.isFinite(fit.d) or !std.math.isFinite(fit.e) or !std.math.isFinite(fit.f)) continue;
        try forms.append(a, .{ .stream = n.stream, .ctm = fit });
    }
    return forms.items;
}

const Oriented = struct { pixels: []const u32, w: u32, h: u32 };

/// Whether `m` keeps an image's sides along the axes, mirrored maybe.
fn isStraight(m: Transform) bool {
    return @abs(m.b) <= 1e-6 * @abs(m.a) and @abs(m.c) <= 1e-6 * @abs(m.d);
}

/// Whether `m` turns an image's sides a quarter, mirrored maybe.
fn isTurned(m: Transform) bool {
    return @abs(m.a) <= 1e-6 * @abs(m.b) and @abs(m.d) <= 1e-6 * @abs(m.c);
}

/// The copy `orient` makes of an image under `m`: 0 none (as stored, or a
/// turn it draws through), 1-3 a mirror (x, y, both), 4-7 a quarter turn.
fn orientOp(m: Transform) u8 {
    if (isStraight(m)) return @as(u8, @intFromBool(m.a < 0)) | @as(u8, @intFromBool(m.d > 0)) << 1;
    if (isTurned(m)) return 4 | @as(u8, @intFromBool(m.b > 0)) | @as(u8, @intFromBool(m.c > 0)) << 1;
    return 0;
}

/// Whether `orient` lays out an image under `m` as shown.
fn quarter(m: Transform) bool {
    return isStraight(m) or isTurned(m);
}

/// The pixels as they lie on the screen: row 0 at the top, column 0 at
/// the left, for an image under `m` (unit square to screen). Turns other
/// than quarter turns keep the pixels as they are.
fn orient(a: std.mem.Allocator, px: []const u32, w: u32, h: u32, m: Transform) error{OutOfMemory}!Oriented {
    const straight = isStraight(m);
    const turned = isTurned(m);
    if (straight) {
        // Rows run down the screen as v falls (m.d < 0): as stored.
        const flip_x = m.a < 0;
        const flip_y = m.d > 0;
        if (!flip_x and !flip_y) return .{ .pixels = px, .w = w, .h = h };
        const out = try a.alloc(u32, px.len);
        for (0..h) |y| for (0..w) |x| {
            const sx = if (flip_x) w - 1 - x else x;
            const sy = if (flip_y) h - 1 - y else y;
            out[y * w + x] = px[sy * w + sx];
        };
        return .{ .pixels = out, .w = w, .h = h };
    }
    if (!turned) return .{ .pixels = px, .w = w, .h = h };
    // Screen x follows v (m.c), screen y follows u (m.b).
    const out = try a.alloc(u32, px.len);
    for (0..w) |y| for (0..h) |x| {
        const col = if (m.b > 0) y else w - 1 - y;
        const row = if (m.c > 0) h - 1 - x else x;
        out[y * h + x] = px[row * w + col];
    };
    return .{ .pixels = out, .w = h, .h = w };
}

/// A page, run: what it draws (in page space) and the text it shows.
/// Its own memory is freed by `deinit`; the glyph outlines it draws are
/// the `Document`'s, kept across pages, so it must not outlive it.
pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    shown: Shown,
    items: []const content.Item = &.{},
    spans: []const content.Span = &.{},

    /// Frees the page.
    pub fn deinit(p: *Page) void {
        p.arena.deinit();
    }

    /// Page space into `rect` (pixels, y down).
    pub fn transformFor(p: *const Page, rect: DrawList.Rect) Transform {
        return p.shown.transformFor(rect);
    }

    /// Adds the commands that draw the page into `rect` to `sink`
    /// (anything with `draw(DrawList.Command) !void`): white paper, then
    /// what the page draws. The commands borrow the page's memory.
    pub fn draw(p: *const Page, rect: DrawList.Rect, sink: anytype) !void {
        return p.drawOver(rect, sink, &.{});
    }

    /// `draw`, with `under` drawn on the paper before what the page
    /// draws (a text selection's highlight, #904).
    pub fn drawOver(p: *const Page, rect: DrawList.Rect, sink: anytype, under: []const DrawList.Command) !void {
        const v = p.transformFor(rect);
        const b = p.shown.box;
        const paper = boxOn(v, .{ .x = b[0], .y = b[1], .w = b[2] - b[0], .h = b[3] - b[1] });
        try sink.draw(.{ .push_clip = paper });
        try sink.draw(.{ .rect = .{ .bounds = paper, .color = .{ .r = 255, .g = 255, .b = 255 } } });
        for (under) |c| try sink.draw(c);
        for (p.items) |it| switch (it) {
            .shape => |s| {
                var q = s;
                q.transform = s.transform.then(v);
                try sink.draw(.{ .path = q });
            },
            .clip => |c| try sink.draw(.{ .push_clip = boxOn(v, c) }),
            .end_clip => try sink.draw(.pop_clip),
            .group => |g| {
                var clip = g.clip;
                if (clip) |*c| c.transform = c.transform.then(v);
                // A pixel more each way, within the paper.
                const r = boxOn(v, g.box);
                const x0 = @max(paper.x, r.x - 1);
                const y0 = @max(paper.y, r.y - 1);
                const x1 = @min(paper.x + paper.w, r.x + r.w + 1);
                const y1 = @min(paper.y + paper.h, r.y + r.h + 1);
                try sink.draw(.{ .push_group = .{ .bounds = .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) }, .clip = clip, .opacity = g.opacity, .mask = g.mask, .blend = g.blend } });
            },
            .end_mask => try sink.draw(.end_mask),
            .end_group => try sink.draw(.pop_group),
            .image => |img| {
                const t = img.transform.then(v);
                const corners = [4]path.Point{ t.apply(.{ .x = 0, .y = 0 }), t.apply(.{ .x = 1, .y = 0 }), t.apply(.{ .x = 1, .y = 1 }), t.apply(.{ .x = 0, .y = 1 }) };
                var r: DrawList.Rect = .{ .x = corners[0].x, .y = corners[0].y, .w = 0, .h = 0 };
                var x1 = r.x;
                var y1 = r.y;
                for (corners[1..]) |c| {
                    r.x = @min(r.x, c.x);
                    r.y = @min(r.y, c.y);
                    x1 = @max(x1, c.x);
                    y1 = @max(y1, c.y);
                }
                r.w = x1 - r.x;
                r.h = y1 - r.y;
                // Turned a quarter or mirrored, `orient` laid its pixels
                // as shown: into its bounds. Else (or when its copy didn't
                // fit the budget) through its transform, row 0 (the
                // image's top) at v = 1.
                const through: ?Transform = if (quarter(t) and img.oriented) null else (Transform{ .d = -1, .f = 1 }).then(t);
                try sink.draw(.{ .image = .{ .bounds = r, .pixel_width = img.width, .pixel_height = img.height, .pixels = img.pixels, .transform = through } });
            },
        };
        try sink.draw(.pop_clip);
    }

    /// The page's text, in reading order as the page is shown (turned
    /// by its Rotate): lines from the top, each line's spans from the
    /// left, a space between words apart and a newline between lines.
    /// The caller owns it (free with `a`).
    pub fn text(p: *const Page, a: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const l = try p.layout(a);
        a.free(l.pieces);
        return @constCast(l.text);
    }

    /// The page's text (`text`) and where each piece of it is shown
    /// (#904): in shown space, a point a unit, y down, the page turned,
    /// its top left corner at the origin (`fitFor` takes it into a
    /// rectangle). The caller owns both slices (`a`); the pieces'
    /// carets are the page's.
    pub fn layout(p: *const Page, a: std.mem.Allocator) error{OutOfMemory}!TextLayout {
        // Each span where it's shown: its baseline's height and its left
        // and right ends.
        const Placed = struct { span: usize, y: f32, left: f32, right: f32, size: f32 };
        const screen = p.shown.screen();
        const spans = try a.alloc(Placed, p.spans.len);
        defer a.free(spans);
        for (spans, p.spans, 0..) |*s, sp, k| {
            const from = screen.apply(.{ .x = sp.x, .y = sp.y });
            // Its run signed: a pen moved back (a TJ gap, negative
            // spacing) ends behind where it began.
            const run = if (sp.carets.len == sp.text.len + 1) sp.carets[sp.text.len] else sp.width;
            const to = screen.apply(.{ .x = sp.x + run * sp.dir.x, .y = sp.y + run * sp.dir.y });
            s.* = .{ .span = k, .y = from.y, .left = @min(from.x, to.x), .right = @max(from.x, to.x), .size = sp.size };
        }
        std.sort.pdq(Placed, spans, {}, struct {
            fn lessThan(_: void, x: Placed, y: Placed) bool {
                return if (x.y != y.y) x.y < y.y else x.left < y.left;
            }
        }.lessThan);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var pieces: std.ArrayList(TextLayout.Piece) = .empty;
        errdefer pieces.deinit(a);
        var start: usize = 0;
        while (start < spans.len) {
            // A line: spans whose baselines are within half a size of the first's.
            const y = spans[start].y;
            const tol = 0.5 * @max(spans[start].size, 1);
            var end = start + 1;
            while (end < spans.len and @abs(spans[end].y - y) <= tol) end += 1;
            const line = spans[start..end];
            std.sort.pdq(Placed, line, {}, struct {
                fn lessThan(_: void, x: Placed, z: Placed) bool {
                    return x.left < z.left;
                }
            }.lessThan);
            if (out.items.len > 0) try out.append(a, '\n');
            var right: ?f32 = null;
            for (line) |s| {
                const sp = p.spans[s.span];
                if (sp.text.len == 0) continue;
                if (right) |r| if (s.left - r > 0.15 * s.size and out.items.len > 0 and out.items[out.items.len - 1] != ' ' and sp.text[0] != ' ') {
                    try out.append(a, ' ');
                };
                const o = screen.apply(.{ .x = sp.x, .y = sp.y });
                // Up the glyphs, as the text matrix turns them (page space y up).
                try pieces.append(a, .{
                    .start = out.items.len,
                    .len = sp.text.len,
                    .origin = o,
                    .dir = linear(screen, sp.dir),
                    .up = linear(screen, sp.up),
                    .size = sp.size,
                    .carets = if (sp.carets.len == sp.text.len + 1) sp.carets else &.{},
                    .ends = if (sp.ends.len == sp.text.len and sp.carets.len == sp.text.len + 1) sp.ends else &.{},
                });
                try out.appendSlice(a, sp.text);
                right = s.right;
            }
            start = end;
        }
        const pieces_owned = try pieces.toOwnedSlice(a);
        errdefer a.free(pieces_owned);
        return .{ .text = try out.toOwnedSlice(a), .pieces = pieces_owned };
    }

    /// Shown space (`layout`'s) into `rect`, as `draw` fits the page.
    pub fn fitFor(p: *const Page, rect: DrawList.Rect) Transform {
        return p.shown.fitFor(rect);
    }
};

/// `v` through `t`'s linear part (a direction).
fn linear(t: Transform, v: path.Point) path.Point {
    return .{ .x = t.a * v.x + t.c * v.y, .y = t.b * v.x + t.d * v.y };
}

/// A page's text and where it's shown (`Page.layout`, #904).
pub const TextLayout = struct {
    /// As `Page.text`.
    text: []const u8,
    /// The spans' text in it, in its order; the spaces and newlines
    /// between them are no piece's.
    pieces: []const Piece,

    /// A span's text at `text[start..][0..len]`, in shown space.
    pub const Piece = struct {
        start: usize,
        len: usize,
        /// Its baseline's start, the way it runs and the way its glyphs
        /// stand (units).
        origin: path.Point,
        dir: path.Point,
        up: path.Point,
        size: f32,
        /// Each byte's start along `dir` from `origin`, its end last
        /// (`len + 1`); empty when not known (then spread evenly over
        /// nothing: no box, and hits at its start).
        carets: []const f32,
        /// Where each byte's glyph ends along `dir` (`len`; empty when
        /// not known: then a box runs from caret to caret).
        ends: []const f32 = &.{},

        fn caret(pc: Piece, k: usize) f32 {
            return if (pc.carets.len == pc.len + 1) pc.carets[k] else 0;
        }
    };

    /// How far below the baseline and above it a line's boxes reach, in
    /// sizes.
    const below = 0.25;
    const above = 0.85;

    /// The byte of `text` at the caret nearest `at` (shown space): on
    /// the nearest line, then the nearest place along it, at a UTF-8
    /// character's start or the piece's end. Null without text.
    pub fn hit(l: TextLayout, at: path.Point) ?usize {
        var best: ?usize = null;
        var best_line = std.math.inf(f32);
        var best_along = std.math.inf(f32);
        for (l.pieces) |pc| {
            const vx = at.x - pc.origin.x;
            const vy = at.y - pc.origin.y;
            // Along the baseline and up the glyphs' slant (which may not
            // be square to it: sheared text), through the inverse basis.
            const det = pc.dir.x * pc.up.y - pc.dir.y * pc.up.x;
            const square = @abs(det) < 1e-6;
            const u = if (square) vx * pc.dir.x + vy * pc.dir.y else (vx * pc.up.y - vy * pc.up.x) / det;
            const w = if (square) vx * pc.up.x + vy * pc.up.y else (pc.dir.x * vy - pc.dir.y * vx) / det;
            const line = if (w < -below * pc.size) -below * pc.size - w else if (w > above * pc.size) w - above * pc.size else 0;
            // Its nearest caret, in any order (a TJ may move the pen back).
            var k_best: usize = 0;
            var d_best = std.math.inf(f32);
            const t = l.text[pc.start..][0..pc.len];
            for (0..pc.len + 1) |k| {
                if (k < pc.len and t[k] & 0xc0 == 0x80) continue; // inside a character
                const d = @abs(pc.caret(k) - u);
                if (d < d_best) {
                    d_best = d;
                    k_best = k;
                }
            }
            if (!(line < best_line or (line == best_line and d_best < best_along))) continue;
            best_line = line;
            best_along = d_best;
            best = pc.start + k_best;
        }
        return best;
    }

    /// The boxes (shown space) bytes `from..to` of `text` cover: one per
    /// piece they reach, its line's height; nothing for the spaces and
    /// newlines between pieces. In `a`.
    // ponytail: a box is the bounds of the piece's turned part: exact for
    // text along the page's axes (a page turned any quarter), loose for
    // slanted text.
    pub fn boxes(l: TextLayout, a: std.mem.Allocator, from: usize, to: usize) error{OutOfMemory}![]DrawList.Rect {
        var out: std.ArrayList(DrawList.Rect) = .empty;
        errdefer out.deinit(a);
        for (l.pieces) |pc| {
            if (pc.start >= to) break; // pieces are in the text's order
            const s = @max(from, pc.start);
            const e = @min(to, pc.start + pc.len);
            if (s >= e) continue;
            // Every glyph's start and end: a TJ may move the pen back and
            // forth, a mirrored matrix draw leftward. Without its ends,
            // every caret to the next.
            var ua = pc.caret(s - pc.start);
            var ub = ua;
            const known = pc.ends.len == pc.len;
            for (s - pc.start..e - pc.start + @intFromBool(!known)) |k| {
                for ([2]f32{ pc.caret(k), if (known) pc.ends[k] else pc.caret(k) }) |c| {
                    ua = @min(ua, c);
                    ub = @max(ub, c);
                }
            }
            var x0 = std.math.inf(f32);
            var y0 = std.math.inf(f32);
            var x1 = -std.math.inf(f32);
            var y1 = -std.math.inf(f32);
            for ([2]f32{ ua, ub }) |u| for ([2]f32{ -below, above }) |h| {
                const x = pc.origin.x + pc.dir.x * u + pc.up.x * h * pc.size;
                const y = pc.origin.y + pc.dir.y * u + pc.up.y * h * pc.size;
                x0 = @min(x0, x);
                y0 = @min(y0, y);
                x1 = @max(x1, x);
                y1 = @max(y1, y);
            };
            const r: DrawList.Rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
            if (!(r.w > 0 and r.h > 0) or !std.math.isFinite(r.x + r.y + r.w + r.h)) continue;
            try out.append(a, r);
        }
        return out.toOwnedSlice(a);
    }
};

fn boxOn(t: Transform, b: content.Box) DrawList.Rect {
    const p = t.apply(.{ .x = b.x, .y = b.y });
    const q = t.apply(.{ .x = b.x + b.w, .y = b.y + b.h });
    return .{ .x = @min(p.x, q.x), .y = @min(p.y, q.y), .w = @abs(q.x - p.x), .h = @abs(q.y - p.y) };
}

fn testDoc(objects: []const []const u8) !Document {
    const bytes = try test_pdf.build(testing.allocator, .{ .objects = objects });
    errdefer testing.allocator.free(bytes);
    var d = try Document.open(testing.allocator, bytes, .{});
    d.owned = bytes;
    return d;
}

fn contents(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ s.len, s });
}

test "pages: count, sizes as shown (CropBox, Rotate), the transform into a rectangle" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Page /Parent 2 0 R /Rotate 90 /CropBox [10 0 110 100] >>",
    });
    defer d.deinit();
    try testing.expectEqual(2, d.pageCount());
    try testing.expectEqual(Size{ .w = 200, .h = 100 }, d.pageSize(0));
    try testing.expectEqual(Size{ .w = 100, .h = 100 }, d.pageSize(1));
    // The page's top left corner lands at the rectangle's, scaled to fit.
    const t = d.transformFor(0, .{ .x = 10, .y = 20, .w = 400, .h = 400 });
    try testing.expectEqual(path.Point{ .x = 10, .y = 120 }, t.apply(.{ .x = 0, .y = 100 }));
    try testing.expectEqual(path.Point{ .x = 410, .y = 320 }, t.apply(.{ .x = 200, .y = 0 }));
    // Turned a quarter clockwise: the crop's top left goes to the top right.
    const r = d.transformFor(1, .{ .x = 0, .y = 0, .w = 100, .h = 100 });
    try testing.expectEqual(path.Point{ .x = 100, .y = 0 }, r.apply(.{ .x = 10, .y = 100 }));
    try testing.expectEqual(path.Point{ .x = 0, .y = 0 }, r.apply(.{ .x = 10, .y = 0 }));
}

test "a page's text, in reading order: lines top down, spans left to right" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 50 100 Td (Next) Tj ET BT /F1 10 Tf 100 200 Td (World) Tj -60 0 Td (Hello) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    try testing.expectEqual(3, p.spans.len);
    const text = try p.text(a);
    try testing.expectEqualStrings("Hello World\nNext", text);
}

fn layoutPage(a: std.mem.Allocator, rotate: []const u8, ops: []const u8) !Document {
    return testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] {s} /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>", .{rotate}),
        try contents(a, ops),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 65 /LastChar 68 /Widths [600 700 600 700] >>",
    });
}

test "#904: a page's text layout: hit finds the nearest caret, boxes cover the bytes, as the page is shown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try layoutPage(a, "", "BT /F1 10 Tf 20 50 Td (AB) Tj 0 -20 Td (CD) Tj ET");
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const l = try p.layout(a);
    try testing.expectEqualStrings("AB\nCD", l.text);
    try testing.expectEqual(2, l.pieces.len);
    try testing.expectEqual(3, l.pieces[1].start);
    // Shown space: y down, the first baseline at 100 - 50.
    try testing.expectEqual(1, l.hit(.{ .x = 24, .y = 47 }).?);
    try testing.expectEqual(2, l.hit(.{ .x = 150, .y = 47 }).?); // past its end
    try testing.expectEqual(0, l.hit(.{ .x = 0, .y = 5 }).?); // above it all: the first line
    try testing.expectEqual(4, l.hit(.{ .x = 25, .y = 68 }).?); // the second line
    const b = try l.boxes(a, 0, 1);
    try testing.expectEqual(1, b.len);
    try testing.expectEqual(DrawList.Rect{ .x = 20, .y = 41.5, .w = 6, .h = 11 }, b[0]);
    // Across the line break: a box on each line.
    try testing.expectEqual(2, (try l.boxes(a, 1, 4)).len);
    try testing.expectEqual(0, (try l.boxes(a, 2, 3)).len); // the newline alone
    // Page.text is the layout's.
    try testing.expectEqualStrings(l.text, try p.text(a));
}

test "#904: hit stops at a character's start, and picks the nearer piece on a line" {
    const pieces = [_]TextLayout.Piece{
        .{ .start = 0, .len = 4, .origin = .{ .x = 0, .y = 10 }, .dir = .{ .x = 1, .y = 0 }, .up = .{ .x = 0, .y = -1 }, .size = 10, .carets = &.{ 0, 5, 7.5, 10, 15 } },
        .{ .start = 5, .len = 1, .origin = .{ .x = 40, .y = 10 }, .dir = .{ .x = 1, .y = 0 }, .up = .{ .x = 0, .y = -1 }, .size = 10, .carets = &.{ 0, 5 } },
    };
    const l: TextLayout = .{ .text = "a\xc3\xa9b c", .pieces = &pieces };
    // Inside é's two bytes: before it or after it, never between.
    try testing.expectEqual(1, l.hit(.{ .x = 7, .y = 8 }).?);
    try testing.expectEqual(3, l.hit(.{ .x = 9, .y = 8 }).?);
    // Nearer the second piece than the first's end.
    try testing.expectEqual(5, l.hit(.{ .x = 39, .y = 8 }).?);
    try testing.expectEqual(4, l.hit(.{ .x = 20, .y = 8 }).?);
}

test "#904: text turned on an upright page: its box stands on its own baseline" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try layoutPage(a, "", "q 0 1 -1 0 100 0 cm BT /F1 10 Tf 20 50 Td (A) Tj ET Q");
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const l = try p.layout(a);
    try testing.expectEqual(DrawList.Rect{ .x = 41.5, .y = 74, .w = 11, .h = 6 }, (try l.boxes(a, 0, 1))[0]);
}

test "#904: out of memory making a page's layout leaks nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d = try layoutPage(arena.allocator(), "", "BT /F1 10 Tf 20 50 Td (AB) Tj 0 -20 Td (CD) Tj ET");
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(a: std.mem.Allocator, page: *const Page) !void {
            const l = try page.layout(a);
            defer a.free(l.pieces);
            defer a.free(l.text);
            const b = try l.boxes(a, 0, 5);
            a.free(b);
        }
    }.f, .{&p});
}

test "#904: every prefix and byte flip of a page with text: its layout, hits and boxes, no panic" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try test_pdf.build(a, .{ .objects = &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Rotate 90 /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 20 50 Td 2 Tc [(AB) -300 (C)] TJ 0 1 -1 0 9 9 Tm (DD) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 65 /LastChar 68 /Widths [600 700 600 700] >>",
    } });
    const copy = try a.dupe(u8, bytes);
    var n: usize = 0;
    while (n <= bytes.len) : (n += 1) {
        var k: usize = 0;
        while (k < 2) : (k += 1) {
            const input = if (k == 0) bytes[0..n] else blk: {
                if (n == bytes.len) break;
                @memcpy(copy, bytes);
                copy[n] ^= 0x5a;
                break :blk copy;
            };
            var d = Document.open(testing.allocator, input, .{}) catch continue;
            defer d.deinit();
            if (d.pageCount() == 0) continue;
            var p = d.page(testing.allocator, 0) catch continue;
            defer p.deinit();
            const l = try p.layout(testing.allocator);
            defer testing.allocator.free(l.text);
            defer testing.allocator.free(l.pieces);
            _ = l.hit(.{ .x = 30, .y = 40 });
            _ = l.hit(.{ .x = std.math.nan(f32), .y = std.math.inf(f32) });
            const b = try l.boxes(testing.allocator, 0, l.text.len + 3);
            testing.allocator.free(b);
        }
    }
}

test "#905: a page's text alone: textOf gives Page.text, nothing drawn or decoded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> /XObject << /Im 6 0 R >> >> >>",
        try contents(a, "q 10 0 0 10 0 0 cm /Im Do Q 0 0 5 5 re f BT /F1 10 Tf 20 50 Td (AB) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray /Length 1 >>\nstream\nA\nendstream",
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    try testing.expect(p.items.len >= 3);
    const t = try d.textOf(testing.allocator, 0);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(try p.text(a), t);
    var q = try d.pageWith(testing.allocator, 0, .{ .text_only = true });
    defer q.deinit();
    try testing.expectEqual(0, q.items.len);
    try testing.expectError(error.NoSuchPage, d.textOf(testing.allocator, 1));
}

test "#905 review: text alone stops where the drawn run would: past max_items" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "0 0 5 5 re f 0 0 5 5 re f 0 0 5 5 re f BT /F1 10 Tf 20 50 Td (AB) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer d.deinit();
    d.opts.limits.max_items = 2;
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const t = try d.textOf(testing.allocator, 0);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(try p.text(a), t);
}

test "#920 review: text alone counts a blended shape's group as the drawn run does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> /ExtGState << /M << /BM /Multiply >> >> >> >>",
        try contents(a, "/M gs 0 0 10 10 re f BT /F1 10 Tf 20 50 Td (A) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer d.deinit();
    d.opts.limits.max_items = 2;
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const t = try d.textOf(testing.allocator, 0);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings(try p.text(a), t);
    try testing.expectEqualStrings("", t);
    // An image's opacity group: three items drawn, three counted.
    var e = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> /ExtGState << /H << /ca 0.5 >> >> >> >>",
        try contents(a, "/H gs BI /W 1 /H 1 /CS /RGB /BPC 8 ID \xff\x00\x00 EI BT /F1 10 Tf 20 50 Td (A) Tj (B) Tj (C) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer e.deinit();
    e.opts.limits.max_items = 2;
    var q = try e.page(testing.allocator, 0);
    defer q.deinit();
    const u = try e.textOf(testing.allocator, 0);
    defer testing.allocator.free(u);
    try testing.expectEqualStrings(try q.text(a), u);
}

test "#920 review: a hit goes to the nearest caret, though a piece's carets run backwards" {
    const pieces = [_]TextLayout.Piece{
        .{ .start = 0, .len = 1, .origin = .{ .x = 0, .y = 0 }, .dir = .{ .x = 1, .y = 0 }, .up = .{ .x = 0, .y = -1 }, .size = 10, .carets = &.{ 0, 6 } },
        .{ .start = 2, .len = 2, .origin = .{ .x = 20, .y = 0 }, .dir = .{ .x = 1, .y = 0 }, .up = .{ .x = 0, .y = -1 }, .size = 10, .carets = &.{ 0, -6, -13 } },
    };
    const l: TextLayout = .{ .text = "C AB", .pieces = &pieces };
    try testing.expectEqual(3, l.hit(.{ .x = 12, .y = 0 }).?); // AB's caret at 14, not C's end at 6
}

test "#920 review: a mirrored text matrix's glyphs go down the page: their up does too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try layoutPage(a, "", "BT /F1 10 Tf 1 0 0 1 20 50 Tm (A) Tj 1 0 0 -1 20 80 Tm (B) Tj ET");
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const l = try p.layout(a);
    try testing.expectEqual(2, l.pieces.len);
    for (l.pieces) |pc| {
        const mirrored = l.text[pc.start] == 'B';
        // On screen y grows down: upright glyphs go up (y < 0).
        try testing.expect(if (mirrored) pc.up.y > 0 else pc.up.y < 0);
    }
}

test "#920 review: past max_text a TJ's gap adds no space, and the last caret is where the kept text ends" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try layoutPage(a, "", "BT /F1 10 Tf 20 50 Td [(A) -1000] TJ ET");
    defer d.deinit();
    d.opts.limits.max_text = 1;
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    try testing.expectEqualStrings("A", p.spans[0].text); // its space past the budget
    try testing.expectEqual(2, p.spans[0].carets.len);
    var e = try layoutPage(a, "", "BT /F1 10 Tf 20 50 Td (AB) Tj ET");
    defer e.deinit();
    e.opts.limits.max_text = 1;
    var q = try e.page(testing.allocator, 0);
    defer q.deinit();
    try testing.expectEqualStrings("A", q.spans[0].text);
    try testing.expectEqual(2, q.spans[0].carets.len);
    try testing.expectApproxEqAbs(6, q.spans[0].carets[1], 0.01); // A's 600, not AB's 1300
}

test "#920 review: text alone counts glyphs and images as the drawn run does: past max_items both stop at the same letter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> /XObject << /I 6 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 20 50 Td (A) Tj (B) Tj ET q 5 0 0 5 0 0 cm /I Do Q BT /F1 10 Tf 20 30 Td (C) Tj (D) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray /Length 1 >>\nstream\nA\nendstream",
    });
    defer d.deinit();
    for ([_]usize{ 1, 2, 3, 4 }) |n| {
        d.opts.limits.max_items = n;
        var p = try d.page(testing.allocator, 0);
        defer p.deinit();
        const t = try d.textOf(testing.allocator, 0);
        defer testing.allocator.free(t);
        try testing.expectEqualStrings(try p.text(a), t);
    }
}

test "#904: on a page turned a quarter the text runs down it; hit and boxes follow" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try layoutPage(a, "/Rotate 90", "BT /F1 10 Tf 20 50 Td (AB) Tj ET");
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const l = try p.layout(a);
    const b = try l.boxes(a, 0, 1);
    try testing.expectEqual(DrawList.Rect{ .x = 47.5, .y = 20, .w = 11, .h = 6 }, b[0]);
    try testing.expectEqual(1, l.hit(.{ .x = 52, .y = 24 }).?);
    try testing.expectEqual(null, (TextLayout{ .text = "", .pieces = &.{} }).hit(.{ .x = 0, .y = 0 }));
}

test "#451: annotations: each appearance stream drawn into its Rect (Algorithm 8.1), the state AS names, none Hidden or NoView" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ap = "<< /Type /XObject /Subtype /Form /BBox [0 0 10 20] /Matrix [1 0 0 1 5 5] /Length 12 >>\nstream\n0 0 10 20 re f\nendstream";
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R /Annots [5 0 R 6 0 R 7 0 R 8 0 R] >>",
        try contents(a, ""),
        // Into [100 100 120 140]: the box (moved by its Matrix to 5..15,
        // 5..25) scaled 2 × 2 and moved there.
        "<< /Type /Annot /Subtype /Square /Rect [120 140 100 100] /AP << /N 9 0 R >> >>",
        // A checkbox: the state AS names.
        "<< /Type /Annot /Subtype /Widget /Rect [0 0 10 20] /AS /Off /AP << /N << /Yes 9 0 R /Off 10 0 R >> >> >>",
        "<< /Type /Annot /Subtype /Square /F 2 /Rect [0 0 10 20] /AP << /N 9 0 R >> >>",
        "<< /Type /Annot /Subtype /Square /F 32 /Rect [0 0 10 20] /AP << /N 9 0 R >> >>",
        ap,
        "<< /Type /XObject /Subtype /Form /BBox [0 0 10 20] /Length 15 >>\nstream\n1 0 0 rg 0 0 1 1 re f\nendstream",
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    var shapes: std.ArrayList(path.Path) = .empty;
    for (p.items) |it| if (it == .shape) try shapes.append(a, it.shape);
    try testing.expectEqual(2, shapes.items.len);
    const box = path.bounds(shapes.items[0]).?;
    // `bounds` pads a pixel each way.
    try testing.expectApproxEqAbs(@as(f32, 99), box.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 99), box.y, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 22), box.w, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 42), box.h, 0.01);
    try testing.expectEqual(255, shapes.items[1].paint.solid.r);
}

test "#451: mutated pages with annotations, blend modes and soft masks: drawn or skipped, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const seed = try test_pdf.build(a, .{ .objects = &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R /Annots [5 0 R 5 0 R] /Resources << /ExtGState << /M << /BM [/Screen] /SMask << /S /Alpha /G 6 0 R /BC [1] >> >> >> >> >>",
        try contents(a, "/M gs 0 0 9 9 re f 1 0 0 rg /M gs 2 2 9 9 re S"),
        "<< /Subtype /Widget /Rect [1 1 9 9] /AS /On /AP << /N << /On 6 0 R >> >> /F 4 >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 9 9] /Matrix [2 0 0 2 1 1] /Group << /S /Transparency >> /Resources << /ExtGState << /M << /BM /Multiply >> >> >> /Length 14 >>\nstream\n/M gs 0 0 9 9 re f\nendstream",
    } });
    var prng: std.Random.DefaultPrng = .init(451);
    const r = prng.random();
    const work = try a.alloc(u8, seed.len);
    for (0..1500) |_| {
        @memcpy(work, seed);
        for (0..1 + r.uintLessThan(usize, 4)) |_| work[r.uintLessThan(usize, seed.len)] = switch (r.uintLessThan(u8, 3)) {
            0 => "<>[]()/0123456789 RnfgsMS\n"[r.uintLessThan(usize, 26)],
            else => r.int(u8),
        };
        var d = Document.open(testing.allocator, work, .{}) catch continue;
        defer d.deinit();
        if (d.pageCount() == 0) continue;
        var p = d.page(testing.allocator, 0) catch continue;
        p.deinit();
    }
}

test "#451: drawn: a Multiply blend mixes with the page beneath, a luminosity soft mask shows only where it's light" {
    const Bitmap = @import("../../render/Bitmap.zig");
    const Rasterizer = @import("../../render/Rasterizer.zig");
    const GlyphCache = @import("../../font/GlyphCache.zig");
    const software = @import("../../render/software.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R /Resources << /ExtGState << /M << /BM /Multiply >> /S << /SMask << /S /Luminosity /G 5 0 R >> >> >> >> >>",
        // Gray paper; gray multiplied over it, top left; black through a
        // mask white on its left half only, top right.
        try contents(a, "0.5 g 0 0 40 40 re f q /M gs 0 20 20 20 re f Q q /S gs 0 g 20 20 20 20 re f Q"),
        "<< /Type /XObject /Subtype /Form /BBox [0 0 40 40] /Group << /S /Transparency >> /Length 20 >>\nstream\n1 g 20 20 10 20 re f\nendstream",
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try p.draw(.{ .x = 0, .y = 0, .w = 40, .h = 40 }, ListSink{ .list = &list });
    var px: [40 * 40]u32 = @splat(0xff000000);
    var b: Bitmap = .{ .pixels = &px, .width = 40, .height = 40, .stride = 40 };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 16);
    defer cache.deinit();
    try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
    // Multiply in sRGB values, as the spec and pdftoppm: half of half.
    try testing.expectEqual(0xff404040, px[5 * 40 + 5]);
    try testing.expectEqual(0xff000000, px[5 * 40 + 25]); // the mask's white half
    try testing.expectEqual(0xff808080, px[5 * 40 + 35]); // its black half: hidden
    try testing.expectEqual(0xff808080, px[35 * 40 + 5]); // the paper's gray
}

test "#451: encrypted with AES-128 and AES-256, the empty user password opens them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Written by testdata/pdf/make_encrypted.py and opened by poppler.
    for ([_][]const u8{ @embedFile("../testdata/pdf/aes128.pdf"), @embedFile("../testdata/pdf/aes256.pdf") }, [_][]const u8{ "Encrypted R4", "Encrypted R6" }) |bytes, title| {
        var d = try Document.open(testing.allocator, bytes, .{});
        defer d.deinit();
        var p = try d.page(testing.allocator, 0);
        defer p.deinit();
        try testing.expectEqualStrings("Secret page", try p.text(arena.allocator()));
        const info = (try d.file.dictOf(d.file.trailer.get("Info"))).?;
        try testing.expectEqualStrings(title, info.get("Title").?.string);
    }
}

const ListSink = struct {
    list: *DrawList,
    pub fn draw(s: ListSink, c: DrawList.Command) !void {
        try s.list.add(testing.allocator, c);
    }
};

test "drawn: white paper, a red square where the page puts it, at any size" {
    const Bitmap = @import("../../render/Bitmap.zig");
    const Rasterizer = @import("../../render/Rasterizer.zig");
    const GlyphCache = @import("../../font/GlyphCache.zig");
    const software = @import("../../render/software.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R >>",
        // A red square in the top left quarter, clipped to its left half.
        try contents(a, "q 0 0 10 40 re W n 1 0 0 rg 0 20 20 20 re f Q"),
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    for ([_]usize{ 8, 16 }) |size| {
        var list: DrawList = .{};
        defer list.deinit(testing.allocator);
        const s: f32 = @floatFromInt(size);
        try p.draw(.{ .x = 0, .y = 0, .w = s, .h = s }, ListSink{ .list = &list });
        const px = try testing.allocator.alloc(u32, size * size);
        defer testing.allocator.free(px);
        @memset(px, 0xff000000);
        var b: Bitmap = .{ .pixels = px, .width = @intCast(size), .height = @intCast(size), .stride = size };
        var r = try Rasterizer.init(testing.allocator, 1, 1);
        defer r.deinit(testing.allocator);
        var cache = GlyphCache.init(testing.allocator, 1 << 16);
        defer cache.deinit();
        try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
        const q = size / 4;
        try testing.expectEqual(0xffff0000, px[(q / 2) * size + q / 2]); // red, top left
        try testing.expectEqual(0xffffffff, px[(q / 2) * size + q + q / 2]); // clipped: paper
        try testing.expectEqual(0xffffffff, px[(size - 1) * size + size - 1]); // paper
    }
}

test "#382: a sheared image is drawn through its transform, its pixels where they map and nothing outside; a quarter turn stays a rect" {
    const Bitmap = @import("../../render/Bitmap.zig");
    const Rasterizer = @import("../../render/Rasterizer.zig");
    const GlyphCache = @import("../../font/GlyphCache.zig");
    const software = @import("../../render/software.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Red then blue over two greens, sheared; then the same turned a
    // quarter.
    const img = "BI /W 2 /H 2 /CS /RGB /BPC 8 ID \xff\x00\x00\x00\x00\xff\x00\xff\x00\x00\xff\x00 EI";
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 40 40] /Contents 4 0 R >>",
        try contents(a, "q 20 0 10 20 5 10 cm " ++ img ++ " Q q 0 4 -4 0 4 0 cm " ++ img ++ " Q"),
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try p.draw(.{ .x = 0, .y = 0, .w = 40, .h = 40 }, ListSink{ .list = &list });
    var images: [2]?path.Transform = undefined;
    var n: usize = 0;
    for (list.commands.items) |c| if (c == .image) {
        images[n] = c.image.transform;
        n += 1;
    };
    try testing.expectEqual(2, n);
    try testing.expect(images[0] != null);
    try testing.expectEqual(null, images[1]);
    var px: [40 * 40]u32 = @splat(0xff000000);
    var b: Bitmap = .{ .pixels = &px, .width = 40, .height = 40, .stride = 40 };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 16);
    defer cache.deinit();
    try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
    // Row 12 (a quarter down the quad): its top row, red then blue;
    // row 27: its bottom row, green. Row 0 of the image is its top.
    try testing.expectEqual(0xffff0000, px[12 * 40 + 16]);
    try testing.expectEqual(0xff0000ff, px[12 * 40 + 30]);
    try testing.expectEqual(0xff00ff00, px[27 * 40 + 9]);
    // Its top row leans right of its bottom one: sheared, not a rect.
    try testing.expectEqual(0xffffffff, px[10 * 40 + 8]);
    try testing.expectEqual(0xffffffff, px[29 * 40 + 32]);
    // In its bounds, right of its quad: paper.
    try testing.expectEqual(0xffffffff, px[28 * 40 + 33]);
}

test "a page's decoding is budgeted: forms decoded once, contents within the budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const square = "0 0 1 1 re f" ++ @as([588]u8, @splat(' ')); // 600 bytes
    // In hex: decoded, so it counts (a stream with no filter costs nothing).
    const hex = try std.fmt.allocPrint(a, "<< /Filter /ASCIIHexDecode /Length {d} >>\nstream\n{x}>\nendstream", .{ square.len * 2 + 1, square });
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 10 10] >>",
        "<< /Type /Page /Parent 2 0 R /Contents 5 0 R /Resources << /XObject << /X 6 0 R >> >> >>",
        "<< /Type /Page /Parent 2 0 R /Contents [7 0 R 7 0 R 7 0 R] >>",
        try contents(a, "/X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do /X Do"),
        try std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Form /Filter /ASCIIHexDecode /Length {d} >>\nstream\n{x}>\nendstream", .{ square.len * 2 + 1, square }),
        hex,
    });
    defer d.deinit();
    d.opts.limits.max_decoded = 1500;
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    var shapes: usize = 0;
    for (p.items) |it| shapes += @intFromBool(it == .shape);
    try testing.expectEqual(10, shapes);
    var q = try d.page(testing.allocator, 1);
    defer q.deinit();
    try testing.expectEqual(2, q.items.len); // the third part is over budget
}

test "not a PDF, broken, encrypted: errors; a page past the end too" {
    try testing.expectError(error.NotPdf, Document.open(testing.allocator, "GIF89a", .{}));
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents [4 0 R 4 0 R] >>",
        "<< /Length 3 >>\nstream\n0 g\nendstream",
    });
    defer d.deinit();
    try testing.expectError(error.NoSuchPage, d.page(testing.allocator, 1));
    var p = try d.page(testing.allocator, 0); // contents as an array of streams
    p.deinit();
}

test "review of #369: text is an owned slice the caller frees, nothing else left behind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 50 100 Td (Hello) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const t = try p.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Hello", t);
}

test "review of #369: one unfiltered stream listed many times in Contents is held to the page budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const square = "0 0 1 1 re f" ++ @as([588]u8, @splat(' ')); // 600 bytes
    var kids: std.ArrayList(u8) = .empty;
    for (0..100) |_| try kids.appendSlice(a, "5 0 R ");
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 10 10] >>",
        try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /Contents [{s}] >>", .{kids.items}),
        "<< >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ square.len, square }),
    });
    defer d.deinit();
    d.opts.limits.max_decoded = 1500;
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    try testing.expect(p.items.len <= 2);
}

test "review of #369: a Differences code at the top of i64 is skipped, not an overflow" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 50 100 Td (AB) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /Differences [9223372036854775807 /A /B 65 /B] >> >>",
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    try testing.expectEqual(1, p.spans.len);
}

test "review of #369: text is read in the order a turned page shows it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Rotate 180 /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 50 250 Td (Bottom) Tj ET BT /F1 10 Tf 250 50 Td (Top) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const t = try p.text(testing.allocator);
    defer testing.allocator.free(t);
    try testing.expectEqualStrings("Top\nBottom", t);
}

fn helloDoc(a: std.mem.Allocator) !Document {
    return testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 6 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 50 100 Td (Next) Tj ET BT /F1 10 Tf 100 200 Td (World) Tj -60 0 Td (Hello) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
    });
}

const Reader = struct {
    fn run(d: *Document, out: *[2]u8, k: usize, done: *std.atomic.Value(u32)) void {
        defer _ = done.fetchAdd(1, .release);
        // Late, so `deinit` comes first (and, for many, at once).
        testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        for (0..8) |r| {
            var p = d.page(testing.allocator, (k + r) % 2) catch return;
            defer p.deinit();
            out[0] = @intCast(p.spans.len);
        }
        out[1] = 1;
    }
};

// Racy by nature: without the lock the document's caches are written by
// several tasks at once, which Debug's safety checks catch in some runs.
test "#741: pages of one document read on several tasks at once give what one reader gives" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d = try helloDoc(arena.allocator());
    defer d.deinit();
    var outs: [32][2]u8 = @splat(.{ 0, 0 });
    var done: std.atomic.Value(u32) = .init(0);
    for (&outs, 0..) |*o, k| try d.spawn(testing.io, Reader.run, .{ &d, o, k, &done });
    var p = try d.page(testing.allocator, 0); // and one on this thread
    p.deinit();
    while (done.load(.acquire) < outs.len) testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    for (outs) |o| try testing.expectEqual([2]u8{ 3, 1 }, o);
}

test "#741: a document's tasks all run on the Io of its first: another is refused" {
    const T = struct {
        fn run() void {}
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var doc = try helloDoc(arena.allocator());
    defer doc.deinit();
    try doc.spawn(testing.io, T.run, .{});
    var other = testing.io;
    other.userdata = @ptrFromInt(0x1000);
    try testing.expectError(error.ConcurrencyUnavailable, doc.spawn(other, T.run, .{}));
}

test "#741: a document freed stops its tasks taking more work" {
    const T = struct {
        fn run(d: *Document, seen: *std.atomic.Value(u32)) void {
            while (!d.stopping()) testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            _ = seen.fetchAdd(1, .release);
        }
    };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var doc = try helloDoc(arena.allocator());
    var seen: std.atomic.Value(u32) = .init(0);
    try doc.spawn(testing.io, T.run, .{ &doc, &seen });
    try testing.expect(!doc.stopping());
    doc.deinit(); // returns: the task saw it stop
    try testing.expectEqual(1, seen.load(.acquire));
}

test "#741: deinit waits for a read in flight" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var d = try helloDoc(arena.allocator());
    var out: [2]u8 = .{ 0, 0 };
    var done: std.atomic.Value(u32) = .init(0);
    try d.spawn(testing.io, Reader.run, .{ &d, &out, 0, &done });
    d.deinit();
    try testing.expectEqual(1, done.load(.acquire));
    try testing.expectEqual(1, out[1]);
}

test "#920 review: a glyph whose text is cut part way past max_text: the last caret is its end" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmap = "/CIDInit /ProcSet findresource begin 12 dict begin begincmap 1 begincodespacerange <00> <FF> endcodespacerange 1 beginbfchar <41> <00660069> endbfchar endcmap end end";
    var d = try testDoc(&.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        try contents(a, "BT /F1 10 Tf 20 50 Td (AA) Tj ET"),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 65 /LastChar 65 /Widths [800] /ToUnicode 6 0 R >>",
        try contents(a, cmap),
    });
    defer d.deinit();
    d.opts.limits.max_text = 1;
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    try testing.expectEqualStrings("f", p.spans[0].text);
    try testing.expectEqual(2, p.spans[0].carets.len);
    try testing.expectApproxEqAbs(8, p.spans[0].carets[1], 0.01);
}

test "#920 review: a hit on sheared text measures its line across the glyphs' slant, not straight up" {
    // Glyphs leaning right (up is (1, -1) for each unit up): a point on
    // the leaning line's carets is on it.
    const s = @sqrt(0.5);
    const pieces = [_]TextLayout.Piece{
        .{ .start = 0, .len = 1, .origin = .{ .x = 20, .y = 50 }, .dir = .{ .x = 1, .y = 0 }, .up = .{ .x = s, .y = -s }, .size = 10, .carets = &.{ 0, 36 } },
        .{ .start = 2, .len = 1, .origin = .{ .x = 60, .y = 60 }, .dir = .{ .x = 1, .y = 0 }, .up = .{ .x = 0, .y = -1 }, .size = 10, .carets = &.{ 0, 7 } },
    };
    const l: TextLayout = .{ .text = "A B", .pieces = &pieces };
    try testing.expectEqual(1, l.hit(.{ .x = 56, .y = 50 }).?);
}

test "#920 review: a box ends where its glyphs do: a wide one before a step back, a mirrored one leftward" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // B, 7 wide (past 0.6 em), then a step back: AB's box reaches 13.
    var d = try layoutPage(a, "", "BT /F1 10 Tf 20 50 Td [(AB) 2000 (A)] TJ ET");
    defer d.deinit();
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    const l = try p.layout(a);
    const o = l.pieces[0].origin.x;
    const b = (try l.boxes(a, 0, 2))[0];
    try testing.expectApproxEqAbs(o, b.x, 0.01);
    try testing.expectApproxEqAbs(13, b.w, 0.01);
    // Mirrored by -100 Tz: A drawn from its caret leftward, 6 wide.
    var e = try layoutPage(a, "", "BT /F1 10 Tf -100 Tz 50 50 Td (AB) Tj ET");
    defer e.deinit();
    var q = try e.page(testing.allocator, 0);
    defer q.deinit();
    const m = try q.layout(a);
    const c = (try m.boxes(a, 0, 1))[0];
    try testing.expectApproxEqAbs(6, c.w, 0.01);
}

test "#920 review: a box covers a run whose carets go back and forth, its letters drawn past both ends" {
    // `[(AB) -1000 (C) 2000 (D)]`: C drawn at 23, D back at 9.
    const pieces = [_]TextLayout.Piece{
        .{ .start = 0, .len = 5, .origin = .{ .x = 0, .y = 0 }, .dir = .{ .x = 1, .y = 0 }, .up = .{ .x = 0, .y = -1 }, .size = 10, .carets = &.{ 0, 6, 13, 23, 9, 16 }, .ends = &.{ 6, 13, 23, 30, 16 } },
    };
    const l: TextLayout = .{ .text = "AB CD", .pieces = &pieces };
    const b = try l.boxes(testing.allocator, 0, 5);
    defer testing.allocator.free(b);
    try testing.expectEqual(1, b.len);
    try testing.expect(b[0].x <= 0 and b[0].x + b[0].w >= 30);
}

test "#980: a DjVu page through the page source: its box at its dpi, one image, its words as text" {
    const gpa = std.testing.allocator;
    var d = try Document.openDjvu(gpa, @embedFile("../testdata/djvu/zones.djvu"), .{});
    defer d.deinit();
    try std.testing.expectEqual(@as(usize, 1), d.pageCount());
    const sz = d.pageSize(0);
    try std.testing.expectApproxEqAbs(@as(f32, 48), sz.w, 0.01); // 200 px at 300 dpi
    try std.testing.expectApproxEqAbs(@as(f32, 21.6), sz.h, 0.01);
    var p = try d.page(gpa, 0);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.items.len);
    try std.testing.expectEqual(@as(u32, 200), p.items[0].image.width);
    const text = try p.text(gpa);
    defer gpa.free(text);
    for ([_][]const u8{ "ABCDE", "jEBCA", "CAB", "jade", "ACED" }) |w| try std.testing.expect(std.mem.indexOf(u8, text, w) != null);
    // Text alone: no image.
    var t = try d.pageWith(gpa, 0, .{ .text_only = true });
    defer t.deinit();
    try std.testing.expectEqual(@as(usize, 0), t.items.len);
    try std.testing.expectEqual(@as(usize, 8), t.spans.len);
}

test "#978: an EPS run onto its bounding box, drawn as Ghostscript draws it (within edges' anti-aliasing)" {
    const Bitmap = @import("../../render/Bitmap.zig");
    const Rasterizer = @import("../../render/Rasterizer.zig");
    const GlyphCache = @import("../../font/GlyphCache.zig");
    const software = @import("../../render/software.zig");
    const png = @import("../png.zig");
    var d = try Document.openPs(testing.allocator, @embedFile("../testdata/ps/shapes.eps"), .{});
    defer d.deinit();
    try testing.expectEqual(@as(usize, 1), d.pageCount());
    const sz = d.pageSize(0);
    try testing.expectEqual(Size{ .w = 200, .h = 150 }, sz);
    var p = try d.page(testing.allocator, 0);
    defer p.deinit();
    var list: DrawList = .{};
    defer list.deinit(testing.allocator);
    try p.draw(.{ .x = 0, .y = 0, .w = 200, .h = 150 }, ListSink{ .list = &list });
    const px = try testing.allocator.alloc(u32, 200 * 150);
    defer testing.allocator.free(px);
    @memset(px, 0xff000000);
    var b: Bitmap = .{ .pixels = px, .width = 200, .height = 150, .stride = 200 };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 16);
    defer cache.deinit();
    try software.render(testing.allocator, list.commands.items, &b, &r, &cache);
    const ref = try png.decode(testing.allocator, @embedFile("../testdata/ps/shapes.ref.png"), .{});
    defer ref.deinit(testing.allocator);
    var sum: u64 = 0;
    var far: usize = 0;
    for (px, ref.pixels) |a, e| {
        var most: u32 = 0;
        inline for (.{ 16, 8, 0 }) |sh| {
            const dd: u32 = @abs(@as(i32, @intCast((a >> sh) & 255)) - @as(i32, @intCast((e >> sh) & 255)));
            sum += dd;
            most = @max(most, dd);
        }
        far += @intFromBool(most > 64);
    }
    // The pictures smoothed where Ghostscript repeats pixels (no /Interpolate): zui's renderer
    // always interpolates a magnified image; the paths alone match to their edges.
    try testing.expect(sum / (px.len * 3) <= 6);
    try testing.expect(far * 30 <= px.len);
}
