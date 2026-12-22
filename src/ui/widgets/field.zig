// SPDX-License-Identifier: MIT

//! Form field: a label, a hint and an error message around any control,
//! the control built by the caller in between.
//!
//!     const fld = try zui.widgets.beginField(f, @src(), rect, "Email", .{
//!         .required = true,
//!         .hint = "We never share it.",
//!         .@"error" = app.email_error, // null for none
//!         .show = .when_touched,
//!         .submitted = app.submitted,
//!     });
//!     _ = try zui.widgets.textInput(f, @src(), fld.control, gpa, &app.email, .{});
//!     try fld.end();
//!
//! Begin and end, as `beginPanel` and `beginExpander`, not a callback:
//! the control is any widget call with its own arguments and results
//! (`textInput`'s `changed`), which a callback would have to carry
//! through a context pointer; and the field finds the control in what
//! was built in between (its first node, its first focusable region),
//! so it needs no seam on the widgets. Everything is drawn by
//! `Field.end`, once it knows the control's state (disabled, invalid).
//!
//! What it adds, as HTML's `<label for>` with `aria-describedby`:
//! - the label above the control, or beside it in a rect of the
//!   caller's (`Options.label_rect`: a grid's label column); required
//!   fields get an asterisk after it, and the control's node the
//!   `required` state (aria-required, AT-SPI REQUIRED);
//! - the control's node named by the label, `labelled_by` it;
//! - one line under the control: the error when one shows (in the
//!   theme's `invalid`, audited at 4.5:1, after Lucide's circle alert),
//!   else the hint (`text_muted`), as Material's helper text that an
//!   error replaces; it is the control's `described_by` and its
//!   description. A field with a hint keeps its height when an error
//!   comes;
//! - an error shown makes the control `invalid` (aria-invalid, AT-SPI
//!   INVALID_ENTRY) and outlines it in `invalid`. The node's state is
//!   the one source: the field only sets it, never clears it, so a
//!   number field's own invalid text stays invalid (and keeps its own
//!   outline, the field drawing none over it);
//! - the error's node is an `alert`: one that appears is announced, as
//!   the info bar's (#425) is, by the AT-SPI bridge's `ChildrenChanged`
//!   add;
//! - a press on the label focuses the control: the label is a region
//!   of the control's own id that takes focus only (no clicks: a text
//!   field's caret isn't placed from it; not a Tab stop), routed in
//!   event order with the rest, so typing after it lands in the
//!   control. A disabled control has no focusable region, so its label
//!   focuses nothing (and is drawn muted).
//!
//! Validation stays the app's: it checks the value and passes the
//! message (`Options.error`; `zui.validate.check` gives it from rules).
//! zui decides only when it shows (`Options.show`): at once,
//! or, as the GNOME HIG and Material advise, not while someone types a
//! first time: once the field was left (`FieldState.touched`) or the
//! form sent (`Options.submitted`, the app's). After that it follows
//! the message as it changes, so a fixed field clears as it's typed.
//! `Field.state` (touched, dirty) is kept per field for the app or a
//! validator to read.
//!
//! A field with nothing built in it (a control hidden by the app) shows
//! nothing and has no nodes.
//!
//! Spec: https://html.spec.whatwg.org/multipage/forms.html#the-label-element,
//! https://www.w3.org/TR/wai-aria-1.2/#aria-describedby,
//! https://www.w3.org/TR/wai-aria-1.2/#aria-invalid,
//! https://www.w3.org/TR/wai-aria-1.2/#aria-required,
//! https://m3.material.io/components/text-fields/guidelines#errors
// ponytail: the hint and the error are one line, ellipsized; wrap them
// (a `label.content` height) when a form needs long help.
// ponytail: a node has one `described_by`: the message shown (the error,
// else the hint). A hint hidden by an error isn't read; give `Node` a
// list of relations if both must be.
// ponytail: hovering the label hovers the control (its region has the
// control's id): a text field shows its I-beam there. Give routing a
// focus-forwarding region if that grates.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const lucide = @import("../icons/lucide.zig");
const label_mod = @import("label.zig");
const icon = @import("icon.zig");
const common = @import("common.zig");

/// When a field's error shows.
pub const Show = enum {
    /// As soon as it's given.
    always,
    /// Once the field was left (`FieldState.touched`) or the form sent
    /// (`Options.submitted`): not while someone types a first time.
    when_touched,
};

