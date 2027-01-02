// SPDX-License-Identifier: MIT

//! CPU renderer: draws a DrawList into a Bitmap.
//!
//! Shapes become closed outlines rasterized by the same coverage
//! rasterizer as glyphs, so rounded corners and text share edge quality.
//! Clipping draws into a sub-view of the bitmap, so every drawing call
//! clips for free. A clip whose edges cross pixels (fractional scales,
//! content scrolled by part of a pixel) draws into every pixel it
//! touches, its edge pixels saved first; at its pop they're mixed back
//! in by how much of each the clip covers, in linear light: a coverage
//! mask, applied once at the edges. Whole-pixel clips, and clips whose
//! fractional edges are outside the area drawn, are plain sub-views.
//!
//! A render can be split across threads (`renderThreaded`): the area
//! into bands of rows, each drawn by one thread as the whole would draw
//! it there. Commands keep the whole clip for their geometry: a shape
//! is rasterized on the canvas it would have whole (its coverage sum
//! runs down from the top of it, in the same order), a clip's soft
//! edges are where they'd be; only pixel writes stay in the band. So
//! the pixels are the same, bit for bit, whatever the bands; no two
//! threads touch the same pixel. Glyph masks are looked up before the
//! threads start, which then only read them, and so are images shrunk
//! past 2× (`ImageCache`: averaged once, the same pixels after). Blending
//! goes several pixels at a time (`Bitmap.blendRow`, `@Vector`).

const std = @import("std");
const builtin = @import("builtin");
const Bitmap = @import("Bitmap.zig");
const Rasterizer = @import("Rasterizer.zig");
const damage = @import("damage.zig");
const DrawList = @import("DrawList.zig");
const filters = @import("filter.zig");
const blend_mod = @import("blend.zig");
const Color = @import("color.zig").Color;
const srgb = @import("color.zig");
const GlyphCache = @import("../font/GlyphCache.zig");
const TextContrast = @import("TextContrast.zig");
const ImageCache = @import("ImageCache.zig");

const raster = @import("../font/rasterize.zig");

/// What rendering fails with.
pub const Error = raster.Error || error{UnbalancedClip};

const path = @import("path.zig");
const transform = @import("transform.zig");
const log = std.log.scoped(.render);

/// Deepest clip nesting; a UI nests far less.
const max_clips = 64;

/// Draws `cmds` onto `target`. `r` is scratch for shapes; glyph commands
/// look their font ids up in `glyphs`. Every push_clip needs a pop_clip.
pub fn render(gpa: std.mem.Allocator, cmds: []const DrawList.Command, target: *Bitmap, r: *Rasterizer, glyphs: *GlyphCache) Error!void {
    try renderArea(gpa, cmds, target, .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height }, r, glyphs);
}

/// Like `render`, but changes only the pixels in `area` (the damage
/// from `damage.diff`): everything draws clipped to it.
pub fn renderArea(gpa: std.mem.Allocator, cmds_in: []const DrawList.Command, target: *Bitmap, area: damage.Area, r: *Rasterizer, glyphs: *GlyphCache) Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cmds = try transform.flattenIn(arena.allocator(), cmds_in, glyphs, area);
    try drawRows(gpa, cmds, target, area, .{ .y0 = area.y0, .y1 = area.y1 }, r, .{ .cache = glyphs }, &.{}, null);
}

/// Most threads one render is split across.
pub const max_threads = 8;

/// How renders are split across threads: the area into bands of rows,
/// one per thread, each drawn as the whole would draw it there
/// (`renderThreaded`). Keeps each extra thread's scratch from frame to
/// frame; free with `deinit`.
pub const Threads = struct {
    /// Threads to draw with, the caller's included: null, one per core
    /// (at most `max_threads`); 1, the caller's alone.
    count: ?usize = null,
    /// Where the other threads come from (`std.Io.Group.concurrent`);
    /// null draws on the caller's alone.
    io: ?std.Io = null,
    /// The bands the last render was split into (1: not split).
    bands: usize = 0,
    /// Each band's rasterizer past the first (the caller's draws it):
    /// a band's, not a thread's, so a render allocates the same
    /// whichever thread draws which band (#567).
    rasterizers: std.ArrayList(Rasterizer) = .empty,
    /// The cores this process may run on, asked once.
    cores: ?usize = null,

    /// Frees the extra threads' scratch.
    pub fn deinit(t: *Threads, gpa: std.mem.Allocator) void {
        for (t.rasterizers.items) |*r| r.deinit(gpa);
        t.rasterizers.deinit(gpa);
    }

    /// Threads to draw with, the caller's included.
    fn wanted(t: *Threads) usize {
        if (builtin.single_threaded) return 1;
        const n = t.count orelse t.cores orelse cores: {
            t.cores = std.Thread.getCpuCount() catch 1;
            break :cores t.cores.?;
        };
        return std.math.clamp(n, 1, max_threads);
    }
};

/// Like `renderArea`, the area split into bands of rows drawn at once on
/// `threads`, the caller's drawing the first: the same pixels, sooner.
/// Small areas, and frames whose glyphs don't all fit the glyph cache,
/// are drawn on the caller's thread alone. Images shrunk past 2× are
/// drawn from `images` (averaged into it the second time one is drawn
/// unchanged), before the threads start: the same pixels again.
pub fn renderThreaded(gpa: std.mem.Allocator, cmds_in: []const DrawList.Command, target: *Bitmap, area: damage.Area, r: *Rasterizer, glyphs: *GlyphCache, images: *ImageCache, threads: *Threads) Error!void {
    threads.bands = 1;
    // Groups drawn through a transform (#954) as what they draw, in
    // pixels: the bands, glyph look-ups and image cache see those.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cmds = try transform.flattenIn(arena.allocator(), cmds_in, glyphs, area);
    const clip = clipOf(area, target);
    // Most frames shrink no image: nothing to look up, nothing allocated.
    const has_images = for (cmds) |cmd| {
        if (cmd == .image and shrinks(cmd.image)) break true;
    } else false;
    // A filter reads its whole layer (a blur reaches across bands): drawn
    // on one thread.
    // ponytail: the whole list on one thread; a filtered group drawn
    // first and the bands after it if filters get common in big frames.
    // So does a backdrop (#956): it reads what's around it.
    // ponytail: bands reading a margin of `filter.reach` rows past their
    // own would let backdrops draw on threads.
    const has_filter = for (cmds) |cmd| {
        if (cmd == .push_group and (cmd.push_group.filter.len > 0 or cmd.push_group.backdrop.len > 0)) break true;
    } else false;
    const shrunk = try gpa.alloc(?ImageCache.Shrunk, if (has_images) cmds.len else 0);
    defer gpa.free(shrunk);
    try prepareImages(cmds, clip, images, shrunk);
    const alone: Rows = .{ .y0 = area.y0, .y1 = area.y1 };
    const io = threads.io orelse return drawRows(gpa, cmds, target, area, alone, r, .{ .cache = glyphs }, shrunk, null);
    const height: usize = @intCast(clip.y1 - clip.y0);
    const wanted = threads.wanted();
    // Two bands a thread at least: one held up (another process has its
    // core) leaves its second band to the others. More on a big window, a
    // band no bigger than a core's cache (`band_pixels`): threads drawing
    // bands from memory at once wait on it (#748).
    const pixels = height * @as(usize, @intCast(clip.x1 - clip.x0));
    const bands = @min(@max(2 * wanted, pixels / band_pixels), max_bands, height / min_band_rows, pixels / min_band_pixels);
    if (wanted <= 1 or bands <= 1 or has_filter) return drawRows(gpa, cmds, target, area, alone, r, .{ .cache = glyphs }, shrunk, null);
    const workers = @min(wanted, bands);

    // Threads drawing at once only read the glyph cache: every glyph
    // they may draw is looked up first.
    const placed = try gpa.alloc(?Mask, cmds.len);
    defer gpa.free(placed);
    if (!try prefetch(cmds, clip, glyphs, placed)) return drawRows(gpa, cmds, target, area, alone, r, .{ .cache = glyphs }, shrunk, null);
    while (threads.rasterizers.items.len < bands - 1) {
        var extra = try Rasterizer.init(gpa, 1, 1);
        errdefer extra.deinit(gpa);
        try threads.rasterizers.append(gpa, extra);
    }

    // Each band's allocations (canvases, layers, outlines) one at a
    // time: `gpa` needn't be thread-safe.
    var locked: Locked = .{ .child = gpa };
    var split: Split = .{
        .gpa = locked.allocator(),
        .cmds = cmds,
        .target = target,
        .area = area,
        .top = clip.y0,
        .height = height,
        .bands = bands,
        .glyphs = .{ .found = .{ .cache = glyphs, .placed = placed } },
        .shrunk = shrunk,
    };
    const order = try binCommands(gpa, &split, placed);
    defer gpa.free(order);
    split.order = order;
    for (split.scratch[0..bands], 0..) |*to, i| to.* = if (i == 0) r else &threads.rasterizers.items[i - 1];
    var each: [max_threads]Worker = undefined;
    for (each[0..workers]) |*w| w.* = .{ .split = &split };
    var group: std.Io.Group = .init;
    // No thread to be had (a single-threaded Io): the caller's draws all.
    for (each[1..workers]) |*w| group.concurrent(io, Worker.draw, .{w}) catch break;
    each[0].draw();
    // Cancelled: the bands still finish, as a render on one thread would;
    // the cancel is left for the caller's next wait.
    group.await(io) catch |err| switch (err) {
        error.Canceled => io.recancel(),
    };
    threads.bands = bands;
    for (split.results[0..bands]) |result| try result;
}

/// Fewest rows, and pixels, in a band: on fewer, starting a thread
/// costs about what it saves.
const min_band_rows = 16;
const min_band_pixels = 8 * 1024;
/// Pixels in a band past which a render takes more bands: 512 KiB, a
/// core's L2 cache on most desktops.
const band_pixels = 128 * 1024;
/// Most bands a render is split into: a 4K window in `band_pixels`.
const max_bands = 64;

/// A render split into bands of rows, taken by threads one at a time.
const Split = struct {
    gpa: std.mem.Allocator,
    cmds: []const DrawList.Command,
    target: *Bitmap,
    area: damage.Area,
    top: i32,
    height: usize,
    bands: usize,
    glyphs: Glyphs,
    shrunk: []const ?ImageCache.Shrunk,
    /// Band i draws the commands at `order[starts[i]..starts[i + 1]]`.
    order: []const u32 = &.{},
    starts: [max_bands + 1]u32 = undefined,
    /// The next band no thread has taken.
    next: std.atomic.Value(usize) = .init(0),
    /// Each band's, written by the thread that drew it.
    results: [max_bands]Error!void = undefined,
    /// Each band's rasterizer, whichever thread draws it.
    scratch: [max_bands]*Rasterizer = undefined,

    fn rows(s: *const Split, i: usize) Rows {
        return .{ .y0 = s.top + @as(i32, @intCast(s.height * i / s.bands)), .y1 = s.top + @as(i32, @intCast(s.height * (i + 1) / s.bands)) };
    }

    /// The band holding row `y`, the first or last for rows beyond them.
    fn bandOf(s: *const Split, y: i32) usize {
        if (y < s.top) return 0;
        const r: usize = @intCast(y - s.top);
        if (r >= s.height) return s.bands - 1;
        var i = r * s.bands / s.height;
        while (i > 0 and s.rows(i).y0 > y) i -= 1;
        while (i + 1 < s.bands and s.rows(i).y1 <= y) i += 1;
        return i;
    }
};

/// Each band's commands: those whose pixels may fall in its rows, by
/// `damage.bounds` (a glyph by its mask, as drawn), and every clip and
/// group, which the bands after them depend on; a command reaching no
/// band left out. In draw order, as `order`, band i's from
/// `s.starts[i]`. A full window of text has each band read its own
/// cells, not every command (#748).
fn binCommands(gpa: std.mem.Allocator, s: *Split, placed: []const ?Mask) error{OutOfMemory}![]u32 {
    const bands = s.bands;
    // Each command's first and last band (last < first: none).
    const span = try gpa.alloc([2]u16, s.cmds.len);
    defer gpa.free(span);
    var counts: [max_bands]u32 = @splat(0);
    for (s.cmds, placed, span) |cmd, p, *sp| {
        const ys: ?[2]i32 = switch (cmd) {
            .glyph => |c| if (p) |m| .{ toPixel(c.y) - m.mask.top, toPixel(c.y) - m.mask.top + @as(i32, @intCast(m.mask.height)) } else null,
            .rect, .border, .line, .image => if (damage.bounds(cmd, &.{})) |a| .{ a.y0 - 1, a.y1 + 1 } else null,
            else => .{ std.math.minInt(i32), std.math.maxInt(i32) },
        };
        sp.* = .{ 1, 0 };
        const y = ys orelse continue;
        if (y[1] <= s.top or y[0] >= s.top + @as(i32, @intCast(s.height)) or y[1] <= y[0]) continue;
        sp.* = .{ @intCast(s.bandOf(y[0])), @intCast(s.bandOf(y[1] - 1)) };
        for (sp[0]..sp[1] + 1) |i| counts[i] += 1;
    }
    var total: u32 = 0;
    for (0..bands) |i| {
        s.starts[i] = total;
        total += counts[i];
    }
    s.starts[bands] = total;
    const order = try gpa.alloc(u32, total);
    var next: [max_bands]u32 = undefined;
    @memcpy(next[0..bands], s.starts[0..bands]);
    for (span, 0..) |sp, ci| for (sp[0]..sp[1] + 1) |i| {
        order[next[i]] = @intCast(ci);
        next[i] += 1;
    };
    return order;
}

/// The index of the `k`th command to draw: `only`'s, else `k`.
fn pick(only: ?[]const u32, k: usize) usize {
    return if (only) |o| o[k] else k;
}

/// One thread drawing bands of a `Split`, each with the band's
/// rasterizer, until none are left.
const Worker = struct {
    split: *Split,

    fn draw(w: *Worker) void {
        const s = w.split;
        while (true) {
            const i = s.next.fetchAdd(1, .monotonic);
            if (i >= s.bands) return;
            s.results[i] = drawRows(s.gpa, s.cmds, s.target, s.area, s.rows(i), s.scratch[i], s.glyphs, s.shrunk, s.order[s.starts[i]..s.starts[i + 1]]);
        }
    }
};

/// Looks up every glyph command that may draw in `clip` (its masks
/// rasterized on a miss) into `placed`, by command index. False when the
/// cache dropped masks meanwhile (cleared over its budget, or a mask
/// bigger than all of it, kept only until the next miss): those looked
/// up before are gone.
fn prefetch(cmds: []const DrawList.Command, clip: Clip, glyphs: *GlyphCache, placed: []?Mask) Error!bool {
    const misses = glyphs.misses;
    if (!try prefetchPass(cmds, clip, glyphs, placed)) return false;
    // A glyph added may have moved the others (masks are found by
    // pointer): again, now that every one is in, so nothing moves.
    return glyphs.misses == misses or try prefetchPass(cmds, clip, glyphs, placed);
}

fn prefetchPass(cmds: []const DrawList.Command, clip: Clip, glyphs: *GlyphCache, placed: []?Mask) Error!bool {
    const clears = glyphs.clears;
    for (cmds, placed) |cmd, *p| {
        p.* = null;
        if (cmd != .glyph) continue;
        const c = cmd.glyph;
        if (!glyphNear(c, clip)) continue;
        const q = try glyphs.getPainted(c.font, c.id, c.size, c.x, c.synthetic, c.color) orelse continue;
        if (glyphs.oversize) |*o| if (q.mask == o) return false;
        p.* = .of(q);
    }
    return glyphs.clears == clears;
}

/// Looks up in `images` every image command shrunk past 2× that may draw
/// in `clip`, averaging it into the cache the second time it's seen
/// unchanged: `shrunk` holds what was found, by command index, for the
/// render to draw from (on several threads at once: they only read).
// ponytail: the pixels are hashed on every draw (Wyhash, ~0.1 ms per
// megapixel), as damage does; an image id or generation on the command
// if that shows. And the first average of each is on the caller's
// thread alone; split across the threads if images change size often.
/// Whether an image is averaged, shrunk past 2× (`prepareImages`).
fn shrinks(c: @FieldType(DrawList.Command, "image")) bool {
    if (c.transform) |t| if (!axisAligned(t)) return false;
    if (c.pixel_width == 0 or c.pixel_height == 0 or c.filter != .linear or !(c.bounds.w > 0 and c.bounds.h > 0)) return false;
    const sx = @as(f32, @floatFromInt(c.pixel_width)) / c.bounds.w;
    const sy = @as(f32, @floatFromInt(c.pixel_height)) / c.bounds.h;
    return std.math.isFinite(sx) and std.math.isFinite(sy) and (sx > 2 or sy > 2);
}

fn prepareImages(cmds: []const DrawList.Command, clip: Clip, images: *ImageCache, shrunk: []?ImageCache.Shrunk) error{OutOfMemory}!void {
    images.stamp += 1;
    if (shrunk.len == 0) return;
    for (cmds, shrunk) |cmd, *s| {
        s.* = null;
        if (cmd != .image) continue;
        const c = cmd.image;
        if (!shrinks(c)) continue;
        const sx = @as(f32, @floatFromInt(c.pixel_width)) / c.bounds.w;
        const sy = @as(f32, @floatFromInt(c.pixel_height)) / c.bounds.h;
        const key = ImageCache.keyOf(c) orelse continue;
        // The pixels it draws, as `drawScaled` finds them: none in the clip, nothing to do.
        if (toPixel(@ceil(c.bounds.x + c.bounds.w - 0.5)) <= clip.x0 or toPixel(@ceil(c.bounds.x - 0.5)) >= clip.x1 or
            toPixel(@ceil(c.bounds.y + c.bounds.h - 0.5)) <= clip.y0 or toPixel(@ceil(c.bounds.y - 0.5)) >= clip.y1) continue;
        // Kept from the whole pixel the rect starts in, as far as its
        // fraction and size reach, a pixel spare each side (the edges
        // found from x itself may round the other way).
        const ox = toPixel(@floor(c.bounds.x));
        const oy = toPixel(@floor(c.bounds.y));
        const fx = c.bounds.x - @floor(c.bounds.x);
        const fy = c.bounds.y - @floor(c.bounds.y);
        const x0 = toPixel(@ceil(fx - 0.5)) - 1;
        const y0 = toPixel(@ceil(fy - 0.5)) - 1;
        const x1 = toPixel(@ceil(fx + c.bounds.w - 0.5)) + 1;
        const y1 = toPixel(@ceil(fy + c.bounds.h - 0.5)) + 1;
        const cols: usize = @intCast(x1 - x0);
        const nrows: usize = @intCast(y1 - y0);
        // Bigger than the whole cache: not worth a hash.
        if (@as(f64, @floatFromInt(cols)) * @as(f64, @floatFromInt(nrows)) * @sizeOf(u32) > @as(f64, @floatFromInt(images.budget))) continue;
        const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(c.pixels[0 .. c.pixel_width * c.pixel_height]));
        switch (try images.lookup(key, hash, ox, oy, x0, y0, cols, nrows)) {
            .none => {},
            .hit => |h| s.* = h,
            .build => |px| {
                // As `drawScaled` averages target pixel (x, y): x - rect.x
                // is (x - ox) - fx, exactly (both are the one f32 nearest
                // the same number), so the pixels are the same, bit for bit.
                for (0..nrows) |j| {
                    const ry: f32 = @floatFromInt(y0 + @as(i32, @intCast(j)));
                    const down: Taps = .init((ry - fy) * sy, sy, c.pixel_height);
                    for (0..cols) |i| {
                        const rx: f32 = @floatFromInt(x0 + @as(i32, @intCast(i)));
                        const across: Taps = .init((rx - fx) * sx, sx, c.pixel_width);
                        px[j * cols + i] = averaged(c.pixels, c.pixel_width, across, down);
                    }
                }
                s.* = .{ .x0 = ox + x0, .y0 = oy + y0, .cols = cols, .rows = nrows, .pixels = px };
            },
        }
    }
}

/// Whether a glyph command may draw in `clip`. Far off it (a line
/// scrolled away) it isn't looked up. The reach is the font's em, not
/// its stored glyph boxes, which can be wrong; ink past 4 em of the
/// origin isn't drawn when its origin is off the clip. A clip inside
/// `clip` passes only glyphs `clip` passes.
fn glyphNear(c: @FieldType(DrawList.Command, "glyph"), clip: Clip) bool {
    const s4 = 4 * @max(0, c.size);
    const cx0: f32 = @floatFromInt(clip.x0);
    const cy0: f32 = @floatFromInt(clip.y0);
    const cx1: f32 = @floatFromInt(clip.x1);
    const cy1: f32 = @floatFromInt(clip.y1);
    return c.x + s4 + c.size > cx0 and c.x - s4 < cx1 and c.y + s4 > cy0 and c.y - s4 < cy1;
}

/// `area` within the target, as the clip a render starts with.
fn clipOf(area: damage.Area, target: *const Bitmap) Clip {
    var clip: Clip = .{
        .x0 = std.math.clamp(area.x0, 0, target.width),
        .y0 = std.math.clamp(area.y0, 0, target.height),
        .x1 = std.math.clamp(area.x1, 0, target.width),
        .y1 = std.math.clamp(area.y1, 0, target.height),
    };
    clip.x1 = @max(clip.x0, clip.x1);
    clip.y1 = @max(clip.y0, clip.y1);
    return clip;
}

