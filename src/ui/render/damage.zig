// SPDX-License-Identifier: MIT

//! Dirty rectangles: which pixels a frame changes. `diff` compares two
//! draw lists command by command; what differs (with the clip each
//! command draws under) is damage: the pixels those commands cover, in the
//! old list and the new one. Only that area needs repainting, and only
//! that area is reported to the compositor (wl_surface.damage_buffer,
//! https://wayland.app/protocols/wayland#wl_surface:request:damage_buffer).
//!
//! Images are compared by their pixels (a hash). `Tracker` keeps each
//! frame's hashes, so an image rebuilt in the same memory with new
//! contents is still seen to change; a direct `diff` hashes both lists
//! when called, so its caller keeps the old pixels until then.
//!
//! Damage is a `Region`: a few rectangles, so two far-apart changes (a
//! caret and a status bar clock) repaint two small areas, not everything
//! between them. Rectangles that overlap or nearly touch are merged;
//! past `Region.max_areas` the pair wasting the fewest pixels is.
//! wl_surface.damage_buffer takes any number of them.
//!
//! `Tracker` adds double buffering: the buffer drawn now last showed the
//! frame before the previous one, so it also repaints what changed while
//! the other buffer was on screen.

const std = @import("std");
const path = @import("path.zig");
const subtree = @import("transform.zig");
const DrawList = @import("DrawList.zig");
const filters = @import("filter.zig");
const Command = DrawList.Command;
const FontStyle = DrawList.FontStyle;
const Font = @import("../font/Font.zig");
const raster = @import("../font/rasterize.zig");
const bitmapRect = @import("../font/GlyphCache.zig").bitmapRect;

/// Pixels [x0, x1) × [y0, y1).
pub const Area = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    /// The smallest area holding both (`a` may be none).
    pub fn join(a: ?Area, b: Area) Area {
        const x = a orelse return b;
        return .{ .x0 = @min(x.x0, b.x0), .y0 = @min(x.y0, b.y0), .x1 = @max(x.x1, b.x1), .y1 = @max(x.y1, b.y1) };
    }

    /// Where both overlap, or null.
    pub fn meet(a: Area, b: Area) ?Area {
        const r: Area = .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
        return if (r.x0 < r.x1 and r.y0 < r.y1) r else null;
    }

    /// The pixels a rect touches, edges rounded outward.
    pub fn around(rc: DrawList.Rect) Area {
        return .{ .x0 = pixel(@floor(rc.x)), .y0 = pixel(@floor(rc.y)), .x1 = pixel(@ceil(rc.x + rc.w)), .y1 = pixel(@ceil(rc.y + rc.h)) };
    }
};

/// A few areas, together what changed. Areas may overlap.
pub const Region = struct {
    /// One spare: an area is added before the cheapest pair merges.
    areas: [max_areas + 1]Area = undefined,
    len: usize = 0,

    /// Most areas kept: more cost a render pass and a request each.
    pub const max_areas = 4;
    /// Two areas merge when that paints at most this many pixels more
    /// than painting them apart (a 64×64 square).
    pub const merge_waste = 64 * 64;

    /// The areas.
    pub fn slice(r: *const Region) []const Area {
        return r.areas[0..r.len];
    }

    /// Adds `a` (nothing if empty), merging what's cheap to merge.
    pub fn add(r: *Region, a: Area) void {
        if (a.x0 >= a.x1 or a.y0 >= a.y1) return;
        r.areas[r.len] = a;
        r.len += 1;
        // Merge the cheapest pair while it's cheap, or while over the
        // cap; merging can make another pair cheap.
        while (r.len > 1) {
            var bi: usize = 0;
            var bj: usize = 1;
            for (0..r.len) |i| for (i + 1..r.len) |j| if (waste(r.areas[i], r.areas[j]) < waste(r.areas[bi], r.areas[bj])) {
                bi = i;
                bj = j;
            };
            if (waste(r.areas[bi], r.areas[bj]) > merge_waste and r.len <= max_areas) break;
            r.areas[bi] = .join(r.areas[bi], r.areas[bj]);
            r.areas[bj] = r.areas[r.len - 1];
            r.len -= 1;
        }
    }

    /// Adds every area of `o`.
    pub fn addRegion(r: *Region, o: Region) void {
        for (o.slice()) |a| r.add(a);
    }

    /// The smallest area holding them all; null when empty.
    pub fn bounds(r: *const Region) ?Area {
        var all: ?Area = null;
        for (r.slice()) |a| all = .join(all, a);
        return all;
    }

    /// Pixels painted, overlaps counted twice (for logging).
    pub fn pixels(r: *const Region) u64 {
        var n: u64 = 0;
        for (r.slice()) |a| n += size(a);
        return n;
    }

    /// Pixels painted merging `a` and `b` beyond what painting them
    /// apart would.
    fn waste(a: Area, b: Area) u64 {
        const both = size(a) + size(b) - if (a.meet(b)) |m| size(m) else 0;
        return size(.join(a, b)) -| both;
    }

    fn size(a: Area) u64 {
        return @as(u64, @intCast(a.x1 - a.x0)) * @as(u64, @intCast(a.y1 - a.y0));
    }

    /// A region of one area.
    pub fn of(a: Area) Region {
        var r: Region = .{};
        r.add(a);
        return r;
    }
};

/// A clip's exact edges in pixels, [x0, x1) × [y0, y1): what the
/// renderer clips to, partly covering the pixels its fractional edges
/// cross.
pub const Edges = struct {
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,

    /// `rc` within `e`, each edge `snap`ped.
    pub fn cut(e: Edges, rc: DrawList.Rect) Edges {
        return .{
            .x0 = @max(e.x0, snap(rc.x)),
            .y0 = @max(e.y0, snap(rc.y)),
            .x1 = @min(e.x1, snap(rc.x + rc.w)),
            .y1 = @min(e.y1, snap(rc.y + rc.h)),
        };
    }

    /// The pixels the edges touch (rounded outward), within `within`.
    pub fn span(e: Edges, within: Area) Area {
        const x0 = @max(within.x0, pixel(@floor(e.x0)));
        const y0 = @max(within.y0, pixel(@floor(e.y0)));
        return .{ .x0 = x0, .y0 = y0, .x1 = @max(x0, @min(within.x1, pixel(@ceil(e.x1)))), .y1 = @max(y0, @min(within.y1, pixel(@ceil(e.y1)))) };
    }

    /// Whole-pixel edges of `a`.
    pub fn of(a: Area) Edges {
        return .{ .x0 = @floatFromInt(a.x0), .y0 = @floatFromInt(a.y0), .x1 = @floatFromInt(a.x1), .y1 = @floatFromInt(a.y1) };
    }
};

/// A clip edge within 1/512 px of a whole pixel is on it: its coverage
/// would round to none or all anyway, and float sums of scaled layouts
/// (8 × 1.25 + 0.1 …) land that close to whole pixels all the time.
pub fn snap(v: f32) f32 {
    const r = @round(v);
    return if (@abs(v - r) < 1.0 / 512.0) r else v;
}

fn pixel(v: f32) i32 {
    return @intFromFloat(std.math.clamp(v, -1e9, 1e9));
}

/// Deepest clip nesting followed; deeper lists count as all damaged.
const max_clips = 64;

/// What changes on `screen` going from `prev` to `cur`: null when they
/// draw the same. The common head is skipped and the rest lined up from
/// the end, so commands put in or taken out in one place (a glyph typed)
/// damage only themselves; the rest is compared pair by pair, clips
/// included.
// ponytail: commands put in at one place and taken out at another, or
// moved, damage everything between; match by widget id once the draw
// list carries them.
pub fn diff(prev: []const Command, cur: []const Command, screen: Area, fonts: []const Font) ?Region {
    return diffWith(prev, null, cur, screen, fonts);
}

/// What a tracker keeps of a command it drew: its image or path hash and
/// the area it may draw, worked out while its borrowed pixels and
/// segments were alive.
const Kept = struct { sum: u64, area: ?Area };

