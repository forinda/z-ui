// SPDX-License-Identifier: MIT

//! Input routing: which widget an event goes to. While a frame is built,
//! each interactive widget registers a region (its ID, a rectangle and
//! what it senses); the next frame's events are routed against those
//! regions, the topmost (registered last, drawn on top) first. A UI
//! rebuilt every frame can't know where widgets are before building them,
//! so routing uses where they were one frame ago, as every immediate-mode
//! UI does.
//!
//! Routing gives every frame:
//! - `hovered`: the widget under the pointer (none while another is held);
//! - `pressed`, `clicked`: the left button went down on a widget, or came
//!   up over the widget it went down on;
//! - `active`: the widget held by the left button, from press to release
//!   (dragging);
//! - `focused`: the widget keyboard input goes to, set by clicking a
//!   focusable widget (kept by clicking a widget that isn't, cleared by
//!   clicking where there is none) and moved by Tab and Shift+Tab in
//!   registration order, unless the focused widget keeps Tab;
//! - for each scroll event, the topmost scroll region under the pointer.
//!
//! Lookups that need a sense (click, scroll, focus) pass down through
//! regions without it: a wheel over a button in a scroll view scrolls the
//! view. A region with `block` stops them: a popup over a scroll view
//! keeps the wheel from the view beneath, a panel over a text field keeps
//! a press from focusing it.

