// SPDX-License-Identifier: MIT

//! zui's benchmarks, run without a screen: frames built and rendered
//! into memory as a headless window would, and the layers below on their
//! own. `main.zig` runs them in a release build (`zig build bench`); the
//! tests run them small, so they keep working.
//!
//! By area (`budget.Area`, `--area`):
//!
//! - build: `build_<example>`, one frame of each example in examples/
//!   (1280×800) built: the app's `build`, widgets, layout, text runs
//!   (cached as in any frame after the first), the draw list.
//! - render: `render_<example>`, that frame drawn whole into a bitmap by
//!   the software renderer (no damage: every pixel); `render_widgets_2x`
//!   at 2560×1600, scale 2 (HiDPI); `render_svg` and `render_pdf` the
//!   SVG and PDF below drawn at 1024 px; `render_image_down` an 800×600
//!   photo shrunk 4×: averaged into the image cache in warm-up, then
//!   found there (its pixels hashed, the cached ones drawn);
//!   `render_backdrop_1080p` (#956) the photo over a 1920×1080 window,
//!   a frosted panel over half of it.
//! - damage: `damage_widgets`, the dirty rectangles between the widgets
//!   frame and a copy with one rect changed in the middle.
//! - text: `shape_latin` (a 16 KiB paragraph in Inter), `shape_code`
//!   (code in JetBrains Mono, its ligatures on), `wrap_latin` (the
//!   paragraph's run cut into lines 480 px wide).
//! - layout: `layout_rows`, 1000 rows of three boxes laid out from
//!   scratch, as a frame does.
//! - images: `decode_png`, `decode_jpeg` (tools/bench/data: an 800×600
//!   Mandelbrot made with ffmpeg: zlib's PNG, baseline 4:2:0 JPEG),
//!   `parse_svg` (400 shapes: paths, curves, arcs, gradients, dashes,
//!   groups), `open_pdf` (a page of 60 lines of text and paths: opened
//!   and its page run).
//!
//! Each benchmark times one operation, repeated within a sample until it
//! takes `min_sample_ms` (so short ones aren't lost in the clock's
//! resolution), after warm-up samples; memory goes through a
//! `zui.stats.Counting` allocator from its setup on.
// ponytail: one size per benchmark, Latin text only, a baseline JPEG
// only; add sizes, scripts (Arabic, Devanagari) and progressive files
// when work on them wants numbers.

const std = @import("std");
const zui = @import("zui");
const budget = @import("budget.zig");
const Area = budget.Area;
const Result = budget.Result;
const Counting = zui.stats.Counting;

/// Shortest sample, ms: operations faster than this are repeated within
/// a sample.
const min_sample_ms = 2.0;

/// The examples whose frames are benchmarked: name and module.
const examples = .{
    .{ "hello", @import("hello") },
    .{ "todo", @import("todo") },
    .{ "widgets", @import("widgets") },
    .{ "form", @import("form") },
    .{ "signup", @import("signup") },
};

