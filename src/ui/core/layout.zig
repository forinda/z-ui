// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Layout: boxes in rows and columns, a subset of CSS flexbox
//! (https://www.w3.org/TR/css-flexbox-1/). Build a tree of nodes in the
//! frame arena, `solve` it, then draw each node at its `rect`.
//!
//! Each node has a direction (row: children side by side; column: one
//! above the other), padding, a gap between children, and a size on each
//! axis: `fixed`, `fit` (its content, padding included), `grow` (fills
//! what its parent has left, by weight) or `percent` (of its parent's
//! content box), each between a min and a max. Children are aligned
//! along the parent's direction (main axis) and across it (cross axis),
//! or stretched across. A row may `wrap` its children onto more lines.
//!
//! The algorithm is Clay's (https://github.com/nicbarker/clay): per axis,
//! fit sizes from the children up, then grow or shrink from the parents
//! down; then positions from the parents down. Nodes are stored in the
//! order they are created, and a parent is always created before its
//! children, so "children up" is the list backwards and "parents down"
//! is the list forwards: no recursion.
//!
//! Sizes are in pixels, like the draw list (multiply logical sizes by
//! `Frame.scale`).
//!
//! How it works: https://forinda.github.io/z-ui-website/how-it-works/text-and-frames ("Boxes").
//! Heights may depend on widths: a leaf with `Content` (wrapped text)
//! fits its width to the content, may shrink to the content's minimum,
//! and between the width and the height passes is asked its height at
//! the width it got, as Clay does. Wrapping and stretching keep that
//! order: a row's lines are broken in the width pass, and a column
//! stretches its children in the width pass too, so text is measured at
//! its final width.
//!
//! Where this differs from CSS:
//! - `grow` starts from the fit (max-content) size and evens children
//!   out by size per weight, smallest first ("water filling"): CSS's
//!   `flex: <weight> 1 0` with the fit size as the floor. A child that
//!   reaches its max keeps it and the rest is shared by the others, as
//!   CSS's "resolve flexible lengths" loop does. Shrinking takes from the
//!   largest first, down to each child's `least`, not by weight.
//! - A percent of a `fit` parent: the child counts as `fit` while the
//!   parent is sized, then takes its percent of that size (CSS's cyclic
//!   percentages). Percents over 100 count as 100.
//! - Wrapped lines are packed at the start of the cross axis, a `gap`
//!   apart (`align-content: flex-start`); `stretch` fills each line.
// ponytail: only rows wrap: a wrapping column would need its children's
// heights before their widths, the reverse of the passes (grid, #445,
// covers two-dimensional layouts). Lines don't spread over the free
// cross space (align-content): add a field when a layout needs it.

const std = @import("std");
const Rect = @import("../render/DrawList.zig").Rect;

/// A node of a `Layout`; `none` is no node (the parent of a root).
pub const Node = enum(u32) { none = std.math.maxInt(u32), _ };

/// Children side by side (`row`) or one above the other (`column`).
pub const Dir = enum { row, column };

/// Where children go in the space they don't fill.
pub const Align = enum {
    start,
    center,
    end,
    /// Across (`Style.cross_align`): a child sized `fit` fills its line's
    /// cross size, within its min and max; other children sit at the
    /// start. Along (`main_align`): the same as `start`.
    stretch,
};

/// A node's size along one axis.
pub const Size = struct {
    kind: Kind = .fit,
    /// The size of a `fixed` node, in pixels; a `percent` node's percent
    /// of its parent's content box (NaN or negative is 0, over 100 is 100).
    value: f32 = 0,
    /// Bounds for `fit`, `grow` and `percent` nodes. With no `min`, a
    /// node shrinks no further than its children (or its `Content`'s
    /// `min_width`) can (CSS's `min-width: auto`): its background stays
    /// under them. Set one to let it shrink further.
    min: ?f32 = null,
    max: f32 = std.math.inf(f32),
    /// A `grow` node's share of what's left along its parent's direction,
    /// against its siblings' (CSS's `flex-grow`). NaN, negative or
    /// infinite is 0: it doesn't grow. Across, growing fills regardless.
    weight: f32 = 1,

    /// How a node is sized along an axis.
    pub const Kind = enum {
        /// Exactly `value`.
        fixed,
        /// Its children (or its `Content`) and padding (just the padding
        /// for an empty leaf).
        fit,
        /// Its fit size, plus its `weight`'s share of what its parent has
        /// left over.
        grow,
        /// `value` percent of its parent's size less padding (of the
        /// bounds for a root); it shrinks like `fit` when there's too
        /// little room.
        percent,
    };

    /// Its content's size.
    pub const fit: Size = .{};
    /// As big as its parent allows.
    pub const grow: Size = .{ .kind = .grow };

    /// Exactly `v` pixels.
    pub fn fixed(v: f32) Size {
        return .{ .kind = .fixed, .value = v };
    }

    /// `p` percent (0 to 100) of the parent's content box.
    pub fn percent(p: f32) Size {
        return .{ .kind = .percent, .value = p };
    }

    /// Grows with `weight` shares of what's left (`grow` is weight 1).
    pub fn growBy(weight: f32) Size {
        return .{ .kind = .grow, .weight = weight };
    }
};

/// Space inside a node's edges, around its children.
pub const Padding = struct {
    left: f32 = 0,
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,

    /// The same on every side.
    pub fn all(v: f32) Padding {
        return .{ .left = v, .top = v, .right = v, .bottom = v };
    }

    /// `x` left and right, `y` top and bottom.
    pub fn xy(x: f32, y: f32) Padding {
        return .{ .left = x, .top = y, .right = x, .bottom = y };
    }
};

/// Content whose height depends on its width, such as text that wraps:
/// a leaf with content fits its width to the content's, may shrink down
/// to `min_width`, and then takes the height the content needs at the
/// width it got.
pub const Content = struct {
    /// Passed to `height`.
    ctx: *const anyopaque,
    /// Its width with all the room it wants: text on as few lines as its
    /// newlines allow (CSS's max-content).
    max_width: f32,
    /// The narrowest it can go: text's longest unbreakable piece (CSS's
    /// min-content).
    min_width: f32,
    /// Its height at `width` (padding excluded, whole pixels: a widget
    /// wrapping at its rect's width minus padding gets no more lines).
    /// NaN, infinite or negative sizes count as 0.
    height: *const fn (ctx: *const anyopaque, width: f32) f32,
};

