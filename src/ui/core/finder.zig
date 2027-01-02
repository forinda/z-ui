// SPDX-License-Identifier: MIT

//! Test finders: nodes found in the semantic tree by what users see, and
//! acted on through a headless window.
//!
//!     var w: zui.headless.Window = try .open(gpa, 400, 200, 1);
//!     defer w.close();
//!     try ui.run(io, &w, &app, App.build);
//!     const find: zui.testing.Finder = .of(&ui);
//!     zui.testing.click(&w2, try find.one(.{ .role = .button, .label = "Save" }));
//!
//! As Compose's `onNodeWithText`, egui kittest's `get_by_role_and_label`
//! and Flutter's finders: a `Query` (role, label, part of a label,
//! description, states) matched against the last frame's nodes
//! (`Ui.semantics`); `one` wants exactly one and, failing, prints the
//! tree (`semantics.write`) with what was looked for; `all` gives every
//! match; `within` narrows to a node's descendants. The actions inject
//! input at a node's centre (`click`, `rightClick`, `doubleClick`,
//! `hover`) or as keys and text (`press`, `typeText`) into a headless
//! window for its next `run`; `focus` gives a node the keys as a screen
//! reader's GrabFocus does.
//!
//! Spec: https://developer.android.com/develop/ui/compose/testing/apis

const std = @import("std");
const Ui = @import("Ui.zig");
const semantics = @import("semantics.zig");
const Node = semantics.Node;
const Role = semantics.Role;
const State = semantics.State;
const Event = @import("../platform/event.zig").Event;
const Key = @import("../platform/key.zig").Key;
const Mods = @import("../platform/key.zig").Mods;
const Window = @import("../platform/headless/Window.zig");

/// What a node must be: every field given must match.
pub const Query = struct {
    role: ?Role = null,
    /// The whole label.
    label: ?[]const u8 = null,
    /// Part of the label.
    label_contains: ?[]const u8 = null,
    /// The whole name it reads as (#1125, `semantics.accessibleName`): its
    /// label, its labelling node's, or the words inside a cell, a row, a
    /// button of child widgets. Matched by the finder, which has the tree:
    /// `matches` alone compares it with the label.
    name: ?[]const u8 = null,
    /// The whole description.
    description: ?[]const u8 = null,
    /// States the node must have (each true here true there).
    state: State = .{},
    /// A heading's level (#1046).
    level: ?u8 = null,

    /// Whether `n` is what `q` asks for.
    pub fn matches(q: Query, n: Node) bool {
        if (q.name) |name| if (!std.mem.eql(u8, std.mem.trim(u8, n.label, " \t\r\n"), name)) return false;
        return q.matchesBut(n);
    }

    /// Whether `nodes[at]` is what `q` asks for, its name worked out in the tree.
    pub fn matchesIn(q: Query, nodes: []const Node, at: usize) bool {
        if (q.name) |name| {
            var buf: [256]u8 = undefined;
            if (!std.mem.eql(u8, semantics.accessibleName(nodes, at, &buf), name)) return false;
        }
        return q.matchesBut(nodes[at]);
    }

    fn matchesBut(q: Query, n: Node) bool {
        if (q.role) |r| if (n.role != r) return false;
        if (q.label) |l| if (!std.mem.eql(u8, n.label, l)) return false;
        if (q.label_contains) |l| if (std.mem.indexOf(u8, n.label, l) == null) return false;
        if (q.description) |d| if (!std.mem.eql(u8, n.description, d)) return false;
        if (q.level) |l| if (n.level != l) return false;
        inline for (@typeInfo(State).@"struct".field_names) |name| {
            if (@field(q.state, name) and !@field(n.state, name)) return false;
        }
        return true;
    }

    /// "role button, label \"Save\"", for a failure.
    pub fn format(q: Query, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var sep: []const u8 = "";
        if (q.role) |r| {
            try w.print("role {t}", .{r});
            sep = ", ";
        }
        if (q.label) |l| {
            try w.print("{s}label \"{s}\"", .{ sep, l });
            sep = ", ";
        }
        if (q.label_contains) |l| {
            try w.print("{s}label containing \"{s}\"", .{ sep, l });
            sep = ", ";
        }
        if (q.name) |l| {
            try w.print("{s}name \"{s}\"", .{ sep, l });
            sep = ", ";
        }
        if (q.description) |d| {
            try w.print("{s}description \"{s}\"", .{ sep, d });
            sep = ", ";
        }
        if (q.level) |l| {
            try w.print("{s}level {d}", .{ sep, l });
            sep = ", ";
        }
        inline for (@typeInfo(State).@"struct".field_names) |name| {
            if (@field(q.state, name)) {
                try w.print("{s}{s}", .{ sep, name });
                sep = ", ";
            }
        }
        if (sep.len == 0) try w.writeAll("anything");
    }
};

