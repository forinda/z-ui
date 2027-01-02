// SPDX-License-Identifier: MIT

//! What interactive widgets share: keyboard activation, the focus ring,
//! the height of a control, fixed sizes for layout, and transitions.
//!
//! Transitions are GNOME's: libadwaita's stylesheet gives its buttons,
//! checks and switches `background 200ms $ease-out-quad`
//! (`animate.transition`). They change only what's drawn: input goes
//! where it would without them, from the first frame. Under reduced
//! motion (`Frame.reduceMotion`) they snap, and once there they ask for
//! no frames.
//!
//! Spec: https://gitlab.gnome.org/GNOME/libadwaita/-/blob/main/src/stylesheet/_common.scss

// ponytail: things fade in, never out: a popup, menu, tooltip or toast
// is gone the frame it closes (GTK's popovers close at once too), as
// fading out would mean drawing it after it's gone, with no input. A
// list's disclosure chevron and menu items' highlight don't move (GNOME
// highlights menu items at once). Fading draws the popup through an
// offscreen group for those 200 ms. Add fade-outs with a "closing" state
// kept by the popup when one is asked for.
// ponytail: a style's transition (#955) is one curve for every property
// (CSS's per-property durations and delays left out); paints of other
// kinds or stop counts, a border coming or going and
// an outline switch at once. Add per-property curves when a style asks.
// ponytail: a backdrop (#956) inside a group of its own (a popup fading
// in, a box at an opacity under 1) frosts that group's empty layer, so
// for those 200 ms what's beneath shows through unblurred. Frost the
// group's backdrop instead once the renderer reads through layers.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Interaction = @import("../core/input.zig").Interaction;
const Key = @import("../platform/key.zig").Key;
const Id = @import("../core/id.zig").Id;
const fuzzy = @import("../text/fuzzy.zig");
const zui_utf8 = @import("../text/utf8.zig");
const text_run = @import("../text/run.zig");
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const animate = @import("../core/animate.zig");
const Color = @import("../render/color.zig").Color;
const builtin = @import("builtin");
const path = @import("../render/path.zig");
const Radii = @import("../render/DrawList.zig").Radii;
const DrawList = @import("../render/DrawList.zig");
const Style = @import("../core/theme.zig").Style;
const Theme = @import("../core/theme.zig").Theme;
const transform = @import("../render/transform.zig");

/// Two presses closer than this (ms) are a double click: the desktop's
/// time (`Frame.system.double_click_ms`), else GTK's default, 400.
pub fn doubleClickMs(f: *const Ui.Frame) u32 {
    return f.system.double_click_ms orelse 400;
}

/// Whether event `k` of the frame was sent to widget `id`: it was
/// focused when the event came (`Frame.targets`). In a frame built by
/// hand, without targets, whether the widget is focused now (`i`).
pub fn sentTo(f: *const Ui.Frame, k: usize, id: Id, i: Interaction) bool {
    if (f.targets.len != f.events.len) return i.focused;
    return id != .none and f.targets[k] == id;
}

/// Makes `sel` (the text from byte `at` of a field's) the primary
/// selection when it is a new selection: `last` (the field's state) is
/// a hash of the one offered last, 0 for none. An empty selection sets
/// nothing (the primary selection stays, as GTK's) but resets `last`, so
/// selecting the same text again offers it again.
pub fn offerPrimary(f: *Ui.Frame, last: *u64, sel: []const u8, at: usize) error{OutOfMemory}!void {
    if (sel.len == 0) {
        last.* = 0;
        return;
    }
    const h = std.hash.Wyhash.hash(at, sel) | 1;
    if (h == last.*) return;
    last.* = h;
    _ = try f.copyPrimary(sel);
}

/// Whether event `k`, a middle press, landed on widget `id` (a
/// middle-click paste): it was the press's target. In a frame built by
/// hand, without targets, whether the widget is hovered (`i`).
pub fn middlePressed(f: *const Ui.Frame, k: usize, id: Id, i: Interaction) bool {
    const b = switch (f.events[k]) {
        .pointer_button => |b| b,
        else => return false,
    };
    if (b.button != .middle or !b.pressed) return false;
    if (f.targets.len != f.events.len) return i.hovered;
    return id != .none and f.targets[k] == id;
}

/// Whether one of `keys` went down this frame, sent to `id` (`sentTo`),
/// with no Ctrl, Alt or Super held. Repeats of a held key count only
/// with `repeat`.
pub fn keyPressed(f: *const Ui.Frame, id: Id, i: Interaction, keys: []const Key, repeat: bool) bool {
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and (repeat or !e.key.repeat) and sentTo(f, n, id, i)) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        for (keys) |k| if (e.key.sym == k) return true;
    };
    return false;
}

/// Clicked, or Space or Enter while focused (WAI-ARIA's button keys),
/// once per press: holding the key doesn't repeat it.
pub fn activated(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    return i.clicked or keyPressed(f, id, i, &.{ .space, .enter }, false);
}

/// Clicked, or Space while focused (a checkbox's, a switch's keys), once
/// per press.
pub fn toggled(f: *const Ui.Frame, id: Id, i: Interaction) bool {
    return i.clicked or keyPressed(f, id, i, &.{.space}, false);
}

/// Draws the focus ring: the accent, 2 logical pixels wide, just outside
/// `rect`, its corners following `radius` (pixels); only once the
/// keyboard is in use (`Frame.focusVisible`, #960).
pub fn focusRing(f: *Ui.Frame, rect: Rect, radius: f32) error{OutOfMemory}!void {
    if (!f.focusVisible()) return;
    try focusEdge(f, rect, radius);
}

/// The focus ring drawn whatever brought the focus: a text control's
/// focused edge, kept after a click as GTK's entries keep theirs (#960).
pub fn focusEdge(f: *Ui.Frame, rect: Rect, radius: f32) error{OutOfMemory}!void {
    const w = @round(2 * f.scale);
    const r: Rect = .{ .x = rect.x - w, .y = rect.y - w, .w = rect.w + 2 * w, .h = rect.h + 2 * w };
    try f.draw(.{ .border = .{ .bounds = r, .color = f.theme.colors.accent, .width = w, .radius = .all(radius + w) } });
}

/// The focus ring as a style's `outline` says (#952): `width` logical
/// px (under 1, 2: a ring stays seen), `offset` out from `rect` (negative
/// inside), in its color (null, or in high contrast, the accent); null
/// is `focusRing`'s. Only once the keyboard is in use.
pub fn focusOutline(f: *Ui.Frame, rect: Rect, radius: f32, outline: ?Style.Outline) error{OutOfMemory}!void {
    if (!f.focusVisible()) return;
    try focusEdgeWith(f, rect, radius, outline);
}

/// The most a style's ring is put out from its box, logical px: past it
/// clips around the widget would cut it away.
pub const max_ring_offset = 8;

/// `focusEdge` as a style's `outline` says (`focusOutline`): a text
/// control's focused edge, whatever brought the focus. The offset is
/// held between `max_ring_offset` out and a pixel short of the box's
/// middle in (a box with no room inside: `focusEdge`'s ring); in high
/// contrast at least 2 px wide and never inside (WCAG 2.4.13's ring).
pub fn focusEdgeWith(f: *Ui.Frame, rect: Rect, radius: f32, outline: ?Style.Outline) error{OutOfMemory}!void {
    const o = outline orelse return focusEdge(f, rect, radius);
    const s = f.scale;
    const wl = length(o.width);
    const wanted = if (wl < 1) 2 else wl;
    const w = @max(1, @round((if (f.high_contrast) @max(wanted, 2) else wanted) * s));
    const deepest = @min(rect.w, rect.h) / s / 2 - 1;
    const lo: f32 = if (f.high_contrast) 0 else -deepest;
    const off = @round(std.math.clamp(offsetOf(o.offset), @min(lo, max_ring_offset), max_ring_offset) * s);
    const inner = grow(rect, off);
    if (!(inner.w > 0 and inner.h > 0)) return focusEdge(f, rect, radius);
    // In high contrast `Look.of` left its color out: the accent.
    try f.draw(.{ .border = .{ .bounds = grow(inner, w), .color = o.color orelse f.theme.colors.accent, .width = w, .radius = .all(@max(0, radius + off) + w) } });
}

/// A widget's own look from its style (#952): what `paintBox` draws
/// and `focusOutline` rings with. Its paints and shadows are dropped in
/// high contrast, where the theme's fills and edges are drawn: an
/// app's paint never lowers the contrast the theme holds to.
pub const Look = struct {
    background: ?Style.Paint = null,
    /// #1156: paints over `background`, first lowest.
    layers: []const Style.Paint = &.{},
    border: ?Style.Border = null,
    /// At most `Style.max_shadows`.
    shadows: []const Style.Shadow = &.{},
    outline: ?Style.Outline = null,
    /// Drawn under `background`, after the outer shadows: what keeps a
    /// translucent paint on a popup or dialog opaque.
    under: ?Color = null,
    /// Drawn over `background` (#953): the theme's hover and press shown
    /// on a paint whose style has no variant for them.
    overlay: ?Color = null,
    /// A state's variant gave `background` (`Style.Resolved`), or a
    /// transition is still moving it (#955): it shows where the widget
    /// would fill the box its own way.
    by_state: bool = false,
    /// The checked variant gave `background`: a chosen segment's or
    /// toggle's fill in place of the accent's.
    by_checked: bool = false,
    /// The opacity group `beginStyled` drew the box in (a state's
    /// opacity): where it starts, so a backdrop is frosted outside it
    /// (inside, it would read the group's empty layer).
    fade: ?FadeGroup = null,
    /// What's beneath frosted through the box (#956), under its paint
    /// in place of `under`: set by the widgets that draw it (panels,
    /// popups in the window, dialogs, toolbars; `backdropOf`).
    backdrop: ?Style.Backdrop = null,

    /// `s`'s look in `f`: its paints in normal contrast; in high
    /// contrast only its outline's width and offset.
    pub fn of(f: *const Ui.Frame, s: Style) Look {
        if (f.high_contrast) return .{ .outline = if (s.outline) |o| .{ .width = o.width, .offset = o.offset } else null };
        return .{ .background = s.background, .layers = s.layers[0..@min(s.layers.len, Style.max_layers)], .border = s.border, .shadows = s.shadows[0..@min(s.shadows.len, Style.max_shadows)], .outline = s.outline };
    }

    /// This look without its background: a widget's own fill shown (a
    /// selected row's, a hovered tab's).
    pub fn bare(l: Look) Look {
        var out = l;
        out.background = null;
        out.layers = &.{};
        return out;
    }

    /// `bare` when the widget fills the box its own way this frame
    /// (`own`: hovered, selected, disabled), unless a state's variant
    /// gave the background (#953).
    pub fn unless(l: Look, own: bool) Look {
        return if (own and !l.by_state) l.bare() else l;
    }
};

/// A style `beginStyled` started: its tokens laid over the theme until
/// `end`, its look for the widget to draw.
pub const Styled = struct {
    f: *Ui.Frame,
    look: Look,
    /// Its transforms pushed (`Frame.pushTransform`: the style's own,
    /// then a state's), and its opacity's group.
    moved: u2 = 0,
    faded: bool = false,

    /// Ends the style: its opacity, its transform, its tokens. Out of
    /// memory here (drawing the ends) fails the frame's `end`
    /// (`Frame.out_of_memory`), so `end` can be deferred.
    pub fn end(s: Styled) void {
        if (s.faded) {
            holdAll(s.f, s.look.fade);
            s.f.draw(.pop_group) catch {
                s.f.out_of_memory = true;
            };
        }
        for (0..s.moved) |_| s.f.popTransform() catch {
            s.f.out_of_memory = true;
        };
        s.f.pop();
    }
};

/// A widget's state from how it's interacted with (#953): hovered,
/// held, focused by the keyboard (`Frame.focusVisible`), and what the
/// widget says of itself.
/// Held is held and over it: a press dragged off shows it no more.
pub fn stateOf(f: *const Ui.Frame, i: Interaction, disabled: bool, checked: bool) Style.State {
    return .{ .hover = i.hovered and !disabled, .pressed = i.active and i.hovered and !disabled, .focused = i.focused and f.focusVisible(), .disabled = disabled, .checked = checked };
}

/// Starts a widget's style (#952, #953): `style` in state `st`
/// (`Style.resolve`, once a frame), its tokens laid over the theme
/// (`Frame.pushStyle`) until `Styled.end`, its look for `rect`, its
/// transform (`Style.transform`, #954, about `rect`) and its opacity on
/// what's drawn until then. In debug builds what it draws (`use`) is
/// checked against its paints and its states' (`Theme.auditStyle`),
/// warned of once each.
///
/// A paint whose style has no hover or pressed variant still shows
/// them: the theme's hover fading in over it (`Look.overlay`), keyed by
/// `id`; so does a checked one whose hover or pressed background gives
/// way to the checked one (`Style.resolve`).
///
/// The style's own transform moves the widget whole: its regions (those
/// of `id` registered before, its `interact`, and those built until
/// `end`) are hit where it's drawn and its nodes' bounds are drawn
/// there. A state's transform (a hover's lift, a press's nudge) is
/// drawn only: the pointer finds the widget where the style's own
/// transform put it and its nodes keep those bounds, so a state never
/// changes what it takes (no flicker at an edge) and a screen reader's
/// click lands on its region.
///
/// With `Style.transition` (#955) the look eases from the one drawn as
/// it last changed (a state, or the style itself) to this one, per `id`:
/// colors in linear light, gradients stop by stop, shadows by index,
/// transforms by their parts, opacity, the radius; drawn only, never
/// input. A new look mid-way starts from the one drawn now; reduced
/// motion and the first build show it at once; settled, no frame is
/// asked.
pub fn beginStyled(f: *Ui.Frame, id: Id, rect: Rect, style: Style, st: Style.State, use: Theme.StyleUse) error{OutOfMemory}!Styled {
    if (builtin.mode == .debug and !f.high_contrast and !style.isEmpty()) if (f.contrast_warned) |w| {
        _ = w.checkStyle(f.theme, style, use);
    };
    return begin(f, id, rect, style, st);
}

/// `beginStyled` for a part of a widget (a row, a tab, a segment)
/// whose widget began `style` already: in state `st`, its tokens, look
/// and a state's transform and opacity (the style's own transform is
/// the widget's), not checked again.
pub fn beginPart(f: *Ui.Frame, id: Id, rect: Rect, style: Style, st: Style.State) error{OutOfMemory}!Styled {
    var own = style;
    own.transform = null;
    return begin(f, id, rect, own, st);
}

fn begin(f: *Ui.Frame, id: Id, rect: Rect, style: Style, st_given: Style.State) error{OutOfMemory}!Styled {
    // #1154: the group it's built in, whatever state the widget worked out.
    var st = st_given;
    const g = f.groupState();
    if (!st.disabled) {
        st.group_hover = st.group_hover or g.hover;
        st.group_focus = st.group_focus or g.focus_within;
    }
    var r = style.resolve(st);
    var easing = false;
    if (style.transition) |tr| if (id != .none) {
        const was = paintSnap(r.style.background);
        r = try ease(f, id, r, tr, st.focused);
        easing = !std.meta.eql(was, paintSnap(r.style.background));
        // Focused stays opaque as `resolve` keeps it: the ring shows at once.
        if (st.focused) r.opacity = 1;
    };
    try f.pushStyle(r.style);
    var out: Styled = .{ .f = f, .look = .of(f, r.style) };
    errdefer out.end();
    out.look.by_state = r.background_by_state or easing;
    out.look.by_checked = r.background_from == .checked and out.look.background != null;
    if (out.look.background != null and id != .none) {
        // The theme's hover and press on a paint with no variant of its
        // own for them, or whose background gave way to the checked
        // one's: its text's color, faint, fading in.
        const ch = st.checked;
        const press_own = if (style.states.pressed) |v| !(ch and v.background != null) else false;
        const hover_own = if (style.states.hover) |v| !(ch and v.background != null) else false;
        const level: f32 = if (st.pressed) (if (press_own) 0 else 1) else if (st.hover) (if (hover_own) 0 else 0.5) else 0;
        const t = try glide(f, .of(id, @src(), 0), level);
        if (t > 0) out.look.overlay = f.theme.colors.text.fade(t * overlay_alpha);
    }
    // The style's own transform takes the widget's regions and nodes
    // along; what a state changes of it is drawn only.
    const own_t = style.transform;
    if (own_t) |t| {
        try f.pushTransform(transform.matrixAt(t, rect, f.scale));
        out.moved += 1;
        adopt(f, id);
    }
    if (r.style.transform) |t| if (!std.meta.eql(t, own_t orelse Style.Transform{})) {
        const drawn = transform.matrixAt(t, rect, f.scale);
        const rest = if (own_t) |o| (if (transform.matrixAt(o, rect, f.scale).inverse()) |inv| drawn.then(inv) else null) else drawn;
        if (rest) |m| {
            try f.pushTransform(m);
            out.moved += 1;
            paintOnly(f);
        }
    };
    if (r.opacity < 1 and !f.high_contrast) {
        const reach = shadowReach(f, out.look.shadows) + (max_ring_offset + 4) * f.scale;
        const o: u8 = @intFromFloat(@round(255 * r.opacity));
        out.look.fade = .{ .at = f.list.commands.items.len, .opacity = o, .layers = f.open_layers.items.len, .transforms = f.transforms.items.len };
        try f.draw(.{ .push_group = .{ .bounds = grow(rect, reach), .opacity = o } });
        out.faded = true;
    }
    return out;
}

/// `rect` through the transforms closed already around `id`'s region
/// this frame (its style's own, `Styled.end` popped): where it's drawn
/// in the space of the transforms still open (`Frame.drawnRect` takes
/// it through those). No region, or none closed: `rect`.
pub fn closedThrough(f: *const Ui.Frame, id: Id, rect: Rect) Rect {
    const in = f.input orelse return rect;
    var k = in.next.items.len;
    while (k > 0) {
        k -= 1;
        const r = in.next.items[k];
        if (r.id != id) continue;
        const t = (r.inverse orelse return rect).inverse() orelse return rect;
        return transform.rectThrough(t, rect);
    }
    return rect;
}

/// Where a `Look`'s opacity group starts (`Look.fade`).
pub const FadeGroup = struct { at: usize, opacity: u8, layers: usize, transforms: usize };

/// The opacity group `fade` began, still open in this list, grown to
/// hold all drawn in it (a child's shadow past the box): opacity
/// composites, it doesn't clip.
fn holdAll(f: *Ui.Frame, fade: ?FadeGroup) void {
    const fd = fade orelse return;
    if (fd.layers != f.open_layers.items.len) return;
    const cmds = f.list.commands.items;
    // The innermost group open: a backdrop put before it moved it.
    var depth: usize = 0;
    var k = cmds.len;
    while (k > 0) {
        k -= 1;
        switch (cmds[k]) {
            .pop_group, .pop_clip => depth += 1,
            .push_clip => if (depth == 0) return else {
                depth -= 1;
            },
            .push_group => |g| if (depth == 0) {
                if (g.opacity != fd.opacity or g.transform != null) return;
                const fonts = if (f.glyphs) |gl| gl.fonts.items else &.{};
                const all = transform.groupBounds(.{}, cmds[k + 1 ..], fonts);
                if (all.w > 0 and all.h > 0) cmds[k].push_group.bounds = join(g.bounds, all);
                return;
            } else {
                depth -= 1;
            },
            else => {},
        }
    }
}

fn join(a: Rect, b: Rect) Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    return .{ .x = x0, .y = y0, .w = @max(a.x + a.w, b.x + b.w) - x0, .h = @max(a.y + a.h, b.y + b.h) - y0 };
}

/// The transform just pushed takes `id`'s regions registered before it
/// too (the widget's own `interact`, before its style; its node comes
/// after).
fn adopt(f: *Ui.Frame, id: Id) void {
    if (id == .none) return;
    const top = &f.transforms.items[f.transforms.items.len - 1];
    const in = f.input orelse return;
    var k = @min(top.regions_from, in.next.items.len);
    while (k > 0) {
        k -= 1;
        if (in.next.items[k].id == id) {
            top.regions_from = k;
            return;
        }
    }
}

/// The transform just pushed is drawn only: the regions and nodes built
/// inside keep where the transforms around it put them.
fn paintOnly(f: *Ui.Frame) void {
    const top = &f.transforms.items[f.transforms.items.len - 1];
    top.regions_from = std.math.maxInt(usize);
    top.nodes_from = std.math.maxInt(usize);
}

/// How much of the text's color a held widget's `Look.overlay` lays over
/// its paint; half of it hovered (libadwaita's hover and active
/// overlays).
pub const overlay_alpha = 0.16;

/// A transition's longest duration (#955), in ms: longer ones are cut
/// to it, a spring slower than it sped up to it.
pub const max_transition_ms = 10_000;

// #955: a style's look in numbers, what a transition eases between: fixed
// arrays, so it's kept in the widget store (no allocation), every float
// finite (so two of them compare equal when they draw the same).
const Snap = struct {
    colors: [color_names.len]?Color = @splat(null),
    radius: f32 = 0,
    background: PaintSnap = .{},
    border: bool = false,
    border_w: [4]f32 = @splat(0),
    border_paint: PaintSnap = .{},
    shadows: [Style.max_shadows]Style.Shadow = @splat(.{ .color = .hexa(0) }),
    shadow_len: u8 = 0,
    moved: bool = false,
    transform: Style.Transform = .{},
    opacity: f32 = 1,
};

const color_names = @typeInfo(@import("../core/theme.zig").ColorOverrides).@"struct".field_names;

const PaintSnap = struct {
    kind: enum { none, solid, linear, radial, conic } = .none,
    color: Color = .hexa(0),
    /// A linear one's angle, a radial one's radius.
    size: f32 = 0,
    center: Style.Point = .{ .x = 0.5, .y = 0.5 },
    stops: [Style.max_stops]path.Stop = @splat(.{ .offset = 0, .color = .hexa(0) }),
    len: u8 = 0,
    /// Where a gradient's stops mix, kept through a transition.
    space: path.Space = .srgb,
};

