// SPDX-License-Identifier: MIT

//! A command palette: a field over a list, in a popup at the top of the
//! window. What's typed filters the items by fuzzy match (`fuzzy.zig`),
//! best first, the matched letters in the accent color.
//!
//!     if (try zui.widgets.palette(f, @src(), &app.palette_open, gpa, &app.query, items, .{})) |i| app.run(items[i]);
//!
//! Opening it focuses the field (and clears it); closing it gives the
//! focus back to what had it. Up and Down (Page Up, Page Down) move
//! through the matches while typing; Enter or a click chooses one and
//! closes the palette; Escape or a click outside closes it.
//!
//! Spec: https://www.w3.org/WAI/ARIA/apg/patterns/combobox/ (a combobox
//! with a listbox popup, always expanded)

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Id = @import("../core/id.zig").Id;
const Store = @import("../core/store.zig").Store;
const Rect = @import("../render/DrawList.zig").Rect;
const fuzzy = @import("../text/fuzzy.zig");
const measure = @import("../text/measure.zig");
const common = @import("common.zig");
const label = @import("label.zig");
const list = @import("list.zig");
const popup = @import("popup.zig");
const text_input = @import("text_input.zig");
const Action = @import("../core/action.zig").Action;

/// One thing to choose.
pub const Item = struct {
    /// What's matched and shown.
    label: []const u8 = "",
    /// Shown muted after the label (a shortcut, a description).
    detail: []const u8 = "",
    /// The action this item runs (fired when chosen, `Frame.fire`): its
    /// label stands for this item's, its shortcut text for the detail;
    /// left out while disabled. Borrowed for the frame.
    action: ?*const Action = null,
};

/// How a palette is built.
pub const Options = struct {
    /// Tells apart palettes built by the same call (in a loop).
    key: u64 = 0,
    /// What it chooses, for the semantic tree.
    label: []const u8 = "Command palette",
    /// Shown in the empty field.
    placeholder: []const u8 = "",
    /// Width in logical pixels (narrowed to fit the window).
    width: f32 = 560,
    /// Most matches shown at once; the rest scroll.
    rows: usize = 10,
    /// What gets the focus back on closing; null: what had it when the
    /// palette opened. An app that sends the field the keys typed after
    /// its shortcut (`fieldId`) passes what had the focus before that.
    return_focus: ?Id = null,
    /// Written each frame it's open: the index in `items` of the
    /// highlighted match; null when nothing matches. For an app that acts
    /// on the selection as it moves (a preview).
    highlighted: ?*?usize = null,
    /// On opening, the item highlighted first (an index in `items`);
    /// null or out of range: the first match.
    initial: ?usize = null,
    /// The field's text when the palette opens, in place of empty, the
    /// caret at its end (#832: an app's prefix, `>` for commands).
    opening_text: []const u8 = "",
    /// The bytes at the query's start left out of matching and of the
    /// matched letters' highlight (#832): the app's prefix, set each
    /// frame. Past the query's end: matched as an empty query. A change
    /// to the query before it alone keeps the highlighted row.
    match_from: usize = 0,
};

/// What of `query` is matched: past `opts.match_from` (#832).
fn matchedPart(query: []const u8, opts: Options) []const u8 {
    return query[@min(opts.match_from, query.len)..];
}

