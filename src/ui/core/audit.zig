// SPDX-License-Identifier: MIT

//! Accessibility audit of a frame: what it shows, not just its theme.
//!
//!     var findings = try zui.testing.audit(gpa, .fromFrame(&f, bitmap));
//!     defer findings.deinit();
//!     try findings.expectAccessible(.{});
//!
//! `Theme.audit` checks a theme's color pairs; this checks a built frame
//! (its semantic tree, input regions and draw list) and, for contrast,
//! the pixels it was drawn into, as Flutter's `meetsGuideline`, XCUITest's
//! `performAccessibilityAudit` and axe do. Each `Finding` names its node,
//! its `Rule` and the WCAG 2.2 criterion:
//! - `name` (4.1.2): an interactive node, or one read as one item (a list's
//!   or tree's item, a row, a cell), with no name as `semantics.accessibleName`
//!   works it out: no label, no `labelled_by`, and for roles named by their
//!   contents (`semantics.namedByContent`) no words described inside;
//! - `heading` (2.4.6): a heading with no words, its own or inside it;
//! - `target_size` (2.5.8): an enabled interactive node under 24 × 24
//!   logical pixels (links, inline in text, are the criterion's
//!   exception);
//! - `contrast` (1.4.3): text whose color, against the pixel behind it
//!   that differs from it most, is under 4.5:1 (3:1 at 24 px, or 18.66 px
//!   bold); text of disabled nodes is the criterion's exception, text
//!   outside the clip it's drawn in isn't seen;
//! - `focus_order` (2.4.3): Tab going back up within a column (a Tab stop
//!   wholly above the one before it, sharing some of its width);
//! - `hidden_focus` (2.4.11): a Tab stop clipped out of view or under a
//!   region that blocks it;
//! - `relation` (4.1.2): `labelled_by`, `described_by` or `controls`
//!   naming an id no node has.
//! The Tab stops are the regions Tab can reach: inside the topmost
//! modal's trap when one is open.
//!
//! Spec: https://www.w3.org/TR/WCAG22/

const std = @import("std");
const Ui = @import("Ui.zig");
const semantics = @import("semantics.zig");
const Node = semantics.Node;
const Role = semantics.Role;
const Region = @import("input.zig").Region;
const Id = @import("id.zig").Id;
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;
const Bitmap = @import("../render/Bitmap.zig");
const Color = @import("../render/color.zig").Color;
const Theme = @import("theme.zig").Theme;
const subtree = @import("../render/transform.zig");
const Transform = @import("../render/path.zig").Transform;

/// What a finding is about.
pub const Rule = enum {
    name,
    target_size,
    contrast,
    focus_order,
    hidden_focus,
    relation,
    /// A heading with no words (#1046).
    heading,

    /// #1140: its diagnostic code.
    pub fn code(r: Rule) @import("diagnostic.zig").Code {
        return switch (r) {
            .name => .unnamed,
            .target_size => .small_target,
            .contrast => .low_contrast,
            .focus_order => .focus_order,
            .hidden_focus => .hidden_focus,
            .relation => .broken_relation,
            .heading => .empty_heading,
        };
    }

    /// The WCAG 2.2 success criterion it checks.
    pub fn criterion(r: Rule) []const u8 {
        return switch (r) {
            .name, .relation => "4.1.2",
            .target_size => "2.5.8",
            .contrast => "1.4.3",
            .focus_order => "2.4.3",
            .hidden_focus => "2.4.11",
            .heading => "2.4.6",
        };
    }
};

/// One thing found.
pub const Finding = struct {
    rule: Rule,
    /// The node it's about; null for text no node holds.
    node: ?Node,
    /// Where (pixels).
    bounds: Rect,
    /// What's wrong, in words: "24 × 16 px, under 24 × 24".
    detail: []const u8,

    /// #1140: as a `zui.Diagnostic`: its code, the fix and its page.
    pub fn diagnostic(x: Finding) @import("diagnostic.zig").Diagnostic {
        return .{ .code = x.rule.code(), .message = x.detail, .where = .{
            .node = if (x.node) |n| n.label else "",
            .bounds = .{ .x = x.bounds.x, .y = x.bounds.y, .w = x.bounds.w, .h = x.bounds.h },
        } };
    }
};

/// What an audit looks at: a frame as built and drawn.
pub const Input = struct {
    nodes: []const Node,
    regions: []const Region,
    commands: []const DrawList.Command,
    /// Popups on surfaces of their own (`Frame.native_layers`): drawn
    /// over the window where they are, each with clips of its own.
    popups: []const Ui.NativeLayer = &.{},
    /// Pixels per logical pixel (the frame's scale).
    scale: f32,
    /// What the frame was drawn into; null skips `contrast`.
    bitmap: ?Bitmap = null,
    /// #1038: `commands` before this index lie under a modal dialog
    /// (`Frame.inactive_until`): their text isn't checked.
    inactive_until: usize = 0,

    /// The last frame `ui.run` built, drawn into `bitmap` (a headless
    /// window's `bitmap()`).
    pub fn fromUi(ui: *const Ui, bitmap: ?Bitmap) Input {
        return .{ .nodes = ui.semantics, .regions = ui.input.next.items, .commands = ui.drawn, .popups = ui.drawn_popups, .inactive_until = ui.drawn_inactive, .scale = ui.semantics_size.scale, .bitmap = bitmap };
    }

    /// A frame after `Frame.end`, drawn into `bitmap`.
    pub fn fromFrame(f: *const Ui.Frame, bitmap: ?Bitmap) Input {
        return .{ .nodes = f.semantics.nodes.items, .regions = if (f.input) |i| i.next.items else &.{}, .commands = f.list.commands.items, .popups = f.native_layers.items, .inactive_until = f.inactive_until, .scale = f.scale, .bitmap = bitmap };
    }
};