/// A transition's moves (#955), kept per widget: from what was drawn
/// as its look last changed to the look it's going to.
const Moving = struct { started: bool = false, from: Snap = .{}, to: Snap = .{} };

/// `v` when finite, else `d`.
fn fin(v: f32, d: f32) f32 {
    return if (std.math.isFinite(v)) v else d;
}

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn paintSnap(p: ?Style.Paint) PaintSnap {
    var out: PaintSnap = .{};
    const given = p orelse return out;
    const stops = switch (given) {
        .solid => |c| {
            out.kind = .solid;
            out.color = c;
            return out;
        },
        .linear => |g| blk: {
            out.kind = .linear;
            out.space = g.space;
            out.size = fin(g.angle, 180);
            break :blk g.stops;
        },
        .radial => |g| blk: {
            out.kind = .radial;
            out.space = g.space;
            out.size = fin(g.radius, 1);
            out.center = .{ .x = fin(g.center.x, 0.5), .y = fin(g.center.y, 0.5) };
            break :blk g.stops;
        },
        .conic => |g| blk: {
            out.kind = .conic;
            out.space = g.space;
            out.size = fin(g.angle, 0);
            out.center = .{ .x = fin(g.center.x, 0.5), .y = fin(g.center.y, 0.5) };
            break :blk g.stops;
        },
    };
    out.len = @intCast(@min(stops.len, Style.max_stops));
    for (stops[0..out.len], out.stops[0..out.len]) |st, *o| o.* = .{ .offset = fin(st.offset, 0), .color = st.color };
    return out;
}

fn snapOf(f: *const Ui.Frame, r: Style.Resolved) Snap {
    const s = r.style;
    var out: Snap = .{ .opacity = fin(r.opacity, 1), .radius = fin(s.radius orelse f.theme.radii.md, 0) };
    inline for (color_names, 0..) |name, k| out.colors[k] = @field(s.colors, name) orelse @field(f.theme.colors, name);
    out.background = paintSnap(s.background);
    if (s.border) |b| {
        out.border = true;
        out.border_w = if (b.sides) |sd| sd else @splat(b.width);
        for (&out.border_w) |*w| w.* = fin(w.*, 0);
        out.border_paint = paintSnap(b.paint);
    }
    out.shadow_len = @intCast(@min(s.shadows.len, Style.max_shadows));
    for (s.shadows[0..out.shadow_len], out.shadows[0..out.shadow_len]) |sh, *o| o.* = .{ .x = fin(sh.x, 0), .y = fin(sh.y, 0), .blur = fin(sh.blur, 0), .spread = fin(sh.spread, 0), .color = sh.color, .inset = sh.inset };
    if (s.transform) |t| {
        out.moved = true;
        out.transform = .{
            .scale = .{ fin(t.scale[0], 1), fin(t.scale[1], 1) },
            .rotate = fin(t.rotate, 0),
            .skew = .{ fin(t.skew[0], 0), fin(t.skew[1], 0) },
            .translate = .{ fin(t.translate[0], 0), fin(t.translate[1], 0) },
            .origin = .{ fin(t.origin[0], 0.5), fin(t.origin[1], 0.5) },
        };
    }
    return out;
}

/// `a` toward `b` by `t` (colors in linear light by `t` held to 0..1);
/// a paint coming or going fades from or to transparent; paints of
/// other kinds or stop counts, a border coming or going, cut to `b`.
fn lerpPaint(a_in: PaintSnap, b_in: PaintSnap, t: f32) PaintSnap {
    const a = if (a_in.kind == .none) clear(b_in) else a_in;
    const b = if (b_in.kind == .none) clear(a_in) else b_in;
    if (a.kind != b.kind or a.len != b.len) return b_in;
    var out = b;
    out.color = a.color.mix(b.color, t);
    out.size = lerp(a.size, b.size, t);
    out.center = .{ .x = lerp(a.center.x, b.center.x, t), .y = lerp(a.center.y, b.center.y, t) };
    for (out.stops[0..out.len], a.stops[0..out.len], b.stops[0..out.len]) |*o, x, y| o.* = .{ .offset = lerp(x.offset, y.offset, t), .color = x.color.mix(y.color, t) };
    return out;
}

/// `p` transparent: what a paint fades in from or out to.
fn clear(p: PaintSnap) PaintSnap {
    var out = p;
    out.color = p.color.fade(0);
    for (out.stops[0..out.len]) |*st| st.color = st.color.fade(0);
    return out;
}

/// `a` toward `b` at `t` (a curve's value: past 1 an overshoot), the
/// properties `tr` leaves out `b`'s. Colors, paints, the radius and the
/// opacity at `t` held to 0..1; transforms and shadows' geometry at `t`.
fn lerpSnap(a: Snap, b: Snap, raw: f32, tr: Style.Transition) Snap {
    const t = std.math.clamp(raw, 0, 1);
    var out = b;
    if (tr.colors) for (&out.colors, a.colors, b.colors) |*o, x, y| {
        if (x != null and y != null) o.* = x.?.mix(y.?, t);
    };
    if (tr.radius) out.radius = @max(0, lerp(a.radius, b.radius, t));
    if (tr.opacity) out.opacity = std.math.clamp(lerp(a.opacity, b.opacity, t), 0, 1);
    if (tr.paints) {
        out.background = lerpPaint(a.background, b.background, t);
        if (a.border and b.border) {
            for (&out.border_w, a.border_w, b.border_w) |*o, x, y| o.* = lerp(x, y, raw);
            out.border_paint = lerpPaint(a.border_paint, b.border_paint, t);
        }
    }
    if (tr.shadows) {
        // By index; one missing the other's geometry, transparent.
        out.shadow_len = @max(a.shadow_len, b.shadow_len);
        for (0..out.shadow_len) |k| {
            var x = a.shadows[k];
            var y = b.shadows[k];
            if (k >= a.shadow_len) x = .{ .x = y.x, .y = y.y, .blur = y.blur, .spread = y.spread, .color = y.color.fade(0), .inset = y.inset };
            if (k >= b.shadow_len) y = .{ .x = x.x, .y = x.y, .blur = x.blur, .spread = x.spread, .color = x.color.fade(0), .inset = x.inset };
            out.shadows[k] = if (x.inset != y.inset) y else .{ .x = lerp(x.x, y.x, raw), .y = lerp(x.y, y.y, raw), .blur = lerp(x.blur, y.blur, raw), .spread = lerp(x.spread, y.spread, raw), .color = x.color.mix(y.color, t), .inset = y.inset };
        }
    }
    if (tr.transform and (a.moved or b.moved)) {
        const x = a.transform;
        const y = b.transform;
        out.moved = true;
        out.transform = .{
            .scale = .{ lerp(x.scale[0], y.scale[0], raw), lerp(x.scale[1], y.scale[1], raw) },
            .rotate = lerp(x.rotate, y.rotate, raw),
            .skew = .{ lerp(x.skew[0], y.skew[0], raw), lerp(x.skew[1], y.skew[1], raw) },
            .translate = .{ lerp(x.translate[0], y.translate[0], raw), lerp(x.translate[1], y.translate[1], raw) },
            .origin = .{ lerp(x.origin[0], y.origin[0], raw), lerp(x.origin[1], y.origin[1], raw) },
        };
    }
    return out;
}

/// A paint from its numbers, its stops in the frame's arena.
fn paintOf(f: *Ui.Frame, p: PaintSnap) error{OutOfMemory}!?Style.Paint {
    return switch (p.kind) {
        .none => null,
        .solid => .{ .solid = p.color },
        .linear => .{ .linear = .{ .angle = p.size, .stops = try f.arena.dupe(path.Stop, p.stops[0..p.len]), .space = p.space } },
        .radial => .{ .radial = .{ .center = p.center, .radius = p.size, .stops = try f.arena.dupe(path.Stop, p.stops[0..p.len]), .space = p.space } },
        .conic => .{ .conic = .{ .center = p.center, .angle = p.size, .stops = try f.arena.dupe(path.Stop, p.stops[0..p.len]), .space = p.space } },
    };
}

/// `r` with what `now` draws where it differs from `to` (`r`'s own).
fn applySnap(f: *Ui.Frame, r: Style.Resolved, now: Snap, to: Snap) error{OutOfMemory}!Style.Resolved {
    var out = r;
    const s = &out.style;
    inline for (color_names, 0..) |name, k| if (!std.meta.eql(now.colors[k], to.colors[k])) {
        @field(s.colors, name) = now.colors[k];
    };
    if (now.radius != to.radius) s.radius = now.radius;
    if (!std.meta.eql(now.background, to.background)) s.background = try paintOf(f, now.background);
    if (!std.meta.eql(now.border_w, to.border_w) or !std.meta.eql(now.border_paint, to.border_paint)) if (s.border) |*b| {
        b.sides = now.border_w;
        if (try paintOf(f, now.border_paint)) |p| b.paint = p;
    };
    if (now.shadow_len != to.shadow_len or !std.meta.eql(now.shadows, to.shadows))
        s.shadows = try f.arena.dupe(Style.Shadow, now.shadows[0..now.shadow_len]);
    if (now.moved != to.moved or !std.meta.eql(now.transform, to.transform)) s.transform = now.transform;
    out.opacity = now.opacity;
    return out;
}

/// `c` within bounds: a tween at most `max_transition_ms` along a curve
/// of finite controls (else linear), its y held to -2..3; a spring that
/// settles within it.
fn curveOf(c: animate.Curve) animate.Curve {
    switch (c) {
        .tween => |tw| {
            const e = tw.ease;
            const ok = std.math.isFinite(e.x1) and std.math.isFinite(e.y1) and std.math.isFinite(e.x2) and std.math.isFinite(e.y2);
            const ease_by: animate.Bezier = if (ok) .{ .x1 = e.x1, .y1 = std.math.clamp(e.y1, -2, 3), .x2 = e.x2, .y2 = std.math.clamp(e.y2, -2, 3) } else .linear;
            return .eased(@min(tw.ms, max_transition_ms), ease_by);
        },
        .damped => |d| {
            const slowest = animate.Curve.spring(max_transition_ms).damped.omega;
            return .{ .damped = .{ .omega = if (d.omega > 0 and std.math.isFinite(d.omega)) @max(d.omega, slowest) else 0 } };
        },
        .underdamped => |b| {
            const slowest = animate.Curve.spring(max_transition_ms).damped.omega;
            const z = if (std.math.isFinite(b.zeta)) std.math.clamp(b.zeta, 0.1, 1) else 1;
            const w = if (b.omega > 0 and std.math.isFinite(b.omega)) @max(b.omega, slowest / z) else 0;
            // Near critical damping the underdamped form's amplitude
            // grows past the time bound: the critically damped one there.
            return if (z >= 0.95) .{ .damped = .{ .omega = w } } else .{ .underdamped = .{ .omega = w, .zeta = z } };
        },
    }
}

/// `r` eased by `tr` from what `id` drew as its look last changed
/// (#955): one move (`Frame.animate` from 0 to 1 along `tr.curve`) for
/// every property; a new look mid-way starts from the one drawn now.
/// The first build, reduced motion and a settled move give `r`.
fn ease(f: *Ui.Frame, id: Id, r: Style.Resolved, tr: Style.Transition, focused: bool) error{OutOfMemory}!Style.Resolved {
    return easeIn(f, id, r, tr, focused) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // keys of its own
    };
}

fn easeIn(f: *Ui.Frame, id: Id, r: Style.Resolved, tr: Style.Transition, focused: bool) @import("../core/store.zig").Store.Error!Style.Resolved {
    const to = snapOf(f, r);
    const m = try f.state(Moving, .of(id, @src(), 0));
    // Focused, the box is drawn opaque at once: a fade after it starts
    // from that, not from the value under it.
    defer if (focused) {
        m.from.opacity = m.to.opacity;
    };
    const key: Id = .of(id, @src(), 1);
    const curve = curveOf(tr.curve);
    if (!m.started) {
        m.* = .{ .started = true, .from = to, .to = to };
        return r;
    }
    var t = try f.animate(key, 1, curve);
    if (!std.meta.eql(m.to, to)) {
        m.from = lerpSnap(m.from, m.to, t, tr);
        m.to = to;
        (try f.state(animate.State, key)).* = .{ .started = true };
        t = try f.animate(key, 1, curve);
    }
    if (!(try f.state(animate.State, key)).moving) return r;
    return applySnap(f, r, lerpSnap(m.from, to, t, tr), to);
}

/// `style` less what moves or fades its box (its transforms and
/// opacities): for what is drawn on a surface of its own or a layer
/// whose style ends elsewhere (popups, dialogs).
pub fn still(style: Style) Style {
    var s = style;
    s.transform = null;
    inline for (@typeInfo(Style.States).@"struct".field_names) |name| if (@field(s.states, name)) |*v| {
        v.transform = null;
        v.opacity = null;
    };
    return s;
}

/// `s`'s backdrop (#956) for a box drawn in `f`: none in high contrast,
/// where the theme's opaque fills are drawn.
pub fn backdropOf(f: *const Ui.Frame, s: Style) ?Style.Backdrop {
    return if (f.high_contrast) null else s.backdrop;
}

/// The steps a backdrop draws (#956), in the frame's arena: its blur
/// (logical px, at most `styles.max_backdrop_blur`; NaN none) times the
/// scale, its saturation and brightness when finite and not 1. None:
/// nothing to frost.
fn frostSteps(f: *Ui.Frame, b: Style.Backdrop) error{OutOfMemory}![]const DrawList.FilterStep {
    var buf: [3]DrawList.FilterStep = undefined;
    var n: usize = 0;
    const blur = @min(length(b.blur), @import("../core/styles.zig").max_backdrop_blur) * f.scale;
    if (blur > 0) {
        buf[n] = .{ .op = .{ .blur = .{ .x = blur, .y = blur } } };
        n += 1;
    }
    if (std.math.isFinite(b.saturate) and b.saturate != 1) {
        buf[n] = .{ .op = .{ .saturate = b.saturate } };
        n += 1;
    }
    if (std.math.isFinite(b.brightness) and b.brightness != 1) {
        buf[n] = .{ .op = .{ .brightness = b.brightness } };
        n += 1;
    }
    return f.arena.dupe(DrawList.FilterStep, buf[0..n]);
}

/// Lengths a style gives are cut to this many logical px.
pub const max_length = 4096;

/// A style's length: at least 0, at most `max_length`; NaN and
/// infinities 0.
fn length(v: f32) f32 {
    return if (v > 0 and std.math.isFinite(v)) @min(v, max_length) else 0;
}

/// A style's offset: finite, within ±`max_length`; else 0.
fn offsetOf(v: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, -max_length, max_length) else 0;
}

/// Draws a widget's box `rect` (pixels) with corners `radii` as `look`
/// says (#952): its outer shadows (the last listed lowest, CSS's order),
/// its background (`fill` when it has none; a solid one a `rect`
/// command, a gradient a path), its inset shadows, its border. An edge
/// of the widget's own goes after it, when `look.border` is null.
pub fn paintBox(f: *Ui.Frame, rect: Rect, radii: Radii, look: Look, fill: ?Color) error{OutOfMemory}!void {
    if (!(rect.w > 0 and rect.h > 0)) return;
    const s = f.scale;
    var k = look.shadows.len;
    while (k > 0) {
        k -= 1;
        const sh = look.shadows[k];
        if (sh.inset) continue;
        const moved: Rect = .{ .x = rect.x + @round(offsetOf(sh.x) * s), .y = rect.y + @round(offsetOf(sh.y) * s), .w = rect.w, .h = rect.h };
        try f.draw(.{ .shadow = .{ .bounds = moved, .color = sh.color, .blur = length(sh.blur) * s, .spread = length(sh.spread) * s, .radius = radii } });
    }
    const background: ?Style.Paint = if (look.background) |p| switch (p) {
        .solid => p,
        inline else => |g| if (g.stops.len > 0) p else null,
    } else null;
    // A backdrop: the box a group over what's beneath, frosted, its
    // paint over that in place of `under`.
    const frost = if (look.backdrop) |b| try frostSteps(f, b) else &.{};
    // In a state's opacity group the frost goes just before it, at that
    // opacity: inside, it would frost the group's empty layer.
    var frost_open = false;
    if (frost.len > 0) {
        const buf = try f.arena.create([18]path.Segment);
        const clip: path.Path = .{ .segments = path.roundedRect(buf, rect, radii), .paint = .{ .solid = .hex(0xffffff) } };
        if (fadeAt(f, look.fade)) |fd| {
            try f.list.commands.insertSlice(f.arena, fd.at, &.{ .{ .push_group = .{ .bounds = rect, .clip = clip, .backdrop = frost, .opacity = fd.opacity } }, .pop_group });
        } else {
            try f.draw(.{ .push_group = .{ .bounds = rect, .clip = clip, .backdrop = frost } });
            frost_open = true;
        }
    } else if (background != null) if (look.under) |c| try f.draw(.{ .rect = .{ .bounds = rect, .color = c, .radius = radii } });
    if (background) |p| switch (p) {
        .solid => |c| try f.draw(.{ .rect = .{ .bounds = rect, .color = c, .radius = radii } }),
        else => {
            const buf = try f.arena.create([18]path.Segment);
            try f.draw(.{ .path = .{ .segments = path.roundedRect(buf, rect, radii), .paint = try paintAt(f, p, rect) } });
        },
    } else if (fill) |c| try f.draw(.{ .rect = .{ .bounds = rect, .color = c, .radius = radii } });
    // #1156: the layers over it, first lowest.
    for (look.layers[0..@min(look.layers.len, Style.max_layers)]) |p| switch (p) {
        .solid => |c| try f.draw(.{ .rect = .{ .bounds = rect, .color = c, .radius = radii } }),
        inline else => |g| if (g.stops.len > 0) {
            const buf = try f.arena.create([18]path.Segment);
            try f.draw(.{ .path = .{ .segments = path.roundedRect(buf, rect, radii), .paint = try paintAt(f, p, rect) } });
        },
    };
    if (background != null) if (look.overlay) |c| try f.draw(.{ .rect = .{ .bounds = rect, .color = c, .radius = radii } });
    k = look.shadows.len;
    while (k > 0) {
        k -= 1;
        const sh = look.shadows[k];
        if (!sh.inset) continue;
        try f.draw(.{ .shadow = .{ .bounds = rect, .color = sh.color, .blur = length(sh.blur) * s, .spread = length(sh.spread) * s, .radius = radii, .inset = .{ .x = @round(offsetOf(sh.x) * s), .y = @round(offsetOf(sh.y) * s) } } });
    }
    if (look.border) |b| try paintBorder(f, rect, radii, b);
    if (frost_open) try f.draw(.pop_group);
}

/// `fade` when its group is still where it began: the same list, no
/// transform opened since.
fn fadeAt(f: *const Ui.Frame, fade: ?FadeGroup) ?FadeGroup {
    const fd = fade orelse return null;
    if (fd.layers != f.open_layers.items.len or fd.transforms != f.transforms.items.len) return null;
    const cmds = f.list.commands.items;
    if (fd.at >= cmds.len or cmds[fd.at] != .push_group or cmds[fd.at].push_group.opacity != fd.opacity) return null;
    return fd;
}

/// How far past its box `shadows` reach, in pixels (their offset,
/// spread and 3 sigma of blur): a popup's margin on a surface of its
/// own.
pub fn shadowReach(f: *const Ui.Frame, shadows: []const Style.Shadow) f32 {
    var r: f32 = 0;
    for (shadows) |sh| if (!sh.inset) {
        r = @max(r, (@max(@abs(offsetOf(sh.x)), @abs(offsetOf(sh.y))) + length(sh.spread) + 1.5 * length(sh.blur)) * f.scale);
    };
    return @ceil(r);
}

/// A border's width in pixels: none for 0, else at least one, whole.
fn borderWidth(f: *const Ui.Frame, w: f32) f32 {
    const l = length(w);
    return if (l > 0) @max(1, @round(l * f.scale)) else 0;
}

/// `b` inside `rect`: one width and a color a `border` command; else
/// the box less its inside, each side inset by its width and each inner
/// corner's radius less the wider side beside it: the inside wound the
/// other way, so where a side of no width puts the two edges on each
/// other they cancel exactly (even-odd would count a half-covered pixel
/// twice, a seam).
fn paintBorder(f: *Ui.Frame, rect: Rect, radii: Radii, b: Style.Border) error{OutOfMemory}!void {
    const w = if (b.sides) |sd| sd else @as([4]f32, @splat(b.width));
    const top = borderWidth(f, w[0]);
    const right = borderWidth(f, w[1]);
    const bottom = borderWidth(f, w[2]);
    const left = borderWidth(f, w[3]);
    if (top + right + bottom + left == 0) return;
    if (top == right and top == bottom and top == left and b.paint == .solid)
        return f.draw(.{ .border = .{ .bounds = rect, .color = b.paint.solid, .width = top, .radius = radii } });
    const buf = try f.arena.create([36]path.Segment);
    const outer = path.roundedRect(buf[0..18], rect, radii).len;
    const in: Rect = .{ .x = rect.x + left, .y = rect.y + top, .w = rect.w - left - right, .h = rect.h - top - bottom };
    const fit = @import("../render/software.zig").fitRadii(rect, radii);
    const inner_radii: Radii = .{
        .top_left = @max(0, fit.top_left - @max(left, top)),
        .top_right = @max(0, fit.top_right - @max(right, top)),
        .bottom_right = @max(0, fit.bottom_right - @max(right, bottom)),
        .bottom_left = @max(0, fit.bottom_left - @max(left, bottom)),
    };
    var hole_buf: [18]path.Segment = undefined;
    const hole = path.roundedRect(&hole_buf, in, inner_radii);
    const back = reverse(hole, buf[outer..][0..hole.len]);
    const paint: path.Paint = switch (b.paint) {
        .solid => |c| .{ .solid = c },
        else => try paintAt(f, b.paint, rect),
    };
    try f.draw(.{ .path = .{ .segments = buf[0 .. outer + back.len], .paint = paint } });
}

