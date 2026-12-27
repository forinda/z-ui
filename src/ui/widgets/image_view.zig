// SPDX-License-Identifier: MIT

//! Image view: an image to look at closely, as an image viewer shows it
//! (GNOME's Loupe, Eye of GNOME). It starts fitted to its rect (never
//! enlarged past its pixels); the wheel zooms about the pointer, a drag
//! pans, and the keys do both: + and - zoom, 0 fits, 1 is 100 % (an
//! image pixel a screen pixel), the arrows pan. Past `grid_from` the
//! pixels are drawn as squares with a grid between them. An app's own
//! keys and menus zoom it through `Options.request`; `Result.bounds` says
//! where the image was drawn, for a checkerboard under it (#1013).
//!
//!     _ = try zui.widgets.imageView(f, @src(), rect, .{ .still = px }, .{ .label = "photo.png" });
//!
//! The zoom and the point shown are its state; a fitted view follows its
//! rect as it resizes. An animated image (`.animated`) plays as `image`'s
//! `animation` does.
//!
//! Spec: https://developer.gnome.org/hig/patterns/containers/image-views.html
// ponytail: the wheel always zooms, as image viewers' do, so an image
// view inside a scrolled page takes the page's wheel over it; zooming
// only with Ctrl (`Frame.scrolled`'s mods, #1019) if an app embeds one.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const DrawList = @import("../render/DrawList.zig");
const Rect = DrawList.Rect;
const Store = @import("../core/store.zig").Store;
const image = @import("image.zig");
const common = @import("common.zig");
const svg = @import("../media/svg.zig");

/// What an image view shows.
pub const Source = union(enum) {
    still: image.Pixels,
    animated: *const image.Animation,
    /// An SVG (#884): drawn at every zoom from its paths, sharp; its
    /// size in its own units, a pixel each.
    vector: Vector,
};

pub const Vector = struct { doc: *const svg.Document, w: f32, h: f32 };

/// How an image view is built.
pub const Options = struct {
    /// What it shows, for the semantic tree.
    label: []const u8 = "",
    /// Tells apart views built by the same call (in a loop).
    key: u64 = 0,
    /// The zoom from which pixels are drawn as squares with a grid.
    grid_from: f32 = 8,
    /// The most it zooms in.
    max_zoom: f32 = 32,
    /// A zoom the app asks for (its own keys, menus, commands), done in
    /// the frame it's given as the matching key would (#1013).
    request: ?Request = null,
};

/// What an app can ask of an image view: +, -, 0 and 1's.
pub const Request = enum { zoom_in, zoom_out, fit, actual_size };

