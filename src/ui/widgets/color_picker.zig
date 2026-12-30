// SPDX-License-Identifier: MIT

//! Color picker: an HSV area, a hue strip, an opacity strip, a hex
//! field and swatches, inline (`colorPicker`) or in a popup under a
//! button showing the color (`colorButton`).
//!
//!     if ((try zui.widgets.colorPicker(f, @src(), rect, &app.ink, .{ .alpha = true })).changed) redraw();
//!     _ = try zui.widgets.colorButton(f, @src(), rect, &app.accent, .{ .label = "Accent" });
//!
//! The area picks saturation (left to right) and value (top to bottom)
//! for the hue the strip below it picks, as GTK's and Qt's pickers do.
//! For keys and screen readers the area is two sliders, Saturation and
//! Brightness, with one Tab stop (React Aria's ColorArea): Left and
//! Right move saturation and put the focus on it, Up, Down and Page
//! Up/Down brightness, Home and End saturation's ends. The hue strip is
//! a slider from 0 to 359 whose arrows wrap; the opacity strip one in
//! percent. The field takes `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`,
//! `rgb()` and `rgba()` (`parse`) on Enter or when left; text that is no
//! color is marked invalid (a 2 px edge and the alert icon) and changes
//! nothing, until the area, a strip or a swatch sets the color.
//! Swatches are a radio group, one Tab stop, the arrows choose; each
//! named by its `Swatch.name`, else its hex.
//!
//! Where the desktop's Screenshot portal can pick colors
//! (`Frame.canPickColor`), an eyedropper button after the field asks it
//! (`Frame.pickColor`): the desktop's own picker takes the pointer, and
//! the color picked comes in a later frame and is set (opacity kept);
//! cancelled or failed, nothing changes. A color button's pick lands
//! though its popup closed meanwhile.
//!
//! A color button's popup is a dialog: Tab and Shift+Tab stay inside it
//! and wrap. Escape closes it and puts back the color it opened with; a
//! press outside closes it keeping the changes. The focus goes back to
//! the button unless the press put it on another control. The button's
//! color is its description for screen readers.
//!
//! The picker keeps hue, saturation and value in widget state, and
//! takes them anew from the color only when the app changed it: a gray
//! has no hue, so dragging to the area's left edge (or its bottom) and
//! back keeps the hue the strip shows. Edits of one frame go in the
//! order their events came: the last wins.
//!
//! The strips are gradients. The area is a small image of exact samples
//! (64 each way) scaled up: a white-to-hue gradient darkened by a black
//! one can't be exact, as the renderer blends in linear light and
//! HSV is defined on sRGB's encoded values.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/slider/,
//! https://www.w3.org/WAI/ARIA/apg/patterns/radio/,
//! https://en.wikipedia.org/wiki/HSL_and_HSV,
//! https://www.w3.org/TR/css-color-4/#hex-notation
// ponytail: the area is 64 × 64 exact samples scaled up, blended in
// linear light between them: within 3 levels of the exact color; more
// samples (or a cached full-size image) if that ever shows.
// ponytail: no OKLCH or HSL fields; swatches are the app's, not edited
// or kept here.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Interaction = @import("../core/input.zig").Interaction;
const layout = @import("../core/layout.zig");
const color_mod = @import("../render/color.zig");
const Color = color_mod.Color;
const Hsv = color_mod.Hsv;
const path = @import("../render/path.zig");
const common = @import("common.zig");
const text_input = @import("text_input.zig");
const popup = @import("popup.zig");
const icon = @import("icon.zig");
const lucide = @import("../icons/lucide.zig");
const button_mod = @import("button.zig");
const tooltip = @import("tooltip.zig");

/// The invalid field's alert icon, logical pixels (a field's error's).
const alert_size = 14;

/// How a color picker or color button is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart pickers built by the same call (in a loop).
    key: u64 = 0,
    /// What the color is for ("Accent"), for the semantic tree.
    label: []const u8 = "",
    /// Shows an opacity strip and keeps the color's alpha; without it
    /// the color the picker writes is opaque.
    alpha: bool = false,
    /// Colors offered as one click each, in a row under the field (as
    /// many as fit).
    swatches: []const Swatch = &.{},
    /// Shown, but takes no pointer, keys or focus.
    disabled: bool = false,
};

/// A color offered as a swatch, and its name for screen readers ("Red");
/// unnamed, its hex.
pub const Swatch = struct {
    color: Color,
    name: []const u8 = "",
};

/// What happened to a picker this frame.
pub const Result = struct {
    /// The color changed (written to the caller's value).
    changed: bool = false,
    /// The picker's id (a color button's: the button's).
    id: Id = .none,
};

/// Widget state: the color as HSV, and the color it last made (or was
/// given), to tell the app's changes from its own.
const State = struct {
    hsv: Hsv = .{},
    last: ?Color = null,
    /// The field's text, while it is the user's (being typed, or kept
    /// because it is no color); else the color formatted.
    buf: [max_len]u8 = undefined,
    len: usize = 0,
    editing: bool = false,
    /// The area's slider the keys last moved: brightness, else
    /// saturation. Its region is the area's Tab stop.
    brightness: bool = false,
    /// The eyedropper's pick on its way (`Frame.pickColor`'s id); 0 for
    /// none.
    pick: u32 = 0,
};

/// A color button's state.
const ButtonState = struct {
    open: bool = false,
    /// The color when it opened: Escape puts it back.
    start: Color = .transparent,
    /// Its picker's eyedropper pick on its way, kept here so it lands
    /// with the popup closed; 0 for none.
    pick: u32 = 0,
};

/// Where a picker's parts go in its rect (pixels).
const Parts = struct {
    area: Rect,
    hue: Rect,
    alpha: ?Rect,
    preview: Rect,
    field: Rect,
    /// The eyedropper, when the portal can pick.
    eye: ?Rect,
    /// The first swatch; the rest follow to its right, `step` apart.
    swatch: Rect,
    step: f32,
    /// How many swatches fit.
    swatches: usize,
};

fn parts(f: *Ui.Frame, rect: Rect, opts: Options, eyedropper: bool) error{OutOfMemory}!Parts {
    const m = metrics(f);
    // A column: the area takes what the rows leave.
    var l: layout.Layout = .init(f.arena);
    const col = try l.node(.none, .{ .dir = .column, .width = .grow, .height = .grow, .gap = m.gap });
    const area = try l.node(col, .{ .width = .grow, .height = .grow });
    const strip: layout.Style = .{ .width = .grow, .height = .fixed(m.strip) };
    const hue = try l.node(col, strip);
    const alpha = if (opts.alpha) try l.node(col, strip) else null;
    const row = try l.node(col, .{ .width = .grow, .height = .fixed(m.ch), .gap = m.gap });
    const preview = try l.node(row, .{ .width = .fixed(m.ch), .height = .fixed(m.ch) });
    const field = try l.node(row, .{ .width = .grow, .height = .fixed(m.ch) });
    const eye = if (eyedropper) try l.node(row, .{ .width = .fixed(m.ch), .height = .fixed(m.ch) }) else null;
    const swatches = if (opts.swatches.len > 0) try l.node(col, strip) else null;
    l.solve(rect);
    const step = m.strip + @round(f.theme.spacing.xs * f.scale);
    const sw = if (swatches) |n| l.rect(n) else Rect{ .x = rect.x, .y = rect.y + rect.h, .w = 0, .h = 0 };
    const fit = if (swatches == null) 0 else @min(opts.swatches.len, @as(usize, @intFromFloat(@max(0, @floor((sw.w + step - m.strip) / step)))));
    return .{
        .area = l.rect(area),
        .hue = l.rect(hue),
        .alpha = if (alpha) |n| l.rect(n) else null,
        .preview = l.rect(preview),
        .field = l.rect(field),
        .eye = if (eye) |n| l.rect(n) else null,
        .swatch = .{ .x = sw.x, .y = sw.y, .w = m.strip, .h = m.strip },
        .step = step,
        .swatches = fit,
    };
}

/// The gap between rows, a row's height and a strip's (pixels).
fn metrics(f: *const Ui.Frame) struct { gap: f32, ch: f32, strip: f32 } {
    const ch = common.controlHeight(f);
    return .{ .gap = @round(f.theme.spacing.sm * f.scale), .ch = ch, .strip = @round(ch * 0.75) };
}

/// The size a picker wants, for layout: 240 logical pixels wide, an
/// area 150 high and its rows below.
pub fn content(f: *Ui.Frame, opts: Options) error{OutOfMemory}!layout.Content {
    return common.fixedContent(f, 240 * f.scale, height(f, opts));
}

/// A picker's height (pixels) with an area 150 logical pixels high.
fn height(f: *const Ui.Frame, opts: Options) f32 {
    const m = metrics(f);
    var h = @round(150 * f.scale) + (m.gap + m.strip) + (m.gap + m.ch);
    if (opts.alpha) h += m.gap + m.strip;
    if (opts.swatches.len > 0) h += m.gap + m.strip;
    return h;
}

/// An inline color picker over `rect` (pixels) editing `value`.
pub fn colorPicker(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, value: *Color, opts: Options) !Result {
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    return .{ .changed = try body(f, id, rect, value, opts, false, &st.pick), .id = id };
}