/// What happened to a field so far, kept across frames by its id: what
/// a validator reads to decide when to speak.
pub const FieldState = struct {
    /// The control had focus and lost it (blurred) at least once.
    touched: bool = false,
    /// The control's value changed since the field was first built.
    dirty: bool = false,
};

/// How a field is built.
pub const Options = struct {
    /// Tells apart fields built by the same call (in a loop).
    key: u64 = 0,
    /// Help under the control ("We never share it."); empty for none.
    /// Borrowed until `Field.end`.
    hint: []const u8 = "",
    /// What's wrong with the value, from the app's validation; null for
    /// nothing. Replaces the hint while shown. Borrowed until `Field.end`.
    @"error": ?[]const u8 = null,
    /// When the error shows.
    show: Show = .always,
    /// The form was sent (the app's flag): with `.when_touched`, errors
    /// show from then on.
    submitted: bool = false,
    /// Must be filled in: an asterisk after the label, `required` on the
    /// control's node.
    required: bool = false,
    /// Puts the label beside the control: in this rect's columns (its
    /// `x` and `w`, pixels), level with the control's first line. Null:
    /// above the control, in the field's rect.
    label_rect: ?Rect = null,
};

/// A field being built (`beginField`); end it with `end`.
pub const Field = struct {
    /// Ends the field: ties the control built since to the label and
    /// message, and draws them.
    pub fn end(v: Field) error{OutOfMemory}!void {
        return endField(v.f, v);
    }

    /// The frame it was begun in, for `end`.
    f: *Ui.Frame,
    /// Where to build the control (pixels).
    control: Rect,
    /// The field's id.
    id: Id,
    /// Touched and dirty, as of this frame's start.
    state: FieldState,
    /// The error showing this frame (after `Options.show`); null for
    /// none.
    shown_error: ?[]const u8,
    label: []const u8,
    opts: Options,
    label_rect: Rect,
    message_rect: Rect,
    /// The label's node, and where the control's regions start.
    label_node: usize,
    regions_from: usize,
};

/// Kept per field: its `FieldState`, and what tells when it changes.
const Kept = struct {
    state: FieldState = .{},
    /// The id focused within the field last frame; none for none.
    focus: Id = .none,
    /// The control's value when first built (`valueHash`).
    first: u64 = 0,
    seen: bool = false,
};

/// A field in `rect` (pixels) labelled `label`: build its control in
/// `Field.control`, then call `Field.end`. `label` is borrowed until
/// `Field.end`.
pub fn beginField(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, label: []const u8, opts: Options) error{OutOfMemory}!Field {
    const id = f.id(src, opts.key);
    const kept = try keptOf(f, id);
    // Left since last frame: what was focused in it isn't now.
    if (kept.focus != .none and f.input != null and f.input.?.focused != kept.focus) {
        kept.state.touched = true;
        kept.focus = .none;
    }
    const shown_error: ?[]const u8 = if (opts.@"error") |e| switch (opts.show) {
        .always => e,
        .when_touched => if (kept.state.touched or opts.submitted) e else null,
    } else null;
    const g = geometry(f, label, opts);
    const control: Rect = .{ .x = rect.x, .y = rect.y + g.top, .w = rect.w, .h = @max(0, rect.h - g.top - g.bottom) };
    const label_rect: Rect = if (opts.label_rect) |lr|
        .{ .x = lr.x, .y = control.y, .w = lr.w, .h = @min(control.h, common.controlHeight(f)) }
    else
        .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = g.label_h };
    try f.describe(.{ .id = labelId(id), .role = .label, .label = label, .bounds = label_rect });
    return .{
        .f = f,
        .control = control,
        .id = id,
        .state = kept.state,
        .shown_error = shown_error,
        .label = label,
        .opts = opts,
        .label_rect = label_rect,
        .message_rect = .{ .x = rect.x, .y = control.y + control.h + g.gap, .w = rect.w, .h = g.message_h },
        .label_node = f.semantics.nodes.items.len - 1,
        .regions_from = if (f.input) |in| in.next.items.len else 0,
    };
}

