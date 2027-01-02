// SPDX-License-Identifier: MIT

//! The semantic tree: what each widget is (role), says (label, value),
//! how it is (state: hovered, pressed, focused, disabled) and where
//! (bounds, pixels), rebuilt every frame next to the draw list. The draw
//! list says how the UI looks; this says what it means. Accessibility
//! (screen readers, E12), the inspector, the debug server and tests read
//! it instead of guessing from pixels.
//!
//! Widgets add nodes while they build (`Frame.describe`, or
//! `beginNode`/`endNode` around their children). Nodes are stored flat in
//! build order, a parent before its children, each with its parent's
//! index and its depth. `write` prints one node per line, indented by
//! depth, for tests and agents.
//!
//! Roles follow WAI-ARIA's (https://www.w3.org/TR/wai-aria-1.2/#role_definitions),
//! the vocabulary every platform accessibility API maps from.
//!
//! Relations name another node by its id (`Node.labelled_by`,
//! `described_by`, `controls`): what labels it, what describes it, what
//! it controls (a tab its panel). Readers of the tree give the reverse
//! too (the panel is controlled by the tab).
// ponytail: screen readers read the tree over AT-SPI (platform/atspi),
// and hear its changes from a diff of each frame's tree against the last
// (atspi/events.zig: by path, nothing core-side yet; UIA and
// NSAccessibility will want it here, #466). Actions are clicks the
// bridge makes from the node's bounds (no expand or scroll-into-view of
// their own); values in a range and a field's caret are here (`range`,
// `caret`). A relation names one node, by id: a node without an id
// can't be a target. Every new widget must describe itself.

const std = @import("std");
/// A widget's id (`core/id.zig`): what nodes and their relations
/// (`labelled_by`, `described_by`, `controls`) name widgets by.
pub const Id = @import("id.zig").Id;
const Rect = @import("../render/DrawList.zig").Rect;

/// What a widget is.
pub const Role = enum {
    window,
    /// Widgets that belong together, with no meaning of their own.
    group,
    /// Text that isn't edited.
    label,
    /// A heading over what follows it (a page's title, a section's
    /// heading), its `level` from 1 to 6 (#1046): screen readers walk a
    /// window by its headings.
    heading,
    button,
    checkbox,
    /// A one-line text field.
    text_input,
    /// A text area to read or edit (swala's editor).
    document,
    scroll_view,
    scrollbar,
    list,
    list_item,
    image,
    /// A line between groups of widgets.
    separator,
    /// On or off, applied at once (a toggle).
    @"switch",
    /// One choice of several.
    radio,
    /// A value in a range, set by dragging or keys.
    slider,
    /// How far along a task is.
    progressbar,
    /// A part of the window people move between (WAI-ARIA's `region`
    /// landmark), named: a dock area holding a panel.
    region,
    /// A row of tabs; its children are `tab`s.
    tab_list,
    /// One tab: `selected` when it is the one shown; it `controls` the
    /// `tab_panel` it shows.
    tab,
    /// A bar of status messages (a status bar).
    status,
    /// A row of menu titles; its children are `menuitem`s.
    menubar,
    /// A list of commands or choices in a popup.
    menu,
    /// One entry of a menu or menu bar; `checkable` when it can show a
    /// check, `checked` when it does; `has_popup` and `expandable` when
    /// it opens a menu (`expanded` while open).
    menuitem,
    /// A control showing one choice of several, opening a list of them
    /// (a dropdown, or select); its value is the choice.
    combobox,
    /// A window inside the window (a modal dialog), with a title.
    dialog,
    /// A short description shown while the pointer rests on a widget.
    tooltip,
    /// A number in a range, typed or stepped (a number field).
    spinbutton,
    /// Rows of cells under a header row (a table); its children are
    /// `row`s.
    grid,
    /// A row of a grid: `columnheader`s or `gridcell`s.
    row,
    /// A column's title; its value says how the grid is sorted by it.
    columnheader,
    /// One cell of a grid's row.
    gridcell,
    /// A list of rows that open and close (a file tree); its children
    /// are `treeitem`s.
    tree,
    /// One row of a tree: `expandable` when it has children, `expanded`
    /// while they show, `selected` when chosen.
    treeitem,
    /// A link to somewhere else.
    link,
    /// A row of controls, usually buttons.
    toolbar,
    /// An important message to hear at once (an error); `status` is for
    /// the ones that can wait.
    alert,
    /// What a tab shows; the tab `controls` it.
    tab_panel,
    /// Radios choosing one value; its children are `radio`s
    /// (`Frame.beginFocusGroup`).
    radio_group,
    /// A button that stays in or out: `pressed` while in (aria-pressed),
    /// as in a toolbar's bold and italic.
    toggle_button,
    /// A one-line field whose text is hidden (a password): its value is
    /// a bullet per character, never the text.
    password_input,
    /// A one-line field for search terms (WAI-ARIA's searchbox): a text
    /// field otherwise.
    search_input,
};