/// An allocator several threads share: one call at a time, by a spin
/// lock (allocations are few and short next to drawing).
// ponytail: a path's flattening still allocates (`path.outline`'s
// scratch), so pages of thousands of small paths wait on this lock a
// little; a per-thread allocator if documents show it.
/// An allocator safe from several threads: `child` behind a spin lock.
pub const Locked = struct {
    child: std.mem.Allocator,
    lock: std.atomic.Mutex = .unlocked,

    pub fn allocator(l: *Locked) std.mem.Allocator {
        return .{ .ptr = l, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn acquire(ctx: *anyopaque) *Locked {
        const l: *Locked = @ptrCast(@alignCast(ctx));
        while (!l.lock.tryLock()) std.atomic.spinLoopHint();
        return l;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const l = acquire(ctx);
        defer l.lock.unlock();
        return l.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const l = acquire(ctx);
        defer l.lock.unlock();
        return l.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const l = acquire(ctx);
        defer l.lock.unlock();
        return l.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const l = acquire(ctx);
        defer l.lock.unlock();
        l.child.rawFree(memory, alignment, ret_addr);
    }
};

/// Rows [y0, y1) of the target: the band one thread draws.
const Rows = struct {
    y0: i32,
    y1: i32,

    /// The part of `c` in these rows.
    fn of(band: Rows, c: Clip) Clip {
        const y0 = @max(c.y0, band.y0);
        return .{ .x0 = c.x0, .y0 = y0, .x1 = c.x1, .y1 = @max(y0, @min(c.y1, band.y1)) };
    }

    fn has(band: Rows, y: i32) bool {
        return y >= band.y0 and y < band.y1;
    }
};

/// A glyph's mask and the pixel column its left edge goes at.
const Mask = struct {
    /// In the cache: no glyph is added or dropped while it's drawn, and
    /// threads drawing at once only read it. A pointer, not a copy, so a
    /// band reading every glyph command's mask reads 16 bytes of each.
    mask: *const raster.GlyphBitmap,
    x: i32,

    fn of(p: GlyphCache.Placed) Mask {
        return .{ .mask = p.mask, .x = p.x };
    }
};

/// Where glyph commands find their masks: the cache (looked up, and
/// rasterized on a miss), or, drawing beside other threads, each glyph
/// command's mask looked up before (`prefetch`), by its index.
const Glyphs = union(enum) {
    cache: *GlyphCache,
    found: Found,

    const Found = struct { cache: *const GlyphCache, placed: []const ?Mask };

    fn contrast(g: Glyphs) *const TextContrast {
        return switch (g) {
            .cache => |c| &c.contrast,
            .found => |f| &f.cache.contrast,
        };
    }
};

/// Draws the part of `area` in the rows `band`: every pixel there as
/// drawing all of `area` would. Commands work in the whole clip, as if
/// drawn whole (a shape is rasterized on the same canvas, a clip's
/// edges are where they'd be), and only change pixels in `band`, so
/// bands drawn at once on several threads never touch the same pixel.
/// Images shrunk past 2× are drawn from `shrunk` (by command index;
/// empty or null: averaged here).
/// `only`: the indices of the commands to draw, in order (`binCommands`:
/// those that may draw in the band, and every clip and group); null, all.
fn drawRows(gpa: std.mem.Allocator, cmds: []const DrawList.Command, target: *Bitmap, area: damage.Area, rows_drawn: Rows, r: *Rasterizer, glyphs: Glyphs, shrunk: []const ?ImageCache.Shrunk, only: ?[]const u32) Error!void {
    // The rows drawn: the band's, or every row inside a filtered group
    // (it is filtered whole).
    var band = rows_drawn;
    // Each entry: the clip and exact edges to go back to, whether a
    // group pushed it (pop_group's), and a soft clip's saved edge pixels.
    var stack: [max_clips]Pushed = undefined;
    var depth: usize = 0;
    // The open soft clips' saved edge pixels, innermost last.
    var saved: std.ArrayList(u32) = .empty;
    defer saved.deinit(gpa);
    var groups: [max_groups]Group = undefined;
    var ng: usize = 0;
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    defer for (groups[0..ng]) |g| {
        gpa.free(g.pixels);
        if (g.mask) |m| gpa.free(m);
    };
    var clip = clipOf(area, target);
    // The clip's exact edges; those crossing pixels are covered in part
    // by the soft clips open.
    var edges: damage.Edges = .of(clip);
    // Where commands draw: the target, or a group's layer.
    var surface: Surface = .{ .bmp = target.*, .ox = 0, .oy = 0 };
    // The clip's part in the band: what commands draw into (`view`).
    var drawn = band.of(clip);
    var view = surface.view(drawn);
    const n = if (only) |o| o.len else cmds.len;
    for (0..n) |k| switch (cmds[pick(only, k)]) {
        .push_clip => |rc| {
            if (depth == max_clips) return error.UnbalancedClip;
            const cut = edges.cut(rc);
            const span = cut.span(clip);
            stack[depth] = .{ .clip = clip, .edges = edges, .group = false, .soft = null };
            // A clip whose edges cross pixels draws into all the pixels
            // it touches; its edge pixels are saved first, and mixed back
            // in by how much of them it covers at pop_clip.
            if (edgeCoverage(cut, edges, span)) |cov| {
                const start = saved.items.len;
                const before = try saved.addManyAsSlice(gpa, ringLen(span));
                var it: Ring = .{ .span = span };
                var i: usize = 0;
                // Only the band's pixels: the others are other threads'
                // (and a group's layer holds only the band's).
                const bs = band.of(span);
                var sv = surface.view(bs);
                while (it.next()) |p| : (i += 1) before[i] = if (band.has(p.y)) sv.get(p.x - bs.x0, p.y - bs.y0) else 0;
                stack[depth].soft = .{ .span = span, .cov = cov, .start = start };
            }
            depth += 1;
            clip = span;
            edges = cut;
            drawn = band.of(clip);
            view = surface.view(drawn);
        },
        .pop_clip => {
            if (depth == 0 or stack[depth - 1].group) return error.UnbalancedClip;
            depth -= 1;
            const e = stack[depth];
            if (e.soft) |sf| {
                const before = saved.items[sf.start..];
                const bs = band.of(sf.span);
                var sv = surface.view(bs);
                var it: Ring = .{ .span = sf.span };
                var i: usize = 0;
                while (it.next()) |p| : (i += 1) if (band.has(p.y)) sv.mixBack(p.x - bs.x0, p.y - bs.y0, before[i], sf.cov.at(sf.span, p));
                saved.shrinkRetainingCapacity(sf.start);
            }
            clip = e.clip;
            edges = e.edges;
            drawn = band.of(clip);
            view = surface.view(drawn);
        },
        .push_group => |g| {
            if (depth == max_clips or ng == max_groups) return error.UnbalancedClip;
            stack[depth] = .{ .clip = clip, .edges = edges, .group = true, .soft = null };
            depth += 1;
            const outer = clip;
            const outer_band = band;
            const filtered = g.filter.len > 0;
            // A filter reaches across its whole region: the layer is all
            // of `bounds` on the target, whatever the clip, in every row.
            if (filtered) {
                clip = .{ .x0 = 0, .y0 = 0, .x1 = target.width, .y1 = target.height };
                band = .{ .y0 = std.math.minInt(i32), .y1 = std.math.maxInt(i32) };
            }
            // ponytail: a group's rect rounds to whole pixels (its clip
            // path, when set, is what's anti-aliased; SVG and PDF set
            // one); its edges soft as push_clip's if a group without a
            // path ever lands between pixels.
            clip = .{
                .x0 = @max(clip.x0, toPixel(g.bounds.x)),
                .y0 = @max(clip.y0, toPixel(g.bounds.y)),
                .x1 = @min(clip.x1, toPixel(g.bounds.x + g.bounds.w)),
                .y1 = @min(clip.y1, toPixel(g.bounds.y + g.bounds.h)),
            };
            clip.x1 = @max(clip.x0, clip.x1);
            clip.y1 = @max(clip.y0, clip.y1);
            const whole_px: DrawList.Rect = .{ .x = @floatFromInt(clip.x0), .y = @floatFromInt(clip.y0), .w = @floatFromInt(clip.x1 - clip.x0), .h = @floatFromInt(clip.y1 - clip.y0) };
            edges = if (filtered) .of(clip) else edges.cut(whole_px);
            // The layer holds only the band's rows of it.
            drawn = band.of(clip);
            const w: usize = @intCast(drawn.x1 - drawn.x0);
            const h: usize = @intCast(drawn.y1 - drawn.y0);
            const px = try gpa.alloc(u32, w * h);
            errdefer gpa.free(px);
            @memset(px, 0);
            // #956: the layer starts as what's beneath, filtered; the
            // group draws over it and goes back as one.
            if (g.backdrop.len > 0) {
                const extent: Clip = .{ .x0 = surface.ox, .y0 = surface.oy, .x1 = surface.ox + surface.bmp.width, .y1 = surface.oy + surface.bmp.height };
                // Damage grows the area drawn to hold all it reads
                // (`damage.frosted`), so what's past it is this frame's too.
                try frost(gpa, surface, extent, drawn, px, g.backdrop);
            }
            const mask: ?[]u32 = if (g.mask != .none) try gpa.alloc(u32, w * h) else null;
            if (mask) |m| @memset(m, 0);
            groups[ng] = .{ .prev = surface, .pixels = px, .area = clip, .layer = drawn, .opacity = g.opacity, .clip = g.clip, .mask = mask, .mask_kind = g.mask, .masking = g.mask != .none, .blend = g.blend, .filter = g.filter, .filter_scale = g.filter_scale, .outer = outer, .band = outer_band, .replaces = g.backdrop.len > 0 };
            ng += 1;
            // A mask draws first, into a layer of its own.
            surface = .{ .bmp = .{ .pixels = mask orelse px, .width = @intCast(w), .height = @intCast(h), .stride = w }, .ox = drawn.x0, .oy = drawn.y0 };
            view = surface.view(drawn);
        },
        .end_mask => {
            if (ng == 0 or !groups[ng - 1].masking or !stack[depth - 1].group) return error.UnbalancedClip;
            const g = &groups[ng - 1];
            g.masking = false;
            surface.bmp.pixels = g.pixels;
            view = surface.view(drawn);
        },
        .pop_group => {
            if (depth == 0 or !stack[depth - 1].group or groups[ng - 1].masking) return error.UnbalancedClip;
            ng -= 1;
            const g = groups[ng];
            defer {
                gpa.free(g.pixels);
                if (g.mask) |m| gpa.free(m);
            }
            if (g.filter.len > 0) try filters.apply(gpa, g.pixels, @intCast(g.layer.x1 - g.layer.x0), @intCast(g.layer.y1 - g.layer.y0), g.filter, g.filter_scale);
            band = g.band;
            surface = g.prev;
            depth -= 1;
            clip = stack[depth].clip;
            edges = stack[depth].edges;
            drawn = band.of(clip);
            view = surface.view(drawn);
            try composite(gpa, r, &scratch, surface, g);
        },
        .rect => |c| {
            if (c.radius.isZero() and isWhole(c.bounds)) {
                fillAligned(&view, drawn, c.bounds, c.color);
            } else if (try cornersOnly(gpa, r, &view, clip, drawn, c.bounds, c.radius, null, c.color)) {
                // Filled inside, rasterized at the corners.
            } else if (fitRadii(c.bounds, c.radius).isZero()) {
                var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .drawn = drawn, .bounds = c.bounds };
                shape.fillSquare(c.bounds, null, c.color);
            } else {
                var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .drawn = drawn, .bounds = c.bounds };
                try shape.begin();
                roundedRect(&shape, c.bounds, c.radius, false);
                shape.fill(c.color);
            }
        },
        .border => |c| {
            if (try cornersOnly(gpa, r, &view, clip, drawn, c.bounds, c.radius, c.width, c.color)) continue;
            var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .drawn = drawn, .bounds = c.bounds };
            const in: DrawList.Rect = .{ .x = c.bounds.x + c.width, .y = c.bounds.y + c.width, .w = c.bounds.w - 2 * c.width, .h = c.bounds.h - 2 * c.width };
            if (fitRadii(c.bounds, c.radius).isZero()) {
                shape.fillSquare(c.bounds, if (in.w > 0 and in.h > 0) in else null, c.color);
                continue;
            }
            try shape.begin();
            roundedRect(&shape, c.bounds, c.radius, false);
            // The inner outline runs the other way, cutting a hole.
            if (in.w > 0 and in.h > 0) roundedRect(&shape, in, innerRadii(c.bounds, c.radius, c.width), true);
            shape.fill(c.color);
        },
        .shadow => |c| {
            if (c.inset) |o| {
                drawInsetShadow(&view, drawn, c.bounds, c.radius, o, c.spread, c.blur / 2, c.color);
                continue;
            }
            const s = c.spread;
            const box: DrawList.Rect = .{ .x = c.bounds.x - s, .y = c.bounds.y - s, .w = c.bounds.w + 2 * s, .h = c.bounds.h + 2 * s };
            if (!(box.w > 0 and box.h > 0)) continue;
            // CSS grows rounded corners with the spread, square ones stay.
            const grown: DrawList.Radii = .{
                .top_left = if (c.radius.top_left > 0) @max(0, c.radius.top_left + s) else 0,
                .top_right = if (c.radius.top_right > 0) @max(0, c.radius.top_right + s) else 0,
                .bottom_right = if (c.radius.bottom_right > 0) @max(0, c.radius.bottom_right + s) else 0,
                .bottom_left = if (c.radius.bottom_left > 0) @max(0, c.radius.bottom_left + s) else 0,
            };
            if (!(c.blur > 0)) {
                var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .drawn = drawn, .bounds = box };
                if (fitRadii(box, grown).isZero()) {
                    shape.fillSquare(box, null, c.color);
                    continue;
                }
                try shape.begin();
                roundedRect(&shape, box, grown, false);
                shape.fill(c.color);
                continue;
            }
            drawShadow(&view, drawn, box, fitRadii(box, grown), c.blur / 2, c.color);
        },
        .line => |c| {
            const dx = c.to.x - c.from.x;
            const dy = c.to.y - c.from.y;
            const len = @sqrt(dx * dx + dy * dy);
            if (len == 0) continue;
            // Half-width perpendicular: the line is a thin rectangle.
            const nx = -dy / len * c.width / 2;
            const ny = dx / len * c.width / 2;
            const half = c.width / 2;
            var shape: Shape = .{ .gpa = gpa, .r = r, .view = &view, .clip = clip, .drawn = drawn, .bounds = .{
                .x = @min(c.from.x, c.to.x) - half,
                .y = @min(c.from.y, c.to.y) - half,
                .w = @abs(dx) + c.width,
                .h = @abs(dy) + c.width,
            } };
            try shape.begin();
            shape.moveTo(.{ .x = c.from.x + nx, .y = c.from.y + ny });
            shape.lineTo(.{ .x = c.to.x + nx, .y = c.to.y + ny });
            shape.lineTo(.{ .x = c.to.x - nx, .y = c.to.y - ny });
            shape.lineTo(.{ .x = c.from.x - nx, .y = c.from.y - ny });
            shape.close();
            shape.fill(c.color);
        },
        .image => |c| {
            if (c.pixel_width == 0 or c.pixel_height == 0) continue;
            std.debug.assert(c.pixels.len >= c.pixel_width * c.pixel_height);
            if (c.transform) |t| if (!axisAligned(t)) {
                drawTransformed(&view, drawn, t, c.pixel_width, c.pixel_height, c.pixels, c.filter);
                continue;
            };
            const w: f32 = @floatFromInt(c.pixel_width);
            const h: f32 = @floatFromInt(c.pixel_height);
            if (isWhole(c.bounds) and c.bounds.w == w and c.bounds.h == h) {
                // Unscaled at whole pixels: a copy.
                const left = toPixel(c.bounds.x);
                const top = toPixel(c.bounds.y);
                // Only its pixels in the rows and columns drawn (a band's).
                const cols = indexesIn(drawn.x0 - left, drawn.x1 - left, c.pixel_width);
                const rows_in = indexesIn(drawn.y0 - top, drawn.y1 - top, c.pixel_height);
                for (rows_in[0]..rows_in[1]) |iy| for (cols[0]..cols[1]) |ix| {
                    if (builtin.is_test) _ = test_native_pixels.fetchAdd(1, .monotonic);
                    const x = left + @as(i32, @intCast(ix)) - drawn.x0;
                    const y = top + @as(i32, @intCast(iy)) - drawn.y0;
                    view.blendPremultiplied(x, y, c.pixels[iy * c.pixel_width + ix]);
                };
            } else drawScaled(&view, drawn, c.bounds, c.pixel_width, c.pixel_height, c.pixels, c.filter, if (pick(only, k) < shrunk.len) shrunk[pick(only, k)] else null);
        },
        .path => |c| try drawPath(gpa, r, &scratch, &view, clip, drawn, c),
        .glyph => |c| {
            if (!glyphNear(c, clip)) continue;
            const p: Mask = switch (glyphs) {
                .cache => |cache| Mask.of(try cache.getPainted(c.font, c.id, c.size, c.x, c.synthetic, c.color) orelse continue),
                // Looked up before for every glyph near `area`, which
                // holds every clip.
                .found => |f| f.placed[pick(only, k)] orelse continue,
            };
            const top = toPixel(c.y) - p.mask.top;
            // Outside the rows drawn (another thread's band): nothing to do.
            if (top >= drawn.y1 or top + @as(i32, @intCast(p.mask.height)) <= drawn.y0) continue;
            // A color glyph (emoji) is an image: its own colors, never
            // through the text contrast tables.
            if (p.mask.color) |px| {
                const x0 = p.x - drawn.x0;
                const y0 = top - drawn.y0;
                for (0..p.mask.height) |iy| for (0..p.mask.width) |ix| {
                    view.blendPremultiplied(x0 + @as(i32, @intCast(ix)), y0 + @as(i32, @intCast(iy)), px[iy * p.mask.width + ix]);
                };
                continue;
            }
            view.blendMaskRamp(p.x - drawn.x0, top - drawn.y0, p.mask.width, p.mask.height, p.mask.coverage, c.color, glyphs.contrast().table(c.color));
        },
    };
    if (depth != 0) return error.UnbalancedClip;
}

/// Draws a vector path: its outline rasterized within the clip, each
/// covered pixel painted with its color or gradient. A path too complex
/// to draw (`path.Error.TooComplex`) is left out, with a warning.
fn drawPath(gpa: std.mem.Allocator, r: *Rasterizer, scratch: *Scratch, view: *Bitmap, clip: Clip, drawn: Clip, c: path.Path) Error!void {
    // Gradients are read in the path's space: without an inverse there
    // is none to read them in (a flattened path draws nothing anyway).
    const inverse: path.Transform = if (c.paint == .solid) .identity else c.transform.inverse() orelse return;
    const cov = try pathCoverage(gpa, r, scratch, clip, drawn, c) orelse return;
    const dx = cov.ox - drawn.x0;
    const dy = cov.oy - drawn.y0;
    if (c.paint == .solid) return view.blendMaskRamp(dx, dy, cov.w, cov.h, cov.a, c.paint.solid, null);
    for (0..cov.h) |cy| for (0..cov.w) |cx| {
        const a = cov.a[cy * cov.w + cx];
        if (a == 0) continue;
        const px = cov.ox + @as(i32, @intCast(cx));
        const py = cov.oy + @as(i32, @intCast(cy));
        const color = switch (c.paint) {
            .solid => |s| s,
            else => path.paintAt(c.paint, inverse, @as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5),
        };
        view.blend(dx + @as(i32, @intCast(cx)), dy + @as(i32, @intCast(cy)), color, a);
    };
}

/// What paths are rasterized with, reused from one to the next in a
/// band: their outline and their coverage.
const Scratch = struct {
    outline: path.Outline = .{},
    coverage: std.ArrayList(u8) = .empty,

    fn deinit(s: *Scratch, gpa: std.mem.Allocator) void {
        s.outline.deinit(gpa);
        s.coverage.deinit(gpa);
    }
};

/// A path's coverage within `drawn`, rasterized within `clip` (around
/// it): `w` × `h` values from (`ox`, `oy`) in target pixels, in
/// `scratch` until the next path. Null when it covers nothing there.
const Coverage = struct { ox: i32, oy: i32, w: usize, h: usize, a: []u8 };

fn pathCoverage(gpa: std.mem.Allocator, r: *Rasterizer, scratch: *Scratch, clip: Clip, drawn: Clip, c: path.Path) Error!?Coverage {
    const box = path.bounds(c) orelse return null;
    // Off the clip (outside the damage): no outline built at all.
    const cx0: f32 = @floatFromInt(clip.x0);
    const cy0: f32 = @floatFromInt(clip.y0);
    const cx1: f32 = @floatFromInt(clip.x1);
    const cy1: f32 = @floatFromInt(clip.y1);
    if (!(box.x < cx1 and box.x + box.w > cx0 and box.y < cy1 and box.y + box.h > cy0)) return null;
    // Off the band's rows (drawn on another thread): nor here, as
    // `Shape.begin` would find, before the outline is built.
    if (!(@floor(box.y) < @as(f32, @floatFromInt(drawn.y1)) and @ceil(box.y + box.h) > @as(f32, @floatFromInt(drawn.y0)))) return null;
    const o = &scratch.outline;
    path.outline(gpa, c, o) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooComplex => {
            log.warn("a path too complex to draw ({d} points or more) was left out", .{path.max_points});
            return null;
        },
    };
    if (o.ends.items.len == 0) return null;
    var shape: Shape = .{ .gpa = gpa, .r = r, .view = undefined, .clip = clip, .drawn = drawn, .bounds = box };
    try shape.begin();
    if (shape.empty) return null;
    var from: usize = 0;
    for (o.ends.items) |e| {
        const poly = o.points.items[from..e];
        from = e;
        shape.moveTo(poly[0]);
        for (poly[1..]) |q| shape.lineTo(q);
        shape.close();
    }
    // Only the canvas rows in `at`: the sum still runs from the top.
    const first: usize = @intCast(@max(0, drawn.y0 - shape.oy));
    const last: usize = @intCast(std.math.clamp(drawn.y1 - shape.oy, @as(i32, @intCast(first)), @as(i32, @intCast(r.height))));
    const w = r.width;
    try scratch.coverage.resize(gpa, w * (last - first));
    const cov = scratch.coverage.items;
    r.coverageRule(cov, c.stroke == null and c.rule == .even_odd, first, last);
    return .{ .ox = shape.ox, .oy = shape.oy + @as(i32, @intCast(first)), .w = w, .h = last - first, .a = cov };
}

/// Draws an image scaled into `rect`: each target pixel whose center is
/// inside samples the image at the matching point (`linear`: between
/// the four nearest pixels), or, shrunk by more than 2×, averages every
/// image pixel it covers, so none is skipped. Pixels are mixed in linear
/// light, as the renderer blends. The averaged pixels come from `shrunk`
/// where it has them (`ImageCache`: the same, worked out before).
fn drawScaled(view: *Bitmap, clip: Clip, rect: DrawList.Rect, width: usize, height: usize, pixels: []const u32, filter: DrawList.Filter, shrunk: ?ImageCache.Shrunk) void {
    if (!(rect.w > 0 and rect.h > 0)) return;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    // Pixel x's center is x + 0.5: inside when rect.x <= x + 0.5 < right.
    const x0 = @max(clip.x0, toPixel(@ceil(rect.x - 0.5)));
    const y0 = @max(clip.y0, toPixel(@ceil(rect.y - 0.5)));
    const x1 = @min(clip.x1, toPixel(@ceil(rect.x + rect.w - 0.5)));
    const y1 = @min(clip.y1, toPixel(@ceil(rect.y + rect.h - 0.5)));
    const sx = w / rect.w;
    const sy = h / rect.h;
    // A rect so thin the scale overflows covers no pixel center anyway.
    if (!std.math.isFinite(sx) or !std.math.isFinite(sy)) return;
    const average = filter == .linear and (sx > 2 or sy > 2);
    var y = y0;
    while (y < y1) : (y += 1) {
        if (average) {
            const down: Taps = .init((@as(f32, @floatFromInt(y)) - rect.y) * sy, sy, height);
            var x = x0;
            while (x < x1) : (x += 1) {
                if (shrunk) |sh| if (sh.at(x, y)) |px| {
                    view.blendPremultiplied(x - clip.x0, y - clip.y0, px);
                    continue;
                };
                const across: Taps = .init((@as(f32, @floatFromInt(x)) - rect.x) * sx, sx, width);
                view.blendPremultiplied(x - clip.x0, y - clip.y0, averaged(pixels, width, across, down));
            }
            continue;
        }
        // Where the pixel center falls in the image, in image pixels.
        const v = (@as(f32, @floatFromInt(y)) + 0.5 - rect.y) * sy;
        var x = x0;
        while (x < x1) : (x += 1) {
            const u = (@as(f32, @floatFromInt(x)) + 0.5 - rect.x) * sx;
            const px = switch (filter) {
                .nearest => pixels[index(v, height) * width + index(u, width)],
                .linear => bilinear(pixels, width, height, u - 0.5, v - 0.5),
            };
            view.blendPremultiplied(x - clip.x0, y - clip.y0, px);
        }
    }
}

/// Whether an image's transform only scales and moves it, its corner
/// staying top left: then it draws into its `bounds`, as without.
fn axisAligned(t: path.Transform) bool {
    return t.b == 0 and t.c == 0 and t.a > 0 and t.d > 0;
}

/// An image through transform `t` (the unit square to pixels, #382):
/// each pixel of its quad sampled through the inverse as `drawScaled`
/// samples (bilinear, or past a 2× shrink the average of what the pixel
/// covers, its footprint's bounds in the image), its edges covered by
/// the share of 4 × 4 points inside.
// ponytail: a pixel none of whose corners or center fall in the quad
// (a quad thinner than a pixel) is skipped; the footprint past a 2×
// shrink is its bounds, not the turned square.
fn drawTransformed(view: *Bitmap, clip: Clip, t: path.Transform, width: usize, height: usize, pixels: []const u32, filter: DrawList.Filter) void {
    const inv = t.inverse() orelse return;
    const w: f32 = @floatFromInt(width);
    const h: f32 = @floatFromInt(height);
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for ([_]path.Point{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 1 } }) |p| {
        const q = t.apply(p);
        x0 = @min(x0, q.x);
        y0 = @min(y0, q.y);
        x1 = @max(x1, q.x);
        y1 = @max(y1, q.y);
    }
    if (!(std.math.isFinite(x0) and std.math.isFinite(y0) and std.math.isFinite(x1) and std.math.isFinite(y1))) return;
    const px0 = @max(clip.x0, toPixel(@floor(x0)));
    const py0 = @max(clip.y0, toPixel(@floor(y0)));
    const px1 = @min(clip.x1, toPixel(@ceil(x1)));
    const py1 = @min(clip.y1, toPixel(@ceil(y1)));
    // Image pixels a screen pixel spans, across and down: at most
    // `max_footprint`, so an untrusted transform (a PDF's, sheared till
    // each pixel's box spans the whole image) reads at most 17 × 17
    // pixels a pixel.
    // ponytail: past a 16× shrink the average is of the middle 16 × 16;
    // a shrunk copy (a mip level) to sample from would be exact.
    const sx = @min(max_footprint, (@abs(inv.a) + @abs(inv.c)) * w);
    const sy = @min(max_footprint, (@abs(inv.b) + @abs(inv.d)) * h);
    const average = filter == .linear and (sx > 2 or sy > 2);
    const inside = struct {
        fn f(m: path.Transform, x: f32, y: f32) bool {
            const p = m.apply(.{ .x = x, .y = y });
            return p.x >= 0 and p.x <= 1 and p.y >= 0 and p.y <= 1;
        }
    }.f;
    var y = py0;
    while (y < py1) : (y += 1) {
        const fy: f32 = @floatFromInt(y);
        var x = px0;
        while (x < px1) : (x += 1) {
            const fx: f32 = @floatFromInt(x);
            var corners: u8 = 0;
            for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |o| corners += @intFromBool(inside(inv, fx + o[0], fy + o[1]));
            var cov: u32 = 16;
            if (corners != 4) {
                cov = 0;
                for (0..4) |j| for (0..4) |i| {
                    cov += @intFromBool(inside(inv, fx + (@as(f32, @floatFromInt(i)) + 0.5) / 4, fy + (@as(f32, @floatFromInt(j)) + 0.5) / 4));
                };
                if (cov == 0) continue;
            }
            // The centre may map outside a pixel only partly covered:
            // sampled from the image's nearest point.
            const c = inv.apply(.{ .x = fx + 0.5, .y = fy + 0.5 });
            const u = std.math.clamp(c.x * w, 0, w);
            const v = std.math.clamp(c.y * h, 0, h);
            const px = if (average)
                averaged(pixels, width, Taps.init(u - sx / 2, sx, width), Taps.init(v - sy / 2, sy, height))
            else switch (filter) {
                .nearest => pixels[index(v, height) * width + index(u, width)],
                .linear => bilinear(pixels, width, height, u - 0.5, v - 0.5),
            };
            blendCovered(view, x - clip.x0, y - clip.y0, px, cov);
        }
    }
}

/// The most image pixels across or down one screen pixel of an image
/// through a transform averages (`drawTransformed`).
const max_footprint = 16;

/// Premultiplied pixel `px` blended at `x`, `y` over `cov` of 16 of it.
fn blendCovered(view: *Bitmap, x: i32, y: i32, px: u32, cov: u32) void {
    if (cov >= 16) return view.blendPremultiplied(x, y, px);
    const a: u8 = @intCast(px >> 24);
    if (a == 0) return;
    const un = struct {
        fn f(c: u32, alpha: u8) u8 {
            return @intCast(@min(255, ((c & 0xff) * 255 + alpha / 2) / alpha));
        }
    }.f;
    view.blend(x, y, .{ .r = un(px >> 16, a), .g = un(px >> 8, a), .b = un(px, a), .a = a }, @intCast(cov * 255 / 16));
}

/// The image pixel at position `p` (in pixels) of a row or column of `n`.
fn index(p: f32, n: usize) usize {
    // Clamped again as an integer: past 2^24, n - 1 as f32 can round up.
    const i: usize = @intFromFloat(std.math.clamp(@floor(p), 0, @as(f32, @floatFromInt(n - 1))));
    return @min(i, n - 1);
}

/// The four pixels around (`u`, `v`), pixel centers at whole numbers,
/// weighted by how close each is; edges repeat.
fn bilinear(pixels: []const u32, width: usize, height: usize, u: f32, v: f32) u32 {
    const fu = @floor(u);
    const fv = @floor(v);
    const tu = u - fu;
    const tv = v - fv;
    const last_x: f32 = @floatFromInt(width - 1);
    const last_y: f32 = @floatFromInt(height - 1);
    const xa: usize = @min(width - 1, @as(usize, @intFromFloat(std.math.clamp(fu, 0, last_x))));
    const xb: usize = @min(width - 1, @as(usize, @intFromFloat(std.math.clamp(fu + 1, 0, last_x))));
    const ya: usize = @min(height - 1, @as(usize, @intFromFloat(std.math.clamp(fv, 0, last_y))));
    const yb: usize = @min(height - 1, @as(usize, @intFromFloat(std.math.clamp(fv + 1, 0, last_y))));
    var m: Mix = .{};
    m.add(pixels[ya * width + xa], (1 - tu) * (1 - tv));
    m.add(pixels[ya * width + xb], tu * (1 - tv));
    m.add(pixels[yb * width + xa], (1 - tu) * tv);
    m.add(pixels[yb * width + xb], tu * tv);
    return m.pixel();
}

/// The image pixels one target pixel reads along one axis, with their
/// weights: shrunk by more than 2×, all those its footprint covers
/// (weighted by how much of each is inside); else the two nearest its
/// center (bilinear), edges repeating.
const Taps = struct {
    box: bool,
    from: f32 = 0,
    to: f32 = 0,
    at: usize,
    end: usize,
    pair: [2]usize = .{ 0, 0 },
    pair_w: [2]f32 = .{ 0, 0 },

    const Tap = struct { i: usize, w: f32 };

    /// For a target pixel starting at `start` (image pixels) and `scale`
    /// image pixels wide, in a row or column of `n`.
    fn init(start: f32, scale: f32, n: usize) Taps {
        const len: f32 = @floatFromInt(n);
        if (scale > 2) {
            const from = std.math.clamp(start, 0, len);
            const to = std.math.clamp(start + scale, from, len);
            const first = index(from, n);
            return .{ .box = true, .from = from, .to = to, .at = first, .end = @max(first + 1, @min(n, @as(usize, @intFromFloat(@ceil(to))))) };
        }
        const c = start + scale / 2 - 0.5; // the center, pixel centers at whole numbers
        const f = @floor(c);
        const t = std.math.clamp(c - f, 0, 1);
        return .{ .box = false, .at = 0, .end = 2, .pair = .{ index(f, n), index(f + 1, n) }, .pair_w = .{ 1 - t, t } };
    }

    fn next(t: *Taps) ?Tap {
        if (t.at >= t.end) return null;
        defer t.at += 1;
        if (!t.box) return .{ .i = t.pair[t.at], .w = t.pair_w[t.at] };
        const fi: f32 = @floatFromInt(t.at);
        return .{ .i = t.at, .w = @max(0, @min(t.to, fi + 1) - @max(t.from, fi)) };
    }
};

/// The image filtered at one target pixel: the taps across times the
/// taps down.
fn averaged(pixels: []const u32, width: usize, across: Taps, down: Taps) u32 {
    var m: Mix = .{};
    var ys = down;
    while (ys.next()) |y| {
        var xs = across;
        while (xs.next()) |x| m.add(pixels[y.i * width + x.i], x.w * y.w);
    }
    return m.pixel();
}

/// Premultiplied sRGB pixels mixed by weight in linear light (sums in
/// f64: a huge shrink adds millions of them): colors
/// decoded to light and weighted by their alpha, so transparent pixels
/// add no color and dark ones don't darken their neighbors' mix.
const Mix = struct {
    light: [3]f64 = .{ 0, 0, 0 },
    alpha: f64 = 0,
    weight: f64 = 0,

    fn add(m: *Mix, px: u32, weight: f32) void {
        const wt: f64 = weight;
        m.weight += wt;
        const a: u32 = px >> 24;
        if (a == 0 or !(weight > 0)) return;
        const af: f64 = @floatFromInt(a);
        m.alpha += af * wt;
        for (0..3) |ch| {
            const shift: u5 = @intCast(16 - 8 * ch);
            const v = (px >> shift) & 0xff;
            const straight: u8 = @intCast(@min(255, (v * 255 + a / 2) / a));
            m.light[ch] += @as(f64, @floatFromInt(srgb.decode(straight))) * af * wt;
        }
    }

    fn pixel(m: Mix) u32 {
        if (!(m.alpha > 0 and m.weight > 0)) return 0;
        const a = std.math.clamp(m.alpha / m.weight, 0, 255);
        var out: u32 = @as(u32, @intFromFloat(@round(a))) << 24;
        for (0..3) |ch| {
            const shift: u5 = @intCast(16 - 8 * ch);
            const light = std.math.clamp(@round(m.light[ch] / m.alpha), 0, @as(f64, @floatFromInt(srgb.linear_max)));
            const s: f64 = @floatFromInt(srgb.encode(@intFromFloat(light)));
            out |= @as(u32, @intFromFloat(@round(s * a / 255))) << shift;
        }
        return out;
    }
};

/// Draws a blurred rounded rect: the rect's coverage convolved with a
/// Gaussian of `sigma`, worked out per pixel instead of blurring pixels.
/// Evan Wallace's method (https://madebyevan.com/shaders/fast-rounded-rectangle-shadows/):
/// across x the blurred coverage of one row of the rect is exact (a
/// difference of two error functions); down y it is summed over four
/// rows within 3 sigma, each weighted by the Gaussian.
// ponytail: four samples down y: close for shadows (blurry by nature);
// sample more if large blurs show bands.
fn drawShadow(view: *Bitmap, clip: Clip, box: DrawList.Rect, radii: DrawList.Radii, sigma: f32, color: Color) void {
    const reach = 3 * sigma;
    const x0 = @max(clip.x0, toPixel(@floor(box.x - reach)));
    const y0 = @max(clip.y0, toPixel(@floor(box.y - reach)));
    const x1 = @min(clip.x1, toPixel(@ceil(box.x + box.w + reach)));
    const y1 = @min(clip.y1, toPixel(@ceil(box.y + box.h + reach)));
    const half_w = box.w / 2;
    const half_h = box.h / 2;
    const cx = box.x + half_w;
    const cy = box.y + half_h;
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            // Pixel center, from the box's center.
            const px = @as(f32, @floatFromInt(x)) + 0.5 - cx;
            const py = @as(f32, @floatFromInt(y)) + 0.5 - cy;
            const a = shadowAt(px, py, half_w, half_h, radii, sigma);
            const cov: u8 = @intFromFloat(std.math.clamp(@round(a * 255), 0, 255));
            if (cov != 0) view.blend(x - clip.x0, y - clip.y0, color, cov);
        }
    }
}

/// Least sigma a shadow's edge is worked out with: a pixel's own width
/// (a box filter a pixel wide has a deviation of 0.29), so a sharp edge
/// is anti-aliased as a fill's.
const edge_sigma = 0.3;

