// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Number field: a text field holding a number. Typed digits set it,
//! Up/Down and the wheel (whole notches, while focused: a page's scroll
//! passes over it) step it onto the step's grid, and it stays within min and max.
//! Text that isn't a number is kept, marked invalid (a 2 px edge and
//! the alert icon, room for which is kept at the field's end), until
//! it's fixed; the value keeps its last good number meanwhile. Off the keyboard
//! (blur, Enter) the text shows the value formatted.
//!
//! WAI-ARIA spinbutton pattern:
//! https://www.w3.org/WAI/ARIA/apg/patterns/spinbutton/

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const common = @import("common.zig");
const text_input = @import("text_input.zig");
const Id = @import("../core/id.zig").Id;
const Interaction = @import("../core/input.zig").Interaction;
const icon = @import("icon.zig");
const lucide = @import("../icons/lucide.zig");

/// The invalid field's alert icon, logical pixels (a field's error's).
const alert_size = 14;

/// How a number field is built.
pub const Options = struct {
    /// Overrides for the theme's tokens: colors, radius, padding,
    /// text size (`Ui.Style`, laid over the theme by `Frame.pushStyle`).
    style: Ui.Style = .{},
    /// Tells apart widgets built by the same call (in a loop).
    key: u64 = 0,
    /// What the number is, for the semantic tree.
    label: []const u8 = "",
    /// The least and most it takes: typed or stepped values are clamped.
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    /// What Up/Down and a notch of the wheel add or take away.
    step: f64 = 1,
    /// Digits shown after the point (at most 17).
    decimals: u8 = 0,
    /// Digits shown before the point at least, zeros in front (2: "09").
    min_digits: u8 = 0,
    /// Shown, but takes no focus, keys or wheel.
    disabled: bool = false,
};

/// Longest text the field holds, in bytes.
const max_len = 63;

const State = struct {
    buf: [max_len]u8 = undefined,
    len: usize = 0,
    /// The text is the user's (being typed, or kept because it isn't a
    /// number), not the value formatted.
    editing: bool = false,
    /// Wheel notches not stepped yet (a high-resolution wheel's parts).
    notches: f32 = 0,
};

/// A field holding `value.*`; true when the field changed it this frame.
/// Typing a number sets it (clamped to `min`..`max`); Up/Down and the
/// wheel over it step it by `step`. Text that isn't a number leaves the
/// value alone and is marked invalid until fixed. A value the app sets
/// shows while the field isn't being edited, unclamped.
pub fn numberField(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, value: *f64, opts: Options) !bool {
    try f.pushStyle(opts.style);
    defer f.popTheme();
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    const before = value.*;
    // A screen reader setting it: as if typed.
    if (!opts.disabled) if (f.requestedValue(id)) |want| {
        value.* = clamp(want, opts);
        st.editing = false;
    };
    if (!st.editing) setText(st, value.*, opts);

    const node = f.semantics.nodes.items.len;
    try f.beginNode(.{ .id = if (opts.disabled) .none else id, .role = .spinbutton, .label = opts.label, .bounds = rect, .disabled = opts.disabled });
    try f.pushId(id);
    // The text field's id, known before it's built: steps and blur are
    // settled first, so the field shows this frame's text.
    const field_src = @src();
    const tid = f.id(field_src, 0);
    const i = f.interaction(tid);
    // Steps in the order they came: those before the first edit sent
    // to the field are taken now, the rest after the field has taken
    // the edits.
    // ponytail: steps between two edits in one frame go after both.
    const first_edit = firstEdit(f, tid, i);
    if (!opts.disabled and try stepAll(f, st, tid, i, value, opts, 0, first_edit)) {
        st.editing = false;
        try text_input.caretToEnd(f, tid);
    }
    // Off the keyboard: a number shows formatted; other text stays.
    if (st.editing and !i.focused and parse(st.buf[0..st.len]) != null) st.editing = false;
    if (!st.editing) setText(st, value.*, opts);

    // The text lives in the state's buffer; max_len keeps it from growing
    // past it, so it never allocates.
    var text: std.ArrayList(u8) = .initBuffer(&st.buf);
    text.items.len = st.len;
    // Room for the alert icon only while it shows (as of last frame's
    // text: the field takes its edits in the call).
    const was_invalid = st.editing and parse(st.buf[0..st.len]) == null;
    const r = try text_input.textInput(f, field_src, rect, std.mem.Allocator.failing, &text, .{ .label = opts.label, .max_len = max_len, .disabled = opts.disabled, .scroll = !opts.disabled and i.focused, .trailing = if (was_invalid) alert_size + 4 else 0 });
    st.len = text.items.len;
    f.popId();

    if (r.changed) {
        st.editing = true;
        if (parse(st.buf[0..st.len])) |v| value.* = clamp(v, opts);
    }
    // Enter: a number shows formatted from the next frame.
    if (r.submitted and parse(st.buf[0..st.len]) != null) st.editing = false;
    if (!opts.disabled and first_edit < f.events.len and try stepAll(f, st, tid, i, value, opts, first_edit, f.events.len)) {
        st.editing = false;
        setText(st, value.*, opts);
        try text_input.caretToEnd(f, tid);
    }
    const invalid = st.editing and parse(st.buf[0..st.len]) == null;

    const n = &f.semantics.nodes.items[node];
    n.value = try f.arena.dupe(u8, st.buf[0..st.len]);
    n.state.invalid = invalid;
    n.range = .{ .min = opts.min, .max = opts.max, .value = value.*, .step = opts.step };
    f.endNode();
    if (invalid) {
        // Not by colour alone: a 2 px edge and the alert icon, as a
        // field's error shows.
        const c = f.theme.colors;
        try f.add(.{ .border = .{ .rect = rect, .color = c.invalid, .width = @round(2 * f.scale), .radius = .all(f.theme.radii.md * f.scale) } });
        const sz = alert_size * f.scale;
        const ic: Rect = .{ .x = rect.x + rect.w - sz - @round(f.theme.spacing.sm * f.scale), .y = @round(rect.y + (rect.h - sz) / 2), .w = sz, .h = sz };
        try icon.icon(f, ic, lucide.circle_alert, .{ .size = alert_size, .weight = 1.5, .color = c.invalid });
    }
    return value.* != before and !(std.math.isNan(value.*) and std.math.isNan(before));
}

