// SPDX-License-Identifier: MIT

//! The window's own frame, when the app draws it (client-side
//! decorations: GNOME, or an app with its own title bar): a title bar
//! that moves the window, window controls (minimize, maximize or restore,
//! close) and borders that resize it. Each asks the window through
//! `Frame.window_request` (platform/frame.zig), which `Ui.run` sends.
//!
//! `Ui.run` draws zui's title bar and borders itself when the window is
//! the app's to decorate; an app with its own title bar (`Ui.title_bar
//! = .app`) builds one from `dragArea`, `windowControlsStart` at its
//! start and `windowControls` at its end (the desktop's layout puts each
//! control on one side or the other), or calls `titleBar` where it
//! wants it.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const WindowFrame = @import("../platform/frame.zig");
const Cursor = @import("../platform/cursor.zig").Cursor;
const label = @import("label.zig");
const common = @import("common.zig");
const transform = @import("../render/transform.zig");

/// Options every window-frame widget takes.
pub const Options = struct {
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
};

/// How far (logical pixels) the pointer may wander while still clicking:
/// further, and a press on the title bar becomes a move.
const slop = 3;
/// Resize border width and how far a corner reaches along its edges
/// (logical pixels).
// ponytail: borders are inside the window and take presses from what is
// under them; outside it (input region beyond xdg_surface window
// geometry, with a shadow there) leaves the content alone.
const border = 4;
const corner = 16;

/// Height of zui's title bar at the frame's scale.
pub fn titleBarHeight(f: *const Ui.Frame) f32 {
    return common.controlHeight(f) + 2 * @round(f.theme.spacing.sm * f.scale);
}

/// A title bar across `rect`: `title` in the middle, the window controls
/// at the ends the desktop puts them (`windowControlsStart`,
/// `windowControls`), the rest a `dragArea`.
pub fn titleBar(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, title: []const u8, opts: Options) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const id = f.id(src, opts.key);
    try f.pushId(id);
    defer f.popId();
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.surface } });
    const lw = @max(1, @round(f.scale));
    const y = rect.y + rect.h - lw / 2;
    try f.draw(.{ .line = .{ .from = .{ .x = rect.x, .y = y }, .to = .{ .x = rect.x + rect.w, .y = y }, .width = lw, .color = c.border } });
    try dragArea(f, @src(), rect, .{});
    const used = @max(try windowControlsStart(f, @src(), rect, .{}), try windowControls(f, @src(), rect, .{}));
    // Centered in the bar, kept clear of the controls on both sides.
    const room: Rect = .{ .x = rect.x + used, .y = rect.y, .w = rect.w - 2 * used, .h = rect.h };
    if (room.w > 0) try label.draw(f, room, title, .{ .@"align" = .center, .color = if (f.focused) c.text else c.text_muted });
}

const Drag = struct {
    /// A press that a second one may make a double click.
    primed: bool = false,
    time: u32 = 0,
    at: [2]f32 = .{ 0, 0 },
    /// This press already asked for a move (or was a double click).
    done: bool = false,
    /// Where this press went down (`Interaction.pressed_at` is only set
    /// in the frame it does).
    from: [2]f32 = .{ 0, 0 },
};

/// Makes `rect` move the window the way a title bar does: drag to move,
/// double click to maximize or restore, right click for the system's
/// window menu.
pub fn dragArea(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, opts: Options) error{OutOfMemory}!void {
    const id = f.id(src, opts.key);
    const i = try f.interact(id, rect, .{ .click = true });
    const st = f.state(Drag, id) catch return error.OutOfMemory;
    const w = f.window;
    const near = slop * f.scale;
    if (i.pressed) {
        const t = pressTime(f);
        const p = i.pressed_at;
        st.done = false;
        st.from = .{ p.x, p.y };
        if (st.primed and t != 0 and t -% st.time <= common.doubleClickMs(f) and @abs(p.x - st.at[0]) <= near and @abs(p.y - st.at[1]) <= near) {
            st.primed = false;
            st.done = true;
            if (w.capabilities.maximize) f.window_request = if (w.state.maximized) .unmaximize else .maximize;
        } else {
            st.* = .{ .primed = t != 0, .time = t, .at = .{ p.x, p.y }, .from = .{ p.x, p.y } };
        }
    }
    if (i.active and !st.done) if (f.pointer) |p| {
        if (@abs(p.x - st.from[0]) > near or @abs(p.y - st.from[1]) > near) {
            st.done = true;
            st.primed = false;
            // ponytail: the compositor keeps the button's release, so
            // `active` lasts until the next press; harmless on a bar.
            f.window_request = .move;
        }
    };
    if (i.hovered and w.capabilities.window_menu) for (f.events) |e| {
        if (e != .pointer_button) continue;
        const b = e.pointer_button;
        if (b.button == .right and b.pressed and contains(rect, b.x, b.y)) f.window_request = .{ .window_menu = .{ .x = b.x, .y = b.y } };
    };
}