/// Builds the palette while `open.*`; the index in `items` of the item
/// chosen this frame (the palette then closes). `query` is the field's
/// text, allocated with `gpa`.
pub fn palette(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, open: *bool, gpa: std.mem.Allocator, query: *std.ArrayList(u8), items_in: []const Item, opts: Options) !?usize {
    const id = f.id(src, opts.key);
    const st = try f.state(State, id);
    if (!open.*) {
        st.close(f);
        return null;
    }
    const opening = !st.open;
    if (opening) {
        st.* = .{ .open = true, .focus_before = opts.return_focus orelse f.input.?.focused };
        query.clearRetainingCapacity();
        try query.appendSlice(gpa, opts.opening_text);
        try text_input.caretToEnd(f, Id.of(id, field_src, 0));
    }
    const items = try resolve(f.arena, items_in);
    try f.pushId(id);
    defer f.popId();
    const field_id = Id.of(id, field_src, 0); // fieldId
    if (st.focus_field) {
        f.focus(field_id);
        st.focus_field = false;
    }

    const s = f.scale;
    const gap = @round(f.theme.spacing.sm * s);
    const pad = gap; // the popup's own padding, beginPopup's
    const field_h = common.controlHeight(f);
    const row_h = field_h;
    // Sized for the matches before this frame's typing (the field reads
    // it inside the popup); filtered again after, the list scrolls if
    // more match, and the popup fits them the next frame.
    var matches = try filter(f, id, matchedPart(query.items, opts), items);
    // Opening on `initial`: its place among the matches (all of them,
    // the query being empty).
    if (opening) if (opts.initial) |want| for (matches, 0..) |m, k| {
        if (m == want) st.selected = k;
    };
    const shown_rows = @max(1, @min(opts.rows, matches.len));
    const w = @min(opts.width * s, @max(0, f.width - 4 * gap));
    const h = 2 * pad + field_h + gap + @as(f32, @floatFromInt(shown_rows)) * row_h;
    const anchor: Rect = .{ .x = @round((f.width - w) / 2), .y = @round(f.height / 8), .w = w, .h = 0 };
    const pop = try popup.beginPopup(f, @src(), open, anchor, w, h, .{ .label = opts.label }) orelse {
        st.close(f);
        return null;
    };
    const in = pop.rect;

    // Up, Down and the pages typed in the field move the selection.
    var move: isize = 0;
    var enter = false;
    const page: isize = @intCast(@max(1, opts.rows));
    for (f.events, 0..) |e, n| if (e == .key and e.key.pressed and n < f.targets.len and f.targets[n] == field_id) {
        const m = e.key.mods;
        if (m.ctrl or m.alt or m.super) continue;
        switch (e.key.sym) {
            .down => move += 1,
            .up => move -= 1,
            .page_down => move += page,
            .page_up => move -= page,
            .enter => enter = enter or !e.key.repeat, // a repeat after a press keeps it
            else => {},
        }
    };
    const before = std.hash.Wyhash.hash(0, matchedPart(query.items, opts));
    _ = try text_input.textInput(f, field_src, .{ .x = in.x, .y = in.y, .w = in.w, .h = field_h }, gpa, query, .{ .placeholder = opts.placeholder, .label = opts.label });
    if (std.hash.Wyhash.hash(0, matchedPart(query.items, opts)) != before) {
        st.selected = 0;
        matches = try filter(f, id, matchedPart(query.items, opts), items);
    }
    if (matches.len > 0) {
        const last: isize = @intCast(matches.len - 1);
        st.selected = @intCast(std.math.clamp(@as(isize, @intCast(@min(st.selected, matches.len - 1))) + move, 0, last));
    } else st.selected = 0;

    var chosen: ?usize = null;
    if (enter and matches.len > 0) chosen = matches[st.selected];

    const list_rect: Rect = .{ .x = in.x, .y = in.y + field_h + gap, .w = in.w, .h = @max(0, in.y + in.h - (in.y + field_h + gap)) };
    var sel = st.selected;
    var l = try list.beginList(f, @src(), list_rect, matches.len, &sel, .{ .label = opts.label, .row_h = row_h / s });
    st.field = field_id;
    st.list = l.id;
    const c = f.theme.colors;
    const pad_x = @round(f.theme.spacing.md * s);
    while (try l.next()) |row| {
        const item = items[matches[row.index]];
        const in_row = row.inner(); // clear of the scrollbar
        const r: Rect = .{ .x = in_row.x + pad_x, .y = in_row.y, .w = @max(0, in_row.w - 2 * pad_x), .h = in_row.h };
        const lit = try common.matched(f, matchedPart(query.items, opts), item.label);
        if (item.detail.len > 0) {
            const dw = @min(r.w / 2, @ceil(measure.width(f.faces, item.detail, f.theme.text_sizes.caption * s)));
            try label.label(f, .{ .x = r.x, .y = r.y, .w = @max(0, r.w - dw - pad_x), .h = r.h }, item.label, .{ .highlight = lit });
            // Described too: a screen reader reads the row's shortcut.
            try label.label(f, .{ .x = r.x + r.w - dw, .y = r.y, .w = dw, .h = r.h }, item.detail, .{ .size = f.theme.text_sizes.caption, .color = c.text_muted, .@"align" = .end });
        } else try label.label(f, r, item.label, .{ .highlight = lit });
        // #1037: an action's tooltip read with its row.
        if (item.action) |a| if (a.tooltip.len > 0) {
            f.semantics.nodes.items[row.node].description = try f.arena.dupe(u8, a.tooltip);
        };
    }
    if (matches.len == 0) try label.draw(f, .{ .x = list_rect.x + pad_x, .y = list_rect.y, .w = @max(0, list_rect.w - 2 * pad_x), .h = row_h }, "No matches", .{ .color = c.text_muted });
    const res = try l.end();
    if (matches.len > 0) {
        st.selected = sel;
        // A press on a row: that's the choice.
        if (res.pressed) |k| chosen = matches[k];
        if (res.activated) |k| chosen = matches[k];
    }
    if (opts.highlighted) |out| out.* = if (matches.len > 0) matches[st.selected] else null;
    try pop.end();

    if (chosen) |k| {
        open.* = false;
        st.close(f);
        if (items[k].action) |a| try f.fire(a.name);
    }
    return chosen;
}

