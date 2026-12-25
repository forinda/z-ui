// SPDX-License-Identifier: MIT

//! Combobox: a text field over a list of options that filters as you
//! type (WAI-ARIA's editable combobox with list autocomplete, GTK 4's
//! `GtkDropDown` with search), and `multiSelect`, its many-choice kind:
//! what is picked shown as chips inside the field.
//!
//!     const r = try zui.widgets.combobox(f, @src(), rect, gpa, &app.country, &countries, .{ .label = "Country" });
//!     const m = try zui.widgets.multiSelect(f, @src(), rect, gpa, &app.tags, &app.tag_query, &tags, .{ .label = "Tags" });
//!     for (m.changes) |c| log(c.kind, c.text);
//!
//! **Keys** (the field keeps the focus throughout): typing filters the
//! options by fuzzy match (`text.fuzzy`), best first, and opens the
//! list; Alt+Down opens it as it is, Down opens it on the first option
//! or moves the active option down, Up up (Page Up and Page Down by a
//! list's worth); Enter picks the active option, else an option the
//! text names (any case), else, with `Options.allow_custom`, the text
//! itself; Escape closes the list, and a second Escape clears the text;
//! Alt+Up closes it; Tab picks nothing and moves on; Home, End, Left and
//! Right stay in the text. A press in the closed field or on its arrow
//! opens the list; a click on an option picks it.
//!
//! **One choice** (`combobox`): the value is the field's text; a pick
//! sets it to the option's and closes the list. Without `allow_custom`,
//! text that names no option is cleared when the focus leaves.
//!
//! **Many** (`multiSelect`): `picked` holds the choices (each its own
//! text, owned with `gpa`), shown as chips that wrap onto more lines
//! inside the field (`multiSelectContent` gives its height for layout);
//! `query` is what is typed to filter. The list stays open after a pick
//! and marks the options picked (checked); picking one again removes
//! it. Each chip's x removes it, and Backspace in the empty field the
//! last. Chips aren't focus stops (Tab and the arrows pass them by), as
//! there's no such widget in WAI-ARIA's patterns or GTK: the keyboard
//! removes a choice in the list or by Backspace, and a screen reader
//! sees each chip's x as a "Remove …" button it can press.
//!
//! **Screen readers.** The field is a `combobox` node (typed in: it has
//! a caret, so AT-SPI gives it editable text), the widget's first node
//! (a multi-select's chips' x buttons come after it), with `has_popup`,
//! `expanded` while the list shows, `controls` naming the list, a
//! `list` of `list_item`s each labelled with its option (`checked` in a
//! multi-select). AT-SPI has no active descendant: the active option is
//! `selected` and takes the `focused` state from the field, as Firefox
//! and Chromium report `aria-activedescendant`, so the bridge sends it a
//! focus event; when no option is active (none yet, the list closed,
//! nothing matches) the field has it back.
//!
//! **What comes back** (`Result.changes`): every pick and removal of the
//! frame, in the order they happened (a chip removed by Backspace, then
//! an option picked by Enter).
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/combobox/examples/combobox-autocomplete-list/,
//! https://docs.gtk.org/gtk4/class.DropDown.html
// ponytail: a press, a key and a removal by a chip's x in one frame are
// put in order by event, a click's at its release (one click a frame:
// `Ui.begin` gives each its own, #534). Which options are picked is found by comparing
// texts, picked × options each frame: fine for hundreds.

const std = @import("std");
const builtin = @import("builtin");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;
const layout = @import("../core/layout.zig");
const fuzzy = @import("../text/fuzzy.zig");
const measure = @import("../text/measure.zig");
const lucide = @import("../icons/lucide.zig");
const common = @import("common.zig");
const label = @import("label.zig");
const icon = @import("icon.zig");
const list = @import("list.zig");
const popup = @import("popup.zig");
const text_input = @import("text_input.zig");
const Interaction = @import("../core/input.zig").Interaction;
const semantics = @import("../core/semantics.zig");

/// How a combobox is built.
pub const Options = struct {
    /// Overrides for the theme's tokens (`Ui.Style`); its look (#952)
    /// the box's: `background`, `border`, `shadows`, `outline` its
    /// focused edge, as a text field's. Its list keeps the theme.
    style: Ui.Style = .{},
    /// A multi-select's chips' look (#952): `background`, `border`,
    /// `shadows` (its tokens aren't read).
    chip_style: Ui.Style = .{},
    /// Tells apart comboboxes built by the same call (in a loop).
    key: u64 = 0,
    /// What it chooses, for the semantic tree.
    label: []const u8 = "",
    /// Shown, muted, while the field is empty (a multi-select's: and
    /// nothing is picked).
    placeholder: []const u8 = "",
    /// Text that names no option can be picked: Enter with no option
    /// active picks what is typed (a chip of it, in `multiSelect`).
    /// Off, a combobox's text that names no option is cleared when the
    /// focus leaves it.
    allow_custom: bool = false,
    /// Most options shown at once; the rest scroll.
    rows: usize = 8,
    /// Shown, but takes no focus or edits.
    disabled: bool = false,
};

/// One thing picked or removed.
pub const Change = struct {
    kind: Kind,
    /// The option's index; null for typed text (`Options.allow_custom`).
    option: ?usize,
    /// The text picked or removed, in the frame's arena.
    text: []const u8,

    pub const Kind = enum { picked, removed };
};

/// What happened this frame.
pub const Result = struct {
    /// What was picked and removed, in the order it happened.
    changes: []const Change = &.{},
    /// The field's text changed (typed, cleared, or set by a pick).
    changed: bool = false,
    /// The field's widget id (its keys and focus).
    id: Id = .none,
};

/// A combobox over `rect` (pixels) whose value is `text` (grown with
/// `gpa`): typing filters `options`, a pick sets the text to the
/// option's.
pub fn combobox(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, gpa: std.mem.Allocator, text: *std.ArrayList(u8), options: []const []const u8, opts: Options) !Result {
    return build(f, f.id(src, opts.key), rect, gpa, text, null, options, opts);
}

/// A multi-select over `rect` (pixels): `picked` (each owned with `gpa`)
/// shown as chips inside the field, `query` (grown with `gpa`) the text
/// typed to filter `options`. Give it the height `multiSelectContent`
/// says, or chips past it are cut off.
pub fn multiSelect(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, gpa: std.mem.Allocator, picked: *std.ArrayList(std.ArrayList(u8)), query: *std.ArrayList(u8), options: []const []const u8, opts: Options) !Result {
    return build(f, f.id(src, opts.key), rect, gpa, query, picked, options, opts);
}

/// A multi-select's size for layout (`layout.Content`): its height at a
/// width, `picked`'s chips wrapped onto lines. Valid for the frame.
pub fn multiSelectContent(f: *Ui.Frame, picked: []const std.ArrayList(u8)) error{OutOfMemory}!layout.Content {
    const m = try f.arena.create(Measured);
    m.* = .{ .f = f, .widths = try f.arena.alloc(f32, picked.len) };
    for (picked, m.widths) |p, *w| w.* = chipWidth(f, p.items);
    const min = minFieldWidth(f) + 2 * boxPad(f) + arrowWidth(f);
    var max = min;
    for (m.widths) |w| max += w + boxPad(f);
    return .{ .ctx = m, .max_width = max, .min_width = min, .height = Measured.height };
}

const Measured = struct {
    f: *Ui.Frame,
    widths: []f32,

    fn height(ctx: *const anyopaque, width: f32) f32 {
        const m: *const Measured = @ptrCast(@alignCast(ctx));
        const g = chipLayout(m.f, width, m.widths) catch return common.controlHeight(m.f);
        return g.height;
    }
};