/// When the frame's last left press happened (the system's clock, ms);
/// 0 if unknown.
fn pressTime(f: *const Ui.Frame) u32 {
    var t: u32 = 0;
    for (f.events) |e| if (e == .pointer_button and e.pointer_button.button == .left and e.pointer_button.pressed) {
        t = e.pointer_button.time;
    };
    return t;
}

fn contains(r: Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}

const Control = enum {
    minimize,
    maximize,
    restore,
    close,

    fn name(c: Control) []const u8 {
        return switch (c) {
            .minimize => "Minimize",
            .maximize => "Maximize",
            .restore => "Restore",
            .close => "Close",
        };
    }

    fn request(c: Control) platform_frame.Request {
        return switch (c) {
            .minimize => .minimize,
            .maximize => .maximize,
            .restore => .unmaximize,
            .close => .close,
        };
    }
};
const platform_frame = WindowFrame;

/// The window controls the desktop puts at the end (right) of a title
/// bar, in its order (`System.button_layout`; without one minimize,
/// maximize or restore, close), those the system supports, at the end
/// of `rect`; returns the width they take, so an app can lay out its own
/// title bar around them. `windowControlsStart` places the rest.
pub fn windowControls(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, opts: Options) error{OutOfMemory}!f32 {
    return controls(f, f.id(src, opts.key), rect, .end);
}

/// The window controls the desktop puts at the start (left) of a title
/// bar (GNOME's `button-layout`, `close,minimize,maximize:`), at the
/// start of `rect`; returns the width they take (0 without such a
/// layout). An app drawing its own title bar calls both.
pub fn windowControlsStart(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, opts: Options) error{OutOfMemory}!f32 {
    return controls(f, f.id(src, opts.key), rect, .start);
}

const System = @import("../platform/portal/settings.zig").System;
const Layout = System.ButtonLayout;

fn layoutOf(f: *const Ui.Frame) Layout {
    return f.system.button_layout orelse .default;
}

/// One side's controls (`at`), in the layout's order, those the window supports.
fn controls(f: *Ui.Frame, id: @import("../core/id.zig").Id, rect: Rect, at: enum { start, end }) error{OutOfMemory}!f32 {
    try f.pushId(id);
    defer f.popId();
    const pad = @round(f.theme.spacing.sm * f.scale);
    const side = @max(0, rect.h - 2 * pad);
    // Both sides worked out alike by either call: in a bar too narrow
    // for both, minimize goes, then maximize; close always stays.
    const l = layoutOf(f);
    var sides = [2]Shown{ shownOf(f, l.start), shownOf(f, l.end) };
    for ([_]Control{ .minimize, .maximize, .restore }) |drop| {
        if (sides[0].width(pad, side) + sides[1].width(pad, side) <= rect.w) break;
        for (&sides) |*sd| sd.remove(drop);
    }
    const mine = sides[@intFromBool(at == .end)];
    const n = mine.n;
    const shown = mine.items;
    if (n == 0) return 0;
    const width = mine.width(pad, side);
    var x = switch (at) {
        .start => rect.x + pad,
        .end => rect.x + rect.w - width,
    };
    for (shown[0..n]) |c| {
        const box: Rect = .{ .x = x, .y = rect.y + pad, .w = side, .h = side };
        // Snap Layouts at it (#228), where it's drawn; none through a
        // transform it can't be drawn through (review of #228).
        if (c == .maximize or c == .restore) f.maximize_button = if (f.openTransform()) |t| (if (transform.usable(t)) f.drawnRect(box) else null) else box;
        if (try control(f, f.id(@src(), @backingInt(c)), box, c)) f.window_request = c.request();
        x += side + pad;
    }
    return width;
}