/// The runner: what to run and how often, and the results so far.
pub const Bench = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Samples timed per benchmark, after `warmup` untimed ones.
    samples: usize = 10,
    warmup: usize = 2,
    /// Small inputs and no repeats within a sample: for tests.
    tiny: bool = false,
    /// Only this area's benchmarks; null: all.
    area: ?Area = null,
    /// Only benchmarks whose name holds this.
    filter: ?[]const u8 = null,
    /// Each result as a line of JSON (flushed after each).
    out: ?*std.Io.Writer = null,
    /// Told of each result too (a table for people).
    on_result: ?*const fn (Result) void = null,
    /// Every result, in order run. Names are static.
    results: std.ArrayList(Result) = .empty,

    /// Frees the results.
    pub fn deinit(b: *Bench) void {
        b.results.deinit(b.gpa);
    }

    /// Runs every benchmark `area` and `filter` let through.
    pub fn all(b: *Bench) !void {
        inline for (examples) |e| try b.example(e[0], e[1].App, false);
        try b.example("widgets", @import("widgets").App, true);
        try b.text();
        try b.rankPaths();
        try b.layoutRows();
        try b.images();
        try b.grids();
    }

    fn wants(b: *const Bench, area: Area, name: []const u8) bool {
        if (b.area) |a| if (a != area) return false;
        const f = b.filter orelse return true;
        return std.mem.indexOf(u8, name, f) != null;
    }

    fn now(b: *const Bench) std.Io.Timestamp {
        return .now(b.io, .awake);
    }

    fn msSince(b: *const Bench, t: std.Io.Timestamp) f64 {
        const ns: f64 = @floatFromInt(t.durationTo(b.now()).toNanoseconds());
        return ns / std.time.ns_per_ms;
    }

    /// Times `op.run()` (a pointer to anything with `run() !void`) and
    /// records it. Its memory is `counting`'s: the peak from what's in
    /// use now.
    fn measure(b: *Bench, area: Area, comptime name: []const u8, counting: *Counting, op: anytype) !void {
        if (!b.wants(area, name)) return;
        counting.peak = counting.in_use;
        // How many runs make a sample: one, timed, says.
        var reps: usize = 1;
        if (!b.tiny) {
            const t = b.now();
            try op.run();
            const once = @max(b.msSince(t), 1e-6);
            reps = @intFromFloat(@min(@ceil(min_sample_ms / once), 1e6));
        }
        for (0..b.warmup) |_| for (0..reps) |_| try op.run();
        const samples = try b.gpa.alloc(f64, b.samples);
        defer b.gpa.free(samples);
        const allocs_before = counting.allocations;
        for (samples) |*s| {
            const t = b.now();
            for (0..reps) |_| try op.run();
            s.* = b.msSince(t) / @as(f64, @floatFromInt(reps));
        }
        const ops: u64 = @intCast(b.samples * reps);
        const sum = budget.summarize(samples);
        const r: Result = .{
            .name = name,
            .area = area,
            .ms = sum.median,
            .min_ms = sum.min,
            .max_ms = sum.max,
            .spread = sum.spread,
            .runs = b.samples,
            .peak_kb = std.math.divCeil(u64, counting.peak, 1024) catch unreachable,
            .allocs = (counting.allocations - allocs_before) / ops,
        };
        try b.results.append(b.gpa, r);
        if (b.out) |w| {
            try budget.write(w, r);
            try w.flush();
        }
        if (b.on_result) |f| f(r);
    }

    /// An example's frame: built, rendered, and for widgets its damage.
    fn example(b: *Bench, comptime name: []const u8, comptime App: type, comptime hidpi: bool) !void {
        const build_name = "build_" ++ name;
        const render_name = "render_" ++ name ++ if (hidpi) "_2x" else "";
        const damage_name = "damage_" ++ name;
        const has_damage = comptime std.mem.eql(u8, name, "widgets") and !hidpi;
        if (!(b.wants(.build, build_name) and !hidpi) and !b.wants(.render, render_name) and !(has_damage and b.wants(.damage, damage_name))) return;
        var counting: Counting = .{ .child = b.gpa };
        const gpa = counting.allocator();
        const scale: f32 = if (hidpi) 2 else 1;
        var s: Screen(App) = undefined;
        try s.init(gpa, b.io, if (b.tiny) 320 else 1280, if (b.tiny) 200 else 800, scale, try initApp(App, gpa));
        defer s.deinit();
        // The first frame lays out and shapes everything; the ones timed
        // are frames after it, as a window builds them.
        try s.build();
        if (!hidpi) try b.measure(.build, build_name, &counting, &BuildOp(App){ .s = &s });
        try s.build();
        try b.measure(.render, render_name, &counting, &RenderOp(App){ .s = &s });
        if (has_damage and b.wants(.damage, damage_name)) {
            const prev = try gpa.dupe(zui.DrawList.Command, s.frame.list.commands.items);
            defer gpa.free(prev);
            const cur = try gpa.dupe(zui.DrawList.Command, prev);
            defer gpa.free(cur);
            var rects: usize = 0;
            for (cur) |c| rects += @intFromBool(c == .rect);
            var seen: usize = 0;
            for (cur) |*c| if (c.* == .rect) {
                seen += 1;
                if (seen == rects / 2 + 1) {
                    c.rect.color.r +%= 1;
                    break;
                }
            };
            var op: DamageOp = .{ .prev = prev, .cur = cur, .screen = .{ .x0 = 0, .y0 = 0, .x1 = s.bitmap.width, .y1 = s.bitmap.height }, .fonts = s.ui.glyphs.fonts.items };
            try b.measure(.damage, damage_name, &counting, &op);
        }
    }

    fn text(b: *Bench) !void {
        if (!b.wants(.text, "shape_latin") and !b.wants(.text, "shape_code") and !b.wants(.text, "wrap_latin")) return;
        var counting: Counting = .{ .child = b.gpa };
        const gpa = counting.allocator();
        const sans = try zui.Font.parse(zui.fonts.sans);
        const mono = try zui.Font.parse(zui.fonts.mono);
        const sans_faces = [_]zui.text.Face{.{ .font = &sans, .id = 0 }};
        const mono_faces = [_]zui.text.Face{.{ .font = &mono, .id = 1 }};
        const n: usize = if (b.tiny) 512 else 16 << 10;
        const para = try repeat(gpa, latin, n);
        defer gpa.free(para);
        const source = try repeat(gpa, code, n);
        defer gpa.free(source);

        var latin_op: ShapeOp = .{ .gpa = gpa, .faces = &sans_faces, .text = para };
        try b.measure(.text, "shape_latin", &counting, &latin_op);
        var code_op: ShapeOp = .{ .gpa = gpa, .faces = &mono_faces, .text = source };
        try b.measure(.text, "shape_code", &counting, &code_op);
        if (b.wants(.text, "wrap_latin")) {
            const run = try zui.text.run.shape(gpa, &sans_faces, para, 16, null);
            defer gpa.free(run.glyphs);
            var wrap_op: WrapOp = .{ .gpa = gpa, .shaped = &run, .text = para };
            defer wrap_op.lines.deinit(gpa);
            try b.measure(.text, "wrap_latin", &counting, &wrap_op);
        }
    }

    /// A file finder's palette over a project's paths (#649): ranking
    /// them for one keystroke of "component" (each run the next
    /// prefix), and an idle frame's look-up of the kept ranking.
    fn rankPaths(b: *Bench) !void {
        if (!b.wants(.text, "rank_paths") and !b.wants(.text, "rank_paths_kept")) return;
        var counting: Counting = .{ .child = b.gpa };
        const gpa = counting.allocator();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const paths = try makePaths(arena.allocator(), if (b.tiny) 200 else 12_000);
        var op: RankOp = .{ .gpa = gpa, .paths = paths };
        try b.measure(.text, "rank_paths", &counting, &op);
        if (b.wants(.text, "rank_paths_kept")) {
            var ranks: zui.text.fuzzy.Ranks = .init(gpa);
            defer ranks.deinit();
            var kept: KeptOp = .{ .ranks = &ranks, .paths = paths };
            try kept.run();
            try b.measure(.text, "rank_paths_kept", &counting, &kept);
        }
    }

    fn layoutRows(b: *Bench) !void {
        if (!b.wants(.layout, "layout_rows")) return;
        var counting: Counting = .{ .child = b.gpa };
        var op: LayoutOp = .{ .arena = .init(counting.allocator()), .rows = if (b.tiny) 50 else 1000 };
        defer op.arena.deinit();
        try b.measure(.layout, "layout_rows", &counting, &op);
    }

    /// A terminal's full-window grid of cells (#748), every cell drawn:
    /// built, and rendered at 1080p, at 1080p on a scale 2 screen (4K
    /// pixels, glyphs twice the size) and at 4K, on every core and on one.
    fn grids(b: *Bench) !void {
        const sizes = .{
            .{ "grid_1080p", 1920, 1080, 1, null },
            .{ "grid_1080p_2x", 1920, 1080, 2, null },
            .{ "grid_4k", 3840, 2160, 1, null },
            .{ "grid_4k_1t", 3840, 2160, 1, 1 },
        };
        inline for (sizes) |z| {
            const build_name = "build_" ++ z[0];
            const render_name = "render_" ++ z[0];
            const builds = comptime !std.mem.endsWith(u8, z[0], "_1t") and !std.mem.endsWith(u8, z[0], "_2x");
            if ((builds and b.wants(.build, build_name)) or b.wants(.render, render_name)) {
                var counting: Counting = .{ .child = b.gpa };
                const gpa = counting.allocator();
                var s: Screen(Grid) = undefined;
                try s.init(gpa, b.io, if (b.tiny) 160 else z[1], if (b.tiny) 90 else z[2], z[3], .{});
                defer s.deinit();
                s.ui.render_threads.count = z[4];
                try s.app.register(&s.ui);
                try s.build();
                if (builds) try b.measure(.build, build_name, &counting, &BuildOp(Grid){ .s = &s });
                try s.build();
                try b.measure(.render, render_name, &counting, &RenderOp(Grid){ .s = &s });
            }
        }
    }

    fn images(b: *Bench) !void {
        var counting: Counting = .{ .child = b.gpa };
        const gpa = counting.allocator();
        var png_op: DecodeOp(zui.media.png) = .{ .gpa = gpa, .bytes = photo_png };
        try b.measure(.images, "decode_png", &counting, &png_op);
        var jpeg_op: DecodeOp(zui.media.jpeg) = .{ .gpa = gpa, .bytes = photo_jpeg };
        try b.measure(.images, "decode_jpeg", &counting, &jpeg_op);

        const svg_text = try makeSvg(gpa, if (b.tiny) 20 else 400);
        defer gpa.free(svg_text);
        var svg_op: SvgOp = .{ .gpa = gpa, .text = svg_text };
        try b.measure(.images, "parse_svg", &counting, &svg_op);
        const pdf_bytes = try makePdf(gpa, if (b.tiny) 5 else 60);
        defer gpa.free(pdf_bytes);
        var pdf_op: PdfOp = .{ .gpa = gpa, .bytes = pdf_bytes };
        try b.measure(.images, "open_pdf", &counting, &pdf_op);

        const side: i32 = if (b.tiny) 128 else 1024;
        if (b.wants(.render, "render_svg")) {
            var doc = try zui.media.svg.parse(gpa, svg_text, .{});
            defer doc.deinit();
            var s: Screen(Drawing(zui.media.svg.Document)) = undefined;
            try s.init(gpa, b.io, side, side, 1, .{ .what = &doc });
            defer s.deinit();
            try s.build();
            try b.measure(.render, "render_svg", &counting, &RenderOp(Drawing(zui.media.svg.Document)){ .s = &s });
        }
        if (b.wants(.render, "render_pdf")) {
            var doc = try zui.media.pdf.Document.open(gpa, pdf_bytes, .{});
            defer doc.deinit();
            var page = try doc.page(gpa, 0);
            defer page.deinit();
            var s: Screen(Drawing(zui.media.pdf.Page)) = undefined;
            try s.init(gpa, b.io, side, side, 1, .{ .what = &page });
            defer s.deinit();
            try s.build();
            try b.measure(.render, "render_pdf", &counting, &RenderOp(Drawing(zui.media.pdf.Page)){ .s = &s });
        }
        if (b.wants(.render, "render_image_down")) {
            const img = try zui.media.png.decode(gpa, photo_png, .{});
            defer img.deinit(gpa);
            var s: Screen(Picture) = undefined;
            try s.init(gpa, b.io, 400, 300, 1, .{ .img = img });
            defer s.deinit();
            try s.build();
            try b.measure(.render, "render_image_down", &counting, &RenderOp(Picture){ .s = &s });
        }
        if (b.wants(.render, "render_backdrop_1080p")) {
            const img = try zui.media.png.decode(gpa, photo_png, .{});
            defer img.deinit(gpa);
            var s: Screen(Frosted) = undefined;
            try s.init(gpa, b.io, if (b.tiny) 160 else 1920, if (b.tiny) 90 else 1080, 1, .{ .img = img });
            defer s.deinit();
            try s.build();
            try b.measure(.render, "render_backdrop_1080p", &counting, &RenderOp(Frosted){ .s = &s });
        }
    }
};