/// How a node sizes itself and places its children.
pub const Style = struct {
    dir: Dir = .row,
    width: Size = .fit,
    height: Size = .fit,
    padding: Padding = .{},
    /// Space between children, and between wrapped lines.
    gap: f32 = 0,
    /// Where children go along `dir` when they don't fill it (per line
    /// when wrapped).
    main_align: Align = .start,
    /// Where each child goes across `dir`, within its line.
    cross_align: Align = .start,
    /// What a leaf holds, when its height depends on its width (wrapped
    /// text). A node with children ignores it.
    content: ?Content = null,
    /// A row's children go on as many lines as they need (CSS's
    /// `flex-wrap: wrap`): a line ends before a child whose fit size
    /// wouldn't fit, then each line grows or shrinks on its own. Its fit
    /// width is its children on one line; it shrinks to its widest
    /// child's. A column ignores it.
    wrap: bool = false,
};

/// A tree of nodes being laid out. Lives in an arena (the frame's): no
/// `deinit`.
pub const Layout = struct {
    arena: std.mem.Allocator,
    nodes: std.ArrayList(Data) = .empty,

    const Data = struct {
        style: Style,
        parent: Node,
        first_child: Node = .none,
        last_child: Node = .none,
        next_sibling: Node = .none,
        children: u32 = 0,
        /// Width and height, then x and y, as solved.
        size: [2]f32 = .{ 0, 0 },
        /// The smallest it may shrink to (`Size.min`, or its content's).
        least: [2]f32 = .{ 0, 0 },
        /// The height its `Content` needs at its solved width.
        content_height: f32 = 0,
        pos: [2]f32 = .{ 0, 0 },
        /// It starts a line of its wrapping parent (set in the width pass).
        line_start: bool = false,
    };

    /// Children of one node on one line: `first` up to `end` (the next
    /// line's first, or none).
    const Line = struct {
        first: Node,
        end: Node,
        count: u32,
        /// Their sizes along the parent's direction, and the gaps.
        main: f32,
        /// The largest size (and least size) across.
        cross: f32,
        cross_least: f32,
    };

    /// An empty layout whose nodes live in `arena`.
    pub fn init(arena: std.mem.Allocator) Layout {
        return .{ .arena = arena };
    }

    /// Adds a node as the last child of `parent` (a node of this layout),
    /// or as a root when `parent` is `none`.
    pub fn node(l: *Layout, parent: Node, style: Style) error{OutOfMemory}!Node {
        std.debug.assert(parent == .none or @backingInt(parent) < l.nodes.items.len);
        const n: Node = @fromBackingInt(@intCast(l.nodes.items.len));
        try l.nodes.append(l.arena, .{ .style = style, .parent = parent });
        if (parent != .none) {
            const p = l.get(parent);
            if (p.last_child == .none) p.first_child = n else l.get(p.last_child).next_sibling = n;
            p.last_child = n;
            p.children += 1;
        }
        return n;
    }

    /// Sizes and places every node. Roots are placed at `bounds`' corner;
    /// a root that grows fills `bounds`, a percent root takes its part.
    pub fn solve(l: *Layout, bounds: Rect) void {
        const room = [2]f32{ bounds.w, bounds.h };
        for (0..2) |a| {
            if (a == 1) l.measure();
            l.fit(a);
            for (l.nodes.items) |*d| {
                if (d.parent != .none) continue;
                const s = sizeOf(d.style, a);
                // Like any growing child: no smaller than its content's minimum.
                if (s.kind == .grow) d.size[a] = @max(d.least[a], clamp(room[a], s));
                if (s.kind == .percent) d.size[a] = clamp(fraction(s) * room[a], s);
            }
            l.grow(a);
        }
        l.place(.{ bounds.x, bounds.y });
    }

    /// Asks each leaf with content its height at its solved width.
    fn measure(l: *Layout) void {
        for (l.nodes.items) |*d| {
            const c = d.style.content orelse continue;
            if (d.children != 0) continue;
            // At whole pixels: `rect` rounds edges, and its width is never
            // under the floor, so text wrapped at it needs no more lines.
            d.content_height = sane(c.height(c.ctx, @floor(@max(0, d.size[0] - padSum(d.style.padding, 0)))));
        }
    }

    /// Fit sizes along axis `a`, children before parents (the list
    /// backwards): content plus padding, within min and max. Percent
    /// sizes count as fit here; `grow` resolves them.
    fn fit(l: *Layout, a: usize) void {
        var i = l.nodes.items.len;
        while (i > 0) {
            i -= 1;
            const d = &l.nodes.items[i];
            const s = sizeOf(d.style, a);
            if (s.kind == .fixed) {
                d.size[a] = s.value;
                d.least[a] = s.value;
                continue;
            }
            const pad = padSum(d.style.padding, a);
            var content: f32 = 0;
            var least: f32 = 0;
            if (d.style.content != null and d.children == 0) {
                const c = d.style.content.?;
                content = if (a == 0) sane(c.max_width) else d.content_height;
                least = if (a == 0) @min(sane(c.min_width), content) else d.content_height;
            } else if (mainAxis(d.style) == a) {
                // On one line; wrapped, as narrow as its widest child.
                content = l.used(d, a);
                least = if (wraps(d)) l.widest(d, a) else content - l.sum(d, a, .size) + l.sum(d, a, .least);
            } else {
                // The lines (one unless wrapped) stacked, a gap apart.
                var first = d.first_child;
                while (first != .none) {
                    const ln = l.lineAt(d, first);
                    const gap = if (first == d.first_child) 0 else d.style.gap;
                    content += gap + ln.cross;
                    least += gap + ln.cross_least;
                    first = ln.end;
                }
            }
            d.size[a] = clamp(content + pad, s);
            d.least[a] = s.min orelse @min(least + pad, s.max);
        }
    }

    /// Grows or shrinks children along axis `a`, parents before children
    /// (the list forwards), so each parent's size is final when its
    /// children are fitted into it.
    fn grow(l: *Layout, a: usize) void {
        for (l.nodes.items) |*d| {
            if (d.children == 0) continue;
            const inner = d.size[a] - padSum(d.style.padding, a);
            var c = d.first_child;
            while (c != .none) : (c = l.get(c).next_sibling) {
                const cd = l.get(c);
                const s = sizeOf(cd.style, a);
                if (s.kind == .percent) cd.size[a] = clamp(fraction(s) * @max(0, inner), s);
            }
            if (mainAxis(d.style) == a) {
                if (wraps(d)) l.breakLines(d, inner);
                var first = d.first_child;
                while (first != .none) {
                    const ln = l.lineAt(d, first);
                    const rem = inner - ln.main;
                    if (rem > epsilon) l.spread(ln, a, rem) else if (rem < -epsilon) l.squeeze(ln, a, -rem);
                    first = ln.end;
                }
                continue;
            }
            // Across: grow (and stretch) fill the line, and what's too
            // big shrinks. Unwrapped, the line is the whole inside.
            const stretch = d.style.cross_align == .stretch;
            var first = d.first_child;
            while (first != .none) {
                const ln = l.lineAt(d, first);
                const line = if (wraps(d)) ln.cross else inner;
                c = first;
                while (c != ln.end) : (c = l.get(c).next_sibling) {
                    const cd = l.get(c);
                    const s = sizeOf(cd.style, a);
                    if (s.kind == .grow or (stretch and s.kind == .fit)) {
                        cd.size[a] = @max(cd.least[a], clamp(line, s));
                    } else if (s.kind == .fit and cd.size[a] > line) {
                        cd.size[a] = @max(cd.least[a], line);
                    }
                }
                first = ln.end;
            }
        }
    }

    /// Marks where the lines of the wrapping `d` start: a line ends
    /// before a child whose size (its fit size, or its percent) would
    /// take it past `inner`. A child too big for any line has one alone.
    fn breakLines(l: *Layout, d: *const Data, inner: f32) void {
        const a = mainAxis(d.style);
        var line: f32 = 0;
        var c = d.first_child;
        while (c != .none) : (c = l.get(c).next_sibling) {
            const cd = l.get(c);
            cd.line_start = c == d.first_child or line + d.style.gap + cd.size[a] > inner + epsilon;
            line = if (cd.line_start) cd.size[a] else line + d.style.gap + cd.size[a];
        }
    }

    /// The line of `d`'s children starting at `first`: all of them unless
    /// `d` wraps.
    fn lineAt(l: *const Layout, d: *const Data, first: Node) Line {
        const main = mainAxis(d.style);
        var ln: Line = .{ .first = first, .end = .none, .count = 0, .main = 0, .cross = 0, .cross_least = 0 };
        var c = first;
        while (c != .none) : (c = l.get(c).next_sibling) {
            const cd = l.get(c);
            if (ln.count > 0 and wraps(d) and cd.line_start) {
                ln.end = c;
                break;
            }
            if (ln.count > 0) ln.main += d.style.gap;
            ln.count += 1;
            ln.main += cd.size[main];
            ln.cross = @max(ln.cross, cd.size[1 - main]);
            ln.cross_least = @max(ln.cross_least, cd.least[1 - main]);
        }
        return ln;
    }

    /// Gives `rem` to the growing children on `ln`, by weight, lowest
    /// size per weight first, so they even out (water filling), up to
    /// their max.
    fn spread(l: *Layout, ln: Line, a: usize, rem_: f32) void {
        var rem = rem_;
        var rounds: usize = 0;
        // Each round evens the lowest out with the next level, fills one
        // to its max, or uses up `rem`: at most two per child.
        while (rem > epsilon and rounds <= 2 * ln.count) : (rounds += 1) {
            var lowest = std.math.inf(f32);
            var c = ln.first;
            while (c != ln.end) : (c = l.get(c).next_sibling) {
                const cd = l.get(c);
                if (growable(cd, a)) lowest = @min(lowest, cd.size[a] / weightOf(cd, a));
            }
            var next = std.math.inf(f32);
            var weights: f32 = 0;
            var room = std.math.inf(f32);
            c = ln.first;
            while (c != ln.end) : (c = l.get(c).next_sibling) {
                const cd = l.get(c);
                if (!growable(cd, a)) continue;
                const w = weightOf(cd, a);
                if (cd.size[a] <= lowest * w + epsilon) {
                    weights += w;
                    room = @min(room, (sizeOf(cd.style, a).max - cd.size[a]) / w);
                } else next = @min(next, cd.size[a] / w);
            }
            if (weights == 0) break;
            // Per unit of weight.
            const add = @min(next - lowest, rem / weights, room);
            c = ln.first;
            while (c != ln.end) : (c = l.get(c).next_sibling) {
                const cd = l.get(c);
                if (!growable(cd, a)) continue;
                const w = weightOf(cd, a);
                if (cd.size[a] <= lowest * w + epsilon) cd.size[a] += add * w;
            }
            rem -= add * weights;
        }
    }

    /// Takes `over` back from the children on `ln` that aren't fixed,
    /// largest first, down to their `least`; what can't be taken
    /// overflows.
    fn squeeze(l: *Layout, ln: Line, a: usize, over_: f32) void {
        var over = over_;
        var rounds: usize = 0;
        while (over > epsilon and rounds <= 2 * ln.count) : (rounds += 1) {
            var largest = -std.math.inf(f32);
            var c = ln.first;
            while (c != ln.end) : (c = l.get(c).next_sibling) {
                const cd = l.get(c);
                if (shrinkable(cd, a)) largest = @max(largest, cd.size[a]);
            }
            var next = -std.math.inf(f32);
            var count: f32 = 0;
            var room = std.math.inf(f32);
            c = ln.first;
            while (c != ln.end) : (c = l.get(c).next_sibling) {
                const cd = l.get(c);
                if (!shrinkable(cd, a)) continue;
                if (cd.size[a] >= largest - epsilon) {
                    count += 1;
                    room = @min(room, cd.size[a] - cd.least[a]);
                } else next = @max(next, cd.size[a]);
            }
            if (count == 0) break;
            const take = @min(largest - next, over / count, room);
            c = ln.first;
            while (c != ln.end) : (c = l.get(c).next_sibling) {
                const cd = l.get(c);
                if (shrinkable(cd, a) and cd.size[a] >= largest - epsilon) cd.size[a] -= take;
            }
            over -= take * count;
        }
    }

    /// Positions, parents before children: per line, along the direction
    /// one after another, aligned in the space left; across, each aligned
    /// on its own within the line. Lines go one after another across, a
    /// gap apart. With no space left, children start at the start (they
    /// overflow at the end, where a scroll view can reach them).
    fn place(l: *Layout, origin: [2]f32) void {
        for (l.nodes.items) |*d| {
            if (d.parent == .none) d.pos = origin;
            if (d.children == 0) continue;
            const main = mainAxis(d.style);
            const cross = 1 - main;
            const p = d.style.padding;
            const inner_main = d.size[main] - padSum(p, main);
            var line_at = d.pos[cross] + padStart(p, cross);
            var first = d.first_child;
            while (first != .none) {
                const ln = l.lineAt(d, first);
                const line = if (wraps(d)) ln.cross else d.size[cross] - padSum(p, cross);
                var at = d.pos[main] + padStart(p, main) + factor(d.style.main_align) * @max(0, inner_main - ln.main);
                var c = first;
                while (c != ln.end) : (c = l.get(c).next_sibling) {
                    const cd = l.get(c);
                    cd.pos[main] = at;
                    at += cd.size[main] + d.style.gap;
                    cd.pos[cross] = line_at + factor(d.style.cross_align) * @max(0, line - cd.size[cross]);
                }
                line_at += line + d.style.gap;
                first = ln.end;
            }
        }
    }

    /// The sum of the sizes (or least sizes) of the children of `d` on
    /// axis `a`.
    fn sum(l: *const Layout, d: *const Data, a: usize, comptime field: enum { size, least }) f32 {
        var total: f32 = 0;
        var c = d.first_child;
        while (c != .none) : (c = l.get(c).next_sibling) total += @field(l.get(c), @tagName(field))[a];
        return total;
    }

    /// The largest least size of the children of `d` on axis `a`.
    fn widest(l: *const Layout, d: *const Data, a: usize) f32 {
        var most: f32 = 0;
        var c = d.first_child;
        while (c != .none) : (c = l.get(c).next_sibling) most = @max(most, l.get(c).least[a]);
        return most;
    }

    /// The children of `d` along axis `a`, one after another: their sizes
    /// and the gaps between them.
    fn used(l: *const Layout, d: *const Data, a: usize) f32 {
        if (d.children == 0) return 0;
        return d.style.gap * @as(f32, @floatFromInt(d.children - 1)) + l.sum(d, a, .size);
    }

    /// Where `n` is, after `solve`. Edges are rounded to whole pixels, so
    /// neighbours stay flush.
    pub fn rect(l: *const Layout, n: Node) Rect {
        const d = l.get(n).*;
        const x0 = @round(d.pos[0]);
        const y0 = @round(d.pos[1]);
        return .{ .x = x0, .y = y0, .w = @round(d.pos[0] + d.size[0]) - x0, .h = @round(d.pos[1] + d.size[1]) - y0 };
    }

    fn get(l: *const Layout, n: Node) *Data {
        std.debug.assert(@backingInt(n) < l.nodes.items.len); // a node of another layout, or none
        return &l.nodes.items[@backingInt(n)];
    }
};