/// The controls on one side, those the window supports, in order.
const Shown = struct {
    items: [3]Control = undefined,
    n: usize = 0,

    fn width(sd: Shown, pad: f32, side: f32) f32 {
        if (sd.n == 0) return 0;
        const k: f32 = @floatFromInt(sd.n);
        return pad + side * k + pad * (k - 1);
    }

    fn remove(sd: *Shown, c: Control) void {
        var j: usize = 0;
        for (sd.items[0..sd.n]) |x| if (x != c) {
            sd.items[j] = x;
            j += 1;
        };
        sd.n = j;
    }
};

fn shownOf(f: *const Ui.Frame, buttons: [3]?System.Button) Shown {
    const w = f.window;
    var sd: Shown = .{};
    for (buttons) |maybe| {
        const b = maybe orelse break;
        sd.items[sd.n] = switch (b) {
            .minimize => if (w.capabilities.minimize) .minimize else continue,
            .maximize => if (!w.capabilities.maximize) continue else if (w.state.maximized) .restore else .maximize,
            .close => .close,
        };
        sd.n += 1;
    }
    return sd;
}

/// One window control: a round hover backdrop and its symbol, drawn
/// with lines (no icon font needed). True when clicked.
fn control(f: *Ui.Frame, id: @import("../core/id.zig").Id, box: Rect, c: Control) error{OutOfMemory}!bool {
    const i = try f.interact(id, box, .{ .click = true });
    try f.describe(.{ .id = id, .role = .button, .label = c.name(), .bounds = box });
    const colors = f.theme.colors;
    const d = @round(box.h * 0.75);
    const back: Rect = .{ .x = box.x + (box.w - d) / 2, .y = box.y + (box.h - d) / 2, .w = d, .h = d };
    try f.draw(.{ .rect = .{ .bounds = back, .color = try common.hoverFill(f, id, i), .radius = .all(d / 2) } });
    const lw = @max(1, @round(f.scale));
    const h = @round(4 * f.scale);
    const cx = @round(box.x + box.w / 2);
    const cy = @round(box.y + box.h / 2);
    const fg = colors.text;
    switch (c) {
        .minimize => try line(f, cx - h, cy + h / 2, cx + h, cy + h / 2, lw, fg),
        .maximize => try f.draw(.{ .border = .{ .bounds = .{ .x = cx - h, .y = cy - h, .w = 2 * h, .h = 2 * h }, .color = fg, .width = lw } }),
        .restore => {
            const o = @round(2 * f.scale);
            try f.draw(.{ .border = .{ .bounds = .{ .x = cx - h, .y = cy - h + o, .w = 2 * h - o, .h = 2 * h - o }, .color = fg, .width = lw } });
            try line(f, cx - h + o, cy - h + lw / 2, cx + h, cy - h + lw / 2, lw, fg);
            try line(f, cx + h - lw / 2, cy - h, cx + h - lw / 2, cy + h - o, lw, fg);
        },
        .close => {
            try line(f, cx - h, cy - h, cx + h, cy + h, lw, fg);
            try line(f, cx - h, cy + h, cx + h, cy - h, lw, fg);
        },
    }
    return i.clicked;
}

fn line(f: *Ui.Frame, x0: f32, y0: f32, x1: f32, y1: f32, width: f32, color: @import("../render/color.zig").Color) error{OutOfMemory}!void {
    try f.draw(.{ .line = .{ .from = .{ .x = x0, .y = y0 }, .to = .{ .x = x1, .y = y1 }, .width = width, .color = color } });
}