/// A window's worth of frames for `App`, without the window: a `Ui`
/// with the bundled sans, a bitmap to render into, the last frame.
fn Screen(comptime App: type) type {
    return struct {
        const S = @This();
        ui: zui.Ui,
        sans: zui.fonts.Sans,
        app: App,
        bitmap: zui.Bitmap,
        scale: f32,
        frame: zui.Ui.Frame = undefined,

        /// In place: the Ui points at `sans`'s faces.
        /// `width` × `height` logical, the bitmap that times `scale`.
        fn init(s: *S, gpa: std.mem.Allocator, io: std.Io, width: i32, height: i32, scale: f32, app: App) !void {
            s.* = .{ .ui = .init(gpa), .sans = undefined, .app = app, .bitmap = undefined, .scale = scale };
            errdefer s.ui.deinit();
            try s.sans.init(&s.ui);
            // Renders split across threads, as `Ui.run` does with its Io.
            s.ui.render_threads.io = io;
            const k: i32 = @intFromFloat(scale);
            const n: usize = @intCast(width * k * height * k);
            s.bitmap = .{ .pixels = try gpa.alloc(u32, n), .width = width * k, .height = height * k, .stride = @intCast(width * k) };
        }

        fn deinit(s: *S) void {
            if (@hasDecl(App, "deinit")) s.app.deinit();
            s.ui.gpa.free(s.bitmap.pixels);
            s.ui.deinit();
        }

        fn build(s: *S) !void {
            s.frame = try s.ui.begin(@floatFromInt(s.bitmap.width), @floatFromInt(s.bitmap.height), s.scale);
            try App.build(&s.app, &s.frame);
            try s.frame.end();
        }
    };
}

