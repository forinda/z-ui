// SPDX-License-Identifier: MIT

//! #331: the semantic tree as Microsoft UI Automation sees it, the parts that build everywhere (tested on any
//! system): each node's control type and patterns, stable keys for its elements (`Snapshot`), the tree's walks
//! (parent, siblings, children) and hit testing. `uia_provider.zig` hands these out as COM objects on Windows.
//!
//! A node's key is its widget id; one without an id is its nearest keyed ancestor's key and its place among that
//! one's children, hashed: so an element a screen reader holds is found again in the next frame's tree while
//! that node is built there, and gone (`UIA_E_ELEMENTNOTAVAILABLE`) once it isn't.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-controltypesoverview,
//! https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-controlpatternsoverview,
//! https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-automation-element-propids

const std = @import("std");
const utf8 = @import("../../text/utf8.zig");
const semantics = @import("../../core/semantics.zig");
const Node = semantics.Node;
const Role = semantics.Role;

/// What a screen reader asked of an element, done by `Ui.run` through the app's input, as AT-SPI's requests are.
pub const Request = union(enum) {
    /// Invoke, Toggle: a left click at this point, in the window's pixels.
    click: struct { x: f32, y: f32 },
    /// SetFocus: the keyboard focus to this widget (`Frame.focus`).
    focus: semantics.Id,
    /// RangeValue's SetValue: the widget takes this value in the next frame (`Frame.requestedValue`).
    value: struct { id: semantics.Id, to: f64 },
};

/// A click at the middle of a node as it's shown.
pub fn clickOf(n: *const Node) Request {
    const r = n.shown orelse n.bounds;
    return .{ .click = .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 } };
}

/// UI Automation's control type ids (`UIA_*ControlTypeId`).
pub const ControlType = enum(i32) {
    button = 50000,
    check_box = 50002,
    combo_box = 50003,
    edit = 50004,
    hyperlink = 50005,
    image = 50006,
    list_item = 50007,
    list = 50008,
    menu = 50009,
    menu_bar = 50010,
    menu_item = 50011,
    progress_bar = 50012,
    radio_button = 50013,
    scroll_bar = 50014,
    slider = 50015,
    spinner = 50016,
    status_bar = 50017,
    tab = 50018,
    tab_item = 50019,
    text = 50020,
    tool_bar = 50021,
    tool_tip = 50022,
    tree = 50023,
    tree_item = 50024,
    group = 50026,
    data_grid = 50028,
    data_item = 50029,
    document = 50030,
    window = 50032,
    pane = 50033,
    header_item = 50035,
    separator = 50038,
};

/// A role's control type, as Windows' own controls are typed (and Chromium maps ARIA's roles).
pub fn controlTypeOf(role: Role) ControlType {
    return switch (role) {
        .window, .dialog => .window,
        .group, .region, .radio_group, .alert => .group,
        .label, .heading, .status => .text,
        .button, .toggle_button => .button,
        .checkbox, .@"switch" => .check_box,
        .text_input, .password_input, .search_input => .edit,
        .document => .document,
        .scroll_view, .tab_panel => .pane,
        .scrollbar => .scroll_bar,
        .list => .list,
        .list_item => .list_item,
        .image => .image,
        .separator => .separator,
        .radio => .radio_button,
        .slider => .slider,
        .progressbar => .progress_bar,
        .tab_list => .tab,
        .tab => .tab_item,
        .menubar => .menu_bar,
        .menu => .menu,
        .menuitem => .menu_item,
        .combobox => .combo_box,
        .tooltip => .tool_tip,
        .spinbutton => .spinner,
        .grid => .data_grid,
        .row => .data_item,
        .columnheader => .header_item,
        .gridcell => .data_item,
        .tree => .tree,
        .treeitem => .tree_item,
        .link => .hyperlink,
        .toolbar => .tool_bar,
    };
}

