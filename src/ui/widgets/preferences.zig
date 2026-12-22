// SPDX-License-Identifier: MIT

//! Preference rows in groups: a settings window's rows of a title (and a
//! subtitle) on the left and a control on the right, in the boxed list
//! libadwaita settled on (`AdwPreferencesGroup` and its rows).
//!
//!     var g = try zui.widgets.beginPreferencesGroup(f, @src(), rect, "Appearance", "How the editor looks", .{});
//!     _ = try g.switchRow(@src(), "Dark mode", &app.dark, .{ .subtitle = "Follow the desktop's style" });
//!     _ = try g.comboRow(@src(), "Font size", &.{ "Small", "Medium", "Large" }, &app.size, .{});
//!     _ = try g.entryRow(@src(), "Name", gpa, &app.name, .{});
//!     _ = try g.spinRow(@src(), "Tab width", &app.tab_width, .{ .min = 1, .max = 16 }, .{});
//!     const advanced = try g.beginExpanderRow(@src(), "Advanced", &app.advanced, 1, .{});
//!     if (advanced.open) _ = try g.switchRow(@src(), "Show hidden files", &app.hidden, .{});
//!     try advanced.end();
//!     if (try g.actionRow(@src(), "Fonts", .{ .end_icon = zui.icons.lucide.chevron_right })) openFonts();
//!     if (try g.buttonRow(@src(), "Reset", .{})) reset();
//!     const height = try g.end(); // what follows goes this far below
//!
//! The group is a title, a description under it, then its rows in one
//! rounded box, a line between rows. Rows are 50 logical pixels high
//! (libadwaita's `min-height`), laid out with `zui.layout`: an optional
//! icon, the title over the subtitle growing into the room, the control
//! at the end. A group's height is its header and its rows
//! (`preferencesGroupContent`, for a layout).
//!
//! A row may hold an icon button before its control (`RowOptions.suffix`,
//! libadwaita's suffix widgets: a Reset): its own Tab stop after the
//! control, a `button` node (inside the row's node where the row is its
//! control), its press `Group.suffixPressed` and never the row's.
//!
//! What takes the click and the focus follows libadwaita:
//! - action, switch, combo, expander and button rows are activatable:
//!   the whole row takes a click, Space or Enter, and the focus; it
//!   fills on hover. A switch row's switch is drawn, not focused
//!   (`AdwSwitchRow` makes its slider unfocusable): the row is the
//!   switch (role `switch`, checked), as is a combo row the combobox
//!   (role `combobox`, its value, `expanded` while its menu is open);
//! - entry and spin rows give the focus to their field: a press on the
//!   title focuses it, as a `<label for>` does;
//! - the title labels the control (`labelled_by`, as
//!   `adw_action_row_set_activatable_widget` relates them) and the
//!   subtitle describes it (`described_by`, and its description);
//! - an expander row is a button, `expandable`, `expanded` while open,
//!   `controls` the group of its sub-rows; they are revealed as an
//!   expander's content is (`expander.zig`'s reveal: clipped, and what
//!   isn't shown yet takes no input nor Tab), built only while open.
//!
//! Spec: https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.PreferencesGroup.html,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.ActionRow.html,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.SwitchRow.html,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.ComboRow.html,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.EntryRow.html,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.SpinRow.html,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.ExpanderRow.html,
//! https://gnome.pages.gitlab.gnome.org/libadwaita/doc/main/class.ButtonRow.html
// ponytail: rows are one height: a title and a subtitle of one line
// each, ellipsized. Wrapping subtitles need a row height from
// `label.content`; add it when a settings page needs long help.
// ponytail: an entry row's title sits beside its field, not inside it
// as `AdwEntryRow`'s floating title; the field takes the row's end half.
// ponytail: an expander row's sub-rows are told by count
// (`beginExpanderRow`'s `rows`), as an expander's content height is;
// one level: no expander row in an expander row.

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const Icon = @import("../icons/icons.zig").Icon;
const lucide = @import("../icons/lucide.zig");
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const Interaction = @import("../core/input.zig").Interaction;
const label = @import("label.zig");
const icon_mod = @import("icon.zig");
const common = @import("common.zig");
const check = @import("check.zig");
const menu = @import("menu.zig");
const text_input = @import("text_input.zig");
const combobox = @import("combobox.zig");
const number = @import("number.zig");
const expander = @import("expander.zig");
const button = @import("button.zig");
const tooltip = @import("tooltip.zig");

/// A row's height, logical pixels: libadwaita's `min-height` for rows.
pub const row_height = 50;

/// How a preferences group is built.
pub const GroupOptions = struct {
    /// Tells apart groups built by the same call (in a loop).
    key: u64 = 0,
    /// `card`: the rows in one rounded box (libadwaita's boxed list);
    /// `flat`: no fill or border round them, only the lines between,
    /// as GNOME Settings' newer pages lay them out (#844).
    style: Style = .card,

    pub const Style = enum { card, flat };
};

/// How a row is built. Fields some kinds don't use say which use them.
pub const RowOptions = struct {
    /// Tells apart rows built by the same call (in a loop).
    key: u64 = 0,
    /// A line under the title, muted and smaller; it describes the
    /// control. Not on button rows.
    subtitle: []const u8 = "",
    /// Drawn before the title (`AdwActionRow`'s icon).
    icon: ?Icon = null,
    /// Shown muted; takes no click, keys or focus.
    disabled: bool = false,
    /// Action rows: the row takes clicks, Space, Enter and the focus.
    /// Off: a row showing something (a version), not a control.
    activatable: bool = true,
    /// Action rows: text at the end, muted ("Inter, 14 px").
    value: []const u8 = "",
    /// Action rows: an icon at the end: `lucide.chevron_right` for a row
    /// leading to a page, `lucide.external_link` for a website.
    end_icon: ?Icon = null,
    /// Button rows: the title in the accent (libadwaita's
    /// `suggested-action`).
    suggested: bool = false,
    /// An icon button at the row's end, before its control (libadwaita's
    /// suffix widgets: a Reset next to a setting). Action, switch, combo,
    /// entry and spin rows. Pressed: `Group.suffixPressed` after the row.
    /// Left out of a row too narrow for it and its control.
    suffix: ?Suffix = null,
};

/// A row's suffix button (`RowOptions.suffix`).
pub const Suffix = struct {
    /// What it shows (`lucide.rotate_ccw` for a Reset).
    icon: Icon,
    /// What it does, for screen readers and its tooltip ("Reset").
    label: []const u8,
    /// Its tooltip, when it should say more than `label` ("Reset to 4").
    tooltip: []const u8 = "",
};

/// What a spin row takes: as a number field's.
pub const Spin = struct {
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    step: f64 = 1,
    /// Digits shown after the point (at most 17).
    decimals: u8 = 0,
};

/// A preferences group being built (`beginPreferencesGroup`): its rows,
/// one call each, then `end`.
/// An expander row `Group.beginExpanderRow` started.
pub const ExpanderRow = struct {
    g: *Group,
    /// Whether its sub-rows show: build them only then.
    open: bool,

    /// Ends the row, open or not.
    pub fn end(r: ExpanderRow) error{OutOfMemory}!void {
        return r.g.endExpanderRow();
    }
};