/// Widget state.
const State = struct {
    open: bool = false,
    /// The active option, an index into the frame's matches; null: none
    /// (the field has the focus).
    active: ?usize = null,
    /// The field was focused last frame: a blur is told.
    had_focus: bool = false,
    /// Edited since the list opened: it lists the text's matches, else
    /// every option (#845).
    filtering: bool = false,
};

/// A change and the event it came from, to put them in order.
const Ordered = struct { at: usize, change: Change };

/// The options' labels for `fuzzy.rank`.
const Labels = struct {
    options: []const []const u8,

    pub fn label(l: Labels, k: usize) ?[]const u8 {
        return l.options[k];
    }
};

/// Where a multi-select's chips and field go, from its box's corner.
const Geometry = struct { chips: []Rect, field: Rect, height: f32 };

fn boxPad(f: *const Ui.Frame) f32 {
    return @round(f.theme.spacing.sm * f.scale);
}

fn arrowWidth(f: *const Ui.Frame) f32 {
    return common.controlHeight(f);
}

/// The narrowest the field next to the chips goes before it takes a
/// line of its own.
fn minFieldWidth(f: *const Ui.Frame) f32 {
    return @round(80 * f.scale);
}

fn chipHeight(f: *const Ui.Frame) f32 {
    return @max(1, common.controlHeight(f) - 2 * boxPad(f));
}

fn chipIcon(f: *const Ui.Frame) f32 {
    return @round(14 * f.scale);
}

fn chipWidth(f: *const Ui.Frame, text: []const u8) f32 {
    const tw = if (f.faces.len > 0) @ceil(measure.width(f.faces, text, f.theme.text_sizes.caption * f.scale)) else 0;
    const pad = @round(f.theme.spacing.md * f.scale);
    return pad + tw + @round(f.theme.spacing.sm * f.scale) + chipIcon(f) + @round(f.theme.spacing.sm * f.scale);
}

/// Chips `widths` wide and the field after them, wrapped in a box
/// `width` wide (CSS's flex-wrap, `layout`).
fn chipLayout(f: *Ui.Frame, width: f32, widths: []const f32) error{OutOfMemory}!Geometry {
    const pad = boxPad(f);
    const h = chipHeight(f);
    var l: layout.Layout = .init(f.arena);
    const root = try l.node(.none, .{ .width = .fixed(@max(0, width - arrowWidth(f))), .padding = .all(pad), .gap = pad, .wrap = true });
    const nodes = try f.arena.alloc(layout.Node, widths.len);
    for (widths, nodes) |w, *n| n.* = try l.node(root, .{ .width = .fixed(w), .height = .fixed(h) });
    const field = try l.node(root, .{ .width = .{ .kind = .grow, .min = minFieldWidth(f) }, .height = .fixed(h) });
    l.solve(.{ .x = 0, .y = 0, .w = width, .h = std.math.inf(f32) });
    const out = try f.arena.alloc(Rect, widths.len);
    for (nodes, out) |n, *r| r.* = l.rect(n);
    return .{ .chips = out, .field = l.rect(field), .height = @max(common.controlHeight(f), l.rect(root).h) };
}

/// A combobox's style for its field: its paints and states', less what
/// the combobox's own scope applies once, the arrow's too (focused and
/// disabled's transforms and opacity).
fn fieldStyle(style: Ui.Style) Ui.Style {
    var out: Ui.Style = .{ .background = style.background, .border = style.border, .shadows = style.shadows, .outline = style.outline, .states = style.states };
    inline for (.{ "focused", "disabled" }) |name| if (@field(out.states, name)) |*v| {
        v.transform = null;
        v.opacity = null;
    };
    return out;
}

/// A combobox (`picked` null) or a multi-select.
fn build(f: *Ui.Frame, id: Id, rect: Rect, gpa: std.mem.Allocator, text: *std.ArrayList(u8), picked: ?*std.ArrayList(std.ArrayList(u8)), options: []const []const u8, opts: Options) !Result {
    // Focused (whatever brought it, as a field's edge): its field has
    // the focus.
    const field_src = @src();
    const field_focused = !opts.disabled and f.interaction(Id.of(id, field_src, 0)).focused;
    const sty = try common.beginStyled(f, id, rect, opts.style, .{ .disabled = opts.disabled, .focused = field_focused }, .{});
    defer sty.end();
    // The chips' look, checked as a widget's own (`beginStyled`); its
    // tokens aren't read, so none are pushed.
    if (builtin.mode == .debug and !f.high_contrast and !opts.chip_style.isEmpty()) if (f.contrast_warned) |w| {
        _ = w.checkStyle(f.theme, opts.chip_style, .{});
    };
    const chip_look: common.Look = .of(f, opts.chip_style);
    try f.pushId(id);
    defer f.popId();
    const st = try f.state(State, id);
    var b: Builder = .{ .f = f, .gpa = gpa, .st = st, .text = text, .picked = picked, .options = options, .opts = opts };
    if (opts.disabled) st.* = .{};
    const s = f.scale;
    const c = f.theme.colors;
    const radius = f.theme.radii.md * s;
    const arrow_w = arrowWidth(f);
    const was_open = st.open;

    // A multi-select's box, its chips, and where its field goes.
    const first_node = f.semantics.nodes.items.len;
    var field_rect = rect;
    if (picked) |p| {
        const widths = try f.arena.alloc(f32, p.items.len);
        for (p.items, widths) |item, *w| w.* = chipWidth(f, item.items);
        const g = try chipLayout(f, rect.w, widths);
        field_rect = .{ .x = rect.x + g.field.x, .y = rect.y + g.field.y, .w = g.field.w, .h = g.field.h };
        // Disabled, the theme's fill: it looks disabled.
        try common.paintBox(f, rect, .all(radius), sty.look.unless(opts.disabled), if (opts.disabled) c.surface else c.background);
        if (sty.look.border == null) try f.draw(.{ .border = .{ .bounds = rect, .color = c.border, .width = @max(1, @round(s)), .radius = .all(radius) } });
        // A press on the box, between the chips, is the field's.
        const box_id: Id = .of(id, @src(), 0);
        const box = if (opts.disabled) Interaction{} else try f.interact(box_id, rect, .{ .click = true });
        if (box.pressed) b.field_pressed = true;
        try f.draw(.{ .push_clip = rect });
        var remove: ?usize = null;
        for (p.items, g.chips, 0..) |item, cr, k| {
            const chip: Rect = .{ .x = rect.x + cr.x, .y = rect.y + cr.y, .w = cr.w, .h = cr.h };
            if (try drawChip(f, id, chip, item.items, k, opts.disabled, chip_look)) remove = k;
        }
        try f.draw(.pop_clip);
        // Applied in event order with the keys below: the chip clicked
        // by its text, so one Backspace already took does nothing.
        if (remove) |k| b.chip_click = .{ .at = releaseAt(f), .text = try f.arena.dupe(u8, p.items[k].items) };
    }

    // The field. Its keys come to `onKey` as it takes them, so the
    // combobox's edits (Escape, picks) and the field's go in event order.
    var field_node = f.semantics.nodes.items.len;
    b.field = f.id(field_src, 0);
    b.seen = try f.arena.dupe(u8, text.items);
    try b.rank();
    const typed = try text_input.textInput(f, field_src, field_rect, gpa, text, .{
        .label = opts.label,
        .placeholder = if (picked != null and picked.?.items.len > 0) "" else opts.placeholder,
        .disabled = opts.disabled,
        .trailing = if (picked == null) arrow_w / s else 0,
        .frame = picked == null,
        .style = if (picked == null) fieldStyle(opts.style) else .{},
        .on_key = if (opts.disabled) null else .{ .ctx = &b, .call = Builder.onKey },
    });
    std.debug.assert(b.field == typed.id);
    // The field's node first, before the chips' Remove buttons: the
    // control's first node is what a form field binds to (`field.zig`).
    // All are leaves under the same parent, so no index moves under one.
    if (field_node > first_node and field_node < f.semantics.nodes.items.len) {
        std.mem.rotate(semantics.Node, f.semantics.nodes.items[first_node .. field_node + 1], field_node - first_node);
        field_node = first_node;
    }
    if (typed.changed) b.changed = true;
    // Typed after the last key.
    try b.typed();
    if (picked != null and f.input.?.focused == typed.id) try common.focusEdgeWith(f, rect, radius, sty.look.outline);
    for (f.events, 0..) |e, n| if (e == .pointer_button and e.pointer_button.pressed and e.pointer_button.button == .left and n < f.targets.len and f.targets[n] == typed.id) {
        b.field_pressed = true;
    };

    // The arrow: opens and closes the list.
    const arrow: Rect = .{ .x = rect.x + rect.w - arrow_w, .y = rect.y, .w = arrow_w, .h = @min(rect.h, common.controlHeight(f)) };
    const arrow_id: Id = .of(id, @src(), 1);
    const ai = if (opts.disabled) Interaction{} else try f.interact(arrow_id, arrow, .{ .click = true });
    if (ai.clicked) {
        if (st.open) {
            st.open = false;
            st.active = null;
        } else try b.open(null);
        f.focus(typed.id);
    } else if (b.field_pressed and !was_open and !st.open and !opts.disabled) { // not opened by typing this frame
        try b.open(null);
        if (picked != null) f.focus(typed.id);
    }
    try icon.icon(f, arrow, if (st.open) lucide.chevron_up else lucide.chevron_down, .{ .size = 16, .color = if (opts.disabled) c.text_muted else c.text });

    if (b.chip_click != null) try b.removeClicked();

    // Leaving: the list closes; a combobox's text that names no option
    // goes, unless free text is allowed.
    const focused = f.input.?.focused == typed.id;
    if (!focused) {
        st.open = false;
        if (st.had_focus and picked == null and !opts.allow_custom and text.items.len > 0 and b.named() == null) {
            text.clearRetainingCapacity();
            b.changed = true;
        }
    }
    st.had_focus = focused;
    if (opts.disabled) st.open = false;
    if (!st.open) st.active = null;

    // The field's node: a combobox.
    if (field_node < f.semantics.nodes.items.len) {
        const fnode = &f.semantics.nodes.items[field_node];
        fnode.role = .combobox;
        fnode.state.has_popup = true;
        if (picked) |p| fnode.description = try joined(f.arena, p.items);
    }

    // The list.
    if (st.open) try b.listPopup(rect, field_node);
    if (field_node < f.semantics.nodes.items.len) {
        const fnode = &f.semantics.nodes.items[field_node];
        fnode.state.expanded = st.open;
        // The active option has the focus (AT-SPI's active descendant).
        if (st.open and st.active != null and focused) fnode.state.focused = false;
    }

    std.sort.insertion(Ordered, b.out.items, {}, struct {
        fn before(_: void, x: Ordered, y: Ordered) bool {
            return x.at < y.at;
        }
    }.before);
    const changes = try f.arena.alloc(Change, b.out.items.len);
    for (b.out.items, changes) |o, *ch| ch.* = o.change;
    return .{ .changes = changes, .changed = b.changed, .id = typed.id };
}