/// Ends what `beginField` started: ties the control built since to the
/// label and message, and draws them.
fn endField(f: *Ui.Frame, fld: Field) error{OutOfMemory}!void {
    const id = fld.id;
    const kept = try keptOf(f, id);
    var nodes = f.semantics.nodes.items;
    std.debug.assert(fld.label_node < nodes.len); // end without its beginField
    const parent = nodes[fld.label_node].parent;
    // The control: the first node built after the label at its level.
    const ctl_index = for (nodes[fld.label_node + 1 ..], fld.label_node + 1..) |n, k| {
        if (n.parent == parent) break k;
    } else {
        // Nothing built: the field shows nothing, and its label's node
        // goes when nothing came after it.
        if (nodes.len == fld.label_node + 1) f.semantics.nodes.items.len -= 1;
        return;
    };

    const err = fld.shown_error;
    const message: []const u8 = err orelse fld.opts.hint;
    const message_id: Id = if (err != null) errorId(id) else if (fld.opts.hint.len > 0) hintId(id) else .none;
    const ctl = &nodes[ctl_index];
    const own_invalid = ctl.state.invalid;
    const disabled = ctl.state.disabled;
    if (fld.label.len > 0) ctl.label = try f.arena.dupe(u8, fld.label);
    if (ctl.labelled_by == .none) ctl.labelled_by = labelId(id);
    if (message_id != .none) {
        if (ctl.described_by == .none) ctl.described_by = message_id;
        if (ctl.description.len == 0) ctl.description = try f.arena.dupe(u8, message);
    }
    ctl.state.invalid = own_invalid or err != null;
    ctl.state.required = ctl.state.required or fld.opts.required;
    nodes[fld.label_node].state.disabled = disabled;

    // Touched and dirty, for the next frame's start.
    var focus: Id = .none;
    for (nodes[fld.label_node + 1 ..]) |n| if (n.state.focused) {
        focus = n.id;
    };
    if (focus != .none) kept.focus = focus;
    const value = valueHash(nodes[ctl_index]);
    if (!kept.seen) {
        kept.seen = true;
        kept.first = value;
    } else if (value != kept.first) kept.state.dirty = true;

    // A press on the label focuses the control's first focusable region.
    if (!disabled) if (f.input) |in| {
        const target: ?Id = for (in.next.items[@min(fld.regions_from, in.next.items.len)..]) |r| {
            if (r.sense.focus) break r.id;
        } else null;
        if (target) |t| try in.add(.{ .id = t, .rect = fld.label_rect, .sense = .{ .focus = true }, .tab_stop = false });
    };

    const c = f.theme.colors;
    const s = f.scale;
    const text = if (fld.opts.required) try std.fmt.allocPrint(f.arena, "{s} *", .{fld.label}) else fld.label;
    try label_mod.draw(f, fld.label_rect, text, .{ .color = if (disabled) c.text_muted else c.text });
    if (err != null and !own_invalid) {
        const w = @max(1, @round(s));
        try f.draw(.{ .border = .{ .bounds = fld.control, .color = c.invalid, .width = w, .radius = .all(f.theme.radii.md * s) } });
    }
    if (message_id == .none) return;
    const m = fld.message_rect;
    const small = f.theme.text_sizes.caption;
    if (err) |e| {
        const ic: Rect = .{ .x = m.x, .y = m.y, .w = m.h, .h = m.h };
        try f.describe(.{ .id = message_id, .role = .alert, .label = e, .bounds = m });
        try icon.icon(f, ic, lucide.circle_alert, .{ .size = icon_size, .weight = 1.5, .color = c.invalid });
        const gap = @round(f.theme.spacing.sm * s);
        try label_mod.draw(f, .{ .x = m.x + m.h + gap, .y = m.y, .w = @max(0, m.w - m.h - gap), .h = m.h }, e, .{ .size = small, .color = c.invalid });
    } else {
        try f.describe(.{ .id = message_id, .role = .label, .label = message, .bounds = m, .disabled = disabled });
        try label_mod.draw(f, m, message, .{ .size = small, .color = c.text_muted });
    }
}