pub const Group = struct {
    f: *Ui.Frame,
    id: Id,
    rect: Rect,
    /// The box's top (pixels): the first row's.
    top: f32,
    /// Where the next row goes (pixels).
    y: f32,
    /// Rows built so far, sub-rows included.
    rows: usize = 0,
    /// The id of the row built last (`Frame.focus`: back on the row a
    /// page was opened from).
    last: Id = .none,
    /// The group's node, and the box's command (drawn under the rows,
    /// sized by `end`).
    node: usize,
    box: usize,
    /// `GroupOptions.style` `flat`: no box (#844).
    flat: bool = false,
    /// The last row's hover fill, rounded at the bottom by `end`.
    last_fill: ?usize = null,
    /// Between `beginExpanderRow` and its `end`.
    in_expander: bool = false,
    /// The last row's suffix button was pressed this frame.
    suffix_pressed: bool = false,
    /// The open expander row's sub-rows, being revealed.
    sub: ?Sub = null,

    const Sub = struct { reveal: expander.Reveal, content: Rect, shown: f32 };

    /// Whether the suffix button (`RowOptions.suffix`) of the row built
    /// last was pressed this frame: a click, or Space or Enter on it. A
    /// press on it doesn't act on the row.
    pub fn suffixPressed(g: *const Group) bool {
        return g.suffix_pressed;
    }

    /// A row of `title` (and `opts.subtitle`, `opts.icon`); with
    /// `opts.activatable` (the default) the whole row is a button,
    /// true in the frame it's clicked or Space or Enter is pressed on
    /// it. `opts.value` and `opts.end_icon` go at its end.
    pub fn actionRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, opts: RowOptions) !bool {
        const f = g.f;
        const id = f.id(src, opts.key);
        const s = f.scale;
        const arrow: f32 = if (opts.end_icon != null) @round(icon_size * s) else 0;
        const gap: f32 = if (opts.end_icon != null and opts.value.len > 0) @round(f.theme.spacing.sm * s) else 0;
        const value_w = if (opts.value.len > 0 and f.faces.len > 0) @ceil(measure.width(f.faces, opts.value, f.theme.text_sizes.body * s)) else 0;
        const end_w = @min(value_w + gap + arrow, @round(g.rect.w / 2));
        const p = try g.row(id, title, opts, opts.activatable, end_w, common.controlHeight(f));
        const takes = opts.activatable and !opts.disabled;
        const c = f.theme.colors;
        if (opts.value.len > 0) {
            const vr: Rect = .{ .x = p.end.x, .y = p.end.y, .w = @max(0, p.end.w - arrow - gap), .h = p.end.h };
            if (!opts.activatable) try f.describe(.{ .role = .label, .label = opts.value, .bounds = vr });
            try label.draw(f, vr, opts.value, .{ .color = c.text_muted, .@"align" = .end });
        }
        if (opts.end_icon) |ic| try icon_mod.icon(f, .{ .x = p.end.x + p.end.w - arrow, .y = p.end.y, .w = arrow, .h = p.end.h }, ic, .{ .size = icon_size, .color = c.text_muted });
        if (opts.activatable) {
            try g.rowNode(id, p, .{ .id = id, .role = .button, .label = title, .bounds = p.rect, .disabled = opts.disabled }, opts);
        } else try g.suffixButton(id, p, opts);
        return takes and common.activated(f, id, p.i);
    }

    /// A row with a switch at its end showing `on.*`: a click anywhere
    /// on the row, or Space or Enter on it, flips `on`; true when it did.
    pub fn switchRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, on: *bool, opts: RowOptions) !bool {
        const f = g.f;
        const id = f.id(src, opts.key);
        const size = check.switchSize(f);
        const p = try g.row(id, title, opts, true, size[0], size[1]);
        const changed = !opts.disabled and common.activated(f, id, p.i);
        if (changed) on.* = !on.*;
        try g.rowNode(id, p, .{ .id = id, .role = .@"switch", .label = title, .bounds = p.rect, .disabled = opts.disabled, .checked = on.* }, opts);
        // A row too narrow for the switch (its end gave way, `row`)
        // draws none: the row is still the switch, read and pressed.
        if (p.end.w >= size[0]) try check.switchFace(f, id, p.end, on.*, p.i.hovered, opts.disabled);
        return changed;
    }

    /// A row showing `options[selected.*]` at its end; a click on the
    /// row, or Space, Enter or Down on it, opens the options in a menu.
    /// Choosing one sets `selected`; true when that changed it.
    pub fn comboRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, options: []const []const u8, selected: *usize, opts: RowOptions) !bool {
        const f = g.f;
        const id = f.id(src, opts.key);
        const st = try f.state(ComboState, id);
        if (selected.* >= options.len) selected.* = 0;
        const s = f.scale;
        const arrow = @round(icon_size * s);
        const gap = @round(f.theme.spacing.sm * s);
        var widest: f32 = 0;
        if (f.faces.len > 0) for (options) |o| {
            widest = @max(widest, @ceil(measure.width(f.faces, o, f.theme.text_sizes.body * s)));
        };
        const p = try g.row(id, title, opts, true, @min(widest + gap + arrow, @round(g.rect.w / 2)), common.controlHeight(f));
        if (opts.disabled) {
            st.open = false;
        } else if (common.activated(f, id, p.i) or common.keyPressed(f, id, p.i, &.{.down}, false)) {
            // A click toggles it (the open menu leaves its anchor's
            // clicks alone); a key opens it.
            st.open = !st.open or !p.i.clicked;
        }
        const node = f.semantics.nodes.items.len;
        try g.rowNode(id, p, .{ .id = id, .role = .combobox, .label = title, .bounds = p.rect, .disabled = opts.disabled, .has_popup = true }, opts);
        var changed = false;
        // Under the row, as wide: a press anywhere on the row is the
        // menu's anchor's, not outside it.
        if (options.len > 0) if (try menu.optionsMenu(f, id, p.rect, &st.open, options, selected.*, title)) |k| {
            changed = k != selected.*;
            selected.* = k;
        };
        // Told after the menu had its say: the value chosen, closed, the
        // focus given back.
        const n = &f.semantics.nodes.items[node];
        n.value = if (options.len > 0) try f.arena.dupe(u8, options[selected.*]) else "";
        n.state.expanded = st.open;
        if (f.input) |in| n.state.focused = in.focused == id;
        const c = f.theme.colors;
        if (options.len > 0) try label.draw(f, .{ .x = p.end.x, .y = p.end.y, .w = @max(0, p.end.w - arrow - gap), .h = p.end.h }, options[selected.*], .{ .color = if (opts.disabled) c.text_muted else c.text, .@"align" = .end });
        try icon_mod.icon(f, .{ .x = p.end.x + p.end.w - arrow, .y = p.end.y, .w = arrow, .h = p.end.h }, lucide.chevron_down, .{ .size = icon_size, .color = c.text_muted });
        return changed;
    }

    /// A row with a text field editing `text` (grown with `gpa`) in its
    /// end half; a press on the title focuses the field. What the field
    /// did this frame.
    pub fn entryRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, gpa: std.mem.Allocator, text: *std.ArrayList(u8), opts: RowOptions) !text_input.Result {
        const f = g.f;
        const id = f.id(src, opts.key);
        const p = try g.row(id, title, opts, false, fieldWidth(g), common.controlHeight(f));
        const node = f.semantics.nodes.items.len;
        const regions = if (f.input) |in| in.next.items.len else 0;
        try f.pushId(id);
        // Too narrow to show a line of text: shown, not typed into.
        const r = text_input.textInput(f, @src(), p.end, gpa, text, .{ .label = title, .disabled = opts.disabled or p.end.w < common.controlHeight(f) });
        f.popId();
        const res = try r;
        try g.ownControl(p, node, regions, opts);
        try g.suffixButton(id, p, opts);
        return res;
    }

    /// A row with a combobox (#751) editing `text` (grown with `gpa`) in
    /// its end half: typing filters `options` (fuzzy, best first), the
    /// list a popup under the field drawing only the rows that show;
    /// `combo` its options (`allow_custom`, `placeholder`, `rows`). A
    /// press on the title focuses the field, which the title labels.
    pub fn comboboxRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, gpa: std.mem.Allocator, text: *std.ArrayList(u8), options: []const []const u8, opts: RowOptions, combo: combobox.Options) !combobox.Result {
        const f = g.f;
        const id = f.id(src, opts.key);
        const p = try g.row(id, title, opts, false, fieldWidth(g), common.controlHeight(f));
        const node = f.semantics.nodes.items.len;
        const regions = if (f.input) |in| in.next.items.len else 0;
        var o = combo;
        if (o.label.len == 0) o.label = title;
        o.disabled = o.disabled or opts.disabled or p.end.w < common.controlHeight(f);
        try f.pushId(id);
        const r = combobox.combobox(f, @src(), p.end, gpa, text, options, o);
        f.popId();
        const res = try r;
        try g.ownControl(p, node, regions, opts);
        try g.suffixButton(id, p, opts);
        return res;
    }

    /// A row with a number field holding `value.*` (`Spin`: its range
    /// and step) at its end; a press on the title focuses it. True when
    /// the field changed the value.
    pub fn spinRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, value: *f64, spin: Spin, opts: RowOptions) !bool {
        const f = g.f;
        const id = f.id(src, opts.key);
        const p = try g.row(id, title, opts, false, @min(@round(spin_width * f.scale), fieldWidth(g)), common.controlHeight(f));
        const node = f.semantics.nodes.items.len;
        const regions = if (f.input) |in| in.next.items.len else 0;
        try f.pushId(id);
        const r = number.numberField(f, @src(), p.end, value, .{ .label = title, .disabled = opts.disabled or p.end.w < common.controlHeight(f), .min = spin.min, .max = spin.max, .step = spin.step, .decimals = spin.decimals });
        f.popId();
        const changed = try r;
        try g.ownControl(p, node, regions, opts);
        try g.suffixButton(id, p, opts);
        return changed;
    }

    /// A row of a centered title (and `opts.icon` before it), a button:
    /// true in the frame it's clicked or Space or Enter is pressed on it.
    pub fn buttonRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, opts: RowOptions) !bool {
        const f = g.f;
        const id = f.id(src, opts.key);
        var bare = opts;
        bare.icon = null;
        bare.subtitle = "";
        bare.suffix = null; // not a row with one
        const p = try g.row(id, "", bare, true, 0, 0);
        try f.describe(.{ .id = id, .role = .button, .label = title, .bounds = p.rect, .disabled = opts.disabled });
        const c = f.theme.colors;
        const color = if (opts.disabled) c.text_muted else if (opts.suggested) c.accent else c.text;
        const s = f.scale;
        const ic: f32 = if (opts.icon != null) @round(icon_size * s) else 0;
        const gap: f32 = if (opts.icon != null) @round(f.theme.spacing.sm * s) else 0;
        const tw = if (f.faces.len > 0) @min(@ceil(measure.width(f.faces, title, f.theme.text_sizes.body * s)), @max(0, p.rect.w - ic - gap)) else 0;
        const x = @round(p.rect.x + (p.rect.w - ic - gap - tw) / 2);
        if (opts.icon) |i| try icon_mod.icon(f, .{ .x = x, .y = p.rect.y, .w = ic, .h = p.rect.h }, i, .{ .size = icon_size, .color = color });
        try label.draw(f, .{ .x = x + ic + gap, .y = p.rect.y, .w = tw, .h = p.rect.h }, title, .{ .color = color });
        return !opts.disabled and common.activated(f, id, p.i);
    }

    /// A row that shows or hides `rows` sub-rows under it while
    /// `open.*` (flipped by a click, Space or Enter). Its `open` says
    /// whether to build them: the row calls until its `end` are its
    /// sub-rows. Call `end` either way.
    pub fn beginExpanderRow(g: *Group, comptime src: std.builtin.SourceLocation, title: []const u8, open: *bool, rows: usize, opts: RowOptions) !ExpanderRow {
        std.debug.assert(!g.in_expander); // one level of sub-rows
        g.in_expander = true;
        const f = g.f;
        const id = f.id(src, opts.key);
        const arrow = @round(icon_size * f.scale);
        var no_suffix = opts; // not a row with one
        no_suffix.suffix = null;
        const p = try g.row(id, title, no_suffix, true, arrow, arrow);
        if (!opts.disabled and common.activated(f, id, p.i)) open.* = !open.*;
        const region = Id.of(id, @src(), 0);
        try g.rowNode(id, p, .{ .id = id, .role = .button, .label = title, .bounds = p.rect, .disabled = opts.disabled, .expandable = true, .expanded = open.*, .controls = if (open.*) region else .none }, no_suffix);
        // How far open: the sub-rows' reveal and the chevron's turn.
        const t = try common.glide(f, .of(id, @src(), 1), if (open.*) 1 else 0);
        try common.chevron(f, p.end.x + p.end.w / 2, p.end.y + p.end.h / 2, t, f.theme.colors.text_muted);
        if (!open.*) return .{ .g = g, .open = false };
        const full = @round(row_height * f.scale) * @as(f32, @floatFromInt(rows));
        const content: Rect = .{ .x = g.rect.x, .y = g.y, .w = g.rect.w, .h = full };
        try f.beginNode(.{ .id = region, .role = .group, .label = title, .bounds = content, .labelled_by = id });
        const r, const shown = try expander.beginReveal(f, id, content, t);
        g.sub = .{ .reveal = r, .content = content, .shown = shown };
        return .{ .g = g, .open = true };
    }

    fn endExpanderRow(g: *Group) error{OutOfMemory}!void {
        std.debug.assert(g.in_expander); // an end without its begin
        g.in_expander = false;
        const sub = g.sub orelse return;
        g.sub = null;
        try sub.reveal.end();
        g.f.endNode();
        // As far as it shows; the last row's fill rounds only when the
        // last row shows whole.
        g.y = sub.content.y + sub.shown;
        if (sub.shown < sub.content.h) g.last_fill = null;
    }

    /// Ends the group: draws its box; returns its height (pixels).
    pub fn end(g: *Group) error{OutOfMemory}!f32 {
        std.debug.assert(!g.in_expander); // a beginExpanderRow without its end
        const f = g.f;
        const c = f.theme.colors;
        const radius = f.theme.radii.lg * f.scale;
        if (g.rows > 0 and !g.flat) {
            const box: Rect = .{ .x = g.rect.x, .y = g.top, .w = g.rect.w, .h = g.y - g.top };
            f.list.commands.items[g.box] = .{ .rect = .{ .bounds = box, .color = c.surface, .radius = .all(radius) } };
            if (g.last_fill) |k| {
                f.list.commands.items[k].rect.radius.bottom_left = radius;
                f.list.commands.items[k].rect.radius.bottom_right = radius;
            }
            try f.draw(.{ .border = .{ .bounds = box, .color = c.border, .width = edge(f), .radius = .all(radius) } });
        }
        f.semantics.nodes.items[g.node].bounds.h = g.y - g.rect.y;
        f.popId();
        f.endNode();
        return g.y - g.rect.y;
    }

    /// A row's frame: its place, input (`activatable`), hover fill, the
    /// line above it, focus ring, icon, title and subtitle (their nodes
    /// too), and the room for its control at the end (`end_w` ×
    /// `end_h` pixels; 0 wide for none), laid out with `zui.layout`.
    fn row(g: *Group, id: Id, title: []const u8, opts: RowOptions, activatable: bool, end_w: f32, end_h: f32) error{OutOfMemory}!Parts {
        const f = g.f;
        const s = f.scale;
        const c = f.theme.colors;
        const rect: Rect = .{ .x = g.rect.x, .y = g.y, .w = g.rect.w, .h = @round(row_height * s) };
        const first = g.rows == 0;
        g.last = id;
        g.y += rect.h;
        g.rows += 1;
        g.last_fill = null;
        g.suffix_pressed = false;
        const takes = activatable and !opts.disabled;
        const i: Interaction = if (takes) try f.interact(id, rect, .{ .click = true, .focus = true }) else .{};
        if (takes) {
            const hover = try common.transition(f, .of(id, @src(), 0), i.hovered or i.active);
            if (hover > 0) {
                const r = f.theme.radii.lg * s;
                g.last_fill = f.list.commands.items.len;
                try f.draw(.{ .rect = .{ .bounds = rect, .color = c.control_hover.fade(hover), .radius = if (first and !g.flat) .{ .top_left = r, .top_right = r } else .{} } });
            }
        }
        if (!first) try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = edge(f) }, .color = c.border } });
        if (i.focused) {
            const w = @round(2 * s);
            try common.focusRing(f, .{ .x = rect.x + 2 * w, .y = rect.y + 2 * w, .w = @max(0, rect.w - 4 * w), .h = @max(0, rect.h - 4 * w) }, f.theme.radii.md * s);
        }

        const pad = @round(f.theme.spacing.lg * s);
        const icon_px = @round(icon_size * s);
        var l: layout.Layout = .init(f.arena);
        const root = try l.node(.none, .{ .width = .fixed(rect.w), .height = .fixed(rect.h), .padding = .xy(pad, 0), .gap = pad, .cross_align = .center });
        const prefix: layout.Node = if (opts.icon != null) try l.node(root, .{ .width = .fixed(icon_px), .height = .fixed(icon_px) }) else .none;
        const labels = try l.node(root, .{ .dir = .column, .width = .{ .kind = .grow, .min = 0 } });
        const title_n = try l.node(labels, .{ .width = .grow, .height = .fixed(lineHeight(f, f.theme.text_sizes.body)) });
        const sub_n: layout.Node = if (opts.subtitle.len > 0) try l.node(labels, .{ .width = .grow, .height = .fixed(lineHeight(f, f.theme.text_sizes.caption)) }) else .none;
        const ctl = common.controlHeight(f);
        // The row's parts never pass its right edge: the labels give way
        // first (to 0), then the suffix (left out), then the end (down
        // to nothing).
        const taken = 2 * pad + (if (prefix != .none) icon_px + pad else 0) + pad;
        const suffix_fits = opts.suffix != null and rect.w - taken - (ctl + pad) >= end_w;
        const suffix_n: layout.Node = if (suffix_fits) try l.node(root, .{ .width = .fixed(ctl), .height = .fixed(ctl) }) else .none;
        const end_fit = @max(0, @min(end_w, rect.w - taken - (if (suffix_fits) ctl + pad else 0)));
        const end_n: layout.Node = if (end_w > 0) try l.node(root, .{ .width = .fixed(end_fit), .height = .fixed(end_h) }) else .none;
        l.solve(rect);

        const muted = opts.disabled;
        const p: Parts = .{
            .rect = rect,
            .i = i,
            .end = if (end_n != .none) l.rect(end_n) else .{ .x = rect.x + rect.w, .y = rect.y, .w = 0, .h = rect.h },
            .labels = .{ .x = rect.x, .y = rect.y, .w = if (suffix_n != .none) l.rect(suffix_n).x - rect.x else if (end_n != .none) l.rect(end_n).x - rect.x else rect.w, .h = rect.h },
            .suffix = if (suffix_n != .none) l.rect(suffix_n) else null,
            .title_id = if (title.len > 0) .of(id, @src(), 1) else .none,
            .subtitle_id = if (opts.subtitle.len > 0) .of(id, @src(), 2) else .none,
        };
        if (opts.icon) |ic| try icon_mod.icon(f, l.rect(prefix), ic, .{ .size = icon_size, .color = if (muted) c.text_muted else c.text });
        if (title.len > 0) {
            try f.describe(.{ .id = p.title_id, .role = .label, .label = title, .bounds = l.rect(title_n), .disabled = muted });
            try label.draw(f, l.rect(title_n), title, .{ .color = if (muted) c.text_muted else c.text });
        }
        if (sub_n != .none) {
            try f.describe(.{ .id = p.subtitle_id, .role = .label, .label = opts.subtitle, .bounds = l.rect(sub_n), .disabled = muted });
            try label.draw(f, l.rect(sub_n), opts.subtitle, .{ .size = f.theme.text_sizes.caption, .color = c.text_muted });
        }
        return p;
    }

    /// Describes a row that is its own control (`d`), labelled by its
    /// title and described by its subtitle, its suffix button inside it.
    fn rowNode(g: *Group, id: Id, p: Parts, d: @import("../core/semantics.zig").Description, opts: RowOptions) error{OutOfMemory}!void {
        const f = g.f;
        var with = d;
        with.labelled_by = p.title_id;
        with.described_by = p.subtitle_id;
        if (opts.suffix == null) {
            try f.describe(with);
        } else try f.beginNode(with);
        if (opts.subtitle.len > 0) try f.describeBy(d.id, opts.subtitle);
        if (opts.suffix == null) return;
        defer f.endNode();
        try g.suffixButton(id, p, opts);
    }

    /// The row `id`'s suffix button (`opts.suffix`), built after its
    /// control: the next Tab stop. Sets `suffix_pressed`.
    fn suffixButton(g: *Group, id: Id, p: Parts, opts: RowOptions) error{OutOfMemory}!void {
        const sfx = opts.suffix orelse return;
        const rect = p.suffix orelse return;
        const f = g.f;
        try f.pushId(id);
        defer f.popId();
        g.suffix_pressed = try button.iconButton(f, @src(), rect, sfx.icon, sfx.label, .{ .disabled = opts.disabled });
        // Its state is its own id's: never another type's.
        if (!opts.disabled) tooltip.tooltip(f, @src(), rect, if (sfx.tooltip.len > 0) sfx.tooltip else sfx.label, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StateTypeMismatch => unreachable,
        };
    }

    /// Ties the control a row built (from node `node` and input region
    /// `regions` on: an entry's, a spin's field) to the row's title and
    /// subtitle, and lets a press on the title focus it.
    fn ownControl(g: *Group, p: Parts, node: usize, regions: usize, opts: RowOptions) error{OutOfMemory}!void {
        const f = g.f;
        const nodes = f.semantics.nodes.items;
        if (node >= nodes.len) return;
        const n = &nodes[node];
        n.labelled_by = p.title_id;
        n.described_by = p.subtitle_id;
        if (opts.subtitle.len > 0) n.description = try f.arena.dupe(u8, opts.subtitle);
        // As a `<label for>`, to the control's first focusable region:
        // focus only (no clicks: a field's caret isn't placed from it),
        // not a Tab stop. A disabled control has none.
        const in = f.input orelse return;
        const target: ?Id = for (in.next.items[@min(regions, in.next.items.len)..]) |r| {
            if (r.sense.focus) break r.id;
        } else null;
        if (target) |t| try in.add(.{ .id = t, .rect = p.labels, .sense = .{ .focus = true }, .tab_stop = false });
    }
};

