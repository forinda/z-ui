// SPDX-License-Identifier: MIT

//! Shortcut field: records a keyboard shortcut as the person presses it.
//!
//!     switch (try zui.widgets.shortcutField(f, @src(), rect, &app.save_keys, .{ .label = "Save" })) {
//!         .kept => app.rebind(),
//!         else => {},
//!     }
//!
//! As GNOME Settings' and KDE's shortcut editors: the field shows its
//! shortcut as key caps (`shortcut_label`); a click, Enter or Space on
//! it starts recording, "Press keys…" showing, the modifiers held shown
//! as they're held. Each key pressed with its modifiers is a stroke; a
//! chord's strokes come one after another (Ctrl+K, Ctrl+S), up to
//! `Options.max_strokes`. Enter keeps what was recorded, Escape puts back
//! what was there; with `Options.literal` both are recorded like any
//! key and a second click ends it. Leaving the field cancels.
//!
//! While it records, every key is the field's (`Frame.keepKeys`): the
//! app's shortcuts (`action.dispatch`) and the menu bar's keys pass them
//! by, Tab doesn't move the focus, so Ctrl+S records rather than saves.
//!
//! Screen readers get a read-only `text_input` named by the label whose
//! value is the shortcut spoken ("Control+K, Control+S"): each stroke
//! changes it as it comes, which Orca reads. Its description says what
//! to do ("Press Enter to record", "Recording: press keys, Enter to
//! keep, Escape to cancel").
//!
//! ponytail: `action.dispatch` matches one stroke, so a chord the field
//! records is the app's to match (a later `action` chord type); the
//! context menu's Menu and Shift+F10 still open while it records; no
//! check that a shortcut is already taken.
//!
//! Spec: https://developer.gnome.org/hig/patterns/feedback/keyboard.html

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const action = @import("../core/action.zig");
const Shortcut = action.Shortcut;
const Key = @import("../platform/key.zig").Key;
const Mods = @import("../platform/key.zig").Mods;
const common = @import("common.zig");
const label = @import("label.zig");
const shortcut_label = @import("shortcut_label.zig");

/// The most strokes a chord holds.
pub const max_strokes = 4;

/// A shortcut of one stroke or a chord of several, as the field records
/// it: plain data the app keeps.
pub const Chord = struct {
    keys: [max_strokes]Shortcut = undefined,
    len: u8 = 0,

    /// One stroke.
    pub fn of(s: Shortcut) Chord {
        var c: Chord = .{};
        c.keys[0] = s;
        c.len = 1;
        return c;
    }

    /// Its strokes in order.
    pub fn strokes(c: *const Chord) []const Shortcut {
        return c.keys[0..@min(c.len, max_strokes)];
    }
};

pub const Options = struct {
    /// What it sets, for screen readers ("Save").
    label: []const u8 = "",
    /// Tells apart fields built by the same call (in a loop).
    key: u64 = 0,
    /// Strokes a chord may hold, 1 to `max_strokes`.
    max_strokes: u8 = 1,
    /// Enter and Escape are recorded too; a second click ends recording.
    literal: bool = false,
    disabled: bool = false,
};

/// What happened this frame.
pub const Result = enum {
    none,
    /// Recording began.
    started,
    /// Recording ended with the new shortcut in the value.
    kept,
    /// Recording ended with the value as it was.
    cancelled,
};

const State = struct {
    recording: bool = false,
    pending: Chord = .{},
    /// The modifiers held now, shown before their key comes.
    held: Mods = .{},
};

/// Whether `k` is a modifier key, pressed alone: not a stroke.
fn isModifier(k: Key) bool {
    return switch (k) {
        .shift_left, .shift_right, .control_left, .control_right, .alt_left, .alt_right, .super_left, .super_right, .alt_gr, .caps_lock => true,
        else => false,
    };
}

/// The modifiers a stroke keeps: locks aside, as `Shortcut.matches`.
fn strokeMods(m: Mods) Mods {
    return .{ .shift = m.shift, .ctrl = m.ctrl, .alt = m.alt, .super = m.super };
}