/// One frame's work on a combobox.
const Builder = struct {
    f: *Ui.Frame,
    gpa: std.mem.Allocator,
    st: *State,
    text: *std.ArrayList(u8),
    picked: ?*std.ArrayList(std.ArrayList(u8)),
    options: []const []const u8,
    opts: Options,
    field: Id = .none,
    field_pressed: bool = false,
    changed: bool = false,
    /// The options the text matches, best first.
    matches: []const usize = &.{},
    out: std.ArrayList(Ordered) = .empty,
    /// A chip's x clicked, not yet removed: by the event at `at`.
    chip_click: ?struct { at: usize, text: []const u8 } = null,
    /// The text as the combobox last saw it: a change from it is typing.
    seen: []const u8 = "",

    /// Key `k`, event `n`, as the field takes it (`text_input.Options.on_key`).
    fn onKey(ctx: *anyopaque, n: usize, k: @import("../platform/event.zig").Event.Key) text_input.KeyHook.Error!void {
        const b: *Builder = @ptrCast(@alignCast(ctx));
        if (b.chip_click) |cc| if (cc.at < n) try b.removeClicked();
        try b.typed();
        try b.key(k, n);
        // Its own edits aren't typing.
        if (!std.mem.eql(u8, b.seen, b.text.items)) b.seen = try b.f.arena.dupe(u8, b.text.items);
    }

    /// Typed since last seen: the list opens on the new matches.
    fn typed(b: *Builder) error{OutOfMemory}!void {
        if (std.mem.eql(u8, b.seen, b.text.items)) return;
        b.seen = try b.f.arena.dupe(u8, b.text.items);
        b.st.open = true;
        b.st.active = null;
        b.st.filtering = true;
        try b.rank();
    }

    /// Opened without typing: every option, the one the text names
    /// active, else `fallback` (#845; GTK's entry completion).
    fn open(b: *Builder, fallback: ?usize) error{OutOfMemory}!void {
        b.st.open = true;
        b.st.filtering = false;
        try b.rank();
        b.st.active = b.named() orelse fallback;
    }

    /// The chip clicked removed, unless something before it took it.
    fn removeClicked(b: *Builder) error{OutOfMemory}!void {
        const cc = b.chip_click.?;
        b.chip_click = null;
        if (b.pickedAt(cc.text)) |k| try b.remove(k, cc.at);
    }

    fn rank(b: *Builder) error{OutOfMemory}!void {
        if (b.st.filtering) {
            b.matches = try b.f.rank(b.field, b.text.items, b.options.len, Labels{ .options = b.options });
        } else {
            const all = try b.f.arena.alloc(usize, b.options.len);
            for (all, 0..) |*m, k| m.* = k;
            b.matches = all;
        }
        if (b.st.active) |a| if (a >= b.matches.len) {
            b.st.active = null;
        };
    }

    /// The option the text names, any case.
    fn named(b: *const Builder) ?usize {
        for (b.options, 0..) |o, k| if (std.ascii.eqlIgnoreCase(o, b.text.items)) return k;
        return null;
    }

    /// Where `text` is among the picked; null: not picked.
    fn pickedAt(b: *const Builder, text: []const u8) ?usize {
        const p = b.picked orelse return null;
        for (p.items, 0..) |item, k| if (std.mem.eql(u8, item.items, text)) return k;
        return null;
    }

    fn optionOf(b: *const Builder, text: []const u8) ?usize {
        for (b.options, 0..) |o, k| if (std.mem.eql(u8, o, text)) return k;
        return null;
    }

    /// Option `option` (or, null, the text typed) picked by event `at`.
    fn pick(b: *Builder, option: ?usize, at: usize) text_input.KeyHook.Error!void {
        const f = b.f;
        try b.out.ensureUnusedCapacity(f.arena, 1);
        const chosen = try f.arena.dupe(u8, if (option) |k| b.options[k] else b.text.items);
        if (b.picked) |p| {
            if (b.pickedAt(chosen)) |k| {
                // Picked again from the list: removed; typed again: kept.
                if (option != null) try b.remove(k, at);
            } else {
                try p.ensureUnusedCapacity(b.gpa, 1);
                var item: std.ArrayList(u8) = .empty;
                try item.appendSlice(b.gpa, chosen);
                p.appendAssumeCapacity(item);
                b.out.appendAssumeCapacity(.{ .at = at, .change = .{ .kind = .picked, .option = option, .text = chosen } });
            }
            if (b.text.items.len > 0) {
                b.text.clearRetainingCapacity();
                b.changed = true;
                b.st.active = null;
                try b.rank();
            }
            return;
        }
        if (!std.mem.eql(u8, b.text.items, chosen)) {
            try b.text.ensureTotalCapacity(b.gpa, chosen.len);
            b.text.clearRetainingCapacity();
            b.text.appendSliceAssumeCapacity(chosen);
            b.changed = true;
        }
        b.out.appendAssumeCapacity(.{ .at = at, .change = .{ .kind = .picked, .option = option, .text = chosen } });
        b.st.open = false;
        b.st.active = null;
        try text_input.caretToEnd(f, b.field);
    }

    /// Picked item `k` removed, by event `at`.
    fn remove(b: *Builder, k: usize, at: usize) error{OutOfMemory}!void {
        const p = b.picked.?;
        try b.out.ensureUnusedCapacity(b.f.arena, 1);
        const gone = try b.f.arena.dupe(u8, p.items[k].items);
        var item = p.orderedRemove(k);
        item.deinit(b.gpa);
        b.out.appendAssumeCapacity(.{ .at = at, .change = .{ .kind = .removed, .option = b.optionOf(gone), .text = gone } });
    }

    /// Key `k`, event `n`, sent to the field, before the field acts on it.
    fn key(b: *Builder, k: @import("../platform/event.zig").Event.Key, n: usize) text_input.KeyHook.Error!void {
        const st = b.st;
        const m = k.mods;
        if (m.ctrl or m.super) return;
        const count = b.matches.len;
        const page = @max(1, b.opts.rows);
        switch (k.sym) {
            .down => if (!st.open) {
                try b.open(if (m.alt or b.options.len == 0) null else 0);
            } else if (m.alt) {} else if (count > 0) {
                st.active = if (st.active) |a| @min(a + 1, count - 1) else 0;
            },
            .up => if (m.alt) {
                st.open = false;
            } else if (!st.open) {
                try b.open(if (b.options.len > 0) b.options.len - 1 else null);
            } else if (count > 0) {
                st.active = if (st.active) |a| a -| 1 else count - 1;
            },
            .page_down => if (st.open and count > 0) {
                st.active = if (st.active) |a| @min(a + page, count - 1) else @min(page - 1, count - 1);
            },
            .page_up => if (st.open and count > 0) {
                st.active = if (st.active) |a| a -| page else 0;
            },
            .enter => if (st.open and !k.repeat and !m.alt) {
                if (st.active) |a| {
                    try b.pick(b.matches[a], n);
                } else if (b.named()) |o| {
                    try b.pick(o, n);
                } else if (b.opts.allow_custom and b.text.items.len > 0) {
                    try b.pick(null, n);
                }
            },
            .escape => if (st.open) {
                st.open = false;
                st.active = null;
                b.f.escape_taken = true;
            } else if (b.text.items.len > 0 and !b.f.escape_taken) {
                b.text.clearRetainingCapacity();
                b.changed = true;
                b.f.escape_taken = true;
                try b.rank();
            },
            .backspace => if (b.picked) |p| if (b.text.items.len == 0 and p.items.len > 0) {
                try b.remove(p.items.len - 1, n);
            },
            else => {},
        }
    }

    /// The list of matches in a popup below `rect`.
    fn listPopup(b: *Builder, rect: Rect, field_node: usize) !void {
        const f = b.f;
        const st = b.st;
        const s = f.scale;
        const c = f.theme.colors;
        const row_h = common.controlHeight(f);
        const pad = @round(f.theme.spacing.sm * s);
        const shown: f32 = @floatFromInt(@max(1, @min(b.opts.rows, b.matches.len)));
        const pop = (try popup.beginPopup(f, @src(), &st.open, rect, rect.w, shown * row_h + 2 * pad, .{ .kind = .combo })) orelse {
            st.active = null;
            return;
        };
        const inner = pop.rect;
        var sel = st.active orelse 0;
        var l = try list.beginList(f, @src(), inner, b.matches.len, &sel, .{ .label = b.opts.label, .row_h = row_h / s, .focusable = false, .none_selected = st.active == null });
        const pad_x = @round(f.theme.spacing.md * s);
        while (try l.next()) |row| {
            const k = b.matches[row.index];
            const text = try f.arena.dupe(u8, b.options[k]);
            const node = &f.semantics.nodes.items[row.node];
            node.label = text;
            const checked = b.picked != null and b.pickedAt(text) != null;
            if (b.picked != null) {
                node.state.checkable = true;
                node.state.checked = checked;
            }
            if (st.active == row.index and f.input.?.focused == b.field) node.state.focused = true;
            const check_w = if (b.picked != null) row.rect.h else 0;
            const r: Rect = .{ .x = row.rect.x + pad_x, .y = row.rect.y, .w = @max(0, row.rect.w - 2 * pad_x - check_w), .h = row.rect.h };
            try label.draw(f, r, text, .{ .highlight = try common.matched(f, b.text.items, text) });
            if (checked) try icon.icon(f, .{ .x = row.rect.x + row.rect.w - check_w - pad_x / 2, .y = row.rect.y, .w = check_w, .h = row.rect.h }, lucide.check, .{ .size = 16, .color = c.accent });
        }
        if (b.matches.len == 0) try label.draw(f, .{ .x = inner.x + pad_x, .y = inner.y, .w = @max(0, inner.w - 2 * pad_x), .h = row_h }, "No matches", .{ .color = c.text_muted });
        const res = try l.end();
        if (field_node < f.semantics.nodes.items.len) f.semantics.nodes.items[field_node].controls = l.id;
        if (res.pressed) |k| if (k < b.matches.len) {
            st.active = k;
            try b.pick(b.matches[k], pressAt(f, l.id));
        };
        try pop.end();
    }
};