/// A row's pieces (`Group.row`).
const Parts = struct {
    rect: Rect,
    i: Interaction,
    /// Where its control goes.
    end: Rect,
    /// The row before its control: its icon, title and subtitle.
    labels: Rect,
    title_id: Id,
    subtitle_id: Id,
    /// Where the suffix button goes, if the row has one.
    suffix: ?Rect = null,
};

/// Kept per combo row.
const ComboState = struct { open: bool = false };

/// Icons and chevrons in rows, logical pixels.
const icon_size = 16;
/// A spin row's field, logical pixels.
const spin_width = 120;

/// An entry row's field: the row's end half, less its padding (pixels).
fn fieldWidth(g: *const Group) f32 {
    return @max(0, @round(g.rect.w / 2) - @round(g.f.theme.spacing.lg * g.f.scale));
}

/// A line's width: one logical pixel, whole device pixels.
fn edge(f: *const Ui.Frame) f32 {
    return @max(1, @round(f.scale));
}

fn lineHeight(f: *const Ui.Frame, size: f32) f32 {
    if (f.faces.len == 0) return 0;
    return @ceil(measure.lineMetrics(f.faces[0].font, size * f.scale).height);
}

/// The title's and description's lines and the gap under them (pixels).
fn headerHeight(f: *const Ui.Frame, title: []const u8, description: []const u8) struct { f32, f32, f32 } {
    const title_h = if (title.len > 0) lineHeight(f, f.theme.textStyle(.heading).size) else 0;
    const desc_h = if (description.len > 0) lineHeight(f, f.theme.text_sizes.caption) else 0;
    const gap: f32 = if (title.len > 0 or description.len > 0) @round(f.theme.spacing.md * f.scale) else 0;
    return .{ title_h, desc_h, gap };
}