/// Draws the field in `rect` and records into `value` (see the file's
/// header). Returns what happened.
pub fn shortcutField(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, value: *Chord, opts: Options) !Result {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    const cap = @max(1, @min(opts.max_strokes, max_strokes));
    var result: Result = .none;
    const i = try f.interact(id, rect, if (opts.disabled) .{} else .{ .click = true, .focus = true, .tab = st.recording });

    if (opts.disabled) {
        st.recording = false;
    } else {
        // A click: starts it, or ends it (kept) while it records.
        if (i.clicked) {
            if (st.recording) {
                if (st.pending.len > 0) value.* = st.pending;
                st.recording = false;
                result = .kept;
            } else {
                st.* = .{ .recording = true };
                result = .started;
            }
        }
        for (f.events, 0..) |e, n| if (e == .key and common.sentTo(f, n, id, i)) {
            const k = e.key;
            if (!st.recording) {
                if (k.pressed and !k.repeat and (k.sym == .enter or k.sym == .space) and strokeMods(k.mods) == Mods{}) {
                    st.* = .{ .recording = true };
                    result = .started;
                }
                continue;
            }
            if (isModifier(k.sym)) {
                st.held = strokeMods(k.mods);
                continue;
            }
            if (!k.pressed or k.repeat) continue;
            const plain = strokeMods(k.mods) == Mods{};
            if (!opts.literal and plain and k.sym == .enter) {
                if (st.pending.len > 0) value.* = st.pending;
                st.recording = false;
                result = .kept;
                continue;
            }
            if (!opts.literal and plain and k.sym == .escape) {
                st.recording = false;
                f.escape_taken = true;
                result = .cancelled;
                continue;
            }
            if (k.sym == .escape) f.escape_taken = true;
            if (st.pending.len < cap) {
                st.pending.keys[st.pending.len] = .{ .key = k.sym, .mods = strokeMods(k.mods) };
                st.pending.len += 1;
            }
            st.held = .{};
        };
        // Leaving the field ends it, as it was.
        if (st.recording and !i.focused and result != .started) {
            st.recording = false;
            result = .cancelled;
        }
        if (st.recording) f.keepKeys(id);
    }

    // The box, as a text field's.
    const c = f.theme.colors;
    const s = f.scale;
    const radius = f.theme.radii.md * s;
    try f.draw(.{ .rect = .{ .bounds = rect, .color = c.control, .radius = .all(radius) } });
    try f.draw(.{ .border = .{ .bounds = rect, .color = if (st.recording) c.accent else c.border, .width = if (st.recording) @round(2 * s) else @max(1, @round(s)), .radius = .all(radius) } });
    if (i.focused and !st.recording) try common.focusEdge(f, rect, radius);
    const pad = @round(f.theme.spacing.md * s);
    const inner: Rect = .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, rect.w - 2 * pad), .h = rect.h };
    const shown = if (st.recording) st.pending.strokes() else value.strokes();
    var x = inner.x;
    if (shown.len > 0) {
        try shortcut_label.shortcutLabel(f, .{ .x = x, .y = inner.y, .w = inner.w, .h = inner.h }, shown, .{ .chord = true, .describe = false, .disabled = opts.disabled });
        x += try shortcut_label.width(f, shown, true);
    }
    var hint_buf: [64]u8 = undefined;
    const hint: []const u8 = if (st.recording) blk: {
        if (st.pending.len >= cap) break :blk if (opts.literal) "" else "Enter to keep";
        var w: std.Io.Writer = .fixed(&hint_buf);
        if (shown.len > 0) w.writeAll(", ") catch {};
        if (st.held.ctrl) w.writeAll("Ctrl+") catch {};
        if (st.held.alt) w.writeAll("Alt+") catch {};
        if (st.held.shift) w.writeAll("Shift+") catch {};
        if (st.held.super) w.writeAll("Super+") catch {};
        if (st.held == Mods{}) w.writeAll("Press keys…") catch {} else w.writeAll("…") catch {};
        break :blk w.buffered();
    } else if (shown.len == 0) "None" else "";
    if (hint.len > 0) try label.draw(f, .{ .x = x, .y = inner.y, .w = @max(0, inner.x + inner.w - x), .h = inner.h }, hint, .{ .color = c.text_muted });

    try f.describe(.{
        .id = if (opts.disabled) .none else id,
        .role = .text_input,
        .label = opts.label,
        .value = if (shown.len > 0) try shortcut_label.spokenAs(f.arena, shown, true) else "",
        .bounds = rect,
        .read_only = true,
        .disabled = opts.disabled,
    });
    if (!opts.disabled) try f.describeBy(id, if (st.recording)
        (if (opts.literal) "Recording: press keys, click to keep" else "Recording: press keys, Enter to keep, Escape to cancel")
    else
        "Press Enter to record a shortcut");
    return result;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const field: Rect = .{ .x = 10, .y = 10, .w = 240, .h = 32 };