/// A field's size for layout (`layout.Content`): the control's
/// (`control`, e.g. `widgets.fixedContent` at `controlHeight`) with the
/// label's line above it (unless `opts.label_rect` is set: beside) and
/// the message's line below (when it has a hint or an error). Give it
/// the field's options. Valid for the frame.
pub fn content(f: *Ui.Frame, label: []const u8, control: layout.Content, opts: Options) error{OutOfMemory}!layout.Content {
    const m = try f.arena.create(Measured);
    m.* = .{ .g = geometry(f, label, opts), .control = control };
    const label_w = if (opts.label_rect == null) labelWidth(f, label, opts) else 0;
    return .{ .ctx = m, .max_width = @max(control.max_width, label_w), .min_width = control.min_width, .height = Measured.height };
}

/// A field's label's size for layout, asterisk included: a grid's label
/// column (`Options.label_rect`). Valid for the frame.
pub fn labelContent(f: *Ui.Frame, label: []const u8, opts: Options) error{OutOfMemory}!layout.Content {
    const text = if (opts.required) try std.fmt.allocPrint(f.arena, "{s} *", .{label}) else label;
    return label_mod.content(f, text, .{});
}

const Measured = struct {
    g: Geometry,
    control: layout.Content,

    fn height(ctx: *const anyopaque, width: f32) f32 {
        const m: *const Measured = @ptrCast(@alignCast(ctx));
        return m.g.top + m.control.height(m.control.ctx, width) + m.g.bottom;
    }
};

/// Heights around the control (pixels).
/// The room a field keeps above its control (its label's line and a
/// gap) and below it (a gap and its message's line): for a layout that
/// places the control itself (`zui.builder`'s fields).
pub fn margins(f: *const Ui.Frame, label: []const u8, opts: Options) struct { top: f32, bottom: f32 } {
    const g = geometry(f, label, opts);
    return .{ .top = g.top, .bottom = g.bottom };
}

const Geometry = struct {
    label_h: f32,
    message_h: f32,
    gap: f32,
    /// Above the control: the label's line and a gap, or 0 beside.
    top: f32,
    /// Below it: a gap and the message's line, or 0 for no message.
    bottom: f32,
};

fn geometry(f: *const Ui.Frame, label: []const u8, opts: Options) Geometry {
    const s = f.scale;
    const gap = @round(f.theme.spacing.sm * s);
    const label_h = lineHeight(f, label, f.theme.text_sizes.body * s);
    const message_h = @max(lineHeight(f, opts.hint, f.theme.text_sizes.caption * s), @round(icon_size * s));
    const has_message = opts.hint.len > 0 or opts.@"error" != null;
    return .{
        .label_h = label_h,
        .message_h = message_h,
        .gap = gap,
        .top = if (opts.label_rect == null) label_h + gap else 0,
        .bottom = if (has_message) gap + message_h else 0,
    };
}

fn lineHeight(f: *const Ui.Frame, text: []const u8, size: f32) f32 {
    if (f.faces.len == 0) return 0;
    return @ceil(measure.lineMetricsFor(f.faces, text, size).height);
}

fn labelWidth(f: *const Ui.Frame, label: []const u8, opts: Options) f32 {
    if (f.faces.len == 0) return 0;
    const size = f.theme.text_sizes.body * f.scale;
    const star: f32 = if (opts.required) measure.width(f.faces, " *", size) else 0;
    return @ceil(measure.width(f.faces, label, size) + star);
}

/// The error icon's size, logical pixels.
const icon_size = 14;

fn labelId(field: Id) Id {
    return .of(field, @src(), 0);
}

fn hintId(field: Id) Id {
    return .of(field, @src(), 0);
}

fn errorId(field: Id) Id {
    return .of(field, @src(), 0);
}

fn keptOf(f: *Ui.Frame, id: Id) error{OutOfMemory}!*Kept {
    return f.state(Kept, .of(id, @src(), 0)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StateTypeMismatch => unreachable, // a key of its own
    };
}

/// What tells a control's value apart: its text, check and range.
fn valueHash(n: @import("../core/semantics.zig").Node) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(n.value);
    h.update(&.{@intFromBool(n.state.checked)});
    if (n.range) |r| h.update(std.mem.asBytes(&r.value));
    return h.final();
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;
const semantics = @import("../core/semantics.zig");
const text_input = @import("text_input.zig");
const number = @import("number.zig");
const combobox = @import("combobox.zig");