/// What an image view did this frame.
pub const Result = struct {
    /// Screen pixels per image pixel.
    zoom: f32 = 1,
    /// Fitted to its rect (it follows the rect as it resizes).
    fitted: bool = true,
    /// Where the image was drawn this frame, cut to the view (#1013: for
    /// a checkerboard under its transparency, a selection over it); empty
    /// with nothing to show.
    bounds: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

const State = struct {
    /// 0 is fitted.
    zoom: f32 = 0,
    /// The image point at the view's centre.
    cx: f32 = 0,
    cy: f32 = 0,
    /// Where a drag began, and the centre then.
    grab: [4]f32 = .{ 0, 0, 0, 0 },
    /// The press was mapped and set `grab`: the drag is on.
    grabbed: bool = false,
    /// An animation's start and last frame time.
    start: ?i64 = null,
    last: i64 = 0,
};

/// An image view over `rect` (pixels): the image fitted, or zoomed and
/// panned as the user asks. A focus stop, an `image` node named by
/// `label` whose value is the zoom ("250%").
pub fn imageView(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, what: Source, opts: Options) (error{OutOfMemory} || Store.Error)!Result {
    const id = f.id(src, opts.key);
    const i = try f.interact(id, rect, .{ .click = true, .scroll = true, .focus = true });
    const st = try f.state(State, id);
    const px: image.Pixels = switch (what) {
        .vector => .{ .pixels = &.{}, .width = 0, .height = 0 },
        .still => |p| p,
        .animated => |anim| px: {
            if (st.start == null or f.time_ms < st.last) st.start = f.time_ms;
            st.last = f.time_ms;
            const at = anim.at(@intCast(f.time_ms - st.start.?));
            if (at.next_ms) |left| f.redrawIn(left);
            if (anim.frames.len == 0) break :px .{ .pixels = &.{}, .width = 0, .height = 0 };
            break :px .{ .pixels = anim.frames[at.index].pixels, .width = anim.width, .height = anim.height };
        },
    };
    const vector = if (what == .vector) what.vector else null;
    const empty = if (vector) |v| !(v.w > 0 and v.h > 0 and std.math.isFinite(v.w + v.h)) or !(rect.w > 0 and rect.h > 0) else px.width == 0 or px.height == 0 or px.pixels.len / px.width < px.height or !(rect.w > 0 and rect.h > 0);
    if (empty) {
        try f.describe(.{ .id = id, .role = .image, .label = opts.label, .bounds = rect });
        return .{};
    }
    const iw: f32 = if (vector) |v| v.w else @floatFromInt(px.width);
    const ih: f32 = if (vector) |v| v.h else @floatFromInt(px.height);
    const fit = @min(1, @min(rect.w / iw, rect.h / ih));
    const most = @max(fit, opts.max_zoom);
    if (st.zoom == 0) {
        st.cx = iw / 2;
        st.cy = ih / 2;
    }
    var z = if (st.zoom > 0) st.zoom else fit;
    const mid_x = rect.x + rect.w / 2;
    const mid_y = rect.y + rect.h / 2;

    // The image point under (`x`, `y`) stays there at zoom `to`.
    const zoomAt = struct {
        fn at(s: *State, from: f32, to: f32, x: f32, y: f32, mx: f32, my: f32) void {
            const qx = s.cx + (x - mx) / from;
            const qy = s.cy + (y - my) / from;
            s.cx = qx - (x - mx) / to;
            s.cy = qy - (y - my) / to;
        }
    }.at;
    if (f.targets.len == f.events.len) for (f.events, f.targets) |e, target| {
        if (target != id or e != .scroll) continue;
        const notches = if (e.scroll.steps_y != 0) e.scroll.steps_y else e.scroll.y / 40;
        const to = std.math.clamp(z * std.math.pow(f32, step, -notches), fit, most);
        // In the space it's laid out in (review of #997: a transform).
        const p = if (f.pointer) |raw| f.layoutPoint(raw) orelse continue else @TypeOf(f.pointer.?){ .x = mid_x, .y = mid_y };
        zoomAt(st, z, to, p.x, p.y, mid_x, mid_y);
        z = to;
    };
    if (i.pressed) {
        const p = f.layoutPoint(i.pressed_at);
        st.grabbed = p != null;
        if (p) |q| st.grab = .{ q.x, q.y, st.cx, st.cy };
    }
    if (!i.active) st.grabbed = false;
    if (i.active and st.grabbed) if (f.pointer) |raw| if (f.layoutPoint(raw)) |p| {
        st.cx = st.grab[2] - (p.x - st.grab[0]) / z;
        st.cy = st.grab[3] - (p.y - st.grab[1]) / z;
    };
    const pan = 48 * f.scale;
    // A zoom about the view's centre, by a key or the app's request.
    const zoom = struct {
        fn by(s: *State, zz: *f32, req: Request, fit_: f32, most_: f32, w: f32, h: f32) void {
            switch (req) {
                .zoom_in => zz.* = std.math.clamp(zz.* * step, fit_, most_),
                .zoom_out => zz.* = std.math.clamp(zz.* / step, fit_, most_),
                .fit => {
                    zz.* = fit_;
                    s.cx = w / 2;
                    s.cy = h / 2;
                },
                .actual_size => zz.* = std.math.clamp(1, fit_, most_),
            }
        }
    }.by;
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        switch (e.key.sym) {
            .equal, .kp_add => zoom(st, &z, .zoom_in, fit, most, iw, ih),
            .minus, .kp_subtract => zoom(st, &z, .zoom_out, fit, most, iw, ih),
            .@"0" => zoom(st, &z, .fit, fit, most, iw, ih),
            .@"1" => zoom(st, &z, .actual_size, fit, most, iw, ih),
            .left => st.cx -= pan / z,
            .right => st.cx += pan / z,
            .up => st.cy -= pan / z,
            .down => st.cy += pan / z,
            else => {},
        }
    };
    if (opts.request) |req| zoom(st, &z, req, fit, most, iw, ih);
    st.zoom = if (z <= fit) 0 else z;
    if (st.zoom == 0) {
        z = fit;
        st.cx = iw / 2;
        st.cy = ih / 2;
    }
    // The image never leaves the view: centred on an axis it's smaller
    // along, else its edges no further in than the view's.
    st.cx = keep(st.cx, iw, rect.w / z);
    st.cy = keep(st.cy, ih, rect.h / z);

    const to: Rect = .{ .x = mid_x - st.cx * z, .y = mid_y - st.cy * z, .w = iw * z, .h = ih * z };
    const grid = vector == null and z >= opts.grid_from;
    try f.draw(.{ .push_clip = rect });
    if (vector) |v| try v.doc.draw(to, f) else try f.draw(.{ .image = .{ .bounds = to, .pixel_width = px.width, .pixel_height = px.height, .pixels = px.pixels, .filter = if (grid) .nearest else .linear } });
    if (grid) {
        // A line between each two pixels in view.
        const line = f.theme.colors.border.fade(0.6);
        const across = linesIn(rect.x - to.x, rect.w, z, px.width);
        for (across[0]..across[1]) |k| {
            const x: f32 = @floatCast(@as(f64, to.x) + @as(f64, @floatFromInt(k)) * z);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = @round(x), .y = @max(rect.y, to.y), .w = 1, .h = @min(rect.y + rect.h, to.y + to.h) - @max(rect.y, to.y) }, .color = line } });
        }
        const down = linesIn(rect.y - to.y, rect.h, z, px.height);
        for (down[0]..down[1]) |k| {
            const y: f32 = @floatCast(@as(f64, to.y) + @as(f64, @floatFromInt(k)) * z);
            try f.draw(.{ .rect = .{ .bounds = .{ .x = @max(rect.x, to.x), .y = @round(y), .w = @min(rect.x + rect.w, to.x + to.w) - @max(rect.x, to.x), .h = 1 }, .color = line } });
        }
    }
    try f.draw(.pop_clip);
    if (i.focused) try common.focusRing(f, rect, 0);
    const percent: u32 = @intFromFloat(@min(1e6, @round(z * 100)));
    try f.describe(.{ .id = id, .role = .image, .label = opts.label, .value = try std.fmt.allocPrint(f.arena, "{d}%", .{percent}), .bounds = rect });
    const x0 = @max(rect.x, to.x);
    const y0 = @max(rect.y, to.y);
    const bounds: Rect = .{ .x = x0, .y = y0, .w = @max(0, @min(rect.x + rect.w, to.x + to.w) - x0), .h = @max(0, @min(rect.y + rect.h, to.y + to.h) - y0) };
    return .{ .zoom = z, .fitted = st.zoom == 0, .bounds = bounds };
}