/// Sizes closer than this are equal (sub-pixel float noise).
const epsilon = 0.01;

/// The most a weight counts for: weights summing past f32's range would
/// leave nothing to share.
const max_weight = 1e6;

fn sizeOf(style: Style, a: usize) Size {
    return if (a == 0) style.width else style.height;
}

fn mainAxis(style: Style) usize {
    return if (style.dir == .row) 0 else 1;
}

/// `d` puts its children on lines of their own (a row with `wrap`).
fn wraps(d: *const Layout.Data) bool {
    return d.style.wrap and d.style.dir == .row and d.children != 0;
}

/// A size a `Content` callback gave, made usable: NaN, infinite and
/// negative sizes are 0.
fn sane(v: f32) f32 {
    return if (std.math.isFinite(v) and v > 0) v else 0;
}

/// A percent size's fraction of its parent: 0 to 1.
fn fraction(s: Size) f32 {
    return @min(sane(s.value), 100) / 100;
}

fn weightOf(d: *const Layout.Data, a: usize) f32 {
    return @min(sane(sizeOf(d.style, a).weight), max_weight);
}

/// `v` within `s`'s min (0 if unset) and max; min wins when they cross.
fn clamp(v: f32, s: Size) f32 {
    return @max(s.min orelse 0, @min(v, s.max));
}