/// An inset shadow (CSS's `inset`, #952): inside `box` (corners
/// `radius`), where the box moved by `offset` and shrunk by `spread`
/// doesn't cover it, that hole's edge blurred by `sigma`. Both edges
/// worked out per pixel as `drawShadow`'s, the box's own at `edge_sigma`;
/// nothing past the box's pixels.
fn drawInsetShadow(view: *Bitmap, clip: Clip, box: DrawList.Rect, radius: DrawList.Radii, offset: DrawList.Point, spread: f32, sigma: f32, color: Color) void {
    if (!(box.w > 0 and box.h > 0)) return;
    const fit = fitRadii(box, radius);
    const hole: DrawList.Rect = .{ .x = box.x + offset.x + spread, .y = box.y + offset.y + spread, .w = box.w - 2 * spread, .h = box.h - 2 * spread };
    const open = hole.w > 0 and hole.h > 0;
    const hole_radii = if (open) fitRadii(hole, .{
        .top_left = @max(0, fit.top_left - spread),
        .top_right = @max(0, fit.top_right - spread),
        .bottom_right = @max(0, fit.bottom_right - spread),
        .bottom_left = @max(0, fit.bottom_left - spread),
    }) else DrawList.Radii{};
    const blur = @max(sigma, edge_sigma);
    const x0 = @max(clip.x0, toPixel(@floor(box.x)));
    const y0 = @max(clip.y0, toPixel(@floor(box.y)));
    const x1 = @min(clip.x1, toPixel(@ceil(box.x + box.w)));
    const y1 = @min(clip.y1, toPixel(@ceil(box.y + box.h)));
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const inside = shadowAt(px - box.x - box.w / 2, py - box.y - box.h / 2, box.w / 2, box.h / 2, fit, edge_sigma);
            const covered = if (open) shadowAt(px - hole.x - hole.w / 2, py - hole.y - hole.h / 2, hole.w / 2, hole.h / 2, hole_radii, blur) else 0;
            const a = std.math.clamp(inside, 0, 1) * (1 - std.math.clamp(covered, 0, 1));
            const cov: u8 = @intFromFloat(std.math.clamp(@round(a * 255), 0, 255));
            if (cov != 0) view.blend(x - clip.x0, y - clip.y0, color, cov);
        }
    }
}

/// How much of a box of half size (`hw`, `hh`) with corners `radii`
/// (fitted to it), centered at 0, covers the point (`px`, `py`) once
/// blurred.
fn shadowAt(px: f32, py: f32, hw: f32, hh: f32, radii: DrawList.Radii, sigma: f32) f32 {
    // Only rows within 3 sigma of the point add anything.
    const start = std.math.clamp(-3 * sigma, py - hh, py + hh);
    const end = std.math.clamp(3 * sigma, py - hh, py + hh);
    const step = (end - start) / 4;
    var dy = start + step / 2;
    var total: f32 = 0;
    for (0..4) |_| {
        total += shadowRow(px, py - dy, hw, hh, radii, sigma) * gaussian(dy, sigma) * step;
        dy += step;
    }
    return total;
}

/// The blurred coverage across x of the box's row at `y`: from its left
/// end to its right end, each pulled in where its corner curves.
fn shadowRow(x: f32, y: f32, hw: f32, hh: f32, radii: DrawList.Radii, sigma: f32) f32 {
    const left = -hw + inset(y, hh, radii.top_left, radii.bottom_left);
    const right = hw - inset(y, hh, radii.top_right, radii.bottom_right);
    if (!(left < right)) return 0;
    const k = @sqrt(0.5) / sigma;
    return 0.5 * (erf((x - left) * k) - erf((x - right) * k));
}

/// How far a corner of radius `top` (above) or `bottom` (below) pulls a
/// side in at row `y` of a box of half height `hh`. Fitted radii on one
/// side add up to at most the side, so their rows never overlap.
fn inset(y: f32, hh: f32, top: f32, bottom: f32) f32 {
    const r, const from_center = if (y < -hh + top)
        .{ top, -hh + top - y }
    else if (y > hh - bottom)
        .{ bottom, y - (hh - bottom) }
    else
        return 0;
    return r - @sqrt(@max(0, r * r - from_center * from_center));
}

fn gaussian(x: f32, sigma: f32) f32 {
    return @exp(-(x * x) / (2 * sigma * sigma)) / (@sqrt(2 * std.math.pi) * sigma);
}

/// The error function, within 5e-4 (Abramowitz and Stegun 7.1.27).
fn erf(x: f32) f32 {
    const a = @abs(x);
    var t = 1 + (0.278393 + (0.230389 + (0.000972 + 0.078108 * a) * a) * a) * a;
    t *= t;
    const v = 1 - 1 / (t * t);
    return if (x < 0) -v else v;
}

/// Current clip in target pixels, [x0, x1) × [y0, y1).
const Clip = damage.Area;

/// Most groups open at once.
const max_groups = 16;

/// Pixels drawn into, and where they sit in the target.
const Surface = struct {
    bmp: Bitmap,
    ox: i32,
    oy: i32,

    /// The part of it inside `c` (target pixels).
    fn view(s: Surface, c: Clip) Bitmap {
        return s.bmp.view(c.x0 - s.ox, c.y0 - s.oy, c.x1 - s.ox, c.y1 - s.oy);
    }
};

/// A clip stack entry: what to go back to at the pop.
const Pushed = struct {
    clip: Clip,
    edges: damage.Edges,
    /// Pushed by push_group, popped by pop_group.
    group: bool,
    soft: ?Soft,
};

/// A soft clip: its pixels, its coverage of their edges and where what
/// its edge pixels held before it starts in the saved pixels (in `Ring`
/// order).
const Soft = struct { span: Clip, cov: EdgeCoverage, start: usize };

/// A clip's coverage (0..255) of the first and last column and row of
/// the pixels it touches; every pixel between is wholly inside.
const EdgeCoverage = struct {
    x0: u8,
    y0: u8,
    x1: u8,
    y1: u8,

    /// The coverage of pixel `p` on the edge of `span`.
    fn at(c: EdgeCoverage, span: Clip, p: Ring.Point) u8 {
        const mx: u32 = if (p.x == span.x0) c.x0 else if (p.x == span.x1 - 1) c.x1 else 255;
        const my: u32 = if (p.y == span.y0) c.y0 else if (p.y == span.y1 - 1) c.y1 else 255;
        return @intCast((mx * my + 127) / 255);
    }
};

/// How much of each edge pixel of `span` the clip `e` covers, beyond what
/// `outer` (the clip around it, whose own soft edges are mixed back at
/// its pop) covers there: the ratio of the two, so nested clips sharing
/// an edge cover it once. Null when that's all of every edge pixel
/// (whole-pixel edges, the same edges as `outer`'s, or edges outside
/// `span`, the area drawn): then it's a plain clip.
fn edgeCoverage(e: damage.Edges, outer: damage.Edges, span: Clip) ?EdgeCoverage {
    if (span.x0 >= span.x1 or span.y0 >= span.y1) return null;
    const ratio = struct {
        fn f(lo: f32, hi: f32, out_lo: f32, out_hi: f32, px: i32) u8 {
            const p: f32 = @floatFromInt(px);
            const in = std.math.clamp(@min(p + 1, hi) - @max(p, lo), 0, 1);
            const out = std.math.clamp(@min(p + 1, out_hi) - @max(p, out_lo), 0, 1);
            if (!(out > 0)) return 0;
            return @intFromFloat(@round(255 * std.math.clamp(in / out, 0, 1)));
        }
    }.f;
    const c: EdgeCoverage = .{
        .x0 = ratio(e.x0, e.x1, outer.x0, outer.x1, span.x0),
        .x1 = ratio(e.x0, e.x1, outer.x0, outer.x1, span.x1 - 1),
        .y0 = ratio(e.y0, e.y1, outer.y0, outer.y1, span.y0),
        .y1 = ratio(e.y0, e.y1, outer.y0, outer.y1, span.y1 - 1),
    };
    return if (c.x0 == 255 and c.x1 == 255 and c.y0 == 255 and c.y1 == 255) null else c;
}

/// The pixels around the edge of a (non-empty) span: its top and bottom
/// rows, then its left and right columns between them, each once.
const Ring = struct {
    span: Clip,
    x: i32 = 0,
    y: i32 = 0,
    started: bool = false,

    const Point = struct { x: i32, y: i32 };

    fn next(it: *Ring) ?Point {
        const s = it.span;
        if (!it.started) {
            it.started = true;
            it.x = s.x0;
            it.y = s.y0;
            return .{ .x = it.x, .y = it.y };
        }
        const full_row = it.y == s.y0 or it.y == s.y1 - 1;
        if (full_row and it.x + 1 < s.x1) {
            it.x += 1;
        } else if (!full_row and it.x == s.x0 and s.x1 - 1 > s.x0) {
            it.x = s.x1 - 1;
        } else {
            it.y += 1;
            if (it.y >= s.y1) return null;
            it.x = s.x0;
        }
        return .{ .x = it.x, .y = it.y };
    }
};

/// How many pixels a `Ring` around `span` visits.
fn ringLen(span: Clip) usize {
    const w: usize = @intCast(span.x1 - span.x0);
    const h: usize = @intCast(span.y1 - span.y0);
    if (h <= 2 or w <= 2) return w * h;
    return 2 * w + 2 * (h - 2);
}

/// An open group: its layer (premultiplied, `area`'s size) and what was
/// drawn into before it.
const Group = struct {
    prev: Surface,
    /// The layer: `layer`'s pixels, the band's part of `area`.
    pixels: []u32,
    area: Clip,
    layer: Clip,
    opacity: u8,
    clip: ?path.Path,
    /// The mask's layer, as big; null without one.
    mask: ?[]u32 = null,
    mask_kind: DrawList.Mask = .none,
    /// Drawing the mask still (before `end_mask`).
    masking: bool = false,
    blend: DrawList.Blend = .normal,
    filter: []const DrawList.FilterStep = &.{},
    filter_scale: f32 = 1,
    /// The clip and rows around it: where the layer goes.
    outer: Clip,
    band: Rows,
    /// #956: a backdrop's layer starts as what's beneath: it takes that
    /// pixel's place (by its coverage), not drawn over it again.
    replaces: bool = false,
};

/// Where `a` and `b` overlap (empty at `a`'s corner when they don't).
fn meet(a: Clip, b: Clip) Clip {
    const x0 = @max(a.x0, b.x0);
    const y0 = @max(a.y0, b.y0);
    return .{ .x0 = x0, .y0 = y0, .x1 = @max(x0, @min(a.x1, b.x1)), .y1 = @max(y0, @min(a.y1, b.y1)) };
}

/// #956: `layer`'s pixels (`px`) as `from` holds them under it, through
/// `steps`: read from `within`, `filter.reach` past the layer each way
/// (a blur brings in what's around), so the cost is the clip's.
fn frost(gpa: std.mem.Allocator, from: Surface, within: Clip, layer: Clip, px: []u32, steps: []const DrawList.FilterStep) error{OutOfMemory}!void {
    const m: i32 = @intFromFloat(@ceil(filters.reach(steps)) + 1);
    const src = meet(.{ .x0 = layer.x0 -| m, .y0 = layer.y0 -| m, .x1 = layer.x1 +| m, .y1 = layer.y1 +| m }, within);
    const sw: usize = @intCast(src.x1 - src.x0);
    const sh: usize = @intCast(src.y1 - src.y0);
    if (sw == 0 or sh == 0) return;
    const buf = try gpa.alloc(u32, sw * sh);
    defer gpa.free(buf);
    const under = from.view(src);
    for (0..sh) |y| @memcpy(buf[y * sw ..][0..sw], under.pixels[y * under.stride ..][0..sw]);
    // #1156: a wide blur worked out at 1/k the size (k about σ/4, as
    // KWin's and browsers' backdrops are) and scaled back up: a blur
    // keeps no detail finer than that.
    const k = shrinkFor(steps);
    if (k > 1) {
        const lw = (sw + k - 1) / k;
        const lh = (sh + k - 1) / k;
        const low = try gpa.alloc(u32, lw * lh);
        defer gpa.free(low);
        shrink(buf, sw, sh, low, lw, lh, k);
        try filters.apply(gpa, low, lw, lh, steps, 1 / @as(f32, @floatFromInt(k)));
        grow(low, lw, lh, buf, sw, sh, k);
    } else try filters.apply(gpa, buf, sw, sh, steps, 1);
    // The layer's part of it (the layer lies within `within`).
    const put = meet(layer, src);
    const lw: usize = @intCast(layer.x1 - layer.x0);
    const pw: usize = @intCast(put.x1 - put.x0);
    for (@intCast(put.y0)..@intCast(put.y1)) |yy| {
        const y: i32 = @intCast(yy);
        const s = @as(usize, @intCast(y - src.y0)) * sw + @as(usize, @intCast(put.x0 - src.x0));
        const d = @as(usize, @intCast(y - layer.y0)) * lw + @as(usize, @intCast(put.x0 - layer.x0));
        @memcpy(px[d..][0..pw], buf[s..][0..pw]);
    }
}

/// #1156: how much smaller a backdrop's steps may be worked out: a
/// chain that blurs first, then only blurs and colour changes, each on
/// the step before (no offsets or composites, which pixels place; no
/// colour change before the blur, which averaging wouldn't commute
/// with; none reading the sharp source past the blur), the narrowest
/// blur's σ over 4, 1 to `max_shrink`.
fn shrinkFor(steps: []const DrawList.FilterStep) usize {
    if (steps.len == 0 or steps[0].op != .blur) return 1;
    var least: f32 = std.math.inf(f32);
    for (steps) |st| {
        if (st.in != .previous) return 1;
        switch (st.op) {
            .blur => |b| {
                if (!std.math.isFinite(b.x) or !std.math.isFinite(b.y)) return 1;
                least = @min(least, @min(b.x, b.y));
            },
            .saturate, .brightness => {},
            else => return 1,
        }
    }
    if (!(least >= 8) or !std.math.isFinite(least)) return 1;
    // Held before it's made a whole number: a hostile σ of 1e30.
    return @intFromFloat(@min(@as(f32, max_shrink), @floor(least / 4)));
}

/// #1156: the most a backdrop is shrunk.
const max_shrink = 8;

/// `k` by `k` blocks averaged in linear light (premultiplied), the
/// edges' part blocks over what they hold.
fn shrink(src: []const u32, sw: usize, sh: usize, dst: []u32, dw: usize, dh: usize, k: usize) void {
    for (0..dh) |y| for (0..dw) |x| {
        var sum: @Vector(4, f32) = @splat(0);
        var n: f32 = 0;
        for (y * k..@min(sh, y * k + k)) |yy| for (x * k..@min(sw, x * k + k)) |xx| {
            sum += linearAt(src[yy * sw + xx]);
            n += 1;
        };
        dst[y * dw + x] = filters.fromLinear(sum / @as(@Vector(4, f32), @splat(n)));
    };
}

/// The first of the two samples a point `f` along `n` is read between.
fn pairStart(f: f32, n: usize) usize {
    if (n < 2 or !(f > 0)) return 0;
    return @min(n - 2, @as(usize, @intFromFloat(@floor(f))));
}

fn linearAt(p: u32) @Vector(4, f32) {
    return filters.toLinear(p);
}

/// `src` (1/k the size) scaled back up bilinearly, in linear light,
/// into `dst`.
fn grow(src: []const u32, sw: usize, sh: usize, dst: []u32, dw: usize, dh: usize, k: usize) void {
    const V = @Vector(4, f32);
    const kf: f32 = @floatFromInt(k);
    for (0..dh) |y| {
        // The half block past the first and last centres carries the
        // slope on (held flat, the edge wouldn't fade as the blur does).
        const fy = (@as(f32, @floatFromInt(y)) + 0.5) / kf - 0.5;
        const y0 = pairStart(fy, sh);
        const y1 = @min(sh - 1, y0 + 1);
        const ty: V = @splat(std.math.clamp(fy - @as(f32, @floatFromInt(y0)), -1, 2));
        for (0..dw) |x| {
            const fx = (@as(f32, @floatFromInt(x)) + 0.5) / kf - 0.5;
            const x0 = pairStart(fx, sw);
            const x1 = @min(sw - 1, x0 + 1);
            const tx: V = @splat(std.math.clamp(fx - @as(f32, @floatFromInt(x0)), -1, 2));
            const a = linearAt(src[y0 * sw + x0]);
            const b = linearAt(src[y0 * sw + x1]);
            const c = linearAt(src[y1 * sw + x0]);
            const d = linearAt(src[y1 * sw + x1]);
            const one: V = @splat(1);
            dst[y * dw + x] = filters.fromLinear((a + (b - a) * tx) * (one - ty) + (c + (d - c) * tx) * ty);
        }
    }
}

/// A mask pixel's luminance times its alpha (premultiplied sRGB, as SVG's
/// luminance mask reads it: sRGB coefficients over the sRGB values).
fn luminance(p: u32) u32 {
    const rf: f32 = @floatFromInt(p >> 16 & 0xff);
    const gf: f32 = @floatFromInt(p >> 8 & 0xff);
    const bf: f32 = @floatFromInt(p & 0xff);
    return @intFromFloat(@min(255, @round(0.2125 * rf + 0.7154 * gf + 0.0721 * bf)));
}

/// Puts a group's layer on `dst`: each pixel at the group's opacity,
/// times the clip path's coverage there.
fn composite(gpa: std.mem.Allocator, r: *Rasterizer, scratch: *Scratch, dst: Surface, g: Group) Error!void {
    const w: usize = @intCast(g.layer.x1 - g.layer.x0);
    // Only where the clip and rows around it let it go (a filtered
    // group's layer reaches past them).
    const into = g.band.of(g.outer);
    const put: Clip = .{
        .x0 = @max(g.layer.x0, into.x0),
        .y0 = @max(g.layer.y0, into.y0),
        .x1 = @max(@max(g.layer.x0, into.x0), @min(g.layer.x1, into.x1)),
        .y1 = @max(@max(g.layer.y0, into.y0), @min(g.layer.y1, into.y1)),
    };
    const pw: usize = @intCast(put.x1 - put.x0);
    const ph: usize = @intCast(put.y1 - put.y0);
    if (pw == 0 or ph == 0 or g.opacity == 0) return;
    var view = dst.view(put);
    var cov: ?Coverage = null;
    if (g.clip) |cp| cov = try pathCoverage(gpa, r, scratch, g.area, put, cp) orelse return;
    const dx: usize = @intCast(put.x0 - g.layer.x0);
    const dy: usize = @intCast(put.y0 - g.layer.y0);
    const replaces = g.replaces and g.blend == .normal;
    for (0..ph) |y| for (0..pw) |x| {
        const i = (y + dy) * w + x + dx;
        const src = g.pixels[i];
        const a: u8 = @intCast(src >> 24);
        if (a == 0 and !replaces) continue;
        var m: u32 = g.opacity;
        if (cov) |c| {
            const px = put.x0 + @as(i32, @intCast(x)) - c.ox;
            const py = put.y0 + @as(i32, @intCast(y)) - c.oy;
            if (px < 0 or py < 0 or px >= c.w or py >= c.h) continue;
            m = (m * c.a[@as(usize, @intCast(py)) * c.w + @as(usize, @intCast(px))] + 127) / 255;
        }
        if (g.mask) |mk| m = (m * (if (g.mask_kind == .alpha) mk[i] >> 24 else luminance(mk[i])) + 127) / 255;
        if (m == 0) continue;
        // A backdrop's pixel holds what was beneath already: it takes
        // its place. Where the filter lost some of it (a blur at the
        // surface's edge brings in nothing), drawn over it, so what was
        // there still shows.
        const at_px = &view.pixels[y * view.stride + x];
        if (replaces and a >= at_px.* >> 24) {
            const before = at_px.*;
            at_px.* = src;
            view.mixBack(@intCast(x), @intCast(y), before, @intCast(m));
            continue;
        }
        if (a == 0) continue;
        const un = struct {
            fn f(v: u32, alpha: u8) u8 {
                return @intCast(@min(255, ((v & 0xff) * 255 + alpha / 2) / alpha));
            }
        }.f;
        var c: Color = .{ .r = un(src >> 16, a), .g = un(src >> 8, a), .b = un(src, a), .a = a };
        if (g.blend != .normal) c = blended(g.blend, view.pixels[y * view.stride + x], c);
        view.blend(@intCast(x), @intCast(y), c, @intCast(m));
    };
}

/// `c` as it is put over `under` (premultiplied) in a blend mode: in
/// straight sRGB values, as PDF blends device colors.
fn blended(mode: DrawList.Blend, under: u32, c: Color) Color {
    const ab: u32 = under >> 24;
    if (ab == 0) return c;
    const f = struct {
        fn of(v: u32, a: u32) f32 {
            return @as(f32, @floatFromInt(@min(255, ((v & 0xff) * 255 + a / 2) / a))) / 255;
        }
        fn byte(v: f32) u8 {
            return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
        }
    };
    const cb = .{ f.of(under >> 16, ab), f.of(under >> 8, ab), f.of(under, ab) };
    const cs = .{ @as(f32, @floatFromInt(c.r)) / 255, @as(f32, @floatFromInt(c.g)) / 255, @as(f32, @floatFromInt(c.b)) / 255 };
    const out = blend_mod.mix(mode, cb, @as(f32, @floatFromInt(ab)) / 255, cs);
    return .{ .r = f.byte(out[0]), .g = f.byte(out[1]), .b = f.byte(out[2]), .a = c.a };
}

/// `from..to` cut to `0..len`, as indexes.
fn indexesIn(from: i32, to: i32, len: usize) [2]usize {
    const n: i64 = @intCast(len);
    const a: usize = @intCast(std.math.clamp(@as(i64, from), 0, n));
    return .{ a, @max(a, @as(usize, @intCast(std.math.clamp(@as(i64, to), 0, n)))) };
}

/// Test-only: source pixels an unscaled image's loop went over.
var test_native_pixels: std.atomic.Value(u64) = .init(0);

fn toPixel(v: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(v), -1e9, 1e9));
}

fn isWhole(rc: DrawList.Rect) bool {
    return @round(rc.x) == rc.x and @round(rc.y) == rc.y and @round(rc.w) == rc.w and @round(rc.h) == rc.h;
}

/// Pixel-aligned rectangles need no rasterizer: just fill the pixels.
fn fillAligned(view: *Bitmap, clip: Clip, rc: DrawList.Rect, color: Color) void {
    const x0 = @max(clip.x0, toPixel(rc.x)) - clip.x0;
    const y0 = @max(clip.y0, toPixel(rc.y)) - clip.y0;
    const x1 = @min(clip.x1, toPixel(rc.x + rc.w)) - clip.x0;
    const y1 = @min(clip.y1, toPixel(rc.y + rc.h)) - clip.y0;
    view.fillRect(x0, y0, x1, y1, color);
}

/// A big rounded rect (or its border, `width` wide) with whole-pixel
/// edges, drawn as the rasterizer would but only rasterized in its
/// corner squares: the straight parts between them are whole pixels,
/// filled directly. A window-sized rect costs its corners, not its area.
/// False, drawing nothing, when it doesn't qualify (small, fractional
/// edges, corner squares that meet): then it's rasterized whole.
fn cornersOnly(gpa: std.mem.Allocator, r: *Rasterizer, view: *Bitmap, clip: Clip, drawn: Clip, rc: DrawList.Rect, radius: DrawList.Radii, width: ?f32, color: Color) error{OutOfMemory}!bool {
    if (!isWhole(rc) or rc.w * rc.h < 64 * 64) return false;
    const bw = width orelse 0;
    if (width != null and (!(bw >= 1) or @round(bw) != bw or !(rc.w > 2 * bw and rc.h > 2 * bw))) return false;
    const fr = fitRadii(rc, radius);
    // Corners past any canvas: the whole-shape path (no i32 overflow).
    const most: f32 = 1 << 20;
    if (!(bw <= most and fr.top_left <= most and fr.top_right <= most and fr.bottom_right <= most and fr.bottom_left <= most)) return false;
    // Each corner's square: its radius, and the border's width, rounded up.
    const size = struct {
        fn f(v: f32, w: f32) i32 {
            return @intFromFloat(@ceil(@max(v, w)));
        }
    }.f;
    const tl = size(fr.top_left, bw);
    const tr = size(fr.top_right, bw);
    const br = size(fr.bottom_right, bw);
    const bl = size(fr.bottom_left, bw);
    const x0 = toPixel(rc.x);
    const y0 = toPixel(rc.y);
    const x1 = toPixel(rc.x + rc.w);
    const y1 = toPixel(rc.y + rc.h);
    const w = x1 - x0;
    const h = y1 - y0;
    // No two corner squares may meet, opposite ones included, or the
    // pixels they share would be blended twice.
    const side = @min(w, h);
    if (tl + tr >= w or bl + br >= w or tl + bl >= h or tr + br >= h or tl + br >= side or tr + bl >= side) return false;
    const squares = [4]Clip{
        .{ .x0 = x0, .y0 = y0, .x1 = x0 + tl, .y1 = y0 + tl },
        .{ .x0 = x1 - tr, .y0 = y0, .x1 = x1, .y1 = y0 + tr },
        .{ .x0 = x1 - br, .y0 = y1 - br, .x1 = x1, .y1 = y1 },
        .{ .x0 = x0, .y0 = y1 - bl, .x1 = x0 + bl, .y1 = y1 },
    };
    for (squares) |q| {
        const sub: Clip = .{ .x0 = @max(clip.x0, q.x0), .y0 = @max(clip.y0, q.y0), .x1 = @min(clip.x1, q.x1), .y1 = @min(clip.y1, q.y1) };
        if (sub.x1 <= sub.x0 or sub.y1 <= sub.y0) continue;
        // The whole outline, on a canvas the size of the square.
        var shape: Shape = .{ .gpa = gpa, .r = r, .view = view, .clip = sub, .drawn = drawn, .bounds = rc };
        try shape.begin();
        roundedRect(&shape, rc, radius, false);
        if (width) |bwid| {
            const in: DrawList.Rect = .{ .x = rc.x + bwid, .y = rc.y + bwid, .w = rc.w - 2 * bwid, .h = rc.h - 2 * bwid };
            roundedRect(&shape, in, innerRadii(rc, radius, bwid), true);
        }
        shape.fill(color);
    }
    const fill = struct {
        fn f(v: *Bitmap, c: Clip, ax: i32, ay: i32, bx: i32, by: i32, col: Color) void {
            // Cut to the clip while whole: far off the canvas, an f32
            // can't hold every edge exactly (the band would overlap a
            // corner).
            const lx = @max(ax, c.x0);
            const ly = @max(ay, c.y0);
            const hx = @min(bx, c.x1);
            const hy = @min(by, c.y1);
            if (hx <= lx or hy <= ly) return;
            fillAligned(v, c, .{ .x = @floatFromInt(lx), .y = @floatFromInt(ly), .w = @floatFromInt(hx - lx), .h = @floatFromInt(hy - ly) }, col);
        }
    }.f;
    if (width != null) {
        // The four straight sides between the corner squares.
        const b: i32 = @intFromFloat(bw);
        fill(view, drawn, x0 + tl, y0, x1 - tr, y0 + b, color);
        fill(view, drawn, x0 + bl, y1 - b, x1 - br, y1, color);
        fill(view, drawn, x0, y0 + tl, x0 + b, y1 - bl, color);
        fill(view, drawn, x1 - b, y0 + tr, x1, y1 - br, color);
        return true;
    }
    // Everything but the corner squares, in bands between their edges.
    var ys = [_]i32{ y0, y0 + tl, y0 + tr, y1 - bl, y1 - br, y1 };
    std.mem.sort(i32, &ys, {}, std.sort.asc(i32));
    for (ys[0 .. ys.len - 1], ys[1..]) |ya, yb| {
        if (yb <= ya) continue;
        const left = if (yb <= y0 + tl) tl else if (ya >= y1 - bl) bl else 0;
        const right = if (yb <= y0 + tr) tr else if (ya >= y1 - br) br else 0;
        fill(view, drawn, x0 + left, ya, x1 - right, yb, color);
    }
    return true;
}

