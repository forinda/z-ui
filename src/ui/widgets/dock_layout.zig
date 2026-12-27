// SPDX-License-Identifier: MIT

//! Dock layouts: panels arranged in a tree of splits and tab stacks,
//! rearranged by dragging their tabs, as VS Code's editor groups,
//! JetBrains IDEs or Visual Studio do.
//!
//!     var v = try zui.widgets.beginDockLayout(f, @src(), rect, &app.layout, &app.panels, .{});
//!     while (try v.next()) |b| try panel(f, app.panels[b.panel].id, b.rect);
//!     try v.end();
//!
//! The tree is the app's plain value (`DockLayout`): fixed arrays, no
//! allocation, copied and compared as it is; `write` and `parse` turn it
//! into text and back (`(row 1 (stack 0 files) 2 (stack 1 a.zig b.zig))`)
//! for the app to save; unknown panel ids are dropped as it is read.
//!
//! A stack is a tab strip of its panels over the one shown. A tab dragged
//! out of its strip shows where it would land, a translucent preview in
//! a layer over the window: over a stack's edge (its outer quarter), a
//! new split beside it; over its middle or its tabs, a tab in it; near
//! the layout's own edges (not over tabs), a split across the whole of it. Escape cancels
//! the drag. A stack left empty goes, and a split left with one pane
//! gives its place to it. Splits resize by their dividers (`splitN`).
//! Pinned panels (`Panel.pinned`) stay where they are and can't be
//! closed from their tabs, nor can those not `closable` (`Panel.closes`).
//!
//! Every drag has a command (`DockLayout.command`, for the app's
//! shortcuts): `focus` the stack beside the focused one, `split` its
//! panel into a new stack on a side, `join` it to the stack beside,
//! `detach` it.
//!
//! A tab let go outside the window takes its panel out of the layout
//! (`DockLayout.detached`, #232): the app opens a window for it, with a
//! layout of its own, and `dockBack` puts it back where it was. The app
//! saves its windows with `writeWindows` and reads them back with
//! `parseWindows`.
//!
//! With the app's other windows open, a tab dragged out of its window
//! goes to the platform (#795: Wayland's `wl_data_device`, X11's own
//! windows), so another window's layout sees it: dropped on it, it
//! docks there as it would in its own (into a stack, beside a pane,
//! along the edges) and the layout sets `received`; the app `release`s
//! the panel from the layout it came from, which keeps its home for
//! `dockBack`. Dropped nowhere, the platform cancels it and it leaves
//! for a window of its own, as before; Escape cancels it.
// ponytail: the new window isn't moved with the pointer while the
// button is still held (Wayland's `xdg_toplevel.move` from the press);
// the builder's `dockLayout` sends no message for `received` (an app
// reads it in `update`); a tab dropped on another window outside its
// layout is taken by none, and stays where it was.
//!
//! See: https://code.visualstudio.com/docs/getstarted/userinterface#_editor-groups,
//! https://www.w3.org/WAI/ARIA/apg/patterns/tabs/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Dir = @import("../core/layout.zig").Dir;
const Icon = @import("../icons/icons.zig").Icon;
const pane = @import("pane.zig");
const tabs = @import("tabs.zig");
const dock = @import("dock.zig");
const menu = @import("menu.zig");
const menu_button = @import("menu_button.zig");
const lucide = @import("../icons/lucide.zig");

/// The app's panels: a layout names them by their index.
pub const Panel = dock.Panel;

/// Nodes in a layout, at most: splits and stacks together.
pub const max_nodes = 32;
/// Panes in one split, at most.
pub const max_kids = 8;
/// Tabs in one stack, at most.
pub const max_tabs = 32;
/// The longest layout text `parse` reads.
pub const max_text = 64 * 1024;

const none: u8 = 0xff;

/// Where a panel goes beside a target, or into it (`center`).
pub const Side = enum { left, right, top, bottom, center };

/// One node of the tree: a split of panes or a stack of tabs.
pub const Node = struct {
    used: bool = false,
    kind: enum { stack, split } = .stack,
    /// A split's direction: its panes side by side (row) or one under
    /// another (column).
    dir: Dir = .row,
    parent: u8 = none,
    /// A split's panes and their weights.
    kids: [max_kids]u8 = @splat(none),
    sizes: [max_kids]f32 = @splat(1),
    n_kids: u8 = 0,
    /// A stack's panels, in their tabs' order, and the one shown.
    tabs: [max_tabs]u16 = @splat(0),
    n_tabs: u8 = 0,
    active: u8 = 0,

    pub fn panels(n: *const Node) []const u16 {
        return n.tabs[0..n.n_tabs];
    }
};

/// What the keyboard asks of the stack with the focus.
pub const Command = union(enum) {
    /// Focus the stack on that side.
    focus: Side,
    /// Its panel shown into a new stack on that side.
    split: Side,
    /// Its panel shown into the stack on that side.
    join: Side,
    /// Its panel shown out of the layout, into a window of its own
    /// (`DockLayout.detached`, #232).
    detach,
};

/// Where a detached panel came from: what `dockBack` puts it back by.
pub const Home = struct {
    panel: u16,
    /// A panel of the stack it was in, to join; none when it was alone.
    with: ?u16 = null,
    /// Alone: a panel of the pane beside it, and its side of that pane.
    beside: ?u16 = null,
    side: Side = .right,
    /// How many splits down from that pane `beside`'s stack is: the
    /// pane is its stack's ancestor that many levels up.
    up: u8 = 0,
};

/// Homes kept, at most: the oldest goes first.
pub const max_homes = 16;

pub const Error = error{
    /// No room: `max_nodes`, `max_kids` or `max_tabs`.
    Full,
    /// A side other than `center` for a target that is no stack, or the
    /// center of a split.
    InvalidTarget,
};

pub const ParseError = error{ Malformed, TooLong };