/// Draws chip `k` showing `text` in `rect` with its remove button;
/// whether that was clicked.
fn drawChip(f: *Ui.Frame, owner: Id, rect: Rect, text: []const u8, k: usize, disabled: bool, look: common.Look) error{OutOfMemory}!bool {
    const c = f.theme.colors;
    const s = f.scale;
    const pad = @round(f.theme.spacing.md * s);
    const gap = @round(f.theme.spacing.sm * s);
    const size = chipIcon(f);
    try common.paintBox(f, rect, .all(rect.h / 2), look.unless(disabled), c.control);
    const x_rect: Rect = .{ .x = rect.x + rect.w - gap - size, .y = @round(rect.y + (rect.h - size) / 2), .w = size, .h = size };
    try label.draw(f, .{ .x = rect.x + pad, .y = rect.y, .w = @max(0, x_rect.x - gap - rect.x - pad), .h = rect.h }, text, .{ .size = f.theme.text_sizes.caption });
    const x_id: Id = .of(owner, @src(), k);
    const i = if (disabled) Interaction{} else try f.interact(x_id, x_rect, .{ .click = true });
    try f.describe(.{ .id = if (disabled) .none else x_id, .role = .button, .label = try std.fmt.allocPrint(f.arena, "Remove {s}", .{text}), .bounds = x_rect, .disabled = disabled });
    const hot = try common.transition(f, .of(x_id, @src(), 0), i.hovered or i.active);
    if (hot > 0) try f.draw(.{ .rect = .{ .bounds = x_rect, .color = c.control_hover.fade(hot), .radius = .all(size / 2) } });
    try icon.icon(f, x_rect, lucide.x, .{ .size = 12, .color = c.text });
    return i.clicked;
}