/// One filled outline: rasterized on a canvas covering its bounds
/// within the clip, then blended into the view: `drawn`, the clip's part in
/// the band drawn. The canvas is the same whatever the band, so is
/// every pixel's coverage.
const Shape = struct {
    gpa: std.mem.Allocator,
    r: *Rasterizer,
    view: *Bitmap,
    clip: Clip,
    drawn: Clip,
    bounds: DrawList.Rect,
    // Canvas origin in target pixels, and its size.
    ox: i32 = 0,
    oy: i32 = 0,
    w: usize = 0,
    h: usize = 0,
    empty: bool = false,
    start: Rasterizer.Point = undefined,
    cur: Rasterizer.Point = undefined,

    fn begin(s: *Shape) error{OutOfMemory}!void {
        s.place();
        if (!s.empty) try s.r.reset(s.gpa, s.w, s.h);
    }

    /// Where its canvas goes: `ox`, `oy`, `w`, `h`, or `empty`.
    fn place(s: *Shape) void {
        const x0 = @max(s.clip.x0, @as(i32, @intFromFloat(@floor(std.math.clamp(s.bounds.x, -1e9, 1e9)))));
        const y0 = @max(s.clip.y0, @as(i32, @intFromFloat(@floor(std.math.clamp(s.bounds.y, -1e9, 1e9)))));
        const x1 = @min(s.clip.x1, @as(i32, @intFromFloat(@ceil(std.math.clamp(s.bounds.x + s.bounds.w, -1e9, 1e9)))));
        // Rows below the band are left off the canvas: they add nothing
        // to the rows above it (the coverage sum runs down).
        // ponytail: rows above the band stay on it, so the sum reaching
        // the band is the one drawing whole adds up: a shape taller than
        // a band is rasterized from its top in each band it reaches (a
        // page-high path costs up to (bands + 1) / 2 canvases of work
        // and memory). A scanline pass over its edges, row by row in
        // the same order, would carry the sum down without the canvas.
        const y1 = @min(s.clip.y1, s.drawn.y1, @as(i32, @intFromFloat(@ceil(std.math.clamp(s.bounds.y + s.bounds.h, -1e9, 1e9)))));
        // Nothing in the band: nothing to draw.
        s.empty = x1 <= x0 or y1 <= y0 or y1 <= s.drawn.y0 or y0 >= s.drawn.y1;
        if (s.empty) return;
        s.ox = x0;
        s.oy = y0;
        s.w = @intCast(x1 - x0);
        s.h = @intCast(y1 - y0);
    }

    /// Fills `outer` with square corners, less `hole`, as `roundedRect`
    /// with no radii and `fill` would, without a canvas: their edges are
    /// vertical and horizontal (`Rasterizer.fillEdges`). Instead of
    /// `begin`.
    fn fillSquare(s: *Shape, outer: DrawList.Rect, hole: ?DrawList.Rect, color: Color) void {
        s.place();
        if (s.empty) return;
        var edges: [8][2]Rasterizer.Point = undefined;
        s.squareEdges(outer, false, edges[0..4]);
        if (hole) |in| s.squareEdges(in, true, edges[4..8]);
        Rasterizer.fillEdges(edges[0..if (hole == null) 4 else 8], s.w, s.h, s.view, s.ox - s.drawn.x0, s.oy - s.drawn.y0, color);
    }

    /// The edges `roundedRect` gives `rc` with no radii, in its order:
    /// clockwise from the top right corner, or the other way from the
    /// top left (`reverse`). Its corners sit where its arcs of radius 0
    /// start: x + 0 × cos, the corner itself.
    fn squareEdges(s: *const Shape, rc: DrawList.Rect, reverse: bool, out: *[4][2]Rasterizer.Point) void {
        const tl = s.map(.{ .x = rc.x, .y = rc.y });
        const tr = s.map(.{ .x = rc.x + rc.w, .y = rc.y });
        const br = s.map(.{ .x = rc.x + rc.w, .y = rc.y + rc.h });
        const bl = s.map(.{ .x = rc.x, .y = rc.y + rc.h });
        const ring = if (reverse) [4]Rasterizer.Point{ tl, bl, br, tr } else [4]Rasterizer.Point{ tr, br, bl, tl };
        for (out, 0..) |*e, i| e.* = .{ ring[i], ring[(i + 1) % 4] };
    }
    fn map(s: *const Shape, p: DrawList.Point) Rasterizer.Point {
        return .{ .x = p.x - @as(f32, @floatFromInt(s.ox)), .y = p.y - @as(f32, @floatFromInt(s.oy)) };
    }
    fn moveTo(s: *Shape, p: DrawList.Point) void {
        s.start = s.map(p);
        s.cur = s.start;
    }
    fn lineTo(s: *Shape, p: DrawList.Point) void {
        const q = s.map(p);
        if (!s.empty) s.r.line(s.cur, q);
        s.cur = q;
    }
    fn quadTo(s: *Shape, c: DrawList.Point, p: DrawList.Point) void {
        const q = s.map(p);
        if (!s.empty) s.r.quad(s.cur, s.map(c), q);
        s.cur = q;
    }
    fn close(s: *Shape) void {
        if (!s.empty) s.r.line(s.cur, s.start);
        s.cur = s.start;
    }
    fn fill(s: *Shape, color: Color) void {
        if (!s.empty) s.r.fill(s.view, s.ox - s.drawn.x0, s.oy - s.drawn.y0, color);
    }
};

/// Rectangle with circular corners, clockwise (y down), or
/// counter-clockwise when `reverse` (for holes).
fn roundedRect(s: *Shape, rc: DrawList.Rect, radius: DrawList.Radii, reverse: bool) void {
    const r = fitRadii(rc, radius);
    // Corner centers, radius, and the angle (degrees, y down) each arc
    // starts at.
    const corners = [4][4]f32{
        .{ rc.x + rc.w - r.top_right, rc.y + r.top_right, r.top_right, -90 },
        .{ rc.x + rc.w - r.bottom_right, rc.y + rc.h - r.bottom_right, r.bottom_right, 0 },
        .{ rc.x + r.bottom_left, rc.y + rc.h - r.bottom_left, r.bottom_left, 90 },
        .{ rc.x + r.top_left, rc.y + r.top_left, r.top_left, 180 },
    };
    for (0..4) |i| {
        const c = corners[if (reverse) 3 - i else i];
        const a0 = if (reverse) c[3] + 90 else c[3];
        const a1 = if (reverse) c[3] else c[3] + 90;
        arc(s, c[0], c[1], c[2], a0, a1, i == 0);
    }
    s.close();
}

/// Radii no smaller than 0, scaled down together so the two on each side
/// fit along it (CSS backgrounds 3, "Overlapping Curves"). Infinite radii
/// make a pill; NaN ones are square.
pub fn fitRadii(rc: DrawList.Rect, radius: DrawList.Radii) DrawList.Radii {
    // An infinite radius would turn the scaling below into inf * 0 =
    // NaN: cap it at a finite one so big that it still takes the whole
    // side, and finite neighbours shrink to nothing next to it.
    const clamp = struct {
        fn f(v: f32) f32 {
            return if (v > 0) @min(v, 1e30) else 0; // NaN fails `>`
        }
    }.f;
    var r: DrawList.Radii = .{
        .top_left = clamp(radius.top_left),
        .top_right = clamp(radius.top_right),
        .bottom_right = clamp(radius.bottom_right),
        .bottom_left = clamp(radius.bottom_left),
    };
    var f: f32 = 1;
    for ([_][2]f32{
        .{ rc.w, r.top_left + r.top_right },
        .{ rc.w, r.bottom_left + r.bottom_right },
        .{ rc.h, r.top_left + r.bottom_left },
        .{ rc.h, r.top_right + r.bottom_right },
    }) |side| {
        if (side[1] > 0) f = @min(f, @max(0, side[0]) / side[1]);
    }
    r.top_left *= f;
    r.top_right *= f;
    r.bottom_right *= f;
    r.bottom_left *= f;
    return r;
}

/// A border's inner corner radii: the outer ones as fitted to `rc`, less
/// the border's `width`.
fn innerRadii(rc: DrawList.Rect, radius: DrawList.Radii, width: f32) DrawList.Radii {
    const r = fitRadii(rc, radius);
    return .{
        .top_left = @max(0, r.top_left - width),
        .top_right = @max(0, r.top_right - width),
        .bottom_right = @max(0, r.bottom_right - width),
        .bottom_left = @max(0, r.bottom_left - width),
    };
}

/// Circular arc as two quadratic curves (off by at most 0.32% of the radius).
fn arc(s: *Shape, cx: f32, cy: f32, rad: f32, a0: f32, a1: f32, first: bool) void {
    const deg = std.math.pi / 180.0;
    const p0: DrawList.Point = .{ .x = cx + rad * @cos(a0 * deg), .y = cy + rad * @sin(a0 * deg) };
    if (first) s.moveTo(p0) else s.lineTo(p0);
    if (rad == 0) return;
    const step = (a1 - a0) / 2;
    // A quadratic's control point sits where the tangents at both ends
    // meet: on the middle angle, at radius / cos(half the sweep).
    const reach = rad / @cos(step / 2 * deg);
    for (0..2) |k| {
        const a = a0 + step * @as(f32, @floatFromInt(k));
        const m = (a + step / 2) * deg;
        const e = (a + step) * deg;
        s.quadTo(.{ .x = cx + reach * @cos(m), .y = cy + reach * @sin(m) }, .{ .x = cx + rad * @cos(e), .y = cy + rad * @sin(e) });
    }
}

const testing = std.testing;
const TestFont = @import("../font/test_font.zig").TestFont;
const Font = @import("../font/Font.zig");
const golden = @import("golden.zig");

const white = Color.hex(0xffffff);
const black: u32 = 0xff000000;
const W = 8;

/// Renders `cmds` onto an 8×8 black bitmap; returns its pixels.
fn draw(cmds: []const DrawList.Command) ![W * W]u32 {
    var px: [W * W]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
    try drawInto(&b, cmds);
    return px;
}

/// Renders `cmds` onto `b` with the test font as font 0.
fn drawInto(b: *Bitmap, cmds: []const DrawList.Command) !void {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var t: TestFont = .{};
    defer t.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    try render(testing.allocator, cmds, b, &r, &cache);
}

/// A gray pixel's level.
fn level8(px: u32) u8 {
    return @truncate(px);
}

fn at(px: [W * W]u32, x: usize, y: usize) u32 {
    return px[y * W + x];
}

/// Whole rows as text: '#' white, '.' black, '+' anything between.
fn rows(px: [W * W]u32) [W * (W + 1)]u8 {
    var out: [W * (W + 1)]u8 = undefined;
    for (0..W) |y| {
        for (0..W) |x| out[y * (W + 1) + x] = switch (at(px, x, y)) {
            0xffffffff => '#',
            black => '.',
            else => '+',
        };
        out[y * (W + 1) + W] = '\n';
    }
    return out;
}

test "pixel-aligned rect" {
    const px = try draw(&.{.{ .rect = .{ .bounds = .{ .x = 2, .y = 1, .w = 3, .h = 2 }, .color = white } }});
    try testing.expectEqualStrings(
        "........\n" ++
            "..###...\n" ++
            "..###...\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "fractional rect edges are anti-aliased" {
    const px = try draw(&.{.{ .rect = .{ .bounds = .{ .x = 1.5, .y = 0, .w = 1, .h = 1 }, .color = white } }});
    // Half coverage of white over black in linear light (see Bitmap tests).
    try testing.expectEqual(0xffbcbcbc, at(px, 1, 0));
    try testing.expectEqual(0xffbcbcbc, at(px, 2, 0));
}

test "rounded rect has soft, symmetric corners" {
    const px = try draw(&.{.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white, .radius = .all(4) } }});
    try testing.expect(at(px, 0, 0) & 0xff < 0x40); // corner mostly outside
    try testing.expectEqual(0xffffffff, at(px, 4, 4));
    try testing.expect(at(px, 0, 4) & 0xff > 0xf0); // radius 4 makes a circle: ~97% covered here
    try testing.expectEqual(at(px, 0, 0), at(px, 7, 7));
    try testing.expectEqual(at(px, 1, 0), at(px, 0, 1));
    try testing.expectEqual(at(px, 6, 0), at(px, 1, 0));
}

/// Draws `cmd` into a w × h bitmap (dark gray, so blends show) both as
/// `render` does and as one shape rasterized whole, and checks the two
/// match; returns the canvas size `render` rasterized at most.
fn sameAsWhole(cmd: DrawList.Command, w: usize, h: usize, clip: ?DrawList.Rect) !usize {
    const gpa = testing.allocator;
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const a = try gpa.alloc(u32, w * h);
    defer gpa.free(a);
    const b = try gpa.alloc(u32, w * h);
    defer gpa.free(b);
    var ba: Bitmap = .{ .pixels = a, .width = @intCast(w), .height = @intCast(h), .stride = w };
    var bb: Bitmap = .{ .pixels = b, .width = @intCast(w), .height = @intCast(h), .stride = w };
    ba.clear(.hex(0x202020));
    bb.clear(.hex(0x202020));
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cmds: [3]DrawList.Command = undefined;
    var n: usize = 0;
    if (clip) |c| {
        cmds[n] = .{ .push_clip = c };
        n += 1;
    }
    cmds[n] = cmd;
    n += 1;
    if (clip != null) {
        cmds[n] = .pop_clip;
        n += 1;
    }
    try render(gpa, cmds[0..n], &ba, &r, &cache);
    const most = r.width * r.height;
    // The reference: the whole outline on one canvas.
    var view = bb.view(0, 0, @intCast(w), @intCast(h));
    var cl: Clip = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(w), .y1 = @intCast(h) };
    if (clip) |c| cl = .{ .x0 = toPixel(c.x), .y0 = toPixel(c.y), .x1 = toPixel(c.x + c.w), .y1 = toPixel(c.y + c.h) };
    view = bb.view(cl.x0, cl.y0, cl.x1, cl.y1);
    switch (cmd) {
        .rect => |c| {
            var shape: Shape = .{ .gpa = gpa, .r = &r, .view = &view, .clip = cl, .drawn = cl, .bounds = c.bounds };
            try shape.begin();
            roundedRect(&shape, c.bounds, c.radius, false);
            shape.fill(c.color);
        },
        .border => |c| {
            var shape: Shape = .{ .gpa = gpa, .r = &r, .view = &view, .clip = cl, .drawn = cl, .bounds = c.bounds };
            try shape.begin();
            roundedRect(&shape, c.bounds, c.radius, false);
            const in: DrawList.Rect = .{ .x = c.bounds.x + c.width, .y = c.bounds.y + c.width, .w = c.bounds.w - 2 * c.width, .h = c.bounds.h - 2 * c.width };
            if (in.w > 0 and in.h > 0) roundedRect(&shape, in, innerRadii(c.bounds, c.radius, c.width), true);
            shape.fill(c.color);
        },
        else => unreachable,
    }
    for (a, b, 0..) |x, y, k| if (x != y) {
        std.debug.print("pixel {d},{d}: {x} drawn, {x} whole\n", .{ k % w, k / w, x, y });
        return error.TestExpectedEqual;
    };
    return most;
}

test "big rounded rects and borders: the inside filled, only the corners rasterized, the same pixels" {
    const red: Color = .hex(0xe04040);
    const glass: Color = .hexa(0x40a0e080);
    for ([_]Color{ red, glass }) |color| {
        for ([_]DrawList.Radii{ .all(12), .{ .top_left = 30, .top_right = 0, .bottom_right = 7.5, .bottom_left = 2 }, .all(0.5) }) |radius| {
            const rc: DrawList.Rect = .{ .x = 10, .y = 6, .w = 300, .h = 200 };
            for ([_]?DrawList.Rect{ null, .{ .x = 0, .y = 50, .w = 120, .h = 300 } }) |clip| {
                const most = try sameAsWhole(.{ .rect = .{ .bounds = rc, .color = color, .radius = radius } }, 330, 220, clip);
                try testing.expect(most <= 32 * 32);
                const most_b = try sameAsWhole(.{ .border = .{ .bounds = rc, .color = color, .radius = radius, .width = 2 } }, 330, 220, clip);
                try testing.expect(most_b <= 32 * 32);
            }
        }
    }
    // A pill: its corners meet, so it's rasterized whole, as before.
    _ = try sameAsWhole(.{ .rect = .{ .bounds = .{ .x = 10, .y = 10, .w = 200, .h = 40 }, .color = red, .radius = .all(20) } }, 220, 60, null);
    // Opposite corners whose squares overlap, translucent: each pixel
    // blended once.
    const diagonal: DrawList.Radii = .{ .top_left = 60, .bottom_right = 60 };
    const sea: Color = .hexa(0x40a0e080);
    _ = try sameAsWhole(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .color = sea, .radius = diagonal } }, 110, 110, null);
    _ = try sameAsWhole(.{ .border = .{ .bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .color = sea, .radius = diagonal, .width = 30 } }, 110, 110, null);
}

test "border leaves the inside alone" {
    const px = try draw(&.{.{ .border = .{ .bounds = .{ .x = 1, .y = 1, .w = 6, .h = 6 }, .color = white, .width = 1 } }});
    try testing.expectEqualStrings(
        "........\n" ++
            ".######.\n" ++
            ".#....#.\n" ++
            ".#....#.\n" ++
            ".#....#.\n" ++
            ".#....#.\n" ++
            ".######.\n" ++
            "........\n",
        &rows(px),
    );
}

test "line" {
    const px = try draw(&.{.{ .line = .{ .from = .{ .x = 1, .y = 3 }, .to = .{ .x = 7, .y = 3 }, .width = 2, .color = white } }});
    try testing.expectEqualStrings(
        "........\n" ++
            "........\n" ++
            ".######.\n" ++
            ".######.\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "clips nest and pop" {
    const px = try draw(&.{
        .{ .push_clip = .{ .x = 1, .y = 1, .w = 5, .h = 5 } },
        .{ .push_clip = .{ .x = 3, .y = 0, .w = 8, .h = 3 } }, // intersects to x 3..6, y 1..3
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
        .pop_clip,
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 7, .w = 1, .h = 1 }, .color = white } },
    });
    try testing.expectEqualStrings(
        "........\n" ++
            "...###..\n" ++
            "...###..\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "#.......\n",
        &rows(px),
    );
}

test "a clip at fractional edges covers its edge pixels in part, as the clipped shape would draw" {
    const clipped = try draw(&.{
        .{ .push_clip = .{ .x = 1.5, .y = 2.25, .w = 5, .h = 3.5 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
    });
    const shape = try draw(&.{.{ .rect = .{ .bounds = .{ .x = 1.5, .y = 2.25, .w = 5, .h = 3.5 }, .color = white } }});
    try testing.expectEqualStrings(&rows(shape), &rows(clipped));
    try testing.expectEqual(at(shape, 1, 3), at(clipped, 1, 3)); // half
    try testing.expectEqual(at(shape, 3, 2), at(clipped, 3, 2)); // three quarters
    try testing.expectEqual(at(shape, 6, 5), at(clipped, 6, 5)); // a corner: half of three quarters
}

test "nested fractional clips cover a shared edge pixel once, as the tighter clip" {
    const one = try draw(&.{
        .{ .push_clip = .{ .x = 1.5, .y = 0, .w = 4.75, .h = 8 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
    });
    // The same left edge twice; the right edges in the same pixel.
    const two = try draw(&.{
        .{ .push_clip = .{ .x = 1.5, .y = 0, .w = 5, .h = 8 } },
        .{ .push_clip = .{ .x = 1.5, .y = 0, .w = 4.75, .h = 8 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
        .pop_clip,
    });
    // The shared edge exactly; the right one mixed twice (by half, then
    // half again), a step of rounding away.
    try testing.expectEqual(at(one, 1, 0), at(two, 1, 0));
    for (0..W) |x| try testing.expect(@abs(@as(i32, level8(at(one, x, 0))) - level8(at(two, x, 0))) <= 2);
    try testing.expect(at(one, 1, 0) != black and at(one, 1, 0) != 0xffffffff);
    try testing.expect(at(one, 6, 0) != black and at(one, 6, 0) != 0xffffffff);
}

test "edges a hair off whole pixels clip as whole ones" {
    const whole = try draw(&.{
        .{ .push_clip = .{ .x = 1, .y = 1, .w = 5, .h = 5 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = Color.hexa(0xffffff80) } },
        .pop_clip,
    });
    const hair = try draw(&.{
        .{ .push_clip = .{ .x = 1.0001, .y = 0.9999, .w = 5, .h = 5.0001 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = Color.hexa(0xffffff80) } },
        .pop_clip,
    });
    try testing.expectEqualSlices(u32, &whole, &hair);
}

test "a fractional clip: an area drawn alone matches the whole render there, its edges in it or not" {
    const cmds = [_]DrawList.Command{
        .{ .push_clip = .{ .x = 1.5, .y = 1.5, .w = 5, .h = 5 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = Color.hexa(0xffffffc0) } },
        .pop_clip,
    };
    const full = try draw(&cmds);
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    for ([_]damage.Area{ .{ .x0 = 2, .y0 = 2, .x1 = 6, .y1 = 6 }, .{ .x0 = 0, .y0 = 3, .x1 = 8, .y1 = 4 } }) |area| {
        var px: [W * W]u32 = @splat(black);
        var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
        try renderArea(testing.allocator, &cmds, &b, area, &r, &cache);
        for (0..W) |y| for (0..W) |x| {
            const in = x >= area.x0 and x < area.x1 and y >= area.y0 and y < area.y1;
            try testing.expectEqual(if (in) at(full, x, y) else black, at(px, x, y));
        };
    }
}

test "fractional clips nested deep: the same clip again is covered once, tighter ones each" {
    // The same clip again mixes nothing back: its edges are the outer's.
    var same: [2 * 20 + 1]DrawList.Command = undefined;
    for (0..20) |i| {
        same[i] = .{ .push_clip = .{ .x = 0.5, .y = 0.5, .w = 7, .h = 7 } };
        same[21 + i] = .pop_clip;
    }
    same[20] = .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } };
    const px = try draw(&same);
    try testing.expectEqual(0xffffffff, at(px, 4, 4));
    try testing.expect(at(px, 7, 4) != black and at(px, 7, 4) != 0xffffffff);
    // Each tighter than the last, more than groups may nest.
    var tighter: [2 * 20 + 1]DrawList.Command = undefined;
    for (0..20) |i| {
        const k: f32 = @floatFromInt(i);
        tighter[i] = .{ .push_clip = .{ .x = 0.5 + k, .y = 0.5, .w = 63 - k, .h = 63 } };
        tighter[21 + i] = .pop_clip;
    }
    tighter[20] = .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 64, .h = 64 }, .color = white } };
    const deep = try draw64(&tighter);
    try testing.expectEqual(0xff, level(deep, 40, 32));
    try testing.expectEqual(0, level(deep, 10, 32));
}

test "out of memory under a fractional clip is an error, nothing leaked" {
    const Run = struct {
        fn f(gpa: std.mem.Allocator) !void {
            var px: [W * W]u32 = @splat(black);
            var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
            var r = try Rasterizer.init(gpa, 1, 1);
            defer r.deinit(gpa);
            var cache = GlyphCache.init(gpa, 1 << 20);
            defer cache.deinit();
            try render(gpa, &.{
                .{ .push_clip = .{ .x = 0.5, .y = 0.5, .w = 7, .h = 7 } },
                .{ .push_clip = .{ .x = 1.5, .y = 1.5, .w = 5, .h = 5 } },
                .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
                .pop_clip,
                .pop_clip,
            }, &b, &r, &cache);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.f, .{});
}

test "unbalanced clips are errors" {
    try testing.expectError(error.UnbalancedClip, draw(&.{.pop_clip}));
    try testing.expectError(error.UnbalancedClip, draw(&.{.{ .push_clip = .{ .x = 0, .y = 0, .w = 1, .h = 1 } }}));
}

test "image draws premultiplied pixels and skips transparent ones" {
    const img = [_]u32{ 0xffffffff, 0x00000000, 0xffffffff, 0xffffffff };
    const px = try draw(&.{
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 8, .h = 2 } },
        .{ .image = .{ .bounds = .{ .x = 6, .y = 1, .w = 2, .h = 2 }, .pixel_width = 2, .pixel_height = 2, .pixels = &img } },
        .pop_clip,
    });
    try testing.expectEqualStrings(
        "........\n" ++
            "......#.\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "an unscaled image goes over only its pixels in the rows and columns drawn" {
    var src: [64 * 64]u32 = @splat(0xff336699);
    var px: [64 * 64]u32 = @splat(0);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    const cmds = [_]DrawList.Command{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 64, .h = 64 }, .pixel_width = 64, .pixel_height = 64, .pixels = &src } }};
    test_native_pixels.store(0, .monotonic);
    try renderArea(testing.allocator, &cmds, &b, .{ .x0 = 8, .y0 = 16, .x1 = 24, .y1 = 24 }, &r, &glyphs);
    try testing.expectEqual(16 * 8, test_native_pixels.load(.monotonic));
    try testing.expectEqual(0xff336699, px[16 * 64 + 8]);
    try testing.expectEqual(0xff336699, px[23 * 64 + 23]);
    try testing.expectEqual(0, px[15 * 64 + 8]);
    try testing.expectEqual(0, px[16 * 64 + 24]);
}

test "a frame of images none shrunk allocates nothing for the image cache" {
    var src = [_]u32{0xff336699};
    var px: [4 * 4]u32 = @splat(0);
    var b: Bitmap = .{ .pixels = &px, .width = 4, .height = 4, .stride = 4 };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var images: ImageCache = .init(testing.allocator, 1 << 20);
    defer images.deinit();
    var threads: Threads = .{};
    defer threads.deinit(testing.allocator);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    const cmds = [_]DrawList.Command{.{ .image = .{ .bounds = .{ .x = 1, .y = 1, .w = 1, .h = 1 }, .pixel_width = 1, .pixel_height = 1, .pixels = &src } }};
    try renderThreaded(failing.allocator(), &cmds, &b, .{ .x0 = 0, .y0 = 0, .x1 = 4, .y1 = 4 }, &r, &glyphs, &images, &threads);
    try testing.expectEqual(0xff336699, px[5]);
}

test "a glyph with a NaN position or an enormous size draws nothing; the rest of the frame draws" {
    testing.log_level = .err; // its warnings are expected (#606)
    const nan = std.math.nan(f32);
    const px = try draw(&.{
        .{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = nan, .y = 5, .color = white } },
        .{ .glyph = .{ .font = 0, .id = 1, .size = 1e7, .x = 0, .y = 5, .color = white } },
        .{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = 3, .y = 5, .color = white } },
    });
    try testing.expectEqual(0xffffffff, at(px, 3, 4));
}

test "glyph lands on the pen and baseline" {
    // Test font glyph 1: a 100-unit square, units per em 1000; at 10 px
    // it fills the one pixel above the baseline, right of the pen.
    const px = try draw(&.{.{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = 3, .y = 5, .color = white } }});
    try testing.expectEqual(0xffffffff, at(px, 3, 4));
    var lit: usize = 0;
    for (px) |p| lit += @intFromBool(p != black);
    try testing.expectEqual(1, lit);
}

test "glyphs far outside the clip aren't looked up; those near its edge draw clipped" {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var t: TestFont = .{};
    defer t.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    var px: [W * W]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
    const cmds = [_]DrawList.Command{
        .{ .push_clip = .{ .x = 2, .y = 2, .w = 4, .h = 4 } },
        .{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = 3, .y = 5, .color = white } },
        .{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = 3, .y = 500, .color = white } },
        .{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = -400, .y = 5, .color = white } },
        .pop_clip,
    };
    try render(testing.allocator, &cmds, &b, &r, &cache);
    try testing.expectEqual(1, cache.hits + cache.misses);
    try testing.expectEqual(0xffffffff, at(px, 3, 4));
}

test "a glyph whose stored box is wrong still draws where its outline reaches the clip" {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var pixels: [2][W * W]u32 = undefined;
    for (0..2) |k| {
        var t: TestFont = .{};
        defer t.deinit();
        const bytes = try t.build(false);
        if (k == 1) { // the glyf header's box zeroed, as bad tooling leaves it
            const f = try Font.parse(bytes);
            const box = f.glyphBox(1).?;
            var want: [8]u8 = undefined;
            for ([_]i16{ box.x_min, box.y_min, box.x_max, box.y_max }, 0..) |v, j| std.mem.writeInt(i16, want[2 * j ..][0..2], v, .big);
            const glyf = f.tables.glyf.?;
            const at_ = @intFromPtr(glyf.ptr) - @intFromPtr(bytes.ptr) + std.mem.indexOf(u8, glyf, &want).?;
            @memset(bytes[at_ .. at_ + 8], 0);
        }
        var cache = GlyphCache.init(testing.allocator, 1 << 20);
        defer cache.deinit();
        _ = try cache.addFont(try Font.parse(bytes));
        pixels[k] = @splat(black);
        var b: Bitmap = .{ .pixels = &pixels[k], .width = W, .height = W, .stride = W };
        const cmds = [_]DrawList.Command{
            .{ .push_clip = .{ .x = 2, .y = 2, .w = 4, .h = 4 } },
            .{ .glyph = .{ .font = 0, .id = 1, .size = 100, .x = -2, .y = 5, .color = white } }, // ink 10 px wide
            .pop_clip,
        };
        try render(testing.allocator, &cmds, &b, &r, &cache);
    }
    try testing.expect(std.mem.indexOfNone(u32, &pixels[0], &.{black}) != null);
    try testing.expectEqualSlices(u32, &pixels[0], &pixels[1]);
}

test "a mask partly off the bitmap draws its inside part, as pixel by pixel" {
    const mask = [_]u8{ 255, 128, 0, 64, 255, 255, 32, 0, 200, 10, 20, 30 }; // 4 × 3
    for ([_][2]i32{ .{ -2, -1 }, .{ 6, 6 }, .{ 0, 0 }, .{ -10, 0 }, .{ 3, -2 } }) |at_| {
        var a: [8 * 8]u32 = @splat(0xff102030);
        var b: [8 * 8]u32 = @splat(0xff102030);
        var ba: Bitmap = .{ .pixels = &a, .width = 8, .height = 8, .stride = 8 };
        var bb: Bitmap = .{ .pixels = &b, .width = 8, .height = 8, .stride = 8 };
        ba.blendMask(at_[0], at_[1], 4, 3, &mask, .hex(0xc0ffee));
        for (0..3) |my| for (0..4) |mx| {
            const cov = mask[my * 4 + mx];
            if (cov != 0) bb.blend(at_[0] + @as(i32, @intCast(mx)), at_[1] + @as(i32, @intCast(my)), .hex(0xc0ffee), cov);
        };
        try testing.expectEqualSlices(u32, &b, &a);
    }
}

test "golden: one of every command" {
    const w = 48;
    const h = 32;
    var px: [w * h]u32 = @splat(0xff1e1e2e);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    const checker = [_]u32{ 0xffffffff, 0x80000080, 0x80000080, 0xffffffff };
    try drawInto(&b, &.{
        .{ .rect = .{ .bounds = .{ .x = 2, .y = 2, .w = 12, .h = 8 }, .color = Color.hex(0x89b4fa) } },
        .{ .rect = .{ .bounds = .{ .x = 16.5, .y = 2.25, .w = 13, .h = 9.5 }, .color = Color.hex(0xa6e3a1), .radius = .all(4) } },
        .{ .rect = .{ .bounds = .{ .x = 10, .y = 6, .w = 12, .h = 8 }, .color = Color.hexa(0xf38ba880) } },
        .{ .border = .{ .bounds = .{ .x = 32, .y = 2, .w = 14, .h = 12 }, .color = Color.hex(0xf9e2af), .width = 1.5, .radius = .all(3) } },
        .{ .line = .{ .from = .{ .x = 2, .y = 30 }, .to = .{ .x = 22, .y = 16 }, .width = 1.25, .color = Color.hex(0xcdd6f4) } },
        .{ .push_clip = .{ .x = 26, .y = 18, .w = 8, .h = 8 } },
        .{ .rect = .{ .bounds = .{ .x = 22, .y = 14, .w = 16, .h = 16 }, .color = Color.hex(0xfab387), .radius = .all(8) } },
        .pop_clip,
        .{ .image = .{ .bounds = .{ .x = 36, .y = 18, .w = 2, .h = 2 }, .pixel_width = 2, .pixel_height = 2, .pixels = &checker } },
        .{ .glyph = .{ .font = 0, .id = 2, .size = 20, .x = 38.3, .y = 30, .color = Color.hex(0xffffff) } },
        .{ .glyph = .{ .font = 0, .id = 6, .size = 40, .x = 41.6, .y = 30, .color = Color.hex(0xcba6f7) } },
    });
    try golden.expectMatches(b, "software_every_command");
}