const std = @import("std");
const Ui = @import("Ui.zig");
const Id = @import("id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const Transform = @import("../render/path.zig").Transform;
const Event = @import("../platform/event.zig").Event;
const Mods = @import("../platform/key.zig").Mods;
const Key = @import("../platform/key.zig").Key;

/// What a region responds to.
pub const Sense = struct {
    click: bool = false,
    scroll: bool = false,
    focus: bool = false,
    /// Keeps Tab while focused (a text editor indents with it) instead of
    /// letting it move focus.
    tab: bool = false,
    /// Hides what's beneath from clicks, scrolls and focus, even those it
    /// doesn't take itself: for overlays (popups, menus, dialogs).
    /// Without it, a region passes what it doesn't sense to the regions
    /// beneath (a wheel over a button in a scroll view scrolls the view).
    block: bool = false,
    /// Keeps keyboard focus among the regions above it: Tab cycles only
    /// there, and a widget beneath loses focus (a modal dialog's
    /// backdrop).
    trap: bool = false,
    /// Takes right presses (a context menu's area). A region that takes
    /// nothing else isn't hovered and leaves clicks to those beneath.
    context: bool = false,
    /// A middle press focuses it (a text field's middle-click paste), so
    /// keys and text after it in the same frame go to it.
    paste: bool = false,
    /// #953: hovered while the pointer is over it or a region registered
    /// inside its range (`Frame.beginWithin`, `Region.extent`), the
    /// topmost there; takes nothing, not even hover, and passes all to
    /// those beneath.
    within: bool = false,
    /// #1139: claims a press that moves past `drag_threshold` before it's
    /// let go: a draggable row under a button keeps the drag, the button
    /// the click. Takes a press where nothing above takes a click.
    drag: bool = false,
    /// #1139: claims a press held still `long_press_ms`.
    long_press: bool = false,
};

/// #1139: how far a press moves, logical px, before it's a drag.
pub const drag_threshold = 8;
/// #1139: how long a press is held still, ms, before it's a long press.
pub const long_press_ms = 500;

/// #1139: a drag: where the press went down and where the pointer is,
/// in the frame's pixels.
pub const Drag = struct {
    from: Event.Point,
    to: Event.Point,
    /// It became one this frame.
    started: bool = false,
    /// Let go this frame (the drag's last step).
    ended: bool = false,
};

/// An interactive widget's area, in pixels.
pub const Region = struct {
    id: Id,
    rect: Rect,
    sense: Sense,
    /// The focus group it is in (`Frame.beginFocusGroup`), or none.
    group: Id = .none,
    /// Tab may land on it. In a focus group only one member is (a
    /// roving tabindex): the others are reached with the arrow keys.
    tab_stop: bool = true,
    /// #954: built inside `Frame.pushTransform`: `rect` is where it was
    /// laid out, and this takes the window's pixels there (the
    /// transforms' inverse), so it's hit where it's drawn.
    inverse: ?Transform = null,
    /// #954: an input clip (`Frame.pushInputClip`) around the
    /// transforms, in the window's pixels.
    clip: ?Rect = null,
    /// #953: a `Sense.within` region's range: the regions after it that
    /// are inside it.
    extent: u32 = 0,

    /// Whether the pointer at `p` (the window's pixels) is on it.
    pub fn hits(r: Region, p: Event.Point) bool {
        if (r.clip) |c| if (!contains(c, p)) return false;
        const t = r.inverse orelse return contains(r.rect, p);
        const q = t.apply(.{ .x = p.x, .y = p.y });
        return contains(r.rect, .{ .x = q.x, .y = q.y });
    }
};

/// How one widget is being interacted with this frame.
pub const Interaction = struct {
    hovered: bool = false,
    /// The left button went down on it this frame.
    pressed: bool = false,
    /// Where it went down (pixels, the frame's scale), when `pressed`.
    pressed_at: Event.Point = .{ .x = 0, .y = 0 },
    /// The left button is held on it (pressed on it, not yet released).
    active: bool = false,
    /// The left button came up over it after going down on it.
    clicked: bool = false,
    focused: bool = false,
    /// #1139: a drag it won (`Sense.drag`), moving or let go this frame.
    drag: ?Drag = null,
    /// #1139: a long press it won this frame (`Sense.long_press`).
    long_pressed: bool = false,
    /// #1139: a press it held went to another (a drag or a long press
    /// claimed it), or the pointer was taken (a popup, a modal, the
    /// pointer gone): no click follows. Its outcome, as `pointercancel`.
    cancelled: bool = false,
};

/// Presses setting the focus kept per frame (`Input.focusPressAfter`).
/// ponytail: a fixed 16 (one left click a frame, #534; the rest middle
/// pastes); past it a press is taken to come right after any event
/// asked about. A list in the frame's arena if that ever matters.
const max_focus_presses = 16;

/// `Sense.within` regions hovered at once, at most (`Input.within_hovered`).
pub const max_within = 8;

/// Routing state, kept across frames.
pub const Input = struct {
    gpa: std.mem.Allocator,
    /// Regions from the last frame: this frame's events are routed to them.
    regions: std.ArrayList(Region) = .empty,
    /// The scale `regions` are in.
    regions_scale: f32 = 1,
    /// How many of `regions` are the base layer's (the rest are layers
    /// over it: popups, dialogs); unknown (max) when the frame wasn't
    /// ended.
    regions_base: usize = std.math.maxInt(usize),
    /// Regions the frame being built registers.
    next: std.ArrayList(Region) = .empty,
    next_scale: f32 = 1,
    /// `regions_base` of the frame being built, set by `Frame.end`.
    next_base: usize = std.math.maxInt(usize),
    hovered: Id = .none,
    pressed: Id = .none,
    active: Id = .none,
    clicked: Id = .none,
    /// Where `pressed` went down, in the frame's scale.
    pressed_at: Event.Point = .{ .x = 0, .y = 0 },
    focused: Id = .none,
    /// #953: the `Sense.within` regions hovered (`Frame.beginWithin`),
    /// innermost last.
    // ponytail: 8 nested; past it the outer ones aren't hovered. A
    // list if cards nest deeper.
    within_hovered: [max_within]Id = undefined,
    within_n: usize = 0,
    /// The focus came with the keyboard (Tab, Shift+Tab), not a press
    /// or the app: a focused widget's tooltip shows (WAI-ARIA tooltip).
    focus_by_key: bool = false,
    /// The focus ring shows (`Frame.focusVisible`, CSS's
    /// `:focus-visible`, GTK's `GtkWindow:focus-visible`): on at any key
    /// press but a modifier's alone, off at a pointer press (mouse, a
    /// touch's tap, a pen's tip); the app moving the focus keeps it.
    focus_visible: bool = false,
    /// #1044: the widget whose keys are all its own (a shortcut field
    /// recording), as last frame said (`Frame.keepKeys`): the app's
    /// shortcuts and the menu bar's keys pass its keys by.
    keeps_keys: Id = .none,
    /// This frame's, for the next.
    keeps_keys_next: Id = .none,
    /// This frame's presses that set the focus (to the widget it was on
    /// too), by event index, in order: `focusPressAfter`.
    focus_presses: [max_focus_presses]u32 = undefined,
    focus_presses_n: usize = 0,
    /// More such presses came than `focus_presses` holds.
    focus_presses_more: bool = false,
    /// The events came before a frame was built were split over several
    /// frames (`Ui.begin`: one click a frame, #534) and some are still
    /// to come: those frames route against the regions the first of
    /// them did, where the widgets were when the user clicked, not where
    /// the frames between put them.
    split: bool = false,

    /// #1139: the press going on: who may claim it, and whether one did.
    gesture: struct {
        at: Event.Point = .{ .x = 0, .y = 0 },
        ms: i64 = 0,
        drag: Id = .none,
        long: Id = .none,
        decided: enum { none, drag, long } = .none,
        /// The frame's scale `at` is in: rebased as the scale changes.
        scale: f32 = 1,
    } = .{},
    /// The drag under way (`Sense.drag`), and the pointer's place.
    dragging: Id = .none,
    drag_from: Event.Point = .{ .x = 0, .y = 0 },
    drag_to: Event.Point = .{ .x = 0, .y = 0 },
    /// This frame's: a drag let go, a long press, a press cancelled.
    drag_started: Id = .none,
    drag_ended: Id = .none,
    long_pressed: Id = .none,
    cancelled: Id = .none,
    /// More cancelled this frame (a hand-off, then a leave): each told.
    cancelled_more: [3]Id = @splat(.none),
    /// The frame clock (`Ui` sets it before `beginFrame`).
    now_ms: i64 = 0,

    /// Routing with no regions yet.
    pub fn init(gpa: std.mem.Allocator) Input {
        return .{ .gpa = gpa };
    }

    /// Frees the regions.
    pub fn deinit(in: *Input) void {
        in.regions.deinit(in.gpa);
        in.next.deinit(in.gpa);
    }

    /// Starts a frame at `scale`: routes `events` (which start with the
    /// pointer at `pointer_before`, in `scale_before`) to last frame's
    /// regions, and fills `targets` (one per event) with the widget each
    /// goes to: for a scroll, the topmost scroll region under the
    /// pointer; for a left or middle press, the widget pressed; for keys, text,
    /// preedits and pastes, the widget focused when it came (a Tab moves
    /// the rest); none for others.
    /// While `held`, last frame's regions are dropped and the ones
    /// routed against before are kept (`split`).
    /// #1139: a press held still `long_press_ms`: the long press.
    fn takeLongPress(in: *Input) void {
        if (in.active != .none and in.gesture.decided == .none and in.gesture.long != .none and in.now_ms - in.gesture.ms >= long_press_ms) {
            in.gesture.decided = .long;
            if (in.active != in.gesture.long) in.cancel(in.active);
            in.active = in.gesture.long;
            in.long_pressed = in.gesture.long;
        }
    }

    pub fn beginFrame(in: *Input, targets: []Id, events: []const Event, pointer_before: ?Event.Point, scale_before: f32, scale: f32, held: bool) void {
        std.debug.assert(targets.len == events.len);
        if (!held) {
            std.mem.swap(std.ArrayList(Region), &in.regions, &in.next);
            in.regions_scale = in.next_scale;
            in.regions_base = in.next_base;
        }
        // A held frame (a split batch's next part) is a frame for keys
        // too: the claim the last part made is this one's, and one no
        // longer made is gone (review of #1044).
        in.keeps_keys = in.keeps_keys_next;
        in.keeps_keys_next = .none;
        in.next.clearRetainingCapacity();
        in.next_scale = scale;
        in.next_base = std.math.maxInt(usize);
        in.pressed = .none;
        in.clicked = .none;
        in.drag_started = .none;
        in.drag_ended = .none;
        in.long_pressed = .none;
        in.cancelled = .none;
        in.cancelled_more = @splat(.none);
        in.focus_presses_n = 0;
        in.focus_presses_more = false;
        // A widget that wasn't built can't be held or take keys. Held:
        // the frames before built what the app focused since, which
        // the regions kept don't have.
        if (!held) {
            // #1139: a press whose widget went, or that a trap now keeps
            // the focus away from (a modal over it): cancelled.
            if (in.active != .none and (!in.has(in.active) or !in.inTrap(in.active))) in.cancelPress();
            if (!in.has(in.active)) in.active = .none;
            // Candidates whose widgets went claim nothing.
            if (!in.has(in.gesture.drag)) in.gesture.drag = .none;
            if (!in.has(in.gesture.long)) in.gesture.long = .none;
            if (!in.has(in.focused)) in.focused = .none;
            if (in.focused != .none and !in.inTrap(in.focused)) in.focused = .none;
        }

        var pointer = pointer_before;
        var pointer_scale = scale_before;
        for (events, targets, 0..) |e, *target, n| {
            Ui.trackPointer(&pointer, &pointer_scale, e);
            target.* = .none;
            const at = in.inRegions(pointer, pointer_scale);
            switch (e) {
                .pointer_button => |b| if (b.pressed) {
                    in.focus_visible = false;
                },
                .key => |k| if (k.pressed and !isModifier(k.sym)) {
                    in.focus_visible = true;
                },
                else => {},
            }
            switch (e) {
                .pointer_button => |b| if (b.button == .right) {
                    if (b.pressed) target.* = in.topmost(at, .context);
                } else if (b.button == .middle) {
                    // A middle-click paste: the widget pressed takes it
                    // (and focus, if it pastes: `Sense.paste`), nothing
                    // else changes.
                    if (b.pressed) {
                        target.* = in.topmost(at, .click);
                        if (target.* != .none and in.topmost(at, .paste) == target.*) {
                            in.focused = target.*;
                            in.focus_by_key = false;
                            in.focusPressed(n);
                        }
                    }
                } else if (b.button == .left) {
                    if (b.pressed) {
                        in.active = in.topmost(at, .click);
                        // #1139: who may claim it, by moving or holding.
                        const factor0 = if (pointer_scale != 0) scale / pointer_scale else 1;
                        in.gesture = .{ .at = .{ .x = b.x * factor0, .y = b.y * factor0 }, .ms = in.now_ms, .drag = in.topmost(at, .drag), .long = in.topmost(at, .long_press), .scale = scale };
                        if (in.active == .none) in.active = if (in.gesture.drag != .none) in.gesture.drag else in.gesture.long;
                        in.pressed = in.active;
                        target.* = in.active;
                        // The frame's scale (the pointer may be in an
                        // older one before a resize in this frame).
                        const factor = if (pointer_scale != 0) scale / pointer_scale else 1;
                        in.pressed_at = .{ .x = b.x * factor, .y = b.y * factor };
                        // A focusable widget takes focus, nothing at all
                        // clears it, a widget that isn't (a toolbar
                        // button) leaves it.
                        const focus = in.topmost(at, .focus);
                        if (focus != .none or in.topmost(at, null) == .none) {
                            in.focused = focus;
                            in.focus_by_key = false;
                            in.focusPressed(n);
                        }
                    } else {
                        // Held past the long press before this frame saw
                        // it: the long press, not a click.
                        in.takeLongPress();
                        const claimed = in.gesture.decided != .none;
                        if (!claimed and in.active != .none and in.topmost(at, .click) == in.active) in.clicked = in.active;
                        if (in.dragging != .none) {
                            const factor = if (pointer_scale != 0) scale / pointer_scale else 1;
                            in.drag_to = .{ .x = b.x * factor, .y = b.y * factor };
                            in.drag_ended = in.dragging;
                            in.dragging = .none;
                        }
                        in.gesture = .{};
                        in.active = .none;
                    }
                },
                // #1139: every motion sample to the widget held, else the
                // one under it (`Frame.samples`); past the threshold a
                // press is a drag.
                .pointer_motion => |m| {
                    // The press's origin in this frame's scale.
                    // Only while a press lives: a drag that ended keeps its
                    // origin (the gesture reset after its release).
                    if (in.active != .none and in.gesture.scale != scale and in.gesture.scale > 0) {
                        const k = scale / in.gesture.scale;
                        in.gesture.at = .{ .x = in.gesture.at.x * k, .y = in.gesture.at.y * k };
                        in.drag_from = .{ .x = in.drag_from.x * k, .y = in.drag_from.y * k };
                        in.gesture.scale = scale;
                    }
                    const factor = if (pointer_scale != 0) scale / pointer_scale else 1;
                    const dx = m.x * factor - in.gesture.at.x;
                    const dy = m.y * factor - in.gesture.at.y;
                    const t = drag_threshold * scale;
                    const moved = dx * dx + dy * dy > t * t;
                    // Moved away, it's no long press.
                    if (moved and in.gesture.decided == .none) in.gesture.long = .none;
                    if (in.active != .none and in.gesture.decided == .none and in.gesture.drag != .none) {
                        if (moved) {
                            in.gesture.decided = .drag;
                            if (in.active != in.gesture.drag) in.cancel(in.active);
                            in.active = in.gesture.drag;
                            in.dragging = in.gesture.drag;
                            in.drag_started = in.gesture.drag;
                            in.drag_from = in.gesture.at;
                        }
                    }
                    if (in.dragging != .none) in.drag_to = .{ .x = m.x * factor, .y = m.y * factor };
                    // To the widget that holds the press after it (the
                    // sample that started a drag is the drag's), else the
                    // one under it.
                    target.* = if (in.active != .none) in.active else in.topmost(at, null);
                },
                .scroll => target.* = in.topmost(at, .scroll),
                // The compositor ended the press elsewhere (a grab broke):
                // no release follows, so let go here.
                .pointer_leave => if (in.active != .none) in.cancelPress(),
                // Tab and Shift+Tab move focus; with Ctrl or Alt they are
                // the app's.
                .key => |k| {
                    target.* = in.focused;
                    if (k.sym == .tab and k.pressed and !k.mods.ctrl and !k.mods.alt and !in.keepsTab()) {
                        in.cycleFocus(k.mods.shift);
                        in.focus_by_key = true;
                    }
                },
                // To the widget focused when it came: a Tab before it in
                // this frame has already moved focus.
                .text, .preedit, .paste => target.* = in.focused,
                else => {},
            }
        }
        // #1139: held still long enough, a long press.
        in.takeLongPress();
        const at = in.inRegions(pointer, pointer_scale);
        in.hovered = in.topmost(at, null);
        if (in.active != .none and in.hovered != in.active) in.hovered = .none;
        in.hoverWithin(at);
    }

    /// Whether a region with `s` takes no hover of its own: only
    /// scrolls, right presses or a card's range (review of #953).
    fn hoverless(s: Sense) bool {
        var rest = s;
        rest.scroll = false;
        rest.context = false;
        rest.within = false;
        return std.meta.eql(rest, Sense{});
    }

    /// The `Sense.within` regions whose range holds the topmost region
    /// at `p` taking hover (no blocking region above it), or that are
    /// at `p` above it themselves, while no press is held outside them.
    fn hoverWithin(in: *Input, p: ?Event.Point) void {
        in.within_n = 0;
        const q = p orelse return;
        const regions = in.regions.items;
        var top: ?usize = null;
        var i = regions.len;
        while (i > 0) {
            i -= 1;
            const r = regions[i];
            if (r.hits(q) and !hoverless(r.sense)) {
                top = i;
                break;
            }
        }
        for (regions, 0..) |r, k| {
            if (!r.sense.within or in.within_n == max_within) continue;
            const holds = if (top) |t| k <= t and t <= k + r.extent else false;
            const above = (top == null or k > top.?) and r.hits(q);
            if (!holds and !above) continue;
            if (in.active != .none) {
                const held = for (regions[k..@min(k + r.extent + 1, regions.len)]) |x| {
                    if (x.id == in.active) break true;
                } else false;
                if (!held) continue;
            }
            in.within_hovered[in.within_n] = r.id;
            in.within_n += 1;
        }
    }

    /// A modifier (or lock) key alone: it doesn't show the focus ring,
    /// as GTK's `gdk_key_event_is_modifier`.
    fn isModifier(k: Key) bool {
        return switch (k) {
            .shift_left, .shift_right, .control_left, .control_right, .alt_left, .alt_right, .super_left, .super_right, .alt_gr, .caps_lock, .num_lock, .scroll_lock => true,
            else => false,
        };
    }

    /// Notes that the press at event `n` set the focus.
    fn focusPressed(in: *Input, n: usize) void {
        if (in.focus_presses_n == max_focus_presses) {
            in.focus_presses_more = true;
            return;
        }
        in.focus_presses[in.focus_presses_n] = @intCast(n);
        in.focus_presses_n += 1;
    }

    /// The first event after `k` that was a press setting the focus (on
    /// whatever widget, the one focused already too); null when none
    /// did. Past what it holds (`max_focus_presses`), where the others
    /// came isn't known: one is taken to come at `k + 1`.
    pub fn focusPressAfter(in: *const Input, k: usize) ?usize {
        for (in.focus_presses[0..in.focus_presses_n]) |n| if (n > k) return n;
        if (in.focus_presses_more) return k + 1;
        return null;
    }

    /// Index of the first region focus may go to: above the topmost
    /// trap, or 0.
    fn trapStart(in: *const Input) usize {
        var i = in.regions.items.len;
        while (i > 0) {
            i -= 1;
            if (in.regions.items[i].sense.trap) return i + 1;
        }
        return 0;
    }

    /// The topmost region that traps focus (a modal dialog's backdrop)
    /// last frame, or none.
    pub fn topTrap(in: *const Input) Id {
        const start = in.trapStart();
        return if (start > 0) in.regions.items[start - 1].id else .none;
    }

    /// Whether widget `id` (as of last frame) is above the topmost trap,
    /// where the keyboard may go: everywhere when there's no trap.
    pub fn inTrap(in: *const Input, id: Id) bool {
        for (in.regions.items[in.trapStart()..]) |r| if (r.id == id) return true;
        return false;
    }

    fn keepsTab(in: *const Input) bool {
        for (in.regions.items) |r| if (r.id == in.focused and r.sense.tab) return true;
        return false;
    }

    /// Registers a region for routing the next frame's events.
    pub fn add(in: *Input, r: Region) error{OutOfMemory}!void {
        try in.next.append(in.gpa, r);
    }

    /// Whether the focus is on a region in the range of `Sense.within`
    /// region `id` (as of last frame): a card holding the focus, CSS's
    /// `:focus-within`.
    pub fn holdsFocus(in: *const Input, id: Id) bool {
        if (id == .none or in.focused == .none) return false;
        const regions = in.regions.items;
        for (regions, 0..) |r, k| if (r.id == id and r.sense.within) {
            for (regions[k + 1 .. @min(k + r.extent + 1, regions.len)]) |x| if (x.id == in.focused) return true;
        };
        return false;
    }

    /// #1139: the press going on ends with no click: cancelled.
    /// `id` told cancelled this frame, beside any told before it.
    fn cancel(in: *Input, id: Id) void {
        if (id == .none or in.cancelled == id) return;
        if (in.cancelled == .none) {
            in.cancelled = id;
            return;
        }
        for (&in.cancelled_more) |*c| {
            if (c.* == id) return;
            if (c.* == .none) {
                c.* = id;
                return;
            }
        }
    }

    fn cancelPress(in: *Input) void {
        in.cancel(in.active);
        if (in.dragging != .none) in.drag_ended = in.dragging;
        in.dragging = .none;
        in.gesture = .{};
        in.active = .none;
    }

    /// #1139: when a long press may come: the press's time plus
    /// `long_press_ms`, while one is undecided; null none.
    pub fn longPressDue(in: *const Input) ?i64 {
        if (in.active == .none or in.gesture.decided != .none or in.gesture.long == .none) return null;
        return in.gesture.ms + long_press_ms;
    }

    /// How `id` is being interacted with this frame.
    pub fn interaction(in: *const Input, id: Id) Interaction {
        if (id == .none) return .{};
        return .{
            .hovered = in.hovered == id or for (in.within_hovered[0..in.within_n]) |w| {
                if (w == id) break true;
            } else false,
            .pressed = in.pressed == id,
            .pressed_at = if (in.pressed == id) in.pressed_at else .{ .x = 0, .y = 0 },
            .active = in.active == id,
            .clicked = in.clicked == id,
            .focused = in.focused == id,
            .drag = if (in.dragging == id or in.drag_ended == id) .{ .from = in.drag_from, .to = in.drag_to, .started = in.drag_started == id, .ended = in.drag_ended == id } else null,
            .long_pressed = in.long_pressed == id,
            .cancelled = id != .none and (in.cancelled == id or std.mem.indexOfScalar(Id, &in.cancelled_more, id) != null),
        };
    }

    fn has(in: *const Input, id: Id) bool {
        if (id == .none) return false;
        for (in.regions.items) |r| if (r.id == id) return true;
        return false;
    }

    /// `p` (in `scale`) in the scale of `regions`.
    pub fn inRegions(in: *const Input, p: ?Event.Point, scale: f32) ?Event.Point {
        var q = p orelse return null;
        if (scale != 0 and scale != in.regions_scale) {
            q.x *= in.regions_scale / scale;
            q.y *= in.regions_scale / scale;
        }
        return q;
    }

    /// The topmost region at `p` that senses `sense` (any, for null),
    /// passing down through regions without it until one that blocks.
    fn topmost(in: *const Input, p: ?Event.Point, sense: ?std.meta.FieldEnum(Sense)) Id {
        const q = p orelse return .none;
        var i = in.regions.items.len;
        while (i > 0) {
            i -= 1;
            const r = in.regions.items[i];
            if (!r.hits(q)) continue;
            const senses = if (sense) |which| switch (which) {
                inline else => |field| @field(r.sense, @tagName(field)),
            } else !std.meta.eql(r.sense, Sense{ .context = true }) and !std.meta.eql(r.sense, Sense{ .within = true });
            if (senses) return r.id;
            if (r.sense.block) return .none;
        }
        return .none;
    }

    /// Moves focus to the next focusable region (the previous one with
    /// Shift), wrapping around; from no focus, to the first (last). A
    /// focus group's members other than its Tab stop are passed over, and
    /// from inside a group all its other members are.
    fn cycleFocus(in: *Input, back: bool) void {
        const n = in.neighbours(null);
        if (!n.seen) {
            in.focused = if (back) n.last else n.first;
        } else if (back) {
            in.focused = if (n.before != .none) n.before else n.last;
        } else {
            in.focused = if (n.after != .none) n.after else n.first;
        }
    }

    /// Around the focused widget, among last frame's focusable regions
    /// (above the topmost trap).
    pub const Neighbours = struct {
        first: Id = .none,
        last: Id = .none,
        /// The one before the focused one, and after it.
        before: Id = .none,
        after: Id = .none,
        /// The focused widget is among them.
        seen: bool = false,
        /// The first lies right of the last: laid out from the right.
        reversed: bool = false,
    };

    /// The focusable regions around the focused one: those Tab may land
    /// on (and the focused one; none of its group's others) for a null
    /// `group`, else that focus
    /// group's members.
    pub fn neighbours(in: *const Input, group: ?Id) Neighbours {
        var n: Neighbours = .{};
        var first_x: f32 = 0;
        var last_x: f32 = 0;
        const regions = in.regions.items[in.trapStart()..];
        // Tab leaves the focused widget's group whole: its other members
        // (its Tab stop too, until the group's end moves it) are passed over.
        const own: Id = if (group != null or in.focused == .none) .none else for (regions) |r| {
            if (r.id == in.focused) break r.group;
        } else .none;
        for (regions) |r| {
            if (!r.sense.focus) continue;
            if (group) |g| {
                if (r.group != g) continue;
            } else if (r.id != in.focused and (!r.tab_stop or (own != .none and r.group == own))) continue;
            if (n.first == .none) {
                n.first = r.id;
                first_x = r.rect.x + r.rect.w / 2;
            }
            n.last = r.id;
            last_x = r.rect.x + r.rect.w / 2;
            if (r.id == in.focused) {
                n.seen = true;
            } else if (!n.seen) {
                n.before = r.id;
            } else if (n.after == .none) {
                n.after = r.id;
            }
        }
        n.reversed = last_x < first_x;
        return n;
    }
};

fn contains(r: Rect, p: Event.Point) bool {
    return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
}

const testing = std.testing;

fn testId(n: u64) Id {
    return @fromBackingInt(@intCast(n));
}

const outer: Region = .{ .id = testId(1), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{ .click = true, .scroll = true } };
const inner: Region = .{ .id = testId(2), .rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .sense = .{ .click = true, .scroll = true } };
const button: Region = .{ .id = testId(3), .rect = .{ .x = 50, .y = 50, .w = 10, .h = 10 }, .sense = .{ .click = true } };

fn focusable(n: u64, x: f32) Region {
    return .{ .id = testId(n), .rect = .{ .x = x, .y = 0, .w = 10, .h = 10 }, .sense = .{ .click = true, .focus = true } };
}

/// One frame: routes `events` to the last frame's regions, then registers
/// `regions` for the next.
fn step(in: *Input, arena: std.mem.Allocator, regions: []const Region, events: []const Event, pointer: ?Event.Point) ![]Id {
    const targets = try arena.alloc(Id, events.len);
    in.beginFrame(targets, events, pointer, 1, 1, false);
    for (regions) |r| try in.add(r);
    return targets;
}

fn press(x: f32, y: f32) Event {
    return .{ .pointer_button = .{ .button = .left, .pressed = true, .x = x, .y = y } };
}

fn release(x: f32, y: f32) Event {
    return .{ .pointer_button = .{ .button = .left, .pressed = false, .x = x, .y = y } };
}

fn tab(mods: Mods) Event {
    return .{ .key = .{ .sym = .tab, .code = 15, .mods = mods, .pressed = true } };
}

const shift_tab = tab(.{ .shift = true });
const plain_tab = tab(.{});

const wheel: Event = .{ .scroll = .{ .x = 0, .y = 15, .steps_y = 1, .source = .wheel } };

test "the topmost region under the pointer is hovered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, inner };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 15, .y = 15 });
    try testing.expect(in.interaction(inner.id).hovered);
    try testing.expect(!in.interaction(outer.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 50, .y = 50 });
    try testing.expect(in.interaction(outer.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    try testing.expect(!in.interaction(outer.id).hovered);
    try testing.expectEqual(Interaction{}, in.interaction(.none));
}

test "a click is a press and a release on the same widget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{press(55, 55)}, null);
    try testing.expectEqual(Interaction{ .hovered = true, .pressed = true, .pressed_at = .{ .x = 55, .y = 55 }, .active = true }, in.interaction(button.id));
    _ = try step(&in, arena.allocator(), &regions, &.{release(55, 55)}, .{ .x = 55, .y = 55 });
    try testing.expectEqual(Interaction{ .hovered = true, .clicked = true }, in.interaction(button.id));
    // Down and up in one frame: both.
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(55, 55) }, .{ .x = 55, .y = 55 });
    try testing.expect(in.interaction(button.id).pressed and in.interaction(button.id).clicked);
    // Down on the button, up elsewhere: no click, for either.
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(5, 5) }, .{ .x = 55, .y = 55 });
    try testing.expect(!in.interaction(button.id).clicked and !in.interaction(outer.id).clicked);
}