/// A preferences group at `rect`'s top-left, as wide as it: `title` and
/// `description` (either empty for none) over its rows. Its height is
/// what `Group.end` returns. Both strings are borrowed until `end`.
pub fn beginPreferencesGroup(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, title: []const u8, description: []const u8, opts: GroupOptions) error{OutOfMemory}!Group {
    const id = f.id(src, opts.key);
    const title_h, const desc_h, const gap = headerHeight(f, title, description);
    try f.beginNode(.{ .id = id, .role = .group, .label = title, .bounds = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = 0 } });
    const node = f.semantics.nodes.items.len - 1;
    if (description.len > 0) try f.describeBy(id, description);
    const c = f.theme.colors;
    if (title.len > 0) try label.draw(f, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = title_h }, title, .{ .role = .heading });
    if (description.len > 0) try label.draw(f, .{ .x = rect.x, .y = rect.y + title_h, .w = rect.w, .h = desc_h }, description, .{ .role = .caption });
    const top = rect.y + title_h + desc_h + gap;
    // The box goes under the rows; its size is known at `end`.
    const box = f.list.commands.items.len;
    if (opts.style == .card) try f.draw(.{ .rect = .{ .bounds = .{ .x = rect.x, .y = top, .w = 0, .h = 0 }, .color = c.surface } });
    try f.pushId(id);
    return .{ .f = f, .id = id, .rect = rect, .top = top, .y = top, .node = node, .box = box, .flat = opts.style == .flat };
}