/// The control patterns a node offers.
pub const Patterns = struct {
    /// `IInvokeProvider`: pressed, as a click at its middle.
    invoke: bool = false,
    /// `IToggleProvider`: turned, as a click.
    toggle: bool = false,
    /// `IValueProvider`: its value as text.
    value: bool = false,
    /// `IRangeValueProvider`: a number in a range, set as a screen reader's value (`Frame.requestedValue`).
    range: bool = false,
    /// #1080: `ITextProvider`: a field's text by unit, its caret and selection.
    text: bool = false,
    /// #1080: `ISelectionProvider`: a list, tab strip, radio group, tree or grid's chosen items.
    selection: bool = false,
    /// #1080: `ISelectionItemProvider`: one of those items, chosen as a click.
    selection_item: bool = false,
};

/// #1080: what holds items one chooses among.
pub fn isSelectionContainer(role: Role) bool {
    return switch (role) {
        .list, .tab_list, .radio_group, .tree, .grid => true,
        else => false,
    };
}

/// #1080: an item one chooses: a row, a tab, a radio, a tree item; a grid's cell with an id (a calendar's day).
pub fn isSelectionItem(n: *const Node) bool {
    return switch (n.role) {
        .list_item, .tab, .radio, .treeitem => true,
        .gridcell => n.id != .none,
        else => false,
    };
}

/// #1080: an item chosen: selected, or a radio checked.
pub fn isSelected(n: *const Node) bool {
    return n.state.selected or (n.role == .radio and n.state.checked);
}

/// A press of node `i` as a click at its middle, or null where the click wouldn't reach it: its middle not a
/// finite point, or what's on top there not it nor inside it (a dialog over it, clipped away), as AT-SPI's
/// `DoAction` refuses one.
pub fn pressOf(s: *const Snapshot, i: u32) ?Request {
    if (i >= s.nodes.len) return null;
    const n = &s.nodes[i];
    if (n.state.clipped) return null;
    const c = clickOf(n);
    if (!std.math.isFinite(c.click.x) or !std.math.isFinite(c.click.y)) return null;
    var at = s.at(c.click.x, c.click.y);
    while (at) |hit| : (at = s.nodes[hit].parent) {
        if (hit == i) return c;
    }
    return null;
}

/// Review of #331: a toggle's state: a toggle button's in `pressed`, the rest's in `checked`.
pub fn isOn(n: *const Node) bool {
    return if (n.role == .toggle_button) n.state.pressed else n.state.checked;
}

/// UTF-8 (bad bytes U+FFFD) as UTF-16, line endings as they are: the text elements and ranges give.
pub fn wide(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u16 {
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const d = utf8.decode(text[i..]);
        i += d.len;
        if (d.cp >= 0x10000) {
            const v = d.cp - 0x10000;
            try out.append(gpa, @intCast(0xD800 + (v >> 10)));
            try out.append(gpa, @intCast(0xDC00 + (v & 0x3FF)));
        } else try out.append(gpa, @intCast(d.cp));
    }
    return out.toOwnedSlice(gpa);
}

/// What `n` offers. A toggle and Invoke are never both on one element (Windows' own check boxes offer Toggle alone).
pub fn patternsOf(n: *const Node) Patterns {
    const toggles = n.state.checkable or switch (n.role) {
        .checkbox, .@"switch", .toggle_button => true,
        else => false,
    };
    const item = isSelectionItem(n);
    const presses = switch (n.role) {
        .button, .link, .menuitem => true,
        .gridcell => n.id != .none,
        else => false,
    };
    return .{
        .toggle = toggles,
        .invoke = presses and !toggles,
        .value = switch (n.role) {
            .text_input, .password_input, .search_input, .combobox => true,
            else => false,
        },
        .range = n.range != null,
        .text = switch (n.role) {
            .text_input, .password_input, .search_input => true,
            .combobox => n.caret != null,
            else => false,
        },
        .selection = isSelectionContainer(n.role),
        .selection_item = item and !toggles,
    };
}