/// The grid lines in view along an axis, `[from, to)`: between pixels `k - 1` and `k`
/// of `n`, for the view `from` image-space pixels (screen pixels from the
/// image's edge) wide `room`, at `z`. Whole numbers, so they count past
/// 2^24 where an `f32` stops advancing.
fn linesIn(from: f32, room: f32, z: f32, n: usize) [2]usize {
    if (n < 2) return .{ 1, 1 };
    const lo = @max(1, @floor(@as(f64, from) / z));
    const hi = @min(@as(f64, @floatFromInt(n - 1)), @ceil((@as(f64, from) + room) / z));
    if (!(lo <= hi)) return .{ 1, 1 };
    return .{ @intFromFloat(lo), @as(usize, @intFromFloat(hi)) + 1 };
}

/// A step of zoom: a wheel notch, + or -.
const step: f32 = 1.25;

/// The centre `c` along an axis the image is `size` long and the view
/// shows `room` of (image pixels): the middle when it all fits, else no
/// edge further in than the view's.
fn keep(c: f32, size: f32, room: f32) f32 {
    if (room >= size or std.math.isNan(c)) return size / 2;
    return std.math.clamp(c, room / 2, size - room / 2);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const view: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
var big: [400 * 200]u32 = @splat(0xff808080);
const photo: image.Pixels = .{ .pixels = &big, .width = 400, .height = 200 };
var tiny_px: [4 * 2]u32 = @splat(0xff808080);
const tiny: image.Pixels = .{ .pixels = &tiny_px, .width = 4, .height = 2 };

fn shown(f: *Ui.Frame, px: image.Pixels) !Result {
    return imageView(f, @src(), view, .{ .still = px }, .{ .label = "Photo" });
}

fn imageRect(f: *const Ui.Frame) @FieldType(DrawList.Command, "image") {
    return t_ui.first(f, .image).?;
}

fn wheel(ui: *Ui, x: f32, y: f32, steps: f32) void {
    ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    ui.addEvent(.{ .scroll = .{ .x = 0, .y = steps * 10, .steps_y = steps, .source = .wheel } });
}

test "#240: an image view fits its image, centred; a small one isn't enlarged; it is an image node with its zoom" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    var r = try shown(&f, photo);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 200, .h = 100 }, imageRect(&f).bounds);
    try testing.expectEqual(0.5, r.zoom);
    try testing.expect(r.fitted);
    var node: ?@import("../core/semantics.zig").Node = null;
    for (f.semantics.nodes.items) |n| if (n.role == .image) {
        node = n;
    };
    try testing.expectEqualStrings("Photo", node.?.label);
    try testing.expectEqualStrings("50%", node.?.value);
    try f.end();
    f = try t.frame(300, 200, 1);
    r = try shown(&f, tiny);
    try testing.expectEqual(Rect{ .x = 98, .y = 49, .w = 4, .h = 2 }, imageRect(&f).bounds);
    try testing.expectEqual(1, r.zoom);
}

