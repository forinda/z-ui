// SPDX-License-Identifier: MIT

//! Modal dialogs: a panel over the dimmed window that keeps the pointer
//! and the keyboard until it closes. Tab cycles inside it, its first
//! control has focus when it opens, Escape closes it, and the focus goes
//! back where it was. Follows the WAI-ARIA dialog pattern:
//! https://www.w3.org/WAI/ARIA/apg/patterns/dialog-modal/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const Store = @import("../core/store.zig").Store;
const common = @import("common.zig");
const label = @import("label.zig");

/// How a dialog is built.
pub const Options = struct {
    /// Overrides for the theme's tokens, for it and what it holds; its
    /// look (#952) its panel's: `background` (over the surface: it stays
    /// opaque), `border`, `shadows` in place of its own; `backdrop`
    /// (#956) the window frosted under a translucent `background` in
    /// place of the surface. The dimmed window around it stays.
    style: Ui.Style = .{},
    /// Tells apart dialogs built by the same call (in a loop).
    key: u64 = 0,
    /// Shown at the top, and its name in the semantic tree.
    title: []const u8 = "",
    /// Its name in the semantic tree when no title is shown (a dialog
    /// drawing its own heading, as the about dialog does).
    label: []const u8 = "",
};

const State = struct {
    /// Open last frame.
    was_open: bool = false,
    /// Who had the keyboard before it opened.
    focus_before: Id = .none,
    /// Give the first control in it the focus, once it's built.
    focus_first: bool = false,
    /// The app's flag, for `DialogView.end` (this frame's).
    open: *bool = undefined,
    id: Id = .none,
    /// Its first node in the semantic tree, this frame.
    nodes_from: usize = 0,
};

/// Starts a dialog `w` × `h` pixels in the middle of `Frame.client`,
/// over the window dimmed, when `open`; returns the rectangle for its
/// content (below its title) in a `DialogView`, or null when closed.
/// Escape closes it (`open` false). Build its content, then call its
/// `end`.
pub fn beginDialog(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, open: *bool, w: f32, h: f32, opts: Options) (error{OutOfMemory} || Store.Error)!?DialogView {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    if (!open.*) {
        if (st.was_open) {
            st.was_open = false;
            f.focus(st.focus_before);
        }
        return null;
    }
    if (!st.was_open) st.* = .{ .was_open = true, .focus_before = f.input.?.focused, .focus_first = true };
    st.open = open;
    st.id = id;

    const s = f.scale;
    const area = f.client;
    try f.pushLayer(.modal);
    try f.dialogs.append(f.arena, st);
    // Its content's ids are its own: dialogs from one call in a loop.
    try f.pushId(id);
    // The backdrop: dims the window and keeps its clicks and its focus.
    try f.draw(.{ .rect = .{ .bounds = area, .color = .hexa(0x00000080) } });
    _ = try f.interact(id, area, .{ .block = true, .trap = true });
    const pw = @min(w, area.w);
    const ph = @min(h, area.h);
    const panel: Rect = .{ .x = @round(area.x + (area.w - pw) / 2), .y = @round(area.y + (area.h - ph) / 2), .w = pw, .h = ph };
    // Its style, until `end`.
    const sty = try common.beginStyled(f, id, panel, common.still(opts.style), .{}, .{ .beneath = .surface });
    errdefer sty.end();
    const radius = f.theme.radii.lg * s;
    var box = sty.look;
    box.under = f.theme.colors.surface;
    box.backdrop = common.backdropOf(f, opts.style);
    if (box.shadows.len == 0) try f.draw(.{ .shadow = .{ .bounds = .{ .x = panel.x, .y = panel.y + 4 * s, .w = panel.w, .h = panel.h }, .color = .hexa(0x00000080), .blur = 24 * s, .radius = .all(radius) } });
    try common.paintBox(f, panel, .all(radius), box, f.theme.colors.surface);
    if (box.border == null) try f.draw(.{ .border = .{ .bounds = panel, .color = f.theme.colors.border, .width = @max(1, @round(s)), .radius = .all(radius) } });
    st.nodes_from = f.semantics.nodes.items.len;
    try f.beginNode(.{ .role = .dialog, .label = if (opts.title.len > 0) opts.title else opts.label, .bounds = panel });
    const pad = @round(f.theme.spacing.lg * s);
    var top = panel.y + pad;
    if (opts.title.len > 0) {
        const th = common.controlHeight(f);
        try label.draw(f, .{ .x = panel.x + pad, .y = top, .w = @max(0, panel.w - 2 * pad), .h = th }, opts.title, .{});
        top += th + @round(f.theme.spacing.sm * s);
    }
    return .{ .f = f, .rect = .{ .x = panel.x + pad, .y = top, .w = @max(0, panel.w - 2 * pad), .h = @max(0, panel.y + panel.h - pad - top) } };
}