/// The tree: the app keeps it, saves it (`write`) and reads it back
/// (`parse`).
pub const DockLayout = struct {
    nodes: [max_nodes]Node = @splat(.{}),
    root: u8 = 0,
    /// Set by the app (its shortcuts): done by `beginDockLayout` on the
    /// stack that has the focus, then cleared.
    command: ?Command = null,
    /// A panel shown out of the layout this frame (#232): its tab dropped
    /// outside the window, or `.detach`. It is no longer in the layout;
    /// the app opens a window for it (a layout of its own,
    /// `DockLayout.init(&.{p})`), or puts it back (`dockBack`), and sets
    /// this back to null.
    detached: ?u16 = null,
    /// #795: a panel dropped here from another window's layout: the app
    /// takes it out of that one (`release`) and sets this back to null.
    received: ?u16 = null,
    /// Where detached panels came from, newest last.
    homes: [max_homes]Home = undefined,
    n_homes: u8 = 0,
    /// #1025: the panel whose stack takes the whole layout, if any.
    maximized: ?u16 = null,
    /// #1025: the panel shown in the stack whose menu fired one of the
    /// app's `Options.stack_actions` this frame; the app clears it.
    acted_on: ?u16 = null,

    /// #1025: docks panel `panel`, closed, back where it last was: in
    /// its stack, else beside its neighbour, else at the layout's right.
    pub fn reopen(l: *DockLayout, panel: u16) Error!void {
        if (l.stackOf(panel) != null) return;
        return l.dockBack(panel);
    }

    /// One stack of `panels` (past `max_tabs` left out).
    pub fn init(panels: []const u16) DockLayout {
        var l: DockLayout = .{};
        l.nodes[0] = .{ .used = true };
        for (panels[0..@min(panels.len, max_tabs)]) |p| l.add(0, p);
        return l;
    }

    /// The stack panel `panel` is in, if any.
    pub fn stackOf(l: *const DockLayout, panel: u16) ?u8 {
        for (&l.nodes, 0..) |*n, i| if (n.used and n.kind == .stack) {
            for (n.panels()) |p| if (p == panel) return @intCast(i);
        };
        return null;
    }

    /// The stacks, in the order they are drawn (depth first).
    pub fn stacks(l: *const DockLayout, out: *[max_nodes]u8) []u8 {
        var todo: [max_nodes]u8 = undefined;
        var n_todo: usize = 1;
        todo[0] = l.root;
        var n: usize = 0;
        while (n_todo > 0) {
            n_todo -= 1;
            const i = todo[n_todo];
            const node = &l.nodes[i];
            if (node.kind == .stack) {
                out[n] = i;
                n += 1;
                continue;
            }
            var k = node.n_kids;
            while (k > 0) {
                k -= 1;
                todo[n_todo] = node.kids[k];
                n_todo += 1;
            }
        }
        return out[0..n];
    }

    /// Takes panel `panel` out of the layout, keeping where it was (a
    /// `Home`) for `dockBack`, and sets `detached`.
    /// #795: takes panel `panel` out of the layout as `detach` does,
    /// keeping its home, but opening no window (`detached` unset): it
    /// went into another window's layout (`received` there).
    pub fn release(l: *DockLayout, panel: u16) void {
        if (l.stackOf(panel) == null) return;
        const before = l.detached;
        l.detach(panel);
        l.detached = before;
    }

    pub fn detach(l: *DockLayout, panel: u16) void {
        const h = l.homeOf(panel) orelse return;
        l.drop(panel);
        l.keepHome(h);
        l.detached = panel;
    }

    /// Where panel `panel` is, for `dockBack` and `reopen`: a panel of
    /// its stack, else the pane beside it and its side; null when it
    /// isn't in the layout.
    fn homeOf(l: *const DockLayout, panel: u16) ?Home {
        const s = l.stackOf(panel) orelse return null;
        var h: Home = .{ .panel = panel };
        const n = &l.nodes[s];
        if (n.n_tabs > 1) {
            const k = std.mem.indexOfScalar(u16, n.panels(), panel).?;
            h.with = n.tabs[if (k == 0) 1 else 0];
        } else if (n.parent != none) {
            const q = &l.nodes[n.parent];
            const k = std.mem.indexOfScalar(u8, q.kids[0..q.n_kids], s).?;
            // The pane after it (it went before it), else the one before.
            const after = k + 1 < q.n_kids;
            if (after or k > 0) {
                var b = q.kids[if (after) k + 1 else k - 1];
                while (l.nodes[b].kind == .split) : (h.up += 1) b = l.nodes[b].kids[0];
                h.beside = if (l.nodes[b].n_tabs > 0) l.nodes[b].tabs[0] else null;
            }
            h.side = switch (q.dir) {
                .row => if (after) .left else .right,
                .column => if (after) .top else .bottom,
            };
        }
        return h;
    }

    /// Keeps `h`, newest last, replacing its panel's older home.
    fn keepHome(l: *DockLayout, h: Home) void {
        for (l.homes[0..l.n_homes], 0..) |old, k| if (old.panel == h.panel) {
            std.mem.copyForwards(Home, l.homes[k .. l.n_homes - 1], l.homes[k + 1 .. l.n_homes]);
            l.n_homes -= 1;
            break;
        };
        if (l.n_homes == max_homes) {
            std.mem.copyForwards(Home, l.homes[0 .. max_homes - 1], l.homes[1..max_homes]);
            l.n_homes -= 1;
        }
        l.homes[l.n_homes] = h;
        l.n_homes += 1;
    }

    /// Takes panel `panel` out, keeping no home; its stack, emptied, goes.
    fn drop(l: *DockLayout, panel: u16) void {
        const s = l.stackOf(panel) orelse return;
        l.remove(s, panel);
        l.collapse(s);
        if (l.maximized == panel) l.maximized = null;
    }

    /// Puts panel `panel` back where it was detached from, if that place
    /// is still there: into the stack of the panel it was with, or beside
    /// the pane it was beside; else at the layout's right.
    /// Its home is kept until it docks (no room: `error.Full`, and a
    /// later try goes to the same place).
    pub fn dockBack(l: *DockLayout, panel: u16) Error!void {
        var h: Home = .{ .panel = panel };
        const at = for (l.homes[0..l.n_homes], 0..) |old, k| {
            if (old.panel == panel) break k;
        } else null;
        if (at) |k| h = l.homes[k];
        try l.goHome(h);
        if (at) |k| {
            std.mem.copyForwards(Home, l.homes[k .. l.n_homes - 1], l.homes[k + 1 .. l.n_homes]);
            l.n_homes -= 1;
        }
    }

    fn goHome(l: *DockLayout, h: Home) Error!void {
        if (h.with) |w| if (l.stackOf(w)) |s| return l.dock(h.panel, s, .center);
        if (h.beside) |b| if (l.stackOf(b)) |s| {
            // The whole pane it was beside, as far up as it still goes.
            var t = s;
            for (0..h.up) |_| t = if (l.nodes[t].parent != none) l.nodes[t].parent else break;
            return l.dock(h.panel, t, h.side);
        };
        if (l.nodes[l.root].kind == .stack and l.nodes[l.root].n_tabs == 0) return l.dock(h.panel, l.root, .center);
        return l.dock(h.panel, l.root, .right);
    }

    /// Closes panel `panel`: its stack, emptied, goes. Where it was is
    /// kept for `reopen` (#1025).
    pub fn close(l: *DockLayout, panel: u16) void {
        const h = l.homeOf(panel) orelse return;
        l.drop(panel);
        l.keepHome(h);
    }

    /// Docks panel `panel` (anywhere in the layout or not yet) at `side`
    /// of node `target`: into it (`center`, a stack), or in a new stack
    /// beside it, splitting it or the split it is in.
    pub fn dock(l: *DockLayout, panel: u16, target: u8, side: Side) Error!void {
        if (target >= max_nodes or !l.nodes[target].used) return error.InvalidTarget;
        const from = l.stackOf(panel);
        if (side == .center) {
            const t = &l.nodes[target];
            if (t.kind != .stack) return error.InvalidTarget;
            if (from == target) return;
            if (t.n_tabs >= max_tabs) return error.Full;
            l.add(target, panel);
        } else {
            if (from == target and l.nodes[target].n_tabs == 1) return;
            var free: usize = 0;
            for (l.nodes) |n| free += @intFromBool(!n.used);
            if (free < 2) return error.Full;
            const s = l.alloc().?;
            l.nodes[s] = .{ .used = true };
            l.add(s, panel);
            l.beside(s, target, side);
        }
        if (from) |f| {
            l.remove(f, panel);
            l.collapse(f);
        }
    }

    /// Puts new stack `s` at `side` of `target`.
    fn beside(l: *DockLayout, s: u8, target: u8, side: Side) void {
        const dir: Dir = if (side == .left or side == .right) .row else .column;
        const first = side == .left or side == .top;
        const t = &l.nodes[target];
        // A split the same way: a pane at its start or end.
        if (t.kind == .split and t.dir == dir and t.n_kids < max_kids) {
            var sum: f32 = 0;
            for (t.sizes[0..t.n_kids]) |z| sum += z;
            insert(l, target, if (first) 0 else t.n_kids, s, sum / @as(f32, @floatFromInt(t.n_kids)));
            return;
        }
        // In a split the same way: beside it, halving its share.
        if (t.parent != none) {
            const p = &l.nodes[t.parent];
            if (p.dir == dir and p.n_kids < max_kids) {
                const k = std.mem.indexOfScalar(u8, p.kids[0..p.n_kids], target).?;
                p.sizes[k] /= 2;
                insert(l, t.parent, if (first) k else k + 1, s, p.sizes[k]);
                return;
            }
        }
        // Else a split of the two in its place.
        const sp = l.alloc().?;
        l.nodes[sp] = .{ .used = true, .kind = .split, .dir = dir, .n_kids = 2 };
        l.replace(target, sp);
        l.nodes[sp].kids[0] = if (first) s else target;
        l.nodes[sp].kids[1] = if (first) target else s;
        l.nodes[s].parent = sp;
        l.nodes[target].parent = sp;
    }

    fn insert(l: *DockLayout, sp: u8, at: usize, kid: u8, size: f32) void {
        const p = &l.nodes[sp];
        var k: usize = p.n_kids;
        while (k > at) : (k -= 1) {
            p.kids[k] = p.kids[k - 1];
            p.sizes[k] = p.sizes[k - 1];
        }
        p.kids[at] = kid;
        p.sizes[at] = size;
        p.n_kids += 1;
        l.nodes[kid].parent = sp;
    }

    fn alloc(l: *DockLayout) ?u8 {
        for (&l.nodes, 0..) |*n, i| if (!n.used) return @intCast(i);
        return null;
    }

    /// Adds `panel` to stack `s` (room checked by the caller), shown.
    fn add(l: *DockLayout, s: u8, panel: u16) void {
        const n = &l.nodes[s];
        n.tabs[n.n_tabs] = panel;
        n.active = n.n_tabs;
        n.n_tabs += 1;
    }

    /// Takes `panel` out of stack `s`; the one shown stays shown (the
    /// next, when it was this one).
    fn remove(l: *DockLayout, s: u8, panel: u16) void {
        const n = &l.nodes[s];
        const k = std.mem.indexOfScalar(u16, n.panels(), panel) orelse return;
        std.mem.copyForwards(u16, n.tabs[k .. n.n_tabs - 1], n.tabs[k + 1 .. n.n_tabs]);
        n.n_tabs -= 1;
        n.active = @intCast(tabs.afterClose(n.active, k, n.n_tabs + 1));
    }

    /// Node `old`'s place given to `new`.
    fn replace(l: *DockLayout, old: u8, new: u8) void {
        const p = l.nodes[old].parent;
        l.nodes[new].parent = p;
        if (p == none) {
            l.root = new;
            return;
        }
        const q = &l.nodes[p];
        const k = std.mem.indexOfScalar(u8, q.kids[0..q.n_kids], old).?;
        q.kids[k] = new;
    }

    /// An empty stack goes (the root stays, empty), and a split left
    /// with one pane gives it its place (and its share), with none goes.
    fn collapse(l: *DockLayout, s: u8) void {
        var c = s;
        while (true) {
            const n = &l.nodes[c];
            const empty = if (n.kind == .stack) n.n_tabs == 0 else n.n_kids == 0;
            if (!empty) return;
            if (c == l.root) {
                n.* = .{ .used = true };
                return;
            }
            const p = n.parent;
            n.* = .{};
            const q = &l.nodes[p];
            const k = std.mem.indexOfScalar(u8, q.kids[0..q.n_kids], c).?;
            std.mem.copyForwards(u8, q.kids[k .. q.n_kids - 1], q.kids[k + 1 .. q.n_kids]);
            std.mem.copyForwards(f32, q.sizes[k .. q.n_kids - 1], q.sizes[k + 1 .. q.n_kids]);
            q.n_kids -= 1;
            if (q.n_kids == 1) {
                l.replace(p, q.kids[0]);
                l.nodes[p] = .{};
                return;
            }
            c = p;
        }
    }

    /// Writes the layout as text, panels by their ids: `(row 1 (stack 0
    /// a b) 1 (stack 0 c))`, a stack's number the tab shown. Ids must be
    /// printable ASCII without spaces or parentheses (`error.InvalidId`).
    pub fn write(l: *const DockLayout, panels: []const Panel, w: *std.Io.Writer) (std.Io.Writer.Error || error{InvalidId})!void {
        try l.writeNode(l.root, panels, w);
        // #1025: the stack maximized, by the panel it shows.
        if (l.maximized) |m| if (m < panels.len and l.stackOf(m) != null) {
            if (!validId(panels[m].id)) return error.InvalidId;
            try w.print(" (maximized {s})", .{panels[m].id});
        };
    }

    fn writeNode(l: *const DockLayout, i: u8, panels: []const Panel, w: *std.Io.Writer) (std.Io.Writer.Error || error{InvalidId})!void {
        const n = &l.nodes[i];
        switch (n.kind) {
            .stack => {
                try w.print("(stack {d}", .{n.active});
                for (n.panels()) |p| {
                    if (p >= panels.len or !validId(panels[p].id)) return error.InvalidId;
                    try w.print(" {s}", .{panels[p].id});
                }
                try w.writeByte(')');
            },
            .split => {
                try w.print("({s}", .{@tagName(n.dir)});
                for (n.kids[0..n.n_kids], n.sizes[0..n.n_kids]) |k, z| {
                    try w.print(" {d} ", .{z});
                    try l.writeNode(k, panels, w);
                }
                try w.writeByte(')');
            },
        }
    }

    /// Reads a layout `write` wrote (untrusted: the app's saved file).
    /// Ids no panel has, and a panel named twice after the first, are
    /// dropped; stacks left empty go. Sizes that aren't positive numbers
    /// count 1 (zero stays: a pane dragged shut). Past `max_nodes`, `max_kids` or `max_tabs`, or text that
    /// isn't a layout: `error.Malformed`.
    pub fn parse(text: []const u8, panels: []const Panel) ParseError!DockLayout {
        if (text.len > max_text) return error.TooLong;
        var p: Parser = .{ .src = text, .panels = panels };
        const l = try p.layout();
        if (p.peek() != null) return error.Malformed;
        return l;
    }
};

/// A detached window (#232): its layout and size, logical pixels.
pub const Detached = struct {
    layout: DockLayout,
    width: i32 = 640,
    height: i32 = 480,
};

/// Writes the main layout and the detached windows' after it, then
/// the main layout's homes (where `dockBack` puts each back):
/// `(stack 0 a) (window 640 480 (stack 0 b)) (home b with a)`, or
/// `(home b beside a left 1)`. A home naming a panel past `panels` is
/// left out.
pub fn writeWindows(main: *const DockLayout, detached: []const Detached, panels: []const Panel, w: *std.Io.Writer) (std.Io.Writer.Error || error{InvalidId})!void {
    try main.write(panels, w);
    for (detached) |d| {
        try w.print(" (window {d} {d} ", .{ d.width, d.height });
        try d.layout.write(panels, w);
        try w.writeByte(')');
    }
    for (main.homes[0..main.n_homes]) |h| {
        if (h.panel >= panels.len or !validId(panels[h.panel].id)) continue;
        if (h.with) |x| {
            if (x >= panels.len or !validId(panels[x].id)) continue;
            try w.print(" (home {s} with {s})", .{ panels[h.panel].id, panels[x].id });
        } else if (h.beside) |x| {
            if (x >= panels.len or !validId(panels[x].id)) continue;
            try w.print(" (home {s} beside {s} {s} {d})", .{ panels[h.panel].id, panels[x].id, @tagName(h.side), h.up });
        }
    }
}

/// What `parseWindows` read: the main layout, and how many detached
/// windows it put in `out`.
pub const Windows = struct { main: DockLayout, count: usize = 0 };

/// Reads what `writeWindows` wrote, as `DockLayout.parse` reads a
/// layout; a panel already in the main layout or an earlier window is
/// dropped from a later one, a window left with no panel isn't kept,
/// sizes are kept within 1 to 16384; homes naming unknown panels are
/// dropped, past `max_homes` the oldest. More windows than `out`
/// holds: `error.Malformed`.
pub fn parseWindows(text: []const u8, panels: []const Panel, out: []Detached) ParseError!Windows {
    if (text.len > max_text) return error.TooLong;
    var p: Parser = .{ .src = text, .panels = panels };
    var r: Windows = .{ .main = try p.layout() };
    while (p.peek() != null) {
        try p.expect('(');
        const what = try p.word();
        if (std.mem.eql(u8, what, "home")) {
            try p.home(&r.main);
            continue;
        }
        if (!std.mem.eql(u8, what, "window")) return error.Malformed;
        const width = std.fmt.parseInt(i32, try p.word(), 10) catch return error.Malformed;
        const height = std.fmt.parseInt(i32, try p.word(), 10) catch return error.Malformed;
        var l = try p.layout();
        try p.expect(')');
        for (0..panels.len) |i| {
            const panel: u16 = @intCast(i);
            if (l.stackOf(panel) == null) continue;
            var seen = r.main.stackOf(panel) != null;
            for (out[0..r.count]) |d| seen = seen or d.layout.stackOf(panel) != null;
            if (seen) l.drop(panel);
        }
        if (l.nodes[l.root].kind == .stack and l.nodes[l.root].n_tabs == 0) continue;
        if (r.count == out.len) return error.Malformed;
        out[r.count] = .{ .layout = l, .width = std.math.clamp(width, 1, 16384), .height = std.math.clamp(height, 1, 16384) };
        r.count += 1;
    }
    return r;
}

/// Whether `id` can be written: printable ASCII, no space or parentheses.
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 255) return false;
    for (id) |c| if (c <= ' ' or c >= 0x7f or c == '(' or c == ')') return false;
    return true;
}