fn initApp(comptime App: type, gpa: std.mem.Allocator) !App {
    if (@hasDecl(App, "init")) return App.init(gpa);
    if (@hasField(App, "gpa")) return .{ .gpa = gpa };
    return .{};
}

fn BuildOp(comptime App: type) type {
    return struct {
        s: *Screen(App),
        fn run(o: *const @This()) !void {
            try o.s.build();
        }
    };
}

fn RenderOp(comptime App: type) type {
    return struct {
        s: *Screen(App),
        fn run(o: *const @This()) !void {
            try o.s.ui.render(&o.s.frame, &o.s.bitmap);
        }
    };
}

/// An app drawing a document (an SVG, a PDF page) over the window.
fn Drawing(comptime Doc: type) type {
    return struct {
        what: *const Doc,
        pub fn build(app: *@This(), f: *zui.Ui.Frame) !void {
            // A background first: each render starts over, not on the last.
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .{ .r = 255, .g = 255, .b = 255 } } });
            try app.what.draw(.{ .x = 0, .y = 0, .w = f.width, .h = f.height }, f);
        }
    };
}

/// A terminal's screen: monospace cells filling the window, as a full
/// screen program (htop, a pager scrolling) redraws them every frame.
/// Each frame's cells differ from the last's: their characters, colors
/// (16 named, 256 indexed and true colors), a background on about one
/// cell in four, every eighth bold, a few wide (two cells).
const Grid = struct {
    regular: zui.Font = undefined,
    bold: zui.Font = undefined,
    ids: [2]u16 = .{ 0, 0 },
    /// Glyphs of printable ASCII and a few box drawing characters.
    glyphs: [2][chars.len]u16 = undefined,
    frame: u32 = 0,

    const chars: [95 + box.len]u21 = blk: {
        var a: [95 + box.len]u21 = undefined;
        for (0..95) |k| a[k] = 32 + k;
        for (box, 95..) |cp, k| a[k] = cp;
        break :blk a;
    };
    const box = [_]u21{ 0x2500, 0x2502, 0x250C, 0x2510, 0x2514, 0x2518, 0x2588 };
    const size = 14;

    fn register(g: *Grid, ui: *zui.Ui) !void {
        g.regular = try zui.Font.parse(zui.fonts.mono);
        g.bold = try zui.Font.parse(zui.fonts.mono_bold);
        g.ids = .{ try ui.glyphs.addFont(g.regular), try ui.glyphs.addFont(g.bold) };
        for ([_]*const zui.Font{ &g.regular, &g.bold }, 0..) |font, k| {
            for (chars, 0..) |cp, i| g.glyphs[k][i] = font.glyphIndex(cp);
        }
    }

    fn color(h: u64) zui.Color {
        const c: u8 = @truncate(h);
        return switch (h >> 8 & 3) {
            // 16 named, as a terminal's palette.
            0 => .{ .r = if (c & 1 != 0) 205 else 30, .g = if (c & 2 != 0) 205 else 30, .b = if (c & 4 != 0) 205 else 30 },
            // 256 indexed: the 6×6×6 cube.
            1 => .{ .r = (c % 6) * 51, .g = (c / 6 % 6) * 51, .b = (c / 36 % 6) * 51 },
            else => .{ .r = @truncate(h >> 16), .g = @truncate(h >> 24), .b = @truncate(h >> 32) },
        };
    }

    pub fn build(g: *Grid, f: *zui.Ui.Frame) !void {
        g.frame +%= 1;
        const px = size * f.scale;
        const cell_w = @round(px * 0.6);
        const cell_h = @ceil(zui.text.lineMetrics(&g.regular, px).height);
        const ascent = @round(zui.text.lineMetrics(&g.regular, px).ascent);
        try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .{ .r = 24, .g = 24, .b = 24 } } });
        const cols: usize = @intFromFloat(@floor(f.width / cell_w));
        const rows: usize = @intFromFloat(@floor(f.height / cell_h));
        for (0..rows) |r| {
            var c: usize = 0;
            while (c < cols) : (c += 1) {
                const h = std.hash.Wyhash.hash(g.frame, std.mem.asBytes(&[2]usize{ r, c }));
                const wide = h % 97 == 0 and c + 1 < cols;
                const w: f32 = if (wide) 2 * cell_w else cell_w;
                const x = @as(f32, @floatFromInt(c)) * cell_w;
                const y = @as(f32, @floatFromInt(r)) * cell_h;
                if (h >> 40 & 3 == 0) try f.draw(.{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = w, .h = cell_h }, .color = color(h >> 13) } });
                const bold: usize = @intFromBool(h >> 42 & 7 == 0);
                const i = if (wide) chars.len - 1 else (h >> 45) % (chars.len - box.len);
                try f.draw(.{ .glyph = .{ .font = g.ids[bold], .id = g.glyphs[bold][i], .size = px, .x = x, .y = y + ascent, .color = color(h >> 3) } });
                if (wide) c += 1;
            }
        }
    }
};