/// The index of the frame's first left release (where a click ends).
fn releaseAt(f: *const Ui.Frame) usize {
    for (f.events, 0..) |e, n| if (e == .pointer_button and !e.pointer_button.pressed and e.pointer_button.button == .left) return n;
    return f.events.len;
}

/// The index of the frame's left press on `id`.
fn pressAt(f: *const Ui.Frame, id: Id) usize {
    for (f.events, 0..) |e, n| if (e == .pointer_button and e.pointer_button.pressed and e.pointer_button.button == .left and n < f.targets.len and f.targets[n] == id) return n;
    return f.events.len;
}

/// The picked texts joined by ", ", in `arena`.
fn joined(arena: std.mem.Allocator, items: []const std.ArrayList(u8)) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, k| {
        if (k > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, item.items);
    }
    return out.items;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const countries = [_][]const u8{ "Kenya", "Uganda", "Tanzania", "Rwanda", "Ethiopia", "Germany", "Ghana" };
const at_rect: Rect = .{ .x = 20, .y = 20, .w = 240, .h = 32 };

/// A combobox (or multi-select) and a button after it, frame by frame.
const Fixture = struct {
    t: t_ui.TestUi = undefined,
    text: std.ArrayList(u8) = .empty,
    picked: std.ArrayList(std.ArrayList(u8)) = .empty,
    multi: bool = false,
    /// What the widget grows its text with.
    gpa: std.mem.Allocator = testing.allocator,
    opts: Options = .{ .label = "Country" },
    r: Result = .{},
    /// What `r.changes` held, kept past the frame.
    changes: std.ArrayList(Change) = .empty,
    after: Id = .none,
    /// The last frame's nodes, kept past it.
    nodes: std.ArrayList(semantics.Node) = .empty,

    fn init(x: *Fixture) !void {
        x.* = .{};
        try x.t.init();
    }

    fn deinit(x: *Fixture) void {
        x.text.deinit(testing.allocator);
        for (x.picked.items) |*p| p.deinit(testing.allocator);
        x.picked.deinit(testing.allocator);
        x.changes.deinit(testing.allocator);
        x.nodes.deinit(testing.allocator);
        x.t.deinit();
    }

    fn setPicked(x: *Fixture, items: []const []const u8) !void {
        for (items) |s| {
            var l: std.ArrayList(u8) = .empty;
            try l.appendSlice(testing.allocator, s);
            try x.picked.append(testing.allocator, l);
        }
    }

    fn frame(x: *Fixture) !void {
        var f = try x.t.frame(400, 300, 1);
        x.r = if (x.multi)
            try multiSelect(&f, @src(), .{ .x = 20, .y = 20, .w = 240, .h = 64 }, x.gpa, &x.picked, &x.text, &countries, x.opts)
        else
            try combobox(&f, @src(), at_rect, x.gpa, &x.text, &countries, x.opts);
        x.after = f.id(@src(), 0);
        _ = try f.interact(x.after, .{ .x = 300, .y = 260, .w = 80, .h = 30 }, .{ .click = true, .focus = true });
        x.changes.clearRetainingCapacity();
        for (x.r.changes) |c| try x.changes.append(testing.allocator, c);
        try f.end();
        x.nodes.clearRetainingCapacity();
        try x.nodes.appendSlice(testing.allocator, f.semantics.nodes.items);
        // The texts in the nodes point into the frame's arena, which
        // lives until the next frame begins: fine for the checks between.
    }

    /// Tab to the field (a click would open the list).
    fn focusField(x: *Fixture) !void {
        try x.frame();
        t_ui.key(&x.t.ui, .tab);
        try x.frame();
    }

    fn node(x: *const Fixture, role: semantics.Role) ?semantics.Node {
        for (x.nodes.items) |n| if (n.role == role) return n;
        return null;
    }

    /// The options listed, in order.
    fn rows(x: *const Fixture, out: *[16][]const u8) [][]const u8 {
        var k: usize = 0;
        for (x.nodes.items) |n| if (n.role == .list_item and k < out.len) {
            out[k] = n.label;
            k += 1;
        };
        return out[0..k];
    }

    fn row(x: *const Fixture, label_: []const u8) ?semantics.Node {
        for (x.nodes.items) |n| if (n.role == .list_item and std.mem.eql(u8, n.label, label_)) return n;
        return null;
    }

    fn chips(x: *const Fixture, out: *[16][]const u8) [][]const u8 {
        for (x.picked.items, 0..) |p, k| out[k] = p.items;
        return out[0..x.picked.items.len];
    }
};

fn expectChanges(want: []const Change, got: []const Change) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqual(w.kind, g.kind);
        try testing.expectEqual(w.option, g.option);
        try testing.expectEqualStrings(w.text, g.text);
    }
}

test "#427: the field is a combobox node with a popup; typing opens a listbox of the matches, best first, that it controls" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    const closed = x.node(.combobox).?;
    try testing.expectEqualStrings("Country", closed.label);
    try testing.expect(closed.state.has_popup and !closed.state.expanded and closed.state.focused);
    try testing.expect(closed.caret != null); // typed in: editable
    try testing.expect(x.node(.list) == null);

    t_ui.typeText(&x.t.ui, "an");
    try x.frame();
    const open = x.node(.combobox).?;
    try testing.expectEqualStrings("an", open.value);
    try testing.expect(open.state.expanded and open.state.focused);
    const listbox = x.node(.list).?;
    try testing.expectEqual(listbox.id, open.controls);
    var buf: [16][]const u8 = undefined;
    const shown = x.rows(&buf);
    const want = [_][]const u8{ "Ghana", "Uganda", "Rwanda", "Germany", "Tanzania" }; // "an" in a run, shortest first
    try testing.expectEqual(want.len, shown.len);
    for (want, shown) |w, got| try testing.expectEqualStrings(w, got);
    for (shown) |s| try testing.expect(!x.row(s).?.state.selected); // none active yet
}

test "#427: Alt+Down opens with none active; Down and Up move the active option, which takes the focus; Enter picks it and closes" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.keyWith(&x.t.ui, .down, .{ .alt = true });
    try x.frame();
    try testing.expect(x.node(.combobox).?.state.expanded);
    try testing.expect(x.node(.combobox).?.state.focused);
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .up);
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    // The second option active: selected and focused (AT-SPI has no
    // active descendant: the option takes the focus, as Firefox's).
    const active = x.row("Uganda").?;
    try testing.expect(active.state.selected and active.state.focused);
    try testing.expect(!x.node(.combobox).?.state.focused);
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try expectChanges(&.{.{ .kind = .picked, .option = 1, .text = "Uganda" }}, x.changes.items);
    try testing.expectEqualStrings("Uganda", x.text.items);
    try testing.expect(x.r.changed);
    try testing.expect(!x.node(.combobox).?.state.expanded);
    try testing.expect(x.node(.combobox).?.state.focused);
    try testing.expect(x.node(.list) == null);
}

test "#649: an open combobox ranks its options again only when the text changes" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "ken");
    try x.frame();
    const misses = x.t.ui.ranks.misses;
    for (0..5) |_| try x.frame();
    try testing.expectEqual(misses, x.t.ui.ranks.misses);
    try testing.expect(x.row("Kenya") != null);
}

test "#427: Down on a closed combobox opens it on the first option" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expect(x.row("Kenya").?.state.focused);
}