const Parser = struct {
    src: []const u8,
    at: usize = 0,
    panels: []const Panel,

    fn skip(p: *Parser) void {
        while (p.at < p.src.len and (p.src[p.at] == ' ' or p.src[p.at] == '\n' or p.src[p.at] == '\t' or p.src[p.at] == '\r')) p.at += 1;
    }

    fn peek(p: *Parser) ?u8 {
        p.skip();
        return if (p.at < p.src.len) p.src[p.at] else null;
    }

    fn expect(p: *Parser, c: u8) ParseError!void {
        if (p.peek() != c) return error.Malformed;
        p.at += 1;
    }

    fn word(p: *Parser) ParseError![]const u8 {
        p.skip();
        const start = p.at;
        while (p.at < p.src.len) : (p.at += 1) {
            const c = p.src[p.at];
            if (c <= ' ' or c >= 0x7f or c == '(' or c == ')') break;
        }
        if (p.at == start) return error.Malformed;
        return p.src[start..p.at];
    }

    /// The panel named `id`, if any.
    fn panelOf(p: *const Parser, id: []const u8) ?u16 {
        for (p.panels, 0..) |q, j| if (std.mem.eql(u8, q.id, id)) return @intCast(j);
        return null;
    }

    /// A home after `(home`: kept in `l` unless a panel is unknown.
    fn home(p: *Parser, l: *DockLayout) ParseError!void {
        const panel = p.panelOf(try p.word());
        const how = try p.word();
        const other = p.panelOf(try p.word());
        var h: Home = .{ .panel = panel orelse 0 };
        if (std.mem.eql(u8, how, "with")) {
            h.with = other;
        } else if (std.mem.eql(u8, how, "beside")) {
            h.beside = other;
            h.side = std.meta.stringToEnum(Side, try p.word()) orelse return error.Malformed;
            h.up = std.fmt.parseInt(u8, try p.word(), 10) catch return error.Malformed;
        } else return error.Malformed;
        try p.expect(')');
        if (panel == null or other == null) return;
        if (l.n_homes == max_homes) {
            std.mem.copyForwards(Home, l.homes[0 .. max_homes - 1], l.homes[1..max_homes]);
            l.n_homes -= 1;
        }
        l.homes[l.n_homes] = h;
        l.n_homes += 1;
    }

    /// A layout: its tree, then stacks emptied by dropped ids gone.
    fn layout(p: *Parser) ParseError!DockLayout {
        var l: DockLayout = .{};
        l.root = try p.node(&l, none);
        // #1025: `(maximized id)` after the tree, if there.
        const at = p.at;
        if (p.peek() == '(') {
            p.at += 1;
            if (std.mem.eql(u8, p.word() catch "", "maximized")) {
                l.maximized = p.panelOf(try p.word());
                try p.expect(')');
            } else p.at = at;
        }
        // A collapse frees only the stack and the splits it empties.
        var again = true;
        while (again) {
            again = false;
            for (&l.nodes, 0..) |*n, i| if (n.used and n.kind == .stack and n.n_tabs == 0 and i != l.root) {
                l.collapse(@intCast(i));
                again = true;
            };
        }
        // A split written with one pane: the pane in its place, as
        // `collapse` leaves splits.
        again = true;
        while (again) {
            again = false;
            for (&l.nodes, 0..) |*n, i| if (n.used and n.kind == .split and n.n_kids == 1) {
                l.replace(@intCast(i), n.kids[0]);
                n.* = .{};
                again = true;
            };
        }
        return l;
    }

    fn node(p: *Parser, l: *DockLayout, parent: u8) ParseError!u8 {
        try p.expect('(');
        const i = l.alloc() orelse return error.Malformed;
        l.nodes[i] = .{ .used = true, .parent = parent };
        const kind = try p.word();
        if (std.mem.eql(u8, kind, "stack")) {
            const active = std.fmt.parseInt(u8, try p.word(), 10) catch return error.Malformed;
            var shown: ?u16 = null;
            var k: usize = 0;
            while (p.peek() != ')') : (k += 1) {
                const id = try p.word();
                const panel = for (p.panels, 0..) |q, j| {
                    if (std.mem.eql(u8, q.id, id)) break @as(u16, @intCast(j));
                } else continue;
                if (l.stackOf(panel) != null) continue;
                const n = &l.nodes[i];
                if (n.n_tabs >= max_tabs) return error.Malformed;
                l.add(i, panel);
                if (k == active) shown = panel;
            }
            const n = &l.nodes[i];
            n.active = 0;
            if (shown) |s| n.active = @intCast(std.mem.indexOfScalar(u16, n.panels(), s).?);
        } else {
            l.nodes[i].kind = .split;
            l.nodes[i].dir = std.meta.stringToEnum(Dir, kind) orelse return error.Malformed;
            while (p.peek() != ')') {
                if (l.nodes[i].n_kids >= max_kids) return error.Malformed;
                const z = std.fmt.parseFloat(f32, try p.word()) catch return error.Malformed;
                const kid = try p.node(l, i);
                const n = &l.nodes[i];
                n.kids[n.n_kids] = kid;
                n.sizes[n.n_kids] = if (std.math.isFinite(z) and z >= 0) z else 1;
                n.n_kids += 1;
            }
            if (l.nodes[i].n_kids == 0) return error.Malformed;
        }
        try p.expect(')');
        return i;
    }
};

/// How a dock layout is built.
pub const Options = struct {
    /// Tells apart layouts built by the same call (in a loop).
    key: u64 = 0,
    /// #1025: the app's own items at the end of each stack's menu (their
    /// `action`s fired when chosen; `DockLayout.acted_on` the panel the
    /// stack showed).
    stack_actions: []const menu.Item = &.{},
    /// The least a pane of a split is, logical pixels.
    min: f32 = 80,
    /// How near the layout's edges (logical pixels) a tab dropped docks
    /// across the whole of it.
    edge: f32 = 24,
};

/// A stack to build: the panel it shows, in `rect`.
pub const Built = struct { stack: u8, panel: u16, rect: Rect };

/// What a layout keeps across frames.
const State = struct {
    /// Each stack's rect last frame, by node (zero for none): which the
    /// focus is in, which is beside it.
    last: [max_nodes]Rect = @splat(zero),
    /// The stack to hand the focus to as it's built, while the focus is
    /// still `hand_from` (one asked since stays).
    hand: ?u8 = null,
    hand_from: Id = .none,
    /// The panel whose tab is being dragged, found as the drag first
    /// shows, before a close or move can shift the tab indexes.
    drag_panel: ?u16 = null,
    /// Its strip: the drag's source, which hears how a drag handed to the
    /// platform ended (`Frame.dragEnded`, #795).
    drag_strip: Id = .none,
};

const zero: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

/// A dock layout being built: each stack in turn (`next`).
pub const LayoutView = struct {
    /// Ends the layout: drag previews and drops.
    pub fn end(v: *LayoutView) !void {
        return endDockLayout(v.f, v);
    }

    f: *Ui.Frame,
    id: Id,
    l: *DockLayout,
    panels: []const Panel,
    st: *State,
    opts: Options,
    rect: Rect,
    /// Each node's rect this frame.
    rects: [max_nodes]Rect = @splat(zero),
    order: [max_nodes]u8 = undefined,
    n_order: usize = 0,
    step: usize = 0,
    /// Each stack's strip id and rect this frame, by node.
    strips: [max_nodes]Id = @splat(.none),
    strip_rects: [max_nodes]Rect = @splat(zero),
    open: ?u8 = null,
    clipped: bool = false,
    regions_from: usize = 0,
    content_from: usize = 0,

    /// The next stack to build, or null once every stack is.
    pub fn next(v: *LayoutView) !?Built {
        try v.close();
        const f = v.f;
        while (v.step < v.n_order) {
            const s = v.order[v.step];
            v.step += 1;
            const node = &v.l.nodes[s];
            if (!node.used or node.kind != .stack or node.n_tabs == 0) continue;
            const r = v.rects[s];
            v.regions_from = regions(f);
            const content = try v.strip(s, r);
            if (node.n_tabs == 0) continue; // its last tab closed
            v.content_from = regions(f);
            const p = node.tabs[node.active];
            try f.beginNode(.{ .id = panelId(v.id, s), .role = .tab_panel, .label = v.panels[p].title, .bounds = content });
            v.open = s;
            try dock.clipTo(f, content);
            v.clipped = true;
            return .{ .stack = s, .panel = p, .rect = content };
        }
        return null;
    }

    fn close(v: *LayoutView) !void {
        const s = v.open orelse return;
        v.open = null;
        if (v.clipped) try dock.unclip(v.f, v.content_from);
        v.clipped = false;
        v.f.endNode();
        if (v.st.hand == s) {
            v.st.hand = null;
            const focused = if (v.f.input) |in| in.focused else .none;
            if (focused == v.st.hand_from and !handTo(v.f, v.content_from, regions(v.f))) _ = handTo(v.f, v.regions_from, regions(v.f));
        }
    }

    /// Stack `s`'s tab strip over `r`; returns the rect under it.
    fn strip(v: *LayoutView, s: u8, r: Rect) !Rect {
        const f = v.f;
        const node = &v.l.nodes[s];
        try f.draw(.{ .rect = .{ .bounds = r, .color = f.theme.colors.surface } });
        const h = @min(@import("common.zig").controlHeight(f), r.h);
        const n = node.n_tabs;
        const labels = try f.arena.alloc([]const u8, n);
        const icons = try f.arena.alloc(?Icon, n);
        const fixed = try f.arena.alloc(bool, n);
        const tags = try f.arena.alloc(u64, n);
        for (node.panels(), 0..) |p, k| {
            tags[k] = p;
            const q = v.panels[p];
            labels[k] = if (q.badge > 0) try std.fmt.allocPrint(f.arena, "{s} ({d})", .{ q.title, q.badge }) else q.title;
            icons[k] = q.icon;
            fixed[k] = !q.closes();
        }
        // #1025: the stack's menu at the strip's end.
        const mb = @min(h, r.w);
        const bar: Rect = .{ .x = r.x, .y = r.y, .w = r.w - mb, .h = h };
        var sel: usize = node.active;
        const res = try tabs.tabBar(f, @src(), bar, labels, &sel, .{
            .key = @backingInt(Id.of(v.id, @src(), s)),
            .label = "Panels",
            .panel = panelId(v.id, s),
            .closable = true,
            .reorder = true,
            .icons = icons,
            .fixed = fixed,
            .tags = tags,
        });
        v.strips[s] = res.strip;
        v.strip_rects[s] = bar;
        if (v.st.drag_panel == null) if (f.dragged()) |d| if (tabs.tabDragOf(d)) |t| {
            if (t.strip == @backingInt(res.strip) and t.tab < n) {
                v.st.drag_panel = node.tabs[@intCast(t.tab)];
                v.st.drag_strip = res.strip;
            }
        };
        // A pinned panel stays where it is.
        if (res.moved) |m| if (m.from < n and v.panels[node.tabs[m.from]].pinned) {
            sel = node.active;
        } else if (m.from < n and m.to < n) {
            const p = node.tabs[m.from];
            if (m.from < m.to) {
                std.mem.copyForwards(u16, node.tabs[m.from..m.to], node.tabs[m.from + 1 .. m.to + 1]);
            } else {
                std.mem.copyBackwards(u16, node.tabs[m.to + 1 .. m.from + 1], node.tabs[m.to..m.from]);
            }
            node.tabs[m.to] = p;
        };
        if (sel < n) node.active = @intCast(sel);
        // Closed from the highest, so the others keep their indexes.
        var closed = res.closed;
        while (closed.len > 0) {
            var hi: usize = 0;
            for (closed, 0..) |c, k| if (c > closed[hi]) {
                hi = k;
            };
            const c = closed[hi];
            if (c < node.n_tabs and v.panels[node.tabs[c]].closes()) v.l.remove(s, node.tabs[c]);
            const rest = try f.arena.alloc(usize, closed.len - 1);
            @memcpy(rest[0..hi], closed[0..hi]);
            @memcpy(rest[hi..], closed[hi + 1 ..]);
            closed = rest;
        }
        if (node.n_tabs == 0) v.l.collapse(s);
        if (node.n_tabs > 0) try v.stackMenu(s, .{ .x = r.x + r.w - mb, .y = r.y, .w = mb, .h = h });
        return .{ .x = r.x, .y = r.y + h, .w = r.w, .h = @max(0, r.h - h) };
    }

    /// #1025: stack `s`'s menu: its panels; the panel shown moved into
    /// the stack beside, or to a window of its own; the stack maximized
    /// or restored; the panel closed; the app's own items.
    fn stackMenu(v: *LayoutView, s: u8, at: Rect) !void {
        const f = v.f;
        const l = v.l;
        const node = &l.nodes[s];
        const p = node.tabs[node.active];
        const fixed = v.panels[p].pinned;
        var items: std.ArrayList(menu.Item) = .empty;
        for (node.panels(), 0..) |q, k| try items.append(f.arena, .{ .label = v.panels[q].title, .checked = k == node.active });
        try items.append(f.arena, .{ .separator = true });
        const moves = [_]struct { Side, []const u8 }{ .{ .left, "Move Left" }, .{ .right, "Move Right" }, .{ .top, "Move Up" }, .{ .bottom, "Move Down" } };
        const first_move = items.items.len;
        for (moves) |mv| try items.append(f.arena, .{ .label = mv[1], .disabled = fixed or besideOf(v.st, l, s, mv[0]) == null or l.maximized != null });
        try items.append(f.arena, .{ .label = "Move to New Window", .disabled = fixed });
        try items.append(f.arena, .{ .separator = true });
        const maxi = items.items.len;
        try items.append(f.arena, .{ .label = if (l.maximized != null) "Restore Stack" else "Maximize Stack" });
        try items.append(f.arena, .{ .label = "Close Panel", .disabled = !v.panels[p].closes() });
        const own = items.items.len + @intFromBool(v.opts.stack_actions.len > 0);
        if (v.opts.stack_actions.len > 0) {
            try items.append(f.arena, .{ .separator = true });
            try items.appendSlice(f.arena, v.opts.stack_actions);
        }
        const pick = (try menu_button.menuButton(f, @src(), at, "", items.items, .{ .key = @backingInt(Id.of(v.id, @src(), s)), .icon = lucide.ellipsis, .label = "Stack Options", .variant = .flat })) orelse return;
        const k = pick.item;
        const focused = if (f.input) |in| in.focused else .none;
        if (k < node.n_tabs) {
            node.active = @intCast(k);
        } else if (k >= first_move and k < first_move + moves.len) {
            if (besideOf(v.st, l, s, moves[k - first_move][0])) |b| {
                l.dock(p, b, .center) catch return;
                v.st.hand = l.stackOf(p);
                v.st.hand_from = focused;
            }
        } else if (k == first_move + moves.len) {
            v.st.hand_from = focused;
            detachFrom(v.st, l, s, p);
        } else if (k == maxi) {
            l.maximized = if (l.maximized != null) null else p;
        } else if (k == maxi + 1) {
            l.close(p);
        } else if (k >= own) {
            l.acted_on = p;
        }
    }
};