/// A button over `rect` (pixels) showing `value`; a click, Space or
/// Enter opens a picker in a popup under it (the area focused), Escape
/// or a press outside closes it and gives the focus back.
pub fn colorButton(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, value: *Color, opts: Options) !Result {
    try f.pushStyle(opts.style);
    defer f.pop();
    const id = f.id(src, opts.key);
    const st = try f.state(ButtonState, id);
    const i: Interaction = if (opts.disabled) .{} else try f.interact(id, rect, .{ .click = true, .focus = true });
    const pid: Id = .of(id, @src(), 0);
    if (opts.disabled) st.open = false else if (common.activated(f, id, i)) {
        st.open = !st.open;
        if (st.open) {
            st.start = value.*;
            f.focus(satId(pid)); // the picker's state starts anew: saturation first
        }
    }
    const name = nameOf(opts);
    const node = f.semantics.nodes.items.len;
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .button, .label = name, .bounds = rect, .disabled = opts.disabled, .has_popup = true });
    const c = f.theme.colors;
    const radius = f.theme.radii.md * f.scale;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = if (opts.disabled) c.control else try common.hoverFill(f, id, i), .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = rect, .color = c.border, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
    const pad = @round(f.theme.spacing.xs * f.scale) + @max(1, @round(f.scale));
    try swatchFace(f, .{ .x = rect.x + pad, .y = rect.y + pad, .w = @max(0, rect.w - 2 * pad), .h = @max(0, rect.h - 2 * pad) }, value.*, @max(0, radius - pad));
    if (i.focused) try common.focusRing(f, rect, radius);

    var changed = false;
    // The popup closed with a pick on its way (the desktop's picker took
    // the pointer): the answer lands on the value and opens it again, as
    // it was (Escape still puts back the color it first opened with), the
    // focus on the eyedropper. Disabled, it's dropped.
    if (opts.disabled) st.pick = 0;
    if (!st.open and st.pick != 0) {
        const got = takePick(f, &st.pick, value.*, opts);
        if (got) |picked| if (!std.meta.eql(picked, value.*)) {
            value.* = picked;
            changed = true;
        };
        if (st.pick == 0) {
            st.open = true;
            f.focus(eyeId(pid));
        }
    }
    const was_open = st.open;
    try f.pushId(id);
    const w = 240 * f.scale;
    const inner_h = height(f, opts);

    const pad2 = 2 * @round(f.theme.spacing.sm * f.scale);
    if (try popup.beginPopup(f, @src(), &st.open, rect, w + pad2, inner_h + pad2, .{ .role = .dialog, .label = name })) |pop| {
        const inner = pop.rect;
        // A dialog: Tab and Shift+Tab stay inside and wrap.
        _ = try f.interact(.of(pid, @src(), 0), common.grow(inner, pad2 / 2), .{ .block = true, .trap = true });
        if (try body(f, pid, inner, value, opts, true, &st.pick)) changed = true;
        try pop.end();
    }
    f.popId();
    if (was_open and !st.open) {
        // Escape cancels: the color it opened with. A press outside
        // keeps the changes.
        if (escaped(f) and !std.meta.eql(value.*, st.start)) {
            value.* = st.start;
            changed = true;
        }
        // The focus back, unless a press outside put it on another
        // control.
        const now = f.input.?.focused;
        if (!opts.disabled and (now == .none or holds(f, pid, now, opts))) f.focus(id);
    }
    const n = &f.semantics.nodes.items[node];
    n.state.expanded = st.open;
    // Its color, for screen readers: the button's description.
    var hex: [9]u8 = undefined;
    n.description = try f.arena.dupe(u8, format(&hex, value.*));
    return .{ .changed = changed, .id = id };
}

/// The area's two sliders: saturation and brightness.
fn satId(pid: Id) Id {
    return .of(pid, @src(), 0);
}

fn briId(pid: Id) Id {
    return .of(pid, @src(), 0);
}

/// The field's id: built under `pid`'s scope from `fieldSrc`.
fn fieldId(pid: Id) Id {
    return .of(pid, fieldSrc(), 0);
}

/// The field's source location: one, so its id is known before it's
/// built.
fn fieldSrc() std.builtin.SourceLocation {
    return @src();
}

/// The eyedropper's name, and its tooltip.
const eye_label = "Pick Color From Screen";

/// The eyedropper's id: built under `pid`'s scope from `eyeSrc`.
fn eyeId(pid: Id) Id {
    return .of(pid, eyeSrc(), 0);
}

fn eyeSrc() std.builtin.SourceLocation {
    return @src();
}

/// The color the portal picked for `pending`, answered this frame
/// (`Frame.picked_colors`): opaque, or with `value`'s opacity when the
/// picker has an opacity strip. Cancelled or failed: none. Either way the
/// pick is over (`pending` 0).
fn takePick(f: *const Ui.Frame, pending: *u32, value: Color, opts: Options) ?Color {
    if (pending.* == 0) return null;
    for (f.picked_colors) |p| if (p.id == pending.*) {
        pending.* = 0;
        if (p.result != .picked) return null;
        var c = p.color;
        c.a = if (opts.alpha) value.a else 255;
        return c;
    };
    return null;
}

/// What the picker is for: its label, else "Color".
fn nameOf(opts: Options) []const u8 {
    return if (opts.label.len > 0) opts.label else "Color";
}

/// Whether Escape was pressed this frame.
fn escaped(f: *const Ui.Frame) bool {
    for (f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .escape) return true;
    return false;
}

/// Whether `id` is one of picker `pid`'s parts.
fn holds(f: *const Ui.Frame, pid: Id, id: Id, opts: Options) bool {
    _ = f;
    if (id == satId(pid) or id == briId(pid) or id == hueId(pid) or id == alphaId(pid) or id == fieldId(pid) or id == eyeId(pid)) return true;
    for (0..opts.swatches.len) |k| if (id == swatchId(swatchesId(pid), k)) return true;
    return false;
}

fn hueId(pid: Id) Id {
    return .of(pid, @src(), 0);
}

fn alphaId(pid: Id) Id {
    return .of(pid, @src(), 0);
}

/// Swatch `k` of group `gid`: one call site, so every loop gets the
/// same id.
fn swatchId(gid: Id, k: usize) Id {
    return .of(gid, @src(), k);
}

fn swatchesId(pid: Id) Id {
    return .of(pid, @src(), 0);
}

/// Takes the color as HSV again when the app changed it; a gray keeps
/// the hue shown, black the saturation too.
fn sync(st: *State, c: Color) void {
    if (st.last) |l| if (std.meta.eql(l, c)) return;
    const n = c.toHsv();
    if (st.last == null) {
        st.hsv = n;
    } else {
        if (n.v > 0) st.hsv.s = n.s;
        if (n.s > 0 and n.v > 0) st.hsv.h = n.h;
        st.hsv.v = n.v;
    }
    st.last = c;
    st.editing = false;
}

/// A value set at event index `at` (`f.events.len`: by a screen reader,
/// after the events).
fn Edit(comptime T: type) type {
    return struct { v: T, at: usize };
}