/// How a widget is, this frame.
pub const State = struct {
    hovered: bool = false,
    /// Held down by the pointer, or a `toggle_button` that is in
    /// (aria-pressed true; for a toggle button only that).
    pressed: bool = false,
    focused: bool = false,
    disabled: bool = false,
    /// A checkbox or radio that is checked, a switch that is on, a menu
    /// item showing its check.
    checked: bool = false,
    /// Can be checked, checked or not (aria-checked false, not absent):
    /// a menu item that shows a check when on. Checkboxes, switches and
    /// radios are by their role.
    checkable: bool = false,
    /// Chosen among its siblings (aria-selected): the tab shown, a list,
    /// tree or table row selected.
    selected: bool = false,
    /// A text input taking several lines (aria-multiline).
    multiline: bool = false,
    /// A text input that can be read and selected, not edited
    /// (aria-readonly).
    read_only: bool = false,
    /// A menu item whose submenu is open, a combobox whose choices are
    /// (aria-expanded true).
    expanded: bool = false,
    /// Can be expanded, open or not (aria-expanded false, not absent): a
    /// closed submenu owner, a tree row with children.
    expandable: bool = false,
    /// Opens a menu or list of choices (aria-haspopup): a submenu
    /// owner, a menu bar title, a dropdown.
    has_popup: bool = false,
    /// Being changed, not ready to read (aria-busy).
    busy: bool = false,
    /// What it holds isn't valid (aria-invalid): text that isn't a
    /// number in a number field.
    invalid: bool = false,
    /// Must be filled in before a form is sent (aria-required): a
    /// field's control marked required (`widgets.beginField`).
    required: bool = false,
    /// A region of its id takes the focus: what a screen reader may
    /// focus, for roles that are not always controls (an image). Set by
    /// the frame.
    takes_focus: bool = false,
    /// Wholly outside the clip it was described in (a cell scrolled out
    /// of its table): in the tree, but not on screen. Set by the frame.
    clipped: bool = false,
};

/// One widget in the tree.
pub const Node = struct {
    /// The widget's ID; `.none` for nodes that only describe.
    id: Id,
    role: Role,
    /// What it's called: a button's text, a window's title.
    label: []const u8,
    /// What it holds now: a field's text, a scrollbar's position. For a
    /// value in a range, and a progress bar, the value in words as a
    /// screen reader reads it (aria-valuetext): "42%", "3.2 MB of 10 MB".
    value: []const u8,
    /// More about it, read after its name: its tooltip's text
    /// (aria-describedby). Empty when there's none.
    description: []const u8 = "",
    state: State,
    bounds: Rect,
    /// Index of the parent node; null for roots.
    parent: ?u32,
    /// 0 for roots.
    depth: u16,
    /// Where it is painted (`Frame.pushLayer`): a node of a higher layer
    /// is drawn over one of a lower; 0 is the base. Within a layer, later
    /// nodes are drawn over earlier ones.
    layer: u32 = 0,
    /// #831: the part of `bounds` a scroll view shows (empty when it's
    /// scrolled wholly out); null when no scroll view cuts it. Bounds
    /// stay whole, as GTK reports a widget's allocation; a screen
    /// reader's hit test looks only here.
    shown: ?Rect = null,
    /// #954: built through a transform (`Frame.pushTransform`), its
    /// box's sides as drawn at their least: where it was laid out times
    /// the transform's least stretch (`bounds` is the box holding it
    /// drawn, wider when turned). Null: `bounds`' sides.
    target: ?[2]f32 = null,
    /// The numbers behind `value` for a widget holding a value in a range
    /// (slider, progress bar, number field, scrollbar); null for others.
    range: ?Range = null,
    /// Where the caret and selection are in `value`, for a text field;
    /// null for others.
    caret: ?Caret = null,
    /// A large text's window: `value` is part of it, offsets in the
    /// whole (#747); null for others.
    window: ?TextWindow = null,
    /// The node that labels this one (aria-labelledby); `.none` for none.
    labelled_by: Id = .none,
    /// The node that describes this one (aria-describedby): a tooltip
    /// shown. `.none` for none.
    described_by: Id = .none,
    /// The node this one controls (aria-controls): a tab's panel.
    /// `.none` for none.
    controls: Id = .none,
    /// The keys that do what this does, as menus show them ("Ctrl+S"):
    /// a menu item's shortcut (aria-keyshortcuts). Empty for none.
    shortcut: []const u8 = "",
    /// A `heading`'s level, 1 to 6 (aria-level); 0 for other roles.
    level: u8 = 0,
};