/// An audit's findings, in an arena of their own.
pub const Findings = struct {
    arena: std.heap.ArenaAllocator,
    items: []const Finding = &.{},

    pub fn deinit(fs: *Findings) void {
        fs.arena.deinit();
    }

    /// A finding to let pass: every field given must match.
    pub const Exempt = struct {
        rule: ?Rule = null,
        /// The node's label.
        label: ?[]const u8 = null,
    };

    pub const ExpectOptions = struct { exempt: []const Exempt = &.{} };

    /// Fails (`error.Inaccessible`) when any finding isn't exempt,
    /// printing each on stderr.
    pub fn expectAccessible(fs: Findings, opts: ExpectOptions) error{Inaccessible}!void {
        var failed = false;
        for (fs.items) |x| {
            if (exempt(x, opts.exempt)) continue;
            failed = true;
            std.debug.print("zui.testing.audit: {f} at {d}x{d}+{d}+{d}\n", .{ x.diagnostic(), x.bounds.w, x.bounds.h, x.bounds.x, x.bounds.y });
        }
        if (failed) return error.Inaccessible;
    }

    fn exempt(x: Finding, list: []const Exempt) bool {
        for (list) |e| {
            if (e.rule) |r| if (r != x.rule) continue;
            if (e.label) |l| if (!std.mem.eql(u8, if (x.node) |n| n.label else "", l)) continue;
            return true;
        }
        return false;
    }
};

/// The roles a user acts on: each needs a name and room to hit.
pub fn interactive(r: Role) bool {
    return switch (r) {
        .button, .checkbox, .text_input, .radio, .slider, .tab, .menuitem, .combobox, .spinbutton, .link, .toggle_button, .password_input, .search_input => true,
        else => false,
    };
}

/// The least target, logical pixels (WCAG 2.2's 2.5.8).
pub const min_target = 24;

/// Audits `in` (`gpa` for the findings).
pub fn audit(gpa: std.mem.Allocator, in: Input) error{OutOfMemory}!Findings {
    var fs: Findings = .{ .arena = .init(gpa) };
    errdefer fs.deinit();
    const a = fs.arena.allocator();
    var out: std.ArrayList(Finding) = .empty;
    var name_buf: [64]u8 = undefined;
    for (in.nodes, 0..) |n, k| {
        // Named as a screen reader names it (#1125): its label, its
        // labelling node's, or for a role named by its contents (a cell, a
        // row, a button of child widgets) the words inside it. A tree's or a
        // list's item is read as one: it needs a name too (#1018).
        const by_content = semantics.namedByContent(n.role);
        if ((interactive(n.role) or by_content) and n.role != .heading and n.role != .tooltip and
            semantics.accessibleName(in.nodes, k, &name_buf).len == 0)
        {
            const detail = if (by_content)
                "no name: nothing inside it is described and it has no label: describe what it holds, or give it a label"
            else
                "no name: give it a label";
            try out.append(a, .{ .rule = .name, .node = n, .bounds = n.bounds, .detail = detail });
        }
        // A heading with no words heads nothing a screen reader can say
        // (#1046; WCAG 2.4.6), its own or those it wraps (#1125).
        if (n.role == .heading and semantics.accessibleName(in.nodes, k, &name_buf).len == 0)
            try out.append(a, .{ .rule = .heading, .node = n, .bounds = n.bounds, .detail = "an empty heading: say what it heads" });
        if (interactive(n.role)) {
            // Through a transform its sides as drawn at their least (#954).
            const sides = n.target orelse [2]f32{ n.bounds.w, n.bounds.h };
            const w = sides[0] / in.scale;
            const h = sides[1] / in.scale;
            if (n.role != .link and !n.state.disabled and !n.state.clipped and (w < min_target or h < min_target))
                try out.append(a, .{ .rule = .target_size, .node = n, .bounds = n.bounds, .detail = try std.fmt.allocPrint(a, "{d} × {d} px, under {d} × {d}", .{ w, h, min_target, min_target }) });
        }
        for ([_]Id{ n.labelled_by, n.described_by, n.controls }, [_][]const u8{ "labelled_by", "described_by", "controls" }) |id, what| {
            if (id != .none and nodeOf(in.nodes, id) == null)
                try out.append(a, .{ .rule = .relation, .node = n, .bounds = n.bounds, .detail = try std.fmt.allocPrint(a, "{s} names a node that isn't there", .{what}) });
        }
    }
    try focusRules(a, in, &out);
    if (in.bitmap) |b| try contrastRule(a, in, b, &out);
    fs.items = out.items;
    return fs;
}