/// Two text fields, Name and Email (required, with a hint), stacked.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    name: std.ArrayList(u8) = .empty,
    email: std.ArrayList(u8) = .empty,
    email_opts: Options = .{ .required = true, .hint = "We never share it." },
    email_disabled: bool = false,
    /// Build the email field's control at all.
    email_built: bool = true,
    name_field: Field = undefined,
    email_field: Field = undefined,

    fn deinit(s: *Scene) void {
        s.name.deinit(testing.allocator);
        s.email.deinit(testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(400, 300, 1);
        const f = &s.f;
        s.name_field = try beginField(f, @src(), .{ .x = 10, .y = 10, .w = 300, .h = 60 }, "Name", .{});
        _ = try text_input.textInput(f, @src(), s.name_field.control, testing.allocator, &s.name, .{});
        try s.name_field.end();
        s.email_field = try beginField(f, @src(), .{ .x = 10, .y = 100, .w = 300, .h = 80 }, "Email", s.email_opts);
        if (s.email_built) _ = try text_input.textInput(f, @src(), s.email_field.control, testing.allocator, &s.email, .{ .placeholder = "you@example.org", .disabled = s.email_disabled });
        try s.email_field.end();
        try f.end();
    }

    fn node(s: *const Scene, role: semantics.Role, label: []const u8) ?semantics.Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
        return null;
    }

    /// Queues a press and release on `r`'s middle.
    fn click(s: *Scene, r: Rect) void {
        t_ui.click(&s.t.ui, r.x + r.w / 2, r.y + r.h / 2);
    }
};

fn scene(s: *Scene) !void {
    s.* = .{};
    try s.t.init();
}

test "#428: the label names the control and labels it; the hint describes it; required shows and is said" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.frame();
    const label = s.node(.label, "Email").?;
    // The field's label is the control's name, over its placeholder.
    const field = s.node(.text_input, "Email").?;
    const hint = s.node(.label, "We never share it.").?;
    try testing.expect(label.id != .none and hint.id != .none);
    try testing.expectEqual(label.id, field.labelled_by);
    try testing.expectEqual(hint.id, field.described_by);
    try testing.expectEqualStrings("We never share it.", field.description);
    try testing.expect(field.state.required and !field.state.invalid);
    // Above the control, the control above the hint, all in the rect.
    try testing.expectEqual(field.bounds, s.email_field.control);
    try testing.expect(label.bounds.y + label.bounds.h <= field.bounds.y);
    try testing.expect(field.bounds.y + field.bounds.h <= hint.bounds.y);
    try testing.expect(hint.bounds.y + hint.bounds.h <= 100 + 80);
    // Name: not required, no message, nothing describing it.
    const name = s.node(.text_input, "Name").?;
    try testing.expect(!name.state.required);
    try testing.expectEqual(Id.none, name.described_by);
    try testing.expectEqualStrings("", name.description);
    // The asterisk is drawn: "Email *" has more glyphs than "Email";
    // the label's node says "Email".
    var g = try s.t.frame(400, 300, 1);
    const plain = try beginField(&g, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 60 }, "Email", .{});
    _ = try text_input.textInput(&g, @src(), plain.control, testing.allocator, &s.email, .{});
    const before = t_ui.glyphs(&g);
    try plain.end();
    const unmarked = t_ui.glyphs(&g) - before;
    try g.end();
    var h = try s.t.frame(400, 300, 1);
    const marked = try beginField(&h, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 60 }, "Email", .{ .required = true });
    _ = try text_input.textInput(&h, @src(), marked.control, testing.allocator, &s.email, .{});
    const before2 = t_ui.glyphs(&h);
    try marked.end();
    try testing.expect(t_ui.glyphs(&h) - before2 > unmarked);
    try h.end();
}