/// A node's Value pattern can't be set: zui takes text only from the keyboard and input methods.
// ponytail: no `SetValue` of text yet; a text request (`Frame` typing a value in) if screen readers need it.
pub fn valueReadOnly(n: *const Node) bool {
    _ = n;
    return true;
}

/// Its range can't be set by a screen reader: a progress bar's, a scrollbar's.
pub fn rangeReadOnly(n: *const Node) bool {
    return n.state.disabled or n.state.read_only or switch (n.role) {
        .progressbar, .scrollbar => true,
        else => false,
    };
}

/// Text Narrator reads as the element's name: its label, else a label's or heading's value.
pub fn nameOf(n: *const Node) []const u8 {
    return n.label;
}

/// The key of a node without an id: its nearest keyed ancestor's and its place among that one's children.
fn mixKey(parent: u64, place: u32) u64 {
    var h: std.hash.Wyhash = .init(0x2a);
    h.update(std.mem.asBytes(&parent));
    h.update(std.mem.asBytes(&place));
    const k = h.final();
    return if (k == 0) 1 else k;
}

/// A frame's tree, copied so it outlives the frame, with each node's key and its relatives' indexes.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []Node = &.{},
    keys: []u64 = &.{},
    first_child: []?u32 = &.{},
    last_child: []?u32 = &.{},
    next: []?u32 = &.{},
    prev: []?u32 = &.{},
    by_key: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// The window's title, the root element's name.
    title: []const u8 = "",
    /// The tops: nodes with no parent.
    first_top: ?u32 = null,
    last_top: ?u32 = null,

    pub fn init(gpa: std.mem.Allocator) Snapshot {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(s: *Snapshot) void {
        s.arena.deinit();
    }

    /// `nodes` (in tree order, parents before children) and `title` copied in, replacing what it held.
    pub fn take(s: *Snapshot, nodes: []const Node, title: []const u8) error{OutOfMemory}!void {
        _ = s.arena.reset(.retain_capacity);
        s.by_key = .empty;
        const a = s.arena.allocator();
        const n = nodes.len;
        s.nodes = try a.alloc(Node, n);
        s.keys = try a.alloc(u64, n);
        s.first_child = try a.alloc(?u32, n);
        s.last_child = try a.alloc(?u32, n);
        s.next = try a.alloc(?u32, n);
        s.prev = try a.alloc(?u32, n);
        s.title = try a.dupe(u8, title);
        s.first_top = null;
        s.last_top = null;
        @memset(s.first_child, null);
        @memset(s.last_child, null);
        @memset(s.next, null);
        @memset(s.prev, null);
        try s.by_key.ensureTotalCapacity(a, @intCast(n));
        // How many children each node (and the tops, at `n`) has had so far: an id-less node's place.
        const places = try a.alloc(u32, n + 1);
        @memset(places, 0);
        for (nodes, 0..) |src, i| {
            var c = src;
            c.label = try a.dupe(u8, src.label);
            c.value = try a.dupe(u8, src.value);
            c.description = try a.dupe(u8, src.description);
            c.shortcut = try a.dupe(u8, src.shortcut);
            c.window = null; // a large text's part: the Text pattern's (#1080)
            // A parent that isn't an earlier node (a hostile or broken tree): a top.
            const parent: ?u32 = if (src.parent) |p| (if (p < i) p else null) else null;
            c.parent = parent;
            s.nodes[i] = c;
            const slot: usize = parent orelse n;
            const place = places[slot];
            places[slot] += 1;
            var key: u64 = @backingInt(src.id);
            if (key == 0 or s.by_key.contains(key)) key = mixKey(if (parent) |p| s.keys[p] else 0, place);
            while (s.by_key.contains(key)) key = mixKey(key, place);
            s.keys[i] = key;
            s.by_key.putAssumeCapacity(key, @intCast(i));
            const idx: u32 = @intCast(i);
            if (parent) |p| {
                if (s.last_child[p]) |l| {
                    s.next[l] = idx;
                    s.prev[i] = l;
                } else s.first_child[p] = idx;
                s.last_child[p] = idx;
            } else {
                if (s.last_top) |l| {
                    s.next[l] = idx;
                    s.prev[i] = l;
                } else s.first_top = idx;
                s.last_top = idx;
            }
        }
    }

    /// The node an element names, if it's still in the tree.
    pub fn find(s: *const Snapshot, key: u64) ?u32 {
        return s.by_key.get(key);
    }

    /// The node focused, if any.
    pub fn focused(s: *const Snapshot) ?u32 {
        var found: ?u32 = null;
        for (s.nodes, 0..) |n, i| if (n.state.focused) {
            found = @intCast(i);
        };
        return found;
    }

    /// The node at a point in the window's pixels: the topmost layer's, deepest there, the later of equals; a
    /// node wholly clipped is never hit.
    pub fn at(s: *const Snapshot, x: f32, y: f32) ?u32 {
        var best: ?u32 = null;
        for (s.nodes, 0..) |n, i| {
            if (n.state.clipped) continue;
            const r = n.shown orelse n.bounds;
            if (!(x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h)) continue;
            // Review of #331: within a layer the later built is painted over the earlier (a child after its
            // parent, a sibling branch after another), as input routing takes the last region registered.
            if (best) |b| if (n.layer < s.nodes[b].layer) continue;
            best = @intCast(i);
        }
        return best;
    }
};