/// The picker `pid` over `rect`: true when it changed `value`.
/// `in_popup`: the dialog around it has the name.
fn body(f: *Ui.Frame, pid: Id, rect: Rect, value: *Color, opts: Options, in_popup: bool, pending: *u32) !bool {
    const st = try f.state(State, pid);
    sync(st, value.*);
    const p = try parts(f, rect, opts, try f.canPickColor());
    // The eyedropper gone (the portal with it) while it had the focus:
    // the field takes it, inside the picker still.
    if (p.eye == null and f.input.?.focused == eyeId(pid)) f.focus(fieldId(pid));
    // Disabled: drawn dimmed, as a group at half opacity.
    const dim: ?common.Fade = if (opts.disabled) try common.beginFade(f, rect, 0.5) else null;
    const before = value.*;
    var hsv = st.hsv;
    var a: u8 = if (opts.alpha) value.a else 255;
    // The eyedropper's color, picked before this frame's events and
    // edits: they come after it, from it. Disabled, a pick is dropped.
    if (opts.disabled) pending.* = 0;
    const eyed = takePick(f, pending, value.*, opts);
    if (eyed) |c| {
        const n = c.toHsv();
        if (n.v > 0) hsv.s = n.s;
        if (n.s > 0 and n.v > 0) hsv.h = n.h;
        hsv.v = n.v;
        a = c.a;
    }

    try f.beginNode(.{ .id = pid, .role = .group, .label = if (in_popup) "" else nameOf(opts), .bounds = rect, .disabled = opts.disabled });
    // Each part has its say, in the order they're built: area, hue,
    // opacity; the field and the swatches set the whole color. The
    // area is two sliders with one region: the one the keys last moved
    // (React Aria's ColorArea); it takes the focus they move to.
    const sid = satId(pid);
    const bid = briId(pid);
    const aid = if (st.brightness) bid else sid;
    const ai: Interaction = if (opts.disabled) .{} else f.interaction(aid);
    const sv = if (opts.disabled) null else areaEdit(f, aid, ai, p.area, hsv, sid, bid);
    if (sv) |e| if (e.brightness) |want| if (want != st.brightness) {
        st.brightness = want;
        if (ai.focused) f.focus(if (want) bid else sid);
    };
    _ = try route(f, if (st.brightness) bid else sid, p.area, opts.disabled);
    const hid = hueId(pid);
    const hi = try route(f, hid, p.hue, opts.disabled);
    const hue = if (opts.disabled) null else stripEdit(f, hid, hi, p.hue, hsv.h, 0, 359, true);
    const lid = alphaId(pid);
    const li = if (p.alpha) |r| try route(f, lid, r, opts.disabled) else Interaction{};
    const pct = @round(@as(f32, @floatFromInt(a)) / 2.55);
    const alpha = if (opts.disabled or p.alpha == null) null else stripEdit(f, lid, li, p.alpha.?, pct, 0, 100, false);
    // Described in the order they're shown, values filled in once the
    // field and swatches have had their say.
    const sat_node = try sliderNode(f, opts, sid, "Saturation", p.area);
    const bri_node = try sliderNode(f, opts, bid, "Brightness", p.area);
    const hue_node = try sliderNode(f, opts, hid, "Hue", p.hue);
    const alpha_node = if (p.alpha) |ar| try sliderNode(f, opts, lid, "Opacity", ar) else 0;
    if (sv) |e| {
        hsv.s = e.v[0];
        hsv.v = e.v[1];
    }
    if (hue) |e| hsv.h = e.v;
    if (alpha) |e| a = @intFromFloat(@round(e.v * 2.55));

    // The field, showing the color as it is so far.
    var hex: [9]u8 = undefined;
    if (!st.editing) setText(st, format(&hex, Color.fromHsv(hsv, a)));
    try f.pushId(pid);
    const tid = fieldId(pid);
    const fi = f.interaction(tid);
    var text: std.ArrayList(u8) = .initBuffer(&st.buf);
    text.items.len = st.len;
    const r = try text_input.textInput(f, comptime fieldSrc(), p.field, std.mem.Allocator.failing, &text, .{ .label = "Hex", .max_len = max_len, .disabled = opts.disabled, .trailing = alert_size + 4 });
    st.len = text.items.len;
    f.popId();
    if (r.changed) st.editing = true;
    // The eyedropper, after the field: a button asking the desktop's
    // picker (the Screenshot portal), its name the tooltip too; its
    // description the color (set below, as drawn), busy while a pick is
    // on its way.
    if (p.eye) |er| {
        try f.pushId(pid);
        if (try button_mod.iconButton(f, comptime eyeSrc(), er, lucide.pipette, eye_label, .{ .disabled = opts.disabled })) {
            pending.* = f.pickColor() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoPortal => 0,
            };
        }
        try tooltip.tooltip(f, @src(), er, eye_label, .{ .widget = if (opts.disabled) .none else eyeId(pid) });
        f.popId();
    }
    // Enter, or leaving the field: its color, if it is one.
    var whole: ?Edit(Color) = null;
    if (st.editing and (r.submitted or !fi.focused or !f.interaction(tid).focused)) {
        if (parse(st.buf[0..st.len])) |c| {
            whole = .{ .v = c, .at = if (r.submitted) enterAt(f, tid, fi) else 0 };
            st.editing = false;
        }
    }

    // Swatches: a radio group, the one matching the color checked.
    const gid = swatchesId(pid);
    var picked: ?Edit(Color) = null;
    if (p.swatches > 0) {
        try f.beginFocusGroup(gid, .{ .role = .radio_group, .label = "Swatches" });
        for (opts.swatches[0..p.swatches], 0..) |sw, k| {
            const c = sw.color;
            const id = swatchId(gid, k);

            const i = try route(f, id, swatchRect(p, k), opts.disabled);
            if (opts.disabled) continue;
            if (common.toggled(f, id, i)) picked = .{ .v = c, .at = lastEventFor(f, id, i) };
            if (f.focusMovedTo(id)) picked = .{ .v = c, .at = f.events.len -| 1 };
        }
    }
    if (picked) |e| if (whole == null or e.at >= whole.?.at) {
        whole = e;
    };

    // The last word: the latest whole color, then the parts set after it.
    if (whole) |w| {
        const n = w.v.toHsv();
        if (n.v > 0) hsv.s = n.s;
        if (n.s > 0 and n.v > 0) hsv.h = n.h;
        hsv.v = n.v;
        if (opts.alpha) a = w.v.a;
        if (sv) |e| if (e.at > w.at) {
            hsv.s = e.v[0];
            hsv.v = e.v[1];
        };
        if (hue) |e| if (e.at > w.at) {
            hsv.h = e.v;
        };
        if (alpha) |e| if (e.at > w.at) {
            a = @intFromFloat(@round(e.v * 2.55));
        };
    }
    // A color set by the area, a strip or a swatch replaces what's
    // typed: stale text, invalid or not, goes.
    if (sv != null or hue != null or alpha != null or picked != null or eyed != null) st.editing = false;
    const invalid = st.editing and parse(st.buf[0..st.len]) == null;
    for (f.semantics.nodes.items) |*n| if (n.id == tid) {
        n.state.invalid = invalid;
    };
    const out = Color.fromHsv(hsv, a);
    st.hsv = hsv;
    if (!std.meta.eql(out, value.*)) value.* = out;
    st.last = value.*;
    if (!st.editing) setText(st, format(&hex, out));

    // Drawn, and described, as they now are.
    const c = f.theme.colors;
    try drawArea(f, p.area, hsv);
    const tx = p.area.x + hsv.s * p.area.w;
    const ty = p.area.y + (1 - hsv.v) * p.area.h;
    const kr = @round(7 * f.scale);
    const ai_now = if (opts.disabled) Interaction{} else f.interaction(if (st.brightness) bid else sid);
    try thumb(f, .{ .x = tx - kr, .y = ty - kr, .w = 2 * kr, .h = 2 * kr }, Color.fromHsv(hsv, 255), kr, ai_now);
    const both = try std.fmt.allocPrint(f.arena, "saturation {d:.0}%, brightness {d:.0}%", .{ hsv.s * 100, hsv.v * 100 });
    try setNode(f, sat_node, both, .{ .min = 0, .max = 100, .value = @round(hsv.s * 100), .step = 1 });
    try setNode(f, bri_node, both, .{ .min = 0, .max = 100, .value = @round(hsv.v * 100), .step = 1 });
    try drawHue(f, p.hue);
    try stripThumb(f, p.hue, hsv.h / 359, Color.fromHsv(.{ .h = hsv.h, .s = 1, .v = 1 }, 255), hi);
    try setNode(f, hue_node, try std.fmt.allocPrint(f.arena, "{d:.0} degrees", .{hsv.h}), .{ .min = 0, .max = 359, .value = @round(hsv.h), .step = 1 });
    if (p.alpha) |ar| {
        const pc = @round(@as(f32, @floatFromInt(a)) / 2.55);
        try checker(f, ar);
        const opaque_c = Color.fromHsv(hsv, 255);
        const stops = try f.arena.dupe(path.Stop, &.{ .{ .offset = 0, .color = opaque_c.fade(0) }, .{ .offset = 1, .color = opaque_c } });
        try fillRect(f, ar, .{ .linear = .{ .from = .{ .x = ar.x, .y = 0 }, .to = .{ .x = ar.x + ar.w, .y = 0 }, .gradient = .{ .stops = stops } } });
        try f.draw(.{ .border = .{ .bounds = ar, .color = c.border, .width = @max(1, @round(f.scale)) } });
        try stripThumb(f, ar, pc / 100, out, li);
        try setNode(f, alpha_node, try std.fmt.allocPrint(f.arena, "{d:.0}%", .{pc}), .{ .min = 0, .max = 100, .value = pc, .step = 1 });
    }
    try swatchFace(f, p.preview, out, f.theme.radii.md * f.scale);
    if (p.eye != null) for (f.semantics.nodes.items) |*n| if (n.id == eyeId(pid)) {
        // The color a pick set, heard on the focused eyedropper (its
        // description changing), and the tooltip's text not repeated.
        n.description = try f.arena.dupe(u8, format(&hex, out));
        n.state.busy = pending.* != 0;
    };
    if (invalid) {
        // Not by colour alone: a 2 px edge and the alert icon, as a
        // field's error shows.
        const w2 = @round(2 * f.scale);
        try f.draw(.{ .border = .{ .bounds = p.field, .color = c.invalid, .width = w2, .radius = .all(f.theme.radii.md * f.scale) } });
        const sz = alert_size * f.scale;
        const ic: Rect = .{ .x = p.field.x + p.field.w - sz - @round(f.theme.spacing.sm * f.scale), .y = @round(p.field.y + (p.field.h - sz) / 2), .w = sz, .h = sz };
        try icon.icon(f, ic, lucide.circle_alert, .{ .size = alert_size, .weight = 1.5, .color = c.invalid });
    }
    if (p.swatches > 0) {
        for (opts.swatches[0..p.swatches], 0..) |sw, k| {
            const sc = sw.color;
            const id = swatchId(gid, k);
            const chosen = std.meta.eql(sc, out);
            if (chosen and !opts.disabled) f.focusGroupCurrent(id);
            var buf: [9]u8 = undefined;
            const r2 = swatchRect(p, k);
            const sname = if (sw.name.len > 0) sw.name else try f.arena.dupe(u8, format(&buf, sc));
            try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .radio, .label = sname, .bounds = r2, .disabled = opts.disabled, .checked = chosen });
            try swatchFace(f, r2, sc, f.theme.radii.sm * f.scale);
            if (chosen) {
                // The thumbs' two tones: seen on any swatch.
                const w = @max(1, @round(f.scale));
                const rr = f.theme.radii.sm * f.scale;
                try f.draw(.{ .border = .{ .bounds = r2, .color = c.text, .width = 2 * w, .radius = .all(rr) } });
                try f.draw(.{ .border = .{ .bounds = common.grow(r2, -2 * w), .color = c.surface, .width = w, .radius = .all(@max(0, rr - 2 * w)) } });
            }
            if (!opts.disabled and f.interaction(id).focused) try common.focusRing(f, r2, f.theme.radii.sm * f.scale);
        }
        f.endFocusGroup();
    }
    f.endNode();
    if (dim) |d| try d.end();
    return !std.meta.eql(before, value.*);
}

/// Describes a slider part; its value comes later (`setNode`). Its
/// node's index.
fn sliderNode(f: *Ui.Frame, opts: Options, id: Id, name: []const u8, r: Rect) error{OutOfMemory}!usize {
    const k = f.semantics.nodes.items.len;
    try f.describe(.{ .id = if (opts.disabled) .none else id, .role = .slider, .label = name, .bounds = r, .disabled = opts.disabled });
    return k;
}

fn setNode(f: *Ui.Frame, k: usize, value: []const u8, range: @import("../core/semantics.zig").Range) error{OutOfMemory}!void {
    const n = &f.semantics.nodes.items[k];
    n.value = value;
    n.range = range;
}

fn route(f: *Ui.Frame, id: Id, r: Rect, disabled: bool) error{OutOfMemory}!Interaction {
    if (disabled) return .{};
    return f.interact(id, r, .{ .click = true, .focus = true });
}

fn swatchRect(p: Parts, k: usize) Rect {
    var r = p.swatch;
    r.x += p.step * @as(f32, @floatFromInt(k));
    return r;
}

fn setText(st: *State, s: []const u8) void {
    @memcpy(st.buf[0..s.len], s);
    st.len = s.len;
}

/// The index of the last pointer event, while `i` is pressed or held:
/// when a drag's value was set.
fn lastPointer(f: *const Ui.Frame) usize {
    var at: usize = 0;
    for (f.events, 0..) |e, n| switch (e) {
        .pointer_motion, .pointer_button => at = n,
        else => {},
    };
    return at;
}

/// The index of the event that pressed `id` (a click's release, or
/// Space), the last one.
fn lastEventFor(f: *const Ui.Frame, id: Id, i: Interaction) usize {
    var at: usize = lastPointer(f);
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and e.key.sym == .space and common.sentTo(f, n, id, i)) {
        at = n;
    };
    return at;
}

/// The index of the last Enter sent to the field `tid`.
fn enterAt(f: *const Ui.Frame, tid: Id, i: Interaction) usize {
    var at: usize = 0;
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and e.key.sym == .enter and common.sentTo(f, n, tid, i)) {
        at = n;
    };
    return at;
}