/// The ID of the field of the palette built by `src` and `key`: to send
/// it what's typed right after the shortcut that opens it
/// (`Frame.focusAfter`).
pub fn fieldId(f: *const Ui.Frame, comptime src: std.builtin.SourceLocation, key: u64) Id {
    return .of(f.id(src, key), field_src, 0);
}

/// The field's place in the source, for its ID (`f.id(field_src, 0)`).
const field_src = fieldSrc();

fn fieldSrc() std.builtin.SourceLocation {
    return @src();
}

/// Widget state.
const State = struct {
    open: bool = false,
    /// The field takes focus next frame (it registers this one).
    focus_field: bool = true,
    /// What had the focus before opening, given back on closing.
    focus_before: Id = .none,
    /// The palette's own focusable widgets.
    field: Id = .none,
    list: Id = .none,
    /// The selected match, as an index into the matches.
    selected: usize = 0,

    /// Gives the focus back, unless it went elsewhere already (a press
    /// on a widget outside the palette focuses that).
    fn close(st: *State, f: *Ui.Frame) void {
        if (!st.open) return;
        const now = f.input.?.focused;
        if (now == .none or now == st.field or now == st.list) f.focus(st.focus_before);
        st.* = .{};
    }
};

/// `items` with each action's label and shortcut text (as the detail,
/// unless the item has one) in its fields (in `arena`); `items` itself
/// when none has an action.
fn resolve(arena: std.mem.Allocator, items: []const Item) error{OutOfMemory}![]const Item {
    const any = for (items) |it| {
        if (it.action != null) break true;
    } else false;
    if (!any) return items;
    const out = try arena.dupe(Item, items);
    for (out) |*it| if (it.action) |a| {
        it.label = a.label;
        if (it.detail.len == 0) if (a.shortcut) |sc| {
            it.detail = try std.fmt.allocPrint(arena, "{f}", .{sc});
        };
    };
    return out;
}

/// The indices of the items `query` matches (actions disabled left
/// out), best first (ties in the items' order); kept for palette `id`
/// while neither the query nor an item changes (`Frame.rank`).
fn filter(f: *Ui.Frame, id: Id, query: []const u8, items: []const Item) error{OutOfMemory}![]const usize {
    return f.rank(id, query, items.len, Enabled{ .items = items });
}

/// The items' labels for `fuzzy.rank`, disabled actions' left out.
const Enabled = struct {
    items: []const Item,

    pub fn label(e: Enabled, k: usize) ?[]const u8 {
        const it = e.items[k];
        if (it.action) |a| if (!a.enabled) return null;
        return it.label;
    }
};

const testing = std.testing;
const t_ui = @import("test_ui.zig");

const commands = [_]Item{
    .{ .label = "save" },
    .{ .label = "save_as" },
    .{ .label = "open_file", .detail = "Ctrl+O" },
    .{ .label = "find_next", .detail = "F3" },
    .{ .label = "proof" },
};