test "#240: the wheel zooms about the pointer: the image point under it stays there" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    // Over image point (100, 50): screen (50, 25) at 0.5.
    wheel(&t.ui, 50, 25, -2); // two notches up: in
    f = try t.frame(300, 200, 1);
    const r = try shown(&f, photo);
    try f.end();
    try testing.expect(r.zoom > 0.5 and !r.fitted);
    const img = imageRect(&f).bounds;
    try testing.expectApproxEqAbs(50, img.x + 100 * r.zoom, 0.01);
    try testing.expectApproxEqAbs(25, img.y + 50 * r.zoom, 0.01);
    // Out past the fit: fitted again.
    wheel(&t.ui, 50, 25, 20);
    f = try t.frame(300, 200, 1);
    try testing.expect((try shown(&f, photo)).fitted);
    try f.end();
}

test "review of #997: a view moved by a transform zooms about the image point drawn under the pointer" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var r: Result = undefined;
    var img: Rect = undefined;
    for (0..2) |k| {
        // Image point (100, 50) is drawn at (150, 75).
        if (k == 1) wheel(&t.ui, 150, 75, -2);
        var f = try t.frame(400, 300, 1);
        try f.pushTransform(.translation(100, 50));
        r = try shown(&f, photo);
        try f.popTransform();
        try f.end();
        img = imageRect(&f).bounds;
    }
    try testing.expect(r.zoom > 0.5);
    try testing.expectApproxEqAbs(50, img.x + 100 * r.zoom, 0.01);
    try testing.expectApproxEqAbs(25, img.y + 50 * r.zoom, 0.01);
}