/// Nodes of a frame's tree to look in.
pub const Finder = struct {
    nodes: []const Node,

    /// The last frame's tree of `ui` (its main window's).
    pub fn of(ui: *const Ui) Finder {
        return .{ .nodes = ui.semantics };
    }

    /// The one node matching `q`; none or several fail, the tree printed.
    pub fn one(fd: Finder, q: Query) error{ NoNode, SeveralNodes }!Node {
        var found: ?Node = null;
        for (fd.nodes, 0..) |n, k| if (q.matchesIn(fd.nodes, k)) {
            if (found != null) {
                fd.report("several nodes", q);
                return error.SeveralNodes;
            }
            found = n;
        };
        return found orelse {
            fd.report("no node", q);
            return error.NoNode;
        };
    }

    /// Every node matching `q`, in tree order (in `gpa`).
    pub fn all(fd: Finder, gpa: std.mem.Allocator, q: Query) error{OutOfMemory}![]Node {
        var out: std.ArrayList(Node) = .empty;
        errdefer out.deinit(gpa);
        for (fd.nodes, 0..) |n, k| if (q.matchesIn(fd.nodes, k)) try out.append(gpa, n);
        return out.toOwnedSlice(gpa);
    }

    /// `n`'s descendants (`n` one of these nodes; else none): the nodes
    /// after it deeper than it, as the tree is written in order.
    pub fn within(fd: Finder, n: Node) Finder {
        const at = for (fd.nodes, 0..) |m, k| {
            if (same(m, n)) break k;
        } else return .{ .nodes = &.{} };
        var end = at + 1;
        while (end < fd.nodes.len and fd.nodes[end].depth > n.depth) end += 1;
        return .{ .nodes = fd.nodes[at + 1 .. end] };
    }

    /// What was looked for, and the tree it was looked in, on stderr.
    fn report(fd: Finder, what: []const u8, q: Query) void {
        var buf: [256]u8 = undefined;
        const stderr = std.debug.lockStderr(&buf);
        defer std.debug.unlockStderr();
        const w = &stderr.file_writer.interface;
        w.print("zui.testing.Finder: {s} for {f}; the tree:\n", .{ what, q }) catch return;
        semantics.write(fd.nodes, w) catch return;
        w.flush() catch return;
    }
};

/// The same node: by id, else by where it is and what it says.
fn same(a: Node, b: Node) bool {
    if (a.id != .none or b.id != .none) return a.id == b.id;
    return a.role == b.role and a.depth == b.depth and std.meta.eql(a.bounds, b.bounds) and std.mem.eql(u8, a.label, b.label);
}

fn centre(n: Node) struct { f32, f32 } {
    return .{ n.bounds.x + n.bounds.w / 2, n.bounds.y + n.bounds.h / 2 };
}

fn clickWith(w: *Window, n: Node, button: Event.MouseButton) void {
    const x, const y = centre(n);
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = button, .pressed = true, .x = x, .y = y } });
    w.inject(.{ .pointer_button = .{ .button = button, .pressed = false, .x = x, .y = y } });
}

/// A left click at `n`'s centre.
pub fn click(w: *Window, n: Node) void {
    clickWith(w, n, .left);
}

/// A right click at `n`'s centre (a context menu).
pub fn rightClick(w: *Window, n: Node) void {
    clickWith(w, n, .right);
}

/// Two left clicks at `n`'s centre.
pub fn doubleClick(w: *Window, n: Node) void {
    clickWith(w, n, .left);
    clickWith(w, n, .left);
}