test "#427: Escape closes the list, keeping the text; a second Escape clears it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "ken");
    try x.frame();
    try testing.expect(x.node(.combobox).?.state.expanded);
    t_ui.key(&x.t.ui, .escape);
    try x.frame();
    try testing.expect(!x.node(.combobox).?.state.expanded);
    try testing.expectEqualStrings("ken", x.text.items);
    t_ui.key(&x.t.ui, .escape);
    try x.frame();
    try testing.expectEqualStrings("", x.text.items);
    try testing.expect(x.r.changed);
    try testing.expectEqual(0, x.changes.items.len);
}

test "#427: Home and End stay in the text; the list stays as it was" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "an");
    try x.frame();
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    t_ui.key(&x.t.ui, .home);
    try x.frame();
    try testing.expectEqual(0, x.node(.combobox).?.caret.?.at);
    try testing.expect(x.node(.combobox).?.state.expanded);
    try testing.expect(x.row("Ghana").?.state.selected);
    t_ui.key(&x.t.ui, .end);
    try x.frame();
    try testing.expectEqual(2, x.node(.combobox).?.caret.?.at);
}

test "#427: Tab picks nothing and moves on; text naming no option is cleared as the focus leaves" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "ug");
    try x.frame();
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    try testing.expectEqual(0, x.changes.items.len);
    try testing.expectEqual(x.after, x.t.ui.input.focused);
    try testing.expect(x.node(.list) == null);
    try testing.expectEqualStrings("", x.text.items);
    try testing.expect(x.r.changed);
}

test "#427: text that names an option stays as the focus leaves" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "Kenya");
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    try testing.expectEqualStrings("Kenya", x.text.items);
}

test "#427: allow_custom: Enter with no option active picks the text typed" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.opts.allow_custom = true;
    try x.focusField();
    t_ui.typeText(&x.t.ui, "Atlantis");
    try x.frame();
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try expectChanges(&.{.{ .kind = .picked, .option = null, .text = "Atlantis" }}, x.changes.items);
    try testing.expectEqualStrings("Atlantis", x.text.items);
    try testing.expect(x.node(.list) == null);
    t_ui.key(&x.t.ui, .tab);
    try x.frame();
    try testing.expectEqualStrings("Atlantis", x.text.items); // kept
}

test "#427: no option matching: an empty listbox and \"No matches\"; Down, Up and Enter do nothing" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "zzz");
    try x.frame();
    try testing.expect(x.node(.combobox).?.state.expanded);
    try testing.expect(x.node(.list) != null);
    var buf: [16][]const u8 = undefined;
    try testing.expectEqual(0, x.rows(&buf).len);
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .up);
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try testing.expectEqual(0, x.changes.items.len);
    try testing.expectEqualStrings("zzz", x.text.items);
    try testing.expect(x.node(.combobox).?.state.focused);
}

test "#427: a click on an option picks it; a click in the closed field opens the list" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    t_ui.click(&x.t.ui, at_rect.x + 10, at_rect.y + 10);
    try x.frame();
    try testing.expect(x.node(.combobox).?.state.expanded); // the click opened it
    try testing.expect(x.node(.combobox).?.state.focused);
    const row = x.row("Tanzania").?;
    t_ui.click(&x.t.ui, row.bounds.x + 10, row.bounds.y + row.bounds.h / 2);
    try x.frame();
    try expectChanges(&.{.{ .kind = .picked, .option = 2, .text = "Tanzania" }}, x.changes.items);
    try testing.expectEqualStrings("Tanzania", x.text.items);
    // Built again without the input, as `Ui.run` does before showing it.
    try x.frame();
    try testing.expect(x.node(.list) == null);
    try testing.expect(x.node(.combobox).?.state.focused);
}

test "#427: multiSelect: picks become chips, the list stays open with them checked; picking a checked one removes it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    x.opts.label = "Countries";
    try x.focusField();
    t_ui.typeText(&x.t.ui, "ken");
    try x.frame();
    t_ui.key(&x.t.ui, .enter); // nothing active: nothing picked
    try x.frame();
    try testing.expectEqual(0, x.picked.items.len);
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    var buf: [16][]const u8 = undefined;
    try testing.expectEqual(1, x.chips(&buf).len);
    try testing.expectEqualStrings("Kenya", x.chips(&buf)[0]);
    try testing.expectEqualStrings("", x.text.items); // the filter cleared
    try x.frame(); // built again without the input, as `Ui.run` does
    try testing.expect(x.node(.combobox).?.state.expanded);
    const kenya = x.row("Kenya").?;
    try testing.expect(kenya.state.checkable and kenya.state.checked);
    try testing.expect(x.row("Uganda").?.state.checkable and !x.row("Uganda").?.state.checked);
    // Each chip's remove button; the field says what is picked.
    var removes: usize = 0;
    for (x.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Remove Kenya")) {
        removes += 1;
    };
    try testing.expectEqual(1, removes);
    try testing.expectEqualStrings("Kenya", x.node(.combobox).?.description);
    // Down to Kenya (first), Enter: removed.
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try expectChanges(&.{.{ .kind = .removed, .option = 0, .text = "Kenya" }}, x.changes.items);
    try testing.expectEqual(0, x.picked.items.len);
}

test "#427: multiSelect: Backspace in the empty field removes the last chip; a chip's x removes it" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.setPicked(&.{ "Kenya", "Ghana", "Rwanda" });
    try x.focusField();
    t_ui.key(&x.t.ui, .backspace);
    try x.frame();
    try expectChanges(&.{.{ .kind = .removed, .option = 3, .text = "Rwanda" }}, x.changes.items);
    try testing.expectEqual(2, x.picked.items.len);
    // Typing, then Backspace: the letter goes, not a chip.
    t_ui.typeText(&x.t.ui, "g");
    t_ui.key(&x.t.ui, .backspace);
    try x.frame();
    try testing.expectEqual(0, x.changes.items.len);
    try testing.expectEqual(2, x.picked.items.len);
    var x_btn: ?semantics.Node = null;
    for (x.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Remove Kenya")) {
        x_btn = n;
    };
    const b = x_btn.?.bounds;
    t_ui.click(&x.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    try x.frame();
    try expectChanges(&.{.{ .kind = .removed, .option = 0, .text = "Kenya" }}, x.changes.items);
    var buf: [16][]const u8 = undefined;
    try testing.expectEqualStrings("Ghana", x.chips(&buf)[0]);
    try testing.expect(x.t.ui.input.focused != x.after);
}

test "#427: multiSelect: a removal and a pick in one frame both come back, in order" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.setPicked(&.{"Kenya"});
    try x.focusField();
    t_ui.key(&x.t.ui, .backspace);
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try expectChanges(&.{
        .{ .kind = .removed, .option = 0, .text = "Kenya" },
        .{ .kind = .picked, .option = 1, .text = "Uganda" },
    }, x.changes.items);
    var buf: [16][]const u8 = undefined;
    try testing.expectEqual(1, x.chips(&buf).len);
    try testing.expectEqualStrings("Uganda", x.chips(&buf)[0]);
}

test "#521: multiSelect: Backspace, then a click on the chip it removed, in one frame: one chip goes, in event order" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.setPicked(&.{ "Kenya", "Ghana" });
    try x.focusField();
    var x_btn: ?semantics.Node = null;
    for (x.nodes.items) |n| if (n.role == .button and std.mem.eql(u8, n.label, "Remove Ghana")) {
        x_btn = n;
    };
    const b = x_btn.?.bounds;
    t_ui.key(&x.t.ui, .backspace);
    t_ui.click(&x.t.ui, b.x + b.w / 2, b.y + b.h / 2);
    try x.frame();
    try expectChanges(&.{.{ .kind = .removed, .option = 6, .text = "Ghana" }}, x.changes.items);
    var buf: [16][]const u8 = undefined;
    try testing.expectEqual(1, x.chips(&buf).len);
    try testing.expectEqualStrings("Kenya", x.chips(&buf)[0]);
}