/// `segs`, one closed contour of a move, lines and cubics and a close
/// (`path.roundedRect`'s), wound the other way, into `out`.
fn reverse(segs: []const path.Segment, out: []path.Segment) []const path.Segment {
    if (segs.len < 2) return out[0..0];
    const start = segs[0].move;
    const n = segs.len - 2; // less the move and the close
    out[0] = .{ .move = start };
    var k = n;
    while (k > 0) : (k -= 1) {
        const before = if (k == 1) start else switch (segs[k - 1]) {
            .line => |p| p,
            .cubic => |c| c.to,
            else => unreachable,
        };
        out[n - k + 1] = switch (segs[k]) {
            .line => .{ .line = before },
            .cubic => |c| .{ .cubic = .{ .c1 = c.c2, .c2 = c.c1, .to = before } },
            else => unreachable,
        };
    }
    out[n + 1] = .close;
    return out[0 .. n + 2];
}

/// A style's paint at `rect` (pixels), its stops copied into the
/// frame's arena (at most `Style.max_stops`, offsets held to 0..1): a
/// linear one along its angle (non-finite: 180, top to bottom), its
/// line as long as CSS's so the corners take the end stops; a radial
/// one a circle around its center, its radius a fraction of half the
/// box's diagonal.
fn paintAt(f: *Ui.Frame, p: Style.Paint, rect: Rect) error{OutOfMemory}!path.Paint {
    const given = switch (p) {
        .solid => |c| return .{ .solid = c },
        .linear => |g| g.stops,
        .radial => |g| g.stops,
        .conic => |g| g.stops,
    };
    const stops = try f.arena.dupe(path.Stop, given[0..@min(given.len, Style.max_stops)]);
    for (stops) |*st| st.offset = if (st.offset >= 0) @min(st.offset, 1) else 0;
    const cx = rect.x + rect.w / 2;
    const cy = rect.y + rect.h / 2;
    return switch (p) {
        .solid => unreachable,
        .linear => |g| blk: {
            const deg = if (std.math.isFinite(g.angle)) g.angle else 180;
            const a = std.math.degreesToRadians(@mod(deg, 360));
            const dx = @sin(a);
            const dy = -@cos(a);
            const half = (@abs(rect.w * dx) + @abs(rect.h * dy)) / 2;
            break :blk .{ .linear = .{ .from = .{ .x = cx - dx * half, .y = cy - dy * half }, .to = .{ .x = cx + dx * half, .y = cy + dy * half }, .gradient = .{ .stops = stops, .space = g.space } } };
        },
        .radial => |g| blk: {
            const fx = if (std.math.isFinite(g.center.x)) std.math.clamp(g.center.x, -16, 16) else 0.5;
            const fy = if (std.math.isFinite(g.center.y)) std.math.clamp(g.center.y, -16, 16) else 0.5;
            const r = if (std.math.isFinite(g.radius)) std.math.clamp(g.radius, 0, 16) else 1;
            break :blk .{ .radial = .{ .center = .{ .x = rect.x + rect.w * fx, .y = rect.y + rect.h * fy }, .radius = r * @sqrt(rect.w * rect.w + rect.h * rect.h) / 2, .gradient = .{ .stops = stops, .space = g.space } } };
        },
        .conic => |g| blk: {
            const fx = if (std.math.isFinite(g.center.x)) std.math.clamp(g.center.x, -16, 16) else 0.5;
            const fy = if (std.math.isFinite(g.center.y)) std.math.clamp(g.center.y, -16, 16) else 0.5;
            const deg = if (std.math.isFinite(g.angle)) @mod(g.angle, 360) else 0;
            // CSS's 0 is up: −90° from +x.
            break :blk .{ .conic = .{ .center = .{ .x = rect.x + rect.w * fx, .y = rect.y + rect.h * fy }, .angle = std.math.degreesToRadians(deg - 90), .gradient = .{ .stops = stops, .space = g.space } } };
        },
    };
}

/// The smallest target a control takes, in logical px: WCAG 2.2's 2.5.8
/// (AA), which `zui.testing.audit` checks.
pub const min_target = 24;

/// The height of a one-line control (button, text field): a line of body
/// text and the theme's small spacing above and below, whole pixels;
/// taller when the theme's `control_height` says (#841).
pub fn controlHeight(f: *const Ui.Frame) f32 {
    const size = f.theme.text_sizes.body * f.scale;
    const line = if (f.faces.len > 0) measure.lineMetrics(f.faces[0].font, size).height else size * 1.25;
    return @max(@ceil(line + 2 * f.theme.spacing.sm * f.scale), @round(f.theme.control_height * f.scale));
}

/// Content of a fixed size, for layout (`layout.Content`).
pub fn fixedContent(f: *Ui.Frame, w: f32, h: f32) error{OutOfMemory}!layout.Content {
    const c = try f.arena.create(f32);
    c.* = h;
    return .{ .ctx = c, .max_width = w, .min_width = w, .height = heightOf };
}

fn heightOf(ctx: *const anyopaque, _: f32) f32 {
    return @as(*const f32, @ptrCast(@alignCast(ctx))).*;
}

/// 0..1, gliding toward 1 while `on` and 0 while not, on the kit's
/// transition (`animate.transition`): a hover color fading, a check
/// coming. `key` is an id of its own (`Id.of(id, @src(), n)`).
pub fn transition(f: *Ui.Frame, key: Id, on: bool) error{OutOfMemory}!f32 {
    return glide(f, key, if (on) 1 else 0);
}

/// `target`, reached on the kit's transition from where the value was
/// (a place sliding: a tab's underline). `key` as for `transition`.
pub fn glide(f: *Ui.Frame, key: Id, target: f32) error{OutOfMemory}!f32 {
    return f.animate(key, target, animate.transition) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
}

/// A control's background: control, fading to control_hover while it's
/// under the pointer or held (`transition`). `id` is the control's.
pub fn hoverFill(f: *Ui.Frame, id: Id, i: Interaction) error{OutOfMemory}!Color {
    const c = f.theme.colors;
    return c.control.mix(c.control_hover, try transition(f, .of(id, @src(), 0), i.hovered or i.active));
}

/// 0 the first frame `key` is asked for, rising to 1 on the kit's
/// transition: what's just appeared fading in (`beginFade`). Asked for
/// every frame it shows; left out a frame, it starts over.
pub fn appear(f: *Ui.Frame, key: Id) error{OutOfMemory}!f32 {
    return f.animateFrom(key, 0, 1, animate.transition) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable,
    };
}

/// Draws what comes until its `end` at opacity `t` (0..1), within
/// `area`: a group (`push_group`) while `t` is short of 1, nothing at 1,
/// so a settled widget draws as it would without it.
pub fn beginFade(f: *Ui.Frame, area: Rect, t: f32) error{OutOfMemory}!Fade {
    if (t >= 1) return .{ .f = f, .began = false };
    const k = if (t > 0) t else 0;
    try f.draw(.{ .push_group = .{ .bounds = area, .opacity = @intFromFloat(@round(255 * k)) } });
    return .{ .f = f, .began = true };
}

/// A fade `beginFade` started.
pub const Fade = struct {
    f: *Ui.Frame,
    /// Whether a group was pushed (`t` short of 1).
    began: bool,

    /// Ends the fade.
    pub fn end(d: Fade) error{OutOfMemory}!void {
        if (d.began) try d.f.draw(.pop_group);
    }
};

/// `r` grown by `d` on every side: a shadow's reach.
pub fn grow(r: Rect, d: f32) Rect {
    return .{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
}

/// Draws a disclosure chevron centred on `cx`, `cy` (pixels): pointing
/// right (`>`) at `t` 0, turned a quarter clockwise to point down (`v`)
/// at 1 (a list's tree rows, an expander's header). In a right-to-left
/// frame it points left (`<`) at 0 and turns the other way.
pub fn chevron(f: *Ui.Frame, cx: f32, cy: f32, t: f32, color: Color) error{OutOfMemory}!void {
    const d = @round(3 * f.scale);
    const width = @max(1, @round(1.5 * f.scale));
    // Exact at the ends: a settled chevron lands on the same pixels.
    const q = if (t > 0) @min(t, 1) else 0; // NaN is 0
    const cos: f32 = if (q == 0) 1 else if (q == 1) 0 else @cos(q * std.math.pi / 2);
    const sin: f32 = if (q == 0) 0 else if (q == 1) 1 else @sin(q * std.math.pi / 2);
    const ends = [3][2]f32{ .{ -d / 2, -d }, .{ d / 2, 0 }, .{ -d / 2, d } };
    // Right to left: pointing left, turning the other way, so open it
    // points down the same.
    const m: f32 = if (f.direction == .rtl) -1 else 1;
    var p: [3]@import("../render/DrawList.zig").Point = undefined;
    for (ends, &p) |e, *pt| pt.* = .{ .x = cx + m * (e[0] * cos - e[1] * sin), .y = cy + e[0] * sin + e[1] * cos };
    // Past half way drawn from the other end: as a list drew its open
    // chevron, pixel for pixel.
    if (q > 0.5) std.mem.swap(@TypeOf(p[0]), &p[0], &p[2]);
    for (0..2) |k| try f.draw(.{ .line = .{ .from = p[k], .to = p[k + 1], .width = width, .color = color } });
}

/// The letters of `text` that `query` matches (`fuzzy.positions`), in
/// the accent, for a label's `highlight`: what the palette and the
/// combobox show of a filter. Empty when it doesn't match; in the arena.
pub fn matched(f: *Ui.Frame, query: []const u8, text: []const u8) error{OutOfMemory}![]const text_run.Colored {
    const at = try fuzzy.positions(f.arena, query, text) orelse return &.{};
    const lit = try f.arena.alloc(text_run.Colored, at.len);
    for (at, lit) |b, *h| h.* = .{ .start = @intCast(b), .end = @intCast(b + zui_utf8.decode(text[b..]).len), .color = f.theme.colors.accent };
    return lit;
}

/// The part of `rect` that shows: in the window (in a popup on a surface
/// of its own, its box where the system put it, which may pass the
/// window's edge) and in the clip drawing is cut to now (in a layer,
/// its own clips); null when none does.
pub fn visible(f: *const Ui.Frame, rect: Rect) ?Rect {
    var x0: f32 = 0;
    var y0: f32 = 0;
    var x1 = f.width;
    var y1 = f.height;
    const open = f.open_layers.items;
    const from = if (open.len > 0) open[open.len - 1].clips_from else 0;
    if (open.len > 0) {
        const key = f.layers.items[open[open.len - 1].index].popup;
        if (key != 0) if (f.popupPlace(key)) |pl| {
            const b = pl.box orelse return null; // closed, or not placed yet
            x0 = b.x;
            y0 = b.y;
            x1 = b.x + b.w;
            y1 = b.y + b.h;
        };
    }
    // The window (or popup) is in the window's pixels; inside a
    // transform, rects and clips are where they're laid out: the window
    // taken back there (a picture laid out off it, moved into it).
    if (f.openTransform()) |t| {
        const inv = t.inverse() orelse return null;
        const back = transform.rectThrough(inv, .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 });
        x0 = back.x;
        y0 = back.y;
        x1 = back.x + back.w;
        y1 = back.y + back.h;
    }
    if (f.clips.items.len > from) {
        const c = f.clips.items[f.clips.items.len - 1];
        x0 = @max(x0, c.x);
        y0 = @max(y0, c.y);
        x1 = @min(x1, c.x + c.w);
        y1 = @min(y1, c.y + c.h);
    }
    x0 = @max(x0, rect.x);
    y0 = @max(y0, rect.y);
    x1 = @min(x1, rect.x + rect.w);
    y1 = @min(y1, rect.y + rect.h);
    if (!(x0 < x1 and y0 < y1)) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Whether `rect`, its node just described, shows: in the window, not
/// clipped away. Off it, nothing that moves or changes with time asks
/// for frames: scrolled back, it is built again anyway.
pub fn onScreen(f: *const Ui.Frame, rect: Rect) bool {
    const nodes = f.semantics.nodes.items;
    if (nodes.len > 0 and nodes[nodes.len - 1].state.clipped) return false;
    return visible(f, rect) != null;
}

/// How long a caret blinks after the last input (ms) before it holds
/// still, as GTK's `gtk-cursor-blink-timeout` (10 s): an idle window
/// asks for no frames.
// ponytail: GTK's default, not the desktop's `cursor-blink-timeout`;
// read it with the other settings if someone changes theirs.
pub const blink_timeout_ms = 10_000;
/// One blink, on and off (ms), when the desktop doesn't say: GTK's
/// `gtk-cursor-blink-time`.
pub const blink_ms = 1200;

/// A caret's blink, kept by its widget across frames (in its state):
/// zui's text fields and text areas use it, and so can an app drawing
/// its own caret (`caretBlink`).
pub const CaretBlink = struct {
    /// When the blink started (`Frame.time_ms`): focus or the last
    /// input. Null while unfocused.
    from: ?i64 = null,

    /// Each frame: whether the caret is there (`focused`) and whether
    /// the frame took input for it (the blink starts over, on).
    pub fn track(b: *CaretBlink, f: *const Ui.Frame, focused: bool, input: bool) void {
        if (!focused) {
            b.from = null;
        } else if (input or b.from == null) b.from = f.time_ms;
    }

    /// Whether the caret shows now, focused: it blinks (`Frame.system`'s
    /// caret blink and time; GTK's defaults when the desktop doesn't
    /// say) for `blink_timeout_ms` after `from`, the window focused and
    /// nothing `selected`; else it holds still. Asks for a frame at the
    /// next change. GTK 4 blinks under reduced motion too (gtktext.c
    /// reads only `gtk-cursor-blink`), and so does this: turning blinking
    /// off is its own setting.
    pub fn shown(b: CaretBlink, f: *Ui.Frame, selected: bool) bool {
        const from = b.from orelse f.time_ms;
        const period: i64 = f.system.caret_blink_ms orelse blink_ms;
        const half = @divTrunc(period, 2);
        if (!(f.system.caret_blink orelse true) or !f.focused or selected or half <= 0) return true;
        const elapsed = @max(0, f.time_ms - from);
        if (elapsed >= blink_timeout_ms) return true;
        const next: u32 = @intCast(@min(half - @mod(elapsed, half), blink_timeout_ms - elapsed));
        f.redrawIn(next);
        return @mod(@divTrunc(elapsed, half), 2) == 0;
    }
};

/// `b.track` then, when `focused`, `b.shown`: whether to draw the caret
/// this frame, blinking as zui's text fields do. Call it once a frame
/// for a caret an app draws itself; `input` when the frame took typing,
/// a key or a click for it, `selected` while text is selected.
pub fn caretBlink(f: *Ui.Frame, b: *CaretBlink, focused: bool, input: bool, selected: bool) bool {
    b.track(f, focused, input);
    return focused and b.shown(f, selected);
}

test "#642: an app's own caret blinks as a text field's: on at input, half a period each way, still after 10 s or unfocused" {
    const testing = std.testing;
    const t_ui = @import("test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.system.caret_blink_ms = 1000;
    var b: CaretBlink = .{};
    const at = struct {
        fn frame(tt: *t_ui.TestUi, bl: *CaretBlink, ms: i64, focused: bool, input: bool, selected: bool) !struct { bool, ?u32 } {
            tt.ui.clock_ms = ms;
            var f = try tt.frame(100, 100, 1);
            defer f.end() catch {};
            const on = caretBlink(&f, bl, focused, input, selected);
            return .{ on, f.redraw_in };
        }
    }.frame;
    try testing.expectEqual(.{ true, 500 }, try at(&t, &b, 10_000, true, true, false));
    try testing.expectEqual(.{ false, 500 }, try at(&t, &b, 10_500, true, false, false));
    try testing.expectEqual(.{ false, 300 }, try at(&t, &b, 10_700, true, false, false));
    try testing.expectEqual(.{ true, 500 }, try at(&t, &b, 10_800, true, true, false)); // input: on again
    try testing.expectEqual(.{ true, null }, try at(&t, &b, 20_800, true, false, false)); // 10 s idle: still
    try testing.expectEqual(.{ true, null }, try at(&t, &b, 20_900, true, true, true)); // a selection: still
    try testing.expectEqual(.{ false, null }, try at(&t, &b, 21_000, false, false, false)); // unfocused: none
    try testing.expectEqual(null, b.from);
    try testing.expectEqual(.{ true, 500 }, try at(&t, &b, 30_000, true, false, false)); // focused again: from now
}

test "#440: a chevron points right closed, left in a right-to-left frame; down open either way" {
    const testing = std.testing;
    const t_ui = @import("test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const black: Color = .{ .r = 0, .g = 0, .b = 0 };
    for ([_]@TypeOf(t.ui.direction){ .ltr, .rtl }) |dir| {
        t.ui.direction = dir;
        var f = try t.frame(100, 100, 1);
        try chevron(&f, 50, 50, 0, black);
        try chevron(&f, 50, 50, 1, black);
        const c = f.list.commands.items;
        // Closed: the tip is the first line's end.
        const tip = c[0].line.to;
        try testing.expectEqual(dir == .rtl, tip.x < 50);
        try testing.expectApproxEqAbs(50, tip.y, 0.01);
        // Open: pointing down.
        try testing.expect(c[2].line.to.y > 50);
        try testing.expectApproxEqAbs(50, c[2].line.to.x, 0.01);
        try f.end();
    }
}

test "#841: the theme's control height sets every control's height; a style sets it for a region; 0 keeps it from the text" {
    const t_ui = @import("test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 2);
    const from_text = controlHeight(&f);
    try std.testing.expect(from_text < 2 * 36);
    try f.pushStyle(.{ .control_height = 36 });
    try std.testing.expectEqual(2 * 36, controlHeight(&f));
    f.pop();
    try std.testing.expectEqual(from_text, controlHeight(&f));
    // Never shorter than the text's line.
    try f.pushStyle(.{ .control_height = 4 });
    try std.testing.expectEqual(from_text, controlHeight(&f));
    f.pop();
    try f.end();
}

/// #960's scene: a control of each family, a text field and a button
/// after them.
const FocusScene = struct {
    t: @import("test_ui.zig").TestUi = undefined,
    f: Ui.Frame = undefined,
    tab: usize = 0,
    seg: usize = 0,
    checked: bool = false,
    row: usize = 0,
    day: ?@import("../time/time.zig").PlainDate = .{ .year = 2026, .month = 12, .day = 9 },
    text: std.ArrayList(u8) = .empty,
    /// Given the focus by the app (`Frame.focus`) at the frame's end.
    focus_to: ?Id = null,

    fn init(s: *FocusScene) !void {
        s.* = .{};
        try s.t.init();
        s.t.ui.reduced_motion = true;
    }

    fn deinit(s: *FocusScene) void {
        s.text.deinit(std.testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *FocusScene) !void {
        const w = @import("widgets.zig");
        s.f = try s.t.frame(800, 600, 1);
        const f = &s.f;
        _ = try w.button(f, @src(), .{ .x = 10, .y = 10, .w = 80, .h = 24 }, "One", .{});
        _ = try w.button(f, @src(), .{ .x = 10, .y = 40, .w = 80, .h = 24 }, "Two", .{});
        _ = try w.tabs(f, @src(), .{ .x = 10, .y = 80, .w = 200, .h = 30 }, &.{ "Tab A", "Tab B" }, &s.tab, .{});
        _ = try w.segmented(f, @src(), .{ .x = 10, .y = 120, .w = 200, .h = 30 }, &.{ "Seg A", "Seg B" }, &s.seg, .{});
        _ = try w.checkbox(f, @src(), .{ .x = 10, .y = 160, .w = 200, .h = 24 }, "Wrap", &s.checked, .{});
        var l = try w.beginList(f, @src(), .{ .x = 10, .y = 200, .w = 200, .h = 100 }, 3, &s.row, .{});
        while (try l.next()) |r| try f.describe(.{ .role = .label, .label = "Row", .bounds = r.rect });
        _ = try l.end();
        _ = try w.calendar(f, @src(), .{ .x = 300, .y = 10, .w = 300, .h = 300 }, &s.day, .{ .today = .{ .year = 2026, .month = 12, .day = 9 } });
        _ = try w.textInput(f, @src(), .{ .x = 10, .y = 320, .w = 200, .h = 30 }, std.testing.allocator, &s.text, .{ .label = "Name" });
        if (s.focus_to) |id| f.focus(id);
        s.focus_to = null;
        try f.end();
    }

    fn bounds(s: *const FocusScene, role: @import("../core/semantics.zig").Role, label: []const u8) Rect {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n.bounds;
        std.debug.panic("no {t} {s}", .{ role, label });
    }

    fn clickOn(s: *FocusScene, r: Rect) void {
        @import("test_ui.zig").click(&s.t.ui, r.x + r.w / 2, r.y + r.h / 2);
    }

    /// Whether the focused node is `label`.
    fn focusedIs(s: *const FocusScene, label: []const u8) bool {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) return std.mem.eql(u8, n.label, label);
        return false;
    }
};

test "#960: a click focuses a button without its ring; Tab shows it on the next; a click hides it again" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    s.clickOn(s.bounds(.button, "One"));
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try std.testing.expect(s.focusedIs("Two"));
    try std.testing.expect(t_ui.ringed(&s.f, s.bounds(.button, "Two")));
    s.clickOn(s.bounds(.button, "One"));
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
}

test "#960: tabs, segments, checkboxes, list rows and calendar days: no ring after a click, a ring after a key, none after a click again" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const Case = struct { role: @import("../core/semantics.zig").Role, label: []const u8 };
    const cases = [_]Case{
        .{ .role = .tab, .label = "Tab A" },
        .{ .role = .radio, .label = "Seg A" },
        .{ .role = .checkbox, .label = "Wrap" },
        .{ .role = .label, .label = "Row" }, // in the first row
        .{ .role = .gridcell, .label = "Wednesday 9 December 2026" },
    };
    for (cases) |c| {
        const r = s.bounds(c.role, c.label);
        s.clickOn(r);
        try s.frame();
        std.testing.expect(!t_ui.ringed(&s.f, null)) catch |e| {
            std.debug.print("{s}: ringed after a click\n", .{c.label});
            return e;
        };
        // A key that moves nothing (Escape): the keyboard is in use.
        t_ui.key(&s.t.ui, .escape);
        try s.frame();
        std.testing.expect(t_ui.ringed(&s.f, r)) catch |e| {
            std.debug.print("{s}: no ring after a key\n", .{c.label});
            return e;
        };
        s.clickOn(r);
        try s.frame();
        try std.testing.expect(!t_ui.ringed(&s.f, null));
    }
}

test "#960: a modifier pressed alone keeps the ring hidden; the app moving the focus keeps the flag as it is" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const one = s.bounds(.button, "One");
    s.clickOn(one);
    try s.frame();
    for ([_]Key{ .shift_left, .control_right, .alt_left, .super_left, .alt_gr }) |k| {
        t_ui.key(&s.t.ui, k);
        try s.frame();
        try std.testing.expect(!t_ui.ringed(&s.f, null));
    }
    // The app gives the focus to Two (after a click): still hidden.
    s.focus_to = s.f.semantics.nodes.items[1].id;
    try s.frame();
    try s.frame();
    try std.testing.expect(s.focusedIs("Two"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
    // After a key, an app's move shows it.
    t_ui.key(&s.t.ui, .escape);
    s.focus_to = s.f.semantics.nodes.items[0].id;
    try s.frame();
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(t_ui.ringed(&s.f, one));
}

test "#960: two events in one frame: a click then Tab shows the ring, Tab then a click hides it" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const one = s.bounds(.button, "One");
    s.clickOn(one);
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try std.testing.expect(s.focusedIs("Two"));
    try std.testing.expect(t_ui.ringed(&s.f, s.bounds(.button, "Two")));
    t_ui.key(&s.t.ui, .tab);
    s.clickOn(one);
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
    // A right press (a context menu's) hides it too, the focus kept.
    t_ui.key(&s.t.ui, .escape);
    try s.frame();
    try std.testing.expect(t_ui.ringed(&s.f, one));
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = true, .x = 700, .y = 500 } });
    s.t.ui.addEvent(.{ .pointer_button = .{ .button = .right, .pressed = false, .x = 700, .y = 500 } });
    try s.frame();
    try std.testing.expect(s.focusedIs("One"));
    try std.testing.expect(!t_ui.ringed(&s.f, null));
}