const Bench = struct {
    var opts: Options = .{ .label = "Save" };
    var acts: []const action.Action = &.{};
    /// The actions dispatched in the last frame.
    var fired: usize = 0;
    fn build(f: *Ui.Frame, v: *Chord) !Result {
        const r = try shortcutField(f, @src(), field, v, opts);
        fired = (try action.dispatch(f, acts)).len;
        try f.end();
        return r;
    }
};

fn press(t: *t_ui.TestUi, k: Key, mods: Mods) void {
    t_ui.keyWith(&t.ui, k, mods);
}

fn nodeOf(f: *const Ui.Frame) ?@import("../core/semantics.zig").Node {
    for (f.semantics.nodes.items) |n| if (n.role == .text_input) return n;
    return null;
}

/// A frame with the field focused by a click, so recording.
fn recording(t: *t_ui.TestUi, v: *Chord) !void {
    var f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, v);
    t_ui.click(&t.ui, 50, 20);
    f = try t.frame(300, 60, 1);
    try testing.expectEqual(.started, try Bench.build(&f, v));
}

test "#1044: a click starts recording; a stroke with its modifiers, then Enter, keeps it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Save" };
    var v: Chord = .of(.ctrl(.s));
    try recording(&t, &v);
    press(&t, .k, .{ .ctrl = true, .shift = true });
    var f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    try testing.expectEqualStrings("Control+Shift+K", nodeOf(&f).?.value);
    try testing.expectEqual(1, v.len); // not yet
    try testing.expectEqual(Key.s, v.keys[0].key);
    press(&t, .enter, .{});
    f = try t.frame(300, 60, 1);
    try testing.expectEqual(.kept, try Bench.build(&f, &v));
    try testing.expectEqual(1, v.len);
    try testing.expectEqual(Key.k, v.keys[0].key);
    try testing.expect(v.keys[0].mods.ctrl and v.keys[0].mods.shift);
}

test "#1044: Escape puts back what was there; leaving the field cancels too" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Save" };
    var v: Chord = .of(.ctrl(.s));
    try recording(&t, &v);
    press(&t, .k, .{ .ctrl = true });
    press(&t, .escape, .{});
    var f = try t.frame(300, 60, 1);
    try testing.expectEqual(.cancelled, try Bench.build(&f, &v));
    try testing.expect(f.escape_taken);
    try testing.expectEqual(Key.s, v.keys[0].key);
    try testing.expectEqualStrings("Control+S", nodeOf(&f).?.value);
    try recording(&t, &v);
    t_ui.click(&t.ui, 290, 55); // outside
    f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    try testing.expectEqual(Key.s, v.keys[0].key);
    try testing.expectEqualStrings("Press Enter to record a shortcut", nodeOf(&f).?.description);
}

test "#1044: a chord's strokes one after another, no more than max_strokes" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Save", .max_strokes = 2 };
    defer Bench.opts = .{ .label = "Save" };
    var v: Chord = .{};
    try recording(&t, &v);
    press(&t, .control_left, .{ .ctrl = true }); // a modifier alone: no stroke
    press(&t, .k, .{ .ctrl = true });
    press(&t, .s, .{ .ctrl = true });
    press(&t, .x, .{ .ctrl = true }); // past the cap
    press(&t, .enter, .{});
    var f = try t.frame(300, 60, 1);
    try testing.expectEqual(.kept, try Bench.build(&f, &v));
    try testing.expectEqual(2, v.len);
    try testing.expectEqual(Key.k, v.keys[0].key);
    try testing.expectEqual(Key.s, v.keys[1].key);
    try testing.expectEqualStrings("Control+K, Control+S", nodeOf(&f).?.value);
}