/// The index of the first event that edits the field's text (text,
/// a paste, a key other than Up/Down sent to it); `f.events.len` for none.
fn firstEdit(f: *const Ui.Frame, tid: Id, i: Interaction) usize {
    for (f.events, 0..) |e, n| switch (e) {
        .text, .preedit, .paste => if (common.sentTo(f, n, tid, i)) return n,
        .key => |k| if (k.pressed and k.key != .up and k.key != .down and k.key != .tab and common.sentTo(f, n, tid, i)) return n,
        else => {},
    };
    return f.events.len;
}

/// Takes the steps among events `from`..`to`, in order, each clamped as
/// pressing them one by one: Up/Down sent to the field, and whole wheel
/// notches over it while it was focused (not after a Tab or a press
/// elsewhere took focus). True when there was one.
fn stepAll(f: *const Ui.Frame, st: *State, tid: Id, i: Interaction, value: *f64, opts: Options, from: usize, to: usize) !bool {
    var stepped = false;
    var away = false;
    for (f.events[0..to], 0..) |e, n| {
        var dir: f64 = 0;
        switch (e) {
            .key => |k| if (k.pressed and !k.mods.ctrl and !k.mods.alt and !k.mods.super and common.sentTo(f, n, tid, i)) {
                if (k.key == .tab) away = true;
                if (k.key == .up) dir = 1;
                if (k.key == .down) dir = -1;
            },
            .pointer_button => |b| if (b.pressed and b.button == .left and n < f.targets.len and f.targets[n] != tid) {
                away = true;
            },
            // Whole notches only: a touchpad's pixels have none.
            .scroll => |sc| if (!away and n >= from and n < f.targets.len and f.targets[n] == tid) {
                st.notches -= sc.steps_y; // up: more
                const whole = @trunc(st.notches);
                st.notches -= whole;
                var k: f64 = 0;
                while (k < @abs(whole)) : (k += 1) step(value, std.math.sign(whole), opts);
                stepped = stepped or whole != 0;
            },
            else => {},
        }
        if (n >= from and dir != 0) {
            step(value, dir, opts);
            stepped = true;
        }
    }
    return stepped;
}