/// `diff`, with what was kept of `prev` (its pixels and segments may be
/// gone), or null to work it out now.
///
/// The common head of the two lists is skipped; the rest is lined up
/// from the end, so commands put in or taken out (a glyph typed) damage
/// only themselves, not every command after them: they're taken to be
/// where the heads part.
fn diffWith(prev: []const Command, prev_kept: ?[]const Kept, cur: []const Command, screen: Area, fonts: []const Font) ?Region {
    var old: Clips = .init(screen);
    var new: Clips = .init(screen);
    var damage: Region = .{};
    const same_at = struct {
        fn f(p: []const Command, kept: ?[]const Kept, c: []const Command, i: usize, j: usize) bool {
            return sameCommand(p[i], if (kept) |x| x[i].sum else sum(p[i]), c[j]);
        }
    }.f;
    const prev_area = struct {
        fn f(p: []const Command, kept: ?[]const Kept, i: usize, fs: []const Font) ?Area {
            return if (kept) |x| x[i].area else bounds(p[i], fs);
        }
    }.f;
    // The common head: the same commands under the same clips.
    var head: usize = 0;
    while (head < prev.len and head < cur.len and same_at(prev, prev_kept, cur, head, head)) : (head += 1) {
        old.follow(prev[head]) catch return .of(screen);
        new.follow(cur[head]) catch return .of(screen);
    }
    // The rest lined up from the end: the longer list's extra commands
    // are the ones put in (or taken out) where the heads part, damaged
    // where they draw; the others are compared pair by pair.
    const extra_prev = (prev.len - head) -| (cur.len - head);
    const extra_cur = (cur.len - head) -| (prev.len - head);
    for (prev[head..][0..extra_prev], head..) |c, i| {
        const clip = old.clip;
        const spread = old.spread;
        const placed = old.place(prev_area(prev, prev_kept, i, fonts));
        old.follow(c) catch return .of(screen);
        if (placed) |area| if (area.meet(clip)) |hit| damage.add(spread orelse hit);
    }
    for (cur[head..][0..extra_cur]) |c| {
        const clip = new.clip;
        const spread = new.spread;
        const placed = new.place(bounds(c, fonts));
        new.follow(c) catch return .of(screen);
        if (placed) |area| if (area.meet(clip)) |hit| damage.add(spread orelse hit);
    }
    const from_prev = head + extra_prev;
    const from_cur = head + extra_cur;
    for (prev[from_prev..], cur[from_cur..], from_prev..) |a, b, i| {
        const clip_a = old.clip;
        const clip_b = new.clip;
        const spread_a = old.spread;
        const spread_b = new.spread;
        const same_clip = old.same(new);
        const placed_a = old.place(prev_area(prev, prev_kept, i, fonts));
        const placed_b = new.place(bounds(b, fonts));
        old.follow(a) catch return .of(screen);
        new.follow(b) catch return .of(screen);
        if (same_clip and sameCommand(a, if (prev_kept) |x| x[i].sum else sum(a), b)) continue;
        if (placed_a) |area| if (area.meet(clip_a)) |hit| damage.add(spread_a orelse hit);
        if (placed_b) |area| if (area.meet(clip_b)) |hit| damage.add(spread_b orelse hit);
    }
    if (old.depth != 0 or new.depth != 0) return .of(screen);
    if (damage.len == 0) return null;
    frosted(&damage, cur, screen);
    return damage;
}

/// #956: a backdrop group shows what's beneath it as far as its steps
/// read (`filter.reach`), and the renderer reads that only inside the
/// area it draws. So an area touching that reach grows to hold all of
/// it: a change beneath (or near) the group repaints it, and the group
/// is drawn whole. Areas only grow, so each group is added once;
/// `cmds` that don't nest are all of `screen`.
fn frosted(r: *Region, cmds: []const Command, screen: Area) void {
    const any = for (cmds) |c| {
        if (c == .push_group and c.push_group.backdrop.len > 0) break true;
    } else false;
    if (!any) return;
    while (true) {
        var grew = false;
        var c: Clips = .init(screen);
        for (cmds) |cmd| {
            c.follow(cmd) catch {
                r.* = .of(screen);
                return;
            };
            if (cmd != .push_group or cmd.push_group.backdrop.len == 0 or c.hidden) continue;
            const m: i32 = @intFromFloat(@ceil(filters.reach(cmd.push_group.backdrop)) + 1);
            const reads = Area.meet(.{ .x0 = c.clip.x0 -| m, .y0 = c.clip.y0 -| m, .x1 = c.clip.x1 +| m, .y1 = c.clip.y1 +| m }, screen) orelse continue;
            var touched = false;
            var held = false;
            for (r.slice()) |a| {
                touched = touched or a.meet(reads) != null;
                held = held or (a.x0 <= reads.x0 and a.y0 <= reads.y0 and a.x1 >= reads.x1 and a.y1 >= reads.y1);
            }
            if (touched and !held) {
                r.add(reads);
                grew = true;
            }
        }
        if (!grew) return;
    }
}

/// Whether `a` (with image or path hash `a_sum`) draws the same as `b`.
/// A path is compared by its hash alone: its slices may be gone.
fn sameCommand(a: Command, a_sum: u64, b: Command) bool {
    if (a == .path or b == .path) return a == .path and b == .path and a_sum == sum(b);
    if (a == .push_group or b == .push_group) return a == .push_group and b == .push_group and a_sum == sum(b);
    if (a == .image and b == .image) {
        const x = a.image;
        const y = b.image;
        return std.meta.eql(x.bounds, y.bounds) and x.pixel_width == y.pixel_width and x.pixel_height == y.pixel_height and
            x.filter == y.filter and a_sum == sum(b);
    }
    return std.meta.eql(a, b);
}

/// A hash of an image command's pixels, or of all a path draws; 0 for
/// other commands.
fn sum(cmd: Command) u64 {
    if (cmd == .path) return path.hash(cmd.path);
    if (cmd == .push_group) {
        const g = cmd.push_group;
        var h = std.hash.Wyhash.init(0x6a);
        h.update(std.mem.asBytes(&[4]f32{ g.bounds.x, g.bounds.y, g.bounds.w, g.bounds.h }));
        h.update(&.{ g.opacity, @intFromBool(g.clip != null), @backingInt(g.mask), @backingInt(g.blend) });
        if (g.clip) |c| h.update(std.mem.asBytes(&path.hash(c)));
        for (g.filter) |st| hashStep(&h, st);
        if (g.filter.len > 0) h.update(std.mem.asBytes(&g.filter_scale));
        if (g.transform) |t| h.update(std.mem.asBytes(&t));
        for (g.backdrop) |st| hashStep(&h, st);
        return h.final();
    }
    if (cmd != .image) return 0;
    const c = cmd.image;
    const n = @min(c.pixels.len, c.pixel_width * c.pixel_height);
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.sliceAsBytes(c.pixels[0..n]));
    // The Tracker keeps hashes only: the transform goes in it.
    if (c.transform) |t| h.update(std.mem.asBytes(&t));
    return h.final();
}

/// A filter step into `h`, field by field (its union has padding).
fn hashStep(h: *std.hash.Wyhash, st: DrawList.FilterStep) void {
    const input = struct {
        fn f(hh: *std.hash.Wyhash, in: DrawList.FilterInput) void {
            hh.update(&.{ @backingInt(in), if (in == .result) in.result else 0 });
        }
    }.f;
    input(h, st.in);
    input(h, st.in2);
    h.update(&.{@backingInt(st.op)});
    switch (st.op) {
        .blur => |b| h.update(std.mem.asBytes(&[2]f32{ b.x, b.y })),
        .offset => |o| h.update(std.mem.asBytes(&[2]f32{ o.x, o.y })),
        .flood => |c| h.update(&.{ c.r, c.g, c.b, c.a }),
        .drop_shadow => |d| {
            h.update(std.mem.asBytes(&[4]f32{ d.dx, d.dy, d.x, d.y }));
            h.update(&.{ d.color.r, d.color.g, d.color.b, d.color.a });
        },
        .merge => |m| {
            h.update(&.{m.len});
            for (m.inputs[0..@min(m.len, DrawList.max_merge)]) |in| input(h, in);
        },
        .composite => |op| h.update(&.{@backingInt(op)}),
        .saturate, .brightness => |v| h.update(std.mem.asBytes(&v)),
    }
}