/// The area's saturation and value after the pointer, keys and a screen
/// reader; null when none touched it.
/// What the area's keys, pointer and a screen reader did: saturation
/// and value, when, and which slider the last key moved (`brightness`:
/// null for none).
const AreaEdit = struct { v: [2]f32, at: usize, brightness: ?bool = null };

fn areaEdit(f: *const Ui.Frame, id: Id, i: Interaction, r: Rect, hsv: Hsv, sat: Id, bri: Id) ?AreaEdit {
    var s = hsv.s;
    var v = hsv.v;
    var at: ?usize = null;
    // In the space it's laid out in (review of #997: a transform).
    var pt: ?[2]f32 = if (i.pressed) if (f.layoutPoint(i.pressed_at)) |q| .{ q.x, q.y } else null else null;
    if (i.active) if (f.pointer) |raw| if (f.layoutPoint(raw)) |q| {
        pt = .{ q.x, q.y };
    };
    if (pt) |q| {
        s = if (r.w > 0) std.math.clamp((q[0] - r.x) / r.w, 0, 1) else 0;
        v = if (r.h > 0) 1 - std.math.clamp((q[1] - r.y) / r.h, 0, 1) else 0;
        at = lastPointer(f);
    }
    var part: ?bool = null;
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        switch (e.key.sym) {
            .right => s = onStep(s + 0.01),
            .left => s = onStep(s - 0.01),
            .up => v = onStep(v + 0.01),
            .down => v = onStep(v - 0.01),
            .page_up => v = onStep(v + 0.1),
            .page_down => v = onStep(v - 0.1),
            .home => s = 0,
            .end => s = 1,
            else => continue,
        }
        part = switch (e.key.sym) {
            .up, .down, .page_up, .page_down => true,
            else => false,
        };
        at = n;
    };
    if (f.requestedValue(sat)) |want| {
        s = @floatCast(std.math.clamp(want / 100, 0, 1));
        at = f.events.len;
    }
    if (f.requestedValue(bri)) |want| {
        v = @floatCast(std.math.clamp(want / 100, 0, 1));
        at = f.events.len;
    }
    return if (at) |n| .{ .v = .{ s, v }, .at = n, .brightness = part } else null;
}

/// A hundredth, clamped to 0..1 and put on a whole percent.
fn onStep(x: f32) f32 {
    return std.math.clamp(@round(x * 100) / 100, 0, 1);
}

/// A strip's value (`lo`..`hi`, whole steps of 1) after the pointer,
/// keys and a screen reader; `wrap`: arrows and pages go round (hue).
fn stripEdit(f: *const Ui.Frame, id: Id, i: Interaction, r: Rect, now: f32, lo: f32, hi: f32, wrap: bool) ?Edit(f32) {
    var v = now;
    var at: ?usize = null;
    var px: ?f32 = if (i.pressed) if (f.layoutPoint(i.pressed_at)) |q| q.x else null else null;
    if (i.active) if (f.pointer) |raw| if (f.layoutPoint(raw)) |q| {
        px = q.x;
    };
    if (px) |x| {
        const t = if (r.w > 0) std.math.clamp((x - r.x) / r.w, 0, 1) else 0;
        v = lo + t * (hi - lo);
        at = lastPointer(f);
    }
    const span = hi - lo + 1;
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and common.sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        const by: f32 = switch (e.key.sym) {
            .right, .up => 1,
            .left, .down => -1,
            .page_up => 10,
            .page_down => -10,
            .home => {
                v = lo;
                at = n;
                continue;
            },
            .end => {
                v = hi;
                at = n;
                continue;
            },
            else => continue,
        };
        const next = @round(v) + by;
        v = if (wrap) lo + @mod(next - lo, span) else std.math.clamp(next, lo, hi);
        at = n;
    };
    if (f.requestedValue(id)) |want| {
        v = @floatCast(std.math.clamp(want, lo, hi));
        at = f.events.len;
    }
    return if (at) |n| .{ .v = v, .at = n } else null;
}

/// `r` filled with `paint`, as a path (gradients).
fn fillRect(f: *Ui.Frame, r: Rect, paint: path.Paint) error{OutOfMemory}!void {
    const seg = try f.arena.dupe(path.Segment, &.{
        .{ .move = .{ .x = r.x, .y = r.y } },
        .{ .line = .{ .x = r.x + r.w, .y = r.y } },
        .{ .line = .{ .x = r.x + r.w, .y = r.y + r.h } },
        .{ .line = .{ .x = r.x, .y = r.y + r.h } },
        .close,
    });
    try f.draw(.{ .path = .{ .segments = seg, .paint = paint } });
}

/// Samples of the area each way: an image this size, worked out per
/// frame in the arena (16 KiB) and scaled up, blended in linear light
/// between samples.
const area_samples = 64;

/// The area for hue `hsv.h`: saturation along, value down, each sample
/// the exact color at its center.
fn drawArea(f: *Ui.Frame, r: Rect, hsv: Hsv) error{OutOfMemory}!void {
    const n = area_samples;
    const px = try f.arena.alloc(u32, n * n);
    for (0..n) |y| for (0..n) |x| {
        const c = Color.fromHsv(.{
            .h = hsv.h,
            .s = (@as(f32, @floatFromInt(x)) + 0.5) / n,
            .v = 1 - (@as(f32, @floatFromInt(y)) + 0.5) / n,
        }, 255);
        px[y * n + x] = 0xff000000 | @as(u32, c.r) << 16 | @as(u32, c.g) << 8 | c.b;
    };
    try f.draw(.{ .image = .{ .bounds = r, .pixel_width = n, .pixel_height = n, .pixels = px } });
    try f.draw(.{ .border = .{ .bounds = r, .color = f.theme.colors.border, .width = @max(1, @round(f.scale)) } });
}

const hue_stops = blk: {
    @setEvalBranchQuota(10_000);
    var s: [7]path.Stop = undefined;
    for (&s, 0..) |*st, k| st.* = .{ .offset = @as(f32, @floatFromInt(k)) / 6, .color = Color.fromHsv(.{ .h = @floatFromInt(k * 60), .s = 1, .v = 1 }, 255) };
    break :blk s;
};

fn drawHue(f: *Ui.Frame, r: Rect) error{OutOfMemory}!void {
    try fillRect(f, r, .{ .linear = .{ .from = .{ .x = r.x, .y = 0 }, .to = .{ .x = r.x + r.w, .y = 0 }, .gradient = .{ .stops = &hue_stops } } });
    try f.draw(.{ .border = .{ .bounds = r, .color = f.theme.colors.border, .width = @max(1, @round(f.scale)) } });
}

/// A thumb: `fill` inside a ring in the text color with one in the
/// surface color inside it, so it shows on any color; the focus ring
/// around when focused.
fn thumb(f: *Ui.Frame, r: Rect, fill: Color, radius: f32, i: Interaction) error{OutOfMemory}!void {
    const c = f.theme.colors;
    const w = @max(1, @round(f.scale));
    const focused = i.focused;
    try f.draw(.{ .rect = .{ .bounds = r, .color = fill, .radius = .all(radius) } });
    // Under the pointer or held, the outer ring in the accent (a
    // slider's thumb changes the same way).
    try f.draw(.{ .border = .{ .bounds = r, .color = if (i.hovered or i.active) c.accent else c.text, .width = 2 * w, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = common.grow(r, -2 * w), .color = c.surface, .width = w, .radius = .all(@max(0, radius - 2 * w)) } });
    if (focused) try common.focusRing(f, r, radius);
}

/// A strip's thumb at `t` (0..1) along it: a bar as tall as the strip.
fn stripThumb(f: *Ui.Frame, r: Rect, t: f32, fill: Color, i: Interaction) error{OutOfMemory}!void {
    const w = @round(8 * f.scale);
    const x = @round(r.x + std.math.clamp(t, 0, 1) * r.w - w / 2);
    const grow = @round(2 * f.scale);
    try thumb(f, .{ .x = x, .y = r.y - grow, .w = w, .h = r.h + 2 * grow }, fill, @round(2 * f.scale), i);
}

/// The checkerboard behind what's see-through: light and mid gray in
/// cells of 6 logical pixels.
const checker_cols = 64;
const checker_rows = 8;
const checker_px = blk: {
    var px: [checker_cols * checker_rows]u32 = undefined;
    for (0..checker_rows) |y| for (0..checker_cols) |x| {
        px[y * checker_cols + x] = if ((x + y) % 2 == 0) 0xffd0d0d0 else 0xff909090;
    };
    break :blk px;
};

fn checker(f: *Ui.Frame, r: Rect) error{OutOfMemory}!void {
    const cell = @round(6 * f.scale);
    try f.draw(.{ .push_clip = r });
    try f.draw(.{ .image = .{ .bounds = .{ .x = r.x, .y = r.y, .w = cell * checker_cols, .h = cell * checker_rows }, .pixel_width = checker_cols, .pixel_height = checker_rows, .pixels = &checker_px, .filter = .nearest } });
    try f.draw(.pop_clip);
}

/// A color shown over the checkerboard (it may be see-through), with a
/// border.
fn swatchFace(f: *Ui.Frame, r: Rect, c: Color, radius: f32) error{OutOfMemory}!void {
    if (c.a < 255) try checker(f, r);
    try f.draw(.{ .rect = .{ .bounds = r, .color = c, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = r, .color = f.theme.colors.border, .width = @max(1, @round(f.scale)), .radius = .all(radius) } });
}