fn padStart(p: Padding, a: usize) f32 {
    return if (a == 0) p.left else p.top;
}

fn padSum(p: Padding, a: usize) f32 {
    return if (a == 0) p.left + p.right else p.top + p.bottom;
}

/// How far into the space left an alignment puts things.
fn factor(a: Align) f32 {
    return switch (a) {
        .start, .stretch => 0,
        .center => 0.5,
        .end => 1,
    };
}

fn growable(d: *const Layout.Data, a: usize) bool {
    const s = sizeOf(d.style, a);
    return s.kind == .grow and weightOf(d, a) > 0 and d.size[a] < s.max - epsilon;
}

fn shrinkable(d: *const Layout.Data, a: usize) bool {
    const s = sizeOf(d.style, a);
    return s.kind != .fixed and d.size[a] > d.least[a] + epsilon;
}

const testing = std.testing;

fn expectRect(l: *const Layout, n: Node, x: f32, y: f32, w: f32, h: f32) !void {
    try testing.expectEqual(Rect{ .x = x, .y = y, .w = w, .h = h }, l.rect(n));
}

const screen: Rect = .{ .x = 0, .y = 0, .w = 800, .h = 600 };

test "fixed children sit in a row after the padding, a gap apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(300), .height = .fixed(100), .padding = .xy(10, 5), .gap = 4 });
    const a = try l.node(root, .{ .width = .fixed(50), .height = .fixed(20) });
    const b = try l.node(root, .{ .width = .fixed(60), .height = .fixed(30) });
    l.solve(screen);
    try expectRect(&l, root, 0, 0, 300, 100);
    try expectRect(&l, a, 10, 5, 50, 20);
    try expectRect(&l, b, 64, 5, 60, 30);
}

test "a column stacks its children" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .dir = .column, .width = .fixed(300), .height = .fixed(300), .gap = 2 });
    const a = try l.node(root, .{ .width = .fixed(50), .height = .fixed(20) });
    const b = try l.node(root, .{ .width = .fixed(60), .height = .fixed(30) });
    l.solve(.{ .x = 7, .y = 9, .w = 800, .h = 600 });
    try expectRect(&l, root, 7, 9, 300, 300);
    try expectRect(&l, a, 7, 9, 50, 20);
    try expectRect(&l, b, 7, 31, 60, 30);
}