/// The clip stack while walking a list, as the renderer keeps it: the
/// pixels a clip touches (its fractional edges' too) and its exact
/// edges, so a clip moved within a pixel is a change.
const Clips = struct {
    clip: Area,
    edges: Edges,
    /// Inside a filtered group: all it shows (a blur reaches past what
    /// changed), what a change in it damages.
    spread: ?Area = null,
    /// #954: inside groups drawn through transforms: from their space to
    /// pixels; `hidden` past one that isn't drawn through.
    t: ?path.Transform = null,
    hidden: bool = false,
    stack: [max_clips]struct { Area, Edges, ?Area, ?path.Transform, bool } = undefined,
    depth: usize = 0,

    /// Where an area in the current space lands in pixels; null when
    /// nothing there draws.
    fn place(c: *const Clips, a: ?Area) ?Area {
        if (c.hidden) return null;
        const x = a orelse return null;
        const t = c.t orelse return x;
        return subtree.areaThrough(t, x);
    }

    fn init(screen: Area) Clips {
        return .{ .clip = screen, .edges = .of(screen) };
    }

    fn follow(c: *Clips, cmd: Command) error{UnbalancedClip}!void {
        switch (cmd) {
            .push_clip => |rc| {
                if (c.depth == max_clips) return error.UnbalancedClip;
                c.stack[c.depth] = .{ c.clip, c.edges, c.spread, c.t, c.hidden };
                c.depth += 1;
                // Through a turn: the box holding it (a superset).
                c.edges = c.edges.cut(if (c.t) |t| subtree.rectThrough(t, rc) else rc);
                c.clip = c.edges.span(c.clip);
            },
            // The renderer rounds a group's rect to whole pixels; through
            // a transform, out (`transform.flatten`'s bounds).
            .push_group => |g| {
                const b = if (c.t) |t| subtree.rectThrough(t, g.bounds) else g.bounds;
                const out = c.t != null;
                const x0 = if (out) @floor(b.x) else @round(b.x);
                const y0 = if (out) @floor(b.y) else @round(b.y);
                const x1 = if (out) @ceil(b.x + b.w) else @round(b.x + b.w);
                const y1 = if (out) @ceil(b.y + b.h) else @round(b.y + b.h);
                if (c.depth == max_clips) return error.UnbalancedClip;
                c.stack[c.depth] = .{ c.clip, c.edges, c.spread, c.t, c.hidden };
                c.depth += 1;
                c.edges = c.edges.cut(.{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 });
                c.clip = c.edges.span(c.clip);
                if (g.filter.len > 0 and c.spread == null) c.spread = c.clip;
                if (g.transform) |gt| {
                    const now = if (c.t) |t| gt.then(t) else gt;
                    if (!subtree.usable(gt) or !subtree.usable(now)) c.hidden = true;
                    c.t = now;
                }
            },
            .pop_clip, .pop_group => {
                if (c.depth == 0) return error.UnbalancedClip;
                c.depth -= 1;
                c.clip, c.edges, c.spread, c.t, c.hidden = c.stack[c.depth];
            },
            else => {},
        }
    }

    /// The same clip, reached through the same clips: each soft clip's
    /// edge pixels are mixed back at its pop by its own coverage, so an
    /// outer clip moved changes what draws under the inner one.
    fn same(a: Clips, b: Clips) bool {
        if (a.depth != b.depth or !std.meta.eql(a.clip, b.clip) or !std.meta.eql(a.edges, b.edges) or
            !std.meta.eql(a.t, b.t) or a.hidden != b.hidden) return false;
        for (a.stack[0..a.depth], b.stack[0..b.depth]) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

/// The pixels `cmd` may change, or null for none (clip commands).
/// `fonts` are the renderer's, by glyph command font id.
pub fn bounds(cmd: Command, fonts: []const Font) ?Area {
    return switch (cmd) {
        .rect => |c| .around(c.bounds),
        .border => |c| .around(c.bounds),
        // An inset shadow draws inside its box alone.
        .shadow => |c| if (c.inset != null) .around(c.bounds) else blk: {
            const reach = c.spread + 1.5 * @max(0, c.blur); // spread, then 3 sigma
            break :blk .around(.{ .x = c.bounds.x - reach, .y = c.bounds.y - reach, .w = c.bounds.w + 2 * reach, .h = c.bounds.h + 2 * reach });
        },
        .line => |c| blk: {
            const half = c.width / 2;
            break :blk .around(.{
                .x = @min(c.from.x, c.to.x) - half,
                .y = @min(c.from.y, c.to.y) - half,
                .w = @abs(c.to.x - c.from.x) + c.width,
                .h = @abs(c.to.y - c.from.y) + c.width,
            });
        },
        .image => |c| .around(c.bounds),
        .path => |c| if (path.bounds(c)) |r| .around(r) else null,
        .glyph => |c| glyphBounds(c.font, c.id, c.size, c.x, c.y, c.synthetic, fonts),
        // A group changed (its opacity, its clip) changes all it draws.
        .push_group => |g| .around(g.bounds),
        .push_clip, .pop_clip, .pop_group, .end_mask => null,
    };
}

/// A glyph's box from its outline's bounds (`glyf` header), scaled, plus
/// a pixel each way for anti-aliasing and the quarter-pixel pen. Up and
/// down it reaches both the unhinted and the hinted outline (the glyph
/// cache's `hint_max_px` isn't known here): at most a row more than
/// either. Without the font, a box around the pen big enough for any
/// sane glyph.
fn glyphBounds(font: u16, glyph: u16, size: f32, x: f32, y: f32, synthetic: FontStyle, fonts: []const Font) Area {
    if (font < fonts.len) {
        const f = &fonts[font];
        // At the size the glyph cache draws: whole 1/64 px.
        const drawn = @round(size * 64) / 64;
        // A bitmap glyph: the image of the strike drawn at that size, as
        // the glyph cache places it, in pixels, plus one each way.
        // (The glyph cache draws a COLR glyph before its image: so here.)
        if (!f.colorPaint(glyph) and f.colorLayers(glyph) == null) if (f.colorBitmap(glyph, drawn)) |b| {
            const r = bitmapRect(b, drawn, x);
            return .around(.{ .x = r.x - 1, .y = y + r.y - 1, .w = r.w + 2, .h = r.h + 2 });
        };
        const box = f.glyphBox(glyph) orelse return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }; // no ink
        const k = drawn / @as(f32, @floatFromInt(f.units_per_em));
        const k_hinted = raster.scaleY(f, drawn, true);
        const y_max: f32 = @floatFromInt(box.y_max);
        const y_min: f32 = @floatFromInt(box.y_min);
        // A synthetic italic leans the box: its top right, its bottom
        // left; a synthetic bold widens it to the right.
        const slant: f32 = if (synthetic.italic) raster.italic_slant else 0;
        const x0 = x + (@as(f32, @floatFromInt(box.x_min)) + slant * @min(0, y_min)) * k - 1;
        const x1 = x + (@as(f32, @floatFromInt(box.x_max)) + slant * @max(0, y_max)) * k + 1 +
            if (synthetic.bold) @ceil(raster.boldStrength(drawn)) else 0;
        const y0 = y - @max(y_max * k, y_max * k_hinted) - 1;
        const y1 = y - @min(y_min * k, y_min * k_hinted) + 1;
        return .around(.{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 });
    }
    return .around(.{ .x = x - 4 * size, .y = y - 4 * size, .w = 9 * size, .h = 8 * size });
}

/// Damage across frames for a window with two buffers.
pub const Tracker = struct {
    /// The last frame's commands, and what was kept of each (`Kept`:
    /// their pixels and segments may be gone by the next frame).
    prev: std.ArrayList(Command) = .empty,
    kept: std.ArrayList(Kept) = .empty,
    width: i32 = -1,
    height: i32 = -1,
    /// What each buffer missed while the other was shown.
    owed: [2]Region = .{ .{}, .{} },

    /// Frees the tracker's lists.
    pub fn deinit(t: *Tracker, gpa: std.mem.Allocator) void {
        t.prev.deinit(gpa);
        t.kept.deinit(gpa);
    }

    /// How damage is worked out.
    pub const Options = struct {
        /// Repaint and show everything (the window has state to commit,
        /// like a new scale at the same pixel size).
        force: bool = false,
        /// The renderer's fonts, for glyph bounds.
        fonts: []const Font = &.{},
    };

    /// What to repaint in `buffer` (`width` × `height` pixels) to show
    /// `cmds`, or null when they look like the last frame: nothing to
    /// draw or show. A new size repaints everything.
    pub fn next(t: *Tracker, gpa: std.mem.Allocator, cmds: []const Command, buffer: u1, width: i32, height: i32, opts: Options) error{OutOfMemory}!?Region {
        const whole: Area = .{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
        var change: ?Region = null;
        if (width != t.width or height != t.height or opts.force) {
            // New buffers (the window recreates them): nothing in either.
            t.width = width;
            t.height = height;
            t.owed = .{ .of(whole), .of(whole) };
            change = .of(whole);
        } else change = diffWith(t.prev.items, t.kept.items, cmds, whole, opts.fonts);
        // Room for both first: out of memory, the last frame stays known.
        try t.prev.ensureTotalCapacity(gpa, cmds.len);
        try t.kept.ensureTotalCapacity(gpa, cmds.len);
        t.prev.clearRetainingCapacity();
        t.kept.clearRetainingCapacity();
        t.prev.appendSliceAssumeCapacity(cmds);
        for (cmds) |c| t.kept.appendAssumeCapacity(.{ .sum = sum(c), .area = bounds(c, opts.fonts) });
        const c = change orelse return null;
        var area = t.owed[buffer];
        area.addRegion(c);
        // Merged with what this buffer missed, an area may reach a
        // backdrop it didn't.
        frosted(&area, cmds, whole);
        t.owed[buffer] = .{};
        t.owed[1 - buffer].addRegion(c);
        return area;
    }
};

const testing = std.testing;
const Color = @import("color.zig").Color;

const test_screen: Area = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 80 };
const white = Color.hex(0xffffff);

/// The one area of `r`.
fn one(r: ?Region) !Area {
    const x = r orelse return error.NoDamage;
    try testing.expectEqual(1, x.len);
    return x.areas[0];
}

fn rect(x: f32, y: f32, w: f32, h: f32) Command {
    return .{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = w, .h = h }, .color = white } };
}