/// Borders along the window's edges that resize it, each with its
/// cursor: when the window is the app's to decorate, and not maximized,
/// fullscreen or tiled on that side. Call after everything else, so they
/// take presses from what is under them (`Ui.run` does).
pub fn resizeBorders(f: *Ui.Frame) error{OutOfMemory}!void {
    const w = f.window;
    if (w.decorations != .client or w.state.maximized or w.state.fullscreen) return;
    const b = @round(border * f.scale);
    const k = @round(corner * f.scale);
    const W = f.width;
    const H = f.height;
    const E = platform_frame.Edges;
    const Zone = struct { Rect, E, Cursor };
    // Edges first, corners over them.
    const zones = [_]Zone{
        .{ .{ .x = 0, .y = 0, .w = W, .h = b }, .{ .top = true }, .ns_resize },
        .{ .{ .x = 0, .y = H - b, .w = W, .h = b }, .{ .bottom = true }, .ns_resize },
        .{ .{ .x = 0, .y = 0, .w = b, .h = H }, .{ .left = true }, .ew_resize },
        .{ .{ .x = W - b, .y = 0, .w = b, .h = H }, .{ .right = true }, .ew_resize },
        .{ .{ .x = 0, .y = 0, .w = k, .h = b }, .{ .top = true, .left = true }, .nwse_resize },
        .{ .{ .x = 0, .y = 0, .w = b, .h = k }, .{ .top = true, .left = true }, .nwse_resize },
        .{ .{ .x = W - k, .y = H - b, .w = k, .h = b }, .{ .bottom = true, .right = true }, .nwse_resize },
        .{ .{ .x = W - b, .y = H - k, .w = b, .h = k }, .{ .bottom = true, .right = true }, .nwse_resize },
        .{ .{ .x = W - k, .y = 0, .w = k, .h = b }, .{ .top = true, .right = true }, .nesw_resize },
        .{ .{ .x = W - b, .y = 0, .w = b, .h = k }, .{ .top = true, .right = true }, .nesw_resize },
        .{ .{ .x = 0, .y = H - b, .w = k, .h = b }, .{ .bottom = true, .left = true }, .nesw_resize },
        .{ .{ .x = 0, .y = H - k, .w = b, .h = k }, .{ .bottom = true, .left = true }, .nesw_resize },
    };
    // Tiled sides, and sides that can't move (min = max), have none.
    var none = w.state.tiled;
    if (w.limits.fixedWidth()) none = .{ .top = none.top, .bottom = none.bottom, .left = true, .right = true };
    if (w.limits.fixedHeight()) none = .{ .top = true, .bottom = true, .left = none.left, .right = none.right };
    for (zones, 0..) |z, n| {
        if (@as(u4, @bitCast(z[1])) & @as(u4, @bitCast(none)) != 0) continue;
        const id = f.id(@src(), n);
        const i = try f.interact(id, z[0], .{ .click = true, .block = true });
        if (i.hovered or i.active) f.cursor = z[2];
        if (i.pressed) f.window_request = .{ .resize = z[1] };
    }
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

/// A frame of a window the app decorates, `w` × `h` at scale 1.
fn clientFrame(t: *t_ui.TestUi, w: f32, h: f32) !Ui.Frame {
    var f = try t.frame(w, h, 1);
    f.window.decorations = .client;
    return f;
}

/// The bounds of the node labeled `name`, if the frame has one.
fn node(f: *const Ui.Frame, name: []const u8) ?Rect {
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, name)) return n.bounds;
    return null;
}

fn center(r: Rect) [2]f32 {
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

const bar: Rect = .{ .x = 0, .y = 0, .w = 400, .h = 40 };

/// The title bar every test builds, from one call site (its id).
fn notes(f: *Ui.Frame) !void {
    try titleBar(f, @src(), bar, "notes", .{});
}

test "the controls ask the window to minimize, maximize and close" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const want = [_]struct { []const u8, WindowFrame.Request }{
        .{ "Minimize", .minimize },
        .{ "Maximize", .maximize },
        .{ "Close", .close },
    };
    for (want) |w| {
        var f = try clientFrame(&t, 400, 100);
        try notes(&f);
        try testing.expectEqual(null, f.window_request);
        const c = center(node(&f, w[0]).?);
        t_ui.click(&t.ui, c[0], c[1]);
        f = try clientFrame(&t, 400, 100);
        try notes(&f);
        try testing.expectEqual(w[1], f.window_request.?);
    }
}

test "the controls sit at the bar's right end, close last" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    const min = node(&f, "Minimize").?;
    const max = node(&f, "Maximize").?;
    const close = node(&f, "Close").?;
    try testing.expect(min.x < max.x and max.x < close.x);
    try testing.expect(close.x + close.w <= bar.w and close.x + close.w > bar.w - 16);
    for ([_]Rect{ min, max, close }) |r| try testing.expect(r.y >= 0 and r.y + r.h <= bar.h);
}