test "corners round on their own" {
    const sq: DrawList.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    const px = try draw(&.{.{ .rect = .{ .bounds = sq, .color = white, .radius = .{ .top_left = 4, .top_right = 4 } } }});
    try testing.expect(at(px, 0, 0) & 0xff < 0x40); // rounded away
    try testing.expect(at(px, 7, 0) & 0xff < 0x40);
    try testing.expectEqual(0xffffffff, at(px, 0, 7)); // square
    try testing.expectEqual(0xffffffff, at(px, 7, 7));
    const ring = try draw(&.{.{ .border = .{ .bounds = sq, .color = white, .width = 1, .radius = .{ .bottom_right = 4 } } }});
    try testing.expectEqual(0xffffffff, at(ring, 0, 0));
    try testing.expect(at(ring, 7, 7) & 0xff < 0x40);
    try testing.expectEqual(black, at(ring, 3, 3)); // the hole
}

test "radii too big for their sides shrink together, keeping their ratio" {
    const sq: DrawList.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    // 12 + 4 along an 8 px side: both halve (CSS backgrounds 5.5).
    const big = try draw(&.{.{ .rect = .{ .bounds = sq, .color = white, .radius = .{ .top_left = 12, .top_right = 4 } } }});
    const fit = try draw(&.{.{ .rect = .{ .bounds = sq, .color = white, .radius = .{ .top_left = 6, .top_right = 2 } } }});
    try testing.expectEqualSlices(u32, &fit, &big);
    try testing.expectEqualSlices(u32, &(try draw(&.{.{ .rect = .{ .bounds = sq, .color = white, .radius = .all(4) } }})), &(try draw(&.{.{ .rect = .{ .bounds = sq, .color = white, .radius = .all(40) } }})));
}

/// Draws `cmds` on a 64 × 64 black bitmap; returns its pixels.
fn draw64(cmds: []const DrawList.Command) ![64 * 64]u32 {
    var px: [64 * 64]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    try drawInto(&b, cmds);
    return px;
}

/// The green channel (white drawn on black: how covered).
fn level(px: [64 * 64]u32, x: usize, y: usize) u8 {
    return @truncate(px[y * 64 + x] >> 8);
}

const shadow_box: DrawList.Rect = .{ .x = 16, .y = 16, .w = 32, .h = 32 };

test "a shadow is solid inside, fades across its edge, and is gone past three sigma" {
    const px = try draw64(&.{.{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 8 } }}); // sigma 4
    try testing.expect(level(px, 32, 32) >= 0xfc);
    // Half covered at the edge: 0.5 in linear light, ~0xbc in sRGB.
    try testing.expect(level(px, 16, 32) > 0x90 and level(px, 16, 32) < 0xe0);
    try testing.expect(level(px, 10, 32) < level(px, 14, 32));
    try testing.expect(level(px, 14, 32) < level(px, 18, 32));
    try testing.expectEqual(black, px[32 * 64 + 3]); // 13 px out: past 3 sigma
    // Mirror images on both sides (pixel x and 63 - x).
    for (0..64) |x| try testing.expect(@abs(@as(i16, level(px, x, 32)) - level(px, 63 - x, 32)) <= 1);
}

test "rounded shadows fade at the corners" {
    const px = try draw64(&.{.{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 2, .radius = .all(12) } }});
    try testing.expect(level(px, 32, 17) > 0xe0); // along the edge
    try testing.expect(level(px, 17, 17) < 0x40); // rounded away
}

test "a shadow without blur is its rect, grown by the spread" {
    const shadow = try draw(&.{.{ .shadow = .{ .bounds = .{ .x = 2, .y = 2, .w = 4, .h = 4 }, .color = white, .blur = 0, .spread = 1, .radius = .all(1) } }});
    const rect = try draw(&.{.{ .rect = .{ .bounds = .{ .x = 1, .y = 1, .w = 6, .h = 6 }, .color = white, .radius = .all(2) } }});
    try testing.expectEqualSlices(u32, &rect, &shadow);
}

test "golden: shadows and per-corner radii" {
    const w = 64;
    const h = 40;
    var px: [w * h]u32 = @splat(0xffeff1f5);
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    try drawInto(&b, &.{
        // A card: its shadow 2 px down, then the card.
        .{ .shadow = .{ .bounds = .{ .x = 6, .y = 8, .w = 24, .h = 20 }, .color = Color.hexa(0x00000060), .blur = 8, .radius = .all(4) } },
        .{ .rect = .{ .bounds = .{ .x = 6, .y = 6, .w = 24, .h = 20 }, .color = Color.hex(0xffffff), .radius = .all(4) } },
        // A tab: only its top corners round, sitting on a bar.
        .{ .rect = .{ .bounds = .{ .x = 34, .y = 30, .w = 28, .h = 8 }, .color = Color.hex(0x7287fd) } },
        .{ .rect = .{ .bounds = .{ .x = 38, .y = 18, .w = 18, .h = 12 }, .color = Color.hex(0x7287fd), .radius = .{ .top_left = 5, .top_right = 5 } } },
        .{ .border = .{ .bounds = .{ .x = 36, .y = 2, .w = 24, .h = 12 }, .color = Color.hex(0x4c4f69), .width = 1.5, .radius = .{ .top_left = 6, .bottom_right = 6 } } },
    });
    try golden.expectMatches(b, "software_shadows_corners");
}

const gray_ramp = [_]u32{ 0xff000000, 0xffffffff }; // black, white

/// The green channel of pixel (x, y) in an 8-wide test bitmap.
fn green(px: [W * W]u32, x: usize, y: usize) u8 {
    return @truncate(at(px, x, y) >> 8);
}

test "images scale: nearest repeats pixels, linear blends between them" {
    const big = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 2 }, .pixel_width = 2, .pixel_height = 1, .pixels = &gray_ramp, .filter = .nearest } }});
    try testing.expectEqualStrings(
        "..##....\n" ++
            "..##....\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(big),
    );
    // Sample points 0, 0.25, 0.75 and 1 of the way from black to white
    // (edges clamp), mixed in linear light.
    const smooth = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 1 }, .pixel_width = 2, .pixel_height = 1, .pixels = &gray_ramp } }});
    try testing.expectEqual(0x00, green(smooth, 0, 0));
    try testing.expectEqual(lightFraction(0.25), green(smooth, 1, 0));
    try testing.expectEqual(lightFraction(0.75), green(smooth, 2, 0));
    try testing.expectEqual(0xff, green(smooth, 3, 0));
}

test "images shrink, and draw only the pixels whose centers they cover" {
    const four = [_]u32{ 0xffffffff, 0xff000000, 0xff000000, 0xffffffff };
    // 4 × 1 into 2 × 1: each pixel half white, half black, in light.
    const half = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .pixel_width = 4, .pixel_height = 1, .pixels = &four } }});
    try testing.expectEqual(lightFraction(0.5), green(half, 0, 0));
    try testing.expectEqual(lightFraction(0.5), green(half, 1, 0));
    // A rect from 1.6 to 4.4 covers the centers of pixels 2 and 3 only.
    const white_px = [_]u32{0xffffffff};
    const frac = try draw(&.{.{ .image = .{ .bounds = .{ .x = 1.6, .y = 0, .w = 2.8, .h = 1 }, .pixel_width = 1, .pixel_height = 1, .pixels = &white_px } }});
    try testing.expectEqualStrings("..##....", rows(frac)[0..8]);
    // Empty images draw nothing.
    const none = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .pixel_width = 0, .pixel_height = 0, .pixels = &.{} } }});
    try testing.expectEqual(black, at(none, 0, 0));
}

/// The sRGB value of white light at `fraction` of full.
fn lightFraction(fraction: f32) u8 {
    return srgb.encode(@intFromFloat(@round(fraction * @as(f32, @floatFromInt(srgb.linear_max)))));
}

test "a 4× shrink averages every source pixel, in linear light; transparent ones add no color" {
    const w_ = 0xffffffff;
    const b_ = 0xff000000;
    // Each half has one white pixel of four, where sampling points would
    // land on the black ones.
    const row = [_]u32{ w_, b_, b_, b_, b_, b_, b_, w_ };
    const quarter = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .pixel_width = 8, .pixel_height = 1, .pixels = &row } }});
    try testing.expectEqual(lightFraction(0.25), green(quarter, 0, 0));
    try testing.expectEqual(lightFraction(0.25), green(quarter, 1, 0));
    // Both ways: 8 × 8 into 2 × 2, one white pixel of sixteen.
    var block: [64]u32 = @splat(b_);
    block[0] = w_;
    block[63] = w_;
    const square = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .pixel_width = 8, .pixel_height = 8, .pixels = &block } }});
    try testing.expectEqual(lightFraction(1.0 / 16.0), green(square, 0, 0));
    try testing.expectEqual(lightFraction(1.0 / 16.0), green(square, 1, 1));
    try testing.expectEqual(black, at(square, 1, 0));
    // Half white, half transparent: white at half alpha over black.
    const holes = [_]u32{ w_, 0, w_, 0, 0, w_, 0, w_ };
    const thin = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 1 }, .pixel_width = 8, .pixel_height = 1, .pixels = &holes } }});
    try testing.expectEqual(lightFraction(0.5), green(thin, 0, 0));
}

test "shrunk one way and stretched the other: averaged across, smooth along" {
    // 16 × 2, rows uniform, into 2 × 8: x shrinks 8×, y stretches 4×.
    // Rows uniform, the x average is the row's pixel: the same as the
    // 2 × 2 image stretched both ways.
    var wide: [32]u32 = undefined;
    @memset(wide[0..16], 0xff000000);
    @memset(wide[16..], 0xffffffff);
    const small = [_]u32{ 0xff000000, 0xff000000, 0xffffffff, 0xffffffff };
    const a = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 8 }, .pixel_width = 16, .pixel_height = 2, .pixels = &wide } }});
    const b = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 8 }, .pixel_width = 2, .pixel_height = 2, .pixels = &small } }});
    try testing.expectEqualSlices(u32, &b, &a);
    try testing.expect(green(a, 0, 2) > 0 and green(a, 0, 2) < 0xff); // smooth, not a step
}

test "a huge shrink keeps its color: sums don't lose precision" {
    const n = 2048;
    const big = try testing.allocator.alloc(u32, n * n);
    defer testing.allocator.free(big);
    @memset(big, 0xff808080);
    const px = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .pixel_width = n, .pixel_height = n, .pixels = big } }});
    try testing.expectEqual(0xff808080, at(px, 0, 0));
}

test "rendering an area leaves the pixels outside it alone" {
    var px: [W * W]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const all: DrawList.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    try renderArea(testing.allocator, &.{
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 6, .h = 8 } },
        .{ .rect = .{ .bounds = all, .color = white } },
        .pop_clip,
    }, &b, .{ .x0 = 2, .y0 = 1, .x1 = 8, .y1 = 3 }, &r, &cache);
    try testing.expectEqualStrings(
        "........\n" ++
            "..####..\n" ++
            "..####..\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n" ++
            "........\n",
        &rows(px),
    );
}

test "infinite and NaN radii stay finite: a pill, and square corners" {
    const sq: DrawList.Rect = .{ .x = 0, .y = 0, .w = 6, .h = 4 };
    const pill = fitRadii(sq, .all(std.math.inf(f32)));
    try testing.expectEqual(DrawList.Radii.all(2), pill);
    try testing.expectEqual(DrawList.Radii{}, fitRadii(sq, .all(std.math.nan(f32))));
}

test "a border's inner corners follow its fitted outer ones" {
    // 12 + 4 along 8 px fit to 6 + 2; 1 px in, 5 + 1 (as CSS).
    const r = innerRadii(.{ .x = 0, .y = 0, .w = 8, .h = 8 }, .{ .top_left = 12, .top_right = 4 }, 1);
    try testing.expectEqual(DrawList.Radii{ .top_left = 5, .top_right = 1 }, r);
}

test "erf is within 5e-4 everywhere" {
    // Reference values of the error function.
    const cases = [_][2]f32{ .{ 0.1, 0.1124629 }, .{ 0.3, 0.3286268 }, .{ 0.5, 0.5204999 }, .{ 0.8, 0.7421010 }, .{ 1, 0.8427008 }, .{ 1.5, 0.9661051 }, .{ 2, 0.9953223 }, .{ 3, 0.9999779 } };
    for (cases) |c| {
        try testing.expectApproxEqAbs(c[1], erf(c[0]), 5e-4);
        try testing.expectApproxEqAbs(-c[1], erf(-c[0]), 5e-4);
    }
}

test "a shadow follows corners bigger than half its box, each on its own" {
    // A quarter disc: the top-left corner is the whole 40 px box.
    const px = try draw64(&.{.{ .shadow = .{ .bounds = .{ .x = 12, .y = 12, .w = 40, .h = 40 }, .color = white, .blur = 1, .radius = .{ .top_left = 40 } } }});
    try testing.expect(level(px, 32, 12) < 0x20); // top edge, middle: outside the disc
    try testing.expect(level(px, 13, 32) < 0x20); // left edge, middle: outside too
    try testing.expect(level(px, 50, 13) > 0xe0); // the square corners stay
    try testing.expect(level(px, 50, 50) > 0xe0);
    try testing.expect(level(px, 13, 50) > 0xe0);
    try testing.expect(level(px, 40, 30) > 0xe0); // inside the disc
}

test "no command changes a pixel outside its damage bounds" {
    var cache = GlyphCache.init(testing.allocator, 4 << 20);
    defer cache.deinit();
    const bundled = @import("../font/bundled.zig");
    const mono = try cache.addFont(try Font.parse(bundled.mono));
    const sans = try cache.addFont(try Font.parse(bundled.sans));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    const img = [_]u32{ 0xffffffff, 0xff808080, 0xff404040, 0xffffffff };

    var cmds: std.ArrayList(DrawList.Command) = .empty;
    defer cmds.deinit(testing.allocator);
    const wht = Color.hex(0xffffff);
    try cmds.appendSlice(testing.allocator, &.{
        .{ .rect = .{ .bounds = .{ .x = 10.3, .y = 20.7, .w = 30.2, .h = 9.1 }, .color = wht, .radius = .all(3) } },
        .{ .border = .{ .bounds = .{ .x = 10.5, .y = 20.5, .w = 30, .h = 30 }, .color = wht, .width = 2.5, .radius = .{ .top_left = 9 } } },
        .{ .line = .{ .from = .{ .x = 12.2, .y = 90.6 }, .to = .{ .x = 70.4, .y = 31.1 }, .width = 3.3, .color = wht } },
        .{ .shadow = .{ .bounds = .{ .x = 40, .y = 40, .w = 30, .h = 20 }, .color = wht, .blur = 9, .spread = -3, .radius = .all(6) } },
        .{ .shadow = .{ .bounds = .{ .x = 40.5, .y = 40.5, .w = 30, .h = 20 }, .color = wht, .blur = 0, .spread = 2.5 } },
        .{ .image = .{ .bounds = .{ .x = 30.4, .y = 50.6, .w = 17.3, .h = 9.2 }, .pixel_width = 2, .pixel_height = 2, .pixels = &img } },
    });
    // Glyphs that reach far from their pen: combining marks to the left
    // (U+0336 in JetBrains Mono, U+0488 in Inter), tall and deep ones.
    for ([_]struct { font: u16, cp: u21 }{
        .{ .font = mono, .cp = 0x336 }, .{ .font = mono, .cp = 0x30f }, .{ .font = mono, .cp = 'g' },
        .{ .font = mono, .cp = 0xc5 },  .{ .font = mono, .cp = 'W' },   .{ .font = sans, .cp = 0x488 },
        .{ .font = sans, .cp = 0x489 }, .{ .font = sans, .cp = 'j' },   .{ .font = sans, .cp = 0x1ec4 },
    }) |g| for ([_]f32{ 14, 31.3 }) |size| {
        const id = cache.fonts.items[g.font].glyphIndex(g.cp);
        try testing.expect(id != 0);
        for ([_]DrawList.FontStyle{ .{}, .{ .bold = true }, .{ .italic = true }, .{ .bold = true, .italic = true } }) |synthetic| {
            try cmds.append(testing.allocator, .{ .glyph = .{ .font = g.font, .id = id, .size = size, .x = 60.37, .y = 70.2, .color = wht, .synthetic = synthetic } });
        }
    };

    for (cmds.items) |cmd| {
        var px: [128 * 128]u32 = @splat(black);
        var b: Bitmap = .{ .pixels = &px, .width = 128, .height = 128, .stride = 128 };
        try render(testing.allocator, &.{cmd}, &b, &r, &cache);
        const area = damage.bounds(cmd, cache.fonts.items).?;
        for (0..128) |y| for (0..128) |x| {
            const ix: i32 = @intCast(x);
            const iy: i32 = @intCast(y);
            const inside = ix >= area.x0 and ix < area.x1 and iy >= area.y0 and iy < area.y1;
            if (!inside and px[y * 128 + x] != black) {
                std.debug.print("{t} drew at ({d}, {d}) outside {any}\n", .{ cmd, x, y, area });
                return error.TestUnexpectedResult;
            }
        };
        // Under a clip with fractional edges: what `diff` damages for a
        // list holding it covers every pixel it changes, the clip's
        // partly covered edges included.
        var px2: [128 * 128]u32 = @splat(black);
        var b2: Bitmap = .{ .pixels = &px2, .width = 128, .height = 128, .stride = 128 };
        const clipped = [_]DrawList.Command{ .{ .push_clip = .{ .x = 20.6, .y = 30.3, .w = 35.5, .h = 40.2 } }, cmd, .pop_clip };
        try render(testing.allocator, &clipped, &b2, &r, &cache);
        const region = damage.diff(&.{}, &clipped, .{ .x0 = 0, .y0 = 0, .x1 = 128, .y1 = 128 }, cache.fonts.items);
        for (0..128) |y| for (0..128) |x| {
            if (px2[y * 128 + x] == black) continue;
            const ix: i32 = @intCast(x);
            const iy: i32 = @intCast(y);
            const inside = if (region) |reg| for (reg.slice()) |a| {
                if (ix >= a.x0 and ix < a.x1 and iy >= a.y0 and iy < a.y1) break true;
            } else false else false;
            if (!inside) {
                std.debug.print("{t} under a fractional clip drew at ({d}, {d}) outside its damage\n", .{ cmd, x, y });
                return error.TestUnexpectedResult;
            }
        };
    }
}

test "a huge rounded rect far off the canvas, its radii past i32, draws nothing and never panics" {
    const huge: DrawList.Rect = .{ .x = -1e10, .y = -1e10, .w = 1e10, .h = 1e10 };
    const px = try draw(&.{
        .{ .rect = .{ .bounds = huge, .color = white, .radius = .all(3e9) } },
        .{ .border = .{ .bounds = huge, .color = white, .radius = .all(3e9), .width = 2 } },
    });
    for (px) |p| try testing.expect(p != 0xffffffff);
}

test "a rounded rect reaching from far off the canvas: its straight band stops at the corner" {
    const tint = Color.hexa(0xffffff80);
    const far = try draw64(&.{.{ .rect = .{ .bounds = .{ .x = -33554432, .y = 0, .w = 33554432 + 64, .h = 64 }, .color = tint, .radius = .all(1) } }});
    const near = try draw64(&.{.{ .rect = .{ .bounds = .{ .x = -64, .y = 0, .w = 128, .h = 64 }, .color = tint, .radius = .all(1) } }});
    try testing.expectEqual(near[63], far[63]);
    try testing.expectEqual(near[62], far[62]);
}

test "a filled path square draws as the same rect would" {
    const sq = [_]path.Segment{ .{ .move = .{ .x = 1, .y = 1 } }, .{ .line = .{ .x = 6.5, .y = 1 } }, .{ .line = .{ .x = 6.5, .y = 5 } }, .{ .line = .{ .x = 1, .y = 5 } }, .close };
    const a = try draw(&.{.{ .path = .{ .segments = &sq, .paint = .{ .solid = white } } }});
    const b = try draw(&.{.{ .rect = .{ .bounds = .{ .x = 1, .y = 1, .w = 5.5, .h = 4 }, .color = white } }});
    try testing.expectEqualSlices(u32, &b, &a);
}

test "paths: even-odd holes, strokes, transforms" {
    var b: path.Builder = .init(testing.allocator);
    defer b.deinit();
    try b.rect(.{ .x = 0, .y = 0, .w = 8, .h = 8 });
    try b.rect(.{ .x = 2, .y = 2, .w = 4, .h = 4 });
    const holed = try draw(&.{.{ .path = .{ .segments = b.segments.items, .paint = .{ .solid = white }, .rule = .even_odd } }});
    try testing.expectEqual(0xffffffff, at(holed, 1, 1));
    try testing.expectEqual(black, at(holed, 3, 3));
    const line = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 2 } }, .{ .line = .{ .x = 4, .y = 2 } } };
    // Twice the size: a stroke 2 wide from x 0 to 8, rows 3 and 4.
    const stroked = try draw(&.{.{ .path = .{ .segments = &line, .paint = .{ .solid = white }, .stroke = .{ .width = 1 }, .transform = .scaling(2, 2) } }});
    try testing.expectEqualStrings(
        \\........
        \\........
        \\........
        \\########
        \\########
        \\........
        \\........
        \\........
        \\
    , &rows(stroked));
}

test "paths painted with a gradient: one color at each end, mixed between" {
    const sq = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 8, .y = 0 } }, .{ .line = .{ .x = 8, .y = 8 } }, .{ .line = .{ .x = 0, .y = 8 } }, .close };
    const stops = [_]path.Stop{ .{ .offset = 0, .color = Color.hex(0xff0000) }, .{ .offset = 1, .color = Color.hex(0x0000ff) } };
    const px = try draw(&.{.{ .path = .{ .segments = &sq, .paint = .{ .linear = .{ .from = .{ .x = 0.5, .y = 0 }, .to = .{ .x = 7.5, .y = 0 }, .gradient = .{ .stops = &stops } } } } }});
    try testing.expectEqual(0xffff0000, at(px, 0, 4));
    try testing.expectEqual(0xff0000ff, at(px, 7, 4));
    const mid = at(px, 4, 4);
    try testing.expect(mid & 0xff > 0 and (mid >> 16) & 0xff > 0);
}

test "paths keep within the clip" {
    const sq = [_]path.Segment{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 8, .y = 0 } }, .{ .line = .{ .x = 8, .y = 8 } }, .{ .line = .{ .x = 0, .y = 8 } }, .close };
    const px = try draw(&.{
        .{ .push_clip = .{ .x = 2, .y = 2, .w = 2, .h = 2 } },
        .{ .path = .{ .segments = &sq, .paint = .{ .solid = white } } },
        .pop_clip,
    });
    try testing.expectEqual(0xffffffff, at(px, 2, 2));
    try testing.expectEqual(black, at(px, 1, 1));
    try testing.expectEqual(black, at(px, 4, 4));
}

test "random paths render without a panic (fuzz)" {
    testing.log_level = .err; // its warnings are expected (#606)
    var prng = std.Random.DefaultPrng.init(0x2370);
    const rnd = prng.random();
    var segs: [12]path.Segment = undefined;
    for (0..500) |_| {
        const v = struct {
            fn f(r: std.Random) f32 {
                return switch (r.uintLessThan(u8, 12)) {
                    0 => std.math.nan(f32),
                    1 => 1e30,
                    2 => -1e9,
                    else => r.float(f32) * 24 - 8,
                };
            }
        }.f;
        const n = rnd.uintLessThan(usize, segs.len);
        for (segs[0..n]) |*s| s.* = switch (rnd.uintLessThan(u8, 4)) {
            0 => .{ .move = .{ .x = v(rnd), .y = v(rnd) } },
            1 => .{ .line = .{ .x = v(rnd), .y = v(rnd) } },
            2 => .{ .cubic = .{ .c1 = .{ .x = v(rnd), .y = v(rnd) }, .c2 = .{ .x = v(rnd), .y = v(rnd) }, .to = .{ .x = v(rnd), .y = v(rnd) } } },
            else => .close,
        };
        const stops = [_]path.Stop{ .{ .offset = rnd.float(f32), .color = white }, .{ .offset = rnd.float(f32), .color = Color.hex(0x00ff00) } };
        const paint: path.Paint = switch (rnd.uintLessThan(u8, 3)) {
            0 => .{ .solid = white },
            1 => .{ .linear = .{ .from = .{ .x = v(rnd), .y = 0 }, .to = .{ .x = v(rnd), .y = 8 }, .gradient = .{ .stops = &stops, .spread = rnd.enumValue(path.Spread) } } },
            else => .{ .radial = .{ .center = .{ .x = 4, .y = 4 }, .radius = v(rnd), .focus = .{ .x = v(rnd), .y = v(rnd) }, .gradient = .{ .stops = &stops } } },
        };
        const stroke: ?path.Stroke = if (rnd.boolean()) null else .{ .width = v(rnd), .join = rnd.enumValue(path.Join), .cap = rnd.enumValue(path.Cap) };
        _ = try draw(&.{.{ .path = .{ .segments = segs[0..n], .paint = paint, .stroke = stroke, .rule = rnd.enumValue(path.FillRule), .transform = .{ .a = v(rnd), .d = v(rnd), .b = rnd.float(f32) } } }});
    }
}

test "a group at half opacity: shapes overlapping inside it don't add up" {
    const px = try draw(&.{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .opacity = 128 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 8 }, .color = white } },
        .{ .rect = .{ .bounds = .{ .x = 2, .y = 0, .w = 4, .h = 8 }, .color = white } },
        .pop_group,
    });
    const alone = try draw(&.{.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 6, .h = 8 }, .color = Color.hexa(0xffffff80) } }});
    try testing.expectEqualSlices(u32, &alone, &px);
}

test "a group clipped by a path shows what's inside through the path's coverage" {
    var b: path.Builder = .init(testing.allocator);
    defer b.deinit();
    try b.ellipse(.{ .x = 4, .y = 4 }, 3, 2.5);
    const circle: path.Path = .{ .segments = b.segments.items, .paint = .{ .solid = white } };
    const px = try draw(&.{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .clip = circle } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_group,
    });
    const direct = try draw(&.{.{ .path = circle }});
    try testing.expectEqualSlices(u32, &direct, &px);
    try testing.expectEqual(black, at(px, 0, 0));
}

test "a group clips like push_clip, and clips inside it work" {
    const px = try draw(&.{
        .{ .push_group = .{ .bounds = .{ .x = 1, .y = 1, .w = 6, .h = 6 } } },
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 4, .h = 4 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
        .pop_group,
    });
    const want = try draw(&.{
        .{ .push_clip = .{ .x = 1, .y = 1, .w = 3, .h = 3 } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } },
        .pop_clip,
    });
    try testing.expectEqualSlices(u32, &want, &px);
}

test "a mask: what it draws white shows the group, black hides it, gray halves it, a color by its luminance" {
    const full: DrawList.Command = .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = white } };
    const g: DrawList.Command = .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .mask = .luminance } };
    const half = try draw(&.{ g, .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 8 }, .color = white } }, .end_mask, full, .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 4, .h = 8 }, .color = white } }})), &half);
    const gray = try draw(&.{ g, .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = .hex(0x808080) } }, .end_mask, full, .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = .hexa(0xffffff80) } }})), &gray);
    // Red's luminance: 0.2125 × 255 = 54.
    const red = try draw(&.{ g, .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = .hex(0xff0000) } }, .end_mask, full, .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = .hexa(0xffffff36) } }})), &red);
    // Nothing drawn in the mask: nothing shows.
    const none = try draw(&.{ g, .end_mask, full, .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{})), &none);
}

fn whiteRect(x: f32, y: f32, w: f32, h: f32) DrawList.Command {
    return .{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = w, .h = h }, .color = white } };
}

fn filterGroup(steps: []const DrawList.FilterStep) DrawList.Command {
    return .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .filter = steps } };
}

test "filters: offset, flood composited into the source, merge, a drop shadow" {
    const moved = try draw(&.{ filterGroup(&.{.{ .op = .{ .offset = .{ .x = 2, .y = 1 } } }}), whiteRect(0, 0, 2, 2), .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{whiteRect(2, 1, 2, 2)})), &moved);
    const red: Color = .hex(0xff0000);
    const tinted = try draw(&.{ filterGroup(&.{ .{ .op = .{ .flood = red } }, .{ .in2 = .source, .op = .{ .composite = .in } } }), whiteRect(1, 1, 3, 2), .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{.{ .rect = .{ .bounds = .{ .x = 1, .y = 1, .w = 3, .h = 2 }, .color = red } }})), &tinted);
    // Outside the source: the flood alone.
    const outside = try draw(&.{ filterGroup(&.{ .{ .op = .{ .flood = red } }, .{ .in2 = .source, .op = .{ .composite = .out } } }), whiteRect(0, 0, 8, 4), .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{.{ .rect = .{ .bounds = .{ .x = 0, .y = 4, .w = 8, .h = 4 }, .color = red } }})), &outside);
    var merge: DrawList.FilterStep = .{ .op = .{ .merge = .{} } };
    merge.op.merge.inputs[0] = .{ .result = 0 };
    merge.op.merge.inputs[1] = .source;
    merge.op.merge.len = 2;
    const twice = try draw(&.{ filterGroup(&.{ .{ .in = .source, .op = .{ .offset = .{ .x = 4, .y = 0 } } }, merge }), whiteRect(0, 0, 2, 2), .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{ whiteRect(0, 0, 2, 2), whiteRect(4, 0, 2, 2) })), &twice);
    const shadow = try draw(&.{ filterGroup(&.{.{ .op = .{ .drop_shadow = .{ .dx = 2, .dy = 0, .x = 0, .y = 0, .color = red } } }}), whiteRect(0, 0, 3, 2), .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{ .{ .rect = .{ .bounds = .{ .x = 2, .y = 0, .w = 3, .h = 2 }, .color = red } }, whiteRect(0, 0, 3, 2) })), &shadow);
    // The source's alpha, black.
    const alpha = try draw(&.{ filterGroup(&.{ .{ .in = .source_alpha, .op = .{ .offset = .{ .x = 0, .y = 0 } } }, .{ .op = .{ .composite = .over }, .in2 = .{ .result = 0 } } }), .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = .hex(0xff0000) } }, .pop_group });
    try testing.expectEqualSlices(u32, &(try draw(&.{})), &alpha);
}

