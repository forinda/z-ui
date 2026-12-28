// SPDX-License-Identifier: MIT

//! AT-SPI2's roles and states, by number, and how zui's semantic roles
//! and states map onto them.
//!
//! A screen reader asks each object for its role (`GetRole`, a number of
//! `AtspiRole`) and its states (`GetState`, a set of `AtspiStateType`
//! numbers as two 32-bit words). zui's roles follow WAI-ARIA's, so each
//! maps as GTK 4 maps the ARIA role it was named after
//! (gtk/a11y/gtkatspiutils.c, `gtk_accessible_role_to_atspi_role`).
//! Role names are libatspi's (`atspi_role_get_name`), in English.
//!
//! Spec: https://gitlab.gnome.org/GNOME/at-spi2-core/-/blob/main/atspi/atspi-constants.h
//! (`AtspiRole`, `AtspiStateType`; the numbers are the enums' order).

const std = @import("std");
const semantics = @import("../../core/semantics.zig");

/// The AT-SPI roles zui answers with (`AtspiRole`; numbers from
/// atspi-constants.h).
pub const Role = enum(u32) {
    check_box = 7,
    column_header = 10,
    combo_box = 11,
    dialog = 16,
    frame = 23,
    image = 27,
    label = 29,
    list = 31,
    list_item = 32,
    menu = 33,
    menu_bar = 34,
    menu_item = 35,
    page_tab = 37,
    page_tab_list = 38,
    progress_bar = 42,
    button = 43,
    radio_button = 44,
    scroll_bar = 48,
    scroll_pane = 49,
    separator = 50,
    slider = 51,
    spin_button = 52,
    status_bar = 54,
    table = 55,
    table_cell = 56,
    text = 61,
    toggle_button = 62,
    tool_tip = 64,
    application = 75,
    table_row = 90,
    tree_item = 91,
    tree = 65,
    link = 88,
    heading = 83,
    tool_bar = 63,
    alert = 2,
    panel = 39,
    password_text = 40,
    entry = 79,
    document_text = 94,
    grouping = 99,
    @"switch" = 130,
    landmark = 110,

    /// The role's name as libatspi gives it (`atspi_role_get_name`):
    /// English, lower case, words apart.
    pub fn name(r: Role) []const u8 {
        return switch (r) {
            .check_box => "check box",
            .column_header => "column header",
            .combo_box => "combo box",
            .menu_bar => "menu bar",
            .menu_item => "menu item",
            .page_tab => "page tab",
            .page_tab_list => "page tab list",
            .landmark => "landmark",
            .progress_bar => "progress bar",
            .radio_button => "radio button",
            .scroll_bar => "scroll bar",
            .scroll_pane => "scroll pane",
            .spin_button => "spin button",
            .status_bar => "status bar",
            .table_cell => "table cell",
            .tool_tip => "tool tip",
            .table_row => "table row",
            .document_text => "document text",
            .list_item => "list item",
            .tree_item => "tree item",
            .tool_bar => "tool bar",
            .toggle_button => "toggle button",
            .password_text => "password text",
            .entry => "entry",
            .dialog, .frame, .image, .label, .list, .menu, .button, .separator, .slider, .table, .text, .application, .grouping, .@"switch", .tree, .link, .alert, .panel, .heading => @tagName(r),
        };
    }
};

/// The AT-SPI role for a zui role, as GTK maps the ARIA role it is named
/// after. Where ARIA has none (`scroll_view`), the AT-SPI role of the
/// same name.
pub fn of(role: semantics.Role) Role {
    return switch (role) {
        .window => .frame,
        .group => .grouping,
        .label => .label,
        .heading => .heading,
        .button => .button,
        .checkbox => .check_box,
        .text_input => .text, // ARIA textbox; single-line comes as a state
        .document => .document_text,
        .scroll_view => .scroll_pane,
        .scrollbar => .scroll_bar,
        .list => .list,
        .list_item => .list_item,
        .image => .image,
        .separator => .separator,
        .@"switch" => .@"switch",
        .radio => .radio_button,
        .slider => .slider,
        .progressbar => .progress_bar,
        .tab_list => .page_tab_list,
        .tab => .page_tab,
        .status => .status_bar,
        .menubar => .menu_bar,
        .menu => .menu,
        .menuitem => .menu_item,
        .combobox => .combo_box,
        .dialog => .dialog,
        .tooltip => .tool_tip,
        .spinbutton => .spin_button,
        .grid => .table,
        .row => .table_row,
        .columnheader => .column_header,
        .gridcell => .table_cell,
        .tree => .tree,
        .treeitem => .tree_item,
        .link => .link,
        .toolbar => .tool_bar,
        .alert => .alert,
        .tab_panel => .panel,
        .region => .landmark, // as GTK's GTK_ACCESSIBLE_ROLE_REGION
        .radio_group => .grouping,
        .toggle_button => .toggle_button,
        .password_input => .password_text, // as GTK's password entry
        .search_input => .entry, // as GTK's search entry
    };
}