/// A dialog `beginDialog` started.
pub const DialogView = struct {
    f: *Ui.Frame,
    /// The room for its content, below its title (pixels).
    rect: Rect,

    /// Ends the dialog. Escape closes it here, after its content: a
    /// popup or a dialog in it takes the Escape first.
    pub fn end(d: DialogView) error{OutOfMemory}!void {
        return endDialog(d.f);
    }
};

/// Whether the innermost dialog being built is on top: its backdrop
/// the topmost trap, so Escape and the keys are its.
pub fn onTop(f: *Ui.Frame) bool {
    const st: *State = @ptrCast(@alignCast(f.dialogs.items[f.dialogs.items.len - 1]));
    return f.input.?.topTrap() == st.id;
}

/// Ends the dialog `beginDialog` started. Escape closes it here, after
/// its content: a popup or a dialog in it takes the Escape first.
fn endDialog(f: *Ui.Frame) error{OutOfMemory}!void {
    const st: *State = @ptrCast(@alignCast(f.dialogs.pop() orelse unreachable)); // an end without beginDialog
    f.pop(); // beginDialog's style
    f.popId();
    // Escape is the dialog's on top (its backdrop the topmost trap), when
    // no popup over it took it.
    if (!f.escape_taken and f.input.?.topTrap() == st.id) for (f.events) |e| {
        if (e == .key and e.key.pressed and e.key.sym == .escape) {
            st.open.* = false;
            f.escape_taken = true;
        }
    };
    const closed = !st.open.*;
    const layer = f.open_layers.items[f.open_layers.items.len - 1];
    if (st.focus_first) {
        st.focus_first = false;
        // A dialog opened in it at the same time has the focus.
        if (f.dialogs.items.len > 0) {
            const outer: *State = @ptrCast(@alignCast(f.dialogs.items[f.dialogs.items.len - 1]));
            outer.focus_first = false;
        }
        // The layer's own regions: the backdrop, then the content.
        for (f.input.?.next.items[layer.regions_from..]) |r| if (r.sense.focus) {
            f.focus(r.id);
            break;
        };
    }
    f.endNode();
    try f.popLayer();
    if (closed) {
        // Closed now: neither shown nor in the input routing (its trap
        // would take the focus away again), and the focus goes back now.
        f.layers.items[layer.index].list = .{};
        f.layers.items[layer.index].regions = &.{};
        f.semantics.nodes.shrinkRetainingCapacity(st.nodes_from);
        st.was_open = false;
        f.focus(st.focus_before);
    }
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const button = @import("button.zig").button;

const panel_w = 200;
const panel_h = 120;

/// What a test app shows: a button filling the window, and a dialog with
/// two buttons when `open`.
const App = struct {
    open: bool = false,
    beneath: usize = 0,
    ok: usize = 0,
    fn build(app: *App, f: *Ui.Frame) !void {
        if (try button(f, @src(), .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, "Beneath", .{})) app.beneath += 1;
        if (try beginDialog(f, @src(), &app.open, panel_w, panel_h, .{ .title = "Rename" })) |dlg| {
            const in = dlg.rect;
            if (try button(f, @src(), .{ .x = in.x, .y = in.y + in.h - 30, .w = 60, .h = 30 }, "OK", .{})) app.ok += 1;
            _ = try button(f, @src(), .{ .x = in.x + 70, .y = in.y + in.h - 30, .w = 60, .h = 30 }, "Cancel", .{});
            try dlg.end();
        }
        try f.end();
    }
};

fn frame(t: *t_ui.TestUi, app: *App) !Ui.Frame {
    var f = try t.frame(400, 300, 1);
    try app.build(&f);
    return f;
}

fn node(f: *const Ui.Frame, name: []const u8) ?@import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, name)) return n;
    return null;
}