test "a blur: spread evenly both ways, nothing gained or lost, out to the filter region" {
    var big: [32 * 32]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &big, .width = 32, .height = 32, .stride = 32 };
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 2.5, .y = 2.5 } } }};
    try drawInto(&b, &.{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 32, .h = 32 }, .filter = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 14, .y = 14, .w = 4, .h = 4 }, .color = white } },
        .pop_group,
    });
    const px = struct {
        fn f(p: []const u32, x: usize, y: usize) u8 {
            return @truncate(p[y * 32 + x]);
        }
    }.f;
    // Symmetric about the square's middle, falling away from it.
    for (0..16) |i| {
        try testing.expectEqual(px(&big, i, 15), px(&big, 31 - i, 16));
        try testing.expectEqual(px(&big, 15, i), px(&big, 16, 31 - i));
    }
    try testing.expect(px(&big, 15, 15) < 255);
    try testing.expect(px(&big, 15, 15) > px(&big, 11, 15));
    try testing.expect(px(&big, 9, 15) > 0);
    try testing.expectEqual(0, px(&big, 0, 15));
}

test "a filtered group is filtered whole even when only part of it is drawn" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 3, .y = 1 } } }};
    const cmds = [_]DrawList.Command{
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 32, .h = 32 } },
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 32, .h = 32 }, .filter = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 4, .y = 4, .w = 8, .h = 24 }, .color = white } },
        .pop_group,
        .pop_clip,
    };
    var whole: [32 * 32]u32 = @splat(black);
    var a: Bitmap = .{ .pixels = &whole, .width = 32, .height = 32, .stride = 32 };
    try renderArea(testing.allocator, &cmds, &a, .{ .x0 = 0, .y0 = 0, .x1 = 32, .y1 = 32 }, &r, &glyphs);
    var part: [32 * 32]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &part, .width = 32, .height = 32, .stride = 32 };
    const area: damage.Area = .{ .x0 = 10, .y0 = 6, .x1 = 20, .y1 = 12 };
    try renderArea(testing.allocator, &cmds, &b, area, &r, &glyphs);
    for (0..32) |y| for (0..32) |x| {
        const in = x >= 10 and x < 20 and y >= 6 and y < 12;
        try testing.expectEqual(if (in) whole[y * 32 + x] else black, part[y * 32 + x]);
    };
}

test "a blend mode mixes a group with what's beneath; an alpha mask reads only alpha" {
    const al = testing.allocator;
    var px: [4]u32 = undefined;
    var b: Bitmap = .{ .pixels = &px, .width = 2, .height = 2, .stride = 2 };
    var r = try Rasterizer.init(al, 1, 1);
    defer r.deinit(al);
    var cache = GlyphCache.init(al, 1 << 16);
    defer cache.deinit();
    const back = [_]DrawList.Command{.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .color = .hex(0x808080) } }};
    // Multiply: white beneath gray keeps gray; a gray layer over gray
    // multiplies in sRGB values: 0x80 × 0x80 / 255 = 0x40.
    const cmds = back ++ [_]DrawList.Command{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .blend = .multiply } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .color = .hex(0x808080) } },
        .pop_group,
    };
    @memset(&px, 0xff000000);
    try render(al, &cmds, &b, &r, &cache);
    try testing.expectEqual(@as(u32, 0xff404040), px[0]);
    // Screen over the same: 1 − (1 − ½)² ≈ 0xc0.
    var screen = cmds;
    screen[1].push_group.blend = .screen;
    try render(al, &screen, &b, &r, &cache);
    try testing.expectEqual(@as(u32, 0xffc0c0c0), px[0]);
    // An alpha mask: a black mask at half alpha shows half the group
    // (a luminance one would show nothing).
    const masked = [_]DrawList.Command{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .mask = .alpha } },
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .color = .hexa(0x00000080) } },
        .end_mask,
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .color = .hex(0xffffff) } },
        .pop_group,
    };
    @memset(&px, 0xff000000);
    try render(al, &masked, &b, &r, &cache);
    const half = px[0] & 0xff;
    try testing.expect(half > 0x90 and half < 0xd0);
    var lum = masked;
    lum[0].push_group.mask = .luminance;
    @memset(&px, 0xff000000);
    try render(al, &lum, &b, &r, &cache);
    try testing.expectEqual(@as(u32, 0xff000000), px[0]);
}

test "masks and filters drawn on threads are the same as on one" {
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var pool: std.Io.Threaded = .init(testing.allocator, .{});
    defer pool.deinit();
    var threads: Threads = .{ .count = 4, .io = pool.io() };
    defer threads.deinit(testing.allocator);
    // Blurred further than a band is tall: a thread drawing only its
    // band's commands would miss what spills into it.
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 4, .y = 16 } } }};
    const cmds = [_]DrawList.Command{
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 300, .h = 300 }, .mask = .luminance } },
        .{ .rect = .{ .bounds = .{ .x = 20, .y = 30, .w = 200, .h = 100 }, .color = .hex(0xa0a0a0) } },
        .end_mask,
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 300, .h = 300 }, .color = .hex(0x3366cc) } },
        .pop_group,
        .{ .push_group = .{ .bounds = .{ .x = 10, .y = 100, .w = 280, .h = 190 }, .filter = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 50, .y = 180, .w = 100, .h = 3 }, .color = white } },
        .pop_group,
    };
    try expectThreadedSame(&cmds, 300, 300, .{ .x0 = 0, .y0 = 0, .x1 = 300, .y1 = 300 }, &glyphs, &threads);
    try expectThreadedSame(&cmds, 300, 300, .{ .x0 = 40, .y0 = 120, .x1 = 260, .y1 = 200 }, &glyphs, &threads);
}

test "groups and clips must nest" {
    const g: DrawList.Command = .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 } } };
    try testing.expectError(error.UnbalancedClip, draw(&.{.pop_group}));
    try testing.expectError(error.UnbalancedClip, draw(&.{g}));
    try testing.expectError(error.UnbalancedClip, draw(&.{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 1, .h = 1 } }, .pop_group }));
    try testing.expectError(error.UnbalancedClip, draw(&.{ g, .pop_clip }));
}

/// Test helper: a random scene of every command, clips, soft clips and
/// groups nested, drawn into a `w` × `h` canvas. Its slices are in `arena`.
fn randomScene(arena: std.mem.Allocator, rnd: std.Random, w: f32, h: f32) ![]DrawList.Command {
    var cmds: std.ArrayList(DrawList.Command) = .empty;
    var open: std.ArrayList(bool) = .empty; // true: a group
    const n = rnd.uintLessThan(usize, 40);
    const coord = struct {
        fn f(r: std.Random, most: f32) f32 {
            const v = r.float(f32) * (most + 16) - 8;
            return if (r.boolean()) @round(v) else v;
        }
    }.f;
    const tint = struct {
        fn f(r: std.Random) Color {
            return .{ .r = r.int(u8), .g = r.int(u8), .b = r.int(u8), .a = if (r.boolean()) 255 else r.int(u8) };
        }
    }.f;
    for (0..n) |_| {
        const rc: DrawList.Rect = .{ .x = coord(rnd, w), .y = coord(rnd, h), .w = coord(rnd, w) + 8, .h = coord(rnd, h) + 8 };
        const radius: DrawList.Radii = if (rnd.boolean()) .{} else .{ .top_left = rnd.float(f32) * 20, .top_right = rnd.float(f32) * 20, .bottom_right = rnd.float(f32) * 6, .bottom_left = rnd.float(f32) * 40 };
        switch (rnd.uintLessThan(u8, 12)) {
            0 => {
                try cmds.append(arena, .{ .push_clip = rc });
                try open.append(arena, false);
            },
            1 => {
                var clip: ?path.Path = null;
                if (rnd.boolean()) {
                    var b: path.Builder = .init(arena);
                    try b.ellipse(.{ .x = coord(rnd, w), .y = coord(rnd, h) }, rnd.float(f32) * w, rnd.float(f32) * h);
                    clip = .{ .segments = b.segments.items, .paint = .{ .solid = white } };
                }
                try cmds.append(arena, .{ .push_group = .{ .bounds = rc, .opacity = rnd.int(u8), .clip = clip } });
                try open.append(arena, true);
            },
            2 => if (open.pop()) |group| try cmds.append(arena, if (group) .pop_group else .pop_clip),
            3 => try cmds.append(arena, .{ .border = .{ .bounds = rc, .color = tint(rnd), .width = if (rnd.boolean()) 1 else rnd.float(f32) * 5, .radius = radius } }),
            4 => try cmds.append(arena, .{ .shadow = .{ .bounds = rc, .color = tint(rnd), .blur = if (rnd.boolean()) 0 else rnd.float(f32) * 12, .spread = rnd.float(f32) * 4 - 2, .radius = radius } }),
            5 => try cmds.append(arena, .{ .line = .{ .from = .{ .x = coord(rnd, w), .y = coord(rnd, h) }, .to = .{ .x = coord(rnd, w), .y = coord(rnd, h) }, .width = rnd.float(f32) * 4, .color = tint(rnd) } }),
            6 => {
                const iw = 1 + rnd.uintLessThan(usize, 12);
                const ih = 1 + rnd.uintLessThan(usize, 12);
                const px = try arena.alloc(u32, iw * ih);
                for (px) |*p| {
                    const a = rnd.int(u8);
                    p.* = @as(u32, a) << 24 | @as(u32, a / 2) << 16 | @as(u32, a / 3) << 8 | a;
                }
                const big: DrawList.Rect = if (rnd.boolean()) .{ .x = @round(rc.x), .y = @round(rc.y), .w = @floatFromInt(iw), .h = @floatFromInt(ih) } else rc;
                try cmds.append(arena, .{ .image = .{ .bounds = big, .pixel_width = iw, .pixel_height = ih, .pixels = px, .filter = rnd.enumValue(DrawList.Filter) } });
            },
            7 => {
                var b: path.Builder = .init(arena);
                try b.ellipse(.{ .x = coord(rnd, w), .y = coord(rnd, h) }, rnd.float(f32) * w, rnd.float(f32) * h);
                try b.rect(rc);
                const stops = try arena.dupe(path.Stop, &.{ .{ .offset = 0, .color = tint(rnd) }, .{ .offset = 1, .color = tint(rnd) } });
                const paint: path.Paint = if (rnd.boolean()) .{ .solid = tint(rnd) } else .{ .linear = .{ .from = .{ .x = 0, .y = 0 }, .to = .{ .x = w, .y = h }, .gradient = .{ .stops = stops } } };
                const stroke: ?path.Stroke = if (rnd.boolean()) null else .{ .width = rnd.float(f32) * 6 };
                try cmds.append(arena, .{ .path = .{ .segments = b.segments.items, .paint = paint, .stroke = stroke, .rule = rnd.enumValue(path.FillRule) } });
            },
            8 => try cmds.append(arena, .{ .glyph = .{ .font = 0, .id = 1 + rnd.uintLessThan(u16, 6), .size = 4 + rnd.float(f32) * 40, .x = coord(rnd, w), .y = coord(rnd, h), .color = tint(rnd) } }),
            else => try cmds.append(arena, .{ .rect = .{ .bounds = rc, .color = tint(rnd), .radius = radius } }),
        }
    }
    while (open.pop()) |group| try cmds.append(arena, if (group) .pop_group else .pop_clip);
    return cmds.items;
}

test "drawn in bands of rows, a frame is the same as drawn whole, pixel for pixel" {
    testing.log_level = .err; // its warnings are expected (#606)
    var prng: std.Random.DefaultPrng = .init(462);
    const rnd = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var t: TestFont = .{};
    defer t.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    const w = 83;
    const h = 71;
    var whole: [w * h]u32 = undefined;
    var banded: [w * h]u32 = undefined;
    for (0..400) |_| {
        _ = arena.reset(.retain_capacity);
        const cmds = try randomScene(arena.allocator(), rnd, w, h);
        const bg: u32 = if (rnd.boolean()) 0xff1e1e2e else 0;
        const area: damage.Area = if (rnd.boolean()) .{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h } else .{ .x0 = 3, .y0 = 5, .x1 = 70, .y1 = 66 };
        @memset(&whole, bg);
        @memset(&banded, bg);
        var a: Bitmap = .{ .pixels = &whole, .width = w, .height = h, .stride = w };
        var b: Bitmap = .{ .pixels = &banded, .width = w, .height = h, .stride = w };
        try renderArea(testing.allocator, cmds, &a, area, &r, &cache);
        const band: i32 = 1 + rnd.intRangeAtMost(i32, 0, 20);
        var y: i32 = 0;
        while (y < h) : (y += band) try drawRows(testing.allocator, cmds, &b, area, .{ .y0 = y, .y1 = y + band }, &r, .{ .cache = &cache }, &.{}, null);
        try testing.expectEqualSlices(u32, &whole, &banded);
    }
}

/// Test helper: draws `cmds` into two bitmaps, on one thread and on
/// `threads`, and checks they're the same. Drawn on threads three
/// times, so shrunk images are drawn averaged, put in an image cache and
/// found in it.
fn expectThreadedSame(cmds: []const DrawList.Command, w: i32, h: i32, area: damage.Area, cache: *GlyphCache, threads: *Threads) !void {
    var images: ImageCache = .init(testing.allocator, 1 << 20);
    defer images.deinit();
    for (0..3) |_| try expectCachedSame(cmds, w, h, area, cache, &images, threads);
}

/// Test helper: draws `cmds` into two bitmaps, on one thread, averaging,
/// and on `threads` with `images`, and checks they're the same.
fn expectCachedSame(cmds: []const DrawList.Command, w: i32, h: i32, area: damage.Area, cache: *GlyphCache, images: *ImageCache, threads: *Threads) !void {
    const n: usize = @intCast(w * h);
    const one = try testing.allocator.alloc(u32, n);
    defer testing.allocator.free(one);
    const many = try testing.allocator.alloc(u32, n);
    defer testing.allocator.free(many);
    @memset(one, 0xff1e1e2e);
    @memset(many, 0xff1e1e2e);
    var a: Bitmap = .{ .pixels = one, .width = w, .height = h, .stride = @intCast(w) };
    var b: Bitmap = .{ .pixels = many, .width = w, .height = h, .stride = @intCast(w) };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    try renderArea(testing.allocator, cmds, &a, area, &r, cache);
    try renderThreaded(testing.allocator, cmds, &b, area, &r, cache, images, threads);
    try testing.expectEqualSlices(u32, one, many);
}

/// Test image: `w` × `h` pixels of noise, some see-through.
fn noise(gpa: std.mem.Allocator, rnd: std.Random, w: usize, h: usize) ![]u32 {
    const px = try gpa.alloc(u32, w * h);
    for (px) |*p| {
        const a: u32 = if (rnd.boolean()) 255 else rnd.int(u8);
        var v = a << 24;
        for (0..3) |ch| v |= (rnd.int(u32) % (a + 1)) << @intCast(8 * ch);
        p.* = v;
    }
    return px;
}

test "a shrunk image drawn from the image cache is the same as averaged, moved by whole pixels too" {
    var prng: std.Random.DefaultPrng = .init(0x463);
    const rnd = prng.random();
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var images: ImageCache = .init(testing.allocator, 1 << 20);
    defer images.deinit();
    var threads: Threads = .{ .count = 1 };
    defer threads.deinit(testing.allocator);
    const px = try noise(testing.allocator, rnd, 64, 48);
    defer testing.allocator.free(px);
    const rects = [_]DrawList.Rect{
        .{ .x = 3, .y = 5, .w = 13, .h = 9 },
        .{ .x = 3.25, .y = 5.75, .w = 13.2, .h = 9.9 },
        .{ .x = -2.625, .y = 1.375, .w = 7.1, .h = 3.3 },
        .{ .x = 4.3, .y = 2.7, .w = 9.6, .h = 8.1 }, // fractions f32 can't hold: moved, they round anew
        .{ .x = 0.5, .y = 0.5, .w = 16, .h = 120 }, // narrower, taller: shrunk one way only
    };
    for (rects) |rc| for ([_]f32{ 0, 7, 11, -3 }) |move| {
        const moved: DrawList.Rect = .{ .x = rc.x + move, .y = rc.y + move, .w = rc.w, .h = rc.h };
        const cmds = [_]DrawList.Command{.{ .image = .{ .bounds = moved, .pixel_width = 64, .pixel_height = 48, .pixels = px } }};
        // The whole target, and an area cutting the image.
        try expectCachedSame(&cmds, 48, 48, .{ .x0 = 0, .y0 = 0, .x1 = 48, .y1 = 48 }, &glyphs, &images, &threads);
        try expectCachedSame(&cmds, 48, 48, .{ .x0 = 9, .y0 = 8, .x1 = 30, .y1 = 20 }, &glyphs, &images, &threads);
    };
    // One entry per rect: moves by whole pixels find it, unless they
    // change the fraction (4.3 + 7 isn't 11.3 in f32, by a bit).
    try testing.expect(images.count() > rects.len - 1 and images.count() <= rects.len + 3);
    try testing.expect(images.hits >= (rects.len - 1) * 6);
    try testing.expect(images.bytes > 0 and images.bytes <= images.budget);
}

test "a shrunk image drawn from the image cache on four threads is the same as on one, averaging" {
    var prng: std.Random.DefaultPrng = .init(0x4633);
    const rnd = prng.random();
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var images: ImageCache = .init(testing.allocator, 1 << 20);
    defer images.deinit();
    var threads: Threads = .{ .count = 4, .io = testing.io };
    defer threads.deinit(testing.allocator);
    const px = try noise(testing.allocator, rnd, 600, 450);
    defer testing.allocator.free(px);
    const cmds = [_]DrawList.Command{
        .{ .push_clip = .{ .x = 10.5, .y = 4.25, .w = 200, .h = 170 } },
        .{ .image = .{ .bounds = .{ .x = 4.4, .y = 2.6, .w = 150.3, .h = 112.5 }, .pixel_width = 600, .pixel_height = 450, .pixels = px } },
        .pop_clip,
        .{ .image = .{ .bounds = .{ .x = 160, .y = 100, .w = 75, .h = 56 }, .pixel_width = 600, .pixel_height = 450, .pixels = px } },
    };
    for (0..3) |_| {
        try expectCachedSame(&cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &glyphs, &images, &threads);
        try testing.expectEqual(6, threads.bands);
    }
    try testing.expectEqual(2, images.count());
    try testing.expectEqual(2, images.hits);
}

test "an image rebuilt in the same memory is averaged again, not drawn from the cache" {
    var prng: std.Random.DefaultPrng = .init(0x4634);
    const rnd = prng.random();
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var images: ImageCache = .init(testing.allocator, 1 << 20);
    defer images.deinit();
    var threads: Threads = .{ .count = 1 };
    defer threads.deinit(testing.allocator);
    const px = try noise(testing.allocator, rnd, 40, 40);
    defer testing.allocator.free(px);
    const cmds = [_]DrawList.Command{.{ .image = .{ .bounds = .{ .x = 1, .y = 1, .w = 10, .h = 10 }, .pixel_width = 40, .pixel_height = 40, .pixels = px } }};
    for (0..3) |_| try expectCachedSame(&cmds, 16, 16, .{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 16 }, &glyphs, &images, &threads);
    try testing.expectEqual(1, images.hits);
    px[123] ^= 0x00ffffff;
    try expectCachedSame(&cmds, 16, 16, .{ .x0 = 0, .y0 = 0, .x1 = 16, .y1 = 16 }, &glyphs, &images, &threads);
    try testing.expectEqual(1, images.hits);
}

test "an image cache too small for an image: averaged as before, the budget held" {
    var prng: std.Random.DefaultPrng = .init(0x4635);
    const rnd = prng.random();
    var glyphs = GlyphCache.init(testing.allocator, 1 << 20);
    defer glyphs.deinit();
    var images: ImageCache = .init(testing.allocator, 256);
    defer images.deinit();
    var threads: Threads = .{ .count = 1 };
    defer threads.deinit(testing.allocator);
    const px = try noise(testing.allocator, rnd, 80, 80);
    defer testing.allocator.free(px);
    const cmds = [_]DrawList.Command{
        .{ .image = .{ .bounds = .{ .x = 1, .y = 1, .w = 20, .h = 20 }, .pixel_width = 80, .pixel_height = 80, .pixels = px } },
        .{ .image = .{ .bounds = .{ .x = 0, .y = 30, .w = 1e30, .h = 2 }, .pixel_width = 80, .pixel_height = 80, .pixels = px } },
        .{ .image = .{ .bounds = .{ .x = 22, .y = 1, .w = 5, .h = 5 }, .pixel_width = 80, .pixel_height = 80, .pixels = px } },
    };
    for (0..3) |_| try expectCachedSame(&cmds, 32, 32, .{ .x0 = 0, .y0 = 0, .x1 = 32, .y1 = 32 }, &glyphs, &images, &threads);
    try testing.expect(images.bytes <= 256);
    try testing.expectEqual(1, images.hits); // the small one only
}

test "on four threads, a frame is drawn as on one, pixel for pixel" {
    testing.log_level = .err; // its warnings are expected (#606)
    var prng: std.Random.DefaultPrng = .init(0x462);
    const rnd = prng.random();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: TestFont = .{};
    defer t.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    var threads: Threads = .{ .count = 4, .io = testing.io };
    defer threads.deinit(testing.allocator);
    for (0..60) |_| {
        _ = arena.reset(.retain_capacity);
        const cmds = try randomScene(arena.allocator(), rnd, 256, 192);
        try expectThreadedSame(cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &cache, &threads);
        try testing.expectEqual(6, threads.bands); // as many as 48K pixels take
    }
}

test "a small area, or one thread asked for, is drawn on the caller's alone" {
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const cmds = [_]DrawList.Command{.{ .rect = .{ .bounds = .{ .x = 3.5, .y = 2, .w = 200, .h = 100 }, .color = Color.hexa(0x3584e480), .radius = .all(6) } }};
    var threads: Threads = .{ .count = 4, .io = testing.io };
    defer threads.deinit(testing.allocator);
    try expectThreadedSame(&cmds, 256, 192, .{ .x0 = 10, .y0 = 10, .x1 = 30, .y1 = 30 }, &cache, &threads);
    try testing.expectEqual(1, threads.bands);
    threads.count = 1;
    try expectThreadedSame(&cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &cache, &threads);
    try testing.expectEqual(1, threads.bands);
    // One per core by default: one core, one thread.
    threads.count = null;
    threads.cores = 1;
    try expectThreadedSame(&cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &cache, &threads);
    try testing.expectEqual(1, threads.bands);
}

test "without threads to be had (a single-threaded Io), the bands are drawn in turn, the same" {
    var single: std.Io.Threaded = .init_single_threaded;
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const cmds = [_]DrawList.Command{
        .{ .rect = .{ .bounds = .{ .x = 3.5, .y = 2, .w = 200, .h = 150 }, .color = Color.hexa(0x3584e480), .radius = .all(30) } },
        .{ .shadow = .{ .bounds = .{ .x = 40, .y = 40, .w = 100, .h = 100 }, .color = Color.hexa(0x00000080), .blur = 12 } },
    };
    var threads: Threads = .{ .count = 4, .io = single.io() };
    defer threads.deinit(testing.allocator);
    try expectThreadedSame(&cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &cache, &threads);
    try testing.expectEqual(6, threads.bands);
}

test "a glyph cache that fills up mid-frame: drawn on the caller's thread alone, the same" {
    testing.log_level = .err; // its warnings are expected (#606)
    var t: TestFont = .{};
    defer t.deinit();
    // Room for a glyph or two: the frame's glyphs clear it as they come.
    var cache = GlyphCache.init(testing.allocator, 600);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    var cmds: [24]DrawList.Command = undefined;
    for (&cmds, 0..) |*c, i| c.* = .{ .glyph = .{ .font = 0, .id = @intCast(1 + i % 6), .size = 20 + @as(f32, @floatFromInt(i)), .x = @floatFromInt(i * 10), .y = @floatFromInt(30 + i * 6), .color = white } };
    var threads: Threads = .{ .count = 4, .io = testing.io };
    defer threads.deinit(testing.allocator);
    try expectThreadedSame(&cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &cache, &threads);
    try testing.expect(cache.clears > 0 and cache.oversize == null);
    try testing.expectEqual(1, threads.bands);
    // A mask bigger than the whole budget is kept only until the next.
    cache.clear();
    cache.budget = 8;
    try expectThreadedSame(&cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &cache, &threads);
    try testing.expectEqual(1, threads.bands);
}

/// #567: three renders split into two bands drawn by two workers, the
/// one in `first[k]` starting render k (it takes both: no threads), so
/// which worker draws which band is the test's to choose. The
/// allocations they make.
fn bandsAllocations(first: [3]usize) !usize {
    var counting = std.testing.FailingAllocator.init(@import("../widgets/test_ui.zig").no_growth, .{});
    const gpa = counting.allocator();
    const px = try gpa.alloc(u32, 128 * 128);
    defer gpa.free(px);
    @memset(px, black);
    var b: Bitmap = .{ .pixels = px, .width = 128, .height = 128, .stride = 128 };
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    var circle: path.Builder = .init(gpa);
    defer circle.deinit();
    try circle.ellipse(.{ .x = 64, .y = 30 }, 50, 20);
    const cmds = [_]DrawList.Command{
        .{ .path = .{ .segments = circle.segments.items, .paint = .{ .solid = white } } }, // band 0 only
        .{ .rect = .{ .bounds = .{ .x = 2.5, .y = 66.5, .w = 120, .h = 60 }, .color = white, .radius = .all(30) } }, // band 1 only
    };
    var rs: [2]Rasterizer = .{ try Rasterizer.init(gpa, 1, 1), try Rasterizer.init(gpa, 1, 1) };
    defer for (&rs) |*r| r.deinit(gpa);
    for (first) |w| {
        var split: Split = .{
            .gpa = gpa,
            .cmds = &cmds,
            .target = &b,
            .area = .{ .x0 = 0, .y0 = 0, .x1 = 128, .y1 = 128 },
            .top = 0,
            .height = 128,
            .bands = 2,
            .glyphs = .{ .cache = &cache },
            .shrunk = &.{},
        };
        split.scratch[0] = &rs[0];
        split.scratch[1] = &rs[1];
        // Each band's commands, as `renderThreaded` gives them.
        const order = try binCommands(gpa, &split, &.{ null, null });
        defer gpa.free(order);
        split.order = order;
        var each: [2]Worker = .{ .{ .split = &split }, .{ .split = &split } };
        each[w].draw();
        each[1 - w].draw();
        for (split.results[0..2]) |result| try result;
    }
    return counting.alloc_index;
}

test "#567: what a threaded render allocates doesn't depend on which thread draws which band" {
    try testing.expectEqual(try bandsAllocations(.{ 0, 0, 0 }), try bandsAllocations(.{ 0, 1, 0 }));
    try testing.expectEqual(try bandsAllocations(.{ 0, 0, 0 }), try bandsAllocations(.{ 1, 1, 1 }));
}

test "out of memory drawing on threads is an error, nothing leaked" {
    const Run = struct {
        fn f(gpa: std.mem.Allocator) !void {
            const px = try gpa.alloc(u32, 128 * 128);
            defer gpa.free(px);
            @memset(px, black);
            var b: Bitmap = .{ .pixels = px, .width = 128, .height = 128, .stride = 128 };
            var r = try Rasterizer.init(gpa, 1, 1);
            defer r.deinit(gpa);
            var t: TestFont = .{};
            defer t.deinit();
            var cache = GlyphCache.init(gpa, 1 << 20);
            defer cache.deinit();
            _ = try cache.addFont(try Font.parse(try t.build(false)));
            var threads: Threads = .{ .count = 4, .io = testing.io };
            defer threads.deinit(gpa);
            var images: ImageCache = .init(gpa, 1 << 20);
            defer images.deinit();
            var photo: [32 * 32]u32 = undefined;
            for (&photo, 0..) |*p, i| p.* = 0xff000000 | @as(u32, @intCast(i * 997 % 0xffffff));
            var circle: path.Builder = .init(gpa);
            defer circle.deinit();
            try circle.ellipse(.{ .x = 64, .y = 64 }, 50, 60);
            const cmds = [_]DrawList.Command{
                .{ .push_clip = .{ .x = 0.5, .y = 0.5, .w = 120, .h = 120 } },
                .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 128, .h = 128 }, .opacity = 200, .clip = .{ .segments = circle.segments.items, .paint = .{ .solid = white } } } },
                .{ .rect = .{ .bounds = .{ .x = 2.5, .y = 2.5, .w = 100, .h = 120 }, .color = white, .radius = .all(9) } },
                .{ .glyph = .{ .font = 0, .id = 2, .size = 40, .x = 10, .y = 70, .color = white } },
                .pop_group,
                .pop_clip,
                .{ .image = .{ .bounds = .{ .x = 3.5, .y = 90, .w = 8, .h = 8 }, .pixel_width = 32, .pixel_height = 32, .pixels = &photo } },
            };
            // Seen, averaged into the cache, found there.
            for (0..3) |_| try renderThreaded(gpa, &cmds, &b, .{ .x0 = 0, .y0 = 0, .x1 = 128, .y1 = 128 }, &r, &cache, &images, &threads);
        }
    };
    // Threads change where blocks land, so whether one grows in place:
    // never growing keeps the count of allocations the same every run.
    try testing.checkAllAllocationFailures(@import("../widgets/test_ui.zig").no_growth, Run.f, .{});
}