test "#960: a text field keeps its focused edge after a click" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frame();
    const r = s.bounds(.text_input, "Name");
    s.clickOn(r);
    try s.frame();
    try std.testing.expect(s.focusedIs("Name"));
    try std.testing.expect(t_ui.ringed(&s.f, r));
}

test "#960: Ui.focus_visible always: the ring shows after a click too" {
    const t_ui = @import("test_ui.zig");
    var s: FocusScene = undefined;
    try s.init();
    defer s.deinit();
    s.t.ui.focus_visible = .always;
    try s.frame();
    s.clickOn(s.bounds(.button, "One"));
    try s.frame();
    try std.testing.expect(t_ui.ringed(&s.f, s.bounds(.button, "One")));
}

const tst = std.testing;
const t952 = struct {
    const t_ui = @import("test_ui.zig");
    const button_mod = @import("button.zig");
    const box: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 20 };
    // Under the dark theme's text, readable.
    const stops = [_]path.Stop{ .{ .offset = 0, .color = .hex(0x313244) }, .{ .offset = 1, .color = .hex(0x1e1e2e) } };

    /// One button, from one call site: one id.
    fn ok(f: *Ui.Frame, at: Rect, style: Style) !bool {
        return button_mod.button(f, @src(), at, "OK", .{ .style = style });
    }

    /// Whether `f` draws a gradient paint.
    fn gradient(f: *const Ui.Frame) bool {
        for (f.list.commands.items) |c| if (c == .path and c.path.paint != .solid) return true;
        return false;
    }

    fn painted(t: *t_ui.TestUi, look: Look, fill: ?Color) !Ui.Frame {
        var f = try t.frame(200, 100, 1);
        try paintBox(&f, box, .all(4), look, fill);
        return f;
    }
};

test "#952: a linear background is a path of the rounded box, its line along the angle as CSS's, the corners on the end stops" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Want = struct { angle: f32, from: path.Point, to: path.Point };
    const h2 = std.math.sqrt1_2;
    // 45 degrees on 100 x 20: the line half (100 + 20) / sqrt 2 / 2 long.
    const half45: f32 = (100 + 20) * @as(f32, h2) / 2;
    for ([_]Want{
        .{ .angle = 180, .from = .{ .x = 60, .y = 10 }, .to = .{ .x = 60, .y = 30 } },
        .{ .angle = 90, .from = .{ .x = 10, .y = 20 }, .to = .{ .x = 110, .y = 20 } },
        .{ .angle = 0, .from = .{ .x = 60, .y = 30 }, .to = .{ .x = 60, .y = 10 } },
        .{ .angle = 45, .from = .{ .x = 60 - half45 * h2, .y = 20 + half45 * h2 }, .to = .{ .x = 60 + half45 * h2, .y = 20 - half45 * h2 } },
        .{ .angle = 450, .from = .{ .x = 10, .y = 20 }, .to = .{ .x = 110, .y = 20 } },
        .{ .angle = std.math.nan(f32), .from = .{ .x = 60, .y = 10 }, .to = .{ .x = 60, .y = 30 } },
        .{ .angle = std.math.inf(f32), .from = .{ .x = 60, .y = 10 }, .to = .{ .x = 60, .y = 30 } },
    }) |w| {
        const f = try T.painted(&t, .{ .background = .{ .linear = .{ .angle = w.angle, .stops = &T.stops } } }, .hex(0x123456));
        try tst.expectEqual(null, T.t_ui.first(&f, .rect)); // the paint, not the fill
        const p = T.t_ui.first(&f, .path).?;
        var buf: [18]path.Segment = undefined;
        try tst.expectEqualSlices(path.Segment, path.roundedRect(&buf, T.box, .all(4)), p.segments);
        const lin = p.paint.linear;
        try tst.expectApproxEqAbs(w.from.x, lin.from.x, 1e-3);
        try tst.expectApproxEqAbs(w.from.y, lin.from.y, 1e-3);
        try tst.expectApproxEqAbs(w.to.x, lin.to.x, 1e-3);
        try tst.expectApproxEqAbs(w.to.y, lin.to.y, 1e-3);
        try tst.expectEqualSlices(path.Stop, &T.stops, lin.gradient.stops);
        try tst.expect(lin.gradient.stops.ptr != &T.stops); // copied: the app's may go
    }
    // A radial one: a circle from its center, the radius a fraction of
    // half the diagonal.
    const f = try T.painted(&t, .{ .background = .{ .radial = .{ .center = .{ .x = 0, .y = 1 }, .radius = 0.5, .stops = &T.stops } } }, null);
    const r = T.t_ui.first(&f, .path).?.paint.radial;
    try tst.expectEqual(path.Point{ .x = 10, .y = 30 }, r.center);
    try tst.expectApproxEqAbs(@sqrt(@as(f32, 100 * 100 + 20 * 20)) / 4, r.radius, 1e-3);
}

test "#1156: layers over the background, first lowest; a conic one round the box from the top; helpers" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const layers = [_]Style.Paint{ .{ .conic = .{ .stops = &T.stops } }, .{ .solid = .hexa(0xffffff20) } };
    const f = try T.painted(&t, .{ .background = .{ .solid = .hex(0x102030) }, .layers = &layers }, .hex(0x222222));
    const cmds = f.list.commands.items;
    try tst.expectEqual(3, cmds.len);
    try tst.expectEqual(Color.hex(0x102030), cmds[0].rect.color);
    const c = cmds[1].path.paint.conic;
    try tst.expectApproxEqAbs(@as(f32, -std.math.pi / 2.0), c.angle, 1e-5);
    try tst.expectApproxEqAbs(T.box.x + T.box.w / 2, c.center.x, 1e-4);
    try tst.expectEqual(Color.hexa(0xffffff20), cmds[2].rect.color);
    try tst.expectEqual(@as(usize, 2), Style.elevation(3).len);
    try tst.expectEqual(@as(usize, 0), Style.elevation(0).len);
    try tst.expectEqual(Style.elevation(5).ptr, Style.elevation(200).ptr);
    try tst.expectEqual(@as(f32, 8), Style.concentric(12, 4));
    try tst.expectEqual(@as(f32, 0), Style.concentric(2, 4));
    try tst.expectEqual(@as(f32, 0), Style.concentric(std.math.nan(f32), 4));
}

test "#952: a translucent paint on a popup or dialog goes over its surface, after its shadows" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const shadows = [_]Style.Shadow{.{ .y = 2, .blur = 4, .color = .hexa(0x00000040) }};
    const f = try T.painted(&t, .{ .background = .{ .solid = .hexa(0x3366ff40) }, .shadows = &shadows, .under = .hex(0x222222) }, .hex(0x222222));
    const cmds = f.list.commands.items;
    try tst.expectEqual(3, cmds.len);
    try tst.expect(cmds[0] == .shadow);
    try tst.expectEqual(Color.hex(0x222222), cmds[1].rect.color);
    try tst.expectEqual(Color.hexa(0x3366ff40), cmds[2].rect.color);
    // A popup styled so: the same.
    var open = true;
    var g = try t.frame(300, 200, 1);
    const p = (try @import("popup.zig").beginPopup(&g, @src(), &open, .{ .x = 10, .y = 10, .w = 40, .h = 20 }, 120, 60, .{ .style = .{ .background = .{ .solid = .hexa(0x3366ff40) }, .shadows = &shadows } })).?;
    try p.end();
    var under: ?usize = null;
    for (g.layers.items[g.layers.items.len - 1].list.commands.items, 0..) |c, k| if (c == .rect) {
        if (under == null) {
            try tst.expectEqual(g.theme.colors.surface, c.rect.color);
            under = k;
        } else {
            try tst.expectEqual(Color.hexa(0x3366ff40), c.rect.color);
            break;
        }
    };
    try tst.expect(under != null);
}

test "#952: a disabled styled button shows the theme's disabled fill, not its paint" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try T.button_mod.button(&f, @src(), .{ .x = 10, .y = 10, .w = 80, .h = 30 }, "OK", .{ .disabled = true, .style = .{ .background = .{ .linear = .{ .stops = &T.stops } } } });
    try tst.expectEqual(null, T.t_ui.first(&f, .path));
    try tst.expectEqual(f.theme.colors.control, T.t_ui.first(&f, .rect).?.color);
}

test "#952: a solid background is the same rect command a fill is; no look draws just the fill" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const a = try T.painted(&t, .{ .background = .{ .solid = .hex(0x336699) } }, .hex(0x123456));
    const want: @FieldType(@import("../render/DrawList.zig").Command, "rect") = .{ .bounds = T.box, .color = .hex(0x336699), .radius = .all(4) };
    try tst.expectEqual(1, a.list.commands.items.len);
    try tst.expectEqual(want, a.list.commands.items[0].rect);
    const b = try T.painted(&t, .{}, .hex(0x336699));
    try tst.expectEqual(1, b.list.commands.items.len);
    try tst.expectEqual(want, b.list.commands.items[0].rect);
    const c = try T.painted(&t, .{}, null);
    try tst.expectEqual(0, c.list.commands.items.len);
    // A gradient of no stops paints nothing: the fill shows.
    const d = try T.painted(&t, .{ .background = .{ .linear = .{ .stops = &.{} } } }, .hex(0x336699));
    try tst.expectEqual(want, d.list.commands.items[0].rect);
}

test "#952: a border of per-side widths is the box less its inside, each side its width, an inner corner its radius less the wider side" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const red: Color = .hex(0xe01b24);
    var f = try t.frame(120, 40, 1);
    const sq: Rect = .{ .x = 10, .y = 10, .w = 40, .h = 20 };
    try paintBox(&f, sq, .{}, .{ .border = .{ .sides = .{ 1, 4, 2, 8 }, .paint = .{ .solid = red } } }, null);
    const p = T.t_ui.first(&f, .path).?;
    try tst.expectEqual(path.FillRule.non_zero, p.rule);
    const b = try t.render(&f);
    defer tst.allocator.free(b.pixels);
    const bg = b.pixels[0];
    const ink = b.pixels[20 * b.stride + 10];
    try tst.expect(ink != bg);
    // Across the middle row: 8 px of left edge, the inside, 4 px of right.
    for (10..50) |x| {
        const want = x < 18 or x >= 46;
        try tst.expectEqual(want, b.pixels[20 * b.stride + x] == ink);
    }
    // Down the middle column: 1 px of top, 2 of bottom.
    for (10..30) |y| {
        const want = y < 11 or y >= 28;
        try tst.expectEqual(want, b.pixels[y * b.stride + 30] == ink);
    }
    // Rounded: the hole's top-left corner is 10 less the left's 8.
    var g = try t.frame(120, 40, 1);
    try paintBox(&g, sq, .all(10), .{ .border = .{ .sides = .{ 2, 2, 2, 8 }, .paint = .{ .solid = red } } }, null);
    const segs = T.t_ui.first(&g, .path).?.segments;
    var buf: [18]path.Segment = undefined;
    const outer = path.roundedRect(&buf, sq, .all(10)).len;
    // The outer fit to 10 (20 high), the hole 16 high from y 12: its
    // top-left corner 10 - 8 = 2, so it starts 2 in from x 18.
    try tst.expectEqual(path.Segment{ .move = .{ .x = 20, .y = 12 } }, segs[outer]);
    // The wider side beside a corner takes its radius: a top of 8.
    var top8 = try t.frame(120, 40, 1);
    try paintBox(&top8, sq, .all(10), .{ .border = .{ .sides = .{ 8, 2, 2, 2 }, .paint = .{ .solid = red } } }, null);
    try tst.expectEqual(path.Segment{ .move = .{ .x = 14, .y = 18 } }, T.t_ui.first(&top8, .path).?.segments[outer]);
    // A width under a pixel is a pixel; 0 is none.
    var thin = try t.frame(120, 40, 1);
    try paintBox(&thin, sq, .{}, .{ .border = .{ .width = 0.3, .paint = .{ .solid = red } } }, null);
    try tst.expectEqual(1, T.t_ui.first(&thin, .border).?.width);
    // Sides of no width draw nothing, not even a seam where the inside's
    // edge lies on the box's (a field's bottom line, round corners).
    var z = try t.frame(120, 40, 1);
    try paintBox(&z, sq, .all(8), .{ .border = .{ .sides = .{ 0, 0, 2, 0 }, .paint = .{ .solid = red } } }, null);
    const zb = try t.render(&z);
    defer tst.allocator.free(zb.pixels);
    for (0..40) |y| for (0..120) |x| {
        if (y >= 22) continue; // the bottom line and its corners, tapering up
        try tst.expectEqual(zb.pixels[0], zb.pixels[y * zb.stride + x]);
    };
    try tst.expect(zb.pixels[29 * zb.stride + 30] != zb.pixels[0]);
    // One width and a solid paint: the border command.
    var h = try t.frame(120, 40, 2);
    try paintBox(&h, sq, .all(3), .{ .border = .{ .width = 1.5, .paint = .{ .solid = red } } }, null);
    try tst.expectEqual(@as(@FieldType(@import("../render/DrawList.zig").Command, "border"), .{ .bounds = sq, .color = red, .width = 3, .radius = .all(3) }), T.t_ui.first(&h, .border).?);
}

test "#952: shadows: outer ones under the box (the last listed lowest), moved by their offset in logical px; inset ones after its fill; damage takes their blur and spread" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const shadows = [_]Style.Shadow{
        .{ .y = 2, .blur = 4, .color = .hexa(0x00000040) },
        .{ .x = 1, .y = 6, .blur = 12, .spread = 3, .color = .hexa(0x00000020) },
        .{ .y = 1, .blur = 2, .color = .hexa(0xffffff40), .inset = true },
    };
    var f = try t.frame(200, 100, 2);
    try paintBox(&f, T.box, .all(4), .{ .shadows = &shadows }, .hex(0x336699));
    const cmds = f.list.commands.items;
    try tst.expectEqual(4, cmds.len);
    try tst.expectEqual(Color.hexa(0x00000020), cmds[0].shadow.color);
    try tst.expectEqual(Rect{ .x = 12, .y = 22, .w = 100, .h = 20 }, cmds[0].shadow.bounds);
    try tst.expectEqual(24, cmds[0].shadow.blur);
    try tst.expectEqual(6, cmds[0].shadow.spread);
    try tst.expectEqual(null, cmds[0].shadow.inset);
    try tst.expectEqual(Rect{ .x = 10, .y = 14, .w = 100, .h = 20 }, cmds[1].shadow.bounds);
    try tst.expect(cmds[2] == .rect);
    try tst.expectEqual(T.box, cmds[3].shadow.bounds);
    try tst.expectEqual(path.Point{ .x = 0, .y = 2 }, cmds[3].shadow.inset.?);
    // What a frame with them damages: the box, out to each shadow's
    // spread and 3 sigma (1.5 blur) past its offset.
    const damage = @import("../render/damage.zig");
    const region = damage.diff(&.{}, cmds, .{ .x0 = 0, .y0 = 0, .x1 = 200, .y1 = 100 }, &.{}).?;
    var all: ?damage.Area = null;
    for (region.areas[0..region.len]) |a| all = .join(all, a);
    try tst.expectEqual(0, all.?.x0); // to the window's edge
    try tst.expect(all.?.y1 >= 22 + 20 + 6 + 36);
    const one = damage.bounds(cmds[0], &.{}).?;
    try tst.expect(one.x0 <= 12 - 42 and one.x1 >= 112 + 42 and one.y0 <= 22 - 42);
    // At most `max_shadows`.
    const many: [Style.max_shadows + 2]Style.Shadow = @splat(.{ .blur = 1, .color = .hexa(0x00000010) });
    var g = try t.frame(200, 100, 1);
    const look: Look = .of(&g, .{ .shadows = &many });
    try tst.expectEqual(Style.max_shadows, look.shadows.len);
}

test "#952: hostile lengths and paints: NaN, negative and infinite widths, blurs, spreads and offsets are 0; a broken angle 180; stops past max_stops dropped, offsets held to 0..1" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const shadows = [_]Style.Shadow{
        .{ .x = nan, .y = inf, .blur = -inf, .spread = nan, .color = .hexa(0x00000040) },
        .{ .x = 1e30, .blur = 1e30, .spread = -5, .color = .hexa(0x00000040) },
    };
    var many: [Style.max_stops + 3]path.Stop = @splat(.{ .offset = 0.5, .color = .hex(0xffffff) });
    many[0].offset = nan;
    many[1].offset = -2;
    many[2].offset = 9;
    var f = try t.frame(200, 100, 1);
    try paintBox(&f, T.box, .all(4), .{
        .shadows = &shadows,
        .background = .{ .radial = .{ .center = .{ .x = nan, .y = inf }, .radius = nan, .stops = &many } },
        .border = .{ .width = nan, .paint = .{ .solid = .hex(0) } },
    }, null);
    const cmds = f.list.commands.items;
    try tst.expectEqual(3, cmds.len); // two shadows and the paint; the border none
    try tst.expectEqual(Rect{ .x = 10 + max_length, .y = 10, .w = 100, .h = 20 }, cmds[0].shadow.bounds);
    try tst.expectEqual(max_length, cmds[0].shadow.blur);
    try tst.expectEqual(0, cmds[0].shadow.spread);
    try tst.expectEqual(T.box, cmds[1].shadow.bounds);
    try tst.expectEqual(0, cmds[1].shadow.blur);
    try tst.expectEqual(0, cmds[1].shadow.spread);
    const r = cmds[2].path.paint.radial;
    try tst.expectEqual(path.Point{ .x = 60, .y = 20 }, r.center);
    try tst.expectApproxEqAbs(@sqrt(@as(f32, 100 * 100 + 20 * 20)) / 2, r.radius, 1e-3);
    try tst.expectEqual(Style.max_stops, r.gradient.stops.len);
    try tst.expectEqual(0, r.gradient.stops[0].offset);
    try tst.expectEqual(0, r.gradient.stops[1].offset);
    try tst.expectEqual(1, r.gradient.stops[2].offset);
    // An outline of no or broken width still rings (2 px); a broken
    // offset is none.
    t.ui.focus_visible = .always;
    var g = try t.frame(200, 100, 1);
    try focusOutline(&g, T.box, 0, .{ .width = nan, .offset = inf });
    try tst.expectEqual(2, T.t_ui.first(&g, .border).?.width);
    try tst.expectEqual(grow(T.box, 2), T.t_ui.first(&g, .border).?.bounds);
    // A box with no room draws nothing.
    var h = try t.frame(200, 100, 1);
    try paintBox(&h, .{ .x = 0, .y = 0, .w = nan, .h = 5 }, .{}, .{ .shadows = &shadows }, .hex(0));
    try tst.expectEqual(0, h.list.commands.items.len);
}