/// The action a node offers screen readers (AT-SPI's Action interface):
/// what `DoAction` does to it, said in GTK's words (gtk/a11y/gtkatspiaction.c).
pub const Action = struct {
    /// The action's name, for programs: "click", "toggle", "press".
    name: []const u8,
    /// Its name for people.
    localized: []const u8,
    description: []const u8,
};

/// The action a node of `role` offers; null for none. Every one is a
/// click on the widget: "toggle" for what a click checks, "press" for
/// what it opens, "click" for the rest.
pub fn actionOf(role: semantics.Role) ?Action {
    const click = "click";
    return switch (role) {
        .button => .{ .name = click, .localized = "Click", .description = "Clicks the button" },
        .toggle_button => .{ .name = click, .localized = "Click", .description = "Toggles the button" },
        .checkbox => .{ .name = "toggle", .localized = "Toggle", .description = "Toggles the check box" },
        .@"switch" => .{ .name = "toggle", .localized = "Toggle", .description = "Toggles the switch" },
        .radio => .{ .name = click, .localized = "Click", .description = "Selects the option" },
        .tab => .{ .name = click, .localized = "Click", .description = "Shows the tab" },
        .menuitem => .{ .name = click, .localized = "Click", .description = "Activates the menu item" },
        .list_item, .treeitem, .row => .{ .name = click, .localized = "Click", .description = "Selects the row" },
        .columnheader => .{ .name = click, .localized = "Click", .description = "Sorts by the column" },
        .combobox => .{ .name = "press", .localized = "Press", .description = "Opens the choices" },
        .link => .{ .name = click, .localized = "Click", .description = "Follows the link" },
        else => null,
    };
}

/// AT-SPI states (`AtspiStateType`; numbers from atspi-constants.h): bit
/// positions in the set `GetState` answers.
pub const State = enum(u6) {
    active = 1,
    busy = 3,
    checked = 4,
    editable = 7,
    enabled = 8,
    expandable = 9,
    expanded = 10,
    focusable = 11,
    focused = 12,
    horizontal = 14,
    modal = 16,
    multi_line = 17,
    pressed = 20,
    resizable = 21,
    selectable = 22,
    selected = 23,
    sensitive = 24,
    showing = 25,
    single_line = 26,
    vertical = 29,
    visible = 30,
    required = 33,
    invalid_entry = 36,
    selectable_text = 38,
    checkable = 41,
    has_popup = 42,
    read_only = 43,
};

/// A state set as `GetState` sends it: two 32-bit words, state n at bit
/// n % 32 of word n / 32.
pub const States = struct {
    words: [2]u32 = .{ 0, 0 },

    /// Adds `s`.
    pub fn add(set: *States, s: State) void {
        const n = @backingInt(s);
        set.words[n / 32] |= @as(u32, 1) << @intCast(n % 32);
    }

    /// Puts `s` in the set if `on`, else takes it out.
    pub fn put(set: *States, s: State, on: bool) void {
        const n = @backingInt(s);
        const bit = @as(u32, 1) << @intCast(n % 32);
        if (on) set.words[n / 32] |= bit else set.words[n / 32] &= ~bit;
    }

    /// Whether `s` is in the set.
    pub fn has(set: States, s: State) bool {
        const n = @backingInt(s);
        return set.words[n / 32] & (@as(u32, 1) << @intCast(n % 32)) != 0;
    }
};