/// One step up (`dir` 1) or down (-1), clamped.
fn step(value: *f64, dir: f64, opts: Options) void {
    const from = if (std.math.isFinite(value.*)) value.* else 0;
    value.* = clamp(onGrid(from + dir * opts.step, opts), opts);
}

/// `v` on the step's grid (from `min`, or 0 when it has none): repeated
/// steps of 0.1 don't drift.
fn onGrid(v: f64, opts: Options) f64 {
    if (!(opts.step > 0) or !std.math.isFinite(opts.step) or !std.math.isFinite(v)) return v;
    const base = if (std.math.isFinite(opts.min)) opts.min else 0;
    const snapped = base + @round((v - base) / opts.step) * opts.step;
    if (!std.math.isFinite(snapped)) return v; // the grid overflows here
    // The grid's float error, rounded off a few digits below the step.
    const digits = @max(0, @ceil(-std.math.log10(opts.step))) + 3;
    const scale = std.math.pow(f64, 10, digits);
    const r = @round(snapped * scale) / scale;
    return if (std.math.isFinite(r)) r else snapped;
}

/// `v` within the field's range.
fn clamp(v: f64, opts: Options) f64 {
    return @min(@max(v, opts.min), opts.max);
}

/// The number `s` holds (spaces around it allowed), or null when it
/// isn't one: empty, other characters, not finite.
fn parse(s: []const u8) ?f64 {
    const t = std.mem.trim(u8, s, " ");
    if (t.len == 0) return null;
    const v = std.fmt.parseFloat(f64, t) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

/// Most digits shown after the point: past them an f64 has none left.
const max_decimals = 17;

/// Puts `v`, `decimals` (at most 17) after the point, in the state's
/// text; exponent form when that doesn't fit. -0 shows as 0.
fn setText(st: *State, v: f64, opts: Options) void {
    const x = if (v == 0) 0 else v;
    const out = std.fmt.bufPrint(&st.buf, "{[v]d:.[p]}", .{ .v = x, .p = @min(opts.decimals, max_decimals) }) catch
        std.fmt.bufPrint(&st.buf, "{e}", .{x}) catch st.buf[0..0];
    st.len = out.len;
    // Zeros in front, after a sign, to `min_digits` before the point.
    const sign = @intFromBool(out.len > 0 and out[0] == '-');
    const int_len = (std.mem.indexOfScalar(u8, out, '.') orelse out.len) - sign;
    if (std.mem.indexOfScalar(u8, out, 'e') != null or int_len >= opts.min_digits) return;
    const pad = @min(opts.min_digits - int_len, st.buf.len - st.len);
    std.mem.copyBackwards(u8, st.buf[sign + pad .. st.len + pad], st.buf[sign..st.len]);
    @memset(st.buf[sign .. sign + pad], '0');
    st.len += pad;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const field: Rect = .{ .x = 20, .y = 20, .w = 120, .h = 30 };

const Fixture = struct {
    t: t_ui.TestUi = undefined,
    value: f64 = 5,
    opts: Options = .{ .min = 0, .max = 100, .label = "Count" },
    f: Ui.Frame = undefined,
    changed: bool = false,

    fn init(x: *Fixture) !void {
        try x.t.init();
    }
    fn deinit(x: *Fixture) void {
        x.t.deinit();
    }
    fn frame(x: *Fixture) !void {
        x.f = try x.t.frame(400, 300, 1);
        x.changed = try numberField(&x.f, @src(), field, &x.value, x.opts);
        _ = try @import("button.zig").button(&x.f, @src(), .{ .x = 200, .y = 20, .w = 60, .h = 30 }, "Next", .{}); // to Tab to
        try x.f.end();
    }
    fn spin(x: *const Fixture) @import("../core/semantics.zig").Node {
        for (x.f.semantics.nodes.items) |n| if (n.role == .spinbutton) return n;
        unreachable;
    }
    fn text(x: *const Fixture) []const u8 {
        for (x.f.semantics.nodes.items) |n| if (n.role == .text_input) return n.value;
        unreachable;
    }
    /// Focuses the field with the caret at the end of its text.
    fn focus(x: *Fixture) !void {
        try x.frame(); // its region, to click on
        t_ui.click(&x.t.ui, field.x + field.w - 4, field.y + field.h / 2);
        try x.frame();
        t_ui.key(&x.t.ui, .end);
        try x.frame();
    }
    fn erase(x: *Fixture) !void {
        for (0..8) |_| t_ui.key(&x.t.ui, .backspace);
        try x.frame();
    }
};

test "shows the value formatted; typing sets it, clamped, and blur formats the text" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    try testing.expectEqualStrings("5", x.text());
    try testing.expectEqualStrings("5", x.spin().value);
    try testing.expectEqualStrings("Count", x.spin().label);
    try x.focus();
    try x.erase();
    t_ui.typeText(&x.t.ui, "42");
    try x.frame();
    try testing.expect(x.changed);
    try testing.expectEqual(42, x.value);
    t_ui.typeText(&x.t.ui, "0");
    try x.frame();
    try testing.expectEqual(100, x.value); // 420, clamped
    try testing.expectEqualStrings("420", x.text()); // kept while typing
    t_ui.key(&x.t.ui, .tab); // blur
    try x.frame();
    try x.frame();
    try testing.expectEqualStrings("100", x.text());
}

test "Up and Down step it by step within min and max; the text follows" {
    var x: Fixture = .{ .opts = .{ .min = 0, .max = 1, .step = 0.25, .decimals = 2 } };
    try x.init();
    defer x.deinit();
    x.value = 0.5;
    try x.focus();
    try testing.expectEqualStrings("0.50", x.text());
    t_ui.key(&x.t.ui, .up);
    try x.frame();
    try testing.expect(x.changed);
    try testing.expectEqual(0.75, x.value);
    try testing.expectEqualStrings("0.75", x.text());
    for (0..3) |_| t_ui.key(&x.t.ui, .up);
    try x.frame();
    try testing.expectEqual(1, x.value);
    for (0..6) |_| t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expectEqual(0, x.value);
    try testing.expectEqualStrings("0.00", x.text());
}

test "the wheel steps it by notches while it's focused; a touchpad, or the field unfocused, doesn't" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 40, .y = 30 } });
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = -10, .steps_y = -1, .source = .wheel } });
    try x.frame();
    try testing.expectEqual(5, x.value); // not focused: the page's scroll
    try x.focus();
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = -10, .steps_y = -1, .source = .wheel } });
    try x.frame();
    try testing.expectEqual(6, x.value);
    // Half notches add up; a touchpad's pixels don't step it.
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 5, .steps_y = 0.5, .source = .wheel } });
    try x.frame();
    try testing.expectEqual(6, x.value);
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 5, .steps_y = 0.5, .source = .wheel } });
    for (0..20) |_| x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = 3, .source = .finger } });
    try x.frame();
    try testing.expectEqual(5, x.value);
}