test "#952: a style's outline rings a keyboard focus at its width, offset and color; after a click, none; in high contrast its color the accent" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const green: Color = .hex(0x26a269);
    const style: Style = .{ .outline = .{ .width = 3, .offset = 2, .color = green } };
    const at: Rect = .{ .x = 20, .y = 20, .w = 80, .h = 30 };
    var f = try t.frame(200, 100, 2);
    _ = try T.ok(&f, at, style);
    T.t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 2);
    _ = try T.ok(&f, at, style);
    const ring = T.t_ui.first(&f, .border).?;
    try tst.expectEqual(green, ring.color);
    try tst.expectEqual(6, ring.width); // 3 logical px at 2x
    try tst.expectEqual(grow(at, 4 + 6), ring.bounds); // out by its offset, then its width
    try tst.expectEqual(DrawRadii.all(f.theme.radii.md * 2 + 4 + 6), ring.radius);
    // A click: focused, no ring (#960).
    T.t_ui.click(&t.ui, 30, 30);
    f = try t.frame(200, 100, 2);
    _ = try T.ok(&f, at, style);
    try tst.expect(f.semantics.nodes.items[0].state.focused);
    try tst.expectEqual(null, T.t_ui.first(&f, .border));
    // High contrast: its width and offset, the theme's accent.
    t.ui.high_contrast = true;
    T.t_ui.key(&t.ui, .tab);
    T.t_ui.keyWith(&t.ui, .tab, .{ .shift = true });
    f = try t.frame(200, 100, 2);
    _ = try T.ok(&f, at, style);
    const hc = T.t_ui.first(&f, .border).?;
    try tst.expectEqual(f.theme.colors.accent, hc.color);
    try tst.expectEqual(6, hc.width);
}

const DrawRadii = Radii;

test "#952: high contrast drops a style's paints and shadows: the theme's fill and edge drawn" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const shadows = [_]Style.Shadow{.{ .y = 2, .blur = 4, .color = .hexa(0x00000040) }};
    const style: Style = .{ .background = .{ .linear = .{ .stops = &T.stops } }, .border = .{ .width = 2, .paint = .{ .solid = .hex(0x888888) } }, .shadows = &shadows };
    const at: Rect = .{ .x = 20, .y = 20, .w = 80, .h = 30 };
    var f = try t.frame(200, 100, 1);
    _ = try T.button_mod.button(&f, @src(), at, "OK", .{ .style = style });
    try tst.expect(T.t_ui.first(&f, .path) != null);
    try tst.expect(T.t_ui.first(&f, .shadow) != null);
    t.ui.high_contrast = true;
    f = try t.frame(200, 100, 1);
    _ = try T.button_mod.button(&f, @src(), at, "OK", .{ .style = style });
    try tst.expectEqual(null, T.t_ui.first(&f, .path));
    try tst.expectEqual(null, T.t_ui.first(&f, .shadow));
    try tst.expectEqual(null, T.t_ui.first(&f, .border));
    try tst.expectEqual(f.theme.colors.control, T.t_ui.first(&f, .rect).?.color);
    _ = try T.button_mod.button(&f, @src(), .{ .x = 0, .y = 0, .w = 1, .h = 1 }, "", .{ .key = 1, .variant = .outline, .style = style });
    try tst.expectEqual(f.theme.colors.border, T.t_ui.first(&f, .border).?.color); // an outline's own edge
}

test "#952: two styled buttons: a click on one and a Tab to the other in one frame each do theirs" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const shadows = [_]Style.Shadow{.{ .y = 2, .blur = 6, .color = .hexa(0x00000040) }};
    const style: Style = .{ .background = .{ .linear = .{ .angle = 90, .stops = &T.stops } }, .shadows = &shadows, .border = .{ .sides = .{ 1, 1, 3, 1 }, .paint = .{ .solid = .hex(0x8a8a8a) } } };
    const one: Rect = .{ .x = 10, .y = 10, .w = 80, .h = 30 };
    const two: Rect = .{ .x = 110, .y = 10, .w = 80, .h = 30 };
    var hits: [2]bool = .{ false, false };
    for (0..2) |frame| {
        if (frame == 1) {
            T.t_ui.click(&t.ui, 20, 20);
            T.t_ui.key(&t.ui, .tab);
        }
        var f = try t.frame(200, 60, 1);
        hits[0] = try T.button_mod.button(&f, @src(), one, "One", .{ .style = style });
        hits[1] = try T.button_mod.button(&f, @src(), two, "Two", .{ .style = style, .key = 1 });
        if (frame == 1) try tst.expect(f.semantics.nodes.items[1].state.focused);
    }
    try tst.expectEqual([2]bool{ true, false }, hits);
}

test "#952: out of memory anywhere in a styled button's frames comes back as an error, leaking nothing" {
    try std.testing.checkAllAllocationFailures(t952.t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]measure.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            const shadows = [_]Style.Shadow{ .{ .y = 2, .blur = 6, .color = .hexa(0x00000040) }, .{ .y = 1, .blur = 2, .color = .hexa(0xffffff40), .inset = true } };
            const style: Style = .{ .background = .{ .radial = .{ .stops = &t952.stops } }, .shadows = &shadows, .border = .{ .sides = .{ 1, 2, 3, 4 }, .paint = .{ .linear = .{ .stops = &t952.stops } } }, .outline = .{ .width = 3 } };
            for (0..3) |k| {
                if (k == 1) t952.t_ui.key(&ui, .tab);
                var f = try ui.begin(200, 60, 1);
                _ = try t952.button_mod.button(&f, @src(), .{ .x = 10, .y = 10, .w = 80, .h = 30 }, "OK", .{ .style = style });
                try f.end();
            }
        }
    }.run, .{});
}

test "#952 review: a style's ring offset is held between 8 px out and a pixel short of the box's middle in; in high contrast at least 2 px wide and never inside" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.focus_visible = .always;
    // 100 x 20: inside at most 9 px, so a 2 px box is left to ring.
    var f = try t.frame(200, 100, 1);
    try focusOutline(&f, T.box, 0, .{ .offset = -100 });
    try tst.expectEqual(grow(grow(T.box, -9), 2), T.t_ui.first(&f, .border).?.bounds);
    f = try t.frame(200, 100, 1);
    try focusOutline(&f, T.box, 0, .{ .offset = 100 });
    try tst.expectEqual(grow(T.box, 8 + 2), T.t_ui.first(&f, .border).?.bounds);
    // At 2x the same in logical px.
    f = try t.frame(400, 200, 2);
    try focusOutline(&f, T.box, 0, .{ .offset = -100 });
    try tst.expectEqual(grow(grow(T.box, -8), 4), T.t_ui.first(&f, .border).?.bounds);
    // A box too small to ring inside: outside it.
    f = try t.frame(200, 100, 1);
    try focusOutline(&f, .{ .x = 10, .y = 10, .w = 1, .h = 1 }, 0, .{ .offset = -4 });
    const tiny = T.t_ui.first(&f, .border).?;
    try tst.expect(tiny.bounds.w > 1 + 2 * tiny.width);
    // High contrast: a 1 px ring drawn 2 wide, an inward one at the box.
    t.ui.high_contrast = true;
    f = try t.frame(200, 100, 1);
    try focusOutline(&f, T.box, 0, .{ .width = 1, .offset = -4 });
    const hc = T.t_ui.first(&f, .border).?;
    try tst.expectEqual(2, hc.width);
    try tst.expectEqual(grow(T.box, 2), hc.bounds);
}

test "#952 review: an outline or flat primary button's label is the accent, a filled one's on_accent" {
    const b = @import("button.zig");
    try tst.expectEqual(.accent, b.fgRole(.primary, .outline));
    try tst.expectEqual(.accent, b.fgRole(.primary, .flat));
    try tst.expectEqual(.on_accent, b.fgRole(.primary, .filled));
    try tst.expectEqual(.text, b.fgRole(.normal, .outline));
}

test "#952 review: styled widgets are checked for all they draw: tabs' both texts and underline, rows' muted text, a segment's fill, a popup's paint over the surface, chips, a flat primary's accent" {
    if (builtin.mode != .debug) return error.SkipZigTest; // checked only in Debug builds
    tst.log_level = .err; // its warnings are expected
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const white: Style = .{ .background = .{ .solid = .hex(0xffffff) } };
    var f = try t.frame(400, 300, 1);
    const w = f.contrast_warned.?;
    var n = w.len;
    // The dark theme's text, muted text and accent all fail on white.
    var tab: usize = 0;
    _ = try @import("tabs.zig").tabs(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, &.{ "One", "Two" }, &tab, .{ .style = white });
    try tst.expectEqual(3, w.len - n);
    n = w.len;
    var row: usize = 0;
    var l = try @import("list.zig").beginList(&f, @src(), .{ .x = 0, .y = 40, .w = 200, .h = 60 }, 2, &row, .{ .label = "Rows", .row_h = 30, .style = .{ .background = .{ .solid = .hex(0xfefefe) } } });
    while (try l.next()) |_| {}
    _ = try l.end();
    try tst.expectEqual(2, w.len - n);
    n = w.len;
    var span: usize = 0;
    _ = try @import("segmented.zig").segmented(&f, @src(), .{ .x = 0, .y = 110, .w = 200, .h = 30 }, &.{ "A", "B" }, &span, .{ .label = "Span", .style = .{ .background = .{ .solid = .hex(0xfdfdfd) } } });
    try tst.expectEqual(2, w.len - n); // text and the chosen fill
    n = w.len;
    _ = try T.button_mod.button(&f, @src(), .{ .x = 0, .y = 150, .w = 80, .h = 30 }, "Go", .{ .kind = .primary, .variant = .flat, .style = .{ .background = .{ .solid = f.theme.colors.accent } } });
    try tst.expectEqual(1, w.len - n); // the accent label on the accent
    n = w.len;
    var picked: std.ArrayList(std.ArrayList(u8)) = .empty;
    defer {
        for (picked.items) |*x| x.deinit(tst.allocator);
        picked.deinit(tst.allocator);
    }
    var one: std.ArrayList(u8) = .empty;
    try one.appendSlice(tst.allocator, "Red");
    try picked.append(tst.allocator, one);
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(tst.allocator);
    _ = try @import("combobox.zig").multiSelect(&f, @src(), .{ .x = 0, .y = 190, .w = 200, .h = 30 }, tst.allocator, &picked, &query, &.{ "Red", "Blue" }, .{ .label = "Colors", .chip_style = .{ .background = .{ .solid = .hex(0xfcfcfc) } } });
    try tst.expectEqual(1, w.len - n); // the chip's text
    try f.end();
    // A popup's translucent paint over the surface: black under, it
    // reads; over a white background it wouldn't.
    t.ui.theme.colors.surface = .hex(0x000000);
    t.ui.theme.colors.background = .hex(0xffffff);
    var g = try t.frame(400, 300, 1);
    const v = g.contrast_warned.?;
    n = v.len;
    var open = true;
    const p = (try @import("popup.zig").beginPopup(&g, @src(), &open, .{ .x = 10, .y = 10, .w = 40, .h = 20 }, 120, 60, .{ .style = .{ .background = .{ .solid = .hexa(0x00000080) } } })).?;
    try p.end();
    try tst.expectEqual(0, v.len - n);
    try g.end();
}

test "#952 review: a disabled text field, combobox and chip show the theme's disabled fill, not their paint" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const grad: Style = .{ .background = .{ .linear = .{ .stops = &T.stops } } };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(tst.allocator);
    var f = try t.frame(300, 100, 1);
    _ = try @import("text_input.zig").textInput(&f, @src(), .{ .x = 10, .y = 10, .w = 120, .h = 30 }, tst.allocator, &text, .{ .label = "Name", .disabled = true, .style = grad });
    try tst.expect(!T.gradient(&f));
    try tst.expectEqual(f.theme.colors.surface, T.t_ui.first(&f, .rect).?.color);
    f = try t.frame(300, 100, 1);
    _ = try @import("combobox.zig").combobox(&f, @src(), .{ .x = 10, .y = 10, .w = 120, .h = 30 }, tst.allocator, &text, &.{"Red"}, .{ .label = "Color", .disabled = true, .style = grad });
    try tst.expect(!T.gradient(&f));
    var picked: std.ArrayList(std.ArrayList(u8)) = .empty;
    defer {
        for (picked.items) |*x| x.deinit(tst.allocator);
        picked.deinit(tst.allocator);
    }
    var one: std.ArrayList(u8) = .empty;
    try one.appendSlice(tst.allocator, "Red");
    try picked.append(tst.allocator, one);
    f = try t.frame(300, 100, 1);
    _ = try @import("combobox.zig").multiSelect(&f, @src(), .{ .x = 10, .y = 10, .w = 200, .h = 30 }, tst.allocator, &picked, &text, &.{ "Red", "Blue" }, .{ .label = "Colors", .disabled = true, .style = grad, .chip_style = grad });
    try tst.expect(!T.gradient(&f));
}

/// Each widget that takes a style's look, styled: gradients, per-side
/// borders, shadows, an outline on the focused button.
fn styledScene(f: *Ui.Frame, gpa: std.mem.Allocator, text: *std.ArrayList(u8)) !void {
    const dark = f.theme.scheme == .dark;
    const soft = [_]path.Stop{ .{ .offset = 0, .color = if (dark) .hex(0x454a62) else .hex(0xffffff) }, .{ .offset = 1, .color = if (dark) .hex(0x262a3a) else .hex(0xdfe3ec) } };
    const glow = [_]path.Stop{ .{ .offset = 0, .color = if (dark) .hex(0x3d4766) else .hex(0xf4f7ff) }, .{ .offset = 1, .color = if (dark) .hex(0x1e2233) else .hex(0xd3dcf0) } };
    const quiet = [_]path.Stop{ .{ .offset = 0, .color = if (dark) .hex(0x313244) else .hex(0xffffff) }, .{ .offset = 1, .color = if (dark) .hex(0x1e1e2e) else .hex(0xeceff4) } };
    const edge: Color = if (dark) .hex(0x7f849c) else .hex(0x6c6f85);
    const lift = [_]Style.Shadow{ .{ .y = 3, .blur = 8, .color = .hexa(0x00000050) }, .{ .y = 1, .blur = 2, .color = .hexa(0x00000030) } };
    const card: Style = .{ .background = .{ .linear = .{ .angle = 135, .stops = &glow } }, .shadows = &lift, .border = .{ .width = 1, .paint = .{ .solid = edge } } };
    const button = @import("button.zig");
    _ = try button.button(f, @src(), .{ .x = 16, .y = 14, .w = 100, .h = 30 }, "Gradient", .{ .style = .{
        .background = .{ .linear = .{ .stops = &soft } },
        .border = .{ .sides = .{ 1, 1, 3, 1 }, .paint = .{ .solid = edge } },
        .outline = .{ .width = 3, .offset = 2, .color = f.theme.colors.text },
    } });
    _ = try button.button(f, @src(), .{ .x = 132, .y = 14, .w = 100, .h = 30 }, "Radial", .{ .style = .{ .background = .{ .radial = .{ .center = .{ .x = 0.3, .y = 0.2 }, .stops = &glow } }, .shadows = &lift } });
    _ = try button.button(f, @src(), .{ .x = 248, .y = 14, .w = 100, .h = 30 }, "Edged", .{ .variant = .outline, .style = .{ .border = .{ .width = 2, .paint = .{ .linear = .{ .angle = 90, .stops = &.{ .{ .offset = 0, .color = edge }, .{ .offset = 1, .color = f.theme.colors.accent } } } } } } });
    var span: usize = 1;
    _ = try @import("segmented.zig").segmented(f, @src(), .{ .x = 16, .y = 60, .w = 216, .h = 30 }, &.{ "Day", "Week", "Month" }, &span, .{ .label = "Span", .style = .{ .border = .{ .width = 1, .paint = .{ .solid = edge } }, .shadows = &lift } });
    var on = false;
    _ = try @import("segmented.zig").toggleButton(f, @src(), .{ .x = 248, .y = 60, .w = 100, .h = 30 }, "Bold", &on, .{ .style = .{ .background = .{ .linear = .{ .stops = &soft } } } });
    _ = try @import("text_input.zig").textInput(f, @src(), .{ .x = 16, .y = 106, .w = 216, .h = 30 }, gpa, text, .{ .label = "Name", .style = .{ .border = .{ .sides = .{ 0, 0, 2, 0 }, .paint = .{ .solid = f.theme.colors.accent } } } });
    var tab: usize = 0;
    _ = try @import("tabs.zig").tabs(f, @src(), .{ .x = 248, .y = 106, .w = 156, .h = 30 }, &.{ "One", "Two" }, &tab, .{ .style = .{ .background = .{ .linear = .{ .stops = &quiet } } } });
    const p = try @import("pane.zig").beginPanel(f, .{ .x = 16, .y = 152, .w = 216, .h = 60 }, .{ .title = "Card", .style = card });
    p.end();
    var row: usize = 0;
    var l = try @import("list.zig").beginList(f, @src(), .{ .x = 248, .y = 152, .w = 156, .h = 60 }, 2, &row, .{ .label = "Rows", .row_h = 30, .style = .{ .border = .{ .sides = .{ 0, 0, 1, 0 }, .paint = .{ .solid = edge } }, .background = .{ .linear = .{ .angle = 90, .stops = &quiet } } } });
    while (try l.next()) |r| try @import("label.zig").label(f, r.rect, if (r.index == 0) "First" else "Second", .{});
    _ = try l.end();
    // A split button, both parts styled; a multi-select's chips.
    _ = try @import("menu_button.zig").splitButton(f, @src(), .{ .x = 16, .y = 228, .w = 140, .h = 30 }, "Save", &.{.{ .label = "Save As" }}, .{ .style = .{ .background = .{ .linear = .{ .stops = &soft } }, .shadows = &lift } });
    var one: std.ArrayList(u8) = .empty;
    try one.appendSlice(f.arena, "Red");
    var two: std.ArrayList(u8) = .empty;
    try two.appendSlice(f.arena, "Blue");
    var picked: std.ArrayList(std.ArrayList(u8)) = .empty;
    try picked.appendSlice(f.arena, &.{ one, two });
    var query: std.ArrayList(u8) = .empty;
    _ = try @import("combobox.zig").multiSelect(f, @src(), .{ .x = 172, .y = 228, .w = 232, .h = 30 }, f.arena, &picked, &query, &.{ "Red", "Blue", "Green" }, .{ .label = "Colors", .chip_style = .{ .background = .{ .linear = .{ .angle = 90, .stops = &glow } }, .border = .{ .width = 1, .paint = .{ .solid = edge } } } });
}

/// A styled dialog over a styled popup's opener: their paints over the
/// surface, their own shadows and borders.
fn styledOverlays(f: *Ui.Frame, open: *bool, shown: *bool) !void {
    const dark = f.theme.scheme == .dark;
    const glow = [_]path.Stop{ .{ .offset = 0, .color = if (dark) .hex(0x3d4766) else .hex(0xf4f7ff) }, .{ .offset = 1, .color = if (dark) .hex(0x1e2233) else .hex(0xd3dcf0) } };
    const edge: Color = if (dark) .hex(0x7f849c) else .hex(0x6c6f85);
    const lift = [_]Style.Shadow{ .{ .y = 6, .blur = 16, .color = .hexa(0x00000060) }, .{ .y = 1, .blur = 3, .color = .hexa(0x00000040) } };
    if (try @import("dialog.zig").beginDialog(f, @src(), open, 240, 120, .{ .title = "Rename", .style = .{ .background = .{ .linear = .{ .angle = 160, .stops = &glow } }, .border = .{ .width = 1, .paint = .{ .solid = edge } }, .shadows = &lift } })) |d| {
        try @import("label.zig").label(f, .{ .x = d.rect.x, .y = d.rect.y, .w = d.rect.w, .h = 24 }, "A new name for it", .{});
        const at: Rect = .{ .x = d.rect.x, .y = d.rect.y + 30, .w = 96, .h = 28 };
        _ = try @import("button.zig").button(f, @src(), at, "Options", .{});
        // A translucent paint: over the popup's surface, still opaque.
        if (try @import("popup.zig").beginPopup(f, @src(), shown, at, 150, 56, .{ .style = .{ .background = .{ .solid = if (dark) .hexa(0x89b4fa30) else .hexa(0x1e66f520) }, .border = .{ .width = 1, .paint = .{ .solid = edge } } } })) |p| {
            try @import("label.zig").label(f, .{ .x = p.rect.x + 8, .y = p.rect.y + 8, .w = p.rect.w - 16, .h = 24 }, "Popup", .{});
            try p.end();
        }
        try d.end();
    }
}

test "golden: #952 paint slots on each widget that takes them, dark, light and high contrast (paints dropped); audited" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(tst.allocator);
    try text.appendSlice(tst.allocator, "Ada");
    const names = .{ "paint_slots_dark", "paint_slots_light", "paint_slots_high_contrast_dark", "paint_slots_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        t.ui.input.focused = .none; // each shows the first button's outline
        for (0..2) |frame| {
            if (frame == 1) T.t_ui.key(&t.ui, .tab);
            var f = try t.frame(420, 272, 1);
            try styledScene(&f, tst.allocator, &text);
            if (frame == 0) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer tst.allocator.free(b.pixels);
            try @import("../render/golden.zig").expectMatches(b, name);
            const audit = @import("../core/audit.zig");
            var found = try audit.audit(tst.allocator, audit.Input.fromFrame(&f, b));
            defer found.deinit();
            // ponytail: a multi-select's chips' remove buttons are 14 px
            // and its field squeezed beside two chips at a control's
            // height: its own sizes, not a style's (WCAG 2.5.8's spacing
            // exception, which the audit doesn't take, would pass them).
            try found.expectAccessible(.{ .exempt = &.{
                .{ .rule = .target_size, .label = "Remove Red" },
                .{ .rule = .target_size, .label = "Remove Blue" },
                .{ .rule = .target_size, .label = "Colors" },
            } });
        }
    }
}