/// An app drawing an image at a quarter of its size.
const Picture = struct {
    img: zui.media.png.Image,
    pub fn build(app: *Picture, f: *zui.Ui.Frame) !void {
        const w: f32 = @floatFromInt(app.img.width / 4);
        const h: f32 = @floatFromInt(app.img.height / 4);
        try f.draw(.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = w, .h = h }, .pixel_width = app.img.width, .pixel_height = app.img.height, .pixels = app.img.pixels } });
    }
};

/// #956: the photo filling the window, a frosted panel over its middle
/// (a rounded clip, its backdrop blurred σ 16 and saturated, a
/// translucent fill and an edge): the backdrop copied, filtered and put
/// back on every render.
const Frosted = struct {
    img: zui.media.png.Image,
    const steps = [_]zui.DrawList.FilterStep{ .{ .op = .{ .blur = .{ .x = 16, .y = 16 } } }, .{ .op = .{ .saturate = 1.6 } } };
    /// The photo, then the frosted panel over it.
    pub fn build(app: *Frosted, f: *zui.Ui.Frame) !void {
        try f.draw(.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .pixel_width = app.img.width, .pixel_height = app.img.height, .pixels = app.img.pixels } });
        const box: zui.DrawList.Rect = .{ .x = f.width * 0.25, .y = f.height * 0.25, .w = f.width * 0.5, .h = f.height * 0.5 };
        const segs = try f.arena.create([18]zui.path.Segment);
        try f.draw(.{ .push_group = .{ .bounds = box, .clip = .{ .segments = zui.path.roundedRect(segs, box, .all(16)), .paint = .{ .solid = .{ .r = 255, .g = 255, .b = 255 } } }, .backdrop = &steps } });
        try f.draw(.{ .rect = .{ .bounds = box, .color = .{ .r = 255, .g = 255, .b = 255, .a = 72 }, .radius = .all(16) } });
        try f.draw(.{ .border = .{ .bounds = box, .color = .{ .r = 255, .g = 255, .b = 255, .a = 128 }, .width = 1, .radius = .all(16) } });
        try f.draw(.pop_group);
    }
};