/// How one node points at another (`Frame.relate`): the fields of
/// `Node` by those names.
pub const Relation = enum { labelled_by, described_by, controls };

/// A value in a range: what a screen reader reads and sets (AT-SPI's
/// Value interface, aria-valuemin/max/now).
pub const Range = struct {
    min: f64,
    max: f64,
    value: f64,
    /// The least a value changes by; 0 when it's continuous.
    step: f64 = 0,
};

/// Part of a large text a node holds (#747): an editor's document, a
/// terminal's scrollback, too big to hand over whole every frame. The
/// node's `value` is the window, the text from character `start` of the
/// whole (characters as AT-SPI counts them: code points); offsets here
/// are in the whole's characters.
pub const TextWindow = struct {
    /// Where `value` starts in the whole.
    start: u32 = 0,
    /// The whole's length.
    total: u32 = 0,
    /// The caret and the selection's other end.
    caret: u32 = 0,
    anchor: u32 = 0,
    /// What the app changed in the whole since the last frame, in order:
    /// what screen readers are told, as the whole isn't compared.
    edits: []const TextEdit = &.{},
    /// Which frame's edits these are: set by the frame (`Frame.serial`),
    /// so a tree sent to screen readers again tells them once. 0: not
    /// told apart (each diff sends them).
    generation: u64 = 0,
};

/// A change to a large text (`TextWindow.edits`): `removed` characters
/// taken out at `at`, then `inserted` put there.
pub const TextEdit = struct {
    at: u32,
    removed: u32 = 0,
    inserted: []const u8 = "",
};

/// Reads a large text's characters `from` to `to` (`TextWindow`) into
/// `out` for a screen reader asking outside the window: null when it
/// can't, on the frame's thread, now (`Ui.text_source`). `window` is
/// the window the node is in (`Ui.WindowId`'s number, 0 the main one):
/// two windows may build nodes with the same id.
pub const TextSource = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, window: u32, node: Id, from: u32, to: u32, out: []u8) ?[]const u8,
};

/// A text field's caret and the selection's other end, byte offsets into
/// its value; selected is what lies between them.
pub const Caret = struct {
    at: u32,
    anchor: u32,

    /// The caret of an editor whose offsets are `caret` and `anchor`
    /// (`usize`, maybe past the text: clamped to `len` bytes).
    pub fn of(caret: usize, anchor: usize, len: usize) Caret {
        const end = @min(len, std.math.maxInt(u32));
        return .{ .at = @intCast(@min(caret, end)), .anchor = @intCast(@min(anchor, end)) };
    }
};

/// What a widget says about itself (`Frame.describe`). Its state comes
/// from input routing by `id`; `disabled` and the other flags, `State`'s
/// fields of those names, from the widget; the relations are `Node`'s.
pub const Description = struct {
    id: Id = .none,
    role: Role,
    label: []const u8 = "",
    value: []const u8 = "",
    bounds: Rect,
    disabled: bool = false,
    checked: bool = false,
    checkable: bool = false,
    selected: bool = false,
    multiline: bool = false,
    read_only: bool = false,
    expanded: bool = false,
    expandable: bool = false,
    has_popup: bool = false,
    busy: bool = false,
    invalid: bool = false,
    required: bool = false,
    /// A toggle button that is in (aria-pressed). Other nodes are
    /// pressed while held down too; a toggle button only by this.
    pressed: bool = false,
    range: ?Range = null,
    caret: ?Caret = null,
    window: ?TextWindow = null,
    labelled_by: Id = .none,
    described_by: Id = .none,
    controls: Id = .none,
    shortcut: []const u8 = "",
    /// A `heading`'s level, 1 to 6; 0 (or past 6) is 2, the usual
    /// section's. Ignored for other roles.
    level: u8 = 0,
};