fn nodeOf(nodes: []const Node, id: Id) ?Node {
    if (id == .none) return null;
    for (nodes) |n| if (n.id == id) return n;
    return null;
}

/// Tab stops in Tab's order: `focus_order` and `hidden_focus`.
fn focusRules(a: std.mem.Allocator, in: Input, out: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    // Tab stays above the topmost trap (a modal's backdrop).
    var start: usize = in.regions.len;
    while (start > 0 and !in.regions[start - 1].sense.trap) start -= 1;
    var prev: ?Rect = null;
    for (in.regions[start..], start..) |r, k| {
        if (!r.sense.focus or !r.tab_stop) continue;
        // A widget's first region stands for it.
        const first = for (in.regions[start..k]) |q| {
            if (q.id == r.id) break false;
        } else true;
        if (!first) continue;
        const n = nodeOf(in.nodes, r.id);
        if (n) |node| if (node.state.disabled) continue;
        // Where it's drawn (#954): its node's bounds, else its rect through
        // the transform it was built in.
        const drawn = drawnOf(r, n);
        if (prev) |p| if (drawn.y + drawn.h <= p.y and drawn.x < p.x + p.w and p.x < drawn.x + drawn.w)
            try out.append(a, .{ .rule = .focus_order, .node = n, .bounds = drawn, .detail = "Tab goes back up to it" });
        prev = drawn;
        const c = centre(drawn);
        const hidden: ?[]const u8 = if (n != null and n.?.state.clipped) "clipped out of view" else for (in.regions[k + 1 ..]) |q| {
            if (q.id != r.id and q.sense.block and q.hits(.{ .x = c.x, .y = c.y })) break "under a region that blocks it";
        } else null;
        if (hidden) |why| try out.append(a, .{ .rule = .hidden_focus, .node = n, .bounds = drawn, .detail = why });
    }
}

/// A region's rect where it's drawn: its node's bounds (`popTransform`
/// sets them so), else the rect through its inverse's inverse.
fn drawnOf(r: Region, n: ?Node) Rect {
    if (n) |node| return node.bounds;
    const inv = r.inverse orelse return r.rect;
    const t = inv.inverse() orelse return r.rect;
    return subtree.rectThrough(t, r.rect);
}

const Point = struct { x: f32, y: f32 };

fn centre(r: Rect) Point {
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

fn inside(r: Rect, p: Point) bool {
    return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
}

fn cut(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    return .{ .x = x0, .y = y0, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x0), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y0) };
}

/// Text against the pixels behind it: each glyph's box, its color against
/// the pixel there that contrasts with it most (the background, where
/// the glyph's own pixels are near its color). A node's text is found once.
/// ponytail: a glyph's box is its em scaled (0.6 wide, 0.75 up from the
/// baseline), not its outline; text over a picture is judged by its
/// lightest or darkest pixel.
fn contrastRule(a: std.mem.Allocator, in: Input, b: Bitmap, out: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    try contrastIn(a, in, in.commands, b, out);
    for (in.popups) |l| try contrastIn(a, in, l.list.commands.items, b, out);
}