test "while a widget is held, it keeps the pointer and nothing else is hovered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), .{ .pointer_motion = .{ .x = 5, .y = 5 } } }, null);
    try testing.expectEqual(Interaction{ .pressed = true, .pressed_at = .{ .x = 55, .y = 55 }, .active = true }, in.interaction(button.id));
    try testing.expect(!in.interaction(outer.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 5, .y = 5 });
    try testing.expect(in.interaction(button.id).active); // still held
}

test "clicking focuses a focusable widget, elsewhere unfocuses; Tab cycles" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), focusable(12, 20), focusable(13, 40) };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(25, 5), release(25, 5) }, null);
    try testing.expectEqual(testId(12), in.focused);
    try testing.expect(in.interaction(testId(12)).focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(90, 90), release(90, 90) }, null);
    try testing.expectEqual(Id.none, in.focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ plain_tab, .{ .key = .{ .sym = .tab, .code = 15, .pressed = false } } }, null);
    try testing.expectEqual(testId(11), in.focused); // from nothing: the first
    _ = try step(&in, arena.allocator(), &regions, &.{ plain_tab, plain_tab }, null);
    try testing.expectEqual(testId(13), in.focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ plain_tab, shift_tab, shift_tab }, null);
    try testing.expectEqual(testId(12), in.focused); // to 11 (wraps), then back to 13, then 12
    _ = try step(&in, arena.allocator(), &regions, &.{plain_tab}, null);
    try testing.expectEqual(testId(13), in.focused);
    // Ctrl+Tab, Alt+Tab: the app's (switching tabs, windows), not focus.
    _ = try step(&in, arena.allocator(), &regions, &.{ tab(.{ .ctrl = true }), tab(.{ .alt = true }) }, null);
    try testing.expectEqual(testId(13), in.focused);
}