test "#228 review: the maximize button told to the window is where it's drawn; none through a transform that can't be drawn" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    try f.pushTransform(.translation(0, 30));
    try notes(&f);
    try f.popTransform();
    const drawn = f.maximize_button.?;
    try testing.expectEqual(node(&f, "Maximize").?, drawn);
    try testing.expectEqual(@as(f32, 30), drawn.y - @round(f.theme.spacing.sm * f.scale));
    var g = try clientFrame(&t, 400, 100);
    try g.pushTransform(.scaling(0, 0)); // flattened: nothing there can be pressed
    try notes(&g);
    try g.popTransform();
    try testing.expectEqual(@as(?Rect, null), g.maximize_button);
}

test "maximized, the maximize button restores" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    f.window.state.maximized = true;
    try notes(&f);
    try testing.expectEqual(null, node(&f, "Maximize"));
    const c = center(node(&f, "Restore").?);
    t_ui.click(&t.ui, c[0], c[1]);
    f = try clientFrame(&t, 400, 100);
    f.window.state.maximized = true;
    try notes(&f);
    try testing.expectEqual(WindowFrame.Request.unmaximize, f.window_request.?);
}

test "controls the system lacks are hidden" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    f.window.capabilities = .{ .minimize = false, .maximize = false };
    try notes(&f);
    try testing.expectEqual(null, node(&f, "Minimize"));
    try testing.expectEqual(null, node(&f, "Maximize"));
    try testing.expect(node(&f, "Close") != null);
}

test "windowControls says how wide they are, for an app placing its own title bar" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    const w = try windowControls(&f, @src(), bar, .{});
    try testing.expect(w > 0 and w < bar.w);
    try testing.expectApproxEqAbs(bar.w - w, node(&f, "Minimize").?.x, 8);
}

test "the desktop's button layout puts the controls at the start, in its order" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.button_layout = .{ .start = .{ .close, .maximize, .minimize } };
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    const min = node(&f, "Minimize").?;
    const max = node(&f, "Maximize").?;
    const close = node(&f, "Close").?;
    try testing.expect(close.x < max.x and max.x < min.x);
    try testing.expect(close.x >= 0 and close.x < 16);
    // Still clickable.
    const c = center(close);
    t_ui.click(&t.ui, c[0], c[1]);
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(WindowFrame.Request.close, f.window_request.?);
}

test "a layout naming close alone shows close alone, at the end" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.button_layout = .{ .end = .{ .close, null, null } };
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(null, node(&f, "Minimize"));
    try testing.expectEqual(null, node(&f, "Maximize"));
    const close = node(&f, "Close").?;
    try testing.expect(close.x + close.w > bar.w - 16);
}

test "windowControlsStart says how wide the start side is; windowControls the end side" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.button_layout = .{ .start = .{ .close, null, null }, .end = .{ .minimize, .maximize, null } };
    var f = try clientFrame(&t, 400, 100);
    const ws = try windowControlsStart(&f, @src(), bar, .{});
    const we = try windowControls(&f, @src(), bar, .{});
    try testing.expect(ws > 0 and we > ws);
    const close = node(&f, "Close").?;
    try testing.expectApproxEqAbs(ws, close.x + close.w, 8);
    try testing.expectApproxEqAbs(bar.w - we, node(&f, "Minimize").?.x, 8);
    // Without a layout the start side is empty.
    t.ui.system.button_layout = null;
    f = try clientFrame(&t, 400, 100);
    try testing.expectEqual(0, try windowControlsStart(&f, @src(), bar, .{}));
}

test "a bar too narrow for both sides drops minimize, then maximize; close stays clickable, nothing overlaps" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.button_layout = .{ .start = .{ .close, null, null }, .end = .{ .minimize, .maximize, null } };
    const Narrow = struct {
        fn build(f: *Ui.Frame) !void {
            const r: Rect = .{ .x = 0, .y = 0, .w = 76, .h = 40 };
            _ = try windowControlsStart(f, @src(), r, .{});
            _ = try windowControls(f, @src(), r, .{});
        }
    };
    var f = try clientFrame(&t, 76, 100);
    try Narrow.build(&f);
    try testing.expectEqual(null, node(&f, "Minimize"));
    const close = node(&f, "Close").?;
    const max = node(&f, "Maximize").?;
    try testing.expect(close.x + close.w <= max.x);
    const c = center(close);
    t_ui.click(&t.ui, c[0], c[1]);
    f = try clientFrame(&t, 76, 100);
    try Narrow.build(&f);
    try testing.expectEqual(WindowFrame.Request.close, f.window_request.?);
}