test "square-cornered rects and borders at fractional edges: filled without a canvas, as rasterized" {
    var prng: std.Random.DefaultPrng = .init(0x5a);
    const rnd = prng.random();
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var want: [W * W]u32 = undefined;
    var got: [W * W]u32 = undefined;
    for (0..2000) |_| {
        const rc: DrawList.Rect = .{ .x = rnd.float(f32) * 12 - 3, .y = rnd.float(f32) * 12 - 3, .w = rnd.float(f32) * 10, .h = rnd.float(f32) * 10 };
        const hole: ?DrawList.Rect = if (rnd.boolean()) null else .{ .x = rc.x + 1.25, .y = rc.y + 1.25, .w = rc.w - 2.5, .h = rc.h - 2.5 };
        const cl: Clip = .{ .x0 = rnd.intRangeAtMost(i32, 0, 3), .y0 = rnd.intRangeAtMost(i32, 0, 3), .x1 = rnd.intRangeAtMost(i32, 4, W), .y1 = rnd.intRangeAtMost(i32, 4, W) };
        const c: Color = .{ .r = rnd.int(u8), .g = 200, .b = 9, .a = rnd.int(u8) };
        @memset(&want, black);
        @memset(&got, black);
        var a: Bitmap = .{ .pixels = &want, .width = W, .height = W, .stride = W };
        var b: Bitmap = .{ .pixels = &got, .width = W, .height = W, .stride = W };
        var va = a.view(cl.x0, cl.y0, cl.x1, cl.y1);
        var vb = b.view(cl.x0, cl.y0, cl.x1, cl.y1);
        var dense: Shape = .{ .gpa = testing.allocator, .r = &r, .view = &va, .clip = cl, .drawn = cl, .bounds = rc };
        try dense.begin();
        roundedRect(&dense, rc, .{}, false);
        if (hole) |in| if (in.w > 0 and in.h > 0) roundedRect(&dense, in, .{}, true);
        dense.fill(c);
        var square: Shape = .{ .gpa = testing.allocator, .r = &r, .view = &vb, .clip = cl, .drawn = cl, .bounds = rc };
        square.fillSquare(rc, if (hole) |in| if (in.w > 0 and in.h > 0) in else null else null, c);
        try testing.expectEqualSlices(u32, &want, &got);
    }
}

test "color glyphs draw in their own colors, never through the text contrast tables" {
    const gpa = testing.allocator;
    const data = try @import("../font/test_font.zig").colorFont(gpa);
    defer gpa.free(data);
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(data));
    const ink = Color.hex(0x202020);
    const cmds = [_]DrawList.Command{
        // COLR at 20 px: the square 2 × 2 px in red over the triangle (6
        // × 8) in the text's color. CBDT at 8: 8 × 8 of see-through green.
        .{ .glyph = .{ .font = id, .id = 5, .size = 20, .x = 4, .y = 20, .color = ink } },
        .{ .glyph = .{ .font = id, .id = 3, .size = 8, .x = 20, .y = 20, .color = ink } },
    };
    var shown: [2][40 * 24]u32 = undefined;
    for ([_]TextContrast{ .default, .off }, &shown) |contrast, *px| {
        cache.clear();
        cache.contrast = contrast;
        @memset(px, 0xffffffff);
        var b: Bitmap = .{ .pixels = px, .width = 40, .height = 24, .stride = 40 };
        try render(gpa, &cmds, &b, &r, &cache);
    }
    try testing.expectEqualSlices(u32, &shown[0], &shown[1]);
    const px = &shown[0];
    try testing.expectEqual(0xffff0000, px[19 * 40 + 4]); // the square
    try testing.expectEqual(Bitmap.pack(ink), px[19 * 40 + 8]); // the triangle beside it
    var white_px = [_]u32{0xffffffff};
    var expected: Bitmap = .{ .pixels = &white_px, .width = 1, .height = 1, .stride = 1 };
    expected.blendPremultiplied(0, 0, Bitmap.pack(.{ .r = 0, .g = 255, .b = 0, .a = 128 }));
    for (12..20) |y| for (20..28) |x| try testing.expectEqual(expected.pixels[0], px[y * 40 + x]);
    try testing.expectEqual(0xffffffff, px[11 * 40 + 20]); // above it
}

test "color glyphs on four threads are drawn as on one" {
    const gpa = testing.allocator;
    const data = try @import("../font/test_font.zig").colorFont(gpa);
    defer gpa.free(data);
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(data));
    var threads: Threads = .{ .count = 4, .io = testing.io };
    defer threads.deinit(gpa);
    var cmds: [200]DrawList.Command = undefined;
    for (&cmds, 0..) |*c, i| c.* = .{ .glyph = .{
        .font = id,
        .id = if (i % 3 == 0) 3 else if (i % 3 == 1) 5 else 1,
        .size = 10 + @as(f32, @floatFromInt(i % 7)) * 3,
        .x = @as(f32, @floatFromInt(i % 20)) * 12.25,
        .y = 20 + @as(f32, @floatFromInt(i / 20)) * 17,
        .color = Color.hex(@intCast(0x102030 * (i % 5))),
    } };
    try expectThreadedSame(&cmds, 256, 192, .{ .x0 = 0, .y0 = 0, .x1 = 256, .y1 = 192 }, &cache, &threads);
}

test "golden: a variable font at its default and at its heaviest weight" {
    const gpa = testing.allocator;
    const data = try @import("../font/test_font.zig").variableFont(gpa);
    defer gpa.free(data);
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const regular = try Font.parse(data);
    const heavy = regular.instance(&.{.{ .tag = "wght".*, .value = 900 }});
    const fonts = [_]*const Font{ &regular, &heavy };
    const w = 128;
    const h = 72;
    var px: [w * h]u32 = undefined;
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    b.clear(.{ .r = 0xfa, .g = 0xfa, .b = 0xfa });
    var list: DrawList = .{};
    defer list.deinit(gpa);
    for (fonts, 0..) |f, row| {
        const id = try cache.addFont(f.*);
        const y: f32 = @floatFromInt(30 + 36 * row);
        _ = try @import("../text/measure.zig").draw(&list, gpa, &.{.{ .font = f, .id = id }}, "ABC", 4, y, 60, Color.hex(0x1e1e2e));
    }
    try render(gpa, list.commands.items, &b, &r, &cache);
    try golden.expectMatches(b, "variable_font_weights");
}

test "golden: color glyphs beside text, on light and dark" {
    const gpa = testing.allocator;
    const data = try @import("../font/test_font.zig").colorFont(gpa);
    defer gpa.free(data);
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const sans = try Font.parse(@import("../font/bundled.zig").sans);
    const text_id = try cache.addFont(sans);
    const color_id = try cache.addFont(try Font.parse(data));
    const w = 96;
    const h = 64;
    var px: [w * h]u32 = undefined;
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    for ([_]struct { u32, Color }{ .{ 0xfffafafa, Color.hex(0x1e1e2e) }, .{ 0xff1e1e2e, Color.hex(0xf0f0f0) } }, 0..) |scheme, row| {
        const y: f32 = @floatFromInt(26 + 32 * row);
        var half = b.view(0, @intCast(32 * row), w, @intCast(32 * (row + 1)));
        half.clear(.{ .r = @truncate(scheme[0] >> 16), .g = @truncate(scheme[0] >> 8), .b = @truncate(scheme[0]) });
        var list: DrawList = .{};
        defer list.deinit(gpa);
        _ = try @import("../text/measure.zig").draw(&list, gpa, &.{.{ .font = &sans, .id = text_id }}, "Hi", 4, y, 18, scheme[1]);
        try list.add(gpa, .{ .glyph = .{ .font = color_id, .id = 5, .size = 50, .x = 30, .y = y, .color = scheme[1] } });
        try list.add(gpa, .{ .glyph = .{ .font = color_id, .id = 3, .size = 18, .x = 52.3, .y = y, .color = scheme[1] } });
        try list.add(gpa, .{ .glyph = .{ .font = color_id, .id = 3, .size = 9, .x = 75, .y = y, .color = scheme[1] } });
        try render(gpa, list.commands.items, &b, &r, &cache);
    }
    try golden.expectMatches(b, "color_glyphs");
}

test "golden: COLRv1 paint graphs: layers, a gradient, glyphs clipping glyphs, a transform in a clip box" {
    const gpa = testing.allocator;
    const data = try @import("../font/test_font.zig").colrV1Font(gpa);
    defer gpa.free(data);
    var r = try Rasterizer.init(gpa, 1, 1);
    defer r.deinit(gpa);
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(data));
    const w = 216;
    const h = 64;
    var px: [w * h]u32 = undefined;
    var b: Bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w };
    b.clear(.{ .r = 0xfa, .g = 0xfa, .b = 0xfa });
    var list: DrawList = .{};
    defer list.deinit(gpa);
    for ([_]u16{ 7, 9, 11, 13, 8 }, 0..) |g, i| {
        const x: f32 = @floatFromInt(8 + 42 * i);
        try list.add(gpa, .{ .glyph = .{ .font = id, .id = g, .size = 120, .x = x, .y = 56, .color = Color.hex(0x1e1e2e) } });
    }
    try render(gpa, list.commands.items, &b, &r, &cache);
    try golden.expectMatches(b, "colrv1_glyphs");
}

/// Test helper: a terminal's cells, `cols` × `rows` of 14 px JetBrains
/// Mono (font 0, bold 1): a background on some, colors of the three
/// kinds, bold, a wide character over two cells, a combining accent
/// drawn over its cell's letter.
fn cellGrid(arena: std.mem.Allocator, cache: *const GlyphCache, cols: usize, n_rows: usize) ![]DrawList.Command {
    var cmds: std.ArrayList(DrawList.Command) = .empty;
    try cmds.append(arena, .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = @floatFromInt(cols * 8), .h = @floatFromInt(n_rows * 17) }, .color = .hex(0x181818) } });
    const fonts = cache.fonts.items;
    const text = "fn main() { return 0x2A; }  Ωé█│";
    for (0..n_rows) |r| {
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        var c: usize = 0;
        while (c < cols) : (c += 1) {
            const cp = it.nextCodepoint() orelse blk: {
                it = (try std.unicode.Utf8View.init(text)).iterator();
                break :blk it.nextCodepoint().?;
            };
            const x: f32 = @floatFromInt(c * 8);
            const y: f32 = @floatFromInt(r * 17);
            const k = r * cols + c;
            const wide = cp == 0x2588 and c + 1 < cols;
            if (k % 5 == 0) try cmds.append(arena, .{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = if (wide) 16 else 8, .h = 17 }, .color = .hex(@intCast(0x203040 + k * 0x050301 % 0x404040)) } });
            const bold: u16 = @intFromBool(k % 7 == 0);
            const fg: Color = switch (k % 3) {
                0 => .hex(0xcd3131),
                1 => .{ .r = @intCast(k * 51 % 256), .g = 0x99, .b = 0xcc },
                else => .{ .r = @intCast(k % 256), .g = @intCast(k * 7 % 256), .b = @intCast(255 - k % 256) },
            };
            try cmds.append(arena, .{ .glyph = .{ .font = bold, .id = fonts[bold].glyphIndex(cp), .size = 14, .x = x, .y = y + 13, .color = fg } });
            if (cp == 'e' or cp == 'a') try cmds.append(arena, .{ .glyph = .{ .font = bold, .id = fonts[bold].glyphIndex(0x301), .size = 14, .x = x, .y = y + 13, .color = fg } });
            if (wide) c += 1;
        }
    }
    return cmds.items;
}

test "#748: a terminal's cells, drawn in bands on four threads, are the same as on one; golden" {
    const bundled = @import("../font/bundled.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(bundled.mono));
    _ = try cache.addFont(try Font.parse(bundled.mono_bold));
    const cmds = try cellGrid(arena.allocator(), &cache, 40, 12);
    var threads: Threads = .{ .count = 4, .io = testing.io };
    defer threads.deinit(testing.allocator);
    try expectThreadedSame(cmds, 320, 204, .{ .x0 = 0, .y0 = 0, .x1 = 320, .y1 = 204 }, &cache, &threads);
    try testing.expect(threads.bands > 1);
    // A damaged area across bands' edges, and at a fractional pen.
    try expectThreadedSame(cmds, 320, 204, .{ .x0 = 13, .y0 = 31, .x1 = 290, .y1 = 177 }, &cache, &threads);
    const px = try testing.allocator.alloc(u32, 320 * 204);
    defer testing.allocator.free(px);
    @memset(px, 0xff000000);
    var b: Bitmap = .{ .pixels = px, .width = 320, .height = 204, .stride = 320 };
    var images: ImageCache = .init(testing.allocator, 1 << 20);
    defer images.deinit();
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    try renderThreaded(testing.allocator, cmds, &b, .{ .x0 = 0, .y0 = 0, .x1 = 320, .y1 = 204 }, &r, &cache, &images, &threads);
    try golden.expectMatches(b, "software_cell_grid");
}

test "#748: drawn on threads first, into an empty glyph cache that grows as it goes, the same as on one" {
    const bundled = @import("../font/bundled.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(bundled.mono));
    _ = try cache.addFont(try Font.parse(bundled.mono_bold));
    const cmds = try cellGrid(arena.allocator(), &cache, 40, 12);
    var threads: Threads = .{ .count = 4, .io = testing.io };
    defer threads.deinit(testing.allocator);
    var images: ImageCache = .init(testing.allocator, 1 << 20);
    defer images.deinit();
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    const area: damage.Area = .{ .x0 = 0, .y0 = 0, .x1 = 320, .y1 = 204 };
    var many: [320 * 204]u32 = @splat(0xff000000);
    var one: [320 * 204]u32 = @splat(0xff000000);
    var b: Bitmap = .{ .pixels = &many, .width = 320, .height = 204, .stride = 320 };
    try renderThreaded(testing.allocator, cmds, &b, area, &r, &cache, &images, &threads);
    try testing.expect(threads.bands > 1);
    var a: Bitmap = .{ .pixels = &one, .width = 320, .height = 204, .stride = 320 };
    try renderArea(testing.allocator, cmds, &a, area, &r, &cache);
    try testing.expectEqualSlices(u32, &one, &many);
}

/// An image's bounds in pixels under `t` (the unit square to pixels).
fn boundsOf(t: path.Transform) DrawList.Rect {
    var x0: f32 = std.math.inf(f32);
    var y0: f32 = std.math.inf(f32);
    var x1: f32 = -std.math.inf(f32);
    var y1: f32 = -std.math.inf(f32);
    for ([_]path.Point{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 1 } }) |p| {
        const q = t.apply(p);
        x0 = @min(x0, q.x);
        y0 = @min(y0, q.y);
        x1 = @max(x1, q.x);
        y1 = @max(y1, q.y);
    }
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// 20 × 20 px, turned by `deg` about (32, 32), on 64 × 64 px.
fn turned(deg: f32) path.Transform {
    return path.Transform.scaling(20, 20).then(.translation(-10, -10)).then(.rotation(deg * std.math.pi / 180)).then(.translation(32, 32));
}

test "#382: an image turned 30° covers its quad: inside its pixels, outside nothing, its edges part covered" {
    const red: [4]u32 = @splat(0xffff0000);
    var px: [64 * 64]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    const t = turned(30);
    try drawInto(&b, &.{.{ .image = .{ .bounds = boundsOf(t), .pixel_width = 2, .pixel_height = 2, .pixels = &red, .transform = t } }});
    const inv = t.inverse().?;
    var edge: usize = 0;
    for (0..64) |y| for (0..64) |x| {
        const p = inv.apply(.{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 });
        const v = px[y * 64 + x];
        // A pixel's center within 0.75 px of the quad's edge (1/20 per px).
        const m = 0.75 / 20.0;
        if (p.x > m and p.x < 1 - m and p.y > m and p.y < 1 - m) {
            try testing.expectEqual(0xffff0000, v);
        } else if (p.x < -m or p.x > 1 + m or p.y < -m or p.y > 1 + m) {
            try testing.expectEqual(black, v);
        } else if (v != black and v != 0xffff0000) edge += 1;
    };
    try testing.expect(edge > 40);
}

test "#382: a sheared image keeps its pixels where they map; one axis-aligned draws as its rect does" {
    // Left red, right blue.
    const two = [_]u32{ 0xffff0000, 0xff0000ff };
    var px: [64 * 64]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    const shear: path.Transform = .{ .a = 40, .b = 0, .c = 20, .d = 40, .e = 2, .f = 12 };
    try drawInto(&b, &.{.{ .image = .{ .bounds = boundsOf(shear), .pixel_width = 2, .pixel_height = 1, .pixels = &two, .filter = .nearest, .transform = shear } }});
    for ([_][3]f32{ .{ 0.2, 0.5, 0 }, .{ 0.8, 0.5, 1 }, .{ 0.2, 0.9, 0 }, .{ 0.8, 0.1, 1 } }) |c| {
        const q = shear.apply(.{ .x = c[0], .y = c[1] });
        try testing.expectEqual(two[@intFromFloat(c[2])], px[@as(usize, @intFromFloat(q.y)) * 64 + @as(usize, @intFromFloat(q.x))]);
    }
    // Left of the sheared quad's left edge, inside its bounds: nothing.
    try testing.expectEqual(black, px[50 * 64 + 4]);
    // Scaled and moved, no turn: the same pixels as its rect.
    const straight: path.Transform = .{ .a = 5, .d = 3, .e = 0.5, .f = 1.25 };
    const via = try draw(&.{.{ .image = .{ .bounds = boundsOf(straight), .pixel_width = 2, .pixel_height = 2, .pixels = &checker8, .transform = straight } }});
    const rect = try draw(&.{.{ .image = .{ .bounds = .{ .x = 0.5, .y = 1.25, .w = 5, .h = 3 }, .pixel_width = 2, .pixel_height = 2, .pixels = &checker8 } }});
    try testing.expectEqualSlices(u32, &rect, &via);
    // Mirrored along an axis: drawn through it, not into its bounds.
    const mirror: path.Transform = .{ .a = -4, .d = 2, .e = 6 };
    const flipped = try draw(&.{.{ .image = .{ .bounds = boundsOf(mirror), .pixel_width = 2, .pixel_height = 1, .pixels = &two, .filter = .nearest, .transform = mirror } }});
    try testing.expectEqual(0xff0000ff, flipped[3]); // blue at the left
    try testing.expectEqual(0xffff0000, flipped[5]);
    // Flattened or not finite: nothing.
    const flat: path.Transform = .{ .a = 4, .b = 4, .c = 2, .d = 2 };
    const none = try draw(&.{.{ .image = .{ .bounds = boundsOf(flat), .pixel_width = 2, .pixel_height = 2, .pixels = &checker8, .transform = flat } }});
    try testing.expectEqualSlices(u32, &(try draw(&.{})), &none);
}

const checker8 = [_]u32{ 0xffffffff, 0xff000000, 0xff000000, 0xffffffff };

test "#382: an image turned and shrunk past 2× averages what each pixel covers" {
    // 64 × 64 stripes, a pixel wide, turned 30° into 16 × 16: gray.
    var stripes: [64 * 64]u32 = undefined;
    for (&stripes, 0..) |*p, i| p.* = if (i % 2 == 0) 0xffffffff else 0xff000000;
    var px: [64 * 64]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    const t = path.Transform.scaling(16, 16).then(.translation(-8, -8)).then(.rotation(30.0 * std.math.pi / 180.0)).then(.translation(32, 32));
    try drawInto(&b, &.{.{ .image = .{ .bounds = boundsOf(t), .pixel_width = 64, .pixel_height = 64, .pixels = &stripes, .transform = t } }});
    const g: u8 = @truncate(px[32 * 64 + 32] >> 8);
    // Half white in linear light: sRGB 188 or so, never a stripe's.
    try testing.expect(g > 170 and g < 205);
}

test "review of #762: a sliver of an image between a pixel's corners and centre is drawn; an edge whose centre maps outside keeps its colour" {
    // Its long side along the diagonal, a fifth of a pixel across:
    // x - y between -0.6 and -0.4, missing every corner and centre.
    const two = [_]u32{ 0xffffffff, 0xffffffff };
    const sliver: path.Transform = .{ .a = 8, .b = 8, .c = 0.2, .d = 0, .e = 1, .f = 1.6 };
    const out = try draw(&.{.{ .image = .{ .bounds = boundsOf(sliver), .pixel_width = 2, .pixel_height = 1, .pixels = &two, .transform = sliver } }});
    var lit: usize = 0;
    for (out) |p| lit += @intFromBool(p != black);
    try testing.expect(lit > 0);
    // Mirrored, shrunk past 16×: its last quarter pixel, at x 32, white.
    const wide = try testing.allocator.alloc(u32, 1024 * 32);
    defer testing.allocator.free(wide);
    @memset(wide, 0xffffffff);
    const m: path.Transform = .{ .a = -32, .d = 32, .e = 32.25 };
    var px: [64 * 64]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    try drawInto(&b, &.{.{ .image = .{ .bounds = boundsOf(m), .pixel_width = 1024, .pixel_height = 32, .pixels = wide, .transform = m } }});
    try testing.expect(px[16 * 64 + 32] != black);
    try testing.expectEqual(0xffffffff, px[16 * 64 + 20]);
}

test "#382: an image sheared till each pixel's footprint spans it reads a bounded box a pixel" {
    // 1024 × 1024, sheared so a screen pixel's bounds in it span all of
    // it: without the cap, 64 × 64 pixels each reading a million.
    const big = try testing.allocator.alloc(u32, 1024 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 0xffffffff);
    const shear: path.Transform = .{ .a = 64, .b = 64, .c = 63.9, .d = 64.1 };
    var px: [64 * 64]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = 64, .height = 64, .stride = 64 };
    try drawInto(&b, &.{.{ .image = .{ .bounds = boundsOf(shear), .pixel_width = 1024, .pixel_height = 1024, .pixels = big, .transform = shear } }});
    var lit: usize = 0;
    for (px) |p| lit += @intFromBool(p != black);
    try testing.expect(lit > 0);
}

test "golden: images turned and sheared" {
    var img: [16 * 16]u32 = undefined;
    for (0..16) |y| for (0..16) |x| {
        img[y * 16 + x] = if ((x / 4 + y / 4) % 2 == 0) 0xff1e66f5 else 0xfffe640b;
    };
    var px: [96 * 48]u32 = @splat(0xffeff1f5);
    var b: Bitmap = .{ .pixels = &px, .width = 96, .height = 48, .stride = 96 };
    const t30 = path.Transform.scaling(28, 28).then(.translation(-14, -14)).then(.rotation(30.0 * std.math.pi / 180.0)).then(.translation(24, 24));
    const shear: path.Transform = .{ .a = 28, .b = 0, .c = 14, .d = 28, .e = 54, .f = 10 };
    try drawInto(&b, &.{
        .{ .image = .{ .bounds = boundsOf(t30), .pixel_width = 16, .pixel_height = 16, .pixels = &img, .transform = t30 } },
        .{ .image = .{ .bounds = boundsOf(shear), .pixel_width = 16, .pixel_height = 16, .pixels = &img, .transform = shear } },
    });
    try golden.expectMatches(b, "software_images_transformed");
}

test {
    _ = transform;
}

/// #954 test helper: a group drawn through `t`, over the canvas.
fn through(t: path.Transform) DrawList.Command {
    return .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 128, .h = 128 }, .transform = t } };
}

fn whiteAt(x: f32, y: f32, w: f32, h: f32) DrawList.Command {
    return .{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = w, .h = h }, .color = white } };
}

/// #954 test helper: `t` about (`x`, `y`).
fn about(t: path.Transform, x: f32, y: f32) path.Transform {
    return path.Transform.translation(-x, -y).then(t).then(.translation(x, y));
}

/// Whether `a` and `b` differ nowhere by more than `tol` in a channel.
fn closeTo(a: []const u32, b: []const u32, tol: u8) bool {
    for (a, b) |x, y| inline for (0..4) |c| {
        const u: i32 = @intCast((x >> (8 * c)) & 0xff);
        const v: i32 = @intCast((y >> (8 * c)) & 0xff);
        if (@abs(u - v) > tol) return false;
    };
    return true;
}

const quarter_turn = std.math.pi / 2.0;

test "#954: a group moved by whole pixels draws as moved, pixel for pixel; scaled twice, twice as big" {
    const moved = try draw(&.{ through(.translation(3, 0)), whiteAt(1, 2, 2, 3), .pop_group });
    const there = try draw(&.{whiteAt(4, 2, 2, 3)});
    try testing.expectEqualSlices(u32, &there, &moved);
    const big = try draw(&.{ through(.scaling(2, 2)), whiteAt(1, 1, 2, 2), .pop_group });
    const twice = try draw(&.{whiteAt(2, 2, 4, 4)});
    try testing.expectEqualSlices(u32, &twice, &big);
    // Stretched one way only: drawn as a path, the same pixels.
    const wide = try draw(&.{ through(.scaling(2, 1)), whiteAt(1, 1, 2, 2), .pop_group });
    const want = try draw(&.{whiteAt(2, 1, 4, 2)});
    try testing.expect(closeTo(&want, &wide, 2));
}

test "#954: turned a quarter, a rect lands where it's turned to; clips inside turn with it" {
    const t = about(.rotation(quarter_turn), 4, 4);
    // (x, y) goes to (8 - y, x): 1..3 × 2..6 lands on 2..6 × 1..3.
    const got = try draw(&.{ through(t), whiteAt(1, 2, 2, 4), .pop_group });
    try testing.expect(closeTo(&(try draw(&.{whiteAt(2, 1, 4, 2)})), &got, 2));
    // The left half clipped, turned: the top half shows.
    const clipped = try draw(&.{ through(t), .{ .push_clip = .{ .x = 0, .y = 0, .w = 4, .h = 8 } }, whiteAt(0, 0, 8, 8), .pop_clip, .pop_group });
    try testing.expect(closeTo(&(try draw(&.{whiteAt(0, 0, 8, 4)})), &clipped, 2));
    // Nested: turned twice is a half turn.
    const twice = try draw(&.{ through(t), through(t), whiteAt(0, 0, 2, 2), .pop_group, .pop_group });
    try testing.expect(closeTo(&(try draw(&.{whiteAt(6, 6, 2, 2)})), &twice, 2));
}

test "#954: a glyph moved is the cache's glyph moved; scaled, the glyph at that size; turned, its outline turned" {
    // Test font glyph 1: a 100-unit square, 1000 units an em.
    const g: DrawList.Command = .{ .glyph = .{ .font = 0, .id = 1, .size = 100, .x = 20, .y = 20, .color = white } };
    var moved_g = g;
    moved_g.glyph.x += 5;
    moved_g.glyph.y += 7;
    try testing.expectEqualSlices(u32, &(try draw64(&.{moved_g})), &(try draw64(&.{ through(.translation(5, 7)), g, .pop_group })));
    const small: DrawList.Command = .{ .glyph = .{ .font = 0, .id = 1, .size = 20, .x = 4, .y = 10, .color = white } };
    const scaled: DrawList.Command = .{ .glyph = .{ .font = 0, .id = 1, .size = 30, .x = 6, .y = 15, .color = white } };
    try testing.expectEqualSlices(u32, &(try draw64(&.{scaled})), &(try draw64(&.{ through(.scaling(1.5, 1.5)), small, .pop_group })));
    // 20..30 × 10..20 turned a quarter about (20, 20): 20..30 × 20..30.
    const px = try draw64(&.{ through(about(.rotation(quarter_turn), 20, 20)), g, .pop_group });
    try testing.expect(level(px, 25, 25) > 0xf0);
    try testing.expectEqual(0, level(px, 25, 15));
    // Synthetic bold and italic drawn too.
    var styled = g;
    styled.glyph.synthetic = .{ .bold = true, .italic = true };
    const sp = try draw64(&.{ through(about(.rotation(quarter_turn), 20, 20)), styled, .pop_group });
    try testing.expect(level(sp, 25, 25) > 0xf0);
}

test "#954: through a transform that can't be drawn through (NaN, infinite, flat, enormous), nothing inside draws; the rest does" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    for ([_]path.Transform{ .{ .a = nan }, .{ .e = inf }, .scaling(0, 0), .{ .a = 1, .b = 1, .c = 1, .d = 1 }, .scaling(1e30, 1e30), .scaling(1e-30, 1e-30), .translation(1e30, 0) }) |t| {
        const px = try draw(&.{ through(t), whiteAt(0, 0, 8, 8), .{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = 3, .y = 5, .color = white } }, .pop_group, whiteAt(1, 1, 1, 1) });
        try testing.expectEqualSlices(u32, &(try draw(&.{whiteAt(1, 1, 1, 1)})), &px);
    }
}