test "a dialog sits in the middle, says its title, and takes the clicks meant for what is beneath" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: App = .{ .open = true };
    var f = try frame(&t, &app);
    const d = node(&f, "Rename").?;
    try testing.expectEqual(.dialog, d.role);
    try testing.expectEqual(Rect{ .x = 100, .y = 90, .w = panel_w, .h = panel_h }, d.bounds);
    t_ui.click(&t.ui, 10, 10);
    f = try frame(&t, &app);
    try testing.expectEqual(0, app.beneath);
    const ok = node(&f, "OK").?.bounds;
    t_ui.click(&t.ui, ok.x + 5, ok.y + 5);
    f = try frame(&t, &app);
    try testing.expectEqual(1, app.ok);
    // Closed, the window is the app's again.
    app.open = false;
    f = try frame(&t, &app);
    t_ui.click(&t.ui, 10, 10);
    f = try frame(&t, &app);
    try testing.expectEqual(1, app.beneath);
    try testing.expectEqual(null, node(&f, "Rename"));
}

test "opening focuses the dialog's first control; Tab stays inside; closing gives the focus back" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var app: App = .{};
    var f = try frame(&t, &app);
    t_ui.key(&t.ui, .tab); // the button beneath
    f = try frame(&t, &app);
    try testing.expect(node(&f, "Beneath").?.state.focused);
    app.open = true;
    f = try frame(&t, &app);
    f = try frame(&t, &app);
    try testing.expect(node(&f, "OK").?.state.focused);
    for ([_][]const u8{ "Cancel", "OK", "Cancel" }) |want| {
        t_ui.key(&t.ui, .tab);
        f = try frame(&t, &app);
        try testing.expect(node(&f, want).?.state.focused);
    }
    t_ui.key(&t.ui, .escape);
    f = try frame(&t, &app);
    try testing.expect(!app.open);
    f = try frame(&t, &app);
    try testing.expect(node(&f, "Beneath").?.state.focused);
}

test "Escape closes a popup in the dialog first, then the dialog" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Menu = struct {
        open: bool = true,
        menu: bool = true,
        fn build(m: *@This(), f: *Ui.Frame) !void {
            if (try beginDialog(f, @src(), &m.open, panel_w, panel_h, .{ .title = "Rename" })) |dlg| {
                const in = dlg.rect;
                if (try @import("popup.zig").beginPopup(f, @src(), &m.menu, in, 50, 50, .{ .label = "Choices" })) |pop| try pop.end();
                try dlg.end();
            }
            try f.end();
        }
    };
    var m: Menu = .{};
    for (0..2) |_| {
        var f = try t.frame(400, 300, 1);
        try m.build(&f);
    }
    t_ui.key(&t.ui, .escape);
    var f = try t.frame(400, 300, 1);
    try m.build(&f);
    try testing.expect(!m.menu);
    try testing.expect(m.open);
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    try m.build(&f);
    try testing.expect(!m.open);
}

test "Escape closes the innermost dialog only, and a popup over a dialog before it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const popup = @import("popup.zig");
    const Two = struct {
        outer: bool = true,
        inner: bool = true,
        menu: bool = false,
        fn build(m: *@This(), f: *Ui.Frame) !void {
            // A popup opened beneath, before the dialog: drawn over it.
            if (try popup.beginPopup(f, @src(), &m.menu, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, 50, 50, .{ .label = "Beneath" })) |pop| try pop.end();
            if (try beginDialog(f, @src(), &m.outer, 300, 200, .{ .title = "Outer" })) |dlg| {
                if (try beginDialog(f, @src(), &m.inner, panel_w, panel_h, .{ .title = "Inner" })) |inner| try inner.end();
                try dlg.end();
            }
            try f.end();
        }
        fn frames(m: *@This(), tu: *t_ui.TestUi, n: usize) !void {
            for (0..n) |_| {
                var f = try tu.frame(400, 300, 1);
                try m.build(&f);
            }
        }
    };
    var m: Two = .{};
    try m.frames(&t, 2);
    t_ui.key(&t.ui, .escape);
    try m.frames(&t, 1);
    try testing.expect(!m.inner);
    try testing.expect(m.outer);
    t_ui.key(&t.ui, .escape);
    try m.frames(&t, 1);
    try testing.expect(!m.outer);

    m = .{ .inner = false, .menu = true };
    try m.frames(&t, 2);
    t_ui.key(&t.ui, .escape);
    try m.frames(&t, 1);
    try testing.expect(!m.menu);
    try testing.expect(m.outer);
}