test "the same list damages nothing" {
    const list = [_]Command{ rect(0, 0, 100, 80), rect(10, 10, 5, 5) };
    try testing.expectEqual(null, diff(&list, &list, test_screen, &.{}));
}

test "a changed command damages where it was and where it is" {
    const before = [_]Command{ rect(0, 0, 100, 80), rect(10, 10, 5, 5) };
    const after = [_]Command{ rect(0, 0, 100, 80), rect(30, 20, 5.5, 5) };
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 36, .y1 = 25 }, try one(diff(&before, &after, test_screen, &.{})));
}

test "added and removed commands damage what they cover, within the screen" {
    const short = [_]Command{rect(0, 0, 100, 80)};
    const long = [_]Command{ rect(0, 0, 100, 80), rect(90, 70, 20, 20) };
    try testing.expectEqual(Area{ .x0 = 90, .y0 = 70, .x1 = 100, .y1 = 80 }, try one(diff(&short, &long, test_screen, &.{})));
    try testing.expectEqual(Area{ .x0 = 90, .y0 = 70, .x1 = 100, .y1 = 80 }, try one(diff(&long, &short, test_screen, &.{})));
}

test "a command put in or taken out damages only it, not every command after it" {
    var before: [40]Command = undefined;
    for (&before, 0..) |*c, k| c.* = rect(@floatFromInt(k * 2), @floatFromInt(k * 2), 1, 1);
    var after: [41]Command = undefined;
    @memcpy(after[0..20], before[0..20]);
    after[20] = rect(5, 70, 1, 1); // a glyph typed in a line
    @memcpy(after[21..], before[20..]);
    try testing.expectEqual(Area{ .x0 = 5, .y0 = 70, .x1 = 6, .y1 = 71 }, try one(diff(&before, &after, test_screen, &.{})));
    try testing.expectEqual(Area{ .x0 = 5, .y0 = 70, .x1 = 6, .y1 = 71 }, try one(diff(&after, &before, test_screen, &.{})));
}

test "a glyph typed and the caret drawn after the text moved: only the two damaged" {
    var before: [40]Command = undefined;
    for (before[0..39], 0..) |*c, k| c.* = rect(@floatFromInt(k * 2), @floatFromInt(k * 2), 1, 1);
    before[39] = rect(50, 10, 1, 5); // the caret
    var after: [41]Command = undefined;
    @memcpy(after[0..20], before[0..20]);
    after[20] = rect(52, 10, 1, 1); // the glyph typed
    @memcpy(after[21..40], before[20..39]);
    after[40] = rect(54, 10, 1, 5); // the caret, moved on
    try testing.expectEqual(Area{ .x0 = 50, .y0 = 10, .x1 = 55, .y1 = 15 }, (diff(&before, &after, test_screen, &.{}) orelse return error.NoDamage).bounds());
}

test "commands after a clip put in are damaged where they draw differently" {
    const before = [_]Command{ rect(0, 0, 1, 1), rect(10, 10, 5, 5), rect(40, 40, 5, 5) };
    // The same commands, the last two now under a clip.
    const after = [_]Command{ rect(0, 0, 1, 1), .{ .push_clip = .{ .x = 0, .y = 0, .w = 12, .h = 100 } }, rect(10, 10, 5, 5), rect(40, 40, 5, 5), .pop_clip };
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 45, .y1 = 45 }, (diff(&before, &after, test_screen, &.{}) orelse return error.NoDamage).bounds());
}

test "a changed clip damages what draws under it, clipped" {
    const before = [_]Command{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 20, .h = 20 } }, rect(0, 0, 50, 50), .pop_clip };
    const after = [_]Command{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 30, .h = 20 } }, rect(0, 0, 50, 50), .pop_clip };
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 30, .y1 = 20 }, try one(diff(&before, &after, test_screen, &.{})));
    // Unbalanced or too deep: everything.
    try testing.expectEqual(test_screen, try one(diff(&.{}, &.{.pop_clip}, test_screen, &.{})));
}

test "a clip moved by a fraction damages its edge pixels, though it covers the same ones" {
    const before = [_]Command{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 20.25, .h = 20 } }, rect(0, 0, 50, 50), .pop_clip };
    const after = [_]Command{ .{ .push_clip = .{ .x = 0, .y = 0, .w = 20.45, .h = 20 } }, rect(0, 0, 50, 50), .pop_clip };
    // Drawn clipped to pixels 0..21: the edge pixel (20) in part.
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 21, .y1 = 20 }, try one(diff(&before, &after, test_screen, &.{})));
}

test "bounds reach as far as each command draws" {
    try testing.expectEqual(Area{ .x0 = 1, .y0 = 2, .x1 = 5, .y1 = 7 }, bounds(rect(1.5, 2, 3, 4.5), &.{}).?);
    // A shadow: grown by the spread, then 3 sigma (blur / 2) of blur.
    const shadow: Command = .{ .shadow = .{ .bounds = .{ .x = 20, .y = 20, .w = 10, .h = 10 }, .color = white, .blur = 4, .spread = 1 } };
    try testing.expectEqual(Area{ .x0 = 13, .y0 = 13, .x1 = 37, .y1 = 37 }, bounds(shadow, &.{}).?);
    // A line: its ends, padded by half its width.
    const line: Command = .{ .line = .{ .from = .{ .x = 10, .y = 10 }, .to = .{ .x = 20, .y = 10 }, .width = 2, .color = white } };
    try testing.expectEqual(Area{ .x0 = 9, .y0 = 9, .x1 = 21, .y1 = 11 }, bounds(line, &.{}).?);
    // A glyph: generously around the pen (accents above, descenders
    // below, wide glyphs to the right).
    const glyph: Command = .{ .glyph = .{ .font = 0, .id = 1, .size = 10, .x = 50, .y = 40, .color = white } };
    const g = bounds(glyph, &.{}).?;
    try testing.expect(g.x0 <= 50 - 5 and g.x1 >= 50 + 15 and g.y0 <= 40 - 15 and g.y1 >= 40 + 5);
    try testing.expectEqual(null, bounds(.pop_clip, &.{}));
}