test "fit wraps the children, the gaps and the padding, nested" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const row = try l.node(.none, .{ .padding = .all(3), .gap = 4 });
    _ = try l.node(row, .{ .width = .fixed(50), .height = .fixed(20) });
    const col = try l.node(row, .{ .dir = .column, .gap = 1 });
    _ = try l.node(col, .{ .width = .fixed(10), .height = .fixed(30) });
    _ = try l.node(col, .{ .width = .fixed(15), .height = .fixed(5) });
    const empty = try l.node(row, .{ .padding = .all(2) }); // a leaf: its padding
    l.solve(screen);
    try expectRect(&l, col, 57, 3, 15, 36);
    try expectRect(&l, empty, 76, 3, 4, 4);
    try expectRect(&l, row, 0, 0, 3 + 50 + 4 + 15 + 4 + 4 + 3, 3 + 36 + 3);
}

test "fit stays within its min and max" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(500), .height = .fixed(500) });
    const small = try l.node(root, .{ .width = .{ .min = 40 }, .height = .{ .max = 10 } });
    _ = try l.node(small, .{ .width = .fixed(5), .height = .fixed(50) });
    l.solve(screen);
    try expectRect(&l, small, 0, 0, 40, 10);
}

test "grow takes what is left; growing children even out, smallest first" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(320), .height = .fixed(50), .padding = .xy(10, 0), .gap = 10 });
    const fixed = try l.node(root, .{ .width = .fixed(40), .height = .fixed(10) });
    const a = try l.node(root, .{ .width = .{ .kind = .grow, .min = 150 } });
    const b = try l.node(root, .{ .width = .grow });
    l.solve(screen);
    // 300 inside, 280 after gaps, 240 after `fixed`: `b` grows to 90
    // before `a` (already 150) would.
    try expectRect(&l, fixed, 10, 0, 40, 10);
    try expectRect(&l, a, 60, 0, 150, 0);
    try expectRect(&l, b, 220, 0, 90, 0);
}

test "growing children split the space evenly, up to their max" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(300), .height = .fixed(50) });
    const a = try l.node(root, .{ .width = .grow });
    const b = try l.node(root, .{ .width = .{ .kind = .grow, .max = 50 } });
    const c = try l.node(root, .{ .width = .grow });
    l.solve(screen);
    try expectRect(&l, a, 0, 0, 125, 0);
    try expectRect(&l, b, 125, 0, 50, 0);
    try expectRect(&l, c, 175, 0, 125, 0);
}

test "across the direction, grow fills the parent and the rest align" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(60), .padding = .all(5), .cross_align = .center });
    const tall = try l.node(root, .{ .width = .fixed(10), .height = .grow });
    const capped = try l.node(root, .{ .width = .fixed(10), .height = .{ .kind = .grow, .max = 20 } });
    const short = try l.node(root, .{ .width = .fixed(10), .height = .fixed(10) });
    l.solve(screen);
    try expectRect(&l, tall, 5, 5, 10, 50);
    try expectRect(&l, capped, 15, 20, 10, 20);
    try expectRect(&l, short, 25, 25, 10, 10);
}

test "children are aligned along the direction in the space left" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]Align{ .start, .center, .end }, [_]f32{ 0, 40, 80 }) |a, x| {
        var l: Layout = .init(arena.allocator());
        const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(10), .main_align = a, .cross_align = .end });
        const child = try l.node(root, .{ .width = .fixed(20), .height = .fixed(4) });
        l.solve(screen);
        try expectRect(&l, child, x, 6, 20, 4);
    }
}

test "too little room shrinks children, largest first, down to their min; fixed ones don't" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(10) });
    const fixed = try l.node(root, .{ .width = .fixed(30) });
    const big = try l.node(root, .{ .width = .{ .min = 10 } });
    _ = try l.node(big, .{ .width = .fixed(80) });
    const small = try l.node(root, .{ .width = .{ .min = 25 } });
    _ = try l.node(small, .{ .width = .fixed(40) });
    l.solve(screen);
    // 70 left for 80 + 40: `big` gives 40 to even out, then each gives 5.
    try expectRect(&l, fixed, 0, 0, 30, 0);
    try expectRect(&l, big, 30, 0, 35, 0);
    try expectRect(&l, small, 65, 0, 35, 0);
}

test "children that can't shrink enough overflow" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(50), .height = .fixed(10), .main_align = .center });
    const a = try l.node(root, .{ .width = .fixed(40) });
    const b = try l.node(root, .{ .width = .{ .min = 30 } });
    _ = try l.node(b, .{ .width = .fixed(60) });
    l.solve(screen);
    try expectRect(&l, a, 0, 0, 40, 0); // no room to center in: start
    try expectRect(&l, b, 40, 0, 30, 0);
}

test "a child wider than its parent shrinks across too, down to its content's minimum" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .dir = .column, .width = .fixed(50), .height = .fixed(100) });
    const squeezable = try l.node(root, .{ .padding = .xy(2, 0) });
    const inside = try l.node(squeezable, .{ .width = .{ .min = 20 }, .height = .fixed(5) });
    _ = try l.node(inside, .{ .width = .fixed(80) });
    const rigid = try l.node(root, .{});
    _ = try l.node(rigid, .{ .width = .fixed(80), .height = .fixed(10) });
    const fixed = try l.node(root, .{ .width = .fixed(80), .height = .fixed(10) });
    l.solve(screen);
    try expectRect(&l, squeezable, 0, 0, 50, 5);
    try expectRect(&l, inside, 2, 0, 46, 5);
    // A box never gets smaller than what its children can't give up: its
    // background stays under them.
    try expectRect(&l, rigid, 0, 5, 80, 10);
    try expectRect(&l, fixed, 0, 15, 80, 10);
}

test "along the direction a box shrinks no further than its children can" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(10) });
    const toolbar = try l.node(root, .{ .gap = 5, .padding = .xy(5, 0) });
    _ = try l.node(toolbar, .{ .width = .fixed(30) });
    _ = try l.node(toolbar, .{ .width = .fixed(30) });
    const text = try l.node(root, .{ .width = .{ .min = 10 } });
    _ = try l.node(text, .{ .width = .fixed(90) });
    l.solve(screen);
    // 165 into 100: `toolbar` can't give anything (its children are
    // fixed); `text` may go down to its min, 10, and gives 65.
    try expectRect(&l, toolbar, 0, 0, 75, 0);
    try expectRect(&l, text, 75, 0, 25, 0);
}