/// A frame's nodes, being built.
pub const Tree = struct {
    nodes: std.ArrayList(Node) = .empty,
    /// Nodes whose children are being added, innermost last.
    open: std.ArrayList(u32) = .empty,

    /// Adds a node under the innermost open one; `label` and `value` are
    /// copied into `arena`. Returns its index.
    pub fn add(t: *Tree, arena: std.mem.Allocator, d: Description, state: State) error{OutOfMemory}!u32 {
        const parent: ?u32 = if (t.open.items.len > 0) t.open.items[t.open.items.len - 1] else null;
        const depth: u16 = if (parent) |p| t.nodes.items[p].depth +| 1 else 0;
        try t.nodes.append(arena, .{
            .id = d.id,
            .role = d.role,
            .label = try arena.dupe(u8, d.label),
            .value = try arena.dupe(u8, d.value),
            .state = state,
            .bounds = d.bounds,
            .parent = parent,
            .depth = depth,
            .range = d.range,
            .caret = d.caret,
            .window = if (d.window) |w| try copyWindow(arena, w) else null,
            .labelled_by = d.labelled_by,
            .described_by = d.described_by,
            .controls = d.controls,
            .shortcut = try arena.dupe(u8, d.shortcut),
            .level = if (d.role != .heading) 0 else if (d.level >= 1 and d.level <= 6) d.level else 2,
        });
        return @intCast(t.nodes.items.len - 1);
    }

    fn copyWindow(arena: std.mem.Allocator, w: TextWindow) error{OutOfMemory}!TextWindow {
        var c = w;
        const edits = try arena.dupe(TextEdit, w.edits);
        for (edits) |*e| e.inserted = try arena.dupe(u8, e.inserted);
        c.edits = edits;
        return c;
    }

    /// Makes node `index` the parent of the nodes added until `close`.
    pub fn openNode(t: *Tree, arena: std.mem.Allocator, index: u32) error{OutOfMemory}!void {
        std.debug.assert(index < t.nodes.items.len);
        try t.open.append(arena, index);
    }

    /// Ends the innermost open node (`open`).
    pub fn close(t: *Tree) void {
        std.debug.assert(t.open.items.len > 0); // a close without open
        _ = t.open.pop();
    }
};

/// Roles named by what's inside them when they carry no label of their
/// own (WAI-ARIA's "name from content": accname 1.2 § 4.3.2 step 2F).
pub fn namedByContent(role: Role) bool {
    return switch (role) {
        .button, .checkbox, .radio, .toggle_button, .tab, .menuitem, .link, .heading, .tooltip, .list_item, .treeitem, .row, .columnheader, .gridcell => true,
        else => false,
    };
}

/// The name a screen reader reads for `nodes[at]` (WAI-ARIA's accessible
/// name computation, in part): its own label, else the label of the node it's
/// `labelled_by`, else, for a role `namedByContent`, the words inside it, each
/// descendant's label (one with a label of its own speaks for what's inside it)
/// joined by spaces. White space at either end left out; written into `buf`,
/// cut on a character when it's full. Nothing allocated. ponytail: the audit
/// and the finders read it; AT-SPI and UI Automation still send a node's label
/// alone (screen readers read a cell's children themselves), its name there
/// once one needs it.
pub fn accessibleName(nodes: []const Node, at: usize, buf: []u8) []const u8 {
    const n = nodes[at];
    const own = std.mem.trim(u8, n.label, blank);
    if (own.len > 0) return own;
    if (n.labelled_by != .none) for (nodes) |m| if (m.id == n.labelled_by) {
        const by = std.mem.trim(u8, m.label, blank);
        if (by.len > 0) return by;
        break;
    };
    if (!namedByContent(n.role)) return "";
    var len: usize = 0;
    var k = at + 1;
    while (k < nodes.len and nodes[k].depth > n.depth) {
        const m = nodes[k];
        const words = std.mem.trim(u8, m.label, blank);
        if (words.len == 0) {
            k += 1;
            continue;
        }
        const sep: usize = @intFromBool(len > 0);
        if (len + sep >= buf.len) break;
        if (sep == 1) buf[len] = ' ';
        const room = buf.len - len - sep;
        const take = if (words.len <= room) words.len else cutOnChar(words, room);
        @memcpy(buf[len + sep ..][0..take], words[0..take]);
        len += sep + take;
        if (take < words.len) break;
        // What's inside a node that says something is what it says.
        k += 1;
        while (k < nodes.len and nodes[k].depth > m.depth) k += 1;
    }
    return buf[0..len];
}

const blank = " \t\r\n";

/// The longest start of `s` within `max` bytes ending on a character.
fn cutOnChar(s: []const u8, max: usize) usize {
    var end = max;
    while (end > 0 and end < s.len and (s[end] & 0xc0) == 0x80) end -= 1;
    return end;
}