fn regions(f: *const Ui.Frame) usize {
    return if (f.input) |in| in.next.items.len else 0;
}

/// Focuses the first Tab stop among this frame's regions `from..to`.
fn handTo(f: *Ui.Frame, from: usize, to: usize) bool {
    const in = f.input orelse return false;
    const end = @min(to, in.next.items.len);
    for (in.next.items[@min(from, end)..end]) |reg| if (reg.sense.focus and reg.tab_stop) {
        f.focus(reg.id);
        return true;
    };
    return false;
}

/// The id of stack `s`'s panel node: what its tabs control.
pub fn panelId(layout: Id, s: u8) Id {
    return .of(layout, @src(), s);
}

/// The stack last frame's widget `w` was in.
fn stackAt(st: *const State, f: *const Ui.Frame, w: Id) ?u8 {
    if (w == .none) return null;
    const in = f.input orelse return null;
    for (in.regions.items) |reg| if (reg.id == w) {
        const cx = reg.rect.x + reg.rect.w / 2;
        const cy = reg.rect.y + reg.rect.h / 2;
        for (st.last, 0..) |r, i| if (cx >= r.x and cx < r.x + r.w and cy >= r.y and cy < r.y + r.h) return @intCast(i);
        return null;
    };
    return null;
}

/// The stack beside `s` on `side` (last frame's rects): the nearest of
/// those wholly past its edge that overlap it across.
fn besideOf(st: *const State, l: *const DockLayout, s: u8, side: Side) ?u8 {
    const a = st.last[s];
    var best: ?u8 = null;
    var best_d: f32 = std.math.inf(f32);
    for (st.last, 0..) |b, i| {
        if (i == s or b.w <= 0 or !l.nodes[i].used or l.nodes[i].kind != .stack) continue;
        const across = switch (side) {
            .left, .right => b.y < a.y + a.h and a.y < b.y + b.h,
            .top, .bottom => b.x < a.x + a.w and a.x < b.x + b.w,
            .center => false,
        };
        if (!across) continue;
        const d: f32 = switch (side) {
            .left => a.x - (b.x + b.w),
            .right => b.x - (a.x + a.w),
            .top => a.y - (b.y + b.h),
            .bottom => b.y - (a.y + a.h),
            .center => -1,
        };
        if (d < -1 or d >= best_d) continue;
        best_d = d;
        best = @intCast(i);
    }
    return best;
}

/// Starts the layout in `rect`: does the keyboard's command, lays out
/// its splits (their dividers too), then `next` gives each stack.
pub fn beginDockLayout(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, l: *DockLayout, panels: []const Panel, opts: Options) !LayoutView {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    var v: LayoutView = .{ .f = f, .id = id, .l = l, .panels = panels, .st = st, .opts = opts, .rect = rect };
    // Panels the app no longer has: gone from the layout.
    for (&l.nodes, 0..) |*n, i| if (n.used and n.kind == .stack) {
        var k: usize = n.n_tabs;
        while (k > 0) {
            k -= 1;
            if (n.tabs[k] >= panels.len) l.remove(@intCast(i), n.tabs[k]);
        }
        l.collapse(@intCast(i));
    };
    if (l.command) |c| {
        l.command = null;
        const focused = if (f.input) |in| in.focused else .none;
        st.hand_from = focused;
        if (stackAt(st, f, focused)) |s| if (l.nodes[s].used and l.nodes[s].kind == .stack and l.nodes[s].n_tabs > 0) {
            const p = l.nodes[s].tabs[l.nodes[s].active];
            switch (c) {
                .focus => |side| if (besideOf(st, l, s, side)) |b| {
                    st.hand = b;
                },
                .split => |side| if (!panels[p].pinned and side != .center) {
                    l.dock(p, s, side) catch {};
                    st.hand = l.stackOf(p);
                },
                .join => |side| if (!panels[p].pinned) if (besideOf(st, l, s, side)) |b| {
                    l.dock(p, b, .center) catch {};
                    st.hand = l.stackOf(p);
                },
                .detach => if (!panels[p].pinned) detachFrom(st, l, s, p),
            }
        };
    }
    // #1025: a stack maximized takes the layout alone; one whose panel
    // left the layout is maximized no more.
    const maxed: ?u8 = if (l.maximized) |m| l.stackOf(m) else null;
    if (maxed == null) l.maximized = null;
    // Rects, top down; a split's panes by its dividers.
    var todo: [max_nodes]u8 = undefined;
    var n_todo: usize = 1;
    todo[0] = maxed orelse l.root;
    v.rects[todo[0]] = rect;
    while (n_todo > 0) {
        n_todo -= 1;
        const i = todo[n_todo];
        const node = &l.nodes[i];
        if (node.kind == .stack) {
            v.order[v.n_order] = i;
            v.n_order += 1;
            continue;
        }
        const ps = try f.arena.alloc(pane.Pane, node.n_kids);
        for (ps, node.sizes[0..node.n_kids]) |*q, z| q.* = .{ .size = z, .min = opts.min };
        const rs = try pane.splitN(f, @src(), v.rects[i], node.dir, ps, .{ .key = @backingInt(Id.of(id, @src(), i)), .label = "Resize Panes" });
        for (ps, 0..) |q, k| node.sizes[k] = q.size;
        var k: usize = node.n_kids;
        while (k > 0) {
            k -= 1;
            v.rects[node.kids[k]] = rs[k];
            todo[n_todo] = node.kids[k];
            n_todo += 1;
        }
    }
    sixth(&v);
    return v;
}

/// #1025: F6 and Shift+F6 round the stacks laid out, in layout order,
/// from the one the focus is in; the stack's panel's first control (else
/// its tabs) takes the focus as it's built.
fn sixth(v: *LayoutView) void {
    const f = v.f;
    const focused = if (f.input) |in| in.focused else .none;
    var here: ?u8 = null;
    var seen = false;
    for (f.events, 0..) |ev, n| {
        if (ev != .key or !ev.key.pressed or ev.key.sym != .f6) continue;
        const m = ev.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        if (!seen) here = stackAt(v.st, f, if (f.targets.len == f.events.len) f.targets[n] else focused);
        seen = true;
        var at: ?usize = null;
        if (here) |h| for (v.order[0..v.n_order], 0..) |o, j| if (o == h) {
            at = j;
        };
        const count = v.n_order;
        if (count == 0) return;
        for (1..count + 1) |step| {
            const j = if (at) |a|
                (if (m.shift) (a + count * 2 - step) % count else (a + step) % count)
            else if (m.shift) count - step else step - 1;
            const o = v.order[j];
            if (v.l.nodes[o].n_tabs == 0) continue;
            here = o;
            break;
        }
    }
    if (seen) if (here) |h| {
        v.st.hand = h;
        v.st.hand_from = focused;
    };
}

/// Detaches panel `p` from stack `s`, the focus handed to what's left
/// of the stack, else the stack beside it (last frame's rects).
fn detachFrom(st: *State, l: *DockLayout, s: u8, p: u16) void {
    // A panel staying, found before the detach renumbers the nodes.
    const node = &l.nodes[s];
    var stays: ?u16 = null;
    for (node.panels()) |q| if (q != p) {
        stays = q;
        break;
    };
    if (stays == null) for ([_]Side{ .left, .right, .top, .bottom }) |side| if (besideOf(st, l, s, side)) |b| {
        const o = &l.nodes[b];
        if (o.n_tabs > 0) stays = o.tabs[o.active];
        break;
    };
    l.detach(p);
    if (stays) |q| st.hand = l.stackOf(q);
}

/// Ends the layout `beginDockLayout` started, after its stacks: a tab
/// dragged over it shows where it would land, and docks there when
/// dropped.
fn endDockLayout(f: *Ui.Frame, v: *LayoutView) !void {
    while (try v.next()) |_| {}
    const l = v.l;
    const st = v.st;
    // #1025: Escape in a maximized stack, taken by nothing in it, restores.
    if (l.maximized) |m| if (!f.escape_taken) if (l.stackOf(m)) |ms| {
        const focused = if (f.input) |in| in.focused else .none;
        for (f.events, 0..) |ev, n| if (ev == .key and ev.key.pressed and ev.key.sym == .escape and !ev.key.repeat) {
            const to = if (f.targets.len == f.events.len) f.targets[n] else focused;
            if (stackAt(st, f, to) == ms) {
                l.maximized = null;
                f.escape_taken = true;
                break;
            }
        };
    };
    st.last = @splat(zero);
    for (v.order[0..v.n_order]) |s| if (l.nodes[s].used and l.nodes[s].kind == .stack) {
        st.last[s] = v.rects[s];
    };
    st.hand = null;

    // A tab of one of this layout's strips, dragged: its panel as it
    // was grabbed (`strip`), wherever closes and moves since put it.
    const p = f.dragged() orelse {
        // #795: handed to the platform toward the app's other windows and
        // dropped nowhere: into a window of its own. Taken by one, its
        // layout has it (`received`, the app `release`s it here).
        if (st.drag_panel) |panel| if (f.dragEnded(st.drag_strip) == .cancelled) if (l.stackOf(panel)) |s| if (!v.panels[panel].pinned) {
            st.hand_from = if (f.input) |in| in.focused else .none;
            detachFrom(st, l, s, panel);
        };
        st.drag_panel = null;
        return;
    };
    const t = tabs.tabDragOf(p) orelse return;
    // #795: another window's tab, over this layout: docked here when
    // dropped on it.
    if (f.draggedFrom() != null) return foreign(f, v, t);
    const panel = st.drag_panel orelse return;
    const from = l.stackOf(panel) orelse return;
    const node = &l.nodes[from];
    if (v.panels[panel].pinned) return;
    // Let go outside the window: out of the layout, into a window of
    // its own (Wayland's implicit grab still sends where). Handed to the
    // platform (#795), the release isn't ours: its end says.
    if (!f.dragHandedOut()) for (f.events) |ev| if (ev == .pointer_button and ev.pointer_button.button == .left and !ev.pointer_button.pressed) {
        const b = ev.pointer_button;
        if (b.x < 0 or b.y < 0 or b.x >= f.width or b.y >= f.height) {
            st.hand_from = if (f.input) |in| in.focused else .none;
            detachFrom(st, l, from, panel);
            return;
        }
    };
    const d = f.dropTarget(v.rect, &.{tabs.tab_kind}) orelse return;
    const where = zone(v, d.at.x, d.at.y) orelse return;
    // Where it is now: nothing to show.
    if (where.target == from and (where.side == .center or node.n_tabs == 1)) return;
    if (d.dropped) {
        l.dock(panel, where.target, where.side) catch {};
        return;
    }
    try preview(f, v, where);
}