test "golden: #952 paint slots on a dialog and a popup in it, dark, light and high contrast (paints dropped); audited" {
    const T = t952;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const names = .{ "paint_slots_dialog_dark", "paint_slots_dialog_light", "paint_slots_dialog_high_contrast_dark", "paint_slots_dialog_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        var open = true;
        var shown = true;
        for (0..2) |frame| {
            var f = try t.frame(420, 240, 1);
            try styledOverlays(&f, &open, &shown);
            if (frame == 0) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer tst.allocator.free(b.pixels);
            try @import("../render/golden.zig").expectMatches(b, name);
            const audit = @import("../core/audit.zig");
            var found = try audit.audit(tst.allocator, audit.Input.fromFrame(&f, b));
            defer found.deinit();
            try found.expectAccessible(.{});
        }
    }
}

const t953 = struct {
    const t_ui = @import("test_ui.zig");
    const button_mod = @import("button.zig");
    const base: Color = .hex(0x313244);
    const hovered: Color = .hex(0x45475a);
    const held: Color = .hex(0x585b70);
    const chosen: Color = .hex(0x3d4766);
    /// A look per state but focused and disabled.
    const style: Style = .{ .background = .{ .solid = base }, .states = .{
        .hover = .{ .background = .{ .solid = hovered } },
        .pressed = .{ .background = .{ .solid = held } },
        .checked = .{ .background = .{ .solid = chosen } },
    } };
    const at: Rect = .{ .x = 20, .y = 20, .w = 80, .h = 30 };

    fn move(ui: *Ui, x: f32, y: f32) void {
        ui.addEvent(.{ .pointer_motion = .{ .x = x, .y = y } });
    }
    fn press(ui: *Ui, x: f32, y: f32, down: bool) void {
        ui.addEvent(.{ .pointer_button = .{ .button = .left, .pressed = down, .x = x, .y = y } });
    }

    /// Whether `f` fills a rect in `c`.
    fn fills(f: *const Ui.Frame, c: Color) bool {
        for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.color, c)) return true;
        return false;
    }

    /// The color of the last rect filling exactly `r`: what shows.
    fn fillOf(f: *const Ui.Frame, r: Rect) ?Color {
        var out: ?Color = null;
        for (f.list.commands.items) |cmd| if (cmd == .rect and std.meta.eql(cmd.rect.bounds, r)) {
            out = cmd.rect.color;
        };
        return out;
    }

    fn ok(f: *Ui.Frame, s: Style) !bool {
        return button_mod.button(f, @src(), at, "OK", .{ .style = s });
    }
};

test "#953: a hover background is drawn while hovered, a pressed one while held; pressed beats hover" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, T.style);
    try tst.expectEqual(T.base, T.fillOf(&f, T.at).?);
    try f.end();
    T.move(&t.ui, 30, 30);
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, T.style);
    try tst.expectEqual(T.hovered, T.fillOf(&f, T.at).?);
    try f.end();
    T.press(&t.ui, 30, 30, true);
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, T.style);
    try tst.expectEqual(T.held, T.fillOf(&f, T.at).?);
    try f.end();
    // Disabled: no hover, the theme's disabled fill.
    T.press(&t.ui, 30, 30, false);
    f = try t.frame(200, 100, 1);
    _ = try button_mod_disabled(&f);
    try tst.expectEqual(f.theme.colors.control, T.fillOf(&f, T.at).?);
}

fn button_mod_disabled(f: *Ui.Frame) !bool {
    return t953.button_mod.button(f, @src(), t953.at, "OK", .{ .style = t953.style, .disabled = true });
}

test "#953: a paint with no hover or pressed variant still shows them: the theme's hover over it, fading in (at once under reduced motion)" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const plain: Style = .{ .background = .{ .linear = .{ .stops = &t952.stops } } };
    var f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, plain);
    try tst.expectEqual(null, T.fillOf(&f, T.at));
    try f.end();
    // Hovered: it fades in, over the paint.
    T.move(&t.ui, 30, 30);
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, plain);
    try f.end();
    t.ui.reduced_motion = true;
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, plain);
    const hover = f.theme.colors.text.fade(overlay_alpha * 0.5);
    try tst.expectEqual(hover, T.fillOf(&f, T.at).?);
    var after_paint = false;
    for (f.list.commands.items) |c| {
        if (c == .path) after_paint = true;
        if (c == .rect and std.meta.eql(c.rect.bounds, T.at)) try tst.expect(after_paint);
    }
    try f.end();
    // Held: stronger.
    T.press(&t.ui, 30, 30, true);
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, plain);
    try tst.expectEqual(f.theme.colors.text.fade(overlay_alpha), T.fillOf(&f, T.at).?);
    try f.end();
    // A hover variant of its own: no overlay.
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, .{ .background = plain.background, .states = .{ .hover = .{ .colors = .{ .text = .hex(0xffffff) } }, .pressed = .{ .colors = .{ .text = .hex(0xffffff) } } } });
    try tst.expectEqual(null, T.fillOf(&f, T.at));
    try f.end();
    // In high contrast the paint is dropped: the theme's own hover fill.
    t.ui.high_contrast = true;
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, plain);
    try tst.expectEqual(f.theme.colors.control_hover, T.fillOf(&f, T.at).?);
}

test "#953: a list row hovered and checked: checked its chosen look, hover over it, others the theme's or the style's own" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const list = @import("list.zig");
    var sel: usize = 0;
    const box: Rect = .{ .x = 0, .y = 0, .w = 120, .h = 90 };
    const row = struct {
        fn at(k: f32) Rect {
            return .{ .x = 0, .y = 30 * k, .w = 120, .h = 30 };
        }
    }.at;
    for (0..3) |frame| {
        if (frame == 1) T.move(&t.ui, 10, 45); // row 1
        if (frame == 2) T.move(&t.ui, 10, 15); // row 0, the chosen
        var f = try t.frame(200, 100, 1);
        var l = try list.beginList(&f, @src(), box, 3, &sel, .{ .label = "Rows", .row_h = 30, .style = T.style });
        while (try l.next()) |_| {}
        _ = try l.end();
        switch (frame) {
            0 => {
                try tst.expectEqual(T.chosen, T.fillOf(&f, row(0)).?);
                try tst.expectEqual(T.base, T.fillOf(&f, row(1)).?);
            },
            1 => {
                try tst.expectEqual(T.chosen, T.fillOf(&f, row(0)).?);
                try tst.expectEqual(T.hovered, T.fillOf(&f, row(1)).?);
                try tst.expectEqual(T.base, T.fillOf(&f, row(2)).?);
            },
            // Hover over checked (review of #953): the chosen look kept,
            // the theme's hover over it.
            else => {
                try tst.expect(T.fills(&f, T.chosen));
                try tst.expect(!T.fills(&f, T.hovered));
                try tst.expectEqual(f.theme.colors.text.fade(overlay_alpha * 0.5), T.fillOf(&f, row(0)).?);
            },
        }
        try f.end();
    }
    // No variant for a state: zui's own rule (the selection, hover's fill).
    const own: Style = .{ .background = .{ .solid = T.base } };
    var f = try t.frame(200, 100, 1);
    var l = try list.beginList(&f, @src(), box, 3, &sel, .{ .label = "Rows", .row_h = 30, .style = own, .key = 1 });
    while (try l.next()) |_| {}
    _ = try l.end();
    try tst.expectEqual(f.theme.colors.selection_unfocused, T.fillOf(&f, row(0)).?);
    try tst.expectEqual(T.base, T.fillOf(&f, row(1)).?);
    try f.end();
    // A list's transform turns it once, as a whole: its rows aren't turned again.
    var turned = T.style;
    turned.transform = .{ .rotate = 3 };
    f = try t.frame(200, 100, 1);
    l = try list.beginList(&f, @src(), box, 3, &sel, .{ .label = "Rows", .row_h = 30, .style = turned, .key = 2 });
    while (try l.next()) |_| {}
    _ = try l.end();
    var groups: usize = 0;
    for (f.list.commands.items) |cmd| if (cmd == .push_group and cmd.push_group.transform != null) {
        groups += 1;
    };
    try tst.expectEqual(1, groups);
}

test "#953: a tab checked and hovered: the chosen one its checked look, hover over it; a variant's text color on its label" {
    tst.log_level = .err; // the muted text on these isn't read
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const tabs = @import("tabs.zig");
    var s = T.style;
    s.states.checked.?.colors.text = .hex(0xfafafa);
    var sel: usize = 0;
    const strip: Rect = .{ .x = 0, .y = 0, .w = 200, .h = 30 };
    t.ui.reduced_motion = true;
    for (0..3) |frame| {
        var f = try t.frame(200, 100, 1);
        const w0 = tabs.tabWidth(&f, "One", false, false);
        const w1 = tabs.tabWidth(&f, "Two", false, false);
        _ = try tabs.tabs(&f, @src(), strip, &.{ "One", "Two" }, &sel, .{ .style = s });
        const one: Rect = .{ .x = 0, .y = 0, .w = w0, .h = 30 };
        const two: Rect = .{ .x = w0, .y = 0, .w = w1, .h = 30 };
        defer if (frame == 0) T.move(&t.ui, w0 + 5, 15) else if (frame == 1) T.move(&t.ui, 5, 15); // tab 1, then tab 0, the chosen
        switch (frame) {
            0 => {
                try tst.expectEqual(T.chosen, T.fillOf(&f, one).?);
                try tst.expectEqual(T.base, T.fillOf(&f, two).?);
                // The chosen label in its variant's text color.
                var lit = false;
                for (f.list.commands.items) |c| if (c == .glyph and std.meta.eql(c.glyph.color, Color.hex(0xfafafa))) {
                    lit = true;
                };
                try tst.expect(lit);
            },
            1 => try tst.expectEqual(T.hovered, T.fillOf(&f, two).?),
            else => {
                try tst.expect(T.fills(&f, T.chosen));
                // In the checked look's text color.
                try tst.expectEqual(Color.hex(0xfafafa).fade(overlay_alpha * 0.5), T.fillOf(&f, one).?);
            },
        }
        try f.end();
    }
}

test "#953: a focused variant's outline of width 0 still rings 2 px, by the keyboard only" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const green: Color = .hex(0x26a269);
    const s: Style = .{ .background = .{ .solid = T.base }, .states = .{ .focused = .{
        .background = .{ .solid = T.chosen },
        .outline = .{ .width = 0, .offset = 1, .color = green },
    } } };
    var f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, s);
    try f.end();
    T.t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, s);
    const ring = T.t_ui.first(&f, .border).?;
    try tst.expectEqual(green, ring.color);
    try tst.expectEqual(2, ring.width);
    try tst.expectEqual(grow(T.at, 1 + 2), ring.bounds);
    try tst.expect(T.fills(&f, T.chosen));
    try f.end();
    // A click's focus isn't the keyboard's: no focused look, no ring.
    T.t_ui.click(&t.ui, 30, 30);
    f = try t.frame(200, 100, 1);
    _ = try T.ok(&f, s);
    try tst.expectEqual(null, T.t_ui.first(&f, .border));
    try tst.expect(!T.fills(&f, T.chosen));
}

test "#953: Frame.beginWithin: a card is hovered over its button; not under a blocking popup; not after the pointer left in a click elsewhere" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const pane = @import("pane.zig");
    const card_id: Id = .of(.none, @src(), 0);
    const lift: Color = .hex(0x45475a);
    const card: Style = .{ .background = .{ .solid = T.base }, .states = .{ .hover = .{ .background = .{ .solid = lift } } } };
    const area: Rect = .{ .x = 10, .y = 10, .w = 140, .h = 80 };
    const Scene = struct {
        fn build(f: *Ui.Frame, id: Id, s: Style, r: Rect, popup: bool) !bool {
            const p = try pane.beginPanel(f, r, .{ .id = id, .style = s });
            _ = try t953.button_mod.button(f, @src(), .{ .x = 30, .y = 40, .w = 60, .h = 30 }, "Go", .{});
            p.end();
            if (popup) {
                var open = true;
                if (try @import("popup.zig").beginPopup(f, @src(), &open, .{ .x = 30, .y = 20, .w = 10, .h = 10 }, 120, 60, .{})) |pv| try pv.end();
            }
            return f.interaction(id).hovered;
        }
    };
    var f = try t.frame(300, 200, 1);
    try tst.expect(!try Scene.build(&f, card_id, card, area, false));
    try f.end();
    // Over its button: the button hovered, and the card.
    T.move(&t.ui, 50, 55);
    f = try t.frame(300, 200, 1);
    try tst.expect(try Scene.build(&f, card_id, card, area, false));
    try tst.expectEqual(lift, T.fillOf(&f, area).?);
    try f.end();
    // Over its padding alone: still.
    T.move(&t.ui, 140, 20);
    f = try t.frame(300, 200, 1);
    try tst.expect(try Scene.build(&f, card_id, card, area, false));
    try f.end();
    // A popup over it last frame: not hovered under it.
    f = try t.frame(300, 200, 1);
    _ = try Scene.build(&f, card_id, card, area, true);
    try f.end();
    T.move(&t.ui, 50, 55);
    f = try t.frame(300, 200, 1);
    try tst.expect(!try Scene.build(&f, card_id, card, area, true));
    try tst.expect(f.interaction(.of(.none, @src(), 99)).hovered == false);
    try f.end();
    // A click elsewhere in the same frame: the pointer left it.
    f = try t.frame(300, 200, 1);
    _ = try Scene.build(&f, card_id, card, area, false);
    try f.end();
    T.move(&t.ui, 50, 55);
    T.t_ui.click(&t.ui, 250, 150);
    f = try t.frame(300, 200, 1);
    try tst.expect(!try Scene.build(&f, card_id, card, area, false));
    try f.end();
    // A press held on its button: hovered; held outside it, not.
    T.move(&t.ui, 50, 55);
    T.press(&t.ui, 50, 55, true);
    f = try t.frame(300, 200, 1);
    try tst.expect(try Scene.build(&f, card_id, card, area, false));
    try f.end();
    T.press(&t.ui, 50, 55, false);
    f = try t.frame(300, 200, 1);
    _ = try Scene.build(&f, card_id, card, area, false);
    _ = try t953.button_mod.button(&f, @src(), .{ .x = 200, .y = 120, .w = 60, .h = 30 }, "Far", .{});
    try f.end();
    T.move(&t.ui, 210, 130);
    T.press(&t.ui, 210, 130, true);
    T.move(&t.ui, 50, 55);
    f = try t.frame(300, 200, 1);
    try tst.expect(!try Scene.build(&f, card_id, card, area, false));
}

test "#953 #954: a style's transform moves what's drawn, not where it's hit; a card scaled on hover stays hovered at its edge, no flicker" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const moved: Style = .{ .transform = .{ .translate = .{ 100, 0 } } };
    var f = try t.frame(300, 100, 1);
    _ = try T.ok(&f, moved);
    var group: ?DrawGroup = null;
    for (f.list.commands.items) |c| if (c == .push_group) {
        group = c.push_group;
    };
    try tst.expect(group.?.transform != null);
    try tst.expectEqual(120, f.semantics.nodes.items[0].bounds.x); // drawn moved
    try f.end();
    // The style's own transform moves the widget whole (review of
    // #953): clicked where it's drawn, not where it's laid out.
    T.t_ui.click(&t.ui, 30, 30);
    f = try t.frame(300, 100, 1);
    try tst.expect(!try T.ok(&f, moved));
    try f.end();
    T.t_ui.click(&t.ui, 130, 30);
    f = try t.frame(300, 100, 1);
    try tst.expect(try T.ok(&f, moved));
    try f.end();
    // A card scaled 1.04 on hover: the pointer just inside its edge.
    const pane = @import("pane.zig");
    const id: Id = .of(.none, @src(), 0);
    const card: Style = .{ .states = .{ .hover = .{ .transform = .{ .scale = .{ 1.04, 1.04 } } } } };
    const area: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 60 };
    T.move(&t.ui, 109, 40);
    for (0..4) |k| {
        f = try t.frame(300, 100, 1);
        const p = try pane.beginPanel(&f, area, .{ .id = id, .style = card });
        _ = try t953.button_mod.button(&f, @src(), .{ .x = 80, .y = 30, .w = 30, .h = 30 }, "Go", .{});
        p.end();
        try tst.expectEqual(k > 0, f.interaction(id).hovered);
        try f.end();
    }
}

const DrawGroup = @FieldType(@import("../render/DrawList.zig").Command, "push_group");

test "#953: a state's opacity draws the box in a group at it; high contrast drops it, keeps the transform" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const s: Style = .{ .states = .{ .disabled = .{ .opacity = 0.5, .transform = .{ .rotate = 3 } } } };
    var f = try t.frame(200, 100, 1);
    _ = try t953.button_mod.button(&f, @src(), T.at, "OK", .{ .style = s, .disabled = true });
    var faded = false;
    var turned = false;
    for (f.list.commands.items) |c| if (c == .push_group) {
        if (c.push_group.opacity == 128) faded = true;
        if (c.push_group.transform != null) turned = true;
    };
    try tst.expect(faded and turned);
    try f.end();
    t.ui.high_contrast = true;
    f = try t.frame(200, 100, 1);
    _ = try t953.button_mod.button(&f, @src(), T.at, "OK", .{ .style = s, .disabled = true });
    faded = false;
    turned = false;
    for (f.list.commands.items) |c| if (c == .push_group) {
        if (c.push_group.opacity != 255) faded = true;
        if (c.push_group.transform != null) turned = true;
    };
    try tst.expect(!faded and turned);
}

/// The states' scene: buttons at rest, hovered (or held) and disabled, a
/// transformed one the keyboard focuses, a list and tabs with a chosen
/// and a hovered part, a segmented control, a card.
fn statesScene(f: *Ui.Frame) !void {
    const dark = f.theme.scheme == .dark;
    const rest: Color = if (dark) .hex(0x24253a) else .hex(0xffffff);
    const hover: Color = if (dark) .hex(0x2c2e44) else .hex(0xeef0f5);
    const held: Color = if (dark) .hex(0x2f3147) else .hex(0xe4e7ee);
    const chosen: Color = if (dark) .hex(0x2a3150) else .hex(0xe6ebf8);
    const edge: Color = if (dark) .hex(0x7f849c) else .hex(0x6c6f85);
    const lift = [_]Style.Shadow{.{ .y = 4, .blur = 10, .color = .hexa(0x00000060) }};
    const s: Style = .{ .background = .{ .solid = rest }, .border = .{ .width = 1, .paint = .{ .solid = edge } }, .states = .{
        .hover = .{ .background = .{ .solid = hover } },
        .pressed = .{ .background = .{ .solid = held }, .transform = .{ .translate = .{ 0, 1 } } },
        .checked = .{ .background = .{ .solid = chosen } },
        .focused = .{ .outline = .{ .width = 0, .offset = 2 } },
        .disabled = .{ .opacity = 0.5 },
    } };
    const b = @import("button.zig");
    _ = try b.button(f, @src(), .{ .x = 16, .y = 14, .w = 96, .h = 30 }, "Rest", .{ .style = s });
    _ = try b.button(f, @src(), .{ .x = 128, .y = 14, .w = 96, .h = 30 }, "Hover", .{ .style = s });
    _ = try b.button(f, @src(), .{ .x = 240, .y = 14, .w = 96, .h = 30 }, "Off", .{ .style = s, .disabled = true });
    var turned = s;
    turned.transform = .{ .rotate = -4, .scale = .{ 1.05, 1.05 } };
    _ = try b.button(f, @src(), .{ .x = 16, .y = 64, .w = 96, .h = 30 }, "Turned", .{ .style = turned });
    var sel: usize = 0;
    _ = try @import("tabs.zig").tabs(f, @src(), .{ .x = 128, .y = 64, .w = 208, .h = 30 }, &.{ "One", "Two" }, &sel, .{ .style = s });
    var row: usize = 0;
    var l = try @import("list.zig").beginList(f, @src(), .{ .x = 16, .y = 110, .w = 160, .h = 60 }, 2, &row, .{ .label = "Rows", .row_h = 30, .style = s });
    while (try l.next()) |r| try @import("label.zig").label(f, r.rect, if (r.index == 0) "Chosen" else "Other", .{});
    _ = try l.end();
    var span: usize = 1;
    _ = try @import("segmented.zig").segmented(f, @src(), .{ .x = 192, .y = 110, .w = 144, .h = 30 }, &.{ "Day", "Week" }, &span, .{ .label = "Span", .style = s });
    const card: Style = .{ .background = .{ .solid = rest }, .border = .{ .width = 1, .paint = .{ .solid = edge } }, .states = .{ .hover = .{ .background = .{ .solid = hover }, .shadows = &lift, .transform = .{ .scale = .{ 1.03, 1.03 } } } } };
    const p = try @import("pane.zig").beginPanel(f, .{ .x = 192, .y = 152, .w = 144, .h = 50 }, .{ .title = "Card", .id = .of(.none, @src(), 0), .style = card });
    p.end();
}

test "golden: #953 state variants (hovered and held), a transformed widget's focus ring, dark, light and high contrast; audited" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const names = .{ "states_hover_dark", "states_held_dark", "states_hover_light", "states_held_light", "states_hover_high_contrast", "states_held_high_contrast" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k / 2 == 1) Theme.light else Theme.dark;
        t.ui.high_contrast = k >= 4;
        t.ui.input.focused = .none;
        t.ui.input.active = .none;
        for (0..3) |frame| {
            switch (frame) {
                // Tab, Tab, Tab, Tab: past Rest, Hover (Off takes none)
                // to Turned.
                1 => {
                    for (0..3) |_| T.t_ui.key(&t.ui, .tab);
                    // The pointer on Hover and on the card (two frames).
                    T.move(&t.ui, 170, 29);
                },
                2 => if (k % 2 == 1) T.press(&t.ui, 170, 29, true),
                else => {},
            }
            var f = try t.frame(352, 216, 1);
            try statesScene(&f);
            if (frame < 2) {
                try f.end();
                continue;
            }
            const bm = try t.render(&f);
            defer tst.allocator.free(bm.pixels);
            try @import("../render/golden.zig").expectMatches(bm, name);
            const audit = @import("../core/audit.zig");
            var found = try audit.audit(tst.allocator, audit.Input.fromFrame(&f, bm));
            defer found.deinit();
            try found.expectAccessible(.{});
        }
        T.press(&t.ui, 170, 29, false);
        var f = try t.frame(352, 216, 1);
        try statesScene(&f);
        try f.end();
    }
}