/// `contrastRule` over one draw list, its clips its own.
fn contrastIn(a: std.mem.Allocator, in: Input, commands: []const DrawList.Command, b: Bitmap, out: *std.ArrayList(Finding)) error{OutOfMemory}!void {
    var clips: std.ArrayList(Rect) = .empty;
    // #954: each group's transform composed with those around it (null
    // none), and whether it's drawn at all (`usable`); review of #953:
    // its opacity times theirs, what text inside is drawn at.
    var groups: std.ArrayList(?Transform) = .empty;
    var alphas: std.ArrayList(f32) = .empty;
    var dead: usize = 0;
    const whole: Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(b.width), .h = @floatFromInt(b.height) };
    for (commands, 0..) |c, ci| switch (c) {
        .push_group => |g| {
            const outer: ?Transform = if (groups.items.len > 0) groups.items[groups.items.len - 1] else null;
            const t: ?Transform = if (g.transform) |gt| (if (outer) |o| gt.then(o) else gt) else outer;
            // As the renderer: its own transform and the one composed.
            const own_bad = if (g.transform) |gt| !subtree.usable(gt) else false;
            if (dead > 0 or own_bad or (t != null and !subtree.usable(t.?))) dead += 1;
            try groups.append(a, t);
            const around: f32 = if (alphas.items.len > 0) alphas.items[alphas.items.len - 1] else 1;
            try alphas.append(a, around * @as(f32, @floatFromInt(g.opacity)) / 255);
        },
        .pop_group => {
            _ = groups.pop();
            _ = alphas.pop();
            if (dead > 0) dead -= 1;
        },
        // ponytail: a clip inside a turned group by the box holding it.
        .push_clip => |r| {
            const t: ?Transform = if (groups.items.len > 0) groups.items[groups.items.len - 1] else null;
            try clips.append(a, cut(if (clips.items.len > 0) clips.items[clips.items.len - 1] else whole, if (t) |m| subtree.rectThrough(m, r) else r));
        },
        .pop_clip => _ = clips.pop(),
        .glyph => |g| {
            if (dead > 0) continue;
            // #1038: under a modal dialog, inactive (1.4.3's exception),
            // as Tab stops under its trap aren't checked.
            if (commands.ptr == in.commands.ptr and ci < in.inactive_until) continue;
            const t: ?Transform = if (groups.items.len > 0) groups.items[groups.items.len - 1] else null;
            const clip = if (clips.items.len > 0) clips.items[clips.items.len - 1] else whole;
            const em: Rect = .{ .x = g.x, .y = g.y - g.size * 0.75, .w = g.size * 0.6, .h = g.size * 0.75 };
            const box = cut(clip, if (t) |m| subtree.rectThrough(m, em) else em);
            if (box.w < 1 or box.h < 1 or g.color.a == 0) continue;
            // Its size as drawn: scaled by how much the transform stretches.
            const size = if (t) |m| g.size * @sqrt(@abs(m.a * m.d - m.b * m.c)) else g.size;
            const at: DrawList.Point = .{ .x = g.x + 0.5, .y = g.y - 0.5 };
            const origin = if (t) |m| m.apply(at) else at;
            // The node holding it: the innermost whose bounds hold its origin.
            var owner: ?Node = null;
            for (in.nodes) |n| if (inside(n.bounds, .{ .x = origin.x, .y = origin.y })) {
                owner = n;
            };
            if (owner) |n| {
                if (n.state.disabled) continue;
                const seen = for (out.items) |x| {
                    if (x.rule == .contrast and x.node != null and x.node.?.id == n.id and std.meta.eql(x.node.?.bounds, n.bounds)) break true;
                } else false;
                if (seen) continue;
            }
            var ink = g.color;
            if (alphas.items.len > 0) ink.a = @intFromFloat(@round(@as(f32, @floatFromInt(ink.a)) * alphas.items[alphas.items.len - 1]));
            // Not drawn at all (a fade's first frame): nothing to read.
            if (ink.a == 0) continue;
            const ratio = glyphContrast(b, box, ink);
            const large = size / in.scale >= 24 or (g.synthetic.bold and size / in.scale >= 18.66);
            const least: f32 = if (large) 3 else 4.5;
            if (ratio < least) try out.append(a, .{
                .rule = .contrast,
                .node = owner,
                .bounds = if (owner) |n| n.bounds else box,
                .detail = try std.fmt.allocPrint(a, "{d:.2}:1, under {d}:1", .{ ratio, least }),
            });
        },
        else => {},
    };
}

/// The best contrast `color` has with a pixel in `box` of `b`.
fn glyphContrast(b: Bitmap, box: Rect, color: Color) f32 {
    var best: f32 = 1;
    const x0: usize = @intFromFloat(@max(0, @floor(box.x)));
    const y0: usize = @intFromFloat(@max(0, @floor(box.y)));
    const x1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(b.width)), @ceil(box.x + box.w)));
    const y1: usize = @intFromFloat(@min(@as(f32, @floatFromInt(b.height)), @ceil(box.y + box.h)));
    var y = y0;
    while (y < y1) : (y += 1) {
        var x = x0;
        while (x < x1) : (x += 1) {
            const p = b.pixels[y * b.stride + x];
            const bg: Color = .{ .r = @truncate(p >> 16), .g = @truncate(p >> 8), .b = @truncate(p) };
            // Translucent text as it is drawn over what's there.
            const fg = bg.mix(.{ .r = color.r, .g = color.g, .b = color.b }, @as(f32, @floatFromInt(color.a)) / 255);
            best = @max(best, Theme.contrast(fg, bg));
        }
    }
    return best;
}

const testing = std.testing;
const t_ui = @import("../widgets/test_ui.zig");
const widgets = @import("../widgets/widgets.zig");

/// Builds a frame with `build`, ends and draws it, audits it.
fn auditOf(t: *t_ui.TestUi, w: f32, h: f32, build: anytype) !Findings {
    var f = try t.frame(w, h, 1);
    try @TypeOf(build).do(&f);
    try f.end();
    const b = try t.render(&f);
    defer testing.allocator.free(b.pixels);
    return audit(testing.allocator, .fromFrame(&f, b));
}

fn count(fs: Findings, rule: Rule) usize {
    var n: usize = 0;
    for (fs.items) |x| n += @intFromBool(x.rule == rule);
    return n;
}

fn background(f: *Ui.Frame) !void {
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });
}

test "#1046: an empty heading is found (white space, labelled by an empty label); one with words isn't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 200, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            try f.describe(.{ .role = .heading, .label = " ", .level = 2, .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 10 } });
            try f.describe(.{ .role = .heading, .label = "\t\n", .level = 2, .bounds = .{ .x = 0, .y = 10, .w = 200, .h = 10 } });
            try f.describe(.{ .role = .heading, .label = "Account", .level = 2, .bounds = .{ .x = 0, .y = 20, .w = 200, .h = 10 } });
            const empty = f.id(@src(), 0);
            const named = f.id(@src(), 1);
            try f.describe(.{ .id = empty, .role = .label, .label = "", .bounds = .{ .x = 0, .y = 30, .w = 200, .h = 10 } });
            try f.describe(.{ .id = named, .role = .label, .label = "Network", .bounds = .{ .x = 0, .y = 40, .w = 200, .h = 10 } });
            try f.describe(.{ .role = .heading, .labelled_by = empty, .level = 2, .bounds = .{ .x = 0, .y = 50, .w = 200, .h = 10 } });
            try f.describe(.{ .role = .heading, .labelled_by = named, .level = 2, .bounds = .{ .x = 0, .y = 60, .w = 200, .h = 10 } });
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(3, count(fs, .heading));
    try testing.expectEqual(0, count(fs, .name));
    try testing.expectEqualStrings("2.4.6", Rule.heading.criterion());
}