test "#1044: literal: Enter and Escape are recorded; a second click keeps it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Close", .literal = true, .max_strokes = 2 };
    defer Bench.opts = .{ .label = "Save" };
    var v: Chord = .{};
    try recording(&t, &v);
    press(&t, .escape, .{});
    press(&t, .enter, .{});
    var f = try t.frame(300, 60, 1);
    try testing.expectEqual(.none, try Bench.build(&f, &v));
    t_ui.click(&t.ui, 50, 20);
    f = try t.frame(300, 60, 1);
    try testing.expectEqual(.kept, try Bench.build(&f, &v));
    try testing.expectEqual(2, v.len);
    try testing.expectEqual(Key.escape, v.keys[0].key);
    try testing.expectEqual(Key.enter, v.keys[1].key);
}

test "#1044: while it records, the app's shortcuts don't fire and Tab is a stroke; Enter on the focused field starts it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Save" };
    Bench.acts = &.{.{ .name = "save", .label = "Save", .shortcut = .ctrl(.s) }};
    defer Bench.acts = &.{};
    var v: Chord = .{};
    // Focused by Tab, not recording: Ctrl+S is the app's.
    var f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    t_ui.key(&t.ui, .tab);
    f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    press(&t, .s, .{ .ctrl = true });
    f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    try testing.expectEqual(1, Bench.fired);
    try testing.expect(nodeOf(&f).?.state.focused);
    // Enter starts it; then Ctrl+S records and Tab is a stroke.
    t_ui.key(&t.ui, .enter);
    f = try t.frame(300, 60, 1);
    try testing.expectEqual(.started, try Bench.build(&f, &v));
    Bench.opts.max_strokes = 2;
    defer Bench.opts = .{ .label = "Save" };
    press(&t, .s, .{ .ctrl = true });
    t_ui.key(&t.ui, .tab);
    f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    try testing.expectEqual(0, Bench.fired);
    try testing.expectEqualStrings("Control+S, Tab", nodeOf(&f).?.value);
    try testing.expect(nodeOf(&f).?.state.focused);
}

test "#1044: a screen reader reads a read-only field named by its label, saying what to do" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Save" };
    var v: Chord = .of(.ctrl(.s));
    var f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    const n = nodeOf(&f).?;
    try testing.expectEqualStrings("Save", n.label);
    try testing.expectEqualStrings("Control+S", n.value);
    try testing.expect(n.state.read_only);
    try testing.expectEqualStrings("Press Enter to record a shortcut", n.description);
    try recording(&t, &v);
    f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    try testing.expectEqualStrings("Recording: press keys, Enter to keep, Escape to cancel", nodeOf(&f).?.description);
    try testing.expectEqualStrings("", nodeOf(&f).?.value);
}

test "#1044: disabled, it takes nothing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Save", .disabled = true };
    defer Bench.opts = .{ .label = "Save" };
    var v: Chord = .of(.ctrl(.s));
    var f = try t.frame(300, 60, 1);
    _ = try Bench.build(&f, &v);
    t_ui.click(&t.ui, 50, 20);
    f = try t.frame(300, 60, 1);
    try testing.expectEqual(.none, try Bench.build(&f, &v));
    try testing.expect(nodeOf(&f).?.state.disabled);
}

test "#1044: while it records, F10 and Alt are strokes, not the menu bar's" {
    const menu = @import("menu.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    Bench.opts = .{ .label = "Save", .max_strokes = 2 };
    defer Bench.opts = .{ .label = "Save" };
    const Bar = struct {
        fn build(f: *Ui.Frame, v: *Chord) !void {
            _ = try menu.menuBar(f, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 8 }, &.{.{ .label = "File", .items = &.{.{ .label = "Quit" }} }}, .{});
            _ = try shortcutField(f, @src(), field, v, Bench.opts);
            try f.end();
        }
    };
    var v: Chord = .{};
    var f = try t.frame(300, 60, 1);
    try Bar.build(&f, &v);
    t_ui.click(&t.ui, 50, 20);
    f = try t.frame(300, 60, 1);
    try Bar.build(&f, &v);
    t_ui.key(&t.ui, .f10);
    f = try t.frame(300, 60, 1);
    try Bar.build(&f, &v);
    f = try t.frame(300, 60, 1);
    try Bar.build(&f, &v);
    try testing.expectEqualStrings("F10", nodeOf(&f).?.value);
    for (f.semantics.nodes.items) |n| if (n.role == .menuitem) try testing.expect(!n.state.focused);
}