/// A group's size for layout (`layout.Content`): its header over `rows`
/// rows (count an open expander row's sub-rows). Valid for the frame.
pub fn preferencesGroupContent(f: *Ui.Frame, title: []const u8, description: []const u8, rows: usize) error{OutOfMemory}!layout.Content {
    const title_h, const desc_h, const gap = headerHeight(f, title, description);
    const h = title_h + desc_h + gap + @round(row_height * f.scale) * @as(f32, @floatFromInt(rows));
    return common.fixedContent(f, 0, h);
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;
const Node = @import("../core/semantics.zig").Node;

/// A group with a row of each kind; what each returned.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    on: bool = false,
    choice: usize = 0,
    text: std.ArrayList(u8) = .empty,
    num: f64 = 4,
    open: bool = false,
    hidden: bool = false,
    switch_disabled: bool = false,
    acted: bool = false,
    switched: bool = false,
    chose: bool = false,
    entry: text_input.Result = .{},
    spun: bool = false,
    sub_switched: bool = false,
    pressed: bool = false,
    top: f32 = 0,
    height: f32 = 0,

    fn deinit(s: *Scene) void {
        s.text.deinit(testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(400, 600, 1);
        try s.build(&s.f);
        try s.f.end(); // the combo row's menu over the rows below it
    }

    fn build(s: *Scene, f: *Ui.Frame) !void {
        var g = try beginPreferencesGroup(f, @src(), .{ .x = 10, .y = 10, .w = 380, .h = 0 }, "Appearance", "How it looks", .{});
        s.top = g.top;
        s.acted = try g.actionRow(@src(), "Fonts", .{ .subtitle = "Inter, 14 px", .end_icon = lucide.chevron_right });
        s.switched = try g.switchRow(@src(), "Dark mode", &s.on, .{ .subtitle = "Follow the desktop", .disabled = s.switch_disabled });
        s.chose = try g.comboRow(@src(), "Size", &.{ "Small", "Medium", "Large" }, &s.choice, .{});
        s.entry = try g.entryRow(@src(), "Name", testing.allocator, &s.text, .{});
        s.spun = try g.spinRow(@src(), "Tab width", &s.num, .{ .min = 1, .max = 16 }, .{});
        s.sub_switched = false;
        const advanced = try g.beginExpanderRow(@src(), "Advanced", &s.open, 1, .{ .subtitle = "Rarely changed" });
        if (advanced.open) s.sub_switched = try g.switchRow(@src(), "Hidden files", &s.hidden, .{});
        try advanced.end();
        s.pressed = try g.buttonRow(@src(), "Reset", .{});
        s.height = try g.end();
    }

    /// The middle of row `k` (0: the action row), counted while the
    /// expander row is closed (or for rows above it).
    fn rowY(s: *const Scene, k: usize) f32 {
        return s.top + (@as(f32, @floatFromInt(k)) + 0.5) * row_height;
    }

    fn node(s: *const Scene, label_: []const u8, role: @import("../core/semantics.zig").Role) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label_)) return n;
        return null;
    }

    fn focused(s: *const Scene) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) return n;
        return null;
    }
};

fn labelNode(f: *const Ui.Frame, id: Id) ?Node {
    for (f.semantics.nodes.items) |n| if (n.id == id and id != .none) return n;
    return null;
}

test "#429: a group stacks its rows, 50 px each, in a box under its title and description" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    const g = s.node("Appearance", .group).?;
    try testing.expectEqualStrings("How it looks", g.description);
    try testing.expect(s.top > 10 + 20); // two lines of header
    // Seven rows: the expander's sub-row isn't built while closed.
    try testing.expectEqual(s.top - 10 + 7 * row_height, s.height);
    try testing.expectEqual(s.height, g.bounds.h);
    try testing.expectEqual(null, s.node("Hidden files", .@"switch"));
    // The box: a rounded rect of the surface color and its border.
    var boxed = false;
    for (s.f.list.commands.items) |c| if (c == .border and c.border.bounds.y == s.top and c.border.bounds.h == 7 * row_height) {
        boxed = c.border.radius.top_left > 0;
    };
    try testing.expect(boxed);
    // Its height for a layout, ahead of building it.
    const content = try preferencesGroupContent(&s.f, "Appearance", "How it looks", 7);
    try testing.expectEqual(s.height, content.height(content.ctx, 380));
}

test "#429: a click anywhere on a switch row flips it, Space and Enter too; a switch labelled by its title, described by its subtitle" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 40, s.rowY(1)); // on the title, not the switch
    try s.frame();
    try testing.expect(s.on and s.switched);
    const n = s.node("Dark mode", .@"switch").?;
    try testing.expect(n.state.checked and n.state.focused);
    try testing.expectEqualStrings("Follow the desktop", n.description);
    try testing.expectEqualStrings("Dark mode", labelNode(&s.f, n.labelled_by).?.label);
    try testing.expectEqualStrings("Follow the desktop", labelNode(&s.f, n.described_by).?.label);
    try testing.expectEqual(s.rowY(1) - row_height / 2, n.bounds.y);
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try testing.expect(!s.on and s.switched);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expect(s.on);
    try s.frame();
    try testing.expect(!s.switched);
}

test "#429: an action row is a button: a click or Enter activates it, and it fills under the pointer" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 300, s.rowY(0));
    try s.frame();
    try testing.expect(s.acted);
    const n = s.node("Fonts", .button).?;
    try testing.expectEqualStrings("Inter, 14 px", n.description);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expect(s.acted);
    s.t.ui.clock_ms += 500;
    try s.frame();
    var filled = false;
    for (s.f.list.commands.items) |c| if (c == .rect and c.rect.bounds.y == s.top and c.rect.bounds.h == row_height) {
        filled = std.meta.eql(c.rect.color, s.f.theme.colors.control_hover);
    };
    try testing.expect(filled);
}

test "#429: an action row that isn't activatable takes nothing and is no button" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var acted = false;
    for (0..2) |_| {
        var f = try t.frame(300, 200, 1);
        var g = try beginPreferencesGroup(&f, @src(), .{ .x = 0, .y = 0, .w = 300, .h = 0 }, "", "", .{});
        acted = try g.actionRow(@src(), "Version", .{ .activatable = false, .value = "1.2" });
        _ = try g.end();
        t_ui.click(&t.ui, 100, 25);
        try testing.expect(!acted);
        for (f.semantics.nodes.items) |n| try testing.expect(n.role != .button);
    }
}