test "keys, text and preedits go to the widget focused when each came: a Tab moves the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), focusable(12, 20) };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(5, 5), release(5, 5) }, null);
    const space: Event = .{ .key = .{ .sym = .space, .code = 57, .pressed = true } };
    const targets = try step(&in, arena.allocator(), &regions, &.{ space, .{ .text = .init(" ") }, plain_tab, .{ .text = .init("x") }, .{ .preedit = .init("k", 1) }, .paste }, null);
    const a = testId(11);
    const b = testId(12);
    try testing.expectEqualSlices(Id, &.{ a, a, a, b, b, b }, targets);
    // With nothing focused they go nowhere.
    const none = try step(&in, arena.allocator(), &regions, &.{ press(90, 90), release(90, 90), space }, null);
    try testing.expectEqual(Id.none, none[2]);
}

test "a widget that is no longer built loses focus and its hold" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), focusable(12, 20) };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), regions[1..], &.{press(5, 5)}, null); // 11 gone next frame
    try testing.expectEqual(testId(11), in.focused);
    try testing.expectEqual(testId(11), in.active);
    _ = try step(&in, arena.allocator(), regions[1..], &.{}, null);
    try testing.expectEqual(Id.none, in.focused);
    try testing.expectEqual(Id.none, in.active);
}