test "dialogs built by one call in a loop keep their content apart" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var open = [_]bool{ true, true };
    var f = try t.frame(400, 300, 1);
    for (&open, 0..) |*o, k| if (try beginDialog(&f, @src(), o, panel_w, panel_h, .{ .key = k, .title = "Same" })) |dlg| {
        const in = dlg.rect;
        _ = try button(&f, @src(), in, "OK", .{});
        try dlg.end();
    };
    try f.end();
    var ids: [2]@import("../core/id.zig").Id = undefined;
    var n: usize = 0;
    for (f.semantics.nodes.items) |nd| if (nd.role == .button) {
        ids[n] = nd.id;
        n += 1;
    };
    try testing.expectEqual(2, n);
    try testing.expect(ids[0] != ids[1]);
}

test "of two dialogs side by side, Escape closes the one on top" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var open = [_]bool{ true, true };
    for (0..3) |frame_n| {
        if (frame_n == 2) t_ui.key(&t.ui, .escape);
        var f = try t.frame(400, 300, 1);
        for (&open, 0..) |*o, k| if (try beginDialog(&f, @src(), o, panel_w, panel_h, .{ .key = k })) |dlg| try dlg.end();
        try f.end();
    }
    try testing.expect(open[0]);
    try testing.expect(!open[1]);
}

const Nested = struct {
    outer: bool = true,
    inner: bool = true,
    fn build(n: *Nested, f: *Ui.Frame) !void {
        if (try beginDialog(f, @src(), &n.outer, 300, 200, .{ .title = "Outer" })) |dlg| {
            const in = dlg.rect;
            _ = try button(f, @src(), .{ .x = in.x, .y = in.y, .w = 60, .h = 30 }, "Outer button", .{});
            if (try beginDialog(f, @src(), &n.inner, panel_w, panel_h, .{ .title = "Inner" })) |inner| {
                const in2 = inner.rect;
                _ = try button(f, @src(), .{ .x = in2.x, .y = in2.y, .w = 60, .h = 30 }, "Inner button", .{});
                try inner.end();
            }
            try dlg.end();
        }
        try f.end();
    }
};

test "a dialog opened inside another, both at once, has the focus" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var n: Nested = .{};
    var f: Ui.Frame = undefined;
    for (0..3) |_| {
        f = try t.frame(400, 300, 1);
        try n.build(&f);
    }
    try testing.expect(node(&f, "Inner button").?.state.focused);
}

test "a dialog closed by Escape leaves the semantic tree in that frame" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var n: Nested = .{ .inner = false };
    var f = try t.frame(400, 300, 1);
    try n.build(&f);
    t_ui.key(&t.ui, .escape);
    f = try t.frame(400, 300, 1);
    try n.build(&f);
    try testing.expect(!n.outer);
    try testing.expectEqual(null, node(&f, "Outer"));
    try testing.expectEqual(null, node(&f, "Outer button"));
}

test "#960: a dialog opened after a click shows its first control unringed; opened by a shortcut, ringed" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var app: App = .{};
    var f = try frame(&t, &app);
    t_ui.click(&t.ui, 200, 150);
    f = try frame(&t, &app);
    app.open = true;
    f = try frame(&t, &app);
    f = try frame(&t, &app);
    try testing.expect(node(&f, "OK").?.state.focused);
    try testing.expect(!t_ui.ringed(&f, null));
    t_ui.key(&t.ui, .escape);
    f = try frame(&t, &app);
    try testing.expect(!app.open);
    f = try frame(&t, &app);
    try testing.expect(node(&f, "Beneath").?.state.focused);
    try testing.expect(t_ui.ringed(&f, null)); // Escape was a key
    // A click again, then Ctrl+O opening it: the keyboard is in use.
    t_ui.click(&t.ui, 200, 150);
    f = try frame(&t, &app);
    t_ui.keyWith(&t.ui, .o, .{ .ctrl = true });
    f = try frame(&t, &app);
    app.open = true;
    f = try frame(&t, &app);
    f = try frame(&t, &app);
    try testing.expect(node(&f, "OK").?.state.focused);
    try testing.expect(t_ui.ringed(&f, node(&f, "OK").?.bounds));
}