test "edge cases: min over max, padding over size, fit around grow, one child, solving twice" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(20), .gap = 3 });
    const crossed = try l.node(root, .{ .width = .{ .kind = .grow, .min = 30, .max = 10 } });
    const padded = try l.node(root, .{ .width = .fixed(10), .padding = .xy(20, 0) });
    const inner = try l.node(padded, .{ .width = .grow, .height = .fixed(4) });
    const wrap = try l.node(root, .{ .height = .fixed(20) });
    const only = try l.node(wrap, .{ .width = .grow, .height = .grow });
    for (0..2) |_| {
        l.solve(screen);
        try expectRect(&l, crossed, 0, 0, 30, 0); // min wins
        try expectRect(&l, padded, 33, 0, 10, 4);
        try expectRect(&l, inner, 53, 0, 0, 4); // nothing inside: 0 wide, after the padding
        try expectRect(&l, wrap, 46, 0, 0, 20); // fit: grow children add nothing along
        try expectRect(&l, only, 46, 0, 0, 20); // ...and fill across
    }
}

test "rounding with gaps keeps the gaps" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(101), .height = .fixed(10), .gap = 4 });
    const a = try l.node(root, .{ .width = .grow });
    const b = try l.node(root, .{ .width = .grow });
    const c = try l.node(root, .{ .width = .grow });
    l.solve(screen);
    // 93 / 3 = 31 each, exactly; then 101 - 8 = 93 shared in thirds.
    try expectRect(&l, a, 0, 0, 31, 0);
    try expectRect(&l, b, 35, 0, 31, 0);
    try expectRect(&l, c, 70, 0, 31, 0);
}

test "a growing root fills the bounds; roots are laid out apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const main = try l.node(.none, .{ .width = .grow, .height = .{ .kind = .grow, .max = 400 } });
    const side = try l.node(main, .{ .width = .fixed(100), .height = .grow });
    const popup = try l.node(.none, .{ .width = .fixed(30), .height = .fixed(30) });
    l.solve(.{ .x = 10, .y = 20, .w = 800, .h = 600 });
    try expectRect(&l, main, 10, 20, 800, 400);
    try expectRect(&l, side, 10, 20, 100, 400);
    try expectRect(&l, popup, 10, 20, 30, 30);
}

test "edges are whole pixels and neighbours stay flush" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(10) });
    var kids: [3]Node = undefined;
    for (&kids) |*k| k.* = try l.node(root, .{ .width = .grow, .height = .grow });
    l.solve(screen);
    var x: f32 = 0;
    for (kids) |k| {
        const r = l.rect(k);
        try testing.expectEqual(x, r.x);
        try testing.expectEqual(@round(r.w), r.w);
        x += r.w;
    }
    try testing.expectEqual(100, x);
}

test "an empty layout solves" {
    var l: Layout = .init(testing.allocator);
    l.solve(screen);
}

test "a growing root shrinks no further than its children can, unless its min allows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .grow, .height = .grow });
    _ = try l.node(root, .{ .width = .fixed(100), .height = .fixed(10) });
    const loose = try l.node(.none, .{ .width = .{ .kind = .grow, .min = 0 }, .height = .grow });
    _ = try l.node(loose, .{ .width = .fixed(100), .height = .fixed(10) });
    l.solve(.{ .x = 0, .y = 0, .w = 50, .h = 40 });
    try expectRect(&l, root, 0, 0, 100, 40);
    try expectRect(&l, loose, 0, 0, 50, 40); // min 0: it may, and its child overflows
}

/// Test content: `words` words 10 wide, as many to a line as fit, lines
/// 10 high.
const Words = struct {
    words: u32,

    fn content(w: *const Words) Content {
        return .{ .ctx = w, .max_width = @floatFromInt(w.words * 10), .min_width = 10, .height = height };
    }

    fn height(ctx: *const anyopaque, width: f32) f32 {
        const w: *const Words = @ptrCast(@alignCast(ctx));
        const per_line = @max(1, @floor(width / 10));
        return @ceil(@as(f32, @floatFromInt(w.words)) / per_line) * 10;
    }
};

test "text reflows to the width it gets, and its height follows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const words: Words = .{ .words = 10 };
    // A column 35 wide (plus padding): the text, 100 wide on one line,
    // narrows to 35, three words a line, four lines; the column fits them.
    const col = try l.node(.none, .{ .dir = .column, .width = .fixed(45), .padding = .all(5) });
    const text = try l.node(col, .{ .content = words.content() });
    l.solve(screen);
    try expectRect(&l, text, 5, 5, 35, 40);
    try expectRect(&l, col, 0, 0, 45, 50);
}

test "text in a row shrinks to the room left, down to its longest word" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const words: Words = .{ .words = 10 };
    const row = try l.node(.none, .{ .width = .fixed(100) });
    _ = try l.node(row, .{ .width = .fixed(50), .height = .fixed(5) });
    const text = try l.node(row, .{ .content = words.content() });
    l.solve(screen);
    try expectRect(&l, text, 50, 0, 50, 20); // 5 words a line
    try testing.expectEqual(20, l.rect(row).h);
    // No room at all: the text keeps its longest word and overflows.
    var m: Layout = .init(arena.allocator());
    const tight = try m.node(.none, .{ .width = .fixed(60) });
    _ = try m.node(tight, .{ .width = .fixed(60), .height = .fixed(5) });
    const squeezed = try m.node(tight, .{ .content = words.content() });
    m.solve(screen);
    try expectRect(&m, squeezed, 60, 0, 10, 100); // one word a line
}

test "text with room keeps one line; a fixed height wins over its content" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const words: Words = .{ .words = 3 };
    const root = try l.node(.none, .{ .dir = .column });
    const one = try l.node(root, .{ .content = words.content() });
    const capped = try l.node(root, .{ .width = .fixed(10), .height = .fixed(15), .content = words.content() });
    const grown = try l.node(root, .{ .width = .grow, .content = words.content() });
    l.solve(screen);
    try expectRect(&l, one, 0, 0, 30, 10);
    try expectRect(&l, capped, 0, 10, 10, 15);
    try expectRect(&l, grown, 0, 25, 30, 10);
}

/// Test content that reports bad numbers.
const Bad = struct {
    fn height(_: *const anyopaque, _: f32) f32 {
        return std.math.nan(f32);
    }
    fn negative(_: *const anyopaque, _: f32) f32 {
        return -50;
    }
};