/// The states of a node of role `role` in state `state`, `bounds` wide
/// and tall (orientation of sliders and bars): visible (only what is
/// built is in the tree), showing unless clipped out of view, enabled
/// and sensitive unless disabled, focusable for controls, selectable for
/// rows and tabs, and what `state` says in AT-SPI's words: checkable
/// with checked or `checkable`, expandable with expanded or
/// `expandable`, as GTK gives them.
pub fn statesOf(role: semantics.Role, state: semantics.State, w: f32, h: f32) States {
    var set: States = .{};
    set.add(.visible);
    if (!state.clipped) set.add(.showing);
    if (!state.disabled) {
        set.add(.enabled);
        set.add(.sensitive);
    }
    if (state.focused) set.add(.focused);
    if (state.pressed) set.add(.pressed);
    if (state.invalid) set.add(.invalid_entry);
    if (state.required) set.add(.required);
    if (state.busy) set.add(.busy);
    if (state.has_popup) set.add(.has_popup);
    switch (role) {
        .button, .toggle_button, .slider, .list, .tree, .grid, .combobox => set.add(.focusable),
        .checkbox, .@"switch", .radio => {
            set.add(.focusable);
            set.add(.checkable);
        },
        .tab, .menuitem, .link => set.add(.focusable),
        .text_input, .document, .spinbutton, .password_input, .search_input => {
            set.add(.focusable);
            set.add(.selectable_text);
            if (state.read_only) set.add(.read_only) else set.add(.editable);
            set.add(if (state.multiline or role == .document) .multi_line else .single_line);
        },
        .dialog => set.add(.modal),
        else => {},
    }
    // As GTK: a state the widget says it can have makes the "-able"
    // state, whether it's on or not.
    switch (role) {
        .tab, .list_item, .treeitem, .row, .gridcell => set.add(.selectable),
        else => {},
    }
    if (state.selected) set.add(.selected);
    if (state.checkable) set.add(.checkable);
    if (state.checked) {
        set.add(.checkable);
        set.add(.checked);
    }
    if (state.expandable or state.expanded or role == .combobox) set.add(.expandable);
    if (state.expanded) set.add(.expanded);
    switch (role) {
        .slider, .scrollbar, .progressbar, .separator => set.add(if (w >= h) .horizontal else .vertical),
        else => {},
    }
    return set;
}

/// The action of node `n`: its role's (`actionOf`); a grid cell with
/// an id (a calendar's day) clicks to select, a table's cells (no id)
/// have none.
pub fn actionOfNode(n: semantics.Node) ?Action {
    if (n.role == .gridcell) return if (n.id != .none) .{ .name = "click", .localized = "Click", .description = "Selects the cell" } else null;
    return actionOf(n.role);
}

/// The states of node `n`: `statesOf` its role, state and size; a
/// combobox with a caret is typed in (an editable combobox, ARIA 1.2's
/// combobox on a textbox): editable single-line text too, as Firefox
/// and Chromium give it. A grid cell with an id (a calendar's day) is
/// focusable; a table's cells, described without one, are not.
pub fn nodeStates(n: semantics.Node) States {
    var set = statesOf(n.role, n.state, n.bounds.w, n.bounds.h);
    // A grid cell with an id (a calendar's day): the grid's keyboard
    // day. An image whose widget takes the focus (an image view, a
    // preview): a Tab stop.
    if ((n.role == .gridcell and n.id != .none) or (n.role == .image and n.state.takes_focus)) set.add(.focusable);
    if (n.role == .combobox and n.caret != null) {
        set.add(.selectable_text);
        set.add(.single_line);
        set.add(if (n.state.read_only) .read_only else .editable);
    }
    return set;
}

const testing = std.testing;