test "#521: multiSelect: Backspace in the empty field, then typing, in one frame: the chip goes and the letter stays" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.setPicked(&.{"Kenya"});
    try x.focusField();
    t_ui.key(&x.t.ui, .backspace);
    t_ui.typeText(&x.t.ui, "x");
    try x.frame();
    try expectChanges(&.{.{ .kind = .removed, .option = 0, .text = "Kenya" }}, x.changes.items);
    try testing.expectEqualStrings("x", x.text.items);
}

test "#521: multiSelect: two Backspaces in one frame, the first emptying the query: the second removes a chip" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.setPicked(&.{ "Kenya", "Ghana" });
    try x.focusField();
    t_ui.typeText(&x.t.ui, "a");
    try x.frame();
    t_ui.key(&x.t.ui, .backspace);
    t_ui.key(&x.t.ui, .backspace);
    try x.frame();
    try testing.expectEqualStrings("", x.text.items);
    try expectChanges(&.{.{ .kind = .removed, .option = 6, .text = "Ghana" }}, x.changes.items);
    var buf: [16][]const u8 = undefined;
    try testing.expectEqual(1, x.chips(&buf).len);
}

test "#521: multiSelect: Escape clearing the query (caret at its start, list closed), then Backspace, in one frame: the chip goes" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.setPicked(&.{"Kenya"});
    try x.focusField();
    t_ui.typeText(&x.t.ui, "Gh");
    t_ui.key(&x.t.ui, .escape); // closes the list
    t_ui.key(&x.t.ui, .home);
    try x.frame();
    t_ui.key(&x.t.ui, .escape); // clears the query
    t_ui.key(&x.t.ui, .backspace);
    try x.frame();
    try testing.expectEqualStrings("", x.text.items);
    try expectChanges(&.{.{ .kind = .removed, .option = 0, .text = "Kenya" }}, x.changes.items);
}

test "#521: multiSelect: Escape clearing the query, then typing, in one frame: what was typed after stays" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.focusField();
    t_ui.typeText(&x.t.ui, "Gh");
    t_ui.key(&x.t.ui, .escape);
    try x.frame();
    t_ui.key(&x.t.ui, .escape);
    t_ui.typeText(&x.t.ui, "K");
    try x.frame();
    try testing.expectEqualStrings("K", x.text.items);
}

test "#521: multiSelect: a pick by Enter clears the query; Backspace, then typing, after it in the same frame see it empty" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    try x.setPicked(&.{"Ghana"});
    try x.focusField();
    t_ui.typeText(&x.t.ui, "Ken");
    try x.frame();
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .enter); // picks Kenya, the query cleared
    t_ui.key(&x.t.ui, .backspace); // the query empty: Kenya goes again
    t_ui.typeText(&x.t.ui, "U");
    try x.frame();
    try expectChanges(&.{
        .{ .kind = .picked, .option = 0, .text = "Kenya" },
        .{ .kind = .removed, .option = 0, .text = "Kenya" },
    }, x.changes.items);
    var buf: [16][]const u8 = undefined;
    try testing.expectEqual(1, x.chips(&buf).len);
    try testing.expectEqualStrings("U", x.text.items);
}

test "#521: a combobox's pick by Enter sets its text; typing after it in the same frame goes on from there" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "Ken");
    try x.frame();
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .enter);
    t_ui.typeText(&x.t.ui, "!");
    try x.frame();
    try expectChanges(&.{.{ .kind = .picked, .option = 0, .text = "Kenya" }}, x.changes.items);
    try testing.expectEqualStrings("Kenya!", x.text.items);
}

test "#427: multiSelect with allow_custom: Enter on typed text adds a chip of it, once" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.multi = true;
    x.opts.allow_custom = true;
    try x.focusField();
    for (0..2) |_| {
        t_ui.typeText(&x.t.ui, "Atlantis");
        try x.frame();
        t_ui.key(&x.t.ui, .enter);
        try x.frame();
    }
    try testing.expectEqual(1, x.picked.items.len);
    try testing.expectEqualStrings("Atlantis", x.picked.items[0].items);
}

test "#427: multiSelectContent: the chips wrap, the field grows a line" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(400, 300, 1);
    var one: std.ArrayList(u8) = .empty;
    defer one.deinit(testing.allocator);
    try one.appendSlice(testing.allocator, "Tanzania");
    const few = [_]std.ArrayList(u8){one};
    const many = [_]std.ArrayList(u8){ one, one, one, one, one, one };
    const c1 = try multiSelectContent(&f, &few);
    const c6 = try multiSelectContent(&f, &many);
    const h1 = c1.height(c1.ctx, 240);
    try testing.expect(h1 >= @import("common.zig").controlHeight(&f));
    try testing.expect(c6.height(c6.ctx, 240) > h1);
    try f.end();
}

test "#427: out of memory anywhere in a multi-select's frames comes back as an error, leaking nothing, each pick whole or not made" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            const sans = try @import("../font/Font.zig").parse(@import("../font/bundled.zig").sans);
            var faces = [_]measure.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
            ui.faces = &faces;
            var picked: std.ArrayList(std.ArrayList(u8)) = .empty;
            defer {
                for (picked.items) |*p| p.deinit(gpa);
                picked.deinit(gpa);
            }
            var query: std.ArrayList(u8) = .empty;
            defer query.deinit(gpa);
            for (0..5) |k| {
                switch (k) {
                    1 => t_ui.key(&ui, .tab),
                    2 => t_ui.typeText(&ui, "an"),
                    3 => {
                        t_ui.key(&ui, .down);
                        t_ui.key(&ui, .enter);
                    },
                    4 => t_ui.key(&ui, .backspace),
                    else => {},
                }
                var f = try ui.begin(400, 300, 1);
                _ = multiSelect(&f, @src(), .{ .x = 20, .y = 20, .w = 240, .h = 64 }, gpa, &picked, &query, &countries, .{ .label = "Countries" }) catch |e| {
                    for (picked.items) |p| try testing.expectEqualStrings("Ghana", p.items);
                    return e;
                };
                try f.end();
            }
            try testing.expectEqual(0, picked.items.len); // picked, then removed
        }
    }.run, .{});
}

test "#427: out of memory picking in a combobox leaves its text as it was" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField();
    t_ui.typeText(&x.t.ui, "ug");
    try x.frame();
    x.text.shrinkAndFree(testing.allocator, x.text.items.len); // a pick must grow it
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    x.gpa = failing.allocator();
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .enter);
    try testing.expectError(error.OutOfMemory, x.frame());
    try testing.expectEqualStrings("ug", x.text.items);
}

/// A combobox filtering "an", its list open, over a multi-select with
/// two chips.
const Showcase = struct {
    text: std.ArrayList(u8) = .empty,
    query: std.ArrayList(u8) = .empty,
    picked: std.ArrayList(std.ArrayList(u8)) = .empty,

    fn deinit(sc: *Showcase) void {
        sc.text.deinit(testing.allocator);
        sc.query.deinit(testing.allocator);
        for (sc.picked.items) |*p| p.deinit(testing.allocator);
        sc.picked.deinit(testing.allocator);
    }

    fn build(sc: *Showcase, f: *Ui.Frame) !void {
        const c = try multiSelectContent(f, sc.picked.items);
        _ = try multiSelect(f, @src(), .{ .x = 20, .y = 20, .w = 260, .h = c.height(c.ctx, 260) }, testing.allocator, &sc.picked, &sc.query, &countries, .{ .label = "Visiting" });
        _ = try combobox(f, @src(), .{ .x = 300, .y = 20, .w = 200, .h = 32 }, testing.allocator, &sc.text, &countries, .{ .label = "Country" });
    }
};