test "#240: a drag pans a zoomed image, kept from leaving the view; keys zoom, fit, show 100 % and pan" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    t_ui.click(&t.ui, 100, 50); // focus
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    t_ui.key(&t.ui, .@"1");
    f = try t.frame(300, 200, 1);
    var r = try shown(&f, photo);
    try f.end();
    try testing.expectEqual(1, r.zoom);
    // 100 % about the centre: image point (200, 100) at (100, 50).
    try testing.expectEqual(Rect{ .x = -100, .y = -50, .w = 400, .h = 200 }, imageRect(&f).bounds);
    // Dragged 30 right, 10 down: the image follows.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 100, .y = 50 } });
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 130, .y = 60 } });
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    try testing.expectEqual(Rect{ .x = -70, .y = -40, .w = 400, .h = 200 }, imageRect(&f).bounds);
    // Far right: its left edge stops at the view's.
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 900, .y = 60 } });
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    try testing.expectEqual(0, imageRect(&f).bounds.x);
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 900, .y = 60 } });
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    // The left arrow pans left: nothing past the edge; right goes back.
    t_ui.key(&t.ui, .right);
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    try testing.expect(imageRect(&f).bounds.x < 0);
    t_ui.key(&t.ui, .equal); // in
    f = try t.frame(300, 200, 1);
    r = try shown(&f, photo);
    try f.end();
    try testing.expect(r.zoom > 1);
    t_ui.key(&t.ui, .minus);
    t_ui.key(&t.ui, .minus);
    f = try t.frame(300, 200, 1);
    r = try shown(&f, photo);
    try f.end();
    try testing.expect(r.zoom < 1);
    t_ui.key(&t.ui, .@"0");
    f = try t.frame(300, 200, 1);
    r = try shown(&f, photo);
    try f.end();
    try testing.expect(r.fitted);
    try testing.expectEqual(0.5, r.zoom);
}

fn requested(t: *t_ui.TestUi, req: ?Request) !struct { r: Result, img: Rect } {
    var f = try t.frame(300, 200, 1);
    const r = try imageView(&f, @src(), view, .{ .still = photo }, .{ .label = "Photo", .request = req });
    const img = imageRect(&f).bounds;
    try f.end();
    return .{ .r = r, .img = img };
}

test "#1013: an app's request zooms in and out, fits and shows 100 % as the keys do, about the view's centre, once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try requested(&t, null);
    var s = try requested(&t, .zoom_in);
    try testing.expectEqual(0.5 * step, s.r.zoom);
    try testing.expect(!s.r.fitted);
    try testing.expectApproxEqAbs(100, s.img.x + s.img.w / 2, 0.01);
    try testing.expectApproxEqAbs(50, s.img.y + s.img.h / 2, 0.01);
    // Given once: the next frame keeps it.
    s = try requested(&t, null);
    try testing.expectEqual(0.5 * step, s.r.zoom);
    s = try requested(&t, .actual_size);
    try testing.expectEqual(1, s.r.zoom);
    s = try requested(&t, .zoom_out);
    try testing.expectEqual(1 / step, s.r.zoom);
    s = try requested(&t, .fit);
    try testing.expectEqual(0.5, s.r.zoom);
    try testing.expect(s.r.fitted);
    // Out past the fit: fitted.
    s = try requested(&t, .zoom_out);
    try testing.expect(s.r.fitted);
}

test "#1013: Result.bounds is where the image was drawn, cut to the view: fitted, zoomed past it, a small one" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var s = try requested(&t, null);
    try testing.expectEqual(s.img, s.r.bounds);
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 200, .h = 100 }, s.r.bounds);
    s = try requested(&t, .actual_size);
    try testing.expect(s.img.w > view.w);
    try testing.expectEqual(view, s.r.bounds);
    var f = try t.frame(300, 200, 1);
    const r = try shown(&f, tiny);
    try f.end();
    try testing.expectEqual(Rect{ .x = 98, .y = 49, .w = 4, .h = 2 }, r.bounds);
    f = try t.frame(300, 200, 1);
    const none = try shown(&f, .{ .pixels = &.{}, .width = 0, .height = 0 });
    try f.end();
    try testing.expectEqual(@as(f32, 0), none.bounds.w);
}