test "steps land on the step's grid: no drift, no -0" {
    var x: Fixture = .{ .opts = .{ .min = -1, .max = 1, .step = 0.1, .decimals = 1 } };
    try x.init();
    defer x.deinit();
    x.value = 0.3;
    try x.focus();
    for (0..3) |_| t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expectEqual(0, x.value);
    try testing.expectEqualStrings("0.0", x.text());
}

test "a step puts the caret at the end of the new text" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    x.value = 9;
    try x.focus();
    t_ui.key(&x.t.ui, .up);
    try x.frame();
    t_ui.typeText(&x.t.ui, "5");
    try x.frame();
    try testing.expectEqual(100, x.value); // 105, clamped
    try testing.expectEqualStrings("105", x.text());
}

test "a number too long for the field shows in exponent form; decimals are capped" {
    var x: Fixture = .{ .opts = .{ .decimals = 255 } };
    try x.init();
    defer x.deinit();
    x.value = 1e70;
    try x.frame();
    try testing.expect(x.text().len > 0 and x.text().len <= max_len);
    try testing.expectEqual(1e70, try std.fmt.parseFloat(f64, x.text()));
    x.value = 5;
    try x.frame();
    try testing.expect(x.text().len > 0 and x.text().len <= max_len);
}

test "text that isn't a number is kept and marked; the value waits until it's fixed" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.focus();
    t_ui.typeText(&x.t.ui, "x");
    try x.frame();
    try testing.expect(!x.changed);
    try testing.expectEqual(5, x.value);
    try testing.expect(x.spin().state.invalid);
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    try x.frame();
    try testing.expectEqualStrings("5x", x.text()); // kept, still marked
    try testing.expect(x.spin().state.invalid);
    try x.focus();
    t_ui.key(&x.t.ui, .backspace);
    t_ui.typeText(&x.t.ui, "7");
    try x.frame();
    try testing.expectEqual(57, x.value);
    try testing.expect(!x.spin().state.invalid);
}