test "#1018: name: a tree or list item with no name is found" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 200, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            try f.beginNode(.{ .role = .tree, .label = "Layers", .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 100 } });
            try f.describe(.{ .id = f.id(@src(), 0), .role = .treeitem, .label = "", .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 30 } });
            try f.describe(.{ .id = f.id(@src(), 1), .role = .treeitem, .label = "Frame 1", .bounds = .{ .x = 0, .y = 30, .w = 200, .h = 30 } });
            try f.describe(.{ .id = f.id(@src(), 2), .role = .list_item, .label = "", .bounds = .{ .x = 0, .y = 60, .w = 200, .h = 30 } });
            f.endNode();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(2, count(fs, .name));
}

test "#684: name: an interactive node with no name is found; with a label, or labelled by another, it isn't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 200, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 10, .w = 60, .h = 30 }, "", .{});
            _ = try widgets.button(f, @src(), .{ .x = 100, .y = 10, .w = 60, .h = 30 }, "OK", .{});
            // Named by a label of its own.
            const l = f.id(@src(), 0);
            try f.describe(.{ .id = l, .role = .label, .label = "Size", .bounds = .{ .x = 10, .y = 50, .w = 60, .h = 30 } });
            try f.describe(.{ .id = f.id(@src(), 1), .role = .slider, .label = "", .bounds = .{ .x = 80, .y = 50, .w = 100, .h = 30 }, .labelled_by = l });
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .name));
    try testing.expectEqualStrings("4.1.2", fs.items[0].rule.criterion());
    try testing.expectError(error.Inaccessible, fs.expectAccessible(.{}));
    try fs.expectAccessible(.{ .exempt = &.{.{ .rule = .name }} });
    try fs.expectAccessible(.{ .exempt = &.{.{ .label = "" }} });
    try testing.expectError(error.Inaccessible, fs.expectAccessible(.{ .exempt = &.{.{ .rule = .contrast }} }));
    try testing.expectError(error.Inaccessible, fs.expectAccessible(.{ .exempt = &.{.{ .label = "OK" }} }));
}

test "#684: target size: under 24 x 24 logical pixels is found, at the frame's scale; a link and a disabled control aren't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 10, .w = 40, .h = 16 }, "Small", .{});
            _ = try widgets.button(f, @src(), .{ .x = 60, .y = 10, .w = 40, .h = 30 }, "Big", .{});
            _ = try widgets.button(f, @src(), .{ .x = 110, .y = 10, .w = 40, .h = 16 }, "Off", .{ .disabled = true });
            try f.describe(.{ .id = f.id(@src(), 0), .role = .link, .label = "here", .bounds = .{ .x = 160, .y = 10, .w = 30, .h = 14 } });
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .target_size));
    try testing.expectEqualStrings("Small", fs.items[0].node.?.label);
    // At twice the scale, 40 x 60 pixels is 20 x 30 logical: too narrow.
    var f = try t.frame(300, 100, 2);
    _ = try widgets.button(&f, @src(), .{ .x = 10, .y = 10, .w = 40, .h = 60 }, "Big", .{});
    try f.end();
    var fs2 = try audit(testing.allocator, .fromFrame(&f, null));
    defer fs2.deinit();
    try testing.expectEqual(1, count(fs2, .target_size));
}

test "#684: contrast: text too close to what's behind it is found; readable text, and a disabled control's, aren't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0xffffff) } });
            try widgets.label(f, .{ .x = 10, .y = 10, .w = 120, .h = 20 }, "Faint", .{ .color = .hex(0xcccccc) });
            try widgets.label(f, .{ .x = 10, .y = 40, .w = 120, .h = 20 }, "Dark", .{ .color = .hex(0x222222) });
            try widgets.label(f, .{ .x = 150, .y = 10, .w = 120, .h = 20 }, "Large", .{ .color = .hex(0x888888), .size = 26 }); // 3.5:1, large
            // A disabled control's text is the criterion's exception.
            try widgets.label(f, .{ .x = 150, .y = 60, .w = 120, .h = 20 }, "Off", .{ .color = .hex(0xcccccc) });
            try f.describe(.{ .id = f.id(@src(), 0), .role = .group, .label = "Off", .bounds = .{ .x = 150, .y = 60, .w = 120, .h = 20 }, .disabled = true });
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
    try testing.expectEqualStrings("Faint", fs.items[0].node.?.label);
    // Without pixels, no contrast check.
    var f = try t.frame(300, 100, 1);
    try widgets.label(&f, .{ .x = 10, .y = 10, .w = 120, .h = 20 }, "Faint", .{ .color = .hex(0xcccccc) });
    try f.end();
    var fs2 = try audit(testing.allocator, .fromFrame(&f, null));
    defer fs2.deinit();
    try testing.expectEqual(0, count(fs2, .contrast));
}