const Fixture = struct {
    t: t_ui.TestUi = undefined,
    open: bool = true,
    query: std.ArrayList(u8) = .empty,
    chosen: ?usize = null,
    /// The focusable widget behind the palette.
    behind: Id = .none,
    /// The labels shown, in order, last frame.
    shown: std.ArrayList([]const u8) = .empty,
    bounds: std.ArrayList(Rect) = .empty,
    /// `Options.initial` and what `Options.highlighted` was given.
    initial: ?usize = null,
    highlighted: ?usize = 99,
    /// `Options.opening_text` and `match_from`; glyphs drawn in the
    /// matched letters' color last frame.
    opening_text: []const u8 = "",
    match_from: usize = 0,
    lit: usize = 0,

    fn init(x: *Fixture) !void {
        x.* = .{};
        try x.t.init();
    }

    fn deinit(x: *Fixture) void {
        x.query.deinit(testing.allocator);
        x.shown.deinit(testing.allocator);
        x.bounds.deinit(testing.allocator);
        x.t.deinit();
    }

    fn frame(x: *Fixture) !void {
        var f = try x.t.frame(800, 600, 1);
        // Something focused before: the palette gives it back on close.
        x.behind = f.id(@src(), 0);
        _ = try f.interact(x.behind, .{ .x = 0, .y = 560, .w = 800, .h = 40 }, .{ .click = true, .focus = true });
        x.chosen = try palette(&f, @src(), &x.open, testing.allocator, &x.query, &commands, .{ .initial = x.initial, .highlighted = &x.highlighted, .opening_text = x.opening_text, .match_from = x.match_from });
        x.shown.clearRetainingCapacity();
        x.bounds.clearRetainingCapacity();
        for (f.semantics.nodes.items) |n| if (n.role == .label) {
            for (commands) |c| if (std.mem.eql(u8, c.label, n.label)) {
                try x.shown.append(testing.allocator, c.label);
                try x.bounds.append(testing.allocator, n.bounds);
            };
        };
        try f.end(); // the popup's layer put on the list
        x.lit = 0;
        for (f.list.commands.items) |c| if (c == .glyph and std.meta.eql(c.glyph.color, f.theme.colors.accent)) {
            x.lit += 1;
        };
    }
};

test "#649: an open palette with nothing typed ranks its items once, not every frame" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    const misses = x.t.ui.ranks.misses;
    try testing.expect(misses > 0);
    for (0..5) |_| try x.frame(); // idle frames: a caret blink
    try testing.expectEqual(misses, x.t.ui.ranks.misses);
    try testing.expectEqual(commands.len, x.shown.items.len);
    // Typing ranks again, once.
    t_ui.typeText(&x.t.ui, "of");
    try x.frame();
    try testing.expectEqual(misses + 1, x.t.ui.ranks.misses);
    try x.frame();
    try testing.expectEqual(misses + 1, x.t.ui.ranks.misses);
}

test "opened, it lists every item; typing filters and sorts them best first" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    try testing.expectEqual(commands.len, x.shown.items.len);
    t_ui.typeText(&x.t.ui, "of");
    try x.frame();
    try testing.expectEqualStrings("of", x.query.items);
    try testing.expectEqual(2, x.shown.items.len);
    try testing.expectEqualStrings("open_file", x.shown.items[0]);
    try testing.expectEqualStrings("proof", x.shown.items[1]);
}

test "Down then Enter chooses the second match, closes and gives focus back" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    // Focus on the widget behind first.
    x.open = false;
    t_ui.click(&x.t.ui, 10, 580);
    try x.frame();
    try x.frame();
    const behind = x.t.ui.input.focused;
    x.open = true;
    try x.frame();
    t_ui.typeText(&x.t.ui, "s");
    try x.frame();
    t_ui.key(&x.t.ui, .down);
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try testing.expectEqual(1, x.chosen.?); // save_as, after save
    try testing.expect(!x.open);
    try x.frame();
    try testing.expectEqual(behind, x.t.ui.input.focused);
}

test "#753: the highlighted item told as an index into the items; null with no matches" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    try testing.expectEqual(0, x.highlighted.?);
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expectEqual(1, x.highlighted.?);
    // Typing: the best match, as its index among the items.
    t_ui.typeText(&x.t.ui, "of");
    try x.frame();
    try testing.expectEqual(2, x.highlighted.?); // open_file
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expectEqual(4, x.highlighted.?); // proof
    t_ui.typeText(&x.t.ui, "zzz");
    try x.frame();
    try testing.expectEqual(null, x.highlighted);
}