/// #795: a tab of another window's layout (its panel the drag's tag),
/// over this one: shown where it would land, and docked there when
/// dropped (`received`); its home here, if it had one, forgotten.
fn foreign(f: *Ui.Frame, v: *LayoutView, t: tabs.TabDrag) !void {
    const l = v.l;
    if (t.tag >= v.panels.len) return;
    const panel: u16 = @intCast(t.tag);
    if (v.panels[panel].pinned or l.stackOf(panel) != null) return;
    const d = f.dropTarget(v.rect, &.{tabs.tab_kind}) orelse return;
    const where = zone(v, d.at.x, d.at.y) orelse return;
    if (!d.dropped) return preview(f, v, where);
    l.dock(panel, where.target, where.side) catch return;
    for (l.homes[0..l.n_homes], 0..) |h, k| if (h.panel == panel) {
        std.mem.copyForwards(Home, l.homes[k .. l.n_homes - 1], l.homes[k + 1 .. l.n_homes]);
        l.n_homes -= 1;
        break;
    };
    l.received = panel;
}

/// Where a tab dragged over the layout would land, over everything.
fn preview(f: *Ui.Frame, v: *const LayoutView, where: Zone) !void {
    const r = v.rects[where.target];
    const half_w = @round(r.w / 2);
    const half_h = @round(r.h / 2);
    const shown: Rect = switch (where.side) {
        .center => r,
        .left => .{ .x = r.x, .y = r.y, .w = half_w, .h = r.h },
        .right => .{ .x = r.x + r.w - half_w, .y = r.y, .w = half_w, .h = r.h },
        .top => .{ .x = r.x, .y = r.y, .w = r.w, .h = half_h },
        .bottom => .{ .x = r.x, .y = r.y + r.h - half_h, .w = r.w, .h = half_h },
    };
    const c = f.theme.colors;
    try f.pushLayer(.popup);
    try f.draw(.{ .rect = .{ .bounds = shown, .color = c.accent.fade(0.25) } });
    try f.draw(.{ .border = .{ .bounds = shown, .color = c.accent, .width = @max(1, @round(2 * f.scale)) } });
    try f.popLayer();
}

const Zone = struct { target: u8, side: Side };

/// Where a tab dropped at (x, y) goes: near the layout's edges, beside
/// all of it; over a stack's tabs or middle, into it; over its outer
/// quarter, beside it.
fn zone(v: *const LayoutView, x: f32, y: f32) ?Zone {
    const r = v.rect;
    const e = v.opts.edge * v.f.scale;
    // Over tabs: into their stack, even in an edge's band (the top's,
    // under a strip along it, is no edge).
    for (v.order[0..v.n_order]) |s| {
        const sr = v.strip_rects[s];
        if (x >= sr.x and x < sr.x + sr.w and y >= sr.y and y < sr.y + sr.h) return .{ .target = s, .side = .center };
    }
    if (x < r.x + e) return .{ .target = v.l.root, .side = .left };
    if (x >= r.x + r.w - e) return .{ .target = v.l.root, .side = .right };
    if (y < r.y + e) return .{ .target = v.l.root, .side = .top };
    if (y >= r.y + r.h - e) return .{ .target = v.l.root, .side = .bottom };
    for (v.order[0..v.n_order]) |s| {
        const b = v.rects[s];
        if (!(x >= b.x and x < b.x + b.w and y >= b.y and y < b.y + b.h)) continue;
        const sr = v.strip_rects[s];
        const fx = (x - b.x) / b.w;
        const fy = (y - sr.y - sr.h) / @max(1, b.h - sr.h);
        const m = @min(@min(fx, 1 - fx), @min(fy, 1 - fy));
        if (m >= 0.25) return .{ .target = s, .side = .center };
        if (m == fx) return .{ .target = s, .side = .left };
        if (m == 1 - fx) return .{ .target = s, .side = .right };
        if (m == fy) return .{ .target = s, .side = .top };
        return .{ .target = s, .side = .bottom };
    }
    return null;
}

const testing = std.testing;

const test_panels = [_]Panel{
    .{ .id = "files", .title = "Files" },
    .{ .id = "a.zig", .title = "a.zig" },
    .{ .id = "b.zig", .title = "b.zig" },
    .{ .id = "terminal", .title = "Terminal" },
};

fn textOf(l: *const DockLayout, buf: []u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try l.write(&test_panels, &w);
    return w.buffered();
}

fn expectText(l: *const DockLayout, want: []const u8) !void {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(want, try textOf(l, &buf));
}

test "#231: a panel docked beside a stack splits it; into a stack, a tab; a stack emptied goes and its split with it" {
    var l: DockLayout = .init(&.{ 1, 2 });
    try expectText(&l, "(stack 1 a.zig b.zig)");
    try l.dock(2, l.root, .right);
    try expectText(&l, "(row 1 (stack 0 a.zig) 1 (stack 0 b.zig))");
    // Beside a stack in a row: a third pane, halving its share.
    try l.dock(3, l.stackOf(2).?, .right);
    try expectText(&l, "(row 1 (stack 0 a.zig) 0.5 (stack 0 b.zig) 0.5 (stack 0 terminal))");
    // The other way: a column in its place.
    try l.dock(0, l.stackOf(1).?, .top);
    try expectText(&l, "(row 1 (column 1 (stack 0 files) 1 (stack 0 a.zig)) 0.5 (stack 0 b.zig) 0.5 (stack 0 terminal))");
    // Into a stack: a tab, shown; its old stack goes, the column with it.
    try l.dock(0, l.stackOf(1).?, .center);
    try expectText(&l, "(row 1 (stack 1 a.zig files) 0.5 (stack 0 b.zig) 0.5 (stack 0 terminal))");
    // The edge of a split the same way: a pane at its end, an equal share.
    try l.dock(0, l.root, .left);
    try expectText(&l, "(row 0.6666667 (stack 0 files) 1 (stack 0 a.zig) 0.5 (stack 0 b.zig) 0.5 (stack 0 terminal))");
    try l.dock(0, l.stackOf(1).?, .center);
    l.close(2);
    l.close(3);
    try expectText(&l, "(stack 1 a.zig files)");
    // The layout's edge: a split across all of it.
    try l.dock(3, l.root, .bottom);
    try expectText(&l, "(column 1 (stack 1 a.zig files) 1 (stack 0 terminal))");
    l.close(0);
    l.close(1);
    l.close(3);
    try expectText(&l, "(stack 0)");
}

test "#231: nothing to do and no room are told apart from a dock" {
    var l: DockLayout = .init(&.{ 1, 2 });
    try l.dock(1, l.root, .center); // in it already
    try expectText(&l, "(stack 1 a.zig b.zig)");
    l = .init(&.{1});
    try l.dock(1, l.root, .left); // alone in its stack: stays, the same node
    try expectText(&l, "(stack 0 a.zig)");
    try testing.expectEqual(0, l.stackOf(1));
    try testing.expectError(error.InvalidTarget, l.dock(1, 7, .center));
    try l.dock(2, l.root, .right);
    try testing.expectError(error.InvalidTarget, l.dock(1, l.root, .center)); // a split's center
    var full: DockLayout = .init(&.{0});
    var k: u16 = 1;
    while (true) : (k += 1) {
        full.dock(k, full.stackOf(k - 1).?, if (k % 2 == 0) .right else .bottom) catch |e| {
            try testing.expectEqual(error.Full, e);
            break;
        };
    }
    try testing.expect(k > 10);
}

test "#231: a layout written reads back the same; unknown ids dropped, their stacks gone" {
    var l: DockLayout = .init(&.{ 0, 1 });
    try l.dock(2, l.root, .right);
    try l.dock(3, l.stackOf(2).?, .bottom);
    l.nodes[l.root].sizes[0] = 0.25;
    var buf: [512]u8 = undefined;
    const t = try textOf(&l, &buf);
    const back = try DockLayout.parse(t, &test_panels);
    var buf2: [512]u8 = undefined;
    try testing.expectEqualStrings(t, try textOf(&back, &buf2));
    // Unknown ids and repeats dropped; a stack left empty goes.
    const r = try DockLayout.parse("(row 1 (stack 1 gone a.zig files) 2 (column 1 (stack 0 gone2) 1 (stack 0 a.zig b.zig)))", &test_panels);
    try expectText(&r, "(row 1 (stack 0 a.zig files) 2 (stack 0 b.zig))");
    // Sizes that aren't positive numbers count 1.
    try expectText(&(try DockLayout.parse("(row nan (stack 0 files) -2 (stack 0 b.zig))", &test_panels)), "(row 1 (stack 0 files) 1 (stack 0 b.zig))");
    try expectText(&(try DockLayout.parse("(stack 0 gone)", &test_panels)), "(stack 0)");
}

test "#231: layout text that isn't one is refused, whatever its bytes, never a panic" {
    for ([_][]const u8{ "", "(", ")", "(stack)", "(stack x)", "(row)", "(row 1)", "(row 1 (stack 0)", "(diag 1 (stack 0))", "(stack 0) x", "(stack 300 a.zig)" }) |bad| {
        try testing.expectError(error.Malformed, DockLayout.parse(bad, &test_panels));
    }
    // Deeper than there are nodes.
    var deep: [40 * 7 + 40]u8 = undefined;
    var w: std.Io.Writer = .fixed(&deep);
    for (0..40) |_| try w.writeAll("(row 1 ");
    try testing.expectError(error.Malformed, DockLayout.parse(w.buffered(), &test_panels));
    // Every prefix and every byte flipped of a real one.
    var l: DockLayout = .init(&.{ 0, 1 });
    try l.dock(2, l.root, .right);
    try l.dock(3, l.stackOf(2).?, .bottom);
    var buf: [512]u8 = undefined;
    const t = try textOf(&l, &buf);
    for (0..t.len) |n| _ = DockLayout.parse(t[0..n], &test_panels) catch {};
    var m: [512]u8 = undefined;
    for (0..t.len) |i| for ([_]u8{ 0, '(', ')', ' ', '9', 0xff }) |c| {
        @memcpy(m[0..t.len], t);
        m[i] = c;
        if (DockLayout.parse(m[0..t.len], &test_panels)) |got| {
            var b2: [1024]u8 = undefined;
            _ = textOf(&got, &b2) catch {};
        } else |_| {}
    };
    try testing.expectError(error.TooLong, DockLayout.parse(&@as([max_text + 1]u8, @splat(' ')), &test_panels));
}

test "#231: ids that can't be written are refused" {
    const odd = [_]Panel{ .{ .id = "a b", .title = "x" }, .{ .id = "", .title = "y" } };
    var l: DockLayout = .init(&.{0});
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.InvalidId, l.write(&odd, &w));
    l = .init(&.{1});
    try testing.expectError(error.InvalidId, l.write(&odd, &w));
}

const t_ui = @import("test_ui.zig");
const semantics = @import("../core/semantics.zig");
const button = @import("button.zig");
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;