/// The color `text` writes: `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`
/// (the `#` optional), `rgb(r, g, b)` or `rgba(r, g, b, a)`; null for
/// anything else.
pub fn parse(text: []const u8) ?Color {
    if (text.len > max_len) return null;
    const t = std.mem.trim(u8, text, " \t");
    var lower: [max_len]u8 = undefined;
    const l = std.ascii.lowerString(&lower, t);
    if (std.mem.startsWith(u8, l, "rgba(") and std.mem.endsWith(u8, l, ")")) return channels(l[5 .. l.len - 1], true);
    if (std.mem.startsWith(u8, l, "rgb(") and std.mem.endsWith(u8, l, ")")) return channels(l[4 .. l.len - 1], false);
    const h = if (std.mem.startsWith(u8, l, "#")) l[1..] else l;
    // Hex digits only: `parseUnsigned` would take a `+` or `_` too.
    for (h) |b| if (!std.ascii.isHex(b)) return null;
    const v = std.fmt.parseUnsigned(u32, h, 16) catch return null;
    const n: u5 = switch (h.len) {
        3, 4 => 4,
        6, 8 => 8,
        else => return null,
    };
    var ch: [4]u8 = .{ 0, 0, 0, 255 };
    const count = h.len * 4 / n;
    for (0..count) |k| {
        const shift: u5 = @intCast((count - 1 - k) * n);
        const x: u8 = @intCast((v >> shift) & ((@as(u32, 1) << n) - 1));
        ch[k] = if (n == 4) x * 17 else x;
    }
    return .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = ch[3] };
}

/// `r, g, b` (0..255, whole) and, `with_alpha`, `, a` (0..1 or a
/// percentage) as a color.
fn channels(inner: []const u8, with_alpha: bool) ?Color {
    var it = std.mem.splitScalar(u8, inner, ',');
    var ch: [4]u8 = .{ 0, 0, 0, 255 };
    for (0..3) |k| {
        const part = std.mem.trim(u8, it.next() orelse return null, " \t");
        if (part.len == 0 or !std.ascii.isDigit(part[0])) return null;
        ch[k] = std.fmt.parseUnsigned(u8, part, 10) catch return null;
    }
    if (with_alpha) {
        var part = std.mem.trim(u8, it.next() orelse return null, " \t");
        const pct = std.mem.endsWith(u8, part, "%");
        if (pct) part = part[0 .. part.len - 1];
        if (part.len == 0 or !(std.ascii.isDigit(part[0]) or part[0] == '.')) return null;
        const a = (std.fmt.parseFloat(f32, part) catch return null) / @as(f32, if (pct) 100 else 1);
        if (!(a >= 0 and a <= 1)) return null;
        ch[3] = @intFromFloat(@round(a * 255));
    }
    if (it.next() != null) return null;
    return .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = ch[3] };
}

/// The longest text the hex field holds and `parse` reads, in bytes:
/// room for `rgba(255, 255, 255, 0.5)` with spaces to spare.
const max_len = 40;

/// `c` as `#rrggbb`, or `#rrggbbaa` when it isn't opaque; lowercase.
pub fn format(buf: *[9]u8, c: Color) []const u8 {
    const v = @as(u32, c.r) << 24 | @as(u32, c.g) << 16 | @as(u32, c.b) << 8 | c.a;
    if (c.a == 255) return std.fmt.bufPrint(buf, "#{x:0>6}", .{v >> 8}) catch unreachable;
    return std.fmt.bufPrint(buf, "#{x:0>8}", .{v}) catch unreachable;
}

const testing = std.testing;

test "#430: parse takes hex in four lengths and rgb()/rgba(), spaces and case aside" {
    const cases = [_]struct { []const u8, Color }{
        .{ "#f80", .hex(0xff8800) },
        .{ "#F80C", .hexa(0xff8800cc) },
        .{ "#12aB9f", .hex(0x12ab9f) },
        .{ "12ab9f", .hex(0x12ab9f) },
        .{ "  #12ab9f80 ", .hexa(0x12ab9f80) },
        .{ "rgb( 10 , 20,30 )", .hex(0x0a141e) },
        .{ "RGB(255,0,0)", .hex(0xff0000) },
        .{ "rgba(10, 20, 30, 0.5)", .hexa(0x0a141e80) },
        .{ "rgba(10, 20, 30, 50%)", .hexa(0x0a141e80) },
        .{ "rgba(10,20,30,1)", .hex(0x0a141e) },
    };
    for (cases) |c| try testing.expectEqual(@as(?Color, c[1]), parse(c[0]));
}

test "#430: parse refuses what isn't a color, a huge string or bytes that aren't UTF-8" {
    const bad = [_][]const u8{
        "",             "#",            "#12",          "#ggg",        "#12345",       "#1234567",
        "rgb(300,0,0)", "rgb(1,2)",     "rgb(1,2,3,4)", "rgba(1,2,3)", "rgb(1,2,3)x",  "rgba(1,2,3,2)",
        "rgb(-1,0,0)",  "rgb(1.5,0,0)", "#ff0000 junk", "rgb(1,,3)",   "\xff\xfe\xfd", "rgba(1,2,3,nan)",
        "#ff_f",        "+fff",         "#1_2",
    };
    for (bad) |b| try testing.expectEqual(@as(?Color, null), parse(b));
    const huge = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(huge);
    @memset(huge, 'f');
    huge[0] = '#';
    try testing.expectEqual(@as(?Color, null), parse(huge));
}

test "#430: format writes lowercase hex, alpha only when not opaque, and parses back" {
    var buf: [9]u8 = undefined;
    try testing.expectEqualStrings("#12ab9f", format(&buf, .hex(0x12AB9F)));
    try testing.expectEqualStrings("#12ab9f80", format(&buf, .hexa(0x12ab9f80)));
    for ([_]Color{ .hex(0), .hexa(0xffffff00), .hexa(0x01020304), .hex(0xfedcba) }) |c| {
        try testing.expectEqual(@as(?Color, c), parse(format(&buf, c)));
    }
}

const t_ui = @import("test_ui.zig");
const screenshot = @import("../platform/portal/screenshot.zig");
const golden = @import("../render/golden.zig");
const Key = @import("../platform/key.zig").Key;

const swatch_set = [_]Swatch{ .{ .color = .hex(0xe01b24) }, .{ .color = .hex(0x33d17a) }, .{ .color = .hex(0x3584e4) }, .{ .color = .hex(0xf6d32d) }, .{ .color = .hex(0x000000) }, .{ .color = .hex(0xffffff) } };
const box: Rect = .{ .x = 10, .y = 10, .w = 240, .h = 300 };

fn picker(t: *t_ui.TestUi, v: *Color, opts: Options) !struct { Ui.Frame, Result } {
    var f = try t.frame(300, 340, 1);
    // A screen reader's value, as `Ui.run` hands it to the frame.
    f.value_requests = t.ui.value_requests;
    t.ui.value_requests = .{};
    const r = try colorPicker(&f, @src(), box, v, opts);
    return .{ f, r };
}

fn nodeNamed(f: *const Ui.Frame, name: []const u8) ?@import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, name)) return n;
    return null;
}

test "#430: a click in the area sets saturation and value there; a drag follows; the hue stays" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0xff0000);
    var got = try picker(&t, &v, .{});
    const p = try parts(&got[0], box, .{}, false);
    t_ui.click(&t.ui, p.area.x + p.area.w / 2, p.area.y + p.area.h / 4);
    got = try picker(&t, &v, .{});
    try testing.expect(got[1].changed);
    try testing.expectEqual(Color.fromHsv(.{ .h = 0, .s = 0.5, .v = 0.75 }, 255), v);
    // Held and moved past the corner: clamped to white's corner, black's.
    t.ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = p.area.x + 5, .y = p.area.y + 5 } });
    _ = try picker(&t, &v, .{});
    t.ui.addEvent(.{ .pointer_motion = .{ .x = -50, .y = 999 } });
    got = try picker(&t, &v, .{});
    try testing.expectEqual(Color.hex(0x000000), v);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = 999, .y = -50 } });
    got = try picker(&t, &v, .{});
    try testing.expectEqual(Color.hex(0xff0000), v); // the hue kept through black
    got = try picker(&t, &v, .{});
    try testing.expect(!got[1].changed);
}

test "review of #997: a picker moved by a transform takes the area's and the hue strip's points as drawn" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0xff0000);
    var p: Parts = undefined;
    for (0..3) |k| {
        // Drawn 100 px right.
        if (k == 1) t_ui.click(&t.ui, 100 + p.area.x + p.area.w / 2, p.area.y + p.area.h / 4);
        if (k == 2) t_ui.click(&t.ui, 100 + p.hue.x + p.hue.w / 4, p.hue.y + p.hue.h / 2);
        var f = try t.frame(400, 340, 1);
        try f.pushTransform(.translation(100, 0));
        _ = try colorPicker(&f, @src(), box, &v, .{});
        p = try parts(&f, box, .{}, false);
        try f.popTransform();
        try f.end();
        if (k == 1) try testing.expectEqual(Color.fromHsv(.{ .h = 0, .s = 0.5, .v = 0.75 }, 255), v);
    }
    try testing.expectApproxEqAbs(90, v.toHsv().h, 1);
}

test "#430: the hue survives grays: saturation 0, value 0, and a gray set by the app" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    var got = try picker(&t, &v, .{});
    const p = try parts(&got[0], box, .{}, false);
    t_ui.key(&t.ui, .tab); // the area
    _ = try picker(&t, &v, .{});
    t_ui.key(&t.ui, .home); // saturation 0: a gray
    got = try picker(&t, &v, .{});
    try testing.expectEqual(v.r, v.b);
    t_ui.key(&t.ui, .end);
    got = try picker(&t, &v, .{});
    try testing.expectApproxEqAbs(213, v.toHsv().h, 1);
    v = .hex(0x777777); // the app's gray
    got = try picker(&t, &v, .{});
    try testing.expectApproxEqAbs(213, nodeNamed(&got[0], "Hue").?.range.?.value, 1);
    t_ui.click(&t.ui, p.area.x + p.area.w - 1, p.area.y);
    got = try picker(&t, &v, .{});
    try testing.expectApproxEqAbs(213, v.toHsv().h, 1.5);
}