test "content: padding, solving twice, several fit parents, min and max, bad numbers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const words: Words = .{ .words = 10 };
    // fixed column > fit row > fit column (padding 2) > text (padding 5).
    const root = try l.node(.none, .{ .dir = .column, .width = .fixed(45) });
    const row = try l.node(root, .{});
    const col = try l.node(row, .{ .dir = .column, .padding = .all(2) });
    const text = try l.node(col, .{ .padding = .all(5), .content = words.content() });
    // A node with children ignores its content.
    const parent = try l.node(root, .{ .content = words.content() });
    _ = try l.node(parent, .{ .width = .fixed(7), .height = .fixed(7) });
    // Max caps the width; min 0 lets it go under the longest word.
    const capped = try l.node(root, .{ .width = .{ .max = 25 }, .content = words.content() });
    for (0..2) |_| {
        l.solve(screen);
        try expectRect(&l, text, 2, 2, 41, 50); // 31 inside: 3 a line, 4 lines + 10
        try testing.expectEqual(54, l.rect(row).h);
        try expectRect(&l, parent, 0, 54, 7, 7);
        try expectRect(&l, capped, 0, 61, 25, 50);
    }
    var m: Layout = .init(arena.allocator());
    const tight = try m.node(.none, .{ .dir = .column, .width = .fixed(5) });
    const squeezed = try m.node(tight, .{ .width = .{ .min = 0 }, .content = words.content() });
    const nan = try m.node(tight, .{ .content = .{ .ctx = &words, .max_width = std.math.nan(f32), .min_width = -3, .height = Bad.height } });
    const neg = try m.node(tight, .{ .content = .{ .ctx = &words, .max_width = 5, .min_width = 5, .height = Bad.negative } });
    m.solve(screen);
    try expectRect(&m, squeezed, 0, 0, 5, 100);
    try expectRect(&m, nan, 0, 100, 0, 0);
    try expectRect(&m, neg, 0, 100, 5, 0);
}

test "content is measured at the whole pixels its rect will have at least" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    // Three growing children share 100: 33.33 each. The text is asked its
    // height at 33, the least its rect's width can round to, so the
    // widget wrapping at its rect's width needs no more lines.
    const Record = struct {
        var width: f32 = 0;
        fn height(_: *const anyopaque, w: f32) f32 {
            width = w;
            return 10;
        }
    };
    const row = try l.node(.none, .{ .width = .fixed(100) });
    _ = try l.node(row, .{ .width = .grow });
    _ = try l.node(row, .{ .width = .grow });
    const text = try l.node(row, .{ .width = .grow, .content = .{ .ctx = &Record.width, .max_width = 0, .min_width = 0, .height = Record.height } });
    l.solve(screen);
    try testing.expectEqual(33, Record.width);
    try testing.expect(l.rect(text).w >= Record.width);
}

test "grow weights share what is left in proportion, a clamped child's share going to the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(300), .height = .fixed(10) });
    const one = try l.node(root, .{ .width = .growBy(1) });
    const two = try l.node(root, .{ .width = .growBy(2) });
    const none = try l.node(root, .{ .width = .growBy(0), .padding = .xy(5, 0) });
    // 400: per unit of weight 100, but `capped` stops at 50 and its 50
    // goes to the others, by weight: 66.67 a unit.
    const capped = try l.node(.none, .{ .width = .fixed(400), .height = .fixed(10) });
    const a = try l.node(capped, .{ .width = .{ .kind = .grow, .max = 50 } });
    const b = try l.node(capped, .{ .width = .growBy(1) });
    const c = try l.node(capped, .{ .width = .growBy(2) });
    for (0..2) |_| {
        l.solve(screen);
        try expectRect(&l, one, 0, 0, 97, 0); // 290 by 1:2: 96.67, 193.33
        try expectRect(&l, two, 97, 0, 193, 0);
        try expectRect(&l, none, 290, 0, 10, 0); // weight 0: its fit size
        try expectRect(&l, a, 0, 0, 50, 0);
        try expectRect(&l, b, 50, 0, 117, 0);
        try expectRect(&l, c, 167, 0, 233, 0);
    }
}

test "weights even out by size per weight, from the children's fit sizes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(450), .height = .fixed(10) });
    // `big` already holds 150, 150 a unit of weight: `small` (weight 2)
    // grows alone until it holds 150 a unit too, 300, and that's all 300
    // left. (By size alone they would even out at 225 each.)
    const big = try l.node(root, .{ .width = .{ .kind = .grow, .min = 150 } });
    const small = try l.node(root, .{ .width = .growBy(2) });
    l.solve(screen);
    try expectRect(&l, big, 0, 0, 150, 0);
    try expectRect(&l, small, 150, 0, 300, 0);
}

test "percent sizes are of the parent's content box, on both axes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(220), .height = .fixed(120), .padding = .all(10), .gap = 10 });
    const quarter = try l.node(root, .{ .width = .percent(25), .height = .percent(50) });
    const rest = try l.node(root, .{ .width = .grow, .height = .percent(100) });
    const capped = try l.node(root, .{ .width = .{ .kind = .percent, .value = 50, .max = 30 } });
    // A root's percent is of the bounds.
    const half = try l.node(.none, .{ .width = .percent(50), .height = .percent(10) });
    // A fit parent is sized by its content first, then the percent is of that.
    const fit = try l.node(.none, .{ .dir = .column });
    _ = try l.node(fit, .{ .width = .fixed(80), .height = .fixed(10) });
    const bar = try l.node(fit, .{ .width = .percent(50), .height = .fixed(4) });
    for (0..2) |_| {
        l.solve(screen);
        try expectRect(&l, quarter, 10, 10, 50, 50);
        try expectRect(&l, rest, 70, 10, 100, 100);
        try expectRect(&l, capped, 180, 10, 30, 0);
        try expectRect(&l, half, 0, 0, 400, 60);
        try expectRect(&l, bar, 0, 10, 40, 4);
    }
}

test "stretch fills the cross axis within the child's min and max; fixed and percent sizes stay" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const row = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(40), .padding = .all(5), .cross_align = .stretch });
    const filled = try l.node(row, .{ .width = .fixed(10) });
    const capped = try l.node(row, .{ .width = .fixed(10), .height = .{ .max = 20 } });
    const fixed = try l.node(row, .{ .width = .fixed(10), .height = .fixed(8) });
    const pct = try l.node(row, .{ .width = .fixed(10), .height = .percent(50) });
    l.solve(screen);
    try expectRect(&l, filled, 5, 5, 10, 30);
    try expectRect(&l, capped, 15, 5, 10, 20); // at the start
    try expectRect(&l, fixed, 25, 5, 10, 8);
    try expectRect(&l, pct, 35, 5, 10, 15);
}