test "#429: a combo row opens its options from anywhere on the row; choosing one sets it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 40, s.rowY(2));
    try s.frame();
    var n = s.node("Size", .combobox).?;
    try testing.expect(n.state.expanded);
    try testing.expectEqualStrings("Small", n.value);
    const large = s.node("Large", .menuitem).?;
    t_ui.click(&s.t.ui, large.bounds.x + 5, large.bounds.y + large.bounds.h / 2);
    try s.frame();
    try testing.expect(s.chose);
    try testing.expectEqual(2, s.choice);
    n = s.node("Size", .combobox).?;
    try testing.expect(!n.state.expanded);
    try testing.expectEqualStrings("Large", n.value);
    // Back on the row; Down opens it again.
    try testing.expect(n.state.focused);
    t_ui.key(&s.t.ui, .down);
    try s.frame();
    try testing.expect(s.node("Size", .combobox).?.state.expanded);
}

test "#429: an entry row's field takes the typing; a press on its title focuses it; the title labels it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 30, s.rowY(3));
    try s.frame();
    t_ui.typeText(&s.t.ui, "Ada");
    try s.frame();
    try testing.expectEqualStrings("Ada", s.text.items);
    try testing.expect(s.entry.changed);
    const n = s.node("Name", .text_input).?;
    try testing.expect(n.state.focused);
    try testing.expectEqualStrings("Name", labelNode(&s.f, n.labelled_by).?.label);
}

test "#429: a spin row's field steps with Up; a press on its title focuses it; the title labels it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 30, s.rowY(4));
    try s.frame();
    t_ui.key(&s.t.ui, .up);
    try s.frame();
    try testing.expectEqual(5, s.num);
    try testing.expect(s.spun);
    const n = s.node("Tab width", .spinbutton).?;
    try testing.expectEqualStrings("Tab width", labelNode(&s.f, n.labelled_by).?.label);
}

test "#429: a button row is a button with its title centered; a click activates it" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 380, s.rowY(6));
    try s.frame();
    try testing.expect(s.pressed);
    try testing.expect(s.node("Reset", .button) != null);
}

test "#429: Tab goes row by row: the activatable rows, and the fields of the entry and spin rows (a spin's: its text field)" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    for ([_]struct { []const u8, @import("../core/semantics.zig").Role }{
        .{ "Fonts", .button },    .{ "Dark mode", .@"switch" },  .{ "Size", .combobox },
        .{ "Name", .text_input }, .{ "Tab width", .text_input }, .{ "Advanced", .button },
        .{ "Reset", .button },
    }) |want| {
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
        const n = s.focused().?;
        try testing.expectEqualStrings(want[0], n.label);
        try testing.expectEqual(want[1], n.role);
    }
}

test "#429: an expander row reveals its sub-rows; it controls them; while closed or not shown yet they take no Tab" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    var n = s.node("Advanced", .button).?;
    try testing.expect(n.state.expandable and !n.state.expanded);
    t_ui.click(&s.t.ui, 40, s.rowY(5));
    try s.frame();
    try testing.expect(s.open);
    n = s.node("Advanced", .button).?;
    try testing.expect(n.state.expanded);
    const sub = labelNode(&s.f, n.controls).?;
    try testing.expectEqual(.group, sub.role);
    try testing.expect(s.node("Hidden files", .@"switch") != null);
    // Its first frame shows none of it: Tab from the header passes it.
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expectEqualStrings("Reset", s.focused().?.label);
    try testing.expectEqual(s.top - 10 + 7 * row_height + @round(row_height * @import("../core/animate.zig").transition.tween.ease.at(0)), s.height);
    // Shown, it is a stop, a row like the others.
    s.t.ui.clock_ms += 500;
    try s.frame();
    try testing.expectEqual(s.top - 10 + 8 * row_height, s.height);
    t_ui.keyWith(&s.t.ui, .tab, .{ .shift = true });
    try s.frame();
    try testing.expectEqualStrings("Hidden files", s.focused().?.label);
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try testing.expect(s.hidden and s.sub_switched);
    // Closed: gone.
    t_ui.click(&s.t.ui, 40, s.rowY(5));
    try s.frame();
    try testing.expectEqual(null, s.node("Hidden files", .@"switch"));
    try testing.expectEqual(s.top - 10 + 7 * row_height, s.height);
}

test "#429: two rows activated in one frame both act, each by its own event" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.key(&s.t.ui, .tab); // the action row
    try s.frame();
    t_ui.key(&s.t.ui, .tab); // the switch row
    try s.frame();
    // Space goes to the switch row, focused when it came; the click
    // after it to the action row.
    t_ui.key(&s.t.ui, .space);
    t_ui.click(&s.t.ui, 300, s.rowY(0));
    try s.frame();
    try testing.expect(s.on and s.switched);
    try testing.expect(s.acted);
    try testing.expect(s.node("Fonts", .button).?.state.focused);
}

test "#429: a row whose control is disabled takes no click, no keys and no Tab, and says so" {
    var s: Scene = .{};
    try s.t.init();
    defer s.deinit();
    s.switch_disabled = true;
    try s.frame();
    t_ui.click(&s.t.ui, 40, s.rowY(1));
    try s.frame();
    try testing.expect(!s.on and !s.switched);
    const n = s.node("Dark mode", .@"switch").?;
    try testing.expect(n.state.disabled and !n.state.focused);
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try testing.expectEqualStrings("Size", s.focused().?.label);
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try testing.expect(!s.on);
}

test "#429: out of memory building a group as its expander row opens comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var s: Scene = .{};
            defer s.text.deinit(testing.allocator);
            for (0..3) |k| {
                ui.clock_ms = @intCast(k * 60);
                if (k == 1) s.open = true;
                var f = try ui.begin(400, 600, 1);
                try s.build(&f);
                try f.end();
            }
        }
    }.run, .{});
}

/// Rows of each kind with a Reset suffix (#638).
const Suffixed = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    on: bool = false,
    num: f64 = 4,
    choice: usize = 0,
    text: std.ArrayList(u8) = .empty,
    /// Row (0 action, 1 switch, 2 combo, 3 entry, 4 spin): its control
    /// acted, its suffix pressed.
    acted: [5]bool = @splat(false),
    reset: [5]bool = @splat(false),
    top: f32 = 0,

    const reset_button: Suffix = .{ .icon = lucide.rotate_ccw, .label = "Reset", .tooltip = "Reset to the default" };

    fn deinit(s: *Suffixed) void {
        s.text.deinit(testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *Suffixed) !void {
        s.f = try s.t.frame(400, 600, 1);
        var g = try beginPreferencesGroup(&s.f, @src(), .{ .x = 10, .y = 10, .w = 380, .h = 0 }, "", "", .{});
        s.top = g.top;
        s.acted[0] = try g.actionRow(@src(), "Fonts", .{ .suffix = reset_button, .value = "Inter" });
        s.reset[0] = g.suffixPressed();
        s.acted[1] = try g.switchRow(@src(), "Dark mode", &s.on, .{ .suffix = reset_button });
        s.reset[1] = g.suffixPressed();
        s.acted[2] = try g.comboRow(@src(), "Size", &.{ "Small", "Large" }, &s.choice, .{ .suffix = reset_button });
        s.reset[2] = g.suffixPressed();
        s.acted[3] = (try g.entryRow(@src(), "Name", testing.allocator, &s.text, .{ .suffix = reset_button })).changed;
        s.reset[3] = g.suffixPressed();
        s.acted[4] = try g.spinRow(@src(), "Tab width", &s.num, .{ .min = 1, .max = 16 }, .{ .suffix = reset_button });
        s.reset[4] = g.suffixPressed();
        _ = try g.end();
        try s.f.end();
    }

    fn rowY(s: *const Suffixed, k: usize) f32 {
        return s.top + (@as(f32, @floatFromInt(k)) + 0.5) * row_height;
    }

    /// The suffix buttons' nodes, in order.
    fn suffixes(s: *const Suffixed, out: *[5]Node) usize {
        var n: usize = 0;
        for (s.f.semantics.nodes.items) |nd| if (nd.role == .button and std.mem.eql(u8, nd.label, "Reset")) {
            if (n < out.len) out[n] = nd;
            n += 1;
        };
        return n;
    }

    fn focusedLabel(s: *const Suffixed) []const u8 {
        for (s.f.semantics.nodes.items) |n| if (n.state.focused) return n.label;
        return "";
    }
};