test "each buffer repaints what changed since it was last drawn" {
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    const a = [_]Command{ rect(0, 0, 100, 80), rect(10, 10, 5, 5) };
    const b = [_]Command{ rect(0, 0, 100, 80), rect(40, 40, 5, 5) };
    // Both buffers start empty: each is painted whole the first time.
    try testing.expectEqual(test_screen, try one(try t.next(testing.allocator, &a, 0, 100, 80, .{})));
    try testing.expectEqual(test_screen, try one(try t.next(testing.allocator, &b, 1, 100, 80, .{})));
    // Back to `a` in buffer 0, which already shows `a`: but the test_screen
    // shows `b`, so the change is drawn and shown.
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 45, .y1 = 45 }, try one(try t.next(testing.allocator, &a, 0, 100, 80, .{})));
    // Nothing new: nothing to draw.
    try testing.expectEqual(null, try t.next(testing.allocator, &a, 1, 100, 80, .{}));
    // A change, drawn into buffer 1: it also owes the a → b → a changes
    // it missed while buffer 0 was shown.
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 45, .y1 = 45 }, try one(try t.next(testing.allocator, &b, 1, 100, 80, .{})));
    // A new size repaints everything.
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 120, .y1 = 80 }, try one(try t.next(testing.allocator, &b, 0, 120, 80, .{})));
}

test "an image redrawn in the same memory with new pixels is damaged" {
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    var pixels = [_]u32{ 0xff000000, 0xff000000 };
    const list = [_]Command{.{ .image = .{ .bounds = .{ .x = 10, .y = 10, .w = 2, .h = 1 }, .pixel_width = 2, .pixel_height = 1, .pixels = &pixels } }};
    _ = try t.next(testing.allocator, &list, 0, 100, 80, .{});
    pixels[1] = 0xffffffff; // same slice, new contents
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 80 }, try one(try t.next(testing.allocator, &list, 1, 100, 80, .{}))); // buffer 1 was never drawn
    pixels[0] = 0xffffffff;
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 12, .y1 = 11 }, try one(try t.next(testing.allocator, &list, 0, 100, 80, .{})));
    try testing.expectEqual(null, try t.next(testing.allocator, &list, 1, 100, 80, .{}));
}

test "#382: an image turned another way in the same bounds is damaged" {
    const pixels = [_]u32{ 0xff000000, 0xffffffff };
    const a = [_]Command{.{ .image = .{ .bounds = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .pixel_width = 2, .pixel_height = 1, .pixels = &pixels, .transform = .{ .a = 20, .d = -20, .e = 10, .f = 30 } } }};
    var b = a;
    b[0].image.transform.?.d = 20;
    b[0].image.transform.?.f = 10;
    try testing.expect(diff(&a, &b, .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 80 }, &.{}) != null);
    try testing.expectEqual(null, diff(&a, &a, .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 80 }, &.{}));
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    _ = try t.next(testing.allocator, &a, 0, 100, 80, .{});
    _ = try t.next(testing.allocator, &a, 1, 100, 80, .{});
    try testing.expect(try t.next(testing.allocator, &b, 0, 100, 80, .{}) != null);
}

test "a forced frame repaints and shows everything" {
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    const list = [_]Command{rect(0, 0, 100, 80)};
    _ = try t.next(testing.allocator, &list, 0, 100, 80, .{});
    _ = try t.next(testing.allocator, &list, 1, 100, 80, .{});
    try testing.expectEqual(null, try t.next(testing.allocator, &list, 0, 100, 80, .{}));
    // The window has state to commit (a new scale at the same pixel size).
    try testing.expectEqual(test_screen, try one(try t.next(testing.allocator, &list, 0, 100, 80, .{ .force = true })));
    // That frame committed the state; nothing changed since: nothing to do.
    try testing.expectEqual(null, try t.next(testing.allocator, &list, 1, 100, 80, .{}));
}

test "running out of memory leaves the tracker as it was" {
    const a = [_]Command{rect(0, 0, 100, 80)};
    const b: [20]Command = @splat(rect(1, 1, 2, 2)); // more than the first lists' capacity
    // Each allocation in turn fails; whenever `b` fails, the frame
    // before is still known: `a` again changes nothing.
    var failed_b: usize = 0;
    for (0..8) |i| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        const gpa = failing.allocator();
        var t: Tracker = .{};
        defer t.deinit(gpa);
        _ = t.next(gpa, &a, 0, 100, 80, .{}) catch continue;
        if (t.next(gpa, &b, 1, 100, 80, .{})) |_| continue else |err| try testing.expectEqual(error.OutOfMemory, err);
        failed_b += 1;
        try testing.expectEqual(null, try t.next(gpa, &a, 1, 100, 80, .{}));
    }
    try testing.expect(failed_b > 0);
}

test "two far-apart changes damage two small areas, not everything between them" {
    // A caret at the top left, a clock at the bottom right.
    const before = [_]Command{ rect(0, 0, 100, 80), rect(2, 2, 1, 8), rect(80, 72, 16, 6) };
    const after = [_]Command{ rect(0, 0, 100, 80), rect(3, 2, 1, 8), rect(80, 72, 17, 6) };
    const d = diff(&before, &after, test_screen, &.{}).?;
    try testing.expectEqualSlices(Area, &.{
        .{ .x0 = 2, .y0 = 2, .x1 = 4, .y1 = 10 },
        .{ .x0 = 80, .y0 = 72, .x1 = 97, .y1 = 78 },
    }, d.slice());
}

test "areas that overlap or nearly touch merge; past the cap, the closest pairs do" {
    var r: Region = .{};
    r.add(.{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 });
    r.add(.{ .x0 = 5, .y0 = 5, .x1 = 15, .y1 = 15 }); // overlaps: one area
    try testing.expectEqualSlices(Area, &.{.{ .x0 = 0, .y0 = 0, .x1 = 15, .y1 = 15 }}, r.slice());
    r.add(.{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 5 }); // empty: nothing
    try testing.expectEqual(1, r.slice().len);
    // Far apart along a diagonal: kept apart up to the cap.
    var far: Region = .{};
    for (0..Region.max_areas + 2) |i| {
        const at: i32 = @intCast(i * 200);
        far.add(.{ .x0 = at, .y0 = at, .x1 = at + 10, .y1 = at + 10 });
    }
    try testing.expectEqual(Region.max_areas, far.slice().len);
    // Everything added is still covered.
    for (0..Region.max_areas + 2) |i| {
        const at: i32 = @intCast(i * 200);
        var covered = false;
        for (far.slice()) |a| covered = covered or (a.x0 <= at and a.y0 <= at and a.x1 >= at + 10 and a.y1 >= at + 10);
        try testing.expect(covered);
    }
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 1010, .y1 = 1010 }, far.bounds().?);
}

test "past the cap, the cheapest pair merges, even one the new area isn't in" {
    var r: Region = .{};
    // Two close areas, two far ones: the cap is reached.
    for ([_][2]i32{ .{ 0, 0 }, .{ 500, 0 }, .{ 0, 10000 }, .{ 10000, 0 } }) |at|
        r.add(.{ .x0 = at[0], .y0 = at[1], .x1 = at[0] + 10, .y1 = at[1] + 10 });
    try testing.expectEqual(4, r.len);
    // A fifth, far from all: the two close ones merge, it stays apart.
    r.add(.{ .x0 = 10000, .y0 = 10000, .x1 = 10010, .y1 = 10010 });
    var found_new = false;
    var found_pair = false;
    for (r.slice()) |a| {
        if (std.meta.eql(a, Area{ .x0 = 10000, .y0 = 10000, .x1 = 10010, .y1 = 10010 })) found_new = true;
        if (std.meta.eql(a, Area{ .x0 = 0, .y0 = 0, .x1 = 510, .y1 = 10 })) found_pair = true;
    }
    try testing.expect(found_new and found_pair);
}

test "a path damages where its outline (stroke and all) may draw" {
    const line = [_]path.Segment{ .{ .move = .{ .x = 10, .y = 10 } }, .{ .line = .{ .x = 30, .y = 10 } } };
    const before = [_]Command{rect(0, 0, 1, 1)};
    const after = [_]Command{ rect(0, 0, 1, 1), .{ .path = .{ .segments = &line, .paint = .{ .solid = white }, .stroke = .{ .width = 4, .join = .bevel } } } };
    const a = try one(diff(&before, &after, test_screen, &.{}));
    try testing.expect(a.x0 <= 8 and a.y0 <= 8 and a.x1 >= 32 and a.y1 >= 12);
    try testing.expectEqual(null, diff(&after, &after, test_screen, &.{}));
}