test "#1038: contrast: text under a modal dialog (inactive, its panel over it) isn't checked; the dialog's is" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 200, struct {
        fn do(f: *Ui.Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });
            // Drawn in the panel's color: read against the panel over it, it fails.
            try widgets.label(f, .{ .x = 100, .y = 90, .w = 120, .h = 20 }, "Under", .{ .color = f.theme.colors.surface });
            var open = true;
            const d = (try widgets.beginDialog(f, @src(), &open, 260, 160, .{ .title = "Over" })).?;
            try widgets.label(f, .{ .x = d.rect.x, .y = d.rect.y, .w = 80, .h = 20 }, "Faint", .{ .color = f.theme.colors.surface });
            try d.end();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
    try testing.expectEqualStrings("Faint", fs.items[0].node.?.label);
}

test "review of #1038: an empty modal layer (a dialog closing) leaves the text beneath checked" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0xffffff) } });
            try widgets.label(f, .{ .x = 10, .y = 10, .w = 120, .h = 20 }, "Faint", .{ .color = .hex(0xcccccc) });
            try f.pushLayer(.modal);
            try f.popLayer();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
}

test "review of #705: contrast: text on a popup's own surface (a native menu) is checked too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 100, 1);
    try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0xffffff) } });
    // The popup's layer: faint text, kept out of the list as `end`
    // keeps a native popup's.
    const k = f.list.commands.items.len;
    try widgets.label(&f, .{ .x = 10, .y = 10, .w = 120, .h = 20 }, "Faint", .{ .color = .hex(0xcccccc) });
    var layer: @import("../render/DrawList.zig") = .{};
    try layer.commands.appendSlice(f.arena, f.list.commands.items[k..]);
    f.list.commands.items.len = k;
    try f.end();
    try f.native_layers.append(f.arena, .{ .key = 1, .list = layer });
    const b = try t.render(&f);
    defer testing.allocator.free(b.pixels);
    var fs = try audit(testing.allocator, .fromFrame(&f, b));
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
}

test "#684: contrast: text clipped out of view isn't checked" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0xffffff) } });
            try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 300, .h = 50 } });
            try widgets.label(f, .{ .x = 10, .y = 60, .w = 120, .h = 20 }, "Gone", .{ .color = .hex(0xffffff) });
            try f.draw(.pop_clip);
            // Out of the clip again: seen.
            try widgets.label(f, .{ .x = 150, .y = 60, .w = 120, .h = 20 }, "Back", .{ .color = .hex(0xffffff) });
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
    try testing.expectEqualStrings("Back", fs.items[0].node.?.label);
}

test "#684: focus order: Tab going back up a column is found; across columns, or down, it isn't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 200, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            // A column built bottom first: Tab goes up.
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 100, .w = 80, .h = 30 }, "Second", .{});
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 10, .w = 80, .h = 30 }, "First", .{});
            // A second column, top to bottom: fine, though it goes up from "First".
            _ = try widgets.button(f, @src(), .{ .x = 150, .y = 10, .w = 80, .h = 30 }, "Third", .{});
            _ = try widgets.button(f, @src(), .{ .x = 150, .y = 100, .w = 80, .h = 30 }, "Fourth", .{});
            // Up, but to another column.
            _ = try widgets.button(f, @src(), .{ .x = 240, .y = 10, .w = 50, .h = 30 }, "Fifth", .{});
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .focus_order));
    for (fs.items) |x| if (x.rule == .focus_order) try testing.expectEqualStrings("First", x.node.?.label);
}

test "#684: hidden focus: a Tab stop clipped out, or under a blocking region, is found" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 200, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            try f.draw(.{ .push_clip = .{ .x = 0, .y = 0, .w = 300, .h = 60 } });
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 100, .w = 80, .h = 30 }, "Scrolled", .{});
            try f.draw(.pop_clip);
            _ = try widgets.button(f, @src(), .{ .x = 150, .y = 10, .w = 80, .h = 30 }, "Covered", .{});
            _ = try f.interact(f.id(@src(), 0), .{ .x = 140, .y = 0, .w = 100, .h = 50 }, .{ .block = true });
            _ = try widgets.button(f, @src(), .{ .x = 150, .y = 100, .w = 80, .h = 30 }, "Fine", .{});
            // Over it, but taking only clicks: it doesn't hide it.
            _ = try f.interact(f.id(@src(), 1), .{ .x = 140, .y = 90, .w = 100, .h = 50 }, .{ .click = true });
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(2, count(fs, .hidden_focus));
}