test "a stretched label is measured at its stretched width" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const Record = struct {
        var width: f32 = 0;
        fn height(_: *const anyopaque, w: f32) f32 {
            width = w;
            return 10;
        }
    };
    const col = try l.node(.none, .{ .dir = .column, .width = .fixed(100), .cross_align = .stretch });
    const text = try l.node(col, .{ .content = .{ .ctx = &Record.width, .max_width = 30, .min_width = 10, .height = Record.height } });
    l.solve(screen);
    try testing.expectEqual(100, Record.width);
    try expectRect(&l, text, 0, 0, 100, 10);
}

test "wrap breaks children into lines by their fit sizes; lines are a gap apart, grow per line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(100), .gap = 10, .wrap = true, .cross_align = .stretch });
    const a = try l.node(root, .{ .width = .fixed(40), .height = .fixed(10) });
    const b = try l.node(root, .{ .width = .fixed(40), .height = .fixed(20) });
    const c = try l.node(root, .{ .width = .fixed(40), .height = .fixed(10) });
    const d = try l.node(root, .{ .width = .grow }); // fit 0: fits after `c`
    const e = try l.node(root, .{ .width = .fixed(120), .height = .fixed(5) }); // too wide: its own line
    for (0..2) |_| {
        l.solve(screen);
        try expectRect(&l, a, 0, 0, 40, 10); // fixed: not stretched
        try expectRect(&l, b, 50, 0, 40, 20);
        try expectRect(&l, c, 0, 30, 40, 10);
        try expectRect(&l, d, 50, 30, 50, 10); // grows in its line, stretched to it
        try expectRect(&l, e, 0, 50, 120, 5);
        try expectRect(&l, root, 0, 0, 100, 55); // three lines and two gaps
    }
}

test "each wrapped line is aligned on its own, and children within their line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(100), .wrap = true, .main_align = .center, .cross_align = .end });
    const a = try l.node(root, .{ .width = .fixed(60), .height = .fixed(10) });
    const b = try l.node(root, .{ .width = .fixed(30), .height = .fixed(20) });
    const c = try l.node(root, .{ .width = .fixed(50), .height = .fixed(4) });
    l.solve(screen);
    // Lines packed at the top: 20 then 4 high.
    try expectRect(&l, a, 5, 10, 60, 10);
    try expectRect(&l, b, 65, 0, 30, 20);
    try expectRect(&l, c, 25, 20, 50, 4);
}

test "a wrapping row shrinks to its widest child and wraps; text wraps at the width its line gives" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const words: Words = .{ .words = 10 };
    const root = try l.node(.none, .{ .width = .fixed(80) });
    const chips = try l.node(root, .{ .wrap = true });
    const first = try l.node(chips, .{ .width = .fixed(60), .height = .fixed(10) });
    const text = try l.node(chips, .{ .content = words.content() }); // 100 wide on one line
    l.solve(screen);
    try expectRect(&l, chips, 0, 0, 80, 30);
    try expectRect(&l, first, 0, 0, 60, 10);
    try expectRect(&l, text, 0, 10, 80, 20); // its own line, squeezed: 8 words a line
}

test "weighted and wrapped children tile their parent at whole pixels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]f32{ 100, 101, 97.5, 333 }) |width| {
        var l: Layout = .init(arena.allocator());
        const root = try l.node(.none, .{ .width = .fixed(width), .height = .fixed(10), .wrap = true });
        var kids: [9]Node = undefined;
        for (&kids, 0..) |*k, i| k.* = try l.node(root, .{ .width = .{ .kind = .grow, .weight = @floatFromInt(i % 3 + 1), .min = width / 3.5 } });
        l.solve(screen);
        // Three to a line; each line from the left edge to the right.
        for (0..3) |line| {
            var x: f32 = 0;
            for (kids[line * 3 ..][0..3]) |k| {
                const r = l.rect(k);
                try testing.expectEqual(x, r.x);
                x += r.w;
            }
            try testing.expectEqual(@round(width), x);
        }
    }
}

test "hostile numbers: NaN, negative and infinite weights and percents, many children" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var l: Layout = .init(arena.allocator());
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const root = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(100) });
    const ok = try l.node(root, .{ .width = .growBy(1) });
    for ([_]f32{ nan, -1, inf, -inf }) |v| {
        _ = try l.node(root, .{ .width = .growBy(v) });
        _ = try l.node(root, .{ .width = .percent(v), .height = .percent(v) });
    }
    const huge = try l.node(root, .{ .width = .fixed(10), .height = .percent(1e30) });
    const heavy = try l.node(.none, .{ .width = .fixed(100), .height = .fixed(10) });
    const h1 = try l.node(heavy, .{ .width = .growBy(3e38) });
    const h2 = try l.node(heavy, .{ .width = .growBy(3e38) });
    // A column ignores wrap (see the header).
    const col = try l.node(.none, .{ .dir = .column, .wrap = true, .height = .fixed(10) });
    const tall = try l.node(col, .{ .width = .fixed(5), .height = .fixed(20) });
    const next = try l.node(col, .{ .width = .fixed(5), .height = .fixed(20) });
    l.solve(screen);
    try expectRect(&l, ok, 0, 0, 90, 0); // the others count as 0
    try expectRect(&l, huge, 90, 0, 10, 100); // at most 100%
    try expectRect(&l, h1, 0, 0, 50, 0);
    try expectRect(&l, h2, 50, 0, 50, 0);
    try expectRect(&l, tall, 0, 0, 5, 20);
    try expectRect(&l, next, 0, 20, 5, 20);
    // Many children in wrapped lines: every one placed, none past the end.
    var m: Layout = .init(arena.allocator());
    const many = try m.node(.none, .{ .width = .fixed(1000), .wrap = true, .gap = 1 });
    for (0..10_000) |i| _ = try m.node(many, .{ .width = if (i % 2 == 0) .grow else .fixed(@floatFromInt(i % 50)), .height = .fixed(3) });
    m.solve(screen);
    for (m.nodes.items[1..]) |d| try testing.expect(d.pos[0] + d.size[0] <= 1000.01);
    try testing.expect(m.rect(many).h > 0);
}

test "out of memory while a wrapping tree is built is an error, and nothing leaks" {
    const build = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var l: Layout = .init(arena.allocator());
            const root = try l.node(.none, .{ .width = .percent(50), .wrap = true, .cross_align = .stretch });
            for (0..20) |i| _ = try l.node(root, .{ .width = if (i % 3 == 0) .growBy(2) else .fixed(30) });
            l.solve(screen);
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, build, .{});
}