/// #1080: the selection container holding item `i`: its nearest ancestor that is one.
pub fn containerOf(s: *const Snapshot, i: u32) ?u32 {
    var at = s.nodes[i].parent;
    while (at) |p| : (at = s.nodes[p].parent) {
        if (isSelectionContainer(s.nodes[p].role)) return p;
    }
    return null;
}

/// #1080: the items chosen in container `c` (not in a container inside it), in tree order, into `out` (at most
/// its length); how many.
pub fn selectedIn(s: *const Snapshot, c: u32, out: []u32) usize {
    var n: usize = 0;
    var i = c + 1;
    while (i < s.nodes.len and s.nodes[i].depth > s.nodes[c].depth) : (i += 1) {
        const it = &s.nodes[i];
        if (n == out.len) break;
        if (isSelectionItem(it) and isSelected(it) and containerOf(s, i) == c) {
            out[n] = i;
            n += 1;
        }
    }
    return n;
}

/// The changes between two frames UI Automation hears of for one element.
pub const Change = struct {
    name: bool = false,
    value: bool = false,
    toggle: bool = false,
    range: bool = false,
    enabled: bool = false,
    expanded: bool = false,
    /// #1080: a field's caret or selection moved.
    caret: bool = false,
    /// #1080: an item became chosen.
    selected: bool = false,
};

/// What changed for an element in both trees (`was` the last frame's node, `now` this one's).
pub fn changeOf(was: *const Node, now: *const Node) Change {
    return .{
        .name = !std.mem.eql(u8, was.label, now.label),
        .value = !std.mem.eql(u8, was.value, now.value),
        .toggle = isOn(was) != isOn(now),
        .range = if (was.range) |a| (if (now.range) |b| a.value != b.value else true) else now.range != null,
        .enabled = was.state.disabled != now.state.disabled,
        .expanded = was.state.expanded != now.state.expanded,
        .caret = !std.meta.eql(was.caret, now.caret),
        .selected = !isSelected(was) and isSelected(now),
    };
}

/// Whether the two trees hold the same elements in the same places: else the root's children are invalidated.
pub fn sameShape(a: *const Snapshot, b: *const Snapshot) bool {
    if (a.nodes.len != b.nodes.len) return false;
    for (a.keys, b.keys, a.nodes, b.nodes) |ka, kb, na, nb| {
        if (ka != kb or na.parent != nb.parent or na.role != nb.role) return false;
    }
    return true;
}

const testing = std.testing;