test "each scroll goes to the innermost scroll region under the pointer then" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, inner, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    const targets = try step(&in, arena.allocator(), &regions, &.{
        wheel, // at (15, 15): inner
        .{ .pointer_motion = .{ .x = 55, .y = 55 } },
        wheel, // over the button, which doesn't scroll: outer
        .pointer_leave,
        wheel, // nowhere
    }, .{ .x = 15, .y = 15 });
    // A motion to the widget under it (#1139: `Frame.samples`).
    try testing.expectEqualSlices(Id, &.{ inner.id, button.id, outer.id, .none, .none }, targets);
}

test "a scale change mid-frame keeps routing where the pointer was" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    in.beginFrame(&.{}, &.{}, null, 1, 1, false);
    try in.add(inner); // registered at scale 1
    var targets: [3]Id = undefined;
    in.beginFrame(&targets, &.{
        wheel,
        .{ .resize = .{ .width = 200, .height = 200, .scale = 2 } },
        wheel, // the pointer is now (30, 30) at scale 2: still (15, 15) in inner's
    }, .{ .x = 15, .y = 15 }, 1, 2, false);
    try testing.expectEqualSlices(Id, &.{ inner.id, .none, inner.id }, &targets);
}

test "a pointer that leaves mid-press lets go, without a click" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ outer, button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), .pointer_leave, .{ .pointer_enter = .{ .x = 5, .y = 5 } } }, null);
    try testing.expectEqual(Id.none, in.active);
    try testing.expectEqual(Id.none, in.clicked);
    try testing.expect(in.interaction(outer.id).hovered);
}