test "#753: initial highlights that item on opening, only then; out of range, the first" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.initial = 3;
    try x.frame();
    try testing.expectEqual(3, x.highlighted.?);
    t_ui.key(&x.t.ui, .down);
    try x.frame();
    try testing.expectEqual(4, x.highlighted.?); // moved from it, not held there
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try testing.expectEqual(4, x.chosen.?);
    // Opened again: from `initial` again.
    x.open = true;
    try x.frame();
    try testing.expectEqual(3, x.highlighted.?);
    x.open = false;
    try x.frame();
    x.initial = 99;
    x.open = true;
    try x.frame();
    try testing.expectEqual(0, x.highlighted.?);
}

test "a click on a match chooses it; Escape closes without a choice" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    t_ui.typeText(&x.t.ui, "find");
    try x.frame();
    try testing.expectEqualStrings("find_next", x.shown.items[0]);
    const row = x.bounds.items[0];
    t_ui.click(&x.t.ui, row.x + 5, row.y + row.h / 2);
    try x.frame();
    try testing.expectEqual(3, x.chosen.?);
    try testing.expect(!x.open);

    x.open = true;
    try x.frame();
    try testing.expectEqualStrings("", x.query.items); // cleared on opening
    t_ui.key(&x.t.ui, .escape);
    try x.frame();
    try testing.expectEqual(null, x.chosen);
    try testing.expect(!x.open);
}

test "a press on a widget outside closes the palette and leaves the focus there" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    try x.frame();
    t_ui.click(&x.t.ui, 10, 580); // the focusable widget behind
    try x.frame();
    try testing.expect(!x.open);
    try x.frame();
    try testing.expect(x.t.ui.input.focused != .none);
    try testing.expectEqual(x.behind, x.t.ui.input.focused);
}

test "no matches: Enter chooses nothing" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    t_ui.typeText(&x.t.ui, "zzz");
    try x.frame();
    try testing.expectEqual(0, x.shown.items.len);
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try testing.expectEqual(null, x.chosen);
    try testing.expect(x.open);
}

test "Enter pressed, then held to repeat, in one frame: the press chooses" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    try x.frame();
    t_ui.key(&x.t.ui, .enter);
    x.t.ui.addEvent(.{ .key = .{ .sym = .enter, .code = 0, .pressed = true, .repeat = true } });
    try x.frame();
    try testing.expectEqual(0, x.chosen.?);
}

const action = @import("../core/action.zig");

const palette_acts = [_]action.Action{
    .{ .name = "save", .label = "Save", .shortcut = .ctrl(.s) },
    .{ .name = "save_all", .label = "Save All", .enabled = false },
    .{ .name = "find", .label = "Find Next", .shortcut = .{ .key = .f3 } },
};

const ActFixture = struct {
    t: t_ui.TestUi = undefined,
    open: bool = true,
    query: std.ArrayList(u8) = .empty,
    ran: std.ArrayList(usize) = .empty,
    /// The rows' labels and details shown last frame.
    shown: std.ArrayList([]const u8) = .empty,

    fn deinit(x: *ActFixture) void {
        x.query.deinit(testing.allocator);
        x.ran.deinit(testing.allocator);
        x.shown.deinit(testing.allocator);
        x.t.deinit();
    }

    fn frame(x: *ActFixture) !void {
        var f = try x.t.frame(800, 600, 1);
        const items = [_]Item{ .{ .action = &palette_acts[0] }, .{ .action = &palette_acts[1] }, .{ .action = &palette_acts[2] } };
        _ = try palette(&f, @src(), &x.open, testing.allocator, &x.query, &items, .{});
        x.ran.clearRetainingCapacity();
        try x.ran.appendSlice(testing.allocator, try action.dispatch(&f, &palette_acts));
        x.shown.clearRetainingCapacity();
        for (f.semantics.nodes.items) |n| if (n.role == .label) try x.shown.append(testing.allocator, n.label);
        try f.end();
    }
};