test "a tracked path is remembered by its hash and area once its segments are gone" {
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    const segs = try testing.allocator.alloc(path.Segment, 2);
    segs[0] = .{ .move = .{ .x = 10, .y = 10 } };
    segs[1] = .{ .line = .{ .x = 20, .y = 20 } };
    const drawn = [_]Command{.{ .path = .{ .segments = segs, .paint = .{ .solid = white }, .stroke = .{ .width = 2, .join = .bevel } } }};
    _ = try t.next(testing.allocator, &drawn, 0, 100, 80, .{}); // buffer 1 owes the whole screen
    try testing.expectEqual(null, try t.next(testing.allocator, &drawn, 0, 100, 80, .{}));
    @memset(std.mem.sliceAsBytes(segs), 0xaa); // gone: whatever is there now
    testing.allocator.free(segs);
    const empty = [_]Command{};
    const r = (try t.next(testing.allocator, &empty, 0, 100, 80, .{})).?;
    const a = r.bounds().?;
    try testing.expect(a.x0 <= 9 and a.y0 <= 9 and a.x1 >= 21 and a.y1 >= 21 and a.x1 < 40);
}

test "a group damages its rect; a tracked one is remembered by its hash once its clip path is gone" {
    const g: Command = .{ .push_group = .{ .bounds = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .opacity = 100 } };
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 30, .y1 = 30 }, bounds(g, &.{}).?);
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    const segs = try testing.allocator.alloc(path.Segment, 2);
    segs[0] = .{ .move = .{ .x = 10, .y = 10 } };
    segs[1] = .{ .line = .{ .x = 20, .y = 20 } };
    const drawn = [_]Command{ .{ .push_group = .{ .bounds = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .clip = .{ .segments = segs, .paint = .{ .solid = white } } } }, .pop_group };
    _ = try t.next(testing.allocator, &drawn, 0, 100, 80, .{});
    try testing.expectEqual(null, try t.next(testing.allocator, &drawn, 0, 100, 80, .{}));
    @memset(std.mem.sliceAsBytes(segs), 0xaa);
    testing.allocator.free(segs);
    const r = (try t.next(testing.allocator, &.{}, 0, 100, 80, .{})).?;
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 30, .y1 = 30 }, r.bounds().?);
}

test "a change inside a filtered group damages all of it on screen; a mask or filter changed is a change" {
    const screen: Area = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 80 };
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 3, .y = 3 } } }};
    const before = [_]Command{
        .{ .push_clip = .{ .x = 0, .y = 0, .w = 50, .h = 80 } },
        .{ .push_group = .{ .bounds = .{ .x = 10, .y = 10, .w = 60, .h = 40 }, .filter = &blur } },
        .{ .rect = .{ .bounds = .{ .x = 20, .y = 20, .w = 4, .h = 4 }, .color = white } },
        .pop_group,
        .pop_clip,
    };
    var after = before;
    after[2].rect.color = .hex(0xff0000);
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 50, .y1 = 50 }, diff(&before, &after, screen, &.{}).?.bounds().?);
    // Without a filter: only the rect.
    var plain = before;
    plain[1].push_group.filter = &.{};
    var plain_after = plain;
    plain_after[2].rect.color = .hex(0xff0000);
    try testing.expectEqual(Area{ .x0 = 20, .y0 = 20, .x1 = 24, .y1 = 24 }, diff(&plain, &plain_after, screen, &.{}).?.bounds().?);
    // Another blur, or a mask: the group changed.
    const wider = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 4, .y = 3 } } }};
    var other = before;
    other[1].push_group.filter = &wider;
    try testing.expect(diff(&before, &other, screen, &.{}) != null);
    var masked = plain;
    masked[1].push_group.mask = .luminance;
    try testing.expect(sum(masked[1]) != sum(plain[1]));
    try testing.expectEqual(null, bounds(.end_mask, &.{}));
}

test "a hinted glyph's bounds cover every row it inks" {
    const GlyphCache = @import("../font/GlyphCache.zig");
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(@import("../font/bundled.zig").mono));
    const font = &cache.fonts.items[id];
    // Box drawing: hinting stretches its top a row above the unhinted
    // box.
    const g = font.glyphIndex(0x2569);
    const size: f32 = 11.6;
    const baseline: f32 = 40;
    const p = (try cache.get(id, g, size, 0)).?;
    const area = bounds(.{ .glyph = .{ .font = id, .id = g, .size = size, .x = 0, .y = baseline, .color = white } }, cache.fonts.items).?;
    const top: i32 = @as(i32, @intFromFloat(baseline)) - p.mask.top;
    for (0..p.mask.height) |row| {
        const inked = for (p.mask.coverage[row * p.mask.width ..][0..p.mask.width]) |v| {
            if (v != 0) break true;
        } else false;
        const y = top + @as(i32, @intCast(row));
        if (inked) try testing.expect(y >= area.y0 and y < area.y1);
    }
}

test "a glyph's bounds reach as far as the glyph cache's quantized size inks" {
    const GlyphCache = @import("../font/GlyphCache.zig");
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(@import("../font/bundled.zig").mono));
    const font = &cache.fonts.items[id];
    // A font whose glyphs reach hundreds of ems (as an accepted font's
    // can: a units per em of 16, coordinates in the thousands): the
    // 1/128 px the cache rounds the size up by moves their far edges
    // pixels.
    font.units_per_em = 1;
    const g = font.glyphIndex('M');
    const size: f32 = 32.5001 / 64.0; // drawn at 33/64
    for ([_]FontStyle{ .{}, .{ .italic = true }, .{ .bold = true } }) |style| {
        const p = (try cache.getStyled(id, g, size, 10, style)).?;
        const area = bounds(.{ .glyph = .{ .font = id, .id = g, .size = size, .x = 10, .y = 400, .color = white, .synthetic = style } }, cache.fonts.items).?;
        const top: i32 = 400 - p.mask.top;
        for (0..p.mask.height) |row| for (0..p.mask.width) |col| {
            if (p.mask.coverage[row * p.mask.width + col] == 0) continue;
            const x = p.x + @as(i32, @intCast(col));
            const y = top + @as(i32, @intCast(row));
            try testing.expect(x >= area.x0 and x < area.x1 and y >= area.y0 and y < area.y1);
        };
    }
}

test "a color glyph's bounds hold every pixel it draws: its layers, or its image" {
    const GlyphCache = @import("../font/GlyphCache.zig");
    const data = try @import("../font/test_font.zig").colorFont(testing.allocator);
    defer testing.allocator.free(data);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(data));
    for ([_]u16{ 5, 3 }) |g| for ([_]f32{ 7, 8, 13.3, 20, 41 }) |size| for ([_]f32{ 10, 10.4, 10.8 }) |x| {
        const p = (try cache.getPainted(id, g, size, x, .{}, white)).?;
        const area = bounds(.{ .glyph = .{ .font = id, .id = g, .size = size, .x = x, .y = 60, .color = white } }, cache.fonts.items).?;
        const top: i32 = 60 - p.mask.top;
        for (0..p.mask.height) |row| for (0..p.mask.width) |col| {
            if (p.mask.color.?[row * p.mask.width + col] == 0) continue;
            const px = p.x + @as(i32, @intCast(col));
            const py = top + @as(i32, @intCast(row));
            try testing.expect(px >= area.x0 and px < area.x1 and py >= area.y0 and py < area.y1);
        };
    };
}