test "#954: an inset shadow: inside its box only, where the box moved by its offset doesn't cover; blurred, darkest at the edges" {
    const hard = try draw64(&.{.{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 0, .inset = .{ .x = 4, .y = 4 } } }});
    try testing.expect(level(hard, 18, 30) > 0xf0); // the left strip, 16..20
    try testing.expect(level(hard, 30, 18) > 0xf0); // the top strip
    try testing.expectEqual(0, level(hard, 30, 30));
    try testing.expectEqual(0, level(hard, 46, 46));
    try testing.expectEqual(0, level(hard, 10, 30)); // outside the box
    const soft = try draw64(&.{.{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 8, .inset = .{ .x = 0, .y = 0 } } }});
    try testing.expect(level(soft, 16, 32) > 0x60); // half at the edge
    try testing.expect(level(soft, 16, 32) > level(soft, 22, 32));
    try testing.expect(level(soft, 32, 32) < 0x20);
    try testing.expectEqual(0, level(soft, 12, 32));
    // Its corners rounded: nothing past them.
    const round = try draw64(&.{.{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 4, .radius = .all(12), .inset = .{ .x = 0, .y = 0 } } }});
    try testing.expectEqual(0, level(round, 16, 16));
    try testing.expect(level(round, 32, 16) > 0x60);
    // A spread past the box fills all of it.
    const full = try draw64(&.{.{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 0, .spread = 20, .inset = .{ .x = 0, .y = 0 } } }});
    try testing.expect(level(full, 32, 32) > 0xf0);
    // A spread shrinks the hole: its own width of shadow on every side.
    const spread = try draw64(&.{.{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 0, .spread = 4, .inset = .{ .x = 0, .y = 0 } } }});
    try testing.expect(level(spread, 18, 32) > 0xf0);
    try testing.expect(level(spread, 45, 32) > 0xf0);
    try testing.expectEqual(0, level(spread, 32, 32));
}

test "#954: an inset shadow turned half round: its offset turned with it" {
    const t = about(.rotation(std.math.pi), 32, 32);
    const half = try draw64(&.{ through(t), .{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 0, .inset = .{ .x = 4, .y = 4 } } }, .pop_group });
    try testing.expect(level(half, 45, 30) > 0xf0); // the right strip, 44..48
    try testing.expect(level(half, 30, 45) > 0xf0); // the bottom strip
    try testing.expectEqual(0, level(half, 18, 30));
    try testing.expectEqual(0, level(half, 30, 30));
    // Blurred with no offset: what's outside the box blurs in, turned too.
    const soft = try draw64(&.{ through(t), .{ .shadow = .{ .bounds = shadow_box, .color = white, .blur = 8, .inset = .{ .x = 0, .y = 0 } } }, .pop_group });
    try testing.expect(level(soft, 16, 32) > 0x40);
    try testing.expect(level(soft, 47, 32) > 0x40);
}

test "review of #956: a backdrop that changes nothing leaves a translucent layer beneath as it was" {
    const steps = [_]DrawList.FilterStep{.{ .op = .{ .brightness = 1 } }};
    const b: DrawList.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    const cmds = [_]DrawList.Command{
        .{ .push_group = .{ .bounds = b } },
        .{ .rect = .{ .bounds = b, .color = .hexa(0xffffff80) } },
        .{ .push_group = .{ .bounds = b, .backdrop = &steps } },
        .pop_group,
        .pop_group,
    };
    const with = try draw(&cmds);
    const without = try draw(&.{ cmds[0], cmds[1], cmds[4] });
    try testing.expectEqual(at(without, 4, 4), at(with, 4, 4));
}

test "#954: inset shadows, and every command drawn through a transform, change no pixel outside their damage" {
    var cache = GlyphCache.init(testing.allocator, 4 << 20);
    defer cache.deinit();
    const sans = try cache.addFont(try Font.parse(@import("../font/bundled.zig").sans));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    const img = [_]u32{ 0xffffffff, 0xff808080, 0xff404040, 0xffffffff };
    const tri = [_]path.Segment{ .{ .move = .{ .x = 50, .y = 50 } }, .{ .line = .{ .x = 70, .y = 55 } }, .{ .line = .{ .x = 55, .y = 75 } }, .close };
    const id = cache.fonts.items[sans].glyphIndex('g');
    const cmds = [_]DrawList.Command{
        .{ .rect = .{ .bounds = .{ .x = 40.3, .y = 50.7, .w = 30.2, .h = 9.1 }, .color = white, .radius = .all(3) } },
        .{ .border = .{ .bounds = .{ .x = 40.5, .y = 40.5, .w = 30, .h = 30 }, .color = white, .width = 2.5, .radius = .{ .top_left = 9 } } },
        .{ .line = .{ .from = .{ .x = 42.2, .y = 70.6 }, .to = .{ .x = 80.4, .y = 41.1 }, .width = 3.3, .color = white } },
        .{ .shadow = .{ .bounds = .{ .x = 50, .y = 50, .w = 30, .h = 20 }, .color = white, .blur = 9, .spread = -3, .radius = .all(6) } },
        .{ .shadow = .{ .bounds = .{ .x = 50.5, .y = 50.5, .w = 30, .h = 20 }, .color = white, .blur = 0, .spread = 2.5 } },
        .{ .shadow = .{ .bounds = .{ .x = 50, .y = 50, .w = 30, .h = 20 }, .color = white, .blur = 9, .spread = 2, .radius = .all(6), .inset = .{ .x = -12, .y = 30 } } },
        .{ .shadow = .{ .bounds = .{ .x = 50.5, .y = 50.5, .w = 30, .h = 20 }, .color = white, .blur = 0, .inset = .{ .x = 3, .y = 2 } } },
        .{ .image = .{ .bounds = .{ .x = 50.4, .y = 60.6, .w = 17.3, .h = 9.2 }, .pixel_width = 2, .pixel_height = 2, .pixels = &img } },
        .{ .path = .{ .segments = &tri, .paint = .{ .solid = white }, .stroke = .{ .width = 2 } } },
        .{ .glyph = .{ .font = sans, .id = id, .size = 21.3, .x = 60.37, .y = 70.2, .color = white } },
        .{ .glyph = .{ .font = sans, .id = id, .size = 21.3, .x = 60.37, .y = 70.2, .color = white, .synthetic = .{ .bold = true, .italic = true } } },
    };
    const ts = [_]?path.Transform{ null, about(.rotation(0.5), 64, 64), about(.scaling(1.3, 1.3), 64, 64), about(.scaling(1.2, 0.7), 60, 60), .translation(2.5, -3), about(.{ .a = 1, .c = 0.4, .d = 1 }, 64, 64) };
    for (ts) |maybe| for (cmds) |cmd| {
        var px: [128 * 128]u32 = @splat(black);
        var b: Bitmap = .{ .pixels = &px, .width = 128, .height = 128, .stride = 128 };
        var list: [3]DrawList.Command = undefined;
        const drawn: []const DrawList.Command = if (maybe) |t| l: {
            list = .{ .{ .push_group = .{ .bounds = transform.groupBounds(t, &.{cmd}, cache.fonts.items), .transform = t } }, cmd, .pop_group };
            break :l &list;
        } else &.{cmd};
        try render(testing.allocator, drawn, &b, &r, &cache);
        const region = damage.diff(&.{}, drawn, .{ .x0 = 0, .y0 = 0, .x1 = 128, .y1 = 128 }, cache.fonts.items);
        for (0..128) |y| for (0..128) |x| {
            if (px[y * 128 + x] == black) continue;
            const ix: i32 = @intCast(x);
            const iy: i32 = @intCast(y);
            const inside = if (region) |reg| for (reg.slice()) |a| {
                if (ix >= a.x0 and ix < a.x1 and iy >= a.y0 and iy < a.y1) break true;
            } else false else false;
            if (!inside) {
                std.debug.print("{t} through {any} drew at ({d}, {d}) outside its damage\n", .{ cmd, maybe, x, y });
                return error.TestUnexpectedResult;
            }
        };
        // Something was drawn: the transform's place holds it.
        var lit: usize = 0;
        for (px) |p| lit += @intFromBool(p != black);
        try testing.expect(lit > 0);
    };
}

/// #954 test scene: a card scaled about its middle (a shadow, its fill,
/// its edge, an inset shadow and a label), a label turned, a blurred
/// shadow turned with its box, at `w` × `h`.
fn transformScene(buf: []DrawList.Command, cache: *GlyphCache, font: u16) []DrawList.Command {
    var n: usize = 0;
    const add = struct {
        fn f(b: []DrawList.Command, k: *usize, c: DrawList.Command) void {
            b[k.*] = c;
            k.* += 1;
        }
    }.f;
    const label = struct {
        fn f(b: []DrawList.Command, k: *usize, gc: *GlyphCache, fid: u16, s: []const u8, x0: f32, y: f32, color: Color) void {
            const ft = &gc.fonts.items[fid];
            var x = x0;
            for (s) |ch| {
                const g = ft.glyphIndex(ch);
                add(b, k, .{ .glyph = .{ .font = fid, .id = g, .size = 15, .x = x, .y = y, .color = color } });
                x += @as(f32, @floatFromInt(ft.hMetric(g).advance)) * 15 / @as(f32, @floatFromInt(ft.units_per_em));
            }
        }
    }.f;
    const card: DrawList.Rect = .{ .x = 12, .y = 12, .w = 80, .h = 44 };
    const t_card = about(.scaling(1.04, 1.04), 52, 34);
    add(buf, &n, .{ .push_group = .{ .bounds = .{ .x = 8, .y = 8, .w = 92, .h = 60 }, .transform = t_card } });
    add(buf, &n, .{ .shadow = .{ .bounds = .{ .x = card.x, .y = card.y + 2, .w = card.w, .h = card.h }, .color = Color.hexa(0x00000060), .blur = 8, .radius = .all(6) } });
    add(buf, &n, .{ .rect = .{ .bounds = card, .color = Color.hex(0xffffff), .radius = .all(6) } });
    add(buf, &n, .{ .shadow = .{ .bounds = card, .color = Color.hexa(0x1e66f540), .blur = 6, .radius = .all(6), .inset = .{ .x = 0, .y = 3 } } });
    add(buf, &n, .{ .border = .{ .bounds = card, .color = Color.hex(0x1e66f5), .width = 1.5, .radius = .all(6) } });
    label(buf, &n, cache, font, "Card", 22, 40, Color.hex(0x4c4f69));
    add(buf, &n, .pop_group);
    const t_label = about(.rotation(-20.0 * std.math.pi / 180.0), 150, 34);
    add(buf, &n, .{ .push_group = .{ .bounds = .{ .x = 100, .y = 0, .w = 100, .h = 70 }, .transform = t_label } });
    add(buf, &n, .{ .shadow = .{ .bounds = .{ .x = 118, .y = 20, .w = 64, .h = 26 }, .color = Color.hexa(0x00000050), .blur = 6, .radius = .all(4) } });
    add(buf, &n, .{ .rect = .{ .bounds = .{ .x = 118, .y = 20, .w = 64, .h = 26 }, .color = Color.hex(0x7287fd), .radius = .all(4) } });
    label(buf, &n, cache, font, "Turned", 126, 38, Color.hex(0xffffff));
    add(buf, &n, .pop_group);
    return buf[0..n];
}

test "golden: #954 a card scaled, a label turned, inset and turned shadows" {
    var cache = GlyphCache.init(testing.allocator, 4 << 20);
    defer cache.deinit();
    const sans = try cache.addFont(try Font.parse(@import("../font/bundled.zig").sans));
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var px: [200 * 72]u32 = @splat(0xffeff1f5);
    var b: Bitmap = .{ .pixels = &px, .width = 200, .height = 72, .stride = 200 };
    var buf: [64]DrawList.Command = undefined;
    try render(testing.allocator, transformScene(&buf, &cache, sans), &b, &r, &cache);
    try golden.expectMatches(b, "software_transforms");
}

test "#954: groups drawn through transforms on threads are the same as on one" {
    var cache = GlyphCache.init(testing.allocator, 4 << 20);
    defer cache.deinit();
    const sans = try cache.addFont(try Font.parse(@import("../font/bundled.zig").sans));
    var pool: std.Io.Threaded = .init(testing.allocator, .{});
    defer pool.deinit();
    var threads: Threads = .{ .count = 4, .io = pool.io() };
    defer threads.deinit(testing.allocator);
    var buf: [64]DrawList.Command = undefined;
    const scene = transformScene(&buf, &cache, sans);
    try expectThreadedSame(scene, 200, 300, .{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 300 }, &cache, &threads);
    // Without the turned blurred shadow (a filter: one thread), in bands.
    var no_filter: [64]DrawList.Command = undefined;
    var k: usize = 0;
    for (scene, 0..) |c, i| {
        if (c == .shadow and i > 6) continue;
        no_filter[k] = c;
        k += 1;
    }
    try expectThreadedSame(no_filter[0..k], 200, 300, .{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 300 }, &cache, &threads);
    try expectThreadedSame(no_filter[0..k], 200, 300, .{ .x0 = 10, .y0 = 15, .x1 = 190, .y1 = 60 }, &cache, &threads);
}

test "review of #954: an area drawn alone through transforms (what's outside it left out) is the whole drawn there" {
    var cache = GlyphCache.init(testing.allocator, 4 << 20);
    defer cache.deinit();
    const sans = try cache.addFont(try Font.parse(@import("../font/bundled.zig").sans));
    var buf: [64]DrawList.Command = undefined;
    const scene = transformScene(&buf, &cache, sans);
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var px_whole: [200 * 300]u32 = @splat(0xff1e1e2e);
    var whole: Bitmap = .{ .pixels = &px_whole, .width = 200, .height = 300, .stride = 200 };
    try render(testing.allocator, scene, &whole, &r, &cache);
    for ([_]damage.Area{ .{ .x0 = 10, .y0 = 15, .x1 = 60, .y1 = 40 }, .{ .x0 = 120, .y0 = 200, .x1 = 200, .y1 = 300 }, .{ .x0 = 0, .y0 = 100, .x1 = 200, .y1 = 110 } }) |area| {
        var px_part: [200 * 300]u32 = @splat(0xff1e1e2e);
        var part: Bitmap = .{ .pixels = &px_part, .width = 200, .height = 300, .stride = 200 };
        try renderArea(testing.allocator, scene, &part, area, &r, &cache);
        var y: usize = @intCast(area.y0);
        while (y < area.y1) : (y += 1) {
            var x: usize = @intCast(area.x0);
            while (x < area.x1) : (x += 1) try testing.expectEqual(px_whole[y * 200 + x], px_part[y * 200 + x]);
        }
    }
}

test "#954: out of memory drawing through a transform is an error, nothing leaked" {
    const tri = [_]path.Segment{ .{ .move = .{ .x = 1, .y = 1 } }, .{ .line = .{ .x = 7, .y = 2 } }, .{ .line = .{ .x = 3, .y = 7 } }, .close };
    const cmds = [_]DrawList.Command{
        through(about(.rotation(0.3), 4, 4)),
        .{ .push_clip = .{ .x = 1, .y = 1, .w = 6, .h = 6 } },
        .{ .rect = .{ .bounds = .{ .x = 1, .y = 1, .w = 5, .h = 4 }, .color = white, .radius = .all(1) } },
        .{ .border = .{ .bounds = .{ .x = 1, .y = 1, .w = 5, .h = 4 }, .color = white, .width = 1 } },
        .{ .line = .{ .from = .{ .x = 1, .y = 1 }, .to = .{ .x = 6, .y = 6 }, .width = 1, .color = white } },
        .{ .shadow = .{ .bounds = .{ .x = 2, .y = 2, .w = 4, .h = 4 }, .color = white, .blur = 2 } },
        .{ .shadow = .{ .bounds = .{ .x = 2, .y = 2, .w = 4, .h = 4 }, .color = white, .blur = 2, .inset = .{ .x = 1, .y = 1 } } },
        .{ .path = .{ .segments = &tri, .paint = .{ .solid = white } } },
        .{ .glyph = .{ .font = 0, .id = 1, .size = 30, .x = 1, .y = 6, .color = white, .synthetic = .{ .bold = true } } },
        .pop_clip,
        .pop_group,
    };
    var t: TestFont = .{};
    defer t.deinit();
    // The cache's own allocations aren't this test's (a turned glyph is
    // its outline, never cached).
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    _ = try cache.addFont(try Font.parse(try t.build(false)));
    // A failing allocator loop, not `checkAllAllocationFailures`: lists
    // grown in place or not (as the heap has room) count differently.
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        const gpa = failing.allocator();
        var r = try Rasterizer.init(testing.allocator, 1, 1);
        defer r.deinit(testing.allocator);
        var px: [W * W]u32 = @splat(black);
        var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
        if (render(gpa, &cmds, &b, &r, &cache)) |_| {
            try testing.expect(!failing.has_induced_failure); // swallowed
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(i > 10);
}

/// #956 test helper: `cmds` drawn whole on a black `w` × `h` bitmap.
fn drawSized(gpa: std.mem.Allocator, w: i32, h: i32, cmds: []const DrawList.Command) ![]u32 {
    const px = try gpa.alloc(u32, @intCast(w * h));
    errdefer gpa.free(px);
    @memset(px, black);
    var b: Bitmap = .{ .pixels = px, .width = w, .height = h, .stride = @intCast(w) };
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    try render(gpa, cmds, &b, &r, &cache);
    return px;
}

test "#956: a backdrop blurs what's beneath within the group; outside it nothing moves" {
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 1.5, .y = 1.5 } } }};
    // White on the left half, black on the right; the group across the edge.
    const cmds = [_]DrawList.Command{
        whiteRect(0, 0, 16, 8),
        .{ .push_group = .{ .bounds = .{ .x = 10, .y = 0, .w = 12, .h = 8 }, .backdrop = &blur } },
        .pop_group,
    };
    const px = try drawSized(testing.allocator, 32, 8, &cmds);
    defer testing.allocator.free(px);
    for (0..8) |y| {
        const row = px[y * 32 ..][0..32];
        // Outside: as drawn.
        for (row[0..10]) |p| try testing.expectEqual(0xffffffff, p);
        for (row[22..]) |p| try testing.expectEqual(black, p);
        // Inside, near the edge: mixed, lighter on the white side.
        try testing.expect(row[15] != 0xffffffff and row[15] != black);
        try testing.expect(row[16] != 0xffffffff and row[16] != black);
        try testing.expect(level8(row[15]) > level8(row[16]));
        // Far from it: as it was (the blur reads past the group's left edge).
        try testing.expectEqual(0xffffffff, row[10]);
        try testing.expectEqual(black, row[21]);
    }
    // Without the backdrop: nothing changes.
    var plain = cmds;
    plain[1].push_group.backdrop = &.{};
    const none = try drawSized(testing.allocator, 32, 8, &plain);
    defer testing.allocator.free(none);
    for (0..8) |y| try testing.expectEqual(0xffffffff, none[y * 32 + 15]);
}

test "#956: a backdrop goes through the group's clip path and opacity; the group draws over it" {
    const steps = [_]DrawList.FilterStep{.{ .op = .{ .saturate = 0 } }};
    var seg: [18]path.Segment = undefined;
    const round = path.roundedRect(&seg, .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .all(4));
    const cmds = [_]DrawList.Command{
        .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .color = .hex(0xff0000) } },
        .{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 8, .h = 8 }, .clip = .{ .segments = round, .paint = .{ .solid = white } }, .backdrop = &steps } },
        .{ .rect = .{ .bounds = .{ .x = 3, .y = 3, .w = 2, .h = 2 }, .color = .hex(0x0000ff) } },
        .pop_group,
    };
    const px = try draw(&cmds);
    // A corner, outside the round clip: red as drawn.
    try testing.expectEqual(0xffff0000, at(px, 0, 0));
    // Inside: gray, and the group's own square over it.
    const g = at(px, 1, 4);
    try testing.expect(g >> 16 & 0xff == g & 0xff and g & 0xff > 0);
    try testing.expectEqual(0xff0000ff, at(px, 4, 4));
    // At half opacity: halfway between red and gray.
    var half = cmds;
    half[1].push_group.opacity = 128;
    const h = at(try draw(&half), 1, 4);
    try testing.expect(h >> 16 & 0xff > h & 0xff and h != 0xffff0000);
}

test "#956: a blur of 1e9 is bounded: the surface's pixels read, as the largest blur drawn" {
    const huge = [_]DrawList.FilterStep{ .{ .op = .{ .blur = .{ .x = 1e9, .y = std.math.inf(f32) } } }, .{ .op = .{ .brightness = std.math.nan(f32) } } };
    const capped = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 1e6, .y = 0 } } }};
    var cmds = [_]DrawList.Command{
        whiteRect(0, 0, 32, 64),
        .{ .push_group = .{ .bounds = .{ .x = -1e9, .y = 8, .w = 2e9, .h = 48 }, .backdrop = &huge } },
        .pop_group,
    };
    const px = try drawSized(testing.allocator, 64, 64, &cmds);
    defer testing.allocator.free(px);
    cmds[1].push_group.backdrop = &capped;
    const same = try drawSized(testing.allocator, 64, 64, &cmds);
    defer testing.allocator.free(same);
    try testing.expectEqualSlices(u32, same, px);
    try testing.expectEqual(0xffffffff, px[0]);
}

/// #956 test scene: a picture (stripes and a disc), a frosted panel over
/// it (a rounded clip, blurred, saturated, brightened, a translucent
/// fill and an edge), a darker one beside it.
fn frostScene(buf: []DrawList.Command, segs: *[2][18]path.Segment, steps: []const DrawList.FilterStep) []DrawList.Command {
    // The background: a frame paints every pixel.
    buf[0] = .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 220, .h = 120 }, .color = .hex(0x1e1e2e) } };
    var n: usize = 1;
    const colors = [_]u24{ 0xe64553, 0xfe640b, 0xdf8e1d, 0x40a02b, 0x179299, 0x1e66f5, 0x8839ef };
    for (colors, 0..) |c, i| {
        buf[n] = .{ .rect = .{ .bounds = .{ .x = @as(f32, @floatFromInt(i)) * 30, .y = 0, .w = 30, .h = 120 }, .color = .hex(c) } };
        n += 1;
    }
    // ponytail: a square, not a disc: a rounded rect drawn in an area
    // cutting its corner differs from it drawn whole (cornersOnly).
    buf[n] = .{ .rect = .{ .bounds = .{ .x = 70, .y = 30, .w = 60, .h = 60 }, .color = .hex(0xffffff) } };
    n += 1;
    const panels = [_]struct { DrawList.Rect, u32 }{ .{ .{ .x = 16, .y = 16, .w = 90, .h = 88 }, 0xffffff60 }, .{ .{ .x = 114, .y = 16, .w = 90, .h = 88 }, 0x11111b70 } };
    for (panels, 0..) |p, i| {
        const box = p[0];
        buf[n] = .{ .push_group = .{ .bounds = box, .clip = .{ .segments = path.roundedRect(&segs[i], box, .all(12)), .paint = .{ .solid = white } }, .backdrop = steps } };
        buf[n + 1] = .{ .rect = .{ .bounds = box, .color = .hexa(@intCast(p[1])), .radius = .all(12) } };
        buf[n + 2] = .{ .border = .{ .bounds = box, .color = .hexa(0xffffff80), .width = 1, .radius = .all(12) } };
        buf[n + 3] = .pop_group;
        n += 4;
    }
    return buf[0..n];
}

const frost_steps = [_]DrawList.FilterStep{
    .{ .op = .{ .blur = .{ .x = 8, .y = 8 } } },
    .{ .op = .{ .saturate = 1.8 } },
    .{ .op = .{ .brightness = 1.1 } },
};

test "golden: #956 frosted panels over a picture" {
    var buf: [32]DrawList.Command = undefined;
    var segs: [2][18]path.Segment = undefined;
    const scene = frostScene(&buf, &segs, &frost_steps);
    const px = try drawSized(testing.allocator, 220, 120, scene);
    defer testing.allocator.free(px);
    try golden.expectMatches(.{ .pixels = px, .width = 220, .height = 120, .stride = 220 }, "software_backdrop");
}

test "#956: a backdrop drawn with threads at hand is the same as on one" {
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    var pool: std.Io.Threaded = .init(testing.allocator, .{});
    defer pool.deinit();
    var threads: Threads = .{ .count = 4, .io = pool.io() };
    defer threads.deinit(testing.allocator);
    var buf: [32]DrawList.Command = undefined;
    var segs: [2][18]path.Segment = undefined;
    const scene = frostScene(&buf, &segs, &frost_steps);
    try expectThreadedSame(scene, 220, 300, .{ .x0 = 0, .y0 = 0, .x1 = 220, .y1 = 300 }, &cache, &threads);
    try expectThreadedSame(scene, 220, 300, .{ .x0 = 0, .y0 = 10, .x1 = 220, .y1 = 110 }, &cache, &threads);
}

test "#956: a frame redrawn where damage says, under and around a backdrop, is the frame drawn whole" {
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var buf: [32]DrawList.Command = undefined;
    var segs: [2][18]path.Segment = undefined;
    const before = frostScene(&buf, &segs, &frost_steps);
    const screen: damage.Area = .{ .x0 = 0, .y0 = 0, .x1 = 220, .y1 = 120 };
    // A change beneath the first panel, just outside it; one inside the
    // second; one far from both (a merged area then crosses a panel).
    const changes = [_]struct { usize, DrawList.Command }{
        .{ 1, .{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 12, .h = 120 }, .color = .hex(0x000000) } } },
        .{ 14, .{ .rect = .{ .bounds = .{ .x = 114, .y = 16, .w = 90, .h = 88 }, .color = .hexa(0xff000040), .radius = .all(12) } } },
        .{ 7, .{ .rect = .{ .bounds = .{ .x = 180, .y = 110, .w = 10, .h = 10 }, .color = .hex(0x000000) } } },
    };
    for (changes) |ch| {
        var after_buf = buf;
        const after = after_buf[0..before.len];
        after[ch[0]] = ch[1];
        const whole = try drawSized(testing.allocator, 220, 120, after);
        defer testing.allocator.free(whole);
        const part = try drawSized(testing.allocator, 220, 120, before);
        defer testing.allocator.free(part);
        var b: Bitmap = .{ .pixels = part, .width = 220, .height = 120, .stride = 220 };
        const region = damage.diff(before, after, screen, &.{}) orelse return error.NoDamage;
        for (region.slice()) |a| try renderArea(testing.allocator, after, &b, a, &r, &cache);
        try testing.expectEqualSlices(u32, whole, part);
    }
}

test "#956: out of memory drawing a backdrop is an error, nothing leaked" {
    const steps = [_]DrawList.FilterStep{ .{ .op = .{ .blur = .{ .x = 1, .y = 1 } } }, .{ .op = .{ .saturate = 0.5 } } };
    const cmds = [_]DrawList.Command{
        whiteRect(0, 0, 4, 8),
        .{ .push_group = .{ .bounds = .{ .x = 2, .y = 2, .w = 4, .h = 4 }, .backdrop = &steps } },
        whiteRect(3, 3, 1, 1),
        .pop_group,
    };
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        if (draw2(failing.allocator(), &cmds)) |_| {
            try testing.expect(!failing.has_induced_failure);
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    // The layer, the copy beneath and the filter's working memory.
    try testing.expect(i >= 3);
}

/// `draw` through `gpa`.
fn draw2(gpa: std.mem.Allocator, cmds: []const DrawList.Command) !void {
    var r = try Rasterizer.init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    var px: [W * W]u32 = @splat(black);
    var b: Bitmap = .{ .pixels = &px, .width = W, .height = W, .stride = W };
    try render(gpa, cmds, &b, &r, &cache);
}

test "#1156: a wide backdrop blur worked out shrunk is within a few levels of the whole one" {
    const gpa = std.testing.allocator;
    const w = 256;
    const h = 192;
    var whole: [w * h]u32 = undefined;
    // Bars and a diagonal: edges a blur smooths away.
    for (0..h) |y| for (0..w) |x| {
        const r: u32 = if ((x / 12) % 2 == 0) 230 else 30;
        const g: u32 = @intCast((x + y) * 255 / (w + h));
        whole[y * w + x] = 0xff000000 | r << 16 | g << 8 | 120;
    };
    var shrunk = whole;
    const steps = [_]DrawList.FilterStep{ .{ .op = .{ .blur = .{ .x = 16, .y = 16 } } }, .{ .op = .{ .saturate = 1.6 } } };
    try filters.apply(gpa, &whole, w, h, &steps, 1);
    const k = shrinkFor(&steps);
    try std.testing.expectEqual(@as(usize, 4), k);
    const lw = (w + k - 1) / k;
    const lh = (h + k - 1) / k;
    const low = try gpa.alloc(u32, lw * lh);
    defer gpa.free(low);
    shrink(&shrunk, w, h, low, lw, lh, k);
    try filters.apply(gpa, low, lw, lh, &steps, 1 / @as(f32, @floatFromInt(k)));
    grow(low, lw, lh, &shrunk, w, h, k);
    // What frost puts on screen lies 3σ inside what it reads (but at the
    // window's edge): there within 6 levels of 255 (1 from 4σ). At the edge itself,
    // where both fade into nothing their own way, within 6%.
    var worst: u32 = 0;
    var edge: u32 = 0;
    for (0..h) |y| for (0..w) |x| {
        const a = whole[y * w + x];
        const b = shrunk[y * w + x];
        inline for (0..4) |c| {
            const sa = a >> (8 * c) & 0xff;
            const sb = b >> (8 * c) & 0xff;
            const dd = if (sa > sb) sa - sb else sb - sa;
            const inner = x >= 48 and y >= 48 and x < w - 48 and y < h - 48;
            if (inner) worst = @max(worst, dd) else edge = @max(edge, dd);
        }
    };
    try std.testing.expect(worst <= 6);
    try std.testing.expect(edge <= 16);
    // Narrow blurs and other steps: not shrunk.
    try std.testing.expectEqual(@as(usize, 1), shrinkFor(&.{.{ .op = .{ .blur = .{ .x = 4, .y = 4 } } }}));
    try std.testing.expectEqual(@as(usize, 1), shrinkFor(&.{ .{ .op = .{ .blur = .{ .x = 20, .y = 20 } } }, .{ .op = .{ .offset = .{ .x = 1, .y = 0 } } } }));
    try std.testing.expectEqual(@as(usize, 1), shrinkFor(&.{.{ .op = .{ .blur = .{ .x = std.math.nan(f32), .y = 20 } } }}));
    try std.testing.expectEqual(@as(usize, max_shrink), shrinkFor(&.{.{ .op = .{ .blur = .{ .x = 1000, .y = 1000 } } }}));
}