fn node(role: Role, id: u64, parent: ?u32, depth: u16, label: []const u8) Node {
    return .{ .id = @fromBackingInt(@intCast(id)), .role = role, .label = label, .value = "", .state = .{}, .bounds = .{ .x = 0, .y = 0, .w = 10, .h = 10 }, .parent = parent, .depth = depth };
}

test "#331: roles as UI Automation's control types; patterns by role and state" {
    try testing.expectEqual(ControlType.button, controlTypeOf(.button));
    try testing.expectEqual(ControlType.check_box, controlTypeOf(.checkbox));
    try testing.expectEqual(ControlType.edit, controlTypeOf(.password_input));
    try testing.expectEqual(ControlType.tab_item, controlTypeOf(.tab));
    try testing.expectEqual(ControlType.hyperlink, controlTypeOf(.link));
    try testing.expectEqual(ControlType.text, controlTypeOf(.heading));
    var b = node(.button, 1, null, 0, "OK");
    try testing.expect(patternsOf(&b).invoke and !patternsOf(&b).toggle);
    var t = node(.toggle_button, 2, null, 0, "Bold");
    try testing.expect(patternsOf(&t).toggle and !patternsOf(&t).invoke);
    var m = node(.menuitem, 3, null, 0, "Wrap");
    m.state.checkable = true;
    try testing.expect(patternsOf(&m).toggle and !patternsOf(&m).invoke);
    var s = node(.slider, 4, null, 0, "Volume");
    s.range = .{ .min = 0, .max = 100, .value = 40 };
    try testing.expect(patternsOf(&s).range and !rangeReadOnly(&s));
    var p = node(.progressbar, 0, null, 0, "Loading");
    p.range = .{ .min = 0, .max = 1, .value = 0.5 };
    try testing.expect(rangeReadOnly(&p));
    var f = node(.text_input, 5, null, 0, "Name");
    try testing.expect(patternsOf(&f).value and !patternsOf(&f).invoke);
    var l = node(.label, 0, null, 0, "Hi");
    try testing.expectEqual(Patterns{}, patternsOf(&l));
}

test "#331: a snapshot's walks, keys found again in the next frame, an id-less node by its place" {
    const gpa = testing.allocator;
    var s: Snapshot = .init(gpa);
    defer s.deinit();
    const first = [_]Node{
        node(.group, 10, null, 0, "Main"),
        node(.label, 0, 0, 1, "Title"),
        node(.button, 11, 0, 1, "OK"),
        node(.button, 12, 0, 1, "Cancel"),
        node(.status, 0, null, 0, "Ready"),
    };
    try s.take(&first, "Window");
    try testing.expectEqualStrings("Window", s.title);
    try testing.expectEqual(@as(?u32, 0), s.first_top);
    try testing.expectEqual(@as(?u32, 4), s.last_top);
    try testing.expectEqual(@as(?u32, 4), s.next[0]);
    try testing.expectEqual(@as(?u32, 1), s.first_child[0]);
    try testing.expectEqual(@as(?u32, 3), s.last_child[0]);
    try testing.expectEqual(@as(?u32, 2), s.next[1]);
    try testing.expectEqual(@as(?u32, 2), s.prev[3]);
    try testing.expectEqual(@as(u64, 11), s.keys[2]);
    const title_key = s.keys[1];
    // The next frame drops Cancel and adds a label after OK: the title keeps its key, OK its id, Cancel is gone.
    const second = [_]Node{
        node(.group, 10, null, 0, "Main"),
        node(.label, 0, 0, 1, "Title changed"),
        node(.button, 11, 0, 1, "OK"),
        node(.label, 0, 0, 1, "Note"),
    };
    var t: Snapshot = .init(gpa);
    defer t.deinit();
    try t.take(&second, "Window");
    try testing.expectEqual(@as(?u32, 1), t.find(title_key));
    try testing.expectEqual(@as(?u32, 2), t.find(11));
    try testing.expectEqual(@as(?u32, null), t.find(12));
    try testing.expect(!sameShape(&s, &t));
    try testing.expect(changeOf(&s.nodes[1], &t.nodes[1]).name);
    try testing.expect(!changeOf(&s.nodes[2], &t.nodes[2]).name);
}