test "#430: keyboard only: Tab goes area, hue, opacity, field, swatches; keys move each" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hexa(0xff000080);
    const opts: Options = .{ .alpha = true, .swatches = &swatch_set };
    _ = try picker(&t, &v, opts);
    t_ui.key(&t.ui, .tab);
    var got = try picker(&t, &v, opts);
    try testing.expect(nodeNamed(&got[0], "Saturation").?.state.focused);
    for ([_]Key{ .left, .left, .down, .page_down }) |k| t_ui.key(&t.ui, k);
    got = try picker(&t, &v, opts);
    const a = nodeNamed(&got[0], "Saturation").?;
    try testing.expectEqualStrings("saturation 98%, brightness 89%", a.value);
    try testing.expectEqual(0x80, v.a);
    // The hue: Left from 0 wraps to 359, Home and End, Page.
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .left);
    got = try picker(&t, &v, opts);
    try testing.expectEqualStrings("359 degrees", nodeNamed(&got[0], "Hue").?.value);
    t_ui.key(&t.ui, .right);
    got = try picker(&t, &v, opts);
    try testing.expectEqualStrings("0 degrees", nodeNamed(&got[0], "Hue").?.value);
    for ([_]Key{ .end, .page_down, .home, .page_up, .up }) |k| t_ui.key(&t.ui, k);
    got = try picker(&t, &v, opts);
    try testing.expectEqualStrings("11 degrees", nodeNamed(&got[0], "Hue").?.value);
    // Opacity: 50% (0x80), End to 100.
    t_ui.key(&t.ui, .tab);
    _ = try picker(&t, &v, opts);
    t_ui.key(&t.ui, .end);
    got = try picker(&t, &v, opts);
    try testing.expectEqual(255, v.a);
    try testing.expectEqualStrings("100%", nodeNamed(&got[0], "Opacity").?.value);
    // The field, then the swatches: one stop, the arrows choose.
    t_ui.key(&t.ui, .tab);
    got = try picker(&t, &v, opts);
    try testing.expect(nodeNamed(&got[0], "Hex").?.state.focused);
    t_ui.key(&t.ui, .tab);
    _ = try picker(&t, &v, opts);
    t_ui.key(&t.ui, .right);
    got = try picker(&t, &v, opts);
    try testing.expectEqual(swatch_set[1].color, v);
    try testing.expect(nodeNamed(&got[0], "#33d17a").?.state.checked);
    try testing.expect(nodeNamed(&got[0], "#33d17a").?.state.focused);
}

test "#430: the field takes a color on Enter or when left; text that is no color is marked and changes nothing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x000000);
    var got = try picker(&t, &v, .{});
    const p = try parts(&got[0], box, .{}, false);
    try testing.expectEqualStrings("#000000", nodeNamed(&got[0], "Hex").?.value);
    t_ui.click(&t.ui, p.field.x + 4, p.field.y + 4);
    _ = try picker(&t, &v, .{});
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "rgb(1, 2, 3)");
    got = try picker(&t, &v, .{});
    try testing.expectEqual(Color.hex(0x000000), v); // not yet
    t_ui.key(&t.ui, .enter);
    got = try picker(&t, &v, .{});
    try testing.expect(got[1].changed);
    try testing.expectEqual(Color.hex(0x010203), v);
    got = try picker(&t, &v, .{});
    try testing.expectEqualStrings("#010203", nodeNamed(&got[0], "Hex").?.value);
    // No color: kept, invalid, the value as it was, even when left.
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "#ggg");
    t_ui.key(&t.ui, .enter);
    got = try picker(&t, &v, .{});
    try testing.expectEqual(Color.hex(0x010203), v);
    try testing.expect(nodeNamed(&got[0], "Hex").?.state.invalid);
    t_ui.key(&t.ui, .tab);
    got = try picker(&t, &v, .{});
    try testing.expect(nodeNamed(&got[0], "Hex").?.state.invalid);
    try testing.expectEqualStrings("#ggg", nodeNamed(&got[0], "Hex").?.value);
    // Fixed and left with Tab: taken.
    t_ui.keyWith(&t.ui, .tab, .{ .shift = true });
    _ = try picker(&t, &v, .{});
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "#abc");
    t_ui.key(&t.ui, .tab);
    got = try picker(&t, &v, .{});
    try testing.expectEqual(Color.hex(0xaabbcc), v);
    try testing.expect(!nodeNamed(&got[0], "Hex").?.state.invalid);
}

test "#430: Enter in the field then a click in the area, one frame: the click, after, wins; the other way the field's color stands" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x000000);
    var got = try picker(&t, &v, .{});
    const p = try parts(&got[0], box, .{}, false);
    t_ui.click(&t.ui, p.field.x + 4, p.field.y + 4);
    _ = try picker(&t, &v, .{});
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "#00ff00");
    _ = try picker(&t, &v, .{});
    t_ui.key(&t.ui, .enter);
    t_ui.click(&t.ui, p.area.x + p.area.w / 2, p.area.y);
    got = try picker(&t, &v, .{});
    // Green's hue, the click's saturation and value.
    try testing.expectEqual(Color.fromHsv(.{ .h = 120, .s = 0.5, .v = 1 }, 255), v);
    // A swatch's click then Enter in the field: the field had it last.
    var w: Color = .hex(0x000000);
    const opts: Options = .{ .swatches = &swatch_set, .key = 1 };
    got = try picker(&t, &w, opts);
    const q = try parts(&got[0], box, opts, false);
    t_ui.click(&t.ui, q.field.x + 4, q.field.y + 4);
    _ = try picker(&t, &w, opts);
    t_ui.keyWith(&t.ui, .a, .{ .ctrl = true });
    t_ui.typeText(&t.ui, "#123456");
    _ = try picker(&t, &w, opts);
    t_ui.key(&t.ui, .enter);
    t_ui.click(&t.ui, q.swatch.x + 2, q.swatch.y + 2);
    got = try picker(&t, &w, opts);
    try testing.expectEqual(swatch_set[0].color, w);
}

test "#430: what it says to screen readers, and a screen reader's values set it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hexa(0x3366cc80);
    const opts: Options = .{ .alpha = true, .swatches = swatch_set[0..2], .label = "Ink" };
    var got = try picker(&t, &v, opts);
    var f = &got[0];
    try testing.expectEqual(.group, f.semantics.nodes.items[0].role);
    try testing.expectEqualStrings("Ink", f.semantics.nodes.items[0].label);
    const area = nodeNamed(f, "Saturation").?;
    try testing.expectEqual(.slider, area.role);
    try testing.expectEqualStrings("saturation 75%, brightness 80%", area.value);
    try testing.expectEqual(75, area.range.?.value);
    try testing.expectEqualStrings("220 degrees", nodeNamed(f, "Hue").?.value);
    try testing.expectEqual(359, nodeNamed(f, "Hue").?.range.?.max);
    try testing.expectEqualStrings("50%", nodeNamed(f, "Opacity").?.value);
    try testing.expectEqualStrings("#3366cc80", nodeNamed(f, "Hex").?.value);
    try testing.expectEqual(.radio_group, nodeNamed(f, "Swatches").?.role);
    try testing.expectEqual(.radio, nodeNamed(f, "#e01b24").?.role);
    // Values asked for, one per frame.
    const asks = [_]struct { []const u8, f64 }{ .{ "Hue", 0 }, .{ "Saturation", 100 }, .{ "Opacity", 100 } };
    for (asks) |ask| {
        t.ui.value_requests.put(.{ .id = nodeNamed(f, ask[0]).?.id, .value = ask[1] });
        got = try picker(&t, &v, opts);
        f = &got[0];
        try testing.expect(got[1].changed);
    }
    try testing.expectEqual(Color.fromHsv(.{ .h = 0, .s = 1, .v = 0.8 }, 255), v);
}

test "#430: a disabled picker takes nothing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    var got = try picker(&t, &v, .{ .disabled = true });
    const p = try parts(&got[0], box, .{}, false);
    t_ui.click(&t.ui, p.area.x + 3, p.area.y + 3);
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .home);
    got = try picker(&t, &v, .{ .disabled = true });
    try testing.expect(!got[1].changed);
    try testing.expectEqual(Color.hex(0x3584e4), v);
    try testing.expect(nodeNamed(&got[0], "Hue").?.state.disabled);
}

fn button(t: *t_ui.TestUi, v: *Color) !struct { Ui.Frame, Result } {
    var f = try t.frame(400, 420, 1);
    const r = try colorButton(&f, @src(), .{ .x = 10, .y = 10, .w = 60, .h = 30 }, v, .{ .label = "Accent", .alpha = true });
    // Another control beside it, outside the popup.
    var other: f32 = 5;
    _ = try @import("slider.zig").slider(&f, @src(), .{ .x = 300, .y = 10, .w = 90, .h = 20 }, "Other", &other, 0, 10, .{});
    try f.end(); // the popup's layer and its input regions go on
    return .{ f, r };
}

/// Opens the button's popup with Space (focusing the button first).
fn openButton(t: *t_ui.TestUi, v: *Color) !void {
    _ = try button(t, v);
    t_ui.key(&t.ui, .tab);
    _ = try button(t, v);
    t_ui.key(&t.ui, .space);
    _ = try button(t, v);
    _ = try button(t, v);
}

fn focusedLabel(f: *const Ui.Frame) []const u8 {
    for (f.semantics.nodes.items) |n| if (n.state.focused) return n.label;
    return "";
}

test "#430 review: the chosen swatch is marked by a ring in the text color, seen on white in light and black in dark" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    for ([_]Theme{ Theme.light, Theme.dark }, [_]Color{ .hex(0xffffff), .hex(0x000000) }) |theme, c| {
        t.ui.theme = theme;
        var v = c;
        var got = try picker(&t, &v, .{ .swatches = &swatch_set });
        const k: usize = if (c.r == 0) 4 else 5;
        const p = try parts(&got[0], box, .{ .swatches = &swatch_set }, false);
        const r = swatchRect(p, k);
        var ring = false;
        for (got[0].list.commands.items) |cmd| if (cmd == .border and std.meta.eql(cmd.border.color, got[0].theme.colors.text) and
            cmd.border.bounds.x >= r.x and cmd.border.bounds.x + cmd.border.bounds.w <= r.x + r.w)
        {
            ring = true;
        };
        try testing.expect(ring);
    }
}

test "golden: a chosen white swatch in light, a chosen black one in dark" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "color_picker_swatch_white_light", "color_picker_swatch_black_dark" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k == 0) Theme.light else Theme.dark;
        var v: Color = if (k == 0) .hex(0xffffff) else .hex(0x000000);
        var f = try t.frame(260, 320, 1);
        _ = try colorPicker(&f, @src(), box, &v, .{ .swatches = &swatch_set });
        const b = try t.render(&f);
        defer testing.allocator.free(b.pixels);
        try golden.expectMatches(b, name);
    }
}