test "a bitmap glyph's bounds are those of the strike that draws it, in pixels" {
    const gpa = testing.allocator;
    const GlyphCache = @import("../font/GlyphCache.zig");
    const test_font = @import("../font/test_font.zig");
    var px: [34 * 16]u32 = @splat(0xff00ff00);
    const png = try @import("png.zig").encode(gpa, .{ .pixels = &px, .width = 34, .height = 16, .stride = 34 });
    defer gpa.free(png);
    // Glyph 3: 34 px wide at 16 ppem; at 32 ppem 16 px wide (half the
    // width in ems). Glyph 2 of the second table is the first's glyph 3
    // over again, so the 16 ppem index finds it in the second's CBDT.
    const g16: test_font.BitmapGlyph = .{ .width = 34, .height = 16, .bearing_y = 14, .advance = 34, .png = png };
    const g32: test_font.BitmapGlyph = .{ .width = 16, .height = 16, .bearing_y = 14, .advance = 16, .png = png };
    const a = try test_font.bitmapTables(gpa, 16, 3, &.{g16}, .offsets32, false);
    defer gpa.free(a.cblc);
    defer gpa.free(a.cbdt);
    const b = try test_font.bitmapTables(gpa, 32, 2, &.{ g16, g32 }, .offsets32, false);
    defer gpa.free(b.cblc);
    defer gpa.free(b.cbdt);
    const cblc = try @import("../font/color.zig").twoStrikes(a.cblc, b.cblc);
    defer gpa.free(cblc);
    var t: test_font.TestFont = .{ .extra = &.{ .{ .tag = "CBLC", .data = cblc }, .{ .tag = "CBDT", .data = b.cbdt } } };
    defer t.deinit();
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(try t.build(true)));
    // Units per em so fine that the image's edge in font units is past
    // what an i16 holds.
    for ([_]u16{ 1000, 16384 }) |upem| {
        cache.fonts.items[id].units_per_em = upem;
        for ([_]f32{ 16, 15.6 }) |size| for ([_]f32{ 10, 10.4, 10.8 }) |x| {
            const p = (try cache.getPainted(id, 3, size, x, .{}, white)).?;
            const area = bounds(.{ .glyph = .{ .font = id, .id = 3, .size = size, .x = x, .y = 60, .color = white } }, cache.fonts.items).?;
            const top: i32 = 60 - p.mask.top;
            for (0..p.mask.height) |row| for (0..p.mask.width) |col| {
                if (p.mask.color.?[row * p.mask.width + col] == 0) continue;
                const cx = p.x + @as(i32, @intCast(col));
                const cy = top + @as(i32, @intCast(row));
                try testing.expect(cx >= area.x0 and cx < area.x1 and cy >= area.y0 and cy < area.y1);
            };
        };
    }
}

/// Test-only: column `x` of row 0 as the software renderer draws `cmds`
/// on a transparent 10 × 10 bitmap.
fn renderedAt(cmds: []const Command, x: usize) !u32 {
    const Bitmap = @import("Bitmap.zig");
    const GlyphCache = @import("../font/GlyphCache.zig");
    var px: [100]u32 = @splat(0);
    var b: Bitmap = .{ .pixels = &px, .width = 10, .height = 10, .stride = 10 };
    var r = try @import("Rasterizer.zig").init(testing.allocator, 1, 1);
    defer r.deinit(testing.allocator);
    var cache = GlyphCache.init(testing.allocator, 1 << 20);
    defer cache.deinit();
    try @import("software.zig").render(testing.allocator, cmds, &b, &r, &cache);
    return px[x];
}

test "a clip under another clip is a change when the outer one moves, though their cut is the same" {
    // The outer clip's edge pixel is mixed back at its own pop, by its
    // own coverage: the pixel changes, the inner clip's edges don't.
    const before = [_]Command{
        .{ .push_clip = .{ .x = 245.0 / 256.0, .y = 0, .w = 2 - 245.0 / 256.0, .h = 1 } },
        .{ .push_clip = .{ .x = 246.0 / 256.0, .y = 0, .w = 2 - 246.0 / 256.0, .h = 1 } },
        rect(0, 0, 2, 1),
        .pop_clip,
        .pop_clip,
    };
    var after = before;
    after[0] = .{ .push_clip = .{ .x = 13.0 / 256.0, .y = 0, .w = 2 - 13.0 / 256.0, .h = 1 } };
    try testing.expect(try renderedAt(&before, 0) != try renderedAt(&after, 0));
    const r = diff(&before, &after, test_screen, &.{}) orelse return error.NoDamage;
    try testing.expectEqual(Area{ .x0 = 0, .y0 = 0, .x1 = 2, .y1 = 1 }, r.bounds().?);
    try testing.expectEqual(null, diff(&after, &after, test_screen, &.{}));
}

test "a group's rect clips at whole pixels, as the renderer rounds it" {
    // The group rounds to x 1..8; the clip inside it moves within pixel 1.
    const before = [_]Command{
        .{ .push_group = .{ .bounds = .{ .x = 1.4, .y = 0, .w = 6.6, .h = 10 }, .opacity = 255 } },
        .{ .push_clip = .{ .x = 1.1, .y = 0, .w = 6.9, .h = 10 } },
        rect(0, 0, 10, 10),
        .pop_clip,
        .pop_group,
    };
    var after = before;
    after[1] = .{ .push_clip = .{ .x = 1.3, .y = 0, .w = 6.7, .h = 10 } };
    try testing.expect(try renderedAt(&before, 1) != try renderedAt(&after, 1));
    const r = diff(&before, &after, test_screen, &.{}) orelse return error.NoDamage;
    try testing.expectEqual(Area{ .x0 = 1, .y0 = 0, .x1 = 8, .y1 = 10 }, r.bounds().?);
}

test "a glyph with a COLRv1 paint and a CBDT image: its bounds are the paint's, as drawn" {
    const gpa = testing.allocator;
    const GlyphCache = @import("../font/GlyphCache.zig");
    const tf = @import("../font/test_font.zig");
    const red: tf.Paint = .{ .solid = .{ .palette = 0 } };
    const square: tf.Paint = .{ .glyph = .{ .glyph = 1, .paint = &red } };
    // Glyph 3: the square nearly twice as big, and a 1 px image at 16 ppem.
    const colr = try tf.colrV1Table(gpa, &.{.{ .glyph = 3, .paint = .{ .scale = .{ .sx = 1.9, .sy = 1.9, .paint = &square } }, .clip = .{ 0, 0, 190, 190 } }}, &.{});
    defer gpa.free(colr);
    const cpal = try tf.cpalTable(gpa, 1, &.{.{ 255, 0, 0, 255 }});
    defer gpa.free(cpal);
    var px: [1]u32 = @splat(0xff00ff00);
    const png = try @import("png.zig").encode(gpa, .{ .pixels = &px, .width = 1, .height = 1, .stride = 1 });
    defer gpa.free(png);
    const b = try tf.bitmapTables(gpa, 16, 3, &.{.{ .width = 1, .height = 1, .bearing_y = 1, .advance = 1, .png = png }}, .offsets32, false);
    defer gpa.free(b.cblc);
    defer gpa.free(b.cbdt);
    var t: tf.TestFont = .{ .extra = &.{
        .{ .tag = "COLR", .data = colr },   .{ .tag = "CPAL", .data = cpal },
        .{ .tag = "CBLC", .data = b.cblc }, .{ .tag = "CBDT", .data = b.cbdt },
    } };
    defer t.deinit();
    var cache = GlyphCache.init(gpa, 1 << 20);
    defer cache.deinit();
    const id = try cache.addFont(try Font.parse(try t.build(true)));
    for ([_]f32{ 8, 20, 41 }) |size| {
        const p = (try cache.getPainted(id, 3, size, 10, .{}, white)).?;
        const area = bounds(.{ .glyph = .{ .font = id, .id = 3, .size = size, .x = 10, .y = 60, .color = white } }, cache.fonts.items).?;
        const top: i32 = 60 - p.mask.top;
        for (0..p.mask.height) |row| for (0..p.mask.width) |col| {
            if (p.mask.color.?[row * p.mask.width + col] == 0) continue;
            const x = p.x + @as(i32, @intCast(col));
            const y = top + @as(i32, @intCast(row));
            try testing.expect(x >= area.x0 and x < area.x1 and y >= area.y0 and y < area.y1);
        };
    }
}

fn grp(b: DrawList.Rect, t: path.Transform) Command {
    return .{ .push_group = .{ .bounds = b, .transform = t } };
}

fn tinted(x: f32, y: f32, w: f32, h: f32, c: Color) Command {
    return .{ .rect = .{ .bounds = .{ .x = x, .y = y, .w = w, .h = h }, .color = c } };
}

test "#954: a change inside a scaled group damages where it's drawn, not where it's built" {
    const b: DrawList.Rect = .{ .x = 20, .y = 20, .w = 10, .h = 10 };
    const before = [_]Command{ grp(b, .scaling(2, 2)), rect(10, 10, 5, 5), .pop_group };
    const after = [_]Command{ grp(b, .scaling(2, 2)), tinted(10, 10, 5, 5, .hex(0x123456)), .pop_group };
    const a = try one(diff(&before, &after, test_screen, &.{}));
    try testing.expect(a.x0 <= 20 and a.y0 <= 20 and a.x1 >= 30 and a.y1 >= 30);
    try testing.expect(a.x0 >= 18 and a.y0 >= 18 and a.x1 <= 32 and a.y1 <= 32);
    // Nothing else changed: nothing damaged.
    try testing.expectEqual(null, diff(&after, &after, test_screen, &.{}));
    // A tracker keeps what's inside in the group's own space too.
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    _ = try t.next(testing.allocator, &before, 0, 100, 80, .{});
    _ = try t.next(testing.allocator, &before, 1, 100, 80, .{});
    const r = (try t.next(testing.allocator, &after, 0, 100, 80, .{})).?.bounds().?;
    try testing.expect(r.x0 <= 20 and r.x1 >= 30 and r.x0 >= 18 and r.x1 <= 32);
}