const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    panels: [4]Panel = test_panels,
    l: DockLayout = undefined,
    built: [max_nodes]Built = undefined,
    count: usize = 0,
    /// A panel built with nothing in it.
    bare: ?u16 = null,
    /// Asked by the app after the layout ends.
    focus_after: ?Id = null,
    /// The layout built through this (review of #997), in a window
    /// twice as big.
    moved: ?@import("../render/path.zig").Transform = null,
    /// #1025: the app's own items in each stack's menu.
    actions: []const menu.Item = &.{},

    fn init(s: *Scene) !void {
        s.* = .{};
        try s.t.init();
        s.l = .init(&.{ 1, 2 });
        try s.l.dock(0, s.l.root, .left);
        s.l.nodes[s.l.root].sizes = .{ 1, 3, 1, 1, 1, 1, 1, 1 };
    }

    fn deinit(s: *Scene) void {
        s.t.deinit();
    }

    fn begin(s: *Scene) !LayoutView {
        const big: f32 = if (s.moved != null) 2 else 1;
        s.f = try s.t.frame(big * 800, big * 600, 1);
        if (s.moved) |tr| try s.f.pushTransform(tr);
        return beginDockLayout(&s.f, @src(), .{ .x = 0, .y = 0, .w = 800, .h = 600 }, &s.l, &s.panels, .{ .stack_actions = s.actions });
    }

    fn frame(s: *Scene) !void {
        var v = try s.begin();
        s.count = 0;
        while (try v.next()) |b| {
            s.built[s.count] = b;
            s.count += 1;
            if (s.bare == b.panel) continue;
            const id = s.panels[b.panel].id;
            _ = try button.button(&s.f, @src(), .{ .x = b.rect.x + 10, .y = b.rect.y + 10, .w = 80, .h = 24 }, id, .{ .key = std.hash.Wyhash.hash(0, id) });
        }
        try v.end();
        if (s.moved != null) try s.f.popTransform();
        if (s.focus_after) |w| s.f.focus(w);
        s.focus_after = null;
        try s.f.end();
    }

    fn node(s: *Scene, role: semantics.Role, label: []const u8) ?semantics.Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
        return null;
    }

    /// The focused widget's label; a tab's as "tab:<label>".
    fn focused(s: *Scene) []const u8 {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) {
            return if (n.role == .tab) "tab" else n.label;
        };
        return "";
    }

    fn layoutText(s: *Scene) ![]const u8 {
        var w: std.Io.Writer = .fixed(try s.f.arena.alloc(u8, 512));
        try s.l.write(&s.panels, &w);
        return w.buffered();
    }

    /// Presses tab `label` and moves it to (x, y), a frame a step;
    /// released there unless `hold`.
    fn dragTab(s: *Scene, label: []const u8, x: f32, y: f32, hold: bool) !void {
        const b = s.node(.tab, label).?.bounds;
        const x0 = b.x + b.w / 2;
        const y0 = b.y + b.h / 2;
        s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x0, .y = y0 } });
        s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x0, .y = y0 } });
        try s.frame();
        s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x0 + 20, .y = y0 + 20 } });
        try s.frame();
        s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
        try s.frame();
        if (hold) return;
        s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } });
        try s.frame();
        try s.frame();
    }

    /// #1025: clicks the node `role` `label` within panel `panel`'s stack.
    fn clickIn(s: *Scene, panel: u16, role: semantics.Role, label: []const u8) !void {
        const r = s.rectOf(panel);
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) {
            const cx = n.bounds.x + n.bounds.w / 2;
            if (cx >= r.x and cx < r.x + r.w) {
                t_ui.click(&s.t.ui, cx, n.bounds.y + n.bounds.h / 2);
                return;
            }
        };
        return error.TestNoNode;
    }

    /// #1025: picks `item` from panel `panel`'s stack's menu.
    fn pick(s: *Scene, panel: u16, item: []const u8) !void {
        try s.clickIn(panel, .button, "Stack Options");
        try s.frame();
        const b = s.node(.menuitem, item) orelse return error.TestNoItem;
        t_ui.click(&s.t.ui, b.bounds.x + b.bounds.w / 2, b.bounds.y + b.bounds.h / 2);
        try s.frame();
        try s.frame();
    }

    /// Panel `panel`'s stack's rect, strip and all.
    fn rectOf(s: *Scene, panel: u16) Rect {
        for (s.built[0..s.count]) |b| if (s.l.stackOf(panel) == b.stack) {
            return .{ .x = b.rect.x, .y = 0, .w = b.rect.w, .h = 600 };
        };
        return zero;
    }

    /// The preview drawn this frame: the accent, faded, over a rect.
    fn preview(s: *Scene) ?Rect {
        const want = s.f.theme.colors.accent.fade(0.25);
        for (s.f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, want)) return c.rect.bounds;
        return null;
    }
};

test "#231: stacks laid out by the tree's splits, each a tab strip over its panel" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    try testing.expectEqual(2, s.count);
    try testing.expectEqual(0, s.built[0].panel); // files, on the left
    try testing.expect(s.built[0].rect.w < 220 and s.built[0].rect.w > 180);
    try testing.expectEqual(2, s.built[1].panel); // b.zig shown
    try testing.expect(s.node(.tab_panel, "b.zig") != null);
    try testing.expect(s.node(.tab, "b.zig").?.state.selected);
    try testing.expect(s.node(.separator, "Resize Panes") != null);
    try testing.expect(s.node(.button, "files") != null);
}

test "#231: a tab dragged over another stack's edge shows a preview there, and dropped splits that stack" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const right = s.built[1].rect;
    try s.dragTab("b.zig", right.x + right.w / 2, right.y + right.h - 60, true);
    const p = s.preview().?;
    // The bottom half of the stack, strip and all.
    try testing.expectEqual(300, p.y);
    try testing.expectEqual(300, p.h);
    try testing.expectEqual(right.x, p.x);
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = right.x + right.w / 2, .y = right.y + right.h - 60 } });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (column 1 (stack 0 a.zig) 1 (stack 0 b.zig)))", try s.layoutText());
    try testing.expectEqual(null, s.preview());
}

test "review of #997: a layout stretched by a transform moves its divider and docks a dragged tab where they're drawn" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.moved = .scaling(2, 2);
    try s.frame();
    const w0 = s.built[0].rect.w;
    const sep = s.node(.separator, "Resize Panes").?.bounds; // as drawn
    const x = sep.x + sep.w / 2;
    const y = sep.y + sep.h / 2;
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    try s.frame();
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x + 100, .y = y } }); // 50 laid out
    try s.frame();
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x + 100, .y = y } });
    try s.frame();
    try testing.expectEqual(w0 + 50, s.built[0].rect.w);
    // The right stack's foot, drawn at twice its place.
    const right = s.built[1].rect;
    try s.dragTab("b.zig", 2 * (right.x + right.w / 2), 2 * (right.y + right.h - 60), false);
    try testing.expect(std.mem.indexOf(u8, try s.layoutText(), "(column 1 (stack 0 a.zig) 1 (stack 0 b.zig))") != null);
}

test "#231: a tab dropped on another stack's tabs or middle joins it; near the layout's edge, a split across all of it" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const left = s.built[0].rect;
    try s.dragTab("a.zig", left.x + left.w / 2, left.y + left.h / 2, false);
    try testing.expectEqualStrings("(row 1 (stack 1 files a.zig) 3 (stack 0 b.zig))", try s.layoutText());
    try testing.expect(s.node(.tab_panel, "a.zig") != null); // shown where it landed
    const tab = s.node(.tab, "Files").?.bounds;
    try s.dragTab("b.zig", tab.x + tab.w / 2, tab.y + tab.h / 2, false);
    try testing.expectEqualStrings("(stack 2 files a.zig b.zig)", try s.layoutText());
    try s.dragTab("Files", 400, 590, true);
    try testing.expectEqual(Rect{ .x = 0, .y = 300, .w = 800, .h = 300 }, s.preview().?);
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 400, .y = 590 } });
    try s.frame();
    try testing.expectEqualStrings("(column 1 (stack 1 a.zig b.zig) 1 (stack 0 files))", try s.layoutText());
}

test "#231: a stack's middle reaches a quarter in from its edges; the layout's edges are bands of their own" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const left = s.built[0].rect; // 0 to about 200
    try s.dragTab("b.zig", left.x + 0.3 * left.w, 300, true);
    try testing.expectEqual(s.rectOf(0), s.preview().?);
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = left.x + 0.2 * left.w, .y = 300 } });
    try s.frame();
    try testing.expectEqual(@round(s.rectOf(0).w / 2), s.preview().?.w);
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = 10, .y = 300 } });
    try s.frame();
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 400, .h = 600 }, s.preview().?);
}

test "#231: Escape cancels a drag; a pinned panel's tab docks nowhere; a lone tab over its own stack shows nothing" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const before = try s.t.ui.gpa.dupe(u8, try s.layoutText());
    defer s.t.ui.gpa.free(before);
    const left = s.built[0].rect;
    try s.dragTab("b.zig", left.x + left.w / 2, left.y + left.h / 2, true);
    try testing.expect(s.preview() != null);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try testing.expectEqual(null, s.preview());
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = left.x + left.w / 2, .y = left.y + left.h / 2 } });
    try s.frame();
    try testing.expectEqualStrings(before, try s.layoutText());
    // Pinned.
    s.panels[2].pinned = true;
    try s.dragTab("b.zig", left.x + left.w / 2, left.y + left.h / 2, false);
    try testing.expectEqualStrings(before, try s.layoutText());
    // Alone in its stack, over its own stack's edge: nowhere new.
    try s.dragTab("Files", left.x + 10 + 30, left.y + left.h - 60, true);
    try testing.expectEqual(null, s.preview());
}

test "review of #947: a panel that doesn't close (`closable` false) keeps its tab in a dock layout too" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[1].closable = false;
    try s.frame();
    try testing.expectEqual(null, s.node(.button, "Close a.zig"));
    const b = s.node(.tab, "a.zig").?.bounds;
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = b.x + b.w / 2, .y = b.y + b.h / 2 } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = false, .x = b.x + b.w / 2, .y = b.y + b.h / 2 } });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (stack 1 a.zig b.zig))", try s.layoutText());
}

test "#231: a tab closed leaves its stack; the last one closed, the stack and its split go; a pinned tab stays" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[1].pinned = true;
    try s.frame();
    // #947: a pinned tab has no close button; a middle click leaves it.
    try testing.expectEqual(null, s.node(.button, "Close a.zig"));
    try testing.expect(s.node(.button, "Close b.zig") != null);
    const close = s.node(.tab, "a.zig").?.bounds;
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = close.x + close.w / 2, .y = close.y + close.h / 2 } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = false, .x = close.x + close.w / 2, .y = close.y + close.h / 2 } });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (stack 1 a.zig b.zig))", try s.layoutText());
    const x = s.node(.button, "Close Files").?.bounds;
    t_ui.click(&s.t.ui, x.x + x.w / 2, x.y + x.h / 2);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(stack 1 a.zig b.zig)", try s.layoutText());
    try testing.expectEqual(1, s.count);
    try testing.expectEqual(800, s.built[0].rect.w);
}

test "#231: a divider dragged writes the split's sizes back; panels the app no longer has leave" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const d = s.node(.separator, "Resize Panes").?.bounds;
    const x = d.x + d.w / 2;
    const y = d.y + d.h / 2;
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
    try s.frame();
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = 400, .y = y } });
    try s.frame();
    const sizes = s.l.nodes[s.l.root].sizes;
    try testing.expectApproxEqAbs(0.5, sizes[0], 0.01);
    try s.frame();
    try testing.expect(s.built[0].rect.w > 390);
    var fewer: [2]Panel = s.panels[0..2].*;
    s.f = try s.t.frame(800, 600, 1);
    var v = try beginDockLayout(&s.f, @src(), .{ .x = 0, .y = 0, .w = 800, .h = 600 }, &s.l, &fewer, .{});
    while (try v.next()) |_| {}
    try v.end();
    try s.f.end();
    try testing.expectEqual(null, s.l.stackOf(2));
    try testing.expect(s.l.stackOf(1) != null);
}

test "#231: commands move the focus to the stack beside, split the panel shown to a side, join it to the stack beside" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "files").?.id;
    s.l.command = .{ .focus = .right };
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("b.zig", s.focused());
    s.l.command = .{ .focus = .left }; // back
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("files", s.focused());
    s.l.command = .{ .focus = .left }; // nothing there
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("files", s.focused());
    s.l.command = .{ .focus = .right };
    try s.frame();
    try s.frame();
    s.l.command = .{ .focus = .top }; // nothing there
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("b.zig", s.focused());
    s.l.command = .{ .split = .bottom };
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (column 1 (stack 0 a.zig) 1 (stack 0 b.zig)))", try s.layoutText());
    try testing.expectEqualStrings("b.zig", s.focused()); // in its new stack
    s.l.command = .{ .join = .top };
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (stack 1 a.zig b.zig))", try s.layoutText());
    s.l.command = .{ .join = .left };
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 1 files b.zig) 3 (stack 0 a.zig))", try s.layoutText());
    try testing.expectEqualStrings("b.zig", s.focused());
    // A panel with nothing to focus: its tabs.
    s.bare = 1;
    s.l.command = .{ .focus = .right };
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Panels", s.focused());
    // A pinned panel stays.
    s.panels[2].pinned = true;
    s.l.command = .{ .split = .right };
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 1 files b.zig) 3 (stack 0 a.zig))", try s.layoutText());
}

test "#1025: F6 and Shift+F6 round the stacks in layout order, each stack's panel's first control focused" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.t.ui.input.focused = s.node(.button, "files").?.id;
    t_ui.key(&s.t.ui, .f6);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("b.zig", s.focused());
    t_ui.key(&s.t.ui, .f6); // round to the first
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("files", s.focused());
    t_ui.keyWith(&s.t.ui, .f6, .{ .shift = true });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("b.zig", s.focused());
}