test "#638: every row kind with an end takes a suffix: a button node named by its label, before the control, its own press" {
    var s: Suffixed = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    var nodes: [5]Node = undefined;
    try testing.expectEqual(5, s.suffixes(&nodes));
    // Inside the switch row's node (a row that is its control).
    const sw = s.f.semantics.nodes.items[nodes[1].parent.?];
    try testing.expectEqual(.@"switch", sw.role);
    try testing.expectEqualStrings("Dark mode", sw.label);
    // At the end, before the control: the switch's right of it.
    for (s.f.list.commands.items) |c| if (c == .rect and c.rect.bounds.y > s.rowY(1) - row_height / 2 and c.rect.bounds.y < s.rowY(1) and c.rect.radius.top_left > 4) {
        try testing.expect(c.rect.bounds.x > nodes[1].bounds.x + nodes[1].bounds.w);
    };
    try testing.expect(nodes[1].bounds.x + nodes[1].bounds.w <= 10 + 380);
    // A click on it presses it; the row doesn't act.
    t_ui.click(&s.t.ui, nodes[1].bounds.x + 2, nodes[1].bounds.y + 2);
    try s.frame();
    try testing.expect(s.reset[1] and !s.acted[1] and !s.on);
    try testing.expect(!s.reset[0] and !s.reset[2]);
    // The rest of the row still flips the switch.
    t_ui.click(&s.t.ui, 40, s.rowY(1));
    try s.frame();
    try testing.expect(s.on and !s.reset[1]);
    // Each kind: a click on its suffix presses that one alone.
    for ([_]usize{ 0, 2, 3, 4 }) |k| {
        t_ui.click(&s.t.ui, nodes[k].bounds.x + 2, nodes[k].bounds.y + 2);
        try s.frame();
        for (0..5) |j| try testing.expectEqual(j == k, s.reset[j]);
        try testing.expect(!s.acted[k]);
        t_ui.key(&s.t.ui, .escape); // a combo's menu stays shut anyway
        try s.frame();
    }
}

test "#638: a suffix is its own Tab stop after the row's control; Space and Enter press it" {
    var s: Suffixed = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    const want = [_][]const u8{ "Fonts", "Reset", "Dark mode", "Reset", "Size", "Reset", "Name", "Reset", "Tab width", "Reset" };
    for (want) |w| {
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
        try testing.expectEqualStrings(w, s.focusedLabel());
    }
    try testing.expect(!s.reset[4]);
    t_ui.key(&s.t.ui, .space);
    try s.frame();
    try testing.expect(s.reset[4] and !s.acted[4]);
    try testing.expectEqual(4, s.num);
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expect(s.reset[4]);
    // Its tooltip says more than its name.
    var nodes: [5]Node = undefined;
    _ = s.suffixes(&nodes);
    try testing.expectEqualStrings("Reset to the default", nodes[4].description);
}

test "review of #658: rows keep their error set: a builder returning only OutOfMemory builds them" {
    const Build = struct {
        fn rows(g: *Group, on: *bool, open: *bool) error{OutOfMemory}!void {
            _ = try g.actionRow(@src(), "Fonts", .{ .suffix = .{ .icon = lucide.rotate_ccw, .label = "Reset" } });
            _ = try g.switchRow(@src(), "Dark mode", on, .{ .suffix = .{ .icon = lucide.rotate_ccw, .label = "Reset" } });
            try (try g.beginExpanderRow(@src(), "Advanced", open, 0, .{})).end();
        }
    };
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    var g = try beginPreferencesGroup(&f, @src(), .{ .x = 0, .y = 0, .w = 380, .h = 0 }, "", "", .{});
    var on = false;
    var open = false;
    try Build.rows(&g, &on, &open);
    _ = try g.end();
    try f.end();
}

test "review of #658 on main: an expander or button row given a suffix keeps no room for it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const sfx: Suffix = .{ .icon = lucide.rotate_ccw, .label = "Reset" };
    var widths: [2]f32 = undefined;
    for ([_]?Suffix{ null, sfx }, 0..) |with, k| {
        var f = try t.frame(400, 300, 1);
        var g = try beginPreferencesGroup(&f, @src(), .{ .x = 0, .y = 0, .w = 380, .h = 0 }, "", "", .{});
        var open = false;
        try (try g.beginExpanderRow(@src(), "A long title for an expander row here", &open, 0, .{ .suffix = with })).end();
        _ = try g.end();
        for (f.semantics.nodes.items) |n| if (n.role == .label and std.mem.startsWith(u8, n.label, "A long")) {
            widths[k] = n.bounds.w;
        };
        try f.end();
    }
    try testing.expectEqual(widths[0], widths[1]);
}

test "review of #658 on main: a narrow action row with a value and a suffix stays inside the row" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    var g = try beginPreferencesGroup(&f, @src(), .{ .x = 0, .y = 0, .w = 100, .h = 0 }, "", "", .{});
    _ = try g.actionRow(@src(), "Font", .{ .value = "A very long value indeed", .activatable = false, .suffix = .{ .icon = lucide.rotate_ccw, .label = "Reset" } });
    _ = try g.end();
    var seen: usize = 0;
    for (f.semantics.nodes.items) |n| if (std.mem.eql(u8, n.label, "Reset") or std.mem.eql(u8, n.label, "A very long value indeed")) {
        try testing.expect(n.bounds.x >= 0 and n.bounds.x + n.bounds.w <= 100);
        seen += 1;
    };
    // The value is there; the suffix, left out (#664), or inside too.
    try testing.expect(seen >= 1);
    try f.end();
}

test "review of #664: a switch row too narrow for its switch draws none, rather than a knob outside its track" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    for ([_]f32{ 380, 44 }) |w| {
        var f = try t.frame(400, 300, 1);
        var g = try beginPreferencesGroup(&f, @src(), .{ .x = 0, .y = 0, .w = w, .h = 0 }, "", "", .{});
        var on = false;
        _ = try g.switchRow(@src(), "Wrap", &on, .{});
        _ = try g.end();
        const size = check.switchSize(&f);
        var tracks: usize = 0;
        for (f.list.commands.items) |c| if (c == .rect and std.meta.eql(c.rect.color, f.theme.colors.control)) {
            try testing.expect(c.rect.bounds.w >= size[0]);
            tracks += 1;
        };
        try testing.expectEqual(@as(usize, if (w == 380) 1 else 0), tracks);
        try f.end();
    }
}

test "review of #664: on a narrow row the suffix gives way before the field; a field too narrow to show its text takes no typing" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const sfx: Suffix = .{ .icon = lucide.rotate_ccw, .label = "Reset" };
    for ([_]f32{ 400, 120, 60 }) |w| {
        var f = try t.frame(400, 300, 1);
        var g = try beginPreferencesGroup(&f, @src(), .{ .x = 0, .y = 0, .w = w, .h = 0 }, "", "", .{});
        _ = try g.entryRow(@src(), "Name", testing.allocator, &text, .{ .suffix = sfx });
        _ = try g.end();
        var reset = false;
        var field: ?@import("../core/semantics.zig").Node = null;
        for (f.semantics.nodes.items) |n| {
            if (std.mem.eql(u8, n.label, "Reset")) reset = true;
            if (n.role == .text_input) field = n;
        }
        const fld = field.?;
        // The field keeps the width it asks for (the row's end half)
        // while the row has it; the suffix goes first.
        try testing.expectEqual(w == 400, reset);
        if (w == 120) try testing.expectEqual(fieldWidth(&g), fld.bounds.w);
        // Squeezed below a line of text: shown, read, but not typed into.
        try testing.expectEqual(w == 60, fld.state.disabled);
        try f.end();
    }
}