test "#428: an error replaces the hint in its place, is an alert, makes the control invalid and outlines it in the theme's invalid" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.frame();
    const control = s.email_field.control;
    const hint = s.node(.label, "We never share it.").?.bounds;
    s.email_opts.@"error" = "Enter an email.";
    try s.frame();
    const field = s.node(.text_input, "Email").?;
    const alert = s.node(.alert, "Enter an email.").?;
    try testing.expect(s.node(.label, "We never share it.") == null);
    try testing.expect(field.state.invalid);
    try testing.expectEqual(alert.id, field.described_by);
    try testing.expectEqualStrings("Enter an email.", field.description);
    // In the hint's line: the control doesn't move.
    try testing.expectEqual(control, s.email_field.control);
    try testing.expectEqual(hint, alert.bounds);
    var outlined = false;
    var icon_red = false;
    for (s.f.list.commands.items) |c| switch (c) {
        .border => |b| outlined = outlined or (std.meta.eql(b.color, s.f.theme.colors.invalid) and std.meta.eql(b.bounds, field.bounds)),
        .path => |p| icon_red = icon_red or std.meta.eql(p.paint.solid, s.f.theme.colors.invalid),
        else => {},
    };
    try testing.expect(outlined and icon_red);
    // Gone: valid again, the hint back.
    s.email_opts.@"error" = null;
    try s.frame();
    try testing.expect(!s.node(.text_input, "Email").?.state.invalid);
    try testing.expect(s.node(.alert, "Enter an email.") == null);
    try testing.expect(s.node(.label, "We never share it.") != null);
}

test "#428: a press on the label focuses the control, typing after it lands there; Tab doesn't stop on the label" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.frame();
    try s.frame(); // the label's region is in
    s.click(s.node(.label, "Email").?.bounds);
    t_ui.typeText(&s.t.ui, "a@b");
    try s.frame();
    try testing.expect(s.node(.text_input, "Email").?.state.focused);
    try testing.expectEqualStrings("a@b", s.email.items);
    // Tab from Name goes to Email, once: Shift+Tab back lands on Name.
    s.click(s.node(.text_input, "Name").?.bounds);
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expect(s.node(.text_input, "Email").?.state.focused);
    t_ui.keyWith(&s.t.ui, .tab, .{ .shift = true });
    try s.frame();
    try testing.expect(s.node(.text_input, "Name").?.state.focused);
}

test "#428: two labels pressed before a frame: each one's typing goes to its control, the last keeps focus" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    try s.frame();
    try s.frame();
    s.click(s.node(.label, "Email").?.bounds);
    t_ui.typeText(&s.t.ui, "e");
    s.click(s.node(.label, "Name").?.bounds);
    t_ui.typeText(&s.t.ui, "n");
    try s.frame();
    try s.frame(); // the second click's: a frame of its own (#534)
    try testing.expectEqualStrings("e", s.email.items);
    try testing.expectEqualStrings("n", s.name.items);
    try testing.expect(s.node(.text_input, "Name").?.state.focused);
}

test "#428: a disabled control's label focuses nothing and is muted; a control not built leaves no field" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.email_disabled = true;
    try s.frame();
    try s.frame();
    try testing.expect(s.node(.label, "Email").?.state.disabled);
    try testing.expect(s.node(.text_input, "Email").?.state.disabled);
    s.click(s.node(.label, "Email").?.bounds);
    t_ui.typeText(&s.t.ui, "x");
    try s.frame();
    for (s.f.semantics.nodes.items) |n| try testing.expect(!n.state.focused);
    try testing.expectEqualStrings("", s.email.items);
    // Hidden: no label, no hint, nothing drawn for it.
    s.email_disabled = false;
    s.email_built = false;
    try s.frame();
    const glyphs_name_only = t_ui.glyphs(&s.f);
    try testing.expect(s.node(.label, "Email") == null);
    try testing.expect(s.node(.label, "We never share it.") == null);
    s.email_built = true;
    try s.frame();
    try testing.expect(t_ui.glyphs(&s.f) > glyphs_name_only);
}

test "#428: when_touched: no error while typing a first time; it shows once the field is left or the form sent; touched and dirty are kept" {
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    s.email_opts.show = .when_touched;
    s.email_opts.@"error" = "Enter an email.";
    try s.frame();
    try testing.expectEqual(FieldState{}, s.email_field.state);
    try s.frame();
    s.click(s.node(.label, "Email").?.bounds);
    t_ui.typeText(&s.t.ui, "a");
    try s.frame();
    try testing.expect(s.node(.alert, "Enter an email.") == null);
    try testing.expect(!s.node(.text_input, "Email").?.state.invalid);
    try s.frame();
    try testing.expectEqual(FieldState{ .dirty = true }, s.email_field.state);
    // Left: shown in the frame focus goes.
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expect(s.email_field.state.touched);
    try testing.expect(s.node(.alert, "Enter an email.") != null);
    try testing.expect(s.node(.text_input, "Email").?.state.invalid);
    // Name was never focused: untouched, clean; sending shows its error.
    try testing.expectEqual(FieldState{}, s.name_field.state);
    var g = try s.t.frame(400, 300, 1);
    const sent = try beginField(&g, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 80 }, "Code", .{ .show = .when_touched, .@"error" = "Required.", .submitted = true });
    _ = try text_input.textInput(&g, @src(), sent.control, testing.allocator, &s.name, .{});
    try sent.end();
    var found = false;
    for (g.semantics.nodes.items) |n| found = found or (n.role == .alert and std.mem.eql(u8, n.label, "Required."));
    try testing.expect(found);
    try g.end();
}