test "a value the app changes shows when the field isn't being edited" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    x.value = 12;
    try x.frame();
    try testing.expectEqualStrings("12", x.text());
    x.value = 1e9; // out of range: shown, not changed by the field
    try x.frame();
    try testing.expect(!x.changed);
    try testing.expectEqual(1e9, x.value);
}

test "a digit typed then Up in one frame: the edit first, then the step (in order)" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.focus(); // "5", caret at the end
    t_ui.typeText(&x.t.ui, "2");
    t_ui.key(&x.t.ui, .up);
    try x.frame();
    try testing.expectEqual(53, x.value);
    // Up then a digit: the step first.
    t_ui.key(&x.t.ui, .up);
    t_ui.typeText(&x.t.ui, "1");
    try x.frame();
    try testing.expectEqual(100, x.value); // 54 then "541", clamped
    try testing.expectEqualStrings("541", x.text());
}

test "Up then Down in one frame at the top: each step clamped in turn" {
    var x: Fixture = .{ .opts = .{ .min = 0, .max = 1, .step = 0.25, .decimals = 2 } };
    try x.init();
    defer x.deinit();
    x.value = 1;
    try x.focus();
    t_ui.key(&x.t.ui, .up);
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expectEqual(0.75, x.value);
}

test "a wheel notch after Tab took focus away doesn't step it; one before does" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.focus();
    x.t.ui.addEvent(.{ .pointer_motion = .{ .x = 40, .y = 30 } });
    t_ui.key(&x.t.ui, .tab);
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = -10, .steps_y = -1, .source = .wheel } });
    try x.frame();
    try testing.expectEqual(5, x.value);
    try x.focus();
    x.t.ui.addEvent(.{ .scroll = .{ .x = 0, .y = -10, .steps_y = -1, .source = .wheel } });
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    try testing.expectEqual(6, x.value);
}

test "tiny steps step; huge values don't overflow to infinity" {
    var x: Fixture = .{ .opts = .{ .min = 0, .max = 1, .step = 1e-18 } };
    try x.init();
    defer x.deinit();
    x.value = 0;
    try x.focus();
    t_ui.key(&x.t.ui, .up);
    try x.frame();
    try testing.expectEqual(1e-18, x.value);
    try testing.expect(std.math.isFinite(onGrid(1e300 + 1e-308, .{ .step = 1e-308 })));
}

test "#431: invalid text shows a 2 px edge and the alert icon, not just a red line" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.focus();
    t_ui.typeText(&x.t.ui, "x");
    try x.frame();
    const c = x.f.theme.colors;
    var edge = false;
    var icon_red = false;
    for (x.f.list.commands.items) |cmd| switch (cmd) {
        .border => |b| if (std.meta.eql(b.color, c.invalid) and b.width >= 2) {
            edge = true;
        },
        .path => |p| if (p.paint == .solid and std.meta.eql(p.paint.solid, c.invalid)) {
            icon_red = true;
        },
        else => {},
    };
    try testing.expect(edge);
    try testing.expect(icon_red);
}

test "#431: room for the alert icon is kept only while the text is invalid" {
    var x: Fixture = .{};
    try x.init();
    defer x.deinit();
    try x.frame();
    const clip = t_ui.first(&x.f, .push_clip).?;
    try testing.expect(clip.x + clip.w > field.x + field.w - alert_size);
    try x.focus();
    t_ui.typeText(&x.t.ui, "x");
    try x.frame();
    try x.frame();
    const narrow = t_ui.first(&x.f, .push_clip).?;
    try testing.expect(narrow.x + narrow.w <= field.x + field.w - alert_size);
}

test "#431: min_digits pads with zeros" {
    var x: Fixture = .{ .value = 9 };
    try x.init();
    defer x.deinit();
    x.opts.min_digits = 2;
    try x.frame();
    try testing.expectEqualStrings("09", x.text());
}