test "golden: a combobox open on a filter, and a multi-select's chips, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const Theme = @import("../core/theme.zig").Theme;
    const golden = @import("../render/golden.zig");
    const names = .{ "combobox_dark", "combobox_light", "combobox_high_contrast_dark", "combobox_high_contrast_light" };
    inline for (names, 0..) |name, k| {
        t.ui.theme = if (k % 2 == 0) Theme.dark else Theme.light;
        t.ui.high_contrast = k >= 2;
        var sc: Showcase = .{};
        defer sc.deinit();
        for ([_][]const u8{ "Kenya", "Tanzania", "Ethiopia" }) |p| {
            var l: std.ArrayList(u8) = .empty;
            try l.appendSlice(testing.allocator, p);
            try sc.picked.append(testing.allocator, l);
        }
        for (0..5) |frame| {
            switch (frame) {
                1 => {
                    t_ui.key(&t.ui, .tab);
                    t_ui.key(&t.ui, .tab); // the combobox
                },
                2 => t_ui.typeText(&t.ui, "an"),
                3 => t_ui.key(&t.ui, .down),
                else => {},
            }
            t.ui.clock_ms = @intCast(frame * 1000); // past the popup's fade
            var f = try t.frame(520, 300, 1);
            try sc.build(&f);
            if (frame < 4) {
                try f.end();
                continue;
            }
            const b = try t.render(&f);
            defer testing.allocator.free(b.pixels);
            try golden.expectMatches(b, name);
        }
    }
}

test "#432: at a short window's bottom edge the list goes above the field, shrunk to the room, and scrolls the active option into view" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const field: Rect = .{ .x = 20, .y = 80, .w = 200, .h = 32 };
    var last: ?semantics.Node = null;
    var listbox: ?semantics.Node = null;
    for (0..4) |k| {
        switch (k) {
            1 => t_ui.key(&t.ui, .tab),
            2 => t_ui.keyWith(&t.ui, .down, .{ .alt = true }),
            3 => t_ui.key(&t.ui, .up), // from none: the last option
            else => {},
        }
        var f = try t.frame(300, 120, 1);
        _ = try combobox(&f, @src(), field, testing.allocator, &text, &countries, .{ .label = "Country" });
        try f.end();
        for (f.semantics.nodes.items) |n| {
            if (n.role == .list) listbox = n;
            if (n.role == .list_item and std.mem.eql(u8, n.label, "Ghana")) last = n;
        }
    }
    const l = listbox.?.bounds;
    try testing.expect(l.y >= 0 and l.y + l.h <= field.y); // above, not over the field
    const g = last.?;
    try testing.expect(g.state.selected);
    try testing.expect(g.bounds.y >= l.y and g.bounds.y + g.bounds.h <= l.y + l.h);
}

test "#845: opened without typing, by Alt+Down, Down, a press or the arrow, every option is listed, the one the text names active; the text stays" {
    const Open = enum { alt_down, down, press, arrow };
    for ([_]Open{ .alt_down, .down, .press, .arrow }) |how| {
        var x: Fixture = undefined;
        try x.init();
        defer x.deinit();
        try x.text.appendSlice(testing.allocator, "ghana");
        try x.focusField();
        switch (how) {
            .alt_down => t_ui.keyWith(&x.t.ui, .down, .{ .alt = true }),
            .down => t_ui.key(&x.t.ui, .down),
            .press => t_ui.click(&x.t.ui, at_rect.x + 20, at_rect.y + 10),
            .arrow => t_ui.click(&x.t.ui, at_rect.x + at_rect.w - 8, at_rect.y + 10),
        }
        try x.frame();
        var buf: [16][]const u8 = undefined;
        const shown = x.rows(&buf);
        try testing.expectEqual(countries.len, shown.len);
        for (countries, shown) |w, got| try testing.expectEqualStrings(w, got);
        const ghana = x.row("Ghana").?;
        try testing.expect(ghana.state.selected and ghana.state.focused); // heard on opening
        try testing.expectEqualStrings("ghana", x.text.items);
        try testing.expect(!x.r.changed);
    }
}

test "#845 review: a press and typing in one frame list what the typing matches" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.focusField(); // focused, the list closed
    t_ui.click(&x.t.ui, at_rect.x + 20, at_rect.y + 10);
    t_ui.typeText(&x.t.ui, "gha");
    try x.frame();
    var buf: [16][]const u8 = undefined;
    const shown = x.rows(&buf);
    try testing.expectEqual(1, shown.len);
    try testing.expectEqualStrings("Ghana", shown[0]);
}

test "#845: a long list opens scrolled to the option the text names" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.opts.rows = 3;
    try x.text.appendSlice(testing.allocator, "Ghana");
    try x.focusField();
    t_ui.keyWith(&x.t.ui, .down, .{ .alt = true });
    try x.frame();
    try x.frame(); // scrolled once the list knows its rows
    try testing.expect(x.row("Ghana").?.state.selected);
}

test "#845: an edit after opening filters; the text cleared lists every option again, the list as tall as its rows that frame" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.text.appendSlice(testing.allocator, "ghana");
    try x.focusField();
    t_ui.keyWith(&x.t.ui, .down, .{ .alt = true });
    try x.frame();
    t_ui.key(&x.t.ui, .end);
    t_ui.key(&x.t.ui, .backspace);
    try x.frame();
    var buf: [16][]const u8 = undefined;
    try testing.expectEqual(1, x.rows(&buf).len); // "ghan": Ghana alone
    const one = x.node(.list).?.bounds.h;
    for (0..4) |_| t_ui.key(&x.t.ui, .backspace);
    try x.frame();
    try testing.expectEqual(countries.len, x.rows(&buf).len);
    try testing.expect(x.node(.list).?.bounds.h > one * 5);
}

test "#936: on a surface of its own a combobox's list is a combo box's" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..3) |k| {
        var f = try t.frame(400, 300, 1);
        f.popup_native = true;
        _ = try combobox(&f, @src(), at_rect, testing.allocator, &text, &countries, .{ .label = "Country" });
        try f.end();
        if (k == 0) t_ui.key(&t.ui, .tab);
        if (k == 1) t_ui.typeText(&t.ui, "an");
        if (k == 2) {
            try testing.expectEqual(1, f.popup_asks.items.len);
            try testing.expectEqual(popup.Kind.combo, f.popup_asks.items[0].kind);
        }
    }
}

test "review of #953: a focused combobox's state transform moves its field and arrow once" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    const opts: Options = .{ .label = "Country", .style = .{ .states = .{ .focused = .{ .transform = .{ .translate = .{ 10, 0 } } } } } };
    for (0..3) |k| {
        if (k == 1) t_ui.key(&t.ui, .tab);
        var f = try t.frame(400, 300, 1);
        _ = try combobox(&f, @src(), at_rect, testing.allocator, &text, &countries, opts);
        if (k == 2) {
            var turned: usize = 0;
            for (f.list.commands.items) |c| if (c == .push_group and c.push_group.transform != null) {
                turned += 1;
            };
            try testing.expectEqual(1, turned);
        }
        try f.end();
    }
}