test "golden: a preferences group with a row of each kind, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "preferences_dark", "preferences_light", "preferences_high_contrast" }, 0..) |name, k| {
        t.ui.theme = themes[k];
        var on = true;
        var choice: usize = 1;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        try text.appendSlice(testing.allocator, "Ada");
        var num: f64 = 4;
        var open = true;
        var hidden = false;
        for (0..2) |frame| {
            if (frame == 1) t_ui.key(&t.ui, .tab); // the action row focused
            var f = try t.frame(360, 520, 1);
            var g = try beginPreferencesGroup(&f, @src(), .{ .x = 12, .y = 12, .w = 336, .h = 0 }, "Editor", "How text is shown", .{});
            _ = try g.actionRow(@src(), "Font", .{ .subtitle = "Inter, 14 px", .icon = lucide.type, .end_icon = lucide.chevron_right });
            _ = try g.switchRow(@src(), "Wrap lines", &on, .{ .subtitle = "At the window's edge" });
            _ = try g.comboRow(@src(), "Theme", &.{ "Light", "Dark", "Follow the desktop" }, &choice, .{});
            _ = try g.entryRow(@src(), "Name", testing.allocator, &text, .{});
            _ = try g.spinRow(@src(), "Tab width", &num, .{ .min = 1, .max = 16 }, .{});
            const advanced = try g.beginExpanderRow(@src(), "Advanced", &open, 1, .{});
            if (advanced.open) _ = try g.switchRow(@src(), "Hidden files", &hidden, .{ .disabled = true });
            try advanced.end();
            _ = try g.actionRow(@src(), "Version", .{ .activatable = false, .value = "1.2.0" });
            _ = try g.buttonRow(@src(), "Reset", .{ .suggested = true });
            _ = try g.end();
            if (frame == 0) continue;
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

/// A group with one combobox row (#751) over `options`.
const ComboboxScene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    text: std.ArrayList(u8) = .empty,
    options: []const []const u8 = &.{ "Fira Code", "Iosevka", "JetBrains Mono", "Source Code Pro", "Ubuntu Mono" },
    custom: bool = false,
    res: @import("combobox.zig").Result = .{},
    top: f32 = 0,

    fn deinit(s: *ComboboxScene) void {
        s.text.deinit(testing.allocator);
        s.t.deinit();
    }

    fn frame(s: *ComboboxScene) !void {
        s.f = try s.t.frame(400, 600, 1);
        var g = try beginPreferencesGroup(&s.f, @src(), .{ .x = 10, .y = 10, .w = 380, .h = 0 }, "Font", "", .{});
        s.top = g.top;
        s.res = try g.comboboxRow(@src(), "Family", testing.allocator, &s.text, s.options, .{ .subtitle = "Set by you" }, .{ .allow_custom = s.custom });
        _ = try g.end();
        try s.f.end();
    }

    fn node(s: *const ComboboxScene, label_: []const u8, role: @import("../core/semantics.zig").Role) ?Node {
        for (s.f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label_)) return n;
        return null;
    }

    fn count(s: *const ComboboxScene, role: @import("../core/semantics.zig").Role) usize {
        var n: usize = 0;
        for (s.f.semantics.nodes.items) |x| n += @intFromBool(x.role == role);
        return n;
    }
};

test "#751: a combobox row: a press on its title focuses the field; typing filters; Enter picks the first match" {
    var s: ComboboxScene = .{};
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 30, s.top + row_height / 2);
    try s.frame();
    t_ui.typeText(&s.t.ui, "mono");
    try s.frame();
    try s.frame();
    // A listbox of the matches.
    try testing.expect(s.node("JetBrains Mono", .list_item) != null);
    try testing.expect(s.node("Iosevka", .list_item) == null);
    t_ui.key(&s.t.ui, .down);
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expectEqual(1, s.res.changes.len);
    try testing.expectEqualStrings(s.options[s.res.changes[0].option.?], s.text.items);
    // The field: a combobox labelled by the row's title, described by its subtitle.
    const n = s.node("Family", .combobox).?;
    try testing.expectEqualStrings("Family", labelNode(&s.f, n.labelled_by).?.label);
    try testing.expectEqualStrings("Set by you", n.description);
}

test "#751: a combobox row with allow_custom picks text naming no option" {
    var s: ComboboxScene = .{ .custom = true };
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 30, s.top + row_height / 2);
    try s.frame();
    t_ui.typeText(&s.t.ui, "Comic Mono");
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    try s.frame();
    try testing.expectEqual(1, s.res.changes.len);
    try testing.expectEqual(null, s.res.changes[0].option);
    try testing.expectEqualStrings("Comic Mono", s.text.items);
}

test "#751: a combobox row over 5,000 options draws only the rows that show" {
    var names: [5000][]const u8 = undefined;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (&names, 0..) |*n, k| n.* = try std.fmt.allocPrint(arena.allocator(), "Family {d}", .{k});
    var s: ComboboxScene = .{ .options = &names };
    try s.t.init();
    defer s.deinit();
    try s.frame();
    t_ui.click(&s.t.ui, 30, s.top + row_height / 2);
    try s.frame();
    t_ui.keyWith(&s.t.ui, .down, .{ .alt = true });
    try s.frame();
    try s.frame();
    const shown = s.count(.list_item);
    try testing.expect(shown > 0 and shown <= 10);
}

test "golden (#751): a combobox row, its list open, dark, light and both high contrasts" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast(), Theme.light.highContrast() };
    inline for (.{ "preferences_combobox_dark", "preferences_combobox_light", "preferences_combobox_dark_high_contrast", "preferences_combobox_light_high_contrast" }, 0..) |name, k| {
        t.ui.theme = themes[k];
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        const options = [_][]const u8{ "Fira Code", "Iosevka", "JetBrains Mono", "Source Code Pro", "Ubuntu Mono" };
        for (0..4) |frame| {
            if (frame == 1) t_ui.click(&t.ui, 30, 12 + 40);
            if (frame == 2) t_ui.typeText(&t.ui, "mo");
            t.ui.clock_ms = @intCast(frame * 1000); // past the popup's fade
            var f = try t.frame(360, 300, 1);
            var g = try beginPreferencesGroup(&f, @src(), .{ .x = 12, .y = 12, .w = 336, .h = 0 }, "Font", "", .{});
            _ = try g.comboboxRow(@src(), "Family", testing.allocator, &text, &options, .{ .subtitle = "Built in" }, .{});
            _ = try g.end();
            if (frame < 3) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "#844: a flat group draws no card: no fill or border round its rows; its lines, hover fill (square) and title stay" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    t.ui.reduced_motion = true;
    var on = false;
    for (0..2) |_| {
        t.ui.addEvent(.{ .pointer_motion = .{ .x = 100, .y = 60 } }); // over the first row
        var f = try t.frame(400, 300, 1);
        var g = try beginPreferencesGroup(&f, @src(), .{ .x = 10, .y = 10, .w = 380, .h = 0 }, "Editor", "", .{ .style = .flat });
        _ = try g.switchRow(@src(), "Word wrap", &on, .{});
        _ = try g.switchRow(@src(), "Line numbers", &on, .{});
        const h = try g.end();
        const top = g.top;
        var borders: usize = 0;
        var surface: usize = 0;
        var lines: usize = 0;
        var rounded_hover = false;
        for (f.list.commands.items) |c| switch (c) {
            .border => |b| if (b.bounds.y == top and b.bounds.w == 380) {
                borders += 1;
            },
            .rect => |r| {
                if (std.meta.eql(r.color, f.theme.colors.surface) and r.bounds.y == top) surface += 1;
                if (r.bounds.h == edge(&f) and r.bounds.w == 380) lines += 1;
                if (r.radius.top_left > 0 and r.bounds.y == top) rounded_hover = true;
            },
            else => {},
        };
        try testing.expectEqual(0, borders);
        try testing.expectEqual(0, surface);
        try testing.expectEqual(1, lines); // between the two rows
        try testing.expect(!rounded_hover);
        try testing.expectEqual(top - 10 + 2 * row_height, h);
        try testing.expect(f.semantics.nodes.items.len > 0 and f.semantics.nodes.items[0].role == .group);
        try f.end();
    }
}