test "the title stays centered and clear of controls on one side only" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.button_layout = .{ .start = .{ .close, .minimize, .maximize } };
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    const g = t_ui.first(&f, .glyph).?;
    try testing.expect(g.x > 150 and g.x < 200);
}

test "golden: controls on the left (GNOME's close,minimize,maximize:), the title centered; dark and light" {
    const golden = @import("../render/golden.zig");
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "title_bar_start_dark", "title_bar_start_light" };
    inline for (names, 0..) |name, k| {
        var t: t_ui.TestUi = undefined;
        try t.init();
        defer t.deinit();
        t.ui.theme = if (k == 0) Theme.dark else Theme.light;
        t.ui.system.button_layout = .{ .start = .{ .close, .minimize, .maximize } };
        var f = try clientFrame(&t, 400, 60);
        try notes(&f);
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "the title is drawn in the bar, centered" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(5, t_ui.glyphs(&f));
    const g = t_ui.first(&f, .glyph).?;
    try testing.expect(g.x > 150 and g.x < 200);
    try testing.expect(g.y > 0 and g.y < bar.h);
}

test "dragging the title bar moves the window; a press alone doesn't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 50, .y = 20 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 50, .y = 20, .time = 1000 } });
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 51, .y = 20 } }); // within the slop
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 60, .y = 22 } });
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(WindowFrame.Request.move, f.window_request.?);
    // Asked once per press.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 70, .y = 22 } });
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
}

fn press(t: *t_ui.TestUi, x: f32, y: f32, time: u32) void {
    t.ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y, .time = time } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y, .time = time + 50 } });
}

test "a double click on the title bar maximizes, or restores; slow clicks don't" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]bool{ false, true }) |maximized| {
        var f = try clientFrame(&t, 400, 100);
        try notes(&f);
        press(&t, 50, 20, 1000);
        f = try clientFrame(&t, 400, 100);
        try notes(&f);
        press(&t, 51, 20, 1300);
        f = try clientFrame(&t, 400, 100);
        f.window.state.maximized = maximized;
        try notes(&f);
        try testing.expectEqual(@as(WindowFrame.Request, if (maximized) .unmaximize else .maximize), f.window_request.?);
    }
    // Slow: two clicks, not a double one. A third soon after the second
    // pairs with it.
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    press(&t, 50, 20, 5000);
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    press(&t, 50, 20, 6000);
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
    // Far apart: not a double click either.
    press(&t, 200, 20, 6200);
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
    // Without maximize, nothing.
    press(&t, 200, 20, 6300);
    f = try clientFrame(&t, 400, 100);
    f.window.capabilities.maximize = false;
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
}

test "the desktop's double-click time is used when it has one" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.double_click_ms = 800; // slow hands
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    press(&t, 50, 20, 1000);
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    press(&t, 50, 20, 1700);
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(.maximize, f.window_request.?);
}

test "a right click on the title bar opens the window menu where it was" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try clientFrame(&t, 400, 100);
    try notes(&f);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 80, .y = 15 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = 80, .y = 15 } });
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(WindowFrame.Request{ .window_menu = .{ .x = 80, .y = 15 } }, f.window_request.?);
    // Not without one, nor below the bar.
    t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = 80, .y = 15 } });
    f = try clientFrame(&t, 400, 100);
    f.window.capabilities.window_menu = false;
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 80, .y = 60 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = 80, .y = 60 } });
    f = try clientFrame(&t, 400, 100);
    try notes(&f);
    try testing.expectEqual(null, f.window_request);
}