/// The pointer moved to `n`'s centre.
pub fn hover(w: *Window, n: Node) void {
    const x, const y = centre(n);
    w.inject(.{ .pointer_motion = .{ .x = x, .y = y } });
}

/// `k` pressed (and released) with `mods`, to whatever has the keys.
pub fn press(w: *Window, k: Key, mods: Mods) void {
    w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = true } });
    w.inject(.{ .key = .{ .sym = k, .code = 0, .mods = mods, .pressed = false } });
}

/// `s` typed, to whatever has the keys.
pub fn typeText(w: *Window, s: []const u8) void {
    w.events.pushText(s);
}

/// The keys given to `n`, as a screen reader's GrabFocus does, from the
/// next frame.
pub fn focus(ui: *Ui, n: Node) void {
    ui.input.focused = n.id;
    ui.input.focus_by_key = false;
}

const testing = std.testing;
const widgets = @import("../widgets/widgets.zig");
const Font = @import("../font/Font.zig");
const bundled = @import("../font/bundled.zig");
const text = @import("../text/text.zig");

/// A small app: a heading, a form group with a field and a checkbox, two
/// buttons, one disabled.
const App = struct {
    saves: u32 = 0,
    rights: u32 = 0,
    name: std.ArrayList(u8) = .empty,
    agree: bool = false,

    fn build(app: *App, f: *Ui.Frame) !void {
        const w = widgets;
        try w.label(f, .{ .x = 10, .y = 10, .w = 200, .h = 20 }, "Settings", .{});
        try f.beginNode(.{ .id = .none, .role = .group, .label = "Account", .bounds = .{ .x = 10, .y = 40, .w = 300, .h = 70 } });
        _ = try w.textInput(f, @src(), .{ .x = 10, .y = 40, .w = 200, .h = 30 }, testing.allocator, &app.name, .{ .label = "Name" });
        _ = try w.checkbox(f, @src(), .{ .x = 10, .y = 80, .w = 200, .h = 30 }, "Agree", &app.agree, .{});
        f.endNode();
        if (try w.button(f, @src(), .{ .x = 10, .y = 120, .w = 80, .h = 30 }, "Save", .{})) app.saves += 1;
        _ = try w.button(f, @src(), .{ .x = 100, .y = 120, .w = 80, .h = 30 }, "Save As", .{ .disabled = true });
        // A right press anywhere on the window counts.
        for (f.events) |e| if (e == .pointer_button and e.pointer_button.button == .right and e.pointer_button.pressed) {
            app.rights += 1;
        };
    }
};

const Rig = struct {
    ui: Ui,
    sans: Font,
    faces: [1]text.Face,
    app: App = .{},

    fn init(r: *Rig) !void {
        r.app = .{};
        r.ui = Ui.init(testing.allocator);
        r.sans = try Font.parse(bundled.sans);
        r.faces = .{.{ .font = &r.sans, .id = try r.ui.glyphs.addFont(r.sans) }};
        r.ui.faces = &r.faces;
    }

    fn deinit(r: *Rig) void {
        r.app.name.deinit(testing.allocator);
        r.ui.deinit();
    }

    /// A run on a fresh window, `act` putting input in it first.
    fn run(r: *Rig, act: anytype) !void {
        var w: Window = try .open(testing.allocator, 400, 200, 1);
        defer w.close();
        act.do(r, &w);
        try r.ui.run(testing.io, &w, &r.app, App.build);
    }
};

const Nothing = struct {
    fn do(_: Nothing, _: *Rig, _: *Window) void {}
};

test "#683: one finds a node by role and label, by part of its label, by state" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.run(Nothing{});
    const find: Finder = .of(&r.ui);
    const save = try find.one(.{ .role = .button, .label = "Save" });
    try testing.expectEqualStrings("Save", save.label);
    try testing.expectEqualStrings("Save As", (try find.one(.{ .label_contains = "As" })).label);
    try testing.expectEqualStrings("Save As", (try find.one(.{ .role = .button, .state = .{ .disabled = true } })).label);
    try testing.expectEqual(.checkbox, (try find.one(.{ .label = "Agree" })).role);
    // None, or several: an error naming which.
    try testing.expectError(error.NoNode, find.one(.{ .role = .button, .label = "Quit" }));
    try testing.expectError(error.SeveralNodes, find.one(.{ .role = .button }));
}