test "a release outside the window lets go, without a click" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{button};
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(-20, 300) }, null);
    try testing.expectEqual(Id.none, in.active);
    try testing.expectEqual(Id.none, in.clicked);
}

test "only the left button presses, clicks and focuses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{focusable(11, 0)};
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{
        .{ .pointer_button = .{ .button = .right, .pressed = true, .x = 5, .y = 5 } },
        .{ .pointer_button = .{ .button = .right, .pressed = false, .x = 5, .y = 5 } },
    }, null);
    try testing.expectEqual(Interaction{ .hovered = true }, in.interaction(testId(11)));
}

test "a middle press goes to the widget under it (a middle-click paste), changing nothing else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    const targets = try step(&in, arena.allocator(), &regions, &.{
        .{ .pointer_button = .{ .button = .middle, .pressed = true, .x = 5, .y = 5 } },
        .{ .pointer_button = .{ .button = .middle, .pressed = false, .x = 5, .y = 5 } },
        .{ .pointer_button = .{ .button = .middle, .pressed = true, .x = 90, .y = 90 } }, // nothing there
    }, null);
    try testing.expectEqualSlices(Id, &.{ testId(11), .none, .none }, targets);
    try testing.expectEqual(Id.none, in.focused); // not pressed, held or focused
    try testing.expectEqual(Id.none, in.active);
    try testing.expectEqual(Id.none, in.pressed);
}

test "a middle press on a field that pastes there focuses it in routing: text after it goes there only" {
    const t_ui = @import("../widgets/test_ui.zig");
    const widgets = @import("../widgets/widgets.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(testing.allocator);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    const Two = struct {
        fn frame(tu: *t_ui.TestUi, x: *std.ArrayList(u8), y: *std.ArrayList(u8)) !void {
            var f = try tu.frame(300, 100, 1);
            _ = try widgets.textInput(&f, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 30 }, testing.allocator, x, .{});
            _ = try widgets.textInput(&f, @src(), .{ .x = 0, .y = 40, .w = 300, .h = 30 }, testing.allocator, y, .{});
            try f.end();
        }
    };
    try Two.frame(&t, &a, &b);
    t_ui.click(&t.ui, 10, 10); // the first field focused
    try Two.frame(&t, &a, &b);
    t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = true, .x = 10, .y = 50 } });
    t.ui.addEvent(.{ .pointer_button = .{ .button = .middle, .pressed = false, .x = 10, .y = 50 } });
    t_ui.typeText(&t.ui, "x");
    try Two.frame(&t, &a, &b);
    try testing.expectEqualStrings("", a.items);
    try testing.expectEqualStrings("x", b.items);
}

test "pressing a click-only widget keeps focus; pressing nothing clears it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const regions = [_]Region{ focusable(11, 0), button };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(5, 5), release(5, 5) }, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(55, 55), release(55, 55) }, null); // a toolbar button
    try testing.expectEqual(testId(11), in.focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(90, 90), release(90, 90) }, null);
    try testing.expectEqual(Id.none, in.focused);
}

test "Tab from a focus group's member, focused by a click that frame, leaves the group" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    var a = focusable(12, 20);
    a.group = testId(99);
    var b = focusable(13, 40);
    b.group = testId(99);
    b.tab_stop = false; // a, the group's Tab stop, isn't focused yet
    const regions = [_]Region{ focusable(11, 0), a, b, focusable(14, 60) };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(45, 5), release(45, 5), shift_tab }, null);
    try testing.expectEqual(testId(11), in.focused);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(45, 5), release(45, 5), plain_tab }, null);
    try testing.expectEqual(testId(14), in.focused);
    // From outside, the group's Tab stop is still where Tab lands.
    _ = try step(&in, arena.allocator(), &regions, &.{ press(5, 5), release(5, 5), plain_tab }, null);
    try testing.expectEqual(testId(12), in.focused);
}

test "Tab with one focusable widget stays, with none does nothing; a widget can keep Tab" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    _ = try step(&in, arena.allocator(), &.{button}, &.{}, null);
    _ = try step(&in, arena.allocator(), &.{focusable(11, 0)}, &.{plain_tab}, null);
    try testing.expectEqual(Id.none, in.focused);
    _ = try step(&in, arena.allocator(), &.{focusable(11, 0)}, &.{ plain_tab, plain_tab }, null);
    try testing.expectEqual(testId(11), in.focused);
    // A text editor indents with Tab: focused, it keeps the key.
    var editor = focusable(12, 20);
    editor.sense.tab = true;
    const regions = [_]Region{ focusable(11, 0), editor };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{ press(25, 5), release(25, 5), plain_tab }, null);
    try testing.expectEqual(testId(12), in.focused);
}

test "an overlay stops scrolls and focus from reaching what's beneath it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    // A popup over the scroll view and over a text field, built after
    // them; a button inside the popup, built after it.
    const field = focusable(11, 70);
    const popup: Region = .{ .id = testId(20), .rect = .{ .x = 40, .y = 0, .w = 50, .h = 50 }, .sense = .{ .click = true, .block = true } };
    const in_popup: Region = .{ .id = testId(21), .rect = .{ .x = 45, .y = 5, .w = 10, .h = 10 }, .sense = .{ .click = true } };
    const regions = [_]Region{ outer, field, popup, in_popup };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    const targets = try step(&in, arena.allocator(), &regions, &.{
        wheel, // at (60, 20): over the popup, not the view beneath
        .{ .pointer_motion = .{ .x = 50, .y = 10 } },
        wheel, // over the popup's button: passes down to the popup, which blocks
        .{ .pointer_motion = .{ .x = 20, .y = 70 } },
        wheel, // beside the popup: the view
    }, .{ .x = 60, .y = 20 });
    // Motions to the widget under them (#1139); scrolls stopped.
    try testing.expectEqualSlices(Id, &.{ .none, in_popup.id, .none, outer.id, outer.id }, targets);
    // Pressing the popup over the field doesn't focus the field.
    _ = try step(&in, arena.allocator(), &regions, &.{ press(75, 5), release(75, 5) }, null);
    try testing.expectEqual(Id.none, in.focused);
}