test "#684: relation: an id no node has is found" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            const there = f.id(@src(), 0);
            try f.describe(.{ .id = there, .role = .label, .label = "Name", .bounds = .{ .x = 10, .y = 10, .w = 80, .h = 30 } });
            try f.describe(.{ .id = f.id(@src(), 1), .role = .group, .label = "A", .bounds = .{ .x = 10, .y = 50, .w = 80, .h = 30 }, .labelled_by = there });
            try f.describe(.{ .id = f.id(@src(), 2), .role = .group, .label = "B", .bounds = .{ .x = 100, .y = 50, .w = 80, .h = 30 }, .described_by = f.id(@src(), 3) });
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .relation));
    try testing.expectEqualStrings("B", fs.items[0].node.?.label);
}

test "#684: fromUi audits the last frame ui.run built, the window's pixels for contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const App = struct {
        fn build(_: *@This(), f: *Ui.Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0xffffff) } });
            try widgets.label(f, .{ .x = 10, .y = 40, .w = 120, .h = 20 }, "Faint", .{ .color = .hex(0xdddddd) });
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 70, .w = 16, .h = 16 }, "x", .{});
        }
    };
    var app: App = .{};
    var w: @import("../platform/headless/Window.zig") = try .open(testing.allocator, 300, 120, 1);
    defer w.close();
    try t.ui.run(testing.io, &w, &app, App.build);
    var fs = try audit(testing.allocator, .fromUi(&t.ui, w.bitmap()));
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
    try testing.expectEqual(1, count(fs, .target_size));
}

test "#954: target size reads the box as drawn: 22 px scaled 1.2 passes, 26 px scaled 0.8 is found" {
    const matrixAt = @import("../render/transform.zig").matrixAt;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            const a: Rect = .{ .x = 20, .y = 20, .w = 60, .h = 22 };
            try f.pushTransform(matrixAt(.{ .scale = .{ 1.2, 1.2 } }, a, 1));
            _ = try widgets.button(f, @src(), a, "Grown", .{});
            try f.popTransform();
            const b: Rect = .{ .x = 150, .y = 20, .w = 60, .h = 26 };
            try f.pushTransform(matrixAt(.{ .scale = .{ 0.8, 0.8 } }, b, 1));
            _ = try widgets.button(f, @src(), b, "Shrunk", .{});
            try f.popTransform();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .target_size));
    for (fs.items) |x| if (x.rule == .target_size) try testing.expectEqualStrings("Shrunk", x.node.?.label);
}

test "review of #954: contrast reads text where it's drawn through a transform, its size as drawn" {
    const matrixAt = @import("../render/transform.zig").matrixAt;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = .hex(0xffffff) } });
            // Laid out on black (5.9:1 there), drawn on white (3.5:1).
            try f.draw(.{ .rect = .{ .bounds = .{ .x = 0, .y = 0, .w = 140, .h = 100 }, .color = .hex(0x000000) } });
            const a: Rect = .{ .x = 10, .y = 40, .w = 120, .h = 20 };
            try f.pushTransform(matrixAt(.{ .rotate = 90, .translate = .{ 150, 0 } }, a, 1));
            try widgets.label(f, a, "Faint", .{ .color = .hex(0x888888) });
            try f.popTransform();
            // Laid out at 13 px, drawn at 26 (3.5:1 is large text then).
            const b: Rect = .{ .x = 160, .y = 70, .w = 60, .h = 16 };
            try f.pushTransform(matrixAt(.{ .scale = .{ 2, 2 }, .origin = .{ 0, 0 } }, b, 1));
            try widgets.label(f, b, "Big", .{ .color = .hex(0x888888), .size = 13 });
            try f.popTransform();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
    for (fs.items) |x| if (x.rule == .contrast) try testing.expectEqualStrings("Faint", x.node.?.label);
}

test "review of #954: text inside a transform that isn't drawn isn't read for contrast" {
    const w = 300;
    const h = 100;
    var px: [w * h]u32 = @splat(0xffffffff);
    const glyph: DrawList.Command = .{ .glyph = .{ .font = 0, .id = 1, .size = 13, .x = 20, .y = 60, .color = .hex(0xeeeeee) } };
    const bounds: Rect = .{ .x = 0, .y = 0, .w = w, .h = h };
    for ([_]f32{ 1, 2e4 }, [_]usize{ 1, 0 }) |s, found| {
        // Stretched past `max_stretch`, nothing inside is drawn.
        const list = [_]DrawList.Command{ .{ .push_group = .{ .bounds = bounds, .transform = Transform.translation(-20, -60).then(.scaling(s, s)).then(.translation(20, 60)) } }, glyph, .pop_group };
        var fs = try audit(testing.allocator, .{ .nodes = &.{}, .regions = &.{}, .commands = &list, .scale = 1, .bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w } });
        defer fs.deinit();
        try testing.expectEqual(found, count(fs, .contrast));
    }
    // A group stretched past `max_stretch` inside one that shrinks it
    // back: usable together, not alone, so not drawn.
    const shrink = Transform.translation(-20, -60).then(.scaling(0.01, 0.01)).then(.translation(20, 60));
    const grow = Transform.translation(-20, -60).then(.scaling(2e4, 2e4)).then(.translation(20, 60));
    const nested = [_]DrawList.Command{ .{ .push_group = .{ .bounds = bounds, .transform = shrink } }, .{ .push_group = .{ .bounds = bounds, .transform = grow } }, glyph, .pop_group, .pop_group };
    var fs = try audit(testing.allocator, .{ .nodes = &.{}, .regions = &.{}, .commands = &nested, .scale = 1, .bitmap = .{ .pixels = &px, .width = w, .height = h, .stride = w } });
    defer fs.deinit();
    try testing.expectEqual(0, count(fs, .contrast));
}