/// Prints `nodes` one per line, two spaces of indent per depth level:
/// role, label and value (quoted and escaped, so any text stays on one
/// line; valid UTF-8 stays readable, other bytes become \xNN), the
/// shortcut after `keys`, state, bounds.
///
///     window "swala" @0,0 300x120
///       document "build.zig" = "line 1 of 40" [hovered] @40,0 260x120
pub fn write(nodes: []const Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (nodes) |n| {
        try w.splatByteAll(' ', 2 * @as(usize, n.depth));
        try w.print("{t}", .{n.role});
        if (n.level > 0) try w.print("[{d}]", .{n.level});
        try w.print(" \"{f}\"", .{std.zig.fmtString(n.label)});
        if (n.value.len > 0) try w.print(" = \"{f}\"", .{std.zig.fmtString(n.value)});
        if (n.description.len > 0) try w.print(" ({f})", .{std.zig.fmtString(n.description)});
        if (n.shortcut.len > 0) try w.print(" keys \"{f}\"", .{std.zig.fmtString(n.shortcut)});
        if (!std.meta.eql(n.state, State{})) {
            var sep: []const u8 = " [";
            inline for (@typeInfo(State).@"struct".field_names) |name| {
                if (@field(n.state, name)) {
                    try w.print("{s}{s}", .{ sep, name });
                    sep = " ";
                }
            }
            try w.writeByte(']');
        }
        const b = n.bounds;
        try w.print(" @{d},{d} {d}x{d}\n", .{ b.x, b.y, b.w, b.h });
    }
}

const testing = std.testing;

fn r(x: f32, y: f32, width: f32, height: f32) Rect {
    return .{ .x = x, .y = y, .w = width, .h = height };
}

test "nodes nest under the open ones and print as an indented outline" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Tree = .{};
    try t.openNode(a, try t.add(a, .{ .role = .window, .label = "app", .bounds = r(0, 0, 100, 50) }, .{}));
    try t.openNode(a, try t.add(a, .{ .role = .group, .bounds = r(0, 0, 100, 20) }, .{}));
    _ = try t.add(a, .{ .role = .button, .label = "OK", .bounds = r(2, 2, 30, 16), .shortcut = "Ctrl+Enter" }, .{ .hovered = true, .pressed = true });
    _ = try t.add(a, .{ .role = .button, .label = "Cancel", .bounds = r(40, 2, 50.5, 16), .disabled = true }, .{ .disabled = true });
    t.close();
    _ = try t.add(a, .{ .role = .text_input, .label = "name", .value = "Zoë\n\"x\"\xff", .bounds = r(0, 20, 100, 20) }, .{ .focused = true });
    t.close();
    _ = try t.add(a, .{ .role = .window, .label = "popup", .bounds = r(5, 5, 10, 10) }, .{});
    try testing.expectEqual(0, t.open.items.len);

    const n = t.nodes.items;
    try testing.expectEqual(6, n.len);
    for (n, [_]?u32{ null, 0, 1, 1, 0, null }, [_]u16{ 0, 1, 2, 2, 1, 0 }) |node, parent, depth| {
        try testing.expectEqual(parent, node.parent);
        try testing.expectEqual(depth, node.depth);
    }

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(n, &out.writer);
    try testing.expectEqualStrings(
        \\window "app" @0,0 100x50
        \\  group "" @0,0 100x20
        \\    button "OK" keys "Ctrl+Enter" [hovered pressed] @2,2 30x16
        \\    button "Cancel" [disabled] @40,2 50.5x16
        \\  text_input "name" = "Zoë\n\"x\"\xff" [focused] @0,20 100x20
        \\window "popup" @5,5 10x10
        \\
    , out.written());
}

test "labels are copied: the caller's buffer can change after" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var t: Tree = .{};
    var buf = "Save".*;
    _ = try t.add(arena.allocator(), .{ .role = .button, .label = &buf, .value = &buf, .bounds = r(0, 0, 1, 1) }, .{});
    buf[0] = 'X';
    try testing.expectEqualStrings("Save", t.nodes.items[0].label);
    try testing.expectEqualStrings("Save", t.nodes.items[0].value);
}