test "scroll and focus pass down through nested regions that lack them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    // A text field in a row in a list: the field takes focus, the list
    // scrolls; the row senses only clicks.
    const list: Region = .{ .id = testId(30), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{ .scroll = true } };
    const row: Region = .{ .id = testId(31), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 20 }, .sense = .{ .click = true } };
    const field: Region = .{ .id = testId(32), .rect = .{ .x = 50, .y = 0, .w = 40, .h = 20 }, .sense = .{ .click = true, .focus = true } };
    const label: Region = .{ .id = testId(33), .rect = .{ .x = 55, .y = 5, .w = 10, .h = 10 }, .sense = .{} };
    const regions = [_]Region{ list, row, field, label };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    const targets = try step(&in, arena.allocator(), &regions, &.{ wheel, press(60, 10), release(60, 10) }, .{ .x = 60, .y = 10 });
    try testing.expectEqualSlices(Id, &.{ list.id, field.id, .none }, targets); // the press: the field, under its label
    try testing.expectEqual(field.id, in.focused); // pressed on its label
}

test "a trap keeps focus among the regions above it: Tab cycles there, and focus beneath is dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const backdrop: Region = .{ .id = testId(20), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{ .block = true, .trap = true } };
    const beneath = [_]Region{ focusable(11, 0), focusable(12, 20) };
    _ = try step(&in, arena.allocator(), &beneath, &.{}, null);
    _ = try step(&in, arena.allocator(), &beneath, &.{plain_tab}, null);
    try testing.expectEqual(testId(11), in.focused);
    // A dialog opens over them.
    const with_dialog = beneath ++ [_]Region{ backdrop, focusable(21, 40), focusable(22, 60) };
    _ = try step(&in, arena.allocator(), &with_dialog, &.{}, null);
    const targets = try step(&in, arena.allocator(), &with_dialog, &.{.{ .text = .init("x") }}, null);
    try testing.expectEqual(Id.none, targets[0]); // not to the widget beneath
    try testing.expectEqual(Id.none, in.focused);
    _ = try step(&in, arena.allocator(), &with_dialog, &.{plain_tab}, null);
    try testing.expectEqual(testId(21), in.focused);
    _ = try step(&in, arena.allocator(), &with_dialog, &.{ plain_tab, plain_tab }, null);
    try testing.expectEqual(testId(21), in.focused); // wrapped, never beneath
    _ = try step(&in, arena.allocator(), &with_dialog, &.{shift_tab}, null);
    try testing.expectEqual(testId(22), in.focused);
}

test "#954: a region drawn through a transform is hit where it's drawn: the pointer through its inverse, then its clip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    // Laid out at 50..60 × 50..60, drawn twice as big about its middle:
    // 45..65 × 45..65.
    const drawn = Transform.translation(-55, -55).then(.scaling(2, 2)).then(.translation(55, 55));
    var scaled = button;
    scaled.inverse = drawn.inverse().?;
    const regions = [_]Region{ outer, scaled };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 47, .y = 63 });
    try testing.expect(in.interaction(button.id).hovered);
    // Shrunk to half instead (52.5..57.5): its laid-out corner misses.
    scaled.inverse = Transform.translation(-55, -55).then(.scaling(0.5, 0.5)).then(.translation(55, 55)).inverse().?;
    const half = [_]Region{ outer, scaled };
    _ = try step(&in, arena.allocator(), &half, &.{}, null);
    _ = try step(&in, arena.allocator(), &half, &.{}, .{ .x = 51, .y = 51 });
    try testing.expect(!in.interaction(button.id).hovered);
    try testing.expect(in.interaction(outer.id).hovered);
    // Turned a quarter about (50, 50): 50..60 × 50..60 goes to 40..50 × 50..60.
    scaled.inverse = Transform.translation(-50, -50).then(.rotation(std.math.pi / 2.0)).then(.translation(50, 50)).inverse().?;
    const turned = [_]Region{ outer, scaled };
    _ = try step(&in, arena.allocator(), &turned, &.{}, null);
    _ = try step(&in, arena.allocator(), &turned, &.{}, .{ .x = 45, .y = 55 });
    try testing.expect(in.interaction(button.id).hovered);
    _ = try step(&in, arena.allocator(), &turned, &.{}, .{ .x = 55, .y = 55 });
    try testing.expect(!in.interaction(button.id).hovered);
    // An input clip around it, in the window's pixels: cut there.
    scaled.clip = .{ .x = 40, .y = 50, .w = 5, .h = 10 };
    const cut = [_]Region{ outer, scaled };
    _ = try step(&in, arena.allocator(), &cut, &.{}, null);
    _ = try step(&in, arena.allocator(), &cut, &.{}, .{ .x = 47, .y = 55 });
    try testing.expect(!in.interaction(button.id).hovered);
    _ = try step(&in, arena.allocator(), &cut, &.{}, .{ .x = 42, .y = 55 });
    try testing.expect(in.interaction(button.id).hovered);
}

test "#954: two presses in a frame, one on a region drawn scaled: each where it was drawn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    var scaled = button;
    scaled.inverse = Transform.translation(-55, -55).then(.scaling(2, 2)).then(.translation(55, 55)).inverse().?;
    const regions = [_]Region{ outer, inner, scaled };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    const got = try step(&in, arena.allocator(), &regions, &.{ press(46, 46), release(46, 46), press(15, 15), release(15, 15) }, .{ .x = 15, .y = 15 });
    try testing.expectEqual(button.id, got[0]);
    try testing.expectEqual(inner.id, got[2]);
}

test "review of #953: a card is hovered under a region taking no hover (a scroll-only one over it), and over its own padding beneath it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const card: Region = .{ .id = testId(20), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{ .within = true }, .tab_stop = false, .extent = 1 };
    const inside: Region = .{ .id = testId(21), .rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .sense = .{ .click = true, .focus = true } };
    // Registered after the card, out of its range: a wheel's region.
    const wheel_r: Region = .{ .id = testId(22), .rect = .{ .x = 0, .y = 0, .w = 200, .h = 200 }, .sense = .{ .scroll = true } };
    const regions = [_]Region{ card, inside, wheel_r };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 15, .y = 15 });
    try testing.expect(in.interaction(card.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 80, .y = 80 });
    try testing.expect(in.interaction(card.id).hovered);
    _ = try step(&in, arena.allocator(), &regions, &.{}, .{ .x = 150, .y = 150 });
    try testing.expect(!in.interaction(card.id).hovered);
    // A button over it, outside its range: not hovered.
    const over: Region = .{ .id = testId(23), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{ .click = true } };
    const covered = [_]Region{ card, inside, over };
    _ = try step(&in, arena.allocator(), &covered, &.{}, null);
    _ = try step(&in, arena.allocator(), &covered, &.{}, .{ .x = 80, .y = 80 });
    try testing.expect(!in.interaction(card.id).hovered);
}