test "every zui role maps to the AT-SPI role GTK gives its ARIA role" {
    // role, AT-SPI number, name: one row per zui role.
    const Row = struct { semantics.Role, u32, []const u8 };
    const table = [_]Row{
        .{ .window, 23, "frame" },
        .{ .group, 99, "grouping" },
        .{ .label, 29, "label" },
        .{ .heading, 83, "heading" },
        .{ .button, 43, "button" },
        .{ .checkbox, 7, "check box" },
        .{ .text_input, 61, "text" },
        .{ .document, 94, "document text" },
        .{ .scroll_view, 49, "scroll pane" },
        .{ .scrollbar, 48, "scroll bar" },
        .{ .list, 31, "list" },
        .{ .list_item, 32, "list item" },
        .{ .image, 27, "image" },
        .{ .separator, 50, "separator" },
        .{ .@"switch", 130, "switch" },
        .{ .radio, 44, "radio button" },
        .{ .slider, 51, "slider" },
        .{ .progressbar, 42, "progress bar" },
        .{ .region, 110, "landmark" },
        .{ .tab_list, 38, "page tab list" },
        .{ .tab, 37, "page tab" },
        .{ .status, 54, "status bar" },
        .{ .menubar, 34, "menu bar" },
        .{ .menu, 33, "menu" },
        .{ .menuitem, 35, "menu item" },
        .{ .combobox, 11, "combo box" },
        .{ .dialog, 16, "dialog" },
        .{ .tooltip, 64, "tool tip" },
        .{ .spinbutton, 52, "spin button" },
        .{ .grid, 55, "table" },
        .{ .row, 90, "table row" },
        .{ .columnheader, 10, "column header" },
        .{ .gridcell, 56, "table cell" },
        .{ .tree, 65, "tree" },
        .{ .treeitem, 91, "tree item" },
        .{ .link, 88, "link" },
        .{ .toolbar, 63, "tool bar" },
        .{ .alert, 2, "alert" },
        .{ .tab_panel, 39, "panel" },
        .{ .radio_group, 99, "grouping" },
        .{ .toggle_button, 62, "toggle button" },
        .{ .password_input, 40, "password text" },
        .{ .search_input, 79, "entry" },
    };
    // A role added to zui must be added here too.
    try testing.expectEqual(@typeInfo(semantics.Role).@"enum".field_names.len, table.len);
    for (table, 0..) |row, i| {
        try testing.expectEqual(@as(semantics.Role, @fromBackingInt(@intCast(i))), row[0]);
        try testing.expectEqual(row[1], @backingInt(of(row[0])));
        try testing.expectEqualStrings(row[2], of(row[0]).name());
    }
    try testing.expectEqualStrings("application", Role.application.name());
}

test "state sets are two words, state n at bit n" {
    var s: States = .{};
    s.add(.enabled); // 8
    s.add(.read_only); // 43
    try testing.expectEqual([2]u32{ 1 << 8, 1 << 11 }, s.words);
    try testing.expect(s.has(.read_only));
    try testing.expect(!s.has(.focused));
}

test "states follow the node's role and state" {
    const button = statesOf(.button, .{ .focused = true, .pressed = true }, 10, 10);
    for ([_]State{ .visible, .showing, .enabled, .sensitive, .focusable, .focused, .pressed }) |s| try testing.expect(button.has(s));

    const off = statesOf(.button, .{ .disabled = true }, 10, 10);
    try testing.expect(!off.has(.enabled) and !off.has(.sensitive) and off.has(.focusable));

    const check = statesOf(.checkbox, .{ .checked = true }, 10, 10);
    try testing.expect(check.has(.checkable) and check.has(.checked));
    try testing.expect(!statesOf(.radio, .{}, 10, 10).has(.checked));

    const field = statesOf(.text_input, .{ .invalid = true }, 100, 20);
    try testing.expect(field.has(.editable) and field.has(.single_line) and field.has(.invalid_entry) and !field.has(.multi_line));
    try testing.expect(statesOf(.text_input, .{ .required = true }, 100, 20).has(.required));
    try testing.expect(!field.has(.required));
    const area = statesOf(.text_input, .{ .multiline = true, .read_only = true }, 100, 100);
    try testing.expect(area.has(.read_only) and area.has(.multi_line) and !area.has(.editable));
    try testing.expect(statesOf(.document, .{}, 1, 1).has(.multi_line));
    const password = statesOf(.password_input, .{}, 100, 20);
    try testing.expect(password.has(.editable) and password.has(.single_line) and password.has(.focusable));

    const item = statesOf(.menuitem, .{ .expanded = true }, 10, 10);
    try testing.expect(item.has(.expandable) and item.has(.expanded));
    const combo = statesOf(.combobox, .{}, 10, 10);
    try testing.expect(combo.has(.expandable) and !combo.has(.expanded));

    try testing.expect(statesOf(.slider, .{}, 100, 10).has(.horizontal));
    try testing.expect(statesOf(.scrollbar, .{}, 10, 100).has(.vertical));
    try testing.expect(statesOf(.dialog, .{}, 10, 10).has(.modal));
    try testing.expect(!statesOf(.label, .{}, 10, 10).has(.focusable));
}