test "#331: hostile trees: a parent not before its child is a top; ids twice keep apart; strings copied" {
    const gpa = testing.allocator;
    var s: Snapshot = .init(gpa);
    defer s.deinit();
    var label_buf = "OK".*;
    const nodes = [_]Node{
        node(.button, 7, 5, 1, &label_buf),
        node(.button, 7, 0, 1, "Again"),
        node(.button, 0, 1, 2, "Inside"),
    };
    try s.take(&nodes, "");
    label_buf[0] = 'X';
    try testing.expectEqualStrings("OK", s.nodes[0].label);
    try testing.expectEqual(@as(?u32, null), s.nodes[0].parent);
    try testing.expect(s.keys[0] != s.keys[1]);
    try testing.expectEqual(@as(?u32, 1), s.find(s.keys[1]));
    try testing.expectEqual(@as(?u32, 2), s.first_child[1]);
}

test "#331: hit testing: the topmost layer, the deepest node, never a clipped one" {
    const gpa = testing.allocator;
    var s: Snapshot = .init(gpa);
    defer s.deinit();
    var nodes = [_]Node{
        node(.group, 1, null, 0, "Base"),
        node(.button, 2, 0, 1, "Under"),
        node(.dialog, 3, null, 0, "Dialog"),
        node(.button, 4, 2, 1, "Hidden"),
    };
    nodes[0].bounds = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    nodes[1].bounds = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    nodes[2].bounds = .{ .x = 50, .y = 50, .w = 40, .h = 40 };
    nodes[2].layer = 1;
    nodes[3].bounds = .{ .x = 60, .y = 60, .w = 10, .h = 10 };
    nodes[3].layer = 1;
    nodes[3].state.clipped = true;
    try s.take(&nodes, "");
    try testing.expectEqual(@as(?u32, 1), s.at(15, 15));
    try testing.expectEqual(@as(?u32, 2), s.at(65, 65));
    try testing.expectEqual(@as(?u32, 0), s.at(40, 5));
    try testing.expectEqual(@as(?u32, null), s.at(200, 5));
}

test "#331: a snapshot out of memory leaves no leak" {
    const nodes = [_]Node{ node(.group, 1, null, 0, "A"), node(.button, 0, 0, 1, "B") };
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, ns: []const Node) !void {
            var s: Snapshot = .init(gpa);
            defer s.deinit();
            try s.take(ns, "T");
        }
    }.run, .{@as([]const Node, &nodes)});
}

test "#331 review: a press lands only where the node is on top: covered, clipped or off the window refused" {
    const gpa = testing.allocator;
    var s: Snapshot = .init(gpa);
    defer s.deinit();
    var nodes = [_]Node{
        node(.group, 1, null, 0, "Base"),
        node(.button, 2, 0, 1, "Under a dialog"),
        node(.button, 3, 0, 1, "Free"),
        node(.dialog, 4, null, 0, "Dialog"),
        node(.button, 5, 0, 1, "Off"),
    };
    nodes[0].bounds = .{ .x = 0, .y = 0, .w = 200, .h = 100 };
    nodes[1].bounds = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    nodes[2].bounds = .{ .x = 100, .y = 10, .w = 20, .h = 20 };
    nodes[3].bounds = .{ .x = 0, .y = 0, .w = 50, .h = 50 };
    nodes[3].layer = 1;
    nodes[4].bounds = .{ .x = 0, .y = 0, .w = std.math.inf(f32), .h = 10 };
    try s.take(&nodes, "");
    try testing.expectEqual(@as(?Request, null), pressOf(&s, 1));
    const free = pressOf(&s, 2).?;
    try testing.expectEqual(@as(f32, 110), free.click.x);
    try testing.expectEqual(@as(?Request, null), pressOf(&s, 4));
}