test "borders resize from each edge and corner, with the matching cursor" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const E = WindowFrame.Edges;
    const want = [_]struct { f32, f32, E, Cursor }{
        .{ 1, 50, .{ .left = true }, .ew_resize },
        .{ 199, 50, .{ .right = true }, .ew_resize },
        .{ 100, 1, .{ .top = true }, .ns_resize },
        .{ 100, 99, .{ .bottom = true }, .ns_resize },
        .{ 2, 2, .{ .top = true, .left = true }, .nwse_resize },
        .{ 198, 98, .{ .bottom = true, .right = true }, .nwse_resize },
        .{ 198, 2, .{ .top = true, .right = true }, .nesw_resize },
        .{ 2, 98, .{ .bottom = true, .left = true }, .nesw_resize },
        // Corners reach further along the edges than into the window.
        .{ 1, 10, .{ .top = true, .left = true }, .nwse_resize },
    };
    for (want) |w| {
        var f = try clientFrame(&t, 200, 100);
        try resizeBorders(&f);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = w[0], .y = w[1] } });
        f = try clientFrame(&t, 200, 100);
        try resizeBorders(&f);
        try testing.expectEqual(w[3], f.cursor);
        t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = w[0], .y = w[1] } });
        f = try clientFrame(&t, 200, 100);
        try resizeBorders(&f);
        try testing.expectEqual(WindowFrame.Request{ .resize = w[2] }, f.window_request.?);
        t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = w[0], .y = w[1] } });
    }
    // Inside, nothing.
    var f = try clientFrame(&t, 200, 100);
    try resizeBorders(&f);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 100, .y = 50 } });
    f = try clientFrame(&t, 200, 100);
    try resizeBorders(&f);
    try testing.expectEqual(.default, f.cursor);
    try testing.expectEqual(null, f.window_request);
}

test "no borders when maximized, fullscreen, decorated by the system, or on tiled sides" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Case = struct { Ui.WindowFrame, f32, f32 };
    const cases = [_]Case{
        .{ .{ .decorations = .client, .state = .{ .maximized = true } }, 1, 50 },
        .{ .{ .decorations = .client, .state = .{ .fullscreen = true } }, 1, 50 },
        .{ .{ .decorations = .server }, 1, 50 },
        .{ .{ .decorations = .client, .state = .{ .tiled = .{ .left = true } } }, 1, 50 },
        .{ .{ .decorations = .client, .state = .{ .tiled = .{ .left = true, .top = true } } }, 2, 2 },
        // A fixed width has no side borders; a fixed height no top or bottom.
        .{ .{ .decorations = .client, .limits = .{ .min_width = 200, .max_width = 200 } }, 1, 50 },
        .{ .{ .decorations = .client, .limits = .{ .min_width = 200, .max_width = 200 } }, 199, 50 },
        .{ .{ .decorations = .client, .limits = .{ .min_height = 100, .max_height = 100 } }, 100, 1 },
    };
    for (cases) |c| {
        var f = try t.frame(200, 100, 1);
        f.window = c[0];
        try resizeBorders(&f);
        t.ui.addEvent(.{ .pointer_motion = .{ .x = c[1], .y = c[2] } });
        t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = c[1], .y = c[2] } });
        f = try t.frame(200, 100, 1);
        f.window = c[0];
        try resizeBorders(&f);
        try testing.expectEqual(null, f.window_request);
        t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = c[1], .y = c[2] } });
    }
    // A tiled side has none; the others keep theirs.
    var f = try t.frame(200, 100, 1);
    f.window = .{ .decorations = .client, .state = .{ .tiled = .{ .left = true } } };
    try resizeBorders(&f);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 199, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 199, .y = 50 } });
    f = try t.frame(200, 100, 1);
    f.window = .{ .decorations = .client, .state = .{ .tiled = .{ .left = true } } };
    try resizeBorders(&f);
    try testing.expectEqual(WindowFrame.Request{ .resize = .{ .right = true } }, f.window_request.?);
}

test "borders take the press from what is under them" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const button = @import("button.zig").button;
    const full: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
    var f = try clientFrame(&t, 200, 100);
    _ = try button(&f, @src(), full, "everywhere", .{});
    try resizeBorders(&f);
    t_ui.click(&t.ui, 1, 50);
    f = try clientFrame(&t, 200, 100);
    try testing.expect(!try button(&f, @src(), full, "everywhere", .{}));
    try resizeBorders(&f);
    try testing.expect(f.window_request != null);
}