test "#430 review: a press outside on another control keeps the focus there" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    try openButton(&t, &v);
    t_ui.click(&t.ui, 340, 20); // the other slider
    _ = try button(&t, &v);
    const got = try button(&t, &v);
    try testing.expectEqualStrings("Other", focusedLabel(&got[0]));
}

test "#430 review: Tab and Shift+Tab stay inside the popup and wrap" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    try openButton(&t, &v);
    // Saturation, hue, opacity, field: four stops, then back round.
    for (0..4) |_| {
        t_ui.key(&t.ui, .tab);
        _ = try button(&t, &v);
    }
    var got = try button(&t, &v);
    try testing.expectEqualStrings("Saturation", focusedLabel(&got[0]));
    t_ui.keyWith(&t.ui, .tab, .{ .shift = true });
    got = try button(&t, &v);
    try testing.expectEqualStrings("Hex", focusedLabel(&got[0]));
}

test "#430 review: Escape puts back the color the popup opened with; a press outside keeps the changes" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    try openButton(&t, &v);
    t_ui.key(&t.ui, .home);
    _ = try button(&t, &v);
    try testing.expect(!std.meta.eql(Color.hex(0x3584e4), v));
    t_ui.key(&t.ui, .escape);
    var got = try button(&t, &v);
    try testing.expect(got[1].changed);
    try testing.expectEqual(Color.hex(0x3584e4), v);
    try openButton(&t, &v);
    t_ui.key(&t.ui, .home);
    _ = try button(&t, &v);
    const changed = v;
    t_ui.click(&t.ui, 395, 400);
    got = try button(&t, &v);
    try testing.expect(!got[0].semantics.nodes.items[0].state.expanded);
    try testing.expectEqual(changed, v);
}

test "#430 review: the button's color is its description" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    const got = try button(&t, &v);
    try testing.expectEqualStrings("#3584e4", got[0].semantics.nodes.items[0].description);
}

test "#430 review: the area is two sliders, one Tab stop: arrows put the focus on the one they move" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    _ = try picker(&t, &v, .{});
    t_ui.key(&t.ui, .tab);
    var got = try picker(&t, &v, .{});
    try testing.expectEqualStrings("Saturation", focusedLabel(&got[0]));
    t_ui.key(&t.ui, .up);
    got = try picker(&t, &v, .{});
    got = try picker(&t, &v, .{});
    try testing.expectEqualStrings("Brightness", focusedLabel(&got[0]));
    const b = nodeNamed(&got[0], "Brightness").?;
    try testing.expectEqual(.slider, b.role);
    try testing.expectEqual(90, b.range.?.value);
    try testing.expectEqualStrings("saturation 77%, brightness 90%", b.value);
    try testing.expectEqualStrings(b.value, nodeNamed(&got[0], "Saturation").?.value);
    t_ui.key(&t.ui, .left);
    got = try picker(&t, &v, .{});
    got = try picker(&t, &v, .{});
    try testing.expectEqualStrings("Saturation", focusedLabel(&got[0]));
    // One stop: Tab goes on to the hue.
    t_ui.key(&t.ui, .tab);
    got = try picker(&t, &v, .{});
    try testing.expectEqualStrings("Hue", focusedLabel(&got[0]));
    // Each takes a screen reader's value.
    t.ui.value_requests.put(.{ .id = nodeNamed(&got[0], "Brightness").?.id, .value = 50 });
    got = try picker(&t, &v, .{});
    try testing.expectEqual(50, nodeNamed(&got[0], "Brightness").?.range.?.value);
    try testing.expectEqual(76, nodeNamed(&got[0], "Saturation").?.range.?.value);
}

test "#430 review: a color set by the area, a strip or a swatch replaces stale text in the field" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x000000);
    var got = try picker(&t, &v, .{});
    const p = try parts(&got[0], box, .{}, false);
    t_ui.click(&t.ui, p.field.x + 4, p.field.y + 4);
    _ = try picker(&t, &v, .{});
    t_ui.typeText(&t.ui, "zz");
    t_ui.key(&t.ui, .enter);
    got = try picker(&t, &v, .{});
    try testing.expect(nodeNamed(&got[0], "Hex").?.state.invalid);
    t_ui.click(&t.ui, p.hue.x + 2, p.hue.y + 4);
    _ = try picker(&t, &v, .{});
    got = try picker(&t, &v, .{});
    try testing.expect(!nodeNamed(&got[0], "Hex").?.state.invalid);
    try testing.expectEqualStrings("#000000", nodeNamed(&got[0], "Hex").?.value);
}

test "#430 review: an invalid field shows the alert icon, not just a red edge" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x000000);
    var got = try picker(&t, &v, .{});
    const p = try parts(&got[0], box, .{}, false);
    t_ui.click(&t.ui, p.field.x + 4, p.field.y + 4);
    _ = try picker(&t, &v, .{});
    t_ui.typeText(&t.ui, "zz");
    t_ui.key(&t.ui, .enter);
    got = try picker(&t, &v, .{});
    var icon_red = false;
    for (got[0].list.commands.items) |cmd| if (cmd == .path and cmd.path.paint == .solid and std.meta.eql(cmd.path.paint.solid, got[0].theme.colors.invalid)) {
        icon_red = true;
    };
    try testing.expect(icon_red);
}

test "#430 review: the label is \"Color\" when none is given; inside the popup the dialog alone has it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x000000);
    const got = try picker(&t, &v, .{});
    try testing.expectEqualStrings("Color", got[0].semantics.nodes.items[0].label);
    try openButton(&t, &v);
    const b = try button(&t, &v);
    for (b[0].semantics.nodes.items) |n| if (n.role == .group) try testing.expectEqualStrings("", n.label);
    for (b[0].semantics.nodes.items) |n| if (n.role == .dialog) try testing.expectEqualStrings("Accent", n.label);
}

test "#430 review: swatches are named by their names, else their hex" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x000000);
    const named = [_]Swatch{ .{ .color = .hex(0xe01b24), .name = "Red" }, .{ .color = .hex(0x33d17a) } };
    const got = try picker(&t, &v, .{ .swatches = &named });
    try testing.expectEqual(.radio, nodeNamed(&got[0], "Red").?.role);
    try testing.expectEqual(.radio, nodeNamed(&got[0], "#33d17a").?.role);
}

test "#430 review: a disabled picker is dimmed" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    const got = try picker(&t, &v, .{ .disabled = true });
    try testing.expect(t_ui.first(&got[0], .push_group).?.opacity < 255);
}

test "#430 review: a strip's thumb changes under the pointer" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    var got = try picker(&t, &v, .{});
    const p = try parts(&got[0], box, .{}, false);
    t.ui.addEvent(.{ .pointer_motion = .{ .x = p.hue.x + 20, .y = p.hue.y + 4 } });
    _ = try picker(&t, &v, .{});
    got = try picker(&t, &v, .{});
    var accent = false;
    for (got[0].list.commands.items) |cmd| if (cmd == .border and std.meta.eql(cmd.border.color, got[0].theme.colors.accent)) {
        accent = true;
    };
    try testing.expect(accent);
}

test "#430: a color button opens its picker on Space, the area focused; Escape closes it, the focus back on the button" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    var got = try button(&t, &v);
    var b = got[0].semantics.nodes.items[0];
    try testing.expectEqual(.button, b.role);
    try testing.expectEqualStrings("#3584e4", b.description);
    try testing.expect(b.state.has_popup and !b.state.expanded);
    t_ui.key(&t.ui, .tab);
    _ = try button(&t, &v);
    t_ui.key(&t.ui, .space);
    got = try button(&t, &v);
    try testing.expect(got[0].semantics.nodes.items[0].state.expanded);
    got = try button(&t, &v);
    try testing.expect(nodeNamed(&got[0], "Saturation").?.state.focused);
    t_ui.key(&t.ui, .left);
    got = try button(&t, &v);
    try testing.expect(got[1].changed);
    try testing.expectEqualStrings("saturation 76%, brightness 89%", nodeNamed(&got[0], "Saturation").?.value);
    // Escape in the field: the popup closes, said at once; focus back.
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .tab);
    t_ui.key(&t.ui, .tab);
    _ = try button(&t, &v);
    t_ui.key(&t.ui, .escape);
    got = try button(&t, &v);
    b = got[0].semantics.nodes.items[0];
    try testing.expect(!b.state.expanded);
    try testing.expect(nodeNamed(&got[0], "Hue") == null);
    got = try button(&t, &v);
    try testing.expect(got[0].semantics.nodes.items[0].state.focused);
    // A click opens it too, a click outside closes it.
    t_ui.click(&t.ui, 30, 20);
    got = try button(&t, &v);
    try testing.expect(got[0].semantics.nodes.items[0].state.expanded);
    t_ui.click(&t.ui, 390, 410);
    got = try button(&t, &v);
    try testing.expect(!got[0].semantics.nodes.items[0].state.expanded);
}

test "#430: under reduced motion, nothing in a picker or its popup asks for frames" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var v: Color = .hex(0x3584e4);
    _ = try button(&t, &v);
    t_ui.click(&t.ui, 30, 20);
    const got = try button(&t, &v);
    try testing.expect(got[0].semantics.nodes.items[0].state.expanded);
    try testing.expectEqual(null, got[0].redraw_in);
    try testing.expect(!got[0].redraw);
}

/// A picker with everything, and a color button, on one canvas.
fn showcase(f: *Ui.Frame) !void {
    var v: Color = .hexa(0x3584e4c0);
    _ = try colorPicker(f, @src(), .{ .x = 10, .y = 10, .w = 240, .h = 300 }, &v, .{ .alpha = true, .swatches = &swatch_set, .label = "Ink" });
    var w: Color = .hex(0xe01b24);
    _ = try colorButton(f, @src(), .{ .x = 270, .y = 10, .w = 60, .h = 30 }, &w, .{ .label = "Accent" });
}