const DamageOp = struct {
    prev: []const zui.DrawList.Command,
    cur: []const zui.DrawList.Command,
    screen: zui.damage.Area,
    fonts: []const zui.Font,
    fn run(o: *const DamageOp) !void {
        std.mem.doNotOptimizeAway(zui.damage.diff(o.prev, o.cur, o.screen, o.fonts));
    }
};

const ShapeOp = struct {
    gpa: std.mem.Allocator,
    faces: []const zui.text.Face,
    text: []const u8,
    fn run(o: *const ShapeOp) !void {
        const r = try zui.text.run.shape(o.gpa, o.faces, o.text, 16, null);
        o.gpa.free(r.glyphs);
    }
};

/// `paths` as fuzzy candidates.
const PathLabels = struct {
    paths: []const []const u8,
    pub fn label(l: PathLabels, k: usize) ?[]const u8 {
        return l.paths[k];
    }
};

/// The prefixes of "component", one a run, as typed.
const keystrokes = [_][]const u8{ "c", "co", "com", "comp", "compo", "compon", "compone", "componen", "component" };

const RankOp = struct {
    gpa: std.mem.Allocator,
    paths: []const []const u8,
    next: usize = 0,
    fn run(o: *RankOp) !void {
        const q = keystrokes[o.next % keystrokes.len];
        o.next += 1;
        const got = try zui.text.fuzzy.rank(o.gpa, q, o.paths.len, PathLabels{ .paths = o.paths });
        o.gpa.free(got);
    }
};

const KeptOp = struct {
    ranks: *zui.text.fuzzy.Ranks,
    paths: []const []const u8,
    fn run(o: *const KeptOp) !void {
        o.ranks.beginFrame(0);
        _ = try o.ranks.get(0, 1, "comp", o.paths.len, PathLabels{ .paths = o.paths });
    }
};

const WrapOp = struct {
    gpa: std.mem.Allocator,
    shaped: *const zui.text.run.Run,
    text: []const u8,
    lines: std.ArrayList(zui.text.wrap.Line) = .empty,
    fn run(o: *WrapOp) !void {
        o.lines.clearRetainingCapacity();
        try zui.text.wrap.wrap(o.gpa, o.shaped, o.text, 480, &o.lines);
    }
};

const LayoutOp = struct {
    arena: std.heap.ArenaAllocator,
    rows: usize,
    fn run(o: *LayoutOp) !void {
        _ = o.arena.reset(.retain_capacity);
        const layout = zui.layout;
        var l: layout.Layout = .init(o.arena.allocator());
        const column = try l.node(.none, .{ .dir = .column, .width = .grow, .gap = 2 });
        for (0..o.rows) |_| {
            const row = try l.node(column, .{ .width = .grow, .height = .fixed(24), .gap = 8, .padding = .all(4), .cross_align = .center });
            _ = try l.node(row, .{ .width = .fixed(16), .height = .fixed(16) });
            _ = try l.node(row, .{ .width = .grow, .height = .fixed(16) });
            _ = try l.node(row, .{ .width = .fixed(80), .height = .fixed(16) });
        }
        l.solve(.{ .x = 0, .y = 0, .w = 1280, .h = 800 });
        std.mem.doNotOptimizeAway(l.rect(column));
    }
};

/// Decodes and frees an image with `codec.decode`.
fn DecodeOp(comptime codec: type) type {
    return struct {
        gpa: std.mem.Allocator,
        bytes: []const u8,
        fn run(o: *const @This()) !void {
            const img = try codec.decode(o.gpa, o.bytes, .{});
            img.deinit(o.gpa);
        }
    };
}

const SvgOp = struct {
    gpa: std.mem.Allocator,
    text: []const u8,
    fn run(o: *const SvgOp) !void {
        var doc = try zui.media.svg.parse(o.gpa, o.text, .{});
        doc.deinit();
    }
};

const PdfOp = struct {
    gpa: std.mem.Allocator,
    bytes: []const u8,
    fn run(o: *const PdfOp) !void {
        var doc = try zui.media.pdf.Document.open(o.gpa, o.bytes, .{});
        defer doc.deinit();
        var page = try doc.page(o.gpa, 0);
        page.deinit();
    }
};

const photo_png = @embedFile("data/photo.png");
const photo_jpeg = @embedFile("data/photo.jpg");

const latin = "The quick brown fox jumps over the lazy dog; sphinx of black quartz, judge my vow. Waltz, bad nymph, for quick jigs vex! ";
const code = "fn next(it: *Iter) ?u32 { if (it.i >= it.len) return null; it.i += 1; return it.items[it.i - 1] != 0 or x <= y; } // -> => ==\n";