test "#683: all gives every match in order; within narrows to a node's descendants" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.run(Nothing{});
    const find: Finder = .of(&r.ui);
    const buttons = try find.all(testing.allocator, .{ .role = .button });
    defer testing.allocator.free(buttons);
    try testing.expectEqual(2, buttons.len);
    try testing.expectEqualStrings("Save", buttons[0].label);
    const account = find.within(try find.one(.{ .role = .group, .label = "Account" }));
    try testing.expectEqual(2, account.nodes.len); // the field and the checkbox
    try testing.expectError(error.NoNode, account.one(.{ .role = .button }));
    try testing.expectEqual(.text_input, (try account.one(.{ .label = "Name" })).role);
}

test "#683: click, double click and right click act at a node's centre" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.run(Nothing{});
    const save = try Finder.of(&r.ui).one(.{ .role = .button, .label = "Save" });
    try r.run(struct {
        n: Node,
        fn do(a: @This(), _: *Rig, w: *Window) void {
            click(w, a.n);
        }
    }{ .n = save });
    try testing.expectEqual(1, r.app.saves);
    try r.run(struct {
        n: Node,
        fn do(a: @This(), _: *Rig, w: *Window) void {
            doubleClick(w, a.n);
            rightClick(w, a.n);
        }
    }{ .n = save });
    try testing.expectEqual(3, r.app.saves);
    try testing.expectEqual(1, r.app.rights);
}

test "#683: focus gives a node the keys; typeText and press go to it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try r.run(Nothing{});
    const find: Finder = .of(&r.ui);
    focus(&r.ui, try find.one(.{ .label = "Name" }));
    try r.run(struct {
        fn do(_: @This(), _: *Rig, w: *Window) void {
            typeText(w, "Ada Lovelace");
            press(w, .backspace, .{});
            press(w, .a, .{ .ctrl = true });
        }
    }{});
    try testing.expectEqualStrings("Ada Lovelac", r.app.name.items);
    const field = try Finder.of(&r.ui).one(.{ .label = "Name", .state = .{ .focused = true } });
    try testing.expectEqual(0, field.caret.?.anchor); // Ctrl+A selected it all
    // Hover: the node under the pointer says so.
    const agree = try Finder.of(&r.ui).one(.{ .label = "Agree" });
    try r.run(struct {
        n: Node,
        fn do(a: @This(), _: *Rig, w: *Window) void {
            hover(w, a.n);
        }
    }{ .n = agree });
    try testing.expect((try Finder.of(&r.ui).one(.{ .label = "Agree" })).state.hovered);
}

test "#1046 review: a query's level is in what a failure says it looked for" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("level 2", try std.fmt.bufPrint(&buf, "{f}", .{Query{ .level = 2 }}));
    try testing.expectEqualStrings("role heading, level 1", try std.fmt.bufPrint(&buf, "{f}", .{Query{ .role = .heading, .level = 1 }}));
}

test "#1125: a node is found by the name it reads as: a cell by the words inside it" {
    const none: @import("../render/DrawList.zig").Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const nodes = [_]Node{
        .{ .id = .none, .value = "", .state = .{}, .role = .gridcell, .label = "", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = "12 KiB", .bounds = none, .parent = 0, .depth = 1 },
        .{ .id = .none, .value = "", .state = .{}, .role = .gridcell, .label = "", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = "notes.txt", .bounds = none, .parent = 2, .depth = 1 },
    };
    const find: Finder = .{ .nodes = &nodes };
    // By its label there's no such cell: the label is its child's.
    try testing.expectError(error.NoNode, find.one(.{ .role = .gridcell, .label = "notes.txt" }));
    const cell = try find.one(.{ .role = .gridcell, .name = "notes.txt" });
    try testing.expectEqual(nodes[2].depth, cell.depth);
    // The cell and the label inside it both read as it.
    const both = try find.all(testing.allocator, .{ .name = "12 KiB" });
    defer testing.allocator.free(both);
    try testing.expectEqual(2, both.len);
    try testing.expectEqual(.gridcell, both[0].role);
}