test "golden: #953 a card hovered (lifted, scaled) over its button, dark and light" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    inline for (.{ "states_card_dark", "states_card_light" }, 0..) |name, k| {
        t.ui.theme = if (k == 1) Theme.light else Theme.dark;
        for (0..2) |frame| {
            if (frame == 1) T.move(&t.ui, 250, 170);
            var f = try t.frame(352, 216, 1);
            try statesScene(&f);
            if (frame == 0) {
                try f.end();
                continue;
            }
            const bm = try t.render(&f);
            defer tst.allocator.free(bm.pixels);
            try @import("../render/golden.zig").expectMatches(bm, name);
            const audit = @import("../core/audit.zig");
            var found = try audit.audit(tst.allocator, audit.Input.fromFrame(&f, bm));
            defer found.deinit();
            try found.expectAccessible(.{});
        }
    }
}

test "#953: out of memory anywhere in frames of states, transforms and a card comes back as an error, leaking nothing" {
    try std.testing.checkAllAllocationFailures(t953.t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]measure.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            for (0..3) |k| {
                if (k == 1) {
                    t953.t_ui.key(&ui, .tab);
                    t953.move(&ui, 250, 170);
                }
                if (k == 2) t953.press(&ui, 170, 29, true);
                var f = try ui.begin(352, 216, 1);
                try statesScene(&f);
                try f.end();
            }
        }
    }.run, .{});
}

const t955 = struct {
    const T = t953;
    const a: Color = .hex(0x000000);
    const b: Color = .hex(0x1e1e2e);
    const c: Color = .hex(0x400010);
    const lin: Style.Transition = .{ .curve = .linear(200) };

    fn solid(col: Color) Style {
        return .{ .background = .{ .solid = col }, .transition = lin };
    }

    /// A frame at `ms` with the button styled `s`; what fills it.
    const Drawn = struct { fill: ?Color, redraw: bool };
    fn at(t: *T.t_ui.TestUi, ms: i64, s: Style) !Drawn {
        t.ui.clock_ms = ms;
        var f = try t.frame(200, 100, 1);
        _ = try T.ok(&f, s);
        const out: Drawn = .{ .fill = T.fillOf(&f, T.at), .redraw = f.redraw };
        try f.end();
        return out;
    }

    /// The first group with a backdrop in `f`.
    fn frosted(f: *const Ui.Frame) ?DrawGroup {
        for (f.list.commands.items) |cmd| if (cmd == .push_group and cmd.push_group.backdrop.len > 0) return cmd.push_group;
        for (f.layers.items) |l| for (l.list.commands.items) |cmd| if (cmd == .push_group and cmd.push_group.backdrop.len > 0) return cmd.push_group;
        return null;
    }
};

test "#955: a hover eases by the style's transition: half way at 100 ms of linear(200), there at 200, then no frame asked" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const s: Style = .{ .background = .{ .solid = T.a }, .states = .{ .hover = .{ .background = .{ .solid = T.b } } }, .transition = T.lin };
    try tst.expectEqual(T.a, (try T.at(&t, 0, s)).fill.?);
    T.T.move(&t.ui, 30, 30);
    const start = try T.at(&t, 1000, s);
    try tst.expectEqual(T.a, start.fill.?);
    try tst.expect(start.redraw);
    try tst.expectEqual(T.a.mix(T.b, 0.5), (try T.at(&t, 1100, s)).fill.?);
    const end = try T.at(&t, 1200, s);
    try tst.expectEqual(T.b, end.fill.?);
    try tst.expect(!end.redraw);
    try tst.expect(!(try T.at(&t, 1300, s)).redraw);
}

test "#955: under reduced motion the look is there at once and no frame is asked" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    _ = try T.at(&t, 0, T.solid(T.a));
    const now = try T.at(&t, 0, T.solid(T.b));
    try tst.expectEqual(T.b, now.fill.?);
    try tst.expect(!now.redraw);
}

test "#955: a new target mid-way starts from the value drawn now" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try T.at(&t, 0, T.solid(T.a));
    try tst.expectEqual(T.a, (try T.at(&t, 0, T.solid(T.b))).fill.?);
    const half = T.a.mix(T.b, 0.5);
    try tst.expectEqual(half, (try T.at(&t, 100, T.solid(T.b))).fill.?);
    // Turned toward c at 100: from half, not from a or b.
    try tst.expectEqual(half, (try T.at(&t, 100, T.solid(T.c))).fill.?);
    try tst.expectEqual(half.mix(T.c, 0.5), (try T.at(&t, 200, T.solid(T.c))).fill.?);
    try tst.expectEqual(T.c, (try T.at(&t, 300, T.solid(T.c))).fill.?);
}

test "#955: without a transition the look switches at once; a widget not built forgets, its next build snaps" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    _ = try T.at(&t, 0, .{ .background = .{ .solid = T.a } });
    try tst.expectEqual(T.b, (try T.at(&t, 0, .{ .background = .{ .solid = T.b } })).fill.?);
    _ = try T.at(&t, 0, T.solid(T.a));
    // A frame without it: its state goes.
    var f = try t.frame(200, 100, 1);
    try f.end();
    try tst.expectEqual(T.b, (try T.at(&t, 0, T.solid(T.b))).fill.?);
}

test "#955: a card's lift eases its transform and its shadow together; nothing turned changes what it takes" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const low = [_]Style.Shadow{.{ .y = 2, .blur = 4, .color = .hexa(0x00000040) }};
    // A second shadow the rest lacks: it fades in where it will be.
    const high = [_]Style.Shadow{ .{ .y = 8, .blur = 16, .color = .hexa(0x00000080) }, .{ .x = 3, .y = 30, .color = .hexa(0x10203080) } };
    const rest: Style = .{ .background = .{ .solid = T.a }, .shadows = &low, .transition = T.lin };
    var lifted = rest;
    lifted.shadows = &high;
    lifted.transform = .{ .translate = .{ 0, -4 } };
    for ([_]struct { i64, Style }{ .{ 0, rest }, .{ 0, lifted }, .{ 100, lifted } }, 0..) |step, k| {
        t.ui.clock_ms = step[0];
        var f = try t.frame(200, 100, 1);
        const clicked = try T.T.ok(&f, step[1]);
        _ = clicked;
        if (k == 2) {
            var shadow: ?@FieldType(@import("../render/DrawList.zig").Command, "shadow") = null;
            var extra: ?@FieldType(@import("../render/DrawList.zig").Command, "shadow") = null;
            var moved: ?path.Transform = null;
            for (f.list.commands.items) |cmd| {
                if (cmd == .shadow) {
                    if (extra == null) extra = cmd.shadow else shadow = cmd.shadow;
                }
                if (cmd == .push_group) if (cmd.push_group.transform) |m| {
                    moved = if (moved) |outer| m.then(outer) else m;
                };
            }
            try tst.expectEqual(T.T.at.y + 5, shadow.?.bounds.y);
            try tst.expectApproxEqAbs(10, shadow.?.blur, 1e-4);
            try tst.expectApproxEqAbs(-2, moved.?.f, 1e-4);
            try tst.expectEqual(T.T.at.y + 30, extra.?.bounds.y);
            try tst.expectEqual(Color.hexa(0x10203040), extra.?.color);
        }
        try f.end();
    }
    // Mid-way a click still lands where the button is laid out.
    T.T.press(&t.ui, 30, 22, true);
    T.T.press(&t.ui, 30, 22, false);
    t.ui.clock_ms = 150;
    var f = try t.frame(200, 100, 1);
    try tst.expect(try T.T.ok(&f, lifted));
    try f.end();
}

test "#955: gradients ease stop by stop; a different count cuts" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const two_a = [_]path.Stop{ .{ .offset = 0, .color = T.a }, .{ .offset = 1, .color = T.a } };
    const two_b = [_]path.Stop{ .{ .offset = 0, .color = T.b }, .{ .offset = 1, .color = T.c } };
    const three = [_]path.Stop{ .{ .offset = 0, .color = T.c }, .{ .offset = 0.5, .color = T.c }, .{ .offset = 1, .color = T.c } };
    const grad = struct {
        fn of(stops: []const path.Stop) Style {
            return .{ .background = .{ .linear = .{ .stops = stops } }, .transition = t955.lin };
        }
        fn stopsAt(tu: *t953.t_ui.TestUi, ms: i64, s: Style, out: []path.Stop) !usize {
            tu.ui.clock_ms = ms;
            var f = try tu.frame(200, 100, 1);
            _ = try t953.ok(&f, s);
            var n: usize = 0;
            for (f.list.commands.items) |cmd| if (cmd == .path and cmd.path.paint == .linear) {
                const g = cmd.path.paint.linear.gradient.stops;
                @memcpy(out[0..g.len], g);
                n = g.len;
            };
            try f.end();
            return n;
        }
    };
    var got: [8]path.Stop = undefined;
    _ = try grad.stopsAt(&t, 0, grad.of(&two_a), &got);
    _ = try grad.stopsAt(&t, 0, grad.of(&two_b), &got);
    try tst.expectEqual(2, try grad.stopsAt(&t, 100, grad.of(&two_b), &got));
    try tst.expectEqual(T.a.mix(T.b, 0.5), got[0].color);
    try tst.expectEqual(T.a.mix(T.c, 0.5), got[1].color);
    try tst.expectEqual(3, try grad.stopsAt(&t, 150, grad.of(&three), &got));
    try tst.expectEqual(T.c, got[0].color);
}

test "#955: transitions are bounded: a duration past 10 s is 10 s, a curve of NaNs linear" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const long: Style.Transition = .{ .curve = .linear(std.math.maxInt(u32)) };
    _ = try T.at(&t, 0, .{ .background = .{ .solid = T.a }, .transition = long });
    _ = try T.at(&t, 0, .{ .background = .{ .solid = T.b }, .transition = long });
    try tst.expectEqual(T.b, (try T.at(&t, max_transition_ms, .{ .background = .{ .solid = T.b }, .transition = long })).fill.?);
    // A curve of NaNs is linear.
    const nan = std.math.nan(f32);
    const odd: Style.Transition = .{ .curve = .eased(200, .{ .x1 = nan, .y1 = nan, .x2 = nan, .y2 = nan }) };
    const s0: Style = .{ .background = .{ .solid = T.a }, .transition = odd };
    var s1 = s0;
    s1.background = .{ .solid = T.b };
    _ = try T.at(&t, 20_000, s0);
    _ = try T.at(&t, 21_000, s0);
    _ = try T.at(&t, 21_000, s1);
    try tst.expectEqual(T.a.mix(T.b, 0.5), (try T.at(&t, 21_100, s1)).fill.?);
}

test "#955: each window eases its own: the same widget in another window snaps on its first build and leaves the first's move alone" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const other: Ui.WindowId = @fromBackingInt(@intCast(1));
    _ = try T.at(&t, 0, T.solid(T.a));
    _ = try T.at(&t, 0, T.solid(T.b));
    // The other window's own store in place, as `run` swaps it in.
    var store: @import("../core/store.zig").Store = .init(tst.allocator);
    defer store.deinit();
    std.mem.swap(@TypeOf(store), &t.ui.store, &store);
    t.ui.building = other;
    const drawn = T.at(&t, 50, T.solid(T.c));
    t.ui.building = .main;
    std.mem.swap(@TypeOf(store), &t.ui.store, &store);
    try tst.expectEqual(T.c, (try drawn).fill.?);
    try tst.expectEqual(T.a.mix(T.b, 0.5), (try T.at(&t, 100, T.solid(T.b))).fill.?);
}

test "#955: out of memory in frames easing a look comes back as an error, leaking nothing" {
    try std.testing.checkAllAllocationFailures(t953.t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const two = [_]path.Stop{ .{ .offset = 0, .color = t955.a }, .{ .offset = 1, .color = t955.b } };
            const sh = [_]Style.Shadow{.{ .y = 4, .blur = 8, .color = t955.a }};
            const from: Style = .{ .background = .{ .linear = .{ .stops = &two } }, .transition = t955.lin };
            const to: Style = .{ .background = .{ .linear = .{ .angle = 90, .stops = &two } }, .shadows = &sh, .transform = .{ .scale = .{ 1.1, 1.1 } }, .border = .{ .width = 3, .paint = .{ .solid = .hex(0xffffff) } }, .transition = t955.lin };
            for ([_]Style{ from, to, to }, 0..) |s, k| {
                ui.clock_ms = @intCast(k * 50);
                var f = try ui.begin(200, 100, 1);
                _ = try t953.ok(&f, s);
                try f.end();
            }
        }
    }.run, .{});
}

test "#955: a panel's, a toolbar's and a dialog's backdrop is a group beneath their paint; high contrast and a popup on a surface of its own drop it" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const pane = @import("pane.zig");
    const glass: Style = .{ .background = .{ .solid = .hexa(0x1e1e2ecc) }, .backdrop = .{ .blur = 8, .saturate = 1.5 } };
    var f = try t.frame(200, 100, 2);
    const p = try pane.beginPanel(&f, .{ .x = 0, .y = 0, .w = 100, .h = 80 }, .{ .style = glass });
    p.end();
    const g = T.frosted(&f).?;
    try tst.expect(g.clip != null);
    try tst.expectEqual(2, g.backdrop.len);
    try tst.expectEqual(16, g.backdrop[0].op.blur.x); // logical px times the scale
    try tst.expectEqual(1.5, g.backdrop[1].op.saturate);
    // The surface isn't drawn under its paint: the frost shows through.
    try tst.expectEqual(null, for (f.list.commands.items) |cmd| {
        if (cmd == .rect and std.meta.eql(cmd.rect.color, f.theme.colors.surface)) break cmd;
    } else null);
    try f.end();
    // A blur past the cap is the cap; NaN none.
    f = try t.frame(200, 100, 1);
    var huge = glass;
    huge.backdrop = .{ .blur = 1e9, .saturate = std.math.nan(f32) };
    const p2 = try pane.beginPanel(&f, .{ .x = 0, .y = 0, .w = 100, .h = 80 }, .{ .style = huge });
    p2.end();
    try tst.expectEqual(1, T.frosted(&f).?.backdrop.len);
    try tst.expectEqual(32, T.frosted(&f).?.backdrop[0].op.blur.x);
    try f.end();
    // A toolbar, a dialog.
    f = try t.frame(300, 200, 1);
    try @import("toolbar.zig").toolbar(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, &.{}, .{ .style = glass });
    try tst.expect(T.frosted(&f) != null);
    try f.end();
    // A backdrop with no paint to read text on: the surface over it.
    f = try t.frame(300, 200, 1);
    try @import("toolbar.zig").toolbar(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, &.{}, .{ .style = .{ .backdrop = .{ .blur = 4 } } });
    try tst.expectEqual(f.theme.colors.surface, T.T.fillOf(&f, .{ .x = 0, .y = 0, .w = 200, .h = 30 }).?);
    try f.end();
    var open = true;
    f = try t.frame(300, 200, 1);
    if (try @import("dialog.zig").beginDialog(&f, @src(), &open, 200, 100, .{ .style = glass })) |d| try d.end();
    try tst.expect(T.frosted(&f) != null);
    try f.end();
    // A popup in the window frosts; on a surface of its own (nothing
    // beneath) its paint goes over the surface instead.
    const popup = @import("popup.zig");
    for ([_]bool{ false, true }) |native| {
        t.ui.reduced_motion = true;
        f = try t.frame(300, 200, 1);
        f.popup_native = native;
        var shown = true;
        if (try popup.beginPopup(&f, @src(), &shown, .{ .x = 10, .y = 10, .w = 40, .h = 20 }, 100, 60, .{ .style = glass })) |v| try v.end();
        try tst.expectEqual(!native, T.frosted(&f) != null);
        try f.end();
    }
    t.ui.high_contrast = true;
    f = try t.frame(200, 100, 1);
    const p3 = try pane.beginPanel(&f, .{ .x = 0, .y = 0, .w = 100, .h = 80 }, .{ .style = glass });
    p3.end();
    try tst.expectEqual(null, T.frosted(&f));
    try f.end();
}

/// The backdrop's scene (#956 in widgets): stripes, a glass panel with
/// a button, a glass toolbar, a glass popup in the window.
fn glassScene(f: *Ui.Frame, open: *bool) !void {
    const dark = f.theme.scheme == .dark;
    const stripes = [_]u24{ 0xe64553, 0xfe640b, 0xdf8e1d, 0x40a02b, 0x179299, 0x1e66f5, 0x8839ef, 0xea76cb };
    for (stripes, 0..) |c, k| try f.draw(.{ .rect = .{ .bounds = .{ .x = @as(f32, @floatFromInt(k)) * 40, .y = 0, .w = 40, .h = 200 }, .color = .hex(c) } });
    const tint: Color = if (dark) .hexa(0x1e1e2ed8) else .hexa(0xffffffe0);
    const glass: Style = .{ .background = .{ .solid = tint }, .backdrop = .{ .blur = 6, .saturate = 1.4 } };
    const p = try @import("pane.zig").beginPanel(f, .{ .x = 16, .y = 16, .w = 140, .h = 100 }, .{ .title = "Glass", .style = glass });
    _ = try t953.button_mod.button(f, @src(), .{ .x = p.rect.x, .y = p.rect.y, .w = 80, .h = 30 }, "Go", .{});
    p.end();
    const acts = [_]@import("../core/action.zig").Action{ .{ .name = "cut", .label = "Cut" }, .{ .name = "copy", .label = "Copy" } };
    try @import("toolbar.zig").toolbar(f, @src(), .{ .x = 170, .y = 16, .w = 134, .h = 32 }, &.{ .{ .action = &acts[0] }, .{ .action = &acts[1] } }, .{ .label = "Edit", .style = glass });
    if (try @import("popup.zig").beginPopup(f, @src(), open, .{ .x = 170, .y = 60, .w = 134, .h = 4 }, 134, 60, .{ .style = glass, .label = "Note", .role = .dialog })) |v| {
        try @import("label.zig").label(f, v.rect, "Frosted", .{});
        try v.end();
    }
}

test "golden: #955 #956 glass: a panel, a toolbar and a popup frosting what's beneath, dark, light and high contrast (opaque); audited" {
    var t: t953.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const names = .{ "backdrop_widgets_dark", "backdrop_widgets_light", "backdrop_widgets_high_contrast_dark", "backdrop_widgets_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        var open = true;
        var f = try t.frame(320, 200, 1);
        try glassScene(&f, &open);
        const b = try t.render(&f);
        defer tst.allocator.free(b.pixels);
        try @import("../render/golden.zig").expectMatches(b, name);
        const audit = @import("../core/audit.zig");
        var found = try audit.audit(tst.allocator, audit.Input.fromFrame(&f, b));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "#955: a disabled look eases its opacity; Space on one button and a click on an easing one in one frame both land" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const s: Style = .{ .background = .{ .solid = T.a }, .states = .{ .disabled = .{ .opacity = 0.5 } }, .transition = T.lin };
    const two = struct {
        fn build(f: *Ui.Frame, st: Style, off: bool) ![2]bool {
            return .{
                try t953.button_mod.button(f, @src(), t953.at, "One", .{ .style = st, .disabled = off }),
                try t953.button_mod.button(f, @src(), .{ .x = 120, .y = 20, .w = 60, .h = 30 }, "Two", .{ .style = st }),
            };
        }
    };
    var f = try t.frame(200, 100, 1);
    _ = try two.build(&f, s, false);
    try f.end();
    f = try t.frame(200, 100, 1);
    _ = try two.build(&f, s, true);
    try f.end();
    t.ui.clock_ms = 100;
    f = try t.frame(200, 100, 1);
    _ = try two.build(&f, s, true);
    var opacity: ?u8 = null;
    for (f.list.commands.items) |cmd| if (cmd == .push_group) {
        opacity = cmd.push_group.opacity;
    };
    try tst.expectEqual(191, opacity.?);
    try f.end();
    // Enabled again, easing back, Two focused by Tab: Space on it, then
    // a click on One, in one frame.
    t953.t_ui.key(&t.ui, .tab);
    f = try t.frame(200, 100, 1);
    _ = try two.build(&f, s, false);
    try f.end();
    t953.t_ui.key(&t.ui, .space);
    t953.t_ui.click(&t.ui, 30, 30);
    t.ui.clock_ms = 150;
    f = try t.frame(200, 100, 1);
    const got = try two.build(&f, s, false);
    try f.end();
    try tst.expect(got[0] and got[1]);
}

test "#955: a style's token colors and radius ease too; each property left out of the transition switches at once" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const ink_a: Color = .hex(0xc0c0c0);
    const ink_b: Color = .hex(0xffffff);
    const s0: Style = .{ .background = .{ .solid = T.a }, .colors = .{ .text = ink_a }, .radius = 0, .transition = T.lin };
    var s1 = s0;
    s1.colors.text = ink_b;
    s1.radius = 8;
    var no_radius = s1;
    no_radius.transition = .{ .curve = .linear(200), .radius = false };
    for ([_]struct { Style, Style, f32 }{ .{ s0, s1, 4 }, .{ s0, no_radius, 8 } }, 0..) |run, k| {
        // At rest at the first look, then the second.
        var f: Ui.Frame = undefined;
        for (0..2) |n| {
            t.ui.clock_ms = @intCast(k * 1000 + n * 500);
            f = try t.frame(200, 100, 1);
            _ = try T.T.ok(&f, run[0]);
            try f.end();
        }
        f = try t.frame(200, 100, 1);
        _ = try T.T.ok(&f, run[1]);
        try f.end();
        t.ui.clock_ms += 100;
        f = try t.frame(200, 100, 1);
        _ = try T.T.ok(&f, run[1]);
        var ink: ?Color = null;
        var radius: ?f32 = null;
        for (f.list.commands.items) |cmd| {
            if (cmd == .glyph) ink = cmd.glyph.color;
            if (cmd == .rect and std.meta.eql(cmd.rect.bounds, T.T.at)) radius = cmd.rect.radius.top_left;
        }
        try tst.expectEqual(ink_a.mix(ink_b, 0.5), ink.?);
        try tst.expectEqual(run[2], radius.?);
        try f.end();
    }
}