test "review of #480: a selected list row or table row is selected" {
    for ([_]semantics.Role{ .list_item, .row }) |r| {
        const on = statesOf(r, .{ .selected = true }, 10, 10);
        try testing.expect(on.has(.selectable) and on.has(.selected));
        const off = statesOf(r, .{}, 10, 10);
        try testing.expect(off.has(.selectable) and !off.has(.selected));
    }
}

test "selected, checkable, popups and busy: what GTK says for the ARIA states" {
    // Selected: tabs, list and tree rows, table rows; selectable either way.
    for ([_]semantics.Role{ .tab, .list_item, .treeitem, .row }) |r| {
        const on = statesOf(r, .{ .selected = true }, 10, 10);
        try testing.expect(on.has(.selectable) and on.has(.selected) and !on.has(.checked));
        try testing.expect(!statesOf(r, .{}, 10, 10).has(.selected));
    }
    // A menu item that can show a check says so, checked or not; one
    // that can't, doesn't.
    const unchecked = statesOf(.menuitem, .{ .checkable = true }, 10, 10);
    try testing.expect(unchecked.has(.checkable) and !unchecked.has(.checked));
    const checked = statesOf(.menuitem, .{ .checkable = true, .checked = true }, 10, 10);
    try testing.expect(checked.has(.checkable) and checked.has(.checked));
    try testing.expect(!statesOf(.menuitem, .{}, 10, 10).has(.checkable));
    // A closed submenu owner or tree folder: expandable, not expanded.
    const closed = statesOf(.menuitem, .{ .expandable = true, .has_popup = true }, 10, 10);
    try testing.expect(closed.has(.expandable) and closed.has(.has_popup) and !closed.has(.expanded));
    try testing.expect(!statesOf(.treeitem, .{}, 10, 10).has(.expandable));
    try testing.expect(statesOf(.group, .{ .busy = true }, 10, 10).has(.busy));
    try testing.expect(statesOf(.treeitem, .{}, 10, 10).has(.focusable) == false);
    try testing.expect(statesOf(.tree, .{}, 10, 10).has(.focusable));
}

test "#465: a tree row clicks to select, as a list row does" {
    try testing.expectEqualStrings("Selects the row", actionOf(.treeitem).?.description);
    try testing.expectEqual(null, actionOf(.tree));
}

test "a link is focusable and clicks to follow" {
    try testing.expect(statesOf(.link, .{}, 10, 10).has(.focusable));
    try testing.expectEqualStrings("click", actionOf(.link).?.name);
}

test "#884: an image whose widget takes the focus (an image view, a preview) is focusable; one with only an id isn't" {
    var view: semantics.Node = .{ .id = @import("../../core/id.zig").Id.of(.none, @src(), 1), .role = .image, .label = "p", .value = "", .state = .{ .takes_focus = true }, .parent = null, .depth = 0, .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 } };
    try testing.expect(nodeStates(view).has(.focusable));
    view.state.takes_focus = false; // an id for a relation alone (#920 review)
    try testing.expect(!nodeStates(view).has(.focusable));
}

test "#431: a grid cell clicks to select, and one with an id (a calendar's day) is focusable" {
    const day: semantics.Node = .{ .id = @import("../../core/id.zig").Id.of(.none, @src(), 1), .role = .gridcell, .label = "", .value = "", .state = .{}, .parent = null, .depth = 0, .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 } };
    try testing.expect(nodeStates(day).has(.focusable));
    try testing.expectEqualStrings("click", actionOfNode(day).?.name);
    try testing.expectEqualStrings("Selects the cell", actionOfNode(day).?.description);
    // A table's cell, or a calendar's other month's: no id, no click.
    var plain = day;
    plain.id = .none;
    try testing.expect(!nodeStates(plain).has(.focusable));
    try testing.expectEqual(null, actionOfNode(plain));
    try testing.expectEqual(null, actionOf(.gridcell));
    // Other roles as `actionOf`.
    plain.role = .button;
    try testing.expectEqualStrings("click", actionOfNode(plain).?.name);
}