test "#1080: selection containers and their chosen items; items choose, not invoke; fields have text" {
    const gpa = testing.allocator;
    var s: Snapshot = .init(gpa);
    defer s.deinit();
    var nodes = [_]Node{
        node(.tab_list, 1, null, 0, "Tabs"),
        node(.tab, 2, 0, 1, "One"),
        node(.tab, 3, 0, 1, "Two"),
        node(.list, 4, 2, 2, "Inner list"),
        node(.list_item, 5, 3, 3, "Row"),
        node(.radio_group, 6, null, 0, "Size"),
        node(.radio, 7, 5, 1, "Small"),
    };
    nodes[2].state.selected = true;
    nodes[4].state.selected = true;
    nodes[6].state.checked = true;
    try s.take(&nodes, "");
    try testing.expect(patternsOf(&s.nodes[0]).selection);
    const tab = patternsOf(&s.nodes[1]);
    try testing.expect(tab.selection_item and !tab.invoke);
    try testing.expectEqual(@as(?u32, 0), containerOf(&s, 1));
    try testing.expectEqual(@as(?u32, 3), containerOf(&s, 4));
    var out: [4]u32 = undefined;
    try testing.expectEqual(@as(usize, 1), selectedIn(&s, 0, &out));
    try testing.expectEqual(@as(u32, 2), out[0]);
    try testing.expectEqual(@as(usize, 1), selectedIn(&s, 5, &out));
    try testing.expectEqual(@as(u32, 6), out[0]);
    try testing.expectEqual(@as(usize, 0), selectedIn(&s, 0, out[0..0]));
    var f = node(.text_input, 8, null, 0, "Name");
    try testing.expect(patternsOf(&f).text);
    var c = node(.combobox, 9, null, 0, "Country");
    try testing.expect(!patternsOf(&c).text);
    c.caret = .{ .at = 0, .anchor = 0 };
    try testing.expect(patternsOf(&c).text);
    var was = node(.tab, 2, 0, 1, "One");
    var now = was;
    now.state.selected = true;
    try testing.expect(changeOf(&was, &now).selected);
    try testing.expect(!changeOf(&now, &was).selected);
}

test "review of #331: a later sibling branch over an earlier one is hit, as input routing finds it" {
    const gpa = testing.allocator;
    var s: Snapshot = .init(gpa);
    defer s.deinit();
    var nodes = [_]Node{
        node(.group, 1, null, 0, "Group"),
        node(.button, 2, 0, 1, "A"),
        node(.button, 3, null, 0, "B"),
    };
    nodes[0].bounds = .{ .x = 0, .y = 0, .w = 50, .h = 50 };
    nodes[1].bounds = .{ .x = 0, .y = 0, .w = 50, .h = 50 };
    nodes[2].bounds = .{ .x = 10, .y = 10, .w = 20, .h = 20 };
    try s.take(&nodes, "");
    try testing.expectEqual(@as(?u32, 2), s.at(15, 15));
    try testing.expectEqual(@as(?u32, 1), s.at(40, 40));
    // A press of A where B lies over its middle is refused.
    try testing.expectEqual(@as(?Request, null), pressOf(&s, 1));
}

test "review of #331: a toggle button's state is its pressed; a checkbox's its checked" {
    var t = node(.toggle_button, 1, null, 0, "Bold");
    t.state.pressed = true;
    try testing.expect(isOn(&t));
    var was = t;
    was.state.pressed = false;
    try testing.expect(changeOf(&was, &t).toggle);
    var c = node(.checkbox, 2, null, 0, "Agree");
    c.state.checked = true;
    try testing.expect(isOn(&c));
}

test "review of #331: text as UTF-16 keeps its line endings; bad bytes U+FFFD" {
    const gpa = testing.allocator;
    const w = try wide(gpa, "first\nsecond\xff\u{1F600}");
    defer gpa.free(w);
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("first\nsecond\u{FFFD}\u{1F600}"), w);
}