/// `unit` repeated to at least `n` bytes; the caller frees it.
fn repeat(gpa: std.mem.Allocator, unit: []const u8, n: usize) ![]u8 {
    const out = try gpa.alloc(u8, (n + unit.len - 1) / unit.len * unit.len);
    for (0..out.len / unit.len) |k| @memcpy(out[k * unit.len ..][0..unit.len], unit);
    return out;
}

/// An SVG of `n` shapes on a grid: paths with curves and arcs, rounded
/// rects, circles, gradients, dashed strokes, groups at an opacity.
/// `n` paths shaped like a web project's (packages, folders, kebab-case
/// names, a few extensions), the same every run.
fn makePaths(arena: std.mem.Allocator, n: usize) ![]const []const u8 {
    const packages = [_][]const u8{ "core", "common", "forms", "router", "animations", "platform-browser", "compiler", "elements", "service-worker", "localize" };
    const dirs = [_][]const u8{ "src", "test", "src/render3", "src/util", "testing/src", "src/di", "src/view", "schematics/migrations" };
    const words = [_][]const u8{ "view", "node", "query", "injector", "change", "detection", "render", "template", "binding", "pipe", "zone", "style", "event", "listener", "factory", "resolver", "context", "element", "token", "provider", "component" };
    const exts = [_][]const u8{ ".ts", ".spec.ts", ".d.ts", ".js", ".json", ".md" };
    const out = try arena.alloc([]const u8, n);
    var seed: u64 = 0x9e3779b97f4a7c15;
    for (out, 0..) |*p, i| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const r = seed >> 16;
        p.* = try std.fmt.allocPrint(arena, "packages/{s}/{s}/{s}-{s}{d}{s}", .{
            packages[r % packages.len],
            dirs[(r >> 8) % dirs.len],
            words[(r >> 16) % words.len],
            words[(r >> 24) % words.len],
            i % 97,
            exts[(r >> 32) % exts.len],
        });
    }
    return out;
}

fn makeSvg(gpa: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 1000">
        \\<defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#3584e4"/><stop offset="1" stop-color="#e01b24"/></linearGradient>
        \\<radialGradient id="r"><stop offset="0" stop-color="#fff"/><stop offset="1" stop-color="#26a269" stop-opacity="0.5"/></radialGradient></defs>
        \\
    );
    const per_row: usize = 20;
    for (0..n) |k| {
        const x = (k % per_row) * 50 + 5;
        const y = (k / per_row) % 20 * 50 + 5;
        switch (k % 4) {
            0 => try w.print("<path d=\"M{d} {d} c 10 -20 30 -20 40 0 s 0 30 -20 40 a 10 10 0 0 1 -20 -20 z\" fill=\"url(#g)\" stroke=\"#000\" stroke-width=\"1.5\"/>\n", .{ x, y + 20 }),
            1 => try w.print("<rect x=\"{d}\" y=\"{d}\" width=\"40\" height=\"40\" rx=\"8\" fill=\"url(#r)\" stroke=\"#333\" stroke-dasharray=\"4 2\"/>\n", .{ x, y }),
            2 => try w.print("<g opacity=\"0.6\"><circle cx=\"{d}\" cy=\"{d}\" r=\"18\" fill=\"#f6d32d\"/><path d=\"M{d} {d} q 20 -30 40 0\" fill=\"none\" stroke=\"#613583\" stroke-width=\"3\" stroke-linecap=\"round\"/></g>\n", .{ x + 20, y + 20, x, y + 30 }),
            else => try w.print("<polygon points=\"{d},{d} {d},{d} {d},{d} {d},{d}\" fill=\"#1c71d8\" fill-rule=\"evenodd\" transform=\"rotate(15 {d} {d})\"/>\n", .{ x, y, x + 40, y + 10, x + 10, y + 40, x + 30, y + 30, x + 20, y + 20 }),
        }
    }
    try w.writeAll("</svg>\n");
    return out.toOwnedSlice();
}

/// A one-page PDF (US Letter): `lines` lines of text in Helvetica (the
/// bundled sans stands in), each with a filled box and a curve.
fn makePdf(gpa: std.mem.Allocator, lines: usize) ![]u8 {
    var content: std.Io.Writer.Allocating = .init(gpa);
    defer content.deinit();
    const c = &content.writer;
    for (0..lines) |k| {
        const y = 760 - @as(f32, @floatFromInt(k)) * 12;
        try c.print("0.2 0.4 0.8 rg 30 {d:.1} 6 6 re f 0 g BT /F1 9 Tf 42 {d:.1} Td (Line {d}: the quick brown fox jumps over the lazy dog, again and again.) Tj ET\n", .{ y, y, k });
        try c.print("0.8 0.2 0.2 RG 1 w 480 {d:.1} m 500 {d:.1} 520 {d:.1} 560 {d:.1} c S\n", .{ y, y + 8, y - 4, y });
    }
    const objects = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
        "", // the content stream, below
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    var offsets: [objects.len]usize = undefined;
    try w.writeAll("%PDF-1.7\n");
    for (objects, 0..) |body, k| {
        offsets[k] = w.end;
        try w.print("{d} 0 obj\n", .{k + 1});
        if (k == 3) {
            try w.print("<< /Length {d} >>\nstream\n{s}\nendstream", .{ content.written().len + 1, content.written() });
        } else try w.writeAll(body);
        try w.writeAll("\nendobj\n");
    }
    const xref = w.end;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{objects.len + 1});
    for (offsets) |o| try w.print("{d:0>10} 00000 n \n", .{o});
    try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ objects.len + 1, xref });
    return out.toOwnedSlice();
}