test "review of #954: target size of a turned control is its sides as drawn, not the box holding it" {
    const matrixAt = @import("../render/transform.zig").matrixAt;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            // 20 × 20 turned 45°: a 28 px box holds it, still 20 a side.
            const a: Rect = .{ .x = 40, .y = 40, .w = 20, .h = 20 };
            try f.pushTransform(matrixAt(.{ .rotate = 45 }, a, 1));
            _ = try widgets.button(f, @src(), a, "Turned", .{});
            try f.popTransform();
            const b: Rect = .{ .x = 140, .y = 40, .w = 30, .h = 30 };
            try f.pushTransform(matrixAt(.{ .rotate = 45 }, b, 1));
            _ = try widgets.button(f, @src(), b, "Fine", .{});
            try f.popTransform();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .target_size));
    for (fs.items) |x| if (x.rule == .target_size) try testing.expectEqualStrings("Turned", x.node.?.label);
}

test "review of #954: focus order and hidden focus read Tab stops where they're drawn" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 300, 300, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 100, .w = 80, .h = 30 }, "First", .{});
            // Laid out above it, drawn below it: Tab goes down.
            try f.pushTransform(.translation(0, 150));
            _ = try widgets.button(f, @src(), .{ .x = 10, .y = 10, .w = 80, .h = 30 }, "Second", .{});
            try f.popTransform();
            // Laid out under a blocking region, drawn clear of it.
            try f.pushTransform(.translation(0, 100));
            _ = try widgets.button(f, @src(), .{ .x = 150, .y = 10, .w = 80, .h = 30 }, "Moved", .{});
            try f.popTransform();
            _ = try f.interact(f.id(@src(), 0), .{ .x = 140, .y = 0, .w = 100, .h = 50 }, .{ .block = true });
            // A button drawn clear, a blocking region moved over it.
            _ = try widgets.button(f, @src(), .{ .x = 150, .y = 200, .w = 80, .h = 30 }, "Covered", .{});
            try f.pushTransform(.translation(0, 200));
            _ = try f.interact(f.id(@src(), 1), .{ .x = 140, .y = 0, .w = 100, .h = 50 }, .{ .block = true });
            try f.popTransform();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(0, count(fs, .focus_order));
    try testing.expectEqual(1, count(fs, .hidden_focus));
    for (fs.items) |x| if (x.rule == .hidden_focus) try testing.expectEqualStrings("Covered", x.node.?.label);
}

test "review of #953: text in a group drawn at an opacity is read as drawn: faded" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 200, 60, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            try f.draw(.{ .push_group = .{ .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 60 }, .opacity = 40 } });
            try widgets.label(f, .{ .x = 10, .y = 10, .w = 180, .h = 30 }, "Faded text", .{});
            try f.draw(.pop_group);
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .contrast));
}

test "#1125: name: a cell nothing inside describes is found, with advice to describe its contents; one named by what's inside isn't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var fs = try auditOf(&t, 200, 100, struct {
        fn do(f: *Ui.Frame) !void {
            try background(f);
            const cell: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 30 };
            try f.beginNode(.{ .role = .grid, .label = "Files", .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 100 } });
            try f.beginNode(.{ .role = .row, .bounds = .{ .x = 0, .y = 0, .w = 200, .h = 30 } });
            // Drawn by the app with nothing described: nameless.
            try f.beginNode(.{ .role = .gridcell, .bounds = cell });
            f.endNode();
            // Named by the label inside it.
            try f.beginNode(.{ .role = .gridcell, .bounds = .{ .x = 100, .y = 0, .w = 100, .h = 30 } });
            try f.describe(.{ .role = .label, .label = "12 KiB", .bounds = .{ .x = 100, .y = 0, .w = 100, .h = 30 } });
            f.endNode();
            f.endNode();
            // A button of child widgets, named by them; a heading wrapping its words.
            try f.beginNode(.{ .id = f.id(@src(), 0), .role = .button, .bounds = .{ .x = 0, .y = 40, .w = 100, .h = 30 } });
            try f.describe(.{ .role = .label, .label = "Open", .bounds = .{ .x = 0, .y = 40, .w = 100, .h = 30 } });
            f.endNode();
            try f.beginNode(.{ .role = .heading, .level = 2, .bounds = .{ .x = 0, .y = 70, .w = 100, .h = 20 } });
            try f.describe(.{ .role = .label, .label = "Recent", .bounds = .{ .x = 0, .y = 70, .w = 100, .h = 20 } });
            f.endNode();
            f.endNode();
        }
    }{});
    defer fs.deinit();
    try testing.expectEqual(1, count(fs, .name));
    try testing.expectEqual(0, count(fs, .heading));
    for (fs.items) |it| if (it.rule == .name) {
        try testing.expectEqual(Role.gridcell, it.node.?.role);
        try testing.expect(std.mem.indexOf(u8, it.detail, "describe what it holds") != null);
    };
}