test "#1025: a stack's menu maximizes it (saved), Escape or the menu restores; it closes, moves and detaches the panel shown" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    // Its panels, checked the one shown.
    try s.clickIn(1, .button, "Stack Options");
    try s.frame();
    try testing.expect(s.node(.menuitem, "a.zig") != null);
    try testing.expect(s.node(.menuitem, "b.zig").?.state.checked);
    var found = try @import("../core/audit.zig").audit(testing.allocator, .fromFrame(&s.f, null));
    defer found.deinit();
    try found.expectAccessible(.{});
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.pick(1, "Maximize Stack");
    try testing.expectEqual(1, s.count);
    try testing.expectEqual(@as(f32, 800), s.built[0].rect.w);
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (stack 1 a.zig b.zig)) (maximized b.zig)", try s.layoutText());
    // Read back maximized.
    const back = try DockLayout.parse(try s.layoutText(), &s.panels);
    try testing.expectEqual(@as(?u16, 2), back.maximized);
    // Escape with the focus in it restores.
    s.t.ui.input.focused = s.node(.button, "b.zig").?.id;
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try s.frame();
    try testing.expectEqual(2, s.count);
    try testing.expectEqual(@as(?u16, null), s.l.maximized);
    // And the menu restores.
    try s.pick(1, "Maximize Stack");
    try s.pick(1, "Restore Stack");
    try testing.expectEqual(2, s.count);
    // Closed, then reopened where it was.
    try s.pick(1, "Close Panel");
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (stack 0 a.zig))", try s.layoutText());
    try s.l.reopen(2);
    try s.frame();
    try testing.expectEqual(s.l.stackOf(2), s.l.stackOf(1));
    // Moved into the stack beside it (reopened, it's shown).
    try s.pick(1, "Move Left");
    try testing.expectEqual(s.l.stackOf(0), s.l.stackOf(2));
    // To a window of its own.
    try s.pick(1, "Move to New Window");
    try testing.expectEqual(@as(?u16, 1), s.l.detached);
    try testing.expectEqual(@as(?u8, null), s.l.stackOf(1));
}

test "#1025: a pinned panel's stack offers no close or move; an app's own items fire their actions, the stack's panel told" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[2].pinned = true;
    try s.frame();
    try s.clickIn(1, .button, "Stack Options");
    try s.frame();
    try testing.expect(s.node(.menuitem, "Close Panel").?.state.disabled);
    try testing.expect(s.node(.menuitem, "Move Left").?.state.disabled);
    try testing.expect(s.node(.menuitem, "Move to New Window").?.state.disabled);
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    s.actions = &.{.{ .label = "Copy Path" }};
    try s.frame();
    try s.pick(1, "Copy Path");
    try testing.expectEqual(@as(?u16, 2), s.l.acted_on);
}

test "#1025: a panel closed from its tab reopens in its stack; one whose stack went, beside its neighbour" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.l.close(0); // files' stack goes
    try s.frame();
    try testing.expectEqualStrings("(stack 1 a.zig b.zig)", try s.layoutText());
    try s.l.reopen(0);
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 0 files) 1 (stack 1 a.zig b.zig))", try s.layoutText());
    // Never closed: the default side.
    try s.l.reopen(3);
    try testing.expect(s.l.stackOf(3) != null);
}

test "golden: a dock layout with a tab dragged over a stack's edge, dark and light" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.l.nodes[s.l.root].sizes = .{ 1, 1, 1, 1, 1, 1, 1, 1 };
    inline for (.{ "dock_layout_dark", "dock_layout_light" }, .{ Theme.dark, Theme.light }) |gname, theme| {
        s.t.ui.theme = theme;
        try s.frame();
        try s.dragTab("b.zig", 740, 300, true);
        try testing.expect(s.preview() != null);
        var v = try s.begin();
        while (try v.next()) |b| {
            _ = try button.button(&s.f, @src(), .{ .x = b.rect.x + 10, .y = b.rect.y + 10, .w = 80, .h = 24 }, s.panels[b.panel].id, .{ .key = b.panel });
        }
        try v.end();
        const bm = try s.t.render(&s.f);
        defer testing.allocator.free(bm.pixels);
        try golden.expectMatches(bm, gname);
        t_ui.key(&s.t.ui, .escape);
        s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 740, .y = 300 } });
        try s.frame();
    }
}

test "#232: a panel detached leaves the layout and docks back where it was: with its stack's panel, or beside its pane" {
    var l: DockLayout = .init(&.{1});
    try l.dock(0, l.root, .left);
    try l.dock(3, l.stackOf(1).?, .bottom);
    try expectText(&l, "(row 1 (stack 0 files) 1 (column 1 (stack 0 a.zig) 1 (stack 0 terminal)))");
    l.detach(1);
    try testing.expectEqual(1, l.detached);
    try testing.expectEqual(null, l.stackOf(1));
    try l.dockBack(1); // its stack is gone with it: beside the pane it was by
    try expectText(&l, "(row 1 (stack 0 files) 1 (column 1 (stack 0 a.zig) 1 (stack 0 terminal)))");
    try l.dock(2, l.stackOf(1).?, .center);
    l.detach(2);
    try l.dockBack(2); // with a.zig again
    try expectText(&l, "(row 1 (stack 0 files) 1 (column 1 (stack 1 a.zig b.zig) 1 (stack 0 terminal)))");
    l.detach(3);
    try l.dockBack(3); // below the column's first pane
    try expectText(&l, "(row 1 (stack 0 files) 1 (column 1 (stack 1 a.zig b.zig) 1 (stack 0 terminal)))");
    // Its place gone meanwhile: at the right.
    l.detach(0);
    l.close(1);
    l.close(2);
    try l.dockBack(0);
    try expectText(&l, "(row 1 (stack 0 terminal) 1 (stack 0 files))");
    // The last panel out and back: the empty layout takes it.
    var one: DockLayout = .init(&.{1});
    one.detach(1);
    try expectText(&one, "(stack 0)");
    try one.dockBack(1);
    try expectText(&one, "(stack 0 a.zig)");
    // Before the pane beside it in a row: back on its left.
    var row: DockLayout = .init(&.{1});
    try row.dock(0, row.root, .left);
    row.detach(0);
    try row.dockBack(0);
    try expectText(&row, "(row 1 (stack 0 files) 1 (stack 0 a.zig))");
    // Detached twice: one home, the newest.
    row.detach(0);
    try row.dock(0, row.root, .center);
    row.detach(0);
    try testing.expectEqual(1, row.n_homes);
    // Past `max_homes`, the oldest go.
    var ids: [max_homes + 4]u16 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i);
    var lots: DockLayout = .init(&ids);
    for (ids) |id| lots.detach(id);
    try testing.expectEqual(max_homes, lots.n_homes);
    try testing.expectEqual(4, lots.homes[0].panel);
    // Homes are kept for the newest `max_homes`.
    var many: DockLayout = .init(&.{ 0, 1 });
    for (0..max_homes + 4) |_| {
        many.detach(1);
        try many.dockBack(1);
    }
    try testing.expectEqual(0, many.n_homes);
}

test "#232: detached windows written and read back with the layout; panels in two places, and empty windows, dropped" {
    var main: DockLayout = .init(&.{ 0, 1 });
    var wins = [_]Detached{ .{ .layout = .init(&.{2}), .width = 500, .height = 300 }, .{ .layout = .init(&.{3}) } };
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeWindows(&main, &wins, &test_panels, &w);
    try testing.expectEqualStrings("(stack 1 files a.zig) (window 500 300 (stack 0 b.zig)) (window 640 480 (stack 0 terminal))", w.buffered());
    var out: [4]Detached = undefined;
    const r = try parseWindows(w.buffered(), &test_panels, &out);
    try testing.expectEqual(2, r.count);
    try testing.expectEqual(500, out[0].width);
    try testing.expectEqual(0, out[0].layout.stackOf(2).?);
    _ = out[1].layout.stackOf(3).?;
    try testing.expectEqual(0, r.main.stackOf(0).?);
    const d = try parseWindows("(stack 0 files) (window 0 99999 (stack 0 files b.zig)) (window 10 10 (stack 0 gone b.zig))", &test_panels, &out);
    try testing.expectEqual(1, d.count);
    try testing.expectEqual(1, out[0].width);
    try testing.expectEqual(16384, out[0].height);
    try testing.expectEqual(null, out[0].layout.stackOf(0));
    for ([_][]const u8{ "(stack 0) (window 1 1)", "(stack 0) (win 1 1 (stack 0))", "(stack 0) (window x 1 (stack 0 a.zig))", "(stack 0) window" }) |bad| {
        try testing.expectError(error.Malformed, parseWindows(bad, &test_panels, &out));
    }
    var small: [1]Detached = undefined;
    try testing.expectError(error.Malformed, parseWindows("(stack 0) (window 1 1 (stack 0 a.zig)) (window 1 1 (stack 0 b.zig))", &test_panels, &small));
}

test "review of #762: a home beside a pane of splits docks beside all of it; kept until docked; saved with the windows" {
    var l: DockLayout = .init(&.{1});
    try l.dock(0, l.root, .left);
    try l.dock(3, l.stackOf(1).?, .bottom);
    const whole = "(row 1 (stack 0 files) 1 (column 1 (stack 0 a.zig) 1 (stack 0 terminal)))";
    try expectText(&l, whole);
    l.detach(0);
    try l.dockBack(0); // beside the whole column, not its first stack
    try expectText(&l, whole);
    // No room in the stack it goes back to: its home stays for a retry.
    var ids: [max_tabs]u16 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i);
    var full: DockLayout = .init(ids[0..2]);
    full.detach(1);
    for (2..max_tabs + 1) |i| try full.dock(@intCast(i), full.root, .center);
    try testing.expectError(error.Full, full.dockBack(1));
    try testing.expectEqual(1, full.n_homes);
    full.close(5);
    try full.dockBack(1);
    try testing.expectEqual(full.root, full.stackOf(1).?);
    // Docked, its home goes; the panel closed keeps one (#1025).
    try testing.expectEqual(1, full.n_homes);
    try testing.expectEqual(@as(u16, 5), full.homes[0].panel);
    // Saved and read back with the windows, homes go to the same place.
    var main: DockLayout = .init(&.{ 0, 1 });
    main.detach(1);
    l.detach(0);
    main.homes[1] = l.homes[0];
    main.n_homes = 2;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeWindows(&main, &.{.{ .layout = .init(&.{1}) }}, &test_panels, &w);
    try testing.expectEqualStrings("(stack 0 files) (window 640 480 (stack 0 a.zig)) (home a.zig with files) (home files beside a.zig left 1)", w.buffered());
    var out: [2]Detached = undefined;
    var r = try parseWindows(w.buffered(), &test_panels, &out);
    try testing.expectEqual(2, r.main.n_homes);
    try testing.expectEqual(Home{ .panel = 0, .beside = 1, .side = .left, .up = 1 }, r.main.homes[1]);
    r.main.close(1);
    try r.main.dockBack(1);
    try expectText(&r.main, "(stack 1 files a.zig)");
    // Unknown panels: the home dropped; a bad home: malformed.
    r = try parseWindows("(stack 0 files) (home gone with files) (home a.zig with gone)", &test_panels, &out);
    try testing.expectEqual(0, r.main.n_homes);
    for ([_][]const u8{ "(stack 0) (home a.zig near files)", "(stack 0) (home a.zig beside files up 1)", "(stack 0) (home a.zig with files" }) |bad| {
        try testing.expectError(error.Malformed, parseWindows(bad, &test_panels, &out));
    }
}

test "review of #762: a split read with one pane is that pane; zero sizes read back as zero" {
    var l = try DockLayout.parse("(row 1 (stack 0 a.zig))", &test_panels);
    try expectText(&l, "(stack 0 a.zig)");
    l.detach(1); // no sibling to look for, no panic
    try testing.expectEqual(1, l.detached);
    l = try DockLayout.parse("(column 2 (row 1 (stack 0 files)) 0 (stack 0 a.zig))", &test_panels);
    try expectText(&l, "(column 2 (stack 0 files) 0 (stack 0 a.zig))");
    l = try DockLayout.parse("(row -1 (stack 0 files) nan (stack 0 a.zig))", &test_panels);
    try expectText(&l, "(row 1 (stack 0 files) 1 (stack 0 a.zig))");
}

test "review of #762: a pinned tab isn't moved in its strip; a drop docks the panel grabbed, whatever closed meanwhile" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    s.panels[1].pinned = true;
    try s.frame();
    const a = s.node(.tab, "a.zig").?.bounds;
    t_ui.click(&s.t.ui, a.x + a.w / 2, a.y + a.h / 2);
    try s.frame();
    try s.frame();
    t_ui.keyWith(&s.t.ui, .page_down, .{ .ctrl = true, .shift = true });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(row 1 (stack 0 files) 3 (stack 0 a.zig b.zig))", try s.layoutText());
    s.panels[1].pinned = false;
    // b.zig grabbed; a.zig, before it, closed by the app mid-drag.
    try s.frame();
    const left = s.built[0].rect;
    try s.dragTab("b.zig", left.x + left.w / 2, left.y + left.h / 2, true);
    s.l.close(1);
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = left.x + left.w / 2, .y = left.y + left.h / 2 } });
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("(stack 1 files b.zig)", try s.layoutText());
}