test "review of #953: holdsFocus: a within region holds the focus while a region in its range has it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const card: Region = .{ .id = testId(30), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .sense = .{ .within = true }, .tab_stop = false, .extent = 1 };
    const regions = [_]Region{ card, focusable(31, 10), focusable(32, 150) };
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    _ = try step(&in, arena.allocator(), &regions, &.{}, null);
    try testing.expect(!in.holdsFocus(card.id));
    in.focused = testId(31);
    try testing.expect(in.holdsFocus(card.id));
    in.focused = testId(32);
    try testing.expect(!in.holdsFocus(card.id));
    try testing.expect(!in.holdsFocus(testId(31)));
}

test "#1044 review: a held frame moves the key claim on too: one the last part made holds, one it didn't is gone" {
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    const field: Id = @fromBackingInt(@intCast(7));
    in.keeps_keys_next = field;
    in.beginFrame(&.{}, &.{}, null, 1, 1, true);
    try testing.expectEqual(field, in.keeps_keys);
    // The field ended recording in that part and claimed nothing.
    in.beginFrame(&.{}, &.{}, null, 1, 1, true);
    try testing.expectEqual(Id.none, in.keeps_keys);
}

test "#1139: a draggable row under a button: a press let go clicks the button; one moved past the threshold is the row's drag, the button cancelled" {
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const row: Region = .{ .id = testId(20), .rect = .{ .x = 0, .y = 0, .w = 200, .h = 40 }, .sense = .{ .drag = true } };
    const btn: Region = .{ .id = testId(21), .rect = .{ .x = 150, .y = 10, .w = 30, .h = 20 }, .sense = .{ .click = true } };
    const regions = [_]Region{ row, btn };
    _ = try step(&in, arena, &regions, &.{}, null);
    // A click: the button's.
    _ = try step(&in, arena, &regions, &.{ press(160, 20), release(160, 20) }, null);
    try testing.expect(in.interaction(btn.id).clicked);
    try testing.expect(in.interaction(row.id).drag == null);
    // A press on the button, moved 30 px: the row drags, the button is
    // cancelled, and letting go clicks nothing.
    _ = try step(&in, arena, &regions, &.{ press(160, 20), .{ .pointer_motion = .{ .x = 130, .y = 22 } } }, null);
    try testing.expect(in.interaction(btn.id).cancelled);
    const d = in.interaction(row.id).drag.?;
    try testing.expect(d.started and !d.ended);
    try testing.expectEqual(160, d.from.x);
    try testing.expectEqual(130, d.to.x);
    _ = try step(&in, arena, &regions, &.{release(130, 22)}, null);
    try testing.expect(!in.interaction(btn.id).clicked);
    try testing.expect(in.interaction(row.id).drag.?.ended);
    // A press on the row itself (nothing clicks there) drags too.
    _ = try step(&in, arena, &regions, &.{ press(20, 20), .{ .pointer_motion = .{ .x = 40, .y = 20 } } }, null);
    try testing.expect(in.interaction(row.id).drag != null);
}

test "#1139 review: a long press due as the release comes is the long press; moved away, none; a drag ends where let go" {
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const item: Region = .{ .id = testId(30), .rect = .{ .x = 0, .y = 0, .w = 400, .h = 40 }, .sense = .{ .click = true, .long_press = true } };
    _ = try step(&in, arena, &.{item}, &.{}, null);
    in.now_ms = 1000;
    _ = try step(&in, arena, &.{item}, &.{press(10, 10)}, null);
    in.now_ms = 1000 + long_press_ms;
    _ = try step(&in, arena, &.{item}, &.{release(10, 10)}, null);
    try testing.expect(in.interaction(item.id).long_pressed);
    try testing.expect(!in.interaction(item.id).clicked);
    // Moved far and held: no long press.
    in.now_ms = 5000;
    _ = try step(&in, arena, &.{item}, &.{ press(10, 10), .{ .pointer_motion = .{ .x = 300, .y = 10 } } }, null);
    in.now_ms = 5000 + long_press_ms;
    _ = try step(&in, arena, &.{item}, &.{}, null);
    try testing.expect(!in.interaction(item.id).long_pressed);
    _ = try step(&in, arena, &.{item}, &.{release(300, 10)}, null);
    // A drag ends at the release's place.
    const row: Region = .{ .id = testId(31), .rect = .{ .x = 0, .y = 0, .w = 400, .h = 40 }, .sense = .{ .drag = true } };
    _ = try step(&in, arena, &.{row}, &.{}, null);
    _ = try step(&in, arena, &.{row}, &.{ press(10, 10), .{ .pointer_motion = .{ .x = 40, .y = 20 } }, release(50, 20) }, null);
    try testing.expectEqual(50, in.interaction(row.id).drag.?.to.x);
}

test "#1139: a press held still is a long press; a press whose widget goes is cancelled; motion samples go to the widget held" {
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const item: Region = .{ .id = testId(30), .rect = .{ .x = 0, .y = 0, .w = 100, .h = 40 }, .sense = .{ .click = true, .long_press = true } };
    _ = try step(&in, arena, &.{item}, &.{}, null);
    in.now_ms = 1000;
    _ = try step(&in, arena, &.{item}, &.{press(10, 10)}, null);
    try testing.expectEqual(1000 + long_press_ms, in.longPressDue().?);
    in.now_ms = 1000 + long_press_ms;
    _ = try step(&in, arena, &.{item}, &.{}, null);
    try testing.expect(in.interaction(item.id).long_pressed);
    _ = try step(&in, arena, &.{item}, &.{release(10, 10)}, null);
    try testing.expect(!in.interaction(item.id).clicked); // the long press had it
    // A press, then the widget isn't built (a modal took its place).
    _ = try step(&in, arena, &.{item}, &.{press(10, 10)}, null);
    _ = try step(&in, arena, &.{}, &.{}, null);
    _ = try step(&in, arena, &.{}, &.{}, null);
    try testing.expectEqual(Id.none, in.active);
    // Samples: each motion targets the widget held.
    _ = try step(&in, arena, &.{item}, &.{}, null);
    const targets = try step(&in, arena, &.{item}, &.{ press(10, 10), .{ .pointer_motion = .{ .x = 12, .y = 10 } }, .{ .pointer_motion = .{ .x = 300, .y = 10 } } }, null);
    try testing.expectEqual(item.id, targets[1]);
    try testing.expectEqual(item.id, targets[2]);
}

test "#1139 review: a drag that ended keeps its origin when motion follows the release at another scale" {
    var in: Input = .init(testing.allocator);
    defer in.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const row: Region = .{ .id = testId(40), .rect = .{ .x = 0, .y = 0, .w = 200, .h = 40 }, .sense = .{ .drag = true } };
    const regions = [_]Region{row};
    const events = [_]Event{ press(10, 20), .{ .pointer_motion = .{ .x = 30, .y = 20 } }, release(30, 20), .{ .pointer_motion = .{ .x = 31, .y = 20 } } };
    const targets = try arena.alloc(Id, events.len);
    in.beginFrame(&.{}, &.{}, null, 2, 2, false);
    for (regions) |r| try in.add(r);
    in.beginFrame(targets, &events, null, 2, 2, false);
    for (regions) |r| try in.add(r);
    const d = in.interaction(row.id).drag.?;
    try testing.expect(d.ended);
    try testing.expectEqual(10, d.from.x);
}