test "#747: a large text's window is copied with the node, its edits' text too" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var t: Tree = .{};
    var text = "zë".*;
    const edits = [_]TextEdit{.{ .at = 9, .removed = 1, .inserted = &text }};
    const i = try t.add(arena.allocator(), .{ .role = .document, .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .value = "line", .window = .{ .start = 4, .total = 100, .caret = 6, .edits = &edits } }, .{});
    text[0] = 'X';
    const w = t.nodes.items[i].window.?;
    try std.testing.expectEqual(100, w.total);
    try std.testing.expectEqual(6, w.caret);
    try std.testing.expectEqualStrings("zë", w.edits[0].inserted);
    try std.testing.expect(w.edits.ptr != &edits);
}

test "#1046: a heading's level prints after its role; 0 or past 6 is level 2, other roles keep none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t: Tree = .{};
    _ = try t.add(a, .{ .role = .heading, .label = "Account", .level = 3, .bounds = r(0, 0, 10, 10) }, .{});
    _ = try t.add(a, .{ .role = .heading, .label = "A", .bounds = r(0, 0, 10, 10) }, .{});
    _ = try t.add(a, .{ .role = .heading, .label = "B", .level = 9, .bounds = r(0, 0, 10, 10) }, .{});
    _ = try t.add(a, .{ .role = .label, .label = "C", .level = 4, .bounds = r(0, 0, 10, 10) }, .{});
    try testing.expectEqual(3, t.nodes.items[0].level);
    try testing.expectEqual(2, t.nodes.items[1].level);
    try testing.expectEqual(2, t.nodes.items[2].level);
    try testing.expectEqual(0, t.nodes.items[3].level);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(t.nodes.items[0..1], &w);
    try write(t.nodes.items[3..4], &w);
    try testing.expectEqualStrings("heading[3] \"Account\" @0,0 10x10\nlabel \"C\" @0,0 10x10\n", w.buffered());
}

test "#1125: a node's name is its label, else its labelling node's, else for a role named by its contents the words inside it" {
    const none: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const by: Id = @fromBackingInt(@intCast(7));
    const nodes = [_]Node{
        .{ .id = .none, .value = "", .state = .{}, .role = .gridcell, .label = "", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = " 12 ", .bounds = none, .parent = 0, .depth = 1 },
        .{ .id = .none, .value = "", .state = .{}, .role = .group, .label = "", .bounds = none, .parent = 0, .depth = 1 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = "KiB", .bounds = none, .parent = 2, .depth = 2 },
        // A button inside says its label, not its own insides again.
        .{ .id = .none, .value = "", .state = .{}, .role = .button, .label = "Open", .bounds = none, .parent = 0, .depth = 1 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = "Open", .bounds = none, .parent = 4, .depth = 2 },
        // The next cell: nothing inside it says anything.
        .{ .id = .none, .value = "", .state = .{}, .role = .gridcell, .label = "", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .image, .label = "", .bounds = none, .parent = 6, .depth = 1 },
        // A group isn't named by its contents.
        .{ .id = .none, .value = "", .state = .{}, .role = .group, .label = "", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = "inside", .bounds = none, .parent = 8, .depth = 1 },
        .{ .id = by, .value = "", .state = .{}, .role = .label, .label = "Size", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .slider, .label = "", .labelled_by = by, .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .heading, .label = "  Own  ", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .heading, .label = "", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = "Wrapped", .bounds = none, .parent = 13, .depth = 1 },
    };
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("12 KiB Open", accessibleName(&nodes, 0, &buf));
    try std.testing.expectEqualStrings("", accessibleName(&nodes, 6, &buf));
    try std.testing.expectEqualStrings("", accessibleName(&nodes, 8, &buf));
    try std.testing.expectEqualStrings("Size", accessibleName(&nodes, 11, &buf));
    try std.testing.expectEqualStrings("Own", accessibleName(&nodes, 12, &buf));
    try std.testing.expectEqualStrings("Wrapped", accessibleName(&nodes, 13, &buf));
    // Cut on a character when it doesn't fit: "12 K", not the start of a word's bytes.
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("12 K", accessibleName(&nodes, 0, &small));
    const wide = [_]Node{
        .{ .id = .none, .value = "", .state = .{}, .role = .gridcell, .label = "", .bounds = none, .parent = null, .depth = 0 },
        .{ .id = .none, .value = "", .state = .{}, .role = .label, .label = "éé", .bounds = none, .parent = 0, .depth = 1 },
    };
    var three: [3]u8 = undefined;
    try std.testing.expectEqualStrings("é", accessibleName(&wide, 0, &three));
    try std.testing.expect(namedByContent(.gridcell) and namedByContent(.button) and !namedByContent(.group) and !namedByContent(.text_input));
}