// Review of #953 and #955.
const r953 = struct {
    const T = t953;
    const lift: Style = .{ .background = .{ .solid = T.base }, .states = .{ .hover = .{ .transform = .{ .translate = .{ 60, 0 } } } } };

    /// The node labelled `name` in `f`.
    fn node(f: *const Ui.Frame, name: []const u8) ?@import("../core/semantics.zig").Node {
        for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, name)) return n;
        return null;
    }
};

test "review of #953: a state's transform is drawn only: the node keeps its laid-out bounds and a click at its centre lands" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var f = try t.frame(300, 100, 1);
    _ = try T.ok(&f, r953.lift);
    try f.end();
    T.move(&t.ui, 30, 30);
    f = try t.frame(300, 100, 1);
    _ = try T.ok(&f, r953.lift);
    // Drawn moved, the node where it's laid out (where the region is).
    var moved = false;
    for (f.list.commands.items) |c| if (c == .push_group) if (c.push_group.transform) |m| {
        moved = moved or m.e == 60;
    };
    try tst.expect(moved);
    try tst.expectEqual(T.at, r953.node(&f, "OK").?.bounds);
    try f.end();
    // A screen reader's click at the node's centre (AT-SPI's DoAction).
    const c = centreOf(T.at);
    T.t_ui.click(&t.ui, c[0], c[1]);
    f = try t.frame(300, 100, 1);
    try tst.expect(try T.ok(&f, r953.lift));
    try f.end();
}

fn centreOf(r: Rect) [2]f32 {
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

test "review of #953: a style's own transform moves input with what's drawn: its node's centre is where it's hit" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const turned: Style = .{ .background = .{ .solid = T.base }, .transform = .{ .rotate = 90 } };
    var f = try t.frame(300, 200, 1);
    _ = try T.ok(&f, turned);
    const n = r953.node(&f, "OK").?;
    try f.end();
    // The laid-out rect's far end, outside what's drawn turned: nothing.
    T.t_ui.click(&t.ui, T.at.x + T.at.w - 2, T.at.y + 2);
    f = try t.frame(300, 200, 1);
    try tst.expect(!try T.ok(&f, turned));
    try f.end();
    // Where it's drawn (the node's box): clicked.
    const c = centreOf(n.bounds);
    T.t_ui.click(&t.ui, c[0], c[1] + n.bounds.h / 2 - 3);
    f = try t.frame(300, 200, 1);
    try tst.expect(try T.ok(&f, turned));
    try f.end();
}

test "review of #953: a text field and a menu button lifted on hover don't flicker at their edge" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(tst.allocator);
    const ti = @import("text_input.zig");
    const mb = @import("menu_button.zig");
    const items = [_]@import("menu.zig").Item{.{ .label = "One" }};
    // Pointer at the left end: inside the laid-out box, outside the box
    // moved 60 px right.
    T.move(&t.ui, 22, 30);
    var field_id: Id = .none;
    for (0..4) |k| {
        var f = try t.frame(300, 200, 1);
        const r = try ti.textInput(&f, @src(), T.at, tst.allocator, &text, .{ .label = "Name", .style = r953.lift });
        field_id = r.id;
        try tst.expectEqual(k > 0, f.interaction(field_id).hovered);
        try f.end();
    }
    T.move(&t.ui, 22, 130);
    const at2: Rect = .{ .x = 20, .y = 120, .w = 80, .h = 30 };
    for (0..4) |k| {
        var f = try t.frame(300, 200, 1);
        _ = try mb.menuButton(&f, @src(), at2, "Menu", &items, .{ .style = r953.lift, .key = 7 });
        try tst.expectEqual(k > 0, r953.node(&f, "Menu").?.state.hovered);
        try f.end();
    }
}

test "review of #953: a chosen segment and toggle hovered keep the accent; disabled and on, a toggle keeps its mark" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const seg = @import("segmented.zig");
    const hover_only: Style = .{ .states = .{ .hover = .{ .background = .{ .solid = T.hovered } }, .disabled = .{ .background = .{ .solid = T.held } } } };
    var span: usize = 0;
    const bar: Rect = .{ .x = 10, .y = 10, .w = 180, .h = 30 };
    T.move(&t.ui, 40, 25); // the chosen segment
    for (0..2) |_| {
        var f = try t.frame(300, 200, 1);
        _ = try seg.segmented(&f, @src(), bar, &.{ "A", "B" }, &span, .{ .label = "Span", .style = hover_only });
        try f.end();
    }
    var f = try t.frame(300, 200, 1);
    _ = try seg.segmented(&f, @src(), bar, &.{ "A", "B" }, &span, .{ .label = "Span", .style = hover_only });
    try tst.expect(T.fills(&f, f.theme.colors.accent));
    try tst.expect(!T.fills(&f, T.hovered));
    try f.end();
    // A toggle on and disabled: its disabled paint gives way, the mark
    // (the theme's disabled fill) stays.
    var on = true;
    f = try t.frame(300, 200, 1);
    _ = try seg.toggleButton(&f, @src(), .{ .x = 10, .y = 60, .w = 80, .h = 30 }, "Bold", &on, .{ .style = hover_only, .disabled = true });
    try tst.expect(!T.fills(&f, T.held));
    try tst.expect(T.fills(&f, f.theme.colors.border));
    try f.end();
}

test "review of #953: a held press shows the pressed variant alone: no theme hover over it; dragged off, no pressed look" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const held_only: Style = .{ .background = .{ .solid = T.base }, .states = .{ .pressed = .{ .background = .{ .solid = T.held } } } };
    var f = try t.frame(300, 100, 1);
    _ = try T.ok(&f, held_only);
    try f.end();
    T.move(&t.ui, 30, 30);
    T.press(&t.ui, 30, 30, true);
    f = try t.frame(300, 100, 1);
    _ = try T.ok(&f, held_only);
    try tst.expectEqual(T.held, T.fillOf(&f, T.at).?);
    try f.end();
    // Dragged off it, still held: its rest look.
    T.move(&t.ui, 200, 80);
    f = try t.frame(300, 100, 1);
    _ = try T.ok(&f, held_only);
    try tst.expectEqual(T.base, T.fillOf(&f, T.at).?);
    try f.end();
}

test "review of #953: a text field's focused variant shows after a click too; a multi-select's box as well" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const ringed: Style = .{ .background = .{ .solid = T.base }, .states = .{ .focused = .{ .background = .{ .solid = T.chosen } } } };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(tst.allocator);
    var picked: std.ArrayList(std.ArrayList(u8)) = .empty;
    defer picked.deinit(tst.allocator);
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(tst.allocator);
    const box: Rect = .{ .x = 20, .y = 100, .w = 200, .h = 30 };
    const Scene = struct {
        fn build(f: *Ui.Frame, s: Style, tx: *std.ArrayList(u8), pk: *std.ArrayList(std.ArrayList(u8)), q: *std.ArrayList(u8)) !void {
            _ = try @import("text_input.zig").textInput(f, @src(), t953.at, tst.allocator, tx, .{ .label = "Name", .style = s });
            _ = try @import("combobox.zig").multiSelect(f, @src(), .{ .x = 20, .y = 100, .w = 200, .h = 30 }, tst.allocator, pk, q, &.{ "Red", "Blue" }, .{ .label = "Colors", .style = s });
        }
    };
    var f = try t.frame(300, 200, 1);
    try Scene.build(&f, ringed, &text, &picked, &query);
    try f.end();
    T.t_ui.click(&t.ui, 30, 30);
    for (0..2) |_| {
        f = try t.frame(300, 200, 1);
        try Scene.build(&f, ringed, &text, &picked, &query);
        try f.end();
    }
    f = try t.frame(300, 200, 1);
    try Scene.build(&f, ringed, &text, &picked, &query);
    try tst.expectEqual(T.chosen, T.fillOf(&f, T.at).?);
    try tst.expectEqual(T.base, T.fillOf(&f, box).?);
    try f.end();
    // A multi-select, its field clicked.
    T.t_ui.click(&t.ui, 60, 115);
    for (0..2) |_| {
        f = try t.frame(300, 200, 1);
        try Scene.build(&f, ringed, &text, &picked, &query);
        try f.end();
    }
    f = try t.frame(300, 200, 1);
    try Scene.build(&f, ringed, &text, &picked, &query);
    try tst.expectEqual(T.chosen, T.fillOf(&f, box).?);
    try f.end();
}

test "review of #955: a hover's paint fades in from nothing and back out, on a segment too" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const s: Style = .{ .states = .{ .hover = .{ .background = .{ .solid = T.b } } }, .transition = T.lin };
    _ = try T.at(&t, 0, s);
    T.T.move(&t.ui, 30, 30);
    _ = try T.at(&t, 1000, s);
    const half = (try T.at(&t, 1100, s)).fill.?;
    try tst.expectEqual(T.b.fade(0).mix(T.b, 0.5), half);
    try tst.expect(half.a > 0 and half.a < 255);
    _ = try T.at(&t, 1300, s);
    // Out: a segment not chosen, hovered then left, fades.
    const seg = @import("segmented.zig");
    var span: usize = 1;
    const bar: Rect = .{ .x = 10, .y = 10, .w = 180, .h = 30 };
    const frame = struct {
        fn build(tu: *T.T.t_ui.TestUi, ms: i64, st: Style, sp: *usize) !?Color {
            tu.ui.clock_ms = ms;
            var f = try tu.frame(300, 200, 1);
            _ = try seg.segmented(&f, @src(), .{ .x = 10, .y = 10, .w = 180, .h = 30 }, &.{ "A", "B" }, sp, .{ .label = "Span", .style = st });
            var got: ?Color = null;
            for (f.list.commands.items) |c| if (c == .rect and c.rect.color.r == T.b.r and c.rect.color.g == T.b.g and c.rect.color.b == T.b.b) {
                got = c.rect.color;
            };
            try f.end();
            return got;
        }
    };
    _ = bar;
    T.T.move(&t.ui, 40, 25);
    _ = try frame.build(&t, 2000, s, &span);
    _ = try frame.build(&t, 2050, s, &span);
    try tst.expectEqual(@as(u8, 255), (try frame.build(&t, 2300, s, &span)).?.a);
    T.T.move(&t.ui, 250, 150);
    _ = try frame.build(&t, 3000, s, &span);
    const out = (try frame.build(&t, 3100, s, &span)).?;
    try tst.expect(out.a > 0 and out.a < 255);
    try tst.expectEqual(null, try frame.build(&t, 3300, s, &span));
}

test "review of #955: a state's opacity over a backdrop frosts outside its group, at its opacity" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const pane = @import("pane.zig");
    const id: Id = .of(.none, @src(), 0);
    const glass: Style = .{ .background = .{ .solid = .hexa(0x1e1e2ecc) }, .backdrop = .{ .blur = 8 }, .states = .{ .hover = .{ .opacity = 0.5 } } };
    const area: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 80 };
    T.T.move(&t.ui, 50, 50);
    var f: Ui.Frame = undefined;
    for (0..2) |_| {
        f = try t.frame(200, 100, 1);
        const p = try pane.beginPanel(&f, area, .{ .id = id, .style = glass });
        p.end();
        if (f.interaction(id).hovered) break;
        try f.end();
    }
    // The frost's group comes before the opacity group, at its opacity,
    // holding nothing; the opacity group holds no backdrop.
    const cmds = f.list.commands.items;
    var frost_at: ?usize = null;
    var fade_at: ?usize = null;
    for (cmds, 0..) |c, k| if (c == .push_group) {
        if (c.push_group.backdrop.len > 0) frost_at = k;
        if (c.push_group.backdrop.len == 0 and c.push_group.opacity == 128) fade_at = k;
    };
    try tst.expect(frost_at.? < fade_at.?);
    try tst.expectEqual(128, cmds[frost_at.?].push_group.opacity);
    try tst.expect(cmds[frost_at.? + 1] == .pop_group);
    try f.end();
}

test "review of #953: a card holding the keyboard's focus shows its hover look; a click's focus doesn't" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const pane = @import("pane.zig");
    const id: Id = .of(.none, @src(), 0);
    const lifted: Color = .hex(0x45475a);
    const card: Style = .{ .background = .{ .solid = T.base }, .states = .{ .hover = .{ .background = .{ .solid = lifted } } } };
    const area: Rect = .{ .x = 10, .y = 10, .w = 140, .h = 80 };
    const build = struct {
        fn of(f: *Ui.Frame, cid: Id, s: Style, r: Rect) !void {
            const p = try pane.beginPanel(f, r, .{ .id = cid, .style = s });
            _ = try t953.button_mod.button(f, @src(), .{ .x = 30, .y = 40, .w = 60, .h = 30 }, "Go", .{});
            p.end();
        }
    }.of;
    var f = try t.frame(300, 200, 1);
    try build(&f, id, card, area);
    try f.end();
    T.t_ui.key(&t.ui, .tab);
    for (0..2) |_| {
        f = try t.frame(300, 200, 1);
        try build(&f, id, card, area);
        try f.end();
    }
    f = try t.frame(300, 200, 1);
    try build(&f, id, card, area);
    try tst.expectEqual(lifted, T.fillOf(&f, area).?);
    try f.end();
    // Clicked (the pointer then left): no focus ring, no lift.
    T.t_ui.click(&t.ui, 50, 55);
    T.move(&t.ui, 290, 190);
    for (0..2) |_| {
        f = try t.frame(300, 200, 1);
        try build(&f, id, card, area);
        try f.end();
    }
    f = try t.frame(300, 200, 1);
    try build(&f, id, card, area);
    try tst.expectEqual(T.base, T.fillOf(&f, area).?);
    try f.end();
}

test "golden: review of #953 a card hovered in high contrast; audited" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    t.ui.high_contrast = true;
    for (0..2) |frame| {
        if (frame == 1) T.move(&t.ui, 250, 170);
        var f = try t.frame(352, 216, 1);
        try statesScene(&f);
        if (frame == 0) {
            try f.end();
            continue;
        }
        const bm = try t.render(&f);
        defer tst.allocator.free(bm.pixels);
        try @import("../render/golden.zig").expectMatches(bm, "states_card_high_contrast");
        const audit = @import("../core/audit.zig");
        var found = try audit.audit(tst.allocator, audit.Input.fromFrame(&f, bm));
        defer found.deinit();
        try found.expectAccessible(.{});
    }
}

test "review of #953: a toolbar's style is checked over the surface it sits on" {
    if (builtin.mode != .debug) return error.SkipZigTest; // checked only in Debug builds
    tst.log_level = .err; // its warnings are expected
    var t: t953.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.theme = Theme.light;
    t.ui.theme.colors.surface = .hex(0x000000);
    var f = try t.frame(300, 100, 1);
    const w = f.contrast_warned.?;
    const n = w.len;
    // Half black: over the black surface it's black, under the light
    // theme's dark text; over white it would read.
    try @import("toolbar.zig").toolbar(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, &.{}, .{ .style = .{ .background = .{ .solid = .hexa(0x00000060) } } });
    try tst.expectEqual(1, w.len - n);
    try f.end();
}

test "review of #955: a segment chosen while its hover paint fades out shows the accent at once" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const seg = @import("segmented.zig");
    const s: Style = .{ .states = .{ .hover = .{ .background = .{ .solid = T.b } } }, .transition = T.lin };
    var span: usize = 1;
    const build = struct {
        fn of(tu: *T.T.t_ui.TestUi, ms: i64, st: Style, sp: *usize) !bool {
            tu.ui.clock_ms = ms;
            var f = try tu.frame(300, 200, 1);
            _ = try seg.segmented(&f, @src(), .{ .x = 10, .y = 10, .w = 180, .h = 30 }, &.{ "A", "B" }, sp, .{ .label = "Span", .style = st });
            const lit = t953.fills(&f, f.theme.colors.accent);
            try f.end();
            return lit;
        }
    }.of;
    t.ui.reduced_motion = false;
    _ = try build(&t, 0, s, &span);
    T.T.move(&t.ui, 40, 25); // A
    _ = try build(&t, 10, s, &span);
    _ = try build(&t, 500, s, &span);
    T.T.t_ui.click(&t.ui, 40, 25);
    _ = try build(&t, 1000, s, &span);
    try tst.expectEqual(0, span);
    // The slide's done; the hover paint still fading: the accent drawn.
    t.ui.reduced_motion = false;
    var lit = false;
    var ms: i64 = 1050;
    while (ms < 1200) : (ms += 50) lit = try build(&t, ms, s, &span);
    try tst.expect(lit);
}

test "review of #953: a chosen tab held then dragged off loses the press's overlay" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const tabs = @import("tabs.zig");
    var sel: usize = 0;
    const build = struct {
        fn of(tu: *T.t_ui.TestUi, sp: *usize) !?Color {
            var f = try tu.frame(300, 100, 1);
            const w0 = tabs.tabWidth(&f, "One", false, false);
            _ = try tabs.tabs(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, &.{ "One", "Two" }, sp, .{ .style = t953.style });
            const got = t953.fillOf(&f, .{ .x = 0, .y = 0, .w = w0, .h = 30 });
            try f.end();
            return got;
        }
    }.of;
    _ = try build(&t, &sel);
    T.move(&t.ui, 5, 15);
    T.press(&t.ui, 5, 15, true);
    _ = try build(&t, &sel);
    const held = (try build(&t, &sel)).?;
    try tst.expect(held.a > 0 and held.a < 255); // the overlay over the chosen paint
    T.move(&t.ui, 250, 80);
    _ = try build(&t, &sel);
    try tst.expectEqual(T.chosen, (try build(&t, &sel)).?);
}

test "review of #953: a combobox's box shows its style's focused variant once clicked" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    const ringed: Style = .{ .background = .{ .solid = T.base }, .states = .{ .focused = .{ .background = .{ .solid = T.chosen } } } };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(tst.allocator);
    const build = struct {
        fn of(tu: *T.t_ui.TestUi, s: Style, tx: *std.ArrayList(u8)) !?Color {
            var f = try tu.frame(300, 200, 1);
            _ = try @import("combobox.zig").combobox(&f, @src(), t953.at, tst.allocator, tx, &.{ "Red", "Blue" }, .{ .label = "Color", .style = s });
            const got = t953.fillOf(&f, t953.at);
            try f.end();
            return got;
        }
    }.of;
    _ = try build(&t, ringed, &text);
    T.t_ui.click(&t.ui, 30, 30);
    _ = try build(&t, ringed, &text);
    _ = try build(&t, ringed, &text);
    try tst.expectEqual(T.chosen, (try build(&t, ringed, &text)).?);
}

test "review of #955: keyboard focus shows a box faded by a transition whole at once, its ring too" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const s: Style = .{ .background = .{ .solid = T.a }, .states = .{ .hover = .{ .opacity = 0 } }, .transition = T.lin };
    _ = try T.at(&t, 0, s);
    T.T.move(&t.ui, 30, 30);
    _ = try T.at(&t, 1000, s);
    _ = try T.at(&t, 1300, s); // settled, hovered, transparent
    T.T.t_ui.key(&t.ui, .tab);
    t.ui.clock_ms = 1300;
    var f = try t.frame(200, 100, 1);
    _ = try T.T.ok(&f, s);
    for (f.list.commands.items) |cmd| if (cmd == .push_group) try tst.expectEqual(255, cmd.push_group.opacity);
    try f.end();
}

test "review of #997: focus left mid-fade fades out from the opaque box it drew, not the hidden value under it" {
    const T = t955;
    var t: T.T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const s: Style = .{ .background = .{ .solid = T.a }, .states = .{ .hover = .{ .opacity = 0 } }, .transition = T.lin };
    _ = try T.at(&t, 0, s);
    T.T.move(&t.ui, 30, 30);
    _ = try T.at(&t, 1000, s);
    _ = try T.at(&t, 1300, s); // settled, hovered, transparent
    T.T.t_ui.key(&t.ui, .tab);
    _ = try T.at(&t, 1300, s); // focused: opaque at once
    _ = try T.at(&t, 1350, s);
    t.ui.input.focused = .none; // blurred, the pointer still over it
    t.ui.clock_ms = 1350;
    var f = try t.frame(200, 100, 1);
    _ = try T.T.ok(&f, s);
    // Fully opaque draws no group, or one at 255.
    for (f.list.commands.items) |cmd| if (cmd == .push_group) try tst.expectEqual(255, cmd.push_group.opacity);
    try f.end();
}

test "review of #953: a state's opacity group holds what's drawn inside, a child's shadow past the box too" {
    const T = t953;
    var t: T.t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const s: Style = .{ .states = .{ .hover = .{ .opacity = 0.5 } } };
    var f = try t.frame(300, 200, 1);
    const box: Rect = .{ .x = 50, .y = 50, .w = 100, .h = 60 };
    const sty = try beginStyled(&f, .of(.none, @src(), 0), box, s, .{ .hover = true }, .{});
    try f.draw(.{ .shadow = .{ .bounds = .{ .x = 98, .y = 58, .w = 84, .h = 44 }, .color = .hex(0x000000), .blur = 0, .spread = 0, .radius = .all(0) } });
    sty.end();
    var group: ?DrawGroup = null;
    for (f.list.commands.items) |c| if (c == .push_group) {
        group = c.push_group;
    };
    try tst.expect(group.?.bounds.x + group.?.bounds.w >= 182);
    try tst.expect(group.?.bounds.x <= 50 - shadowReach(&f, &.{}));
    try f.end();
}