test "actions in the palette: label and shortcut shown, disabled ones left out, the chosen one runs once" {
    var x: ActFixture = .{};
    try x.t.init();
    defer x.deinit();
    try x.frame();
    try x.frame();
    const want = [_][]const u8{ "Save", "Ctrl+S", "Find Next", "F3" };
    try testing.expectEqual(want.len, x.shown.items.len);
    for (want, x.shown.items) |w, got| try testing.expectEqualStrings(w, got);

    t_ui.typeText(&x.t.ui, "find");
    try x.frame();
    t_ui.key(&x.t.ui, .enter);
    try x.frame();
    try testing.expectEqualSlices(usize, &.{2}, x.ran.items);
    try testing.expect(!x.open);
    try x.frame();
    try testing.expectEqual(0, x.ran.items.len);
}

test "#1037: an action's tooltip describes its palette row" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const tipped = [_]action.Action{.{ .name = "build", .label = "Build", .tooltip = "Build the project" }};
    const items = [_]Item{.{ .action = &tipped[0] }};
    var open = true;
    var q: std.ArrayList(u8) = .empty;
    defer q.deinit(testing.allocator);
    for (0..2) |_| {
        var f = try t.frame(800, 600, 1);
        _ = try palette(&f, @src(), &open, testing.allocator, &q, &items, .{});
        try f.end();
        if (open) for (f.semantics.nodes.items) |n| if (n.role == .list_item) {
            try testing.expectEqualStrings("Build the project", n.description);
            return;
        };
    }
    return error.TestNoRow;
}

test "with more items than fit, the shortcuts stay clear of the scrollbar" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var many: [40]Item = undefined;
    for (&many) |*it| it.* = .{ .label = "a command", .detail = "Ctrl+Alt+Down" };
    var open = true;
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(testing.allocator);
    for (0..2) |_| {
        var f = try t.frame(800, 600, 1);
        _ = try palette(&f, @src(), &open, testing.allocator, &query, &many, .{});
        var bar: ?Rect = null;
        for (f.semantics.nodes.items) |n| if (n.role == .scrollbar) {
            bar = n.bounds;
        };
        var details: usize = 0;
        for (f.semantics.nodes.items) |n| if (n.role == .label and std.mem.eql(u8, n.label, "Ctrl+Alt+Down")) {
            details += 1;
            if (bar) |b| try testing.expect(n.bounds.x + n.bounds.w <= b.x);
        };
        try f.end();
        try testing.expect(details > 0);
    }
}

test "#832: opening with text puts the caret at its end; typing appends" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.opening_text = ">";
    try x.frame();
    try testing.expectEqualStrings(">", x.query.items);
    t_ui.typeText(&x.t.ui, "of");
    try x.frame();
    try testing.expectEqualStrings(">of", x.query.items);
}

test "#832: match_from ranks on the rest of the query and highlights only within the labels" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.opening_text = ">";
    x.match_from = 1;
    try x.frame();
    t_ui.typeText(&x.t.ui, "pro");
    try x.frame();
    try testing.expectEqual(1, x.shown.items.len);
    try testing.expectEqualStrings("proof", x.shown.items[0]);
    try testing.expectEqual(3, x.lit); // p, r and o, not ">"
}

test "#832: a match_from past the query's end lists every item" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.opening_text = "x";
    x.match_from = 5;
    try x.frame();
    try x.frame();
    try testing.expectEqual(commands.len, x.shown.items.len);
}

test "#832: a change before match_from alone keeps the highlighted row; one after it starts again at the first" {
    var x: Fixture = undefined;
    try x.init();
    defer x.deinit();
    x.opening_text = ">";
    x.match_from = 1;
    x.initial = 3;
    try x.frame();
    try testing.expectEqual(3, x.highlighted);
    // The prefix edited (a mode switch the app reads): ">" to "#".
    t_ui.key(&x.t.ui, .home);
    t_ui.key(&x.t.ui, .delete);
    t_ui.typeText(&x.t.ui, "#");
    try x.frame();
    try testing.expectEqualStrings("#", x.query.items);
    try testing.expectEqual(3, x.highlighted);
    t_ui.key(&x.t.ui, .end);
    t_ui.typeText(&x.t.ui, "s");
    try x.frame();
    try testing.expectEqual(0, x.highlighted);
}