test "review of #997: a press that can't be mapped (a singular transform) starts no drag: held after, the image stays" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    t_ui.click(&t.ui, 100, 50); // focus
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    t_ui.key(&t.ui, .@"1");
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    t_ui.key(&t.ui, .right); // panned since the last grab
    f = try t.frame(300, 200, 1);
    _ = try shown(&f, photo);
    try f.end();
    const before = imageRect(&f).bounds;
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 100, .y = 50 } });
    f = try t.frame(300, 200, 1);
    try f.pushTransform(.scaling(0, 0));
    _ = try shown(&f, photo);
    try f.popTransform();
    try f.end();
    f = try t.frame(300, 200, 1); // still held, the pointer where it was
    _ = try shown(&f, photo);
    try f.end();
    try testing.expectEqual(before, imageRect(&f).bounds);
}

test "#240: past the grid zoom, pixels are squares (nearest) with a line between each; never past the most zoom" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    _ = try shown(&f, tiny);
    try f.end();
    try testing.expectEqual(.linear, imageRect(&f).filter);
    wheel(&t.ui, 100, 50, -40);
    f = try t.frame(300, 200, 1);
    const r = try shown(&f, tiny);
    try f.end();
    try testing.expectEqual(32, r.zoom);
    try testing.expectEqual(.nearest, imageRect(&f).filter);
    // 4 × 2 pixels at 32: 128 × 64, three lines down and one across
    // inside it.
    var lines: usize = 0;
    for (f.list.commands.items) |c| if (c == .rect and (c.rect.bounds.w == 1 or c.rect.bounds.h == 1)) {
        lines += 1;
    };
    try testing.expectEqual(4, lines);
}

test "#240: an empty image, an empty rect, too few pixels: nothing drawn, no panic" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(300, 200, 1);
    _ = try shown(&f, .{ .pixels = &.{}, .width = 0, .height = 0 });
    _ = try imageView(&f, @src(), .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .{ .still = photo }, .{});
    _ = try shown(&f, .{ .pixels = &tiny_px, .width = 400, .height = 400 });
    try testing.expectEqual(null, t_ui.first(&f, .image));
    try f.end();
}

fn played(f: *Ui.Frame, anim: *const image.Animation) !Result {
    return imageView(f, @src(), view, .{ .animated = anim }, .{});
}

test "#240: an animated image plays by the frame clock, a frame asked for when the next is due" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var a0: [1]u32 = .{0xffff0000};
    var a1: [1]u32 = .{0xff00ff00};
    var frames = [_]@import("../media/animation.zig").Frame{ .{ .pixels = &a0, .delay_ms = 100 }, .{ .pixels = &a1, .delay_ms = 300 } };
    const anim: image.Animation = .{ .width = 1, .height = 1, .frames = &frames };
    t.ui.clock_ms = 1000;
    var f = try t.frame(300, 200, 1);
    _ = try played(&f, &anim);
    try testing.expectEqual(&a0[0], &imageRect(&f).pixels[0]);
    try testing.expectEqual(100, f.redraw_in.?);
    try f.end();
    t.ui.clock_ms = 1150;
    f = try t.frame(300, 200, 1);
    _ = try played(&f, &anim);
    try testing.expectEqual(&a1[0], &imageRect(&f).pixels[0]);
    try f.end();
}

test "#240: grid lines are counted in whole numbers: a view far into an image wider than 2^24 pixels has its few lines" {
    // 40,000,000 pixels wide at 32: the view's 200 px start 19,999,996
    // pixels in, where an f32 counter no longer steps.
    const r = linesIn(19_999_996 * 32, 200, 32, 40_000_000);
    try testing.expectEqual([2]usize{ 19_999_996, 19_999_996 + 8 }, r);
    // The edges: never line 0 nor past the last pixel; none for one pixel.
    try testing.expectEqual([2]usize{ 1, 4 }, linesIn(-50, 500, 32, 4));
    try testing.expectEqual([2]usize{ 1, 1 }, linesIn(0, 100, 32, 1));
    // No number: within the image's lines all the same.
    try testing.expect(linesIn(std.math.nan(f32), 100, 32, 10)[1] <= 10);
}