test "#954: a group's transform changed in the same bounds is a change; clips inside follow it" {
    const b: DrawList.Rect = .{ .x = 0, .y = 0, .w = 40, .h = 40 };
    const t1: path.Transform = .translation(10, 0);
    const t2: path.Transform = .translation(30, 0);
    const before = [_]Command{ grp(b, t1), rect(0, 0, 5, 5), .pop_group };
    const after = [_]Command{ grp(b, t2), rect(0, 0, 5, 5), .pop_group };
    try testing.expect(diff(&before, &after, test_screen, &.{}) != null);
    // A clip inside a moved group clips where it's drawn: a change under
    // it damages there.
    const c1 = [_]Command{ grp(b, t2), .{ .push_clip = .{ .x = 0, .y = 0, .w = 3, .h = 3 } }, rect(0, 0, 5, 5), .pop_clip, .pop_group };
    const c2 = [_]Command{ grp(b, t2), .{ .push_clip = .{ .x = 0, .y = 0, .w = 3, .h = 3 } }, tinted(0, 0, 5, 5, .hex(0x123456)), .pop_clip, .pop_group };
    const a = try one(diff(&c1, &c2, test_screen, &.{}));
    try testing.expect(a.x0 >= 29 and a.x1 <= 34 and a.x0 <= 30 and a.x1 >= 33);
}

test "#954: inside a transform that can't be drawn through, a change damages nothing" {
    const b: DrawList.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 80 };
    for ([_]path.Transform{ .{ .a = std.math.nan(f32) }, .scaling(0, 0), .scaling(1e30, 1e30) }) |t| {
        const before = [_]Command{ grp(b, t), rect(10, 10, 5, 5), .pop_group };
        const after = [_]Command{ grp(b, t), tinted(10, 10, 5, 5, .hex(0x123456)), .pop_group };
        try testing.expectEqual(null, diff(&before, &after, test_screen, &.{}));
    }
}

test "#954: a group inside a scaled one clips where it's drawn" {
    const b: DrawList.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 80 };
    const inner: Command = .{ .push_group = .{ .bounds = .{ .x = 10, .y = 10, .w = 5, .h = 5 } } };
    const before = [_]Command{ grp(b, .scaling(2, 2)), inner, rect(10, 10, 5, 5), .pop_group, .pop_group };
    const after = [_]Command{ grp(b, .scaling(2, 2)), inner, tinted(10, 10, 5, 5, .hex(0x123456)), .pop_group, .pop_group };
    const a = try one(diff(&before, &after, test_screen, &.{}));
    try testing.expect(a.x0 <= 20 and a.x1 >= 30 and a.x0 >= 18 and a.x1 <= 32);
}

test "review of #954: a group inside a scaled one is rounded out where it's drawn, as the renderer lays it" {
    const b: DrawList.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 80 };
    // 10..15 scaled 1.25: 12.5..18.75, the renderer's 12..19.
    const inner: Command = .{ .push_group = .{ .bounds = .{ .x = 10, .y = 10, .w = 5, .h = 5 } } };
    const before = [_]Command{ grp(b, .scaling(1.25, 1.25)), inner, rect(10, 10, 5, 5), .pop_group, .pop_group };
    const after = [_]Command{ grp(b, .scaling(1.25, 1.25)), inner, tinted(10, 10, 5, 5, .hex(0x123456)), .pop_group, .pop_group };
    const a = try one(diff(&before, &after, test_screen, &.{}));
    try testing.expect(a.x0 <= 12 and a.y0 <= 12 and a.x1 >= 19 and a.y1 >= 19);
}

test "#954: an inset shadow damages its box alone" {
    const s: Command = .{ .shadow = .{ .bounds = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .color = white, .blur = 8, .spread = 3, .inset = .{ .x = 2, .y = 2 } } };
    try testing.expectEqual(Area{ .x0 = 10, .y0 = 10, .x1 = 30, .y1 = 30 }, bounds(s, &.{}).?);
}

test "#956: a change beneath a backdrop, or within its reach, repaints it and all it reads; one far off doesn't" {
    const screen: Area = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 80 };
    // σ 2: the copy reaches 6 px past the group, and a pixel to spare.
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 2, .y = 2 } } }};
    const before = [_]Command{
        rect(0, 0, 100, 80),
        rect(30, 30, 4, 4),
        rect(80, 70, 4, 4),
        .{ .push_group = .{ .bounds = .{ .x = 20, .y = 20, .w = 30, .h = 20 }, .backdrop = &blur } },
        rect(25, 25, 2, 2),
        .pop_group,
    };
    const all: Area = .{ .x0 = 13, .y0 = 13, .x1 = 57, .y1 = 47 };
    // Beneath, inside it.
    var under = before;
    under[1] = rect(30, 31, 4, 4);
    try testing.expectEqual(all, diff(&before, &under, screen, &.{}).?.bounds().?);
    // Beneath, outside it but within its reach.
    var near = before;
    near[1] = rect(52, 30, 2, 2);
    try testing.expectEqual(all, diff(&before, &near, screen, &.{}).?.bounds().?);
    // Its own content: the same.
    var inside = before;
    inside[4] = rect(26, 25, 2, 2);
    try testing.expectEqual(all, diff(&before, &inside, screen, &.{}).?.bounds().?);
    // Far off: only itself.
    var far = before;
    far[2] = rect(81, 70, 4, 4);
    try testing.expectEqual(Area{ .x0 = 80, .y0 = 70, .x1 = 85, .y1 = 74 }, try one(diff(&before, &far, screen, &.{})));
    // Without the backdrop, only what changed.
    var plain = before;
    plain[3].push_group.backdrop = &.{};
    var plain_under = plain;
    plain_under[1] = rect(30, 31, 4, 4);
    try testing.expectEqual(Area{ .x0 = 30, .y0 = 30, .x1 = 34, .y1 = 35 }, diff(&plain, &plain_under, screen, &.{}).?.bounds().?);
    // The steps are part of the group: another blur is a change.
    const wider = [_]DrawList.FilterStep{.{ .op = .{ .saturate = 0 } }};
    var other = before;
    other[3].push_group.backdrop = &wider;
    try testing.expect(diff(&before, &other, screen, &.{}) != null);
    // So is another factor.
    const richer = [_]DrawList.FilterStep{.{ .op = .{ .saturate = 2 } }};
    var again = other;
    again[3].push_group.backdrop = &richer;
    try testing.expect(diff(&other, &again, screen, &.{}) != null);
}

test "#956: a tracker's areas, both buffers' together, hold all a backdrop reads once they touch it" {
    const blur = [_]DrawList.FilterStep{.{ .op = .{ .blur = .{ .x = 2, .y = 2 } } }};
    var t: Tracker = .{};
    defer t.deinit(testing.allocator);
    const red = Color.hex(0xff0000);
    // Two strips above the group, apart each clear of what it reads,
    // together (one area) across it.
    var frame = [_]Command{
        rect(0, 0, 100, 80),
        rect(5, 5, 3, 10),
        rect(60, 5, 3, 10),
        .{ .push_group = .{ .bounds = .{ .x = 20, .y = 20, .w = 30, .h = 20 }, .backdrop = &blur } },
        .pop_group,
    };
    _ = try t.next(testing.allocator, &frame, 0, 100, 80, .{});
    frame[2].rect.color = red;
    _ = try t.next(testing.allocator, &frame, 1, 100, 80, .{});
    frame[1].rect.color = red;
    const r = (try t.next(testing.allocator, &frame, 0, 100, 80, .{})).?;
    const reads: Area = .{ .x0 = 13, .y0 = 13, .x1 = 57, .y1 = 47 };
    var touched = false;
    var held = false;
    for (r.slice()) |x| {
        touched = touched or x.meet(reads) != null;
        held = held or (x.x0 <= reads.x0 and x.y0 <= reads.y0 and x.x1 >= reads.x1 and x.y1 >= reads.y1);
    }
    try testing.expect(touched and held);
}