const testing = std.testing;

fn tinyBench() Bench {
    return .{ .gpa = testing.allocator, .io = testing.io, .samples = 1, .warmup = 0, .tiny = true };
}

test "every benchmark runs, small, each in its area, with what it used" {
    var b = tinyBench();
    defer b.deinit();
    try b.all();
    try testing.expect(b.results.items.len >= 20);
    var seen: std.EnumSet(Area) = .empty;
    for (b.results.items, 0..) |r, i| {
        seen.insert(r.area);
        try testing.expect(r.min_ms > 0);
        try testing.expect(r.min_ms <= r.ms and r.ms <= r.max_ms);
        try testing.expectEqual(1, r.runs);
        try testing.expect(r.peak_kb > 0);
        for (b.results.items[0..i]) |o| try testing.expect(!std.mem.eql(u8, o.name, r.name));
    }
    try testing.expect(seen.eql(.full));
}

test "one area at a time; a filter by name within it" {
    var b = tinyBench();
    defer b.deinit();
    b.area = .text;
    try b.all();
    try testing.expect(b.results.items.len >= 2);
    for (b.results.items) |r| try testing.expectEqual(Area.text, r.area);

    var f = tinyBench();
    defer f.deinit();
    f.area = .render;
    f.filter = "widgets";
    try f.all();
    try testing.expect(f.results.items.len >= 2);
    for (f.results.items) |r| try testing.expect(std.mem.indexOf(u8, r.name, "widgets") != null and r.area == .render);
}

test "budgets.zon budgets every benchmark, and only those" {
    var b = tinyBench();
    defer b.deinit();
    try b.all();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const budgets = try budget.readBudgets(arena.allocator(), @embedFile("budgets.zon"));
    const failures = try budget.check(testing.allocator, b.results.items, budgets, true);
    defer testing.allocator.free(failures);
    for (failures) |f| switch (f.kind) {
        .unbudgeted, .unmeasured => {
            std.debug.print("{s}: {t}\n", .{ f.name, f.kind });
            return error.BudgetsOutOfStep;
        },
        // Debug builds of tiny inputs: times and memory aren't the
        // release build's.
        .slow, .memory => {},
    };
}

test "the PDF and SVG made for the benchmarks read back" {
    const pdf_bytes = try makePdf(testing.allocator, 3);
    defer testing.allocator.free(pdf_bytes);
    var doc = try zui.media.pdf.Document.open(testing.allocator, pdf_bytes, .{});
    defer doc.deinit();
    var page = try doc.page(testing.allocator, 0);
    defer page.deinit();
    const text_out = try page.text(testing.allocator);
    defer testing.allocator.free(text_out);
    try testing.expect(std.mem.indexOf(u8, text_out, "Line 2: the quick brown fox") != null);

    const svg_text = try makeSvg(testing.allocator, 8);
    defer testing.allocator.free(svg_text);
    var svg_doc = try zui.media.svg.parse(testing.allocator, svg_text, .{});
    defer svg_doc.deinit();
    try testing.expect(svg_doc.items.len >= 8);
}

test "a HiDPI screen renders twice the pixels each way" {
    var s: Screen(struct {}) = undefined;
    try s.init(testing.allocator, testing.io, 32, 20, 2, .{});
    defer s.deinit();
    try testing.expectEqual(64, s.bitmap.width);
    try testing.expectEqual(40, s.bitmap.height);
}

test "an SVG rendered again draws the same pixels" {
    const svg_text = try makeSvg(testing.allocator, 8);
    defer testing.allocator.free(svg_text);
    var doc = try zui.media.svg.parse(testing.allocator, svg_text, .{});
    defer doc.deinit();
    var s: Screen(Drawing(zui.media.svg.Document)) = undefined;
    try s.init(testing.allocator, testing.io, 64, 64, 1, .{ .what = &doc });
    defer s.deinit();
    try s.build();
    try s.ui.render(&s.frame, &s.bitmap);
    const first = try testing.allocator.dupe(u32, s.bitmap.pixels);
    defer testing.allocator.free(first);
    try s.ui.render(&s.frame, &s.bitmap);
    try testing.expectEqualSlices(u32, first, s.bitmap.pixels);
}