test "golden: color picker, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const names = .{ "color_picker_dark", "color_picker_light", "color_picker_high_contrast_dark", "color_picker_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        for (0..2) |frame| {
            if (k == 0 and frame == 1) t_ui.key(&t.ui, .tab); // the area focused
            var f = try t.frame(340, 320, 1);
            try showcase(&f);
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "#430: the area's colors land within 3 levels of the color it stands for" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x3584e4);
    var f = try t.frame(300, 340, 1);
    _ = try colorPicker(&f, @src(), box, &v, .{});
    const p = try parts(&f, box, .{}, false);
    const b = try t.render(&f);
    defer testing.allocator.free(b.pixels);
    const h = v.toHsv().h;
    for ([_]f32{ 0.1, 0.3, 0.5, 0.7, 0.9 }) |sx| for ([_]f32{ 0.05, 0.2, 0.4, 0.6, 0.8, 0.95 }) |vy| {
        const x: usize = @intFromFloat(p.area.x + sx * p.area.w);
        const y: usize = @intFromFloat(p.area.y + vy * p.area.h);
        if (@abs(@as(f32, @floatFromInt(x)) - (p.area.x + v.toHsv().s * p.area.w)) < 12) continue; // under the thumb
        const px = b.pixels[y * b.stride + x];
        const s_at = (@as(f32, @floatFromInt(x)) + 0.5 - p.area.x) / p.area.w;
        const v_at = 1 - (@as(f32, @floatFromInt(y)) + 0.5 - p.area.y) / p.area.h;
        const want = Color.fromHsv(.{ .h = h, .s = s_at, .v = v_at }, 255);
        const got = [3]u8{ @truncate(px >> 16), @truncate(px >> 8), @truncate(px) };
        for (got, [3]u8{ want.r, want.g, want.b }) |g, w| if (@abs(@as(i16, g) - w) > 3) {
            std.debug.print("s={d:.2} v={d:.2} {any} {any}\n", .{ s_at, v_at, got, want });
            return error.TestUnexpectedResult;
        };
    };
}

test "#430: out of memory anywhere in two frames of a picker and an open color button comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]@import("../text/measure.zig").Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            for (0..2) |k| {
                if (k == 1) t_ui.click(&ui, 300, 20);
                var f = try ui.begin(340, 420, 1);
                try showcase(&f);
                try f.end();
            }
        }
    }.run, .{});
}

/// A desktop on a socket pair whose Screenshot portal can pick colors
/// (`pick_color` said ready); the bus end is never read. Linux only.
const PickDesktop = struct {
    bus: std.os.linux.fd_t,

    fn init(t: *t_ui.TestUi) !PickDesktop {
        const linux = std.os.linux;
        const Desktop = @import("../platform/portal/Desktop.zig");
        var sp: [2]linux.fd_t = undefined;
        try testing.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp));
        t.ui.desktop = try Desktop.start(testing.allocator, .{ .gpa = testing.allocator, .fd = sp[0], .unix_fds = false, .guid = @splat('0') });
        t.ui.desktop.?.pick_color = .ready;
        return .{ .bus = sp[1] };
    }

    fn deinit(d: *PickDesktop) void {
        _ = std.os.linux.close(d.bus);
    }

    /// The portal answers pick `id` (for the next frame).
    fn answer(t: *t_ui.TestUi, id: u32, result: screenshot.Result, color: Color) !void {
        try t.ui.desktop.?.picked.append(testing.allocator, .{ .id = id, .result = result, .color = color });
    }
};

const eye_name = "Pick Color From Screen";

/// The center of node `name`'s bounds.
fn centerOf(f: *const Ui.Frame, name: []const u8) [2]f32 {
    const b = nodeNamed(f, name).?.bounds;
    return .{ b.x + b.w / 2, b.y + b.h / 2 };
}

test "#569: the eyedropper shows only where the portal can pick, a button after the field, disabled with the picker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var v: Color = .hex(0x336699);
    var f, _ = try picker(&t, &v, .{});
    try testing.expectEqual(null, nodeNamed(&f, eye_name)); // no desktop
    var d: PickDesktop = try .init(&t);
    defer d.deinit();
    t.ui.desktop.?.pick_color = .none;
    f, _ = try picker(&t, &v, .{});
    try testing.expectEqual(null, nodeNamed(&f, eye_name)); // no portal
    t.ui.desktop.?.pick_color = .ready;
    f, _ = try picker(&t, &v, .{});
    const eye = nodeNamed(&f, eye_name).?;
    try testing.expectEqual(.button, eye.role);
    const field = nodeNamed(&f, "Hex").?;
    try testing.expect(eye.bounds.x >= field.bounds.x + field.bounds.w);
    f, _ = try picker(&t, &v, .{ .disabled = true });
    try testing.expect(nodeNamed(&f, eye_name).?.state.disabled);
}

test "#569: a click on the eyedropper asks the portal; the color it picked is set, alpha kept; cancelled or failed changes nothing" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var d: PickDesktop = try .init(&t);
    defer d.deinit();
    var v: Color = .hexa(0x33669980);
    var f, var r = try picker(&t, &v, .{ .alpha = true });
    const at = centerOf(&f, eye_name);
    for ([_]screenshot.Result{ .cancelled, .failed, .picked }, 1..) |result, id| {
        t_ui.click(&t.ui, at[0], at[1]);
        f, r = try picker(&t, &v, .{ .alpha = true });
        try testing.expect(!r.changed);
        // Another pick's answer (the app's own) is left alone.
        try PickDesktop.answer(&t, 99, .picked, .hex(0x000000));
        try PickDesktop.answer(&t, @intCast(id), result, .hex(0xff8000));
        f, r = try picker(&t, &v, .{ .alpha = true });
        if (result == .picked) {
            try testing.expect(r.changed);
            try testing.expectEqual(Color.hexa(0xff800080), v);
        } else {
            try testing.expect(!r.changed);
            try testing.expectEqual(Color.hexa(0x33669980), v);
        }
    }
}

test "#569: a color button's pick lands though its popup closed meanwhile, and opens it again; Escape then puts back the color it first opened with" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var d: PickDesktop = try .init(&t);
    defer d.deinit();
    var v: Color = .hex(0x336699);
    try openButton(&t, &v);
    var f, var r = try button(&t, &v);
    const at = centerOf(&f, eye_name);
    t_ui.click(&t.ui, at[0], at[1]);
    _ = try button(&t, &v);
    // The desktop's picker took the pointer: the popup closed (a press
    // outside).
    t_ui.click(&t.ui, 200, 400);
    f, r = try button(&t, &v);
    try testing.expectEqual(null, nodeNamed(&f, eye_name));
    try PickDesktop.answer(&t, 1, .picked, .hex(0xff8000));
    f, r = try button(&t, &v);
    try testing.expect(r.changed);
    try testing.expectEqual(Color.hex(0xff8000), v);
    f, r = try button(&t, &v);
    try testing.expect(nodeNamed(&f, eye_name).?.state.focused);
    t_ui.key(&t.ui, .escape);
    f, r = try button(&t, &v);
    try testing.expectEqual(Color.hex(0x336699), v);
}

test "review of #569: a pick landing on a disabled picker is dropped" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var d: PickDesktop = try .init(&t);
    defer d.deinit();
    var v: Color = .hex(0x336699);
    var f, var r = try picker(&t, &v, .{});
    const at = centerOf(&f, eye_name);
    t_ui.click(&t.ui, at[0], at[1]);
    _ = try picker(&t, &v, .{});
    try PickDesktop.answer(&t, 1, .picked, .hex(0xff8000));
    f, r = try picker(&t, &v, .{ .disabled = true });
    try testing.expect(!r.changed);
    f, r = try picker(&t, &v, .{});
    try testing.expectEqual(Color.hex(0x336699), v);
}

test "review of #569: a pick comes before the frame's edits: a screen reader's hue in the same frame still sets the hue" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var d: PickDesktop = try .init(&t);
    defer d.deinit();
    var v: Color = .hex(0x336699);
    var f, _ = try picker(&t, &v, .{});
    const at = centerOf(&f, eye_name);
    t_ui.click(&t.ui, at[0], at[1]);
    f, _ = try picker(&t, &v, .{});
    try PickDesktop.answer(&t, 1, .picked, .hex(0xff0000));
    // A screen reader sets the hue in the frame that hears the pick (no
    // events: its edit is at index 0).
    t.ui.value_requests.put(.{ .id = nodeNamed(&f, "Hue").?.id, .value = 180 });
    f, _ = try picker(&t, &v, .{});
    try testing.expectApproxEqAbs(180, v.toHsv().h, 2);
}

test "review of #569: the eyedropper says the color as its description, busy while a pick is on its way; Space asks too" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var d: PickDesktop = try .init(&t);
    defer d.deinit();
    var v: Color = .hex(0x336699);
    var f, _ = try picker(&t, &v, .{});
    try testing.expectEqualStrings("#336699", nodeNamed(&f, eye_name).?.description);
    try testing.expect(!nodeNamed(&f, eye_name).?.state.busy);
    // Tab: area, hue, field, eyedropper.
    for (0..4) |_| {
        t_ui.key(&t.ui, .tab);
        f, _ = try picker(&t, &v, .{});
    }
    try testing.expect(nodeNamed(&f, eye_name).?.state.focused);
    t_ui.key(&t.ui, .space);
    f, _ = try picker(&t, &v, .{});
    f, _ = try picker(&t, &v, .{});
    try testing.expect(nodeNamed(&f, eye_name).?.state.busy);
    try PickDesktop.answer(&t, 1, .picked, .hex(0xff8000));
    f, _ = try picker(&t, &v, .{});
    try testing.expectEqualStrings("#ff8000", nodeNamed(&f, eye_name).?.description);
    try testing.expect(!nodeNamed(&f, eye_name).?.state.busy);
    // The portal gone: the focus goes to the field, not nowhere.
    t.ui.desktop.?.pick_color = .none;
    f, _ = try picker(&t, &v, .{});
    f, _ = try picker(&t, &v, .{});
    try testing.expect(nodeNamed(&f, "Hex").?.state.focused);
}

test "review of #569: in a window but the main one, whose frames don't hear picks, there's no eyedropper" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var d: PickDesktop = try .init(&t);
    defer d.deinit();
    var v: Color = .hex(0x336699);
    var f = try t.frame(300, 340, 1);
    f.window_id = @fromBackingInt(@intCast(1));
    _ = try colorPicker(&f, @src(), box, &v, .{});
    try testing.expectEqual(null, nodeNamed(&f, eye_name));
    try testing.expectError(error.NoPortal, f.pickColor());
}