test "#428: a number field's own invalid text stays invalid in a field without an error, outlined once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var value: f64 = 3;
    inline for (.{ null, "Too big." }) |err| {
        for (0..3) |k| {
            var f = try t.frame(300, 200, 1);
            const fld = try beginField(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 80 }, "Count", .{ .@"error" = err, .hint = "1 to 10" });
            _ = try number.numberField(&f, @src(), fld.control, &value, .{ .max = 10 });
            try fld.end();
            if (k == 2) {
                var spin: ?semantics.Node = null;
                for (f.semantics.nodes.items) |n| if (n.role == .spinbutton) {
                    spin = n;
                };
                try testing.expect(spin.?.state.invalid);
                try testing.expectEqualStrings("Count", spin.?.label);
                var outlines: usize = 0;
                for (f.list.commands.items) |c| if (c == .border and std.meta.eql(c.border.color, f.theme.colors.invalid)) {
                    outlines += 1;
                };
                try testing.expectEqual(1, outlines);
            }
            try f.end();
            if (k == 0) {
                // Into the field, typing what isn't a number.
                const r = fld.control;
                t_ui.click(&t.ui, r.x + r.w / 2, r.y + r.h / 2);
                t_ui.typeText(&t.ui, "x");
            }
        }
    }
}

test "#521: a multi-select with chips in a field: the label, error and required go on its combobox, not a chip's Remove button" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var picked: std.ArrayList(std.ArrayList(u8)) = .empty;
    defer {
        for (picked.items) |*p| p.deinit(testing.allocator);
        picked.deinit(testing.allocator);
    }
    var item: std.ArrayList(u8) = .empty;
    try item.appendSlice(testing.allocator, "Kenya");
    try picked.append(testing.allocator, item);
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(testing.allocator);
    var f = try t.frame(400, 300, 1);
    const fld = try beginField(&f, @src(), .{ .x = 10, .y = 10, .w = 300, .h = 90 }, "Tags", .{ .required = true, .@"error" = "Pick one more", .show = .always });
    _ = try combobox.multiSelect(&f, @src(), fld.control, testing.allocator, &picked, &query, &.{ "Kenya", "Ghana" }, .{});
    try fld.end();
    try f.end();
    var field: ?semantics.Node = null;
    var remove: ?semantics.Node = null;
    for (f.semantics.nodes.items) |n| switch (n.role) {
        .combobox => field = n,
        .button => remove = n,
        else => {},
    };
    try testing.expectEqualStrings("Tags", field.?.label);
    try testing.expect(field.?.state.required and field.?.state.invalid);
    try testing.expect(field.?.labelled_by != .none);
    try testing.expectEqualStrings("Remove Kenya", remove.?.label);
    try testing.expect(!remove.?.state.required and !remove.?.state.invalid);
}