test "#232: a tab let go outside the window, or the detach command, shows its panel out of the layout" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    try s.dragTab("b.zig", 900, 300, false);
    try testing.expectEqual(2, s.l.detached);
    try testing.expectEqual(null, s.l.stackOf(2));
    s.l.detached = null;
    s.t.ui.input.focused = s.node(.button, "files").?.id;
    s.l.command = .detach;
    try s.frame();
    try testing.expectEqual(0, s.l.detached);
    try testing.expectEqualStrings("(stack 0 a.zig)", try s.layoutText());
    // Pinned: stays.
    s.l.detached = null;
    s.panels[1].pinned = true;
    try s.dragTab("a.zig", -50, 300, false);
    try testing.expectEqual(null, s.l.detached);
}

test "review of #935: a panel detached hands the focus to the stack it left, or the one beside it" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    // Let go outside: a.zig, shown in the stack it leaves, takes it.
    try s.dragTab("b.zig", 900, 300, false);
    try testing.expectEqual(2, s.l.detached);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("a.zig", s.focused());
    // Its stack gone with it: the one beside takes it.
    s.l.detached = null;
    s.t.ui.input.focused = s.node(.button, "files").?.id;
    try s.frame();
    s.l.command = .detach;
    try s.frame();
    try s.frame();
    try testing.expectEqual(0, s.l.detached);
    try testing.expectEqualStrings("a.zig", s.focused());
}

test "review of #940: a tab let go outside hands the focus on, unless the app asks for it elsewhere first" {
    var s: Scene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    try s.dragTab("b.zig", 900, 300, true);
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 900, .y = 300 } });
    // The app, hearing the detach, puts the focus on Files.
    s.focus_after = s.node(.button, "files").?.id;
    try s.frame();
    try testing.expectEqual(2, s.l.detached);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("files", s.focused());
}

const TwoLayouts = struct {
    panels: [4]Panel = test_panels,
    main: DockLayout = undefined,
    other: ?struct { id: Ui.WindowId, layout: DockLayout } = null,

    fn build(app: *TwoLayouts, f: *Ui.Frame) !void {
        const mine = f.window_id == .main;
        if (!mine and (app.other == null or app.other.?.id != f.window_id)) return;
        const l = if (mine) &app.main else &app.other.?.layout;
        var v = try beginDockLayout(f, @src(), .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, l, &app.panels, .{ .min = 20 });
        while (try v.next()) |_| {}
        try v.end();
        const p = l.detached orelse return;
        l.detached = null;
        if (mine) {
            // Out of the main window: a window of its own.
            const id = try f.openWindow(.{ .title = app.panels[p].title, .width = 300, .height = 200 });
            app.other = .{ .id = id, .layout = .init(&.{p}) };
        } else {
            // Out of the detached one: back home, its window closed.
            try app.main.dockBack(p);
            if (l.nodes[l.root].n_tabs == 0) f.closeWindow();
        }
    }
};

test "#232: on headless windows, a tab dragged out opens a window holding it; dragged out of that one, it docks back and the window closes" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 400, 300, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var t_faces: t_ui.TestUi = undefined;
    try t_faces.init();
    defer t_faces.deinit();
    ui.faces = t_faces.ui.faces;
    _ = try ui.glyphs.addFont(t_faces.sans);
    var app: TwoLayouts = .{};
    app.main = .init(&.{ 1, 2 });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    // b.zig's tab, held and taken out past the window's right edge.
    const tab = for (ui.semantics) |n| {
        if (n.role == .tab and std.mem.eql(u8, n.label, "b.zig")) break n.bounds;
    } else return error.TestUnexpectedResult;
    const steps = [_][2]f32{ .{ tab.x + tab.w / 2, tab.y + tab.h / 2 }, .{ tab.x + tab.w / 2 + 30, tab.y + 20 }, .{ 450, 150 } };
    w.inject(.{ .pointer_motion = .{ .x = steps[0][0], .y = steps[0][1] } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = steps[0][0], .y = steps[0][1] } });
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    for (steps[1..]) |p| {
        w.inject(.{ .pointer_motion = .{ .x = p[0], .y = p[1] } });
        w.advance(100);
        try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    }
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 450, .y = 150 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    const other = app.other orelse return error.TestUnexpectedResult;
    try testing.expect(ui.windows.isOpen(other.id));
    try testing.expectEqual(null, app.main.stackOf(2));
    try testing.expectEqual(0, other.layout.stackOf(2).?);
    const o = ui.platformWindow(Headless, other.id).?;
    try testing.expectEqualStrings("b.zig", o.title());
    // In the new window: its tab out past its left edge.
    // The other window's tree isn't `ui.semantics` (the main one's): its
    // strip is at its top left, its one tab first.
    const a: Rect = .{ .x = 0, .y = 0, .w = 60, .h = 28 };
    const path = [_][2]f32{ .{ a.x + 20, a.y + 14 }, .{ a.x + 50, a.y + 40 }, .{ -40, 100 } };
    o.inject(.{ .pointer_motion = .{ .x = path[0][0], .y = path[0][1] } });
    o.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = path[0][0], .y = path[0][1] } });
    w.advance(100);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    for (path[1..]) |p| {
        o.inject(.{ .pointer_motion = .{ .x = p[0], .y = p[1] } });
        w.advance(100);
        try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    }
    o.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = -40, .y = 100 } });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    // With the main window open, the drag went to the platform (#795):
    // dropped nowhere, the compositor cancels it.
    try testing.expect(o.outgoing != null);
    o.finishDrag(.cancelled);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, TwoLayouts.build);
    try testing.expectEqual(app.main.stackOf(1), app.main.stackOf(2)); // with a.zig again
    try testing.expect(!ui.windows.isOpen(other.id));
}

/// #795: a main window and another, each with a layout; a panel coming
/// into one from the other (`received`) is released from the other.
const CrossWindows = struct {
    panels: [4]Panel = test_panels,
    main: DockLayout = .init(&.{ 1, 2 }),
    other: DockLayout = .init(&.{3}),
    other_id: ?Ui.WindowId = null,

    fn build(app: *CrossWindows, f: *Ui.Frame) !void {
        if (f.window_id == .main and app.other_id == null) app.other_id = try f.openWindow(.{ .title = "Other", .width = 300, .height = 200 });
        const mine = f.window_id == .main;
        if (!mine and app.other_id != f.window_id) return;
        const l = if (mine) &app.main else &app.other;
        var v = try beginDockLayout(f, @src(), .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, l, &app.panels, .{ .min = 20 });
        while (try v.next()) |_| {}
        try v.end();
        if (l.received) |p| {
            l.received = null;
            (if (mine) &app.other else &app.main).release(p);
        }
    }
};

const Cross = struct {
    w: @import("../platform/headless/Window.zig"),
    ui: Ui,
    faces: t_ui.TestUi,
    app: CrossWindows = .{},

    fn init(c: *Cross) !void {
        c.w = try .open(testing.allocator, 400, 300, 1);
        c.ui = Ui.init(testing.allocator);
        try c.faces.init();
        c.ui.faces = c.faces.ui.faces;
        _ = try c.ui.glyphs.addFont(c.faces.sans);
        c.app = .{};
        c.w.advance(1000);
        try c.run(); // the other window asked
        try c.run(); // and open
    }

    fn deinit(c: *Cross) void {
        c.ui.deinit();
        c.faces.deinit();
        c.w.close();
    }

    fn run(c: *Cross) !void {
        c.w.advance(100);
        try c.ui.run(std.testing.io, &c.w, &c.app, CrossWindows.build);
    }

    fn other(c: *Cross) *@import("../platform/headless/Window.zig") {
        return c.ui.platformWindow(@import("../platform/headless/Window.zig"), c.app.other_id.?).?;
    }

    /// b.zig's tab, held and taken out past the main window's right edge.
    fn dragOut(c: *Cross) !void {
        const tab = for (c.ui.semantics) |n| {
            if (n.role == .tab and std.mem.eql(u8, n.label, "b.zig")) break n.bounds;
        } else return error.TestUnexpectedResult;
        const x = tab.x + tab.w / 2;
        const y = tab.y + tab.h / 2;
        c.w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
        c.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } });
        try c.run();
        for ([_][2]f32{ .{ x + 30, y + 20 }, .{ 450, 150 } }) |p| {
            c.w.inject(.{ .pointer_motion = .{ .x = p[0], .y = p[1] } });
            try c.run();
        }
    }

    /// As the compositor would: the drag over the other window, dropped
    /// at (x, y); the origin told it was taken.
    fn dropOnOther(c: *Cross, x: f32, y: f32) !void {
        const o = c.other();
        o.inject(.{ .drag_enter = .{ .x = x, .y = y, .own = true } });
        o.inject(.{ .drag_motion = .{ .x = x, .y = y } });
        try c.run();
        o.inject(.{ .drop = .{ .x = x, .y = y } });
        try c.run();
        c.w.finishDrag(.copy);
        try c.run();
        try c.run();
    }
};

test "#795: a tab dragged out of one window and dropped on another's stack docks there; the first keeps its home" {
    var c: Cross = undefined;
    try c.init();
    defer c.deinit();
    try c.dragOut();
    const out = c.w.outgoing orelse return error.TestUnexpectedResult; // handed to the platform
    try testing.expectEqualStrings(tabs.tab_kind, out.items.list[0].mime);
    try c.dropOnOther(150, 120); // the middle of its one stack
    try testing.expectEqual(null, c.app.main.stackOf(2));
    try testing.expectEqual(c.app.other.stackOf(3).?, c.app.other.stackOf(2).?);
    try testing.expectEqual(null, c.app.main.detached);
    // Its home in the first window: back with a.zig.
    try c.app.main.dockBack(2);
    try testing.expectEqual(c.app.main.stackOf(1), c.app.main.stackOf(2));
}

test "#795: dropped near another window's edge, a stack of its own beside" {
    var c: Cross = undefined;
    try c.init();
    defer c.deinit();
    try c.dragOut();
    try c.dropOnOther(4, 120);
    try testing.expectEqual(null, c.app.main.stackOf(2));
    const s = c.app.other.stackOf(2) orelse return error.TestUnexpectedResult;
    try testing.expect(s != c.app.other.stackOf(3).?);
    try testing.expectEqual(.split, c.app.other.nodes[c.app.other.root].kind);
}

test "#795: Escape cancels a tab dragged out toward another window: nothing moves" {
    var c: Cross = undefined;
    try c.init();
    defer c.deinit();
    try c.dragOut();
    try testing.expect(c.w.outgoing != null);
    c.w.inject(.{ .key = .{ .sym = .escape, .code = 0, .pressed = true } });
    try c.run();
    try c.run();
    try testing.expectEqual(1, c.w.drags_cancelled);
    try testing.expectEqual(null, c.app.main.detached);
    try testing.expect(c.app.main.stackOf(2) != null);
    try testing.expectEqual(null, c.app.other.stackOf(2));
}

test "#795: a tab dragged toward another window and dropped nowhere opens a window of its own" {
    var c: Cross = undefined;
    try c.init();
    defer c.deinit();
    try c.dragOut();
    c.w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 450, .y = 150 } });
    try c.run();
    try testing.expectEqual(null, c.app.main.detached); // not yet: the platform says how it ended
    c.w.finishDrag(.cancelled);
    try c.run();
    try testing.expectEqual(2, c.app.main.detached);
}

test "review of #795: another app's drag over the other window while ours is still kept isn't ours: nothing docks" {
    var c: Cross = undefined;
    try c.init();
    defer c.deinit();
    try c.dragOut();
    const o = c.other();
    o.inject(.{ .drag_enter = .{ .x = 150, .y = 120, .text = true } });
    o.inject(.{ .drag_motion = .{ .x = 150, .y = 120 } });
    try c.run();
    o.inject(.{ .drop = .{ .x = 150, .y = 120 } });
    try c.run();
    try c.run();
    try testing.expectEqual(null, c.app.other.stackOf(2));
    try testing.expect(c.app.main.stackOf(2) != null);
}

test "review of #795: a drag another window handed over isn't handed out again as it leaves this one" {
    var c: Cross = undefined;
    try c.init();
    defer c.deinit();
    try c.dragOut();
    const o = c.other();
    o.inject(.{ .drag_enter = .{ .x = 150, .y = 120, .own = true } });
    o.inject(.{ .pointer_motion = .{ .x = 150, .y = 120 } });
    try c.run();
    o.inject(.{ .pointer_motion = .{ .x = 900, .y = 120 } });
    try c.run();
    try c.run();
    try testing.expectEqual(null, o.outgoing);
}