test "#428: content is the control's height with the label's and the message's lines; beside, the label goes in the rect given, level with the control" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    const h = common.controlHeight(&f);
    const ctl = try common.fixedContent(&f, 120, h);
    const above = try content(&f, "Email", ctl, .{ .hint = "Help" });
    const bare = try content(&f, "Email", ctl, .{});
    const beside = try content(&f, "Email", ctl, .{ .label_rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 } });
    try testing.expectEqual(h, beside.height(beside.ctx, 200));
    try testing.expect(bare.height(bare.ctx, 200) > h);
    try testing.expect(above.height(above.ctx, 200) > bare.height(bare.ctx, 200));
    try testing.expect(above.max_width >= 120 and above.min_width == 120);
    const lc = try labelContent(&f, "Email", .{ .required = true });
    const plain = try labelContent(&f, "Email", .{});
    try testing.expect(lc.max_width > plain.max_width);
    // The field in a rect the content's height: the control is h high.
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(testing.allocator);
    const fld = try beginField(&f, @src(), .{ .x = 100, .y = 20, .w = 200, .h = above.height(above.ctx, 200) }, "Email", .{ .hint = "Help" });
    try testing.expectEqual(h, fld.control.h);
    _ = try text_input.textInput(&f, @src(), fld.control, testing.allocator, &s, .{});
    try fld.end();
    const side = try beginField(&f, @src(), .{ .x = 100, .y = 80, .w = 200, .h = h }, "Name", .{ .label_rect = .{ .x = 10, .y = 0, .w = 80, .h = 0 } });
    try testing.expectEqual(Rect{ .x = 100, .y = 80, .w = 200, .h = h }, side.control);
    _ = try text_input.textInput(&f, @src(), side.control, testing.allocator, &s, .{});
    try side.end();
    var lb: ?Rect = null;
    for (f.semantics.nodes.items) |n| if (n.role == .label and std.mem.eql(u8, n.label, "Name")) {
        lb = n.bounds;
    };
    try testing.expectEqual(Rect{ .x = 10, .y = 80, .w = 80, .h = h }, lb.?);
    try f.end();
}

test "#428: an error that appears is a ChildrenChanged add, as an info bar's alert is" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const events = @import("../platform/atspi/events.zig");
    var s: Scene = undefined;
    try scene(&s);
    defer s.deinit();
    var tracker: events.Tracker = .{};
    defer tracker.deinit(testing.allocator);
    var out: std.ArrayList(events.Event) = .empty;
    defer out.deinit(testing.allocator);
    try s.frame();
    try tracker.diff(testing.allocator, s.f.semantics.nodes.items, true, &out);
    out.clearRetainingCapacity();
    s.email_opts.@"error" = "Enter an email.";
    try s.frame();
    try tracker.diff(testing.allocator, s.f.semantics.nodes.items, true, &out);
    var hex: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x:0>16}", .{@backingInt(errorId(s.email_field.id))}) catch unreachable;
    var added = false;
    var invalid = false;
    for (out.items) |e| {
        if (e.kind == .children and std.mem.eql(u8, e.detail, "add")) added = added or std.mem.endsWith(u8, e.data.child, &hex);
        if (std.mem.eql(u8, e.detail, "invalid-entry")) invalid = true;
    }
    try testing.expect(added and invalid);
}

test "#428: out of memory building fields comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            for (0..2) |_| {
                var f = try ui.begin(300, 200, 1);
                const fld = try beginField(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 80 }, "Email", .{ .required = true, .@"error" = "Bad.", .hint = "h" });
                _ = try text_input.textInput(&f, @src(), fld.control, gpa, &text, .{});
                try fld.end();
                try f.end();
            }
        }
    }.run, .{});
}

test "golden: fields with a hint, an error and a label beside, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(testing.allocator);
    try name.appendSlice(testing.allocator, "Ada");
    var email: std.ArrayList(u8) = .empty;
    defer email.deinit(testing.allocator);
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "field_dark", "field_light", "field_high_contrast" }, 0..) |gname, k| {
        t.ui.theme = themes[k];
        var f = try t.frame(320, 200, 1);
        const a = try beginField(&f, @src(), .{ .x = 10, .y = 8, .w = 300, .h = 70 }, "Name", .{ .hint = "As on your passport." });
        _ = try text_input.textInput(&f, @src(), a.control, testing.allocator, &name, .{});
        try a.end();
        const b = try beginField(&f, @src(), .{ .x = 10, .y = 84, .w = 300, .h = 70 }, "Email", .{ .required = true, .@"error" = "Enter an email." });
        _ = try text_input.textInput(&f, @src(), b.control, testing.allocator, &email, .{ .placeholder = "you@example.org" });
        try b.end();
        const h = common.controlHeight(&f);
        const c = try beginField(&f, @src(), .{ .x = 90, .y = 162, .w = 220, .h = h }, "City", .{ .label_rect = .{ .x = 10, .y = 0, .w = 76, .h = 0 } });
        _ = try text_input.textInput(&f, @src(), c.control, testing.allocator, &name, .{ .key = 1 });
        try c.end();
        const bm = try t.render(&f);
        defer testing.allocator.free(bm.pixels);
        try golden.expectMatches(bm, gname);
    }
}
