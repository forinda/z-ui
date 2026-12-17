// SPDX-License-Identifier: MIT

//! What changed between two frames' semantic trees, as AT-SPI events: a
//! screen reader hears focus move, a checkbox get checked, a label's text
//! change or a dialog open from these, not from walking the tree again.
//!
//! `Tracker.diff` compares a frame's nodes with the last frame's. Between
//! frames it keeps a compact copy of what it compares, its own memory and
//! never the frame's: each exported node's path (the key objects are
//! matched by, as `Bridge` names them; another role at a path is another
//! object), its role, its AT-SPI state set, hashes of
//! its label, description and value, a field's text and caret, its
//! parent, its index there and its child count. One hash map from path
//! to entry makes the diff O(nodes), plus the text of fields that changed.
//!
//! The events, as GTK 4 sends them (gtk/a11y/gtkatspicontext.c):
//!
//! - `Object:StateChanged` (detail the state's name, detail1 1 or 0) for
//!   each state that changed: checked, pressed, expanded, sensitive and
//!   enabled, invalid-entry, selected (a tab shown, a row chosen),
//!   busy...;
//! - focus moving: `StateChanged` `focused` 0 on the node that had it, 1
//!   on the one that has it, then `Focus:Focus` on that one, as GTK 3's
//!   ATK bridge does (GTK 4 sends only the states; Orca takes either);
//! - `Object:PropertyChange` `accessible-name`, `accessible-description`
//!   or `accessible-value` with the new text (a value in a range as a
//!   double), sent when the value's text changes or, in a range, it
//!   moves a whole percent (`valueHash`: a bar whose aria-valuetext
//!   stays the same is still heard moving; Orca compares value and text
//!   itself before it speaks);
//! - a field's text (`text.isField`) changing: `Object:TextChanged`
//!   `delete` and `insert` (detail1 where, detail2 how many characters,
//!   the text) for what lies between the parts the old and new text share
//!   at their start and end; `Object:TextCaretMoved` (detail1 the caret's
//!   character offset) and `TextSelectionChanged` as its caret and
//!   selection move. The tracker keeps a copy of each field's text (at
//!   most `max_text` bytes each, `max_texts` in all) to compare with;
//!   offsets are worked out only for fields that changed;
//! - `Object:ChildrenChanged` `remove` or `add` on the parent, detail1 the
//!   child's index, the child as `(so)`: once for a subtree that comes or
//!   goes, at its top (clients read what's below it); a node with an id
//!   that moves, to another parent or out of order among its siblings,
//!   is removed where it was and added where it is (`markMoves`);
//! - `Window:Activate` and `Deactivate` (with `StateChanged` `active`) on
//!   the window as it gets and loses the keyboard focus: Orca listens to
//!   an application's events only while one of its windows is active.
//!
//! The first frame sends no tree events: clients read the tree. Only the
//! window's activation, if it is active already.
//!
//! A frame that changes everything (a new view) would send thousands of
//! signals. At most `max_events` go per turn (a `diff`; focus and window
//! events aside), and nothing past them is lost: it waits for the next
//! turn, which `Bridge.poll` takes from the same tree without a new
//! frame (`pending`), until all is sent.
//!
//! - Children: more changes than `max_events` (or parents still owed
//!   from an earlier turn), and each parent whose children changed gets
//!   one `ChildrenChanged` `add` with index -1 instead, which makes
//!   libatspi drop the children it cached for that parent and ask again
//!   (atspi-event-listener.c, `cache_process_children_changed`). A
//!   parent is owed it until it is sent, `max_events` parents a turn.
//! - States and properties: one past the budget isn't sent, and the
//!   tracker keeps the value last sent for it, so the next turn sees the
//!   change again. A node has one pending value per state or property,
//!   the latest; one changed back before it went sends nothing.
//!
//! A turn's work is a diff, O(nodes), and at most `max_events` events.
//!
//! Spec: https://gitlab.gnome.org/GNOME/at-spi2-core/-/blob/main/xml/Event.xml
//! (each signal is `(siiva{sv})`: detail, detail1, detail2, any_data and
//! properties).

const std = @import("std");
const semantics = @import("../../core/semantics.zig");
const roles = @import("roles.zig");
const Bridge = @import("Bridge.zig");
const atspi_text = @import("text.zig");

/// Most tree events one turn sends (state, property and children
/// changes); the rest wait for the next (see the top of the file).
pub const max_events = 100;

/// One event to send: a signal from the object at `path`.
pub const Event = struct {
    kind: Kind,
    /// The object it comes from: a node's or the window's path.
    path: []const u8,
    /// A state's name, a property's, or `add`/`remove`.
    detail: []const u8 = "",
    detail1: i32 = 0,
    /// A text change's length, in characters; else 0.
    detail2: i32 = 0,
    /// The any_data: "0" unless said (as GTK).
    data: Data = .{ .text = "0" },

    pub const Kind = enum { state, property, children, focus, activate, deactivate, text_changed, caret_moved, selection_changed };

    /// What an event carries (its any_data variant).
    pub const Data = union(enum) {
        /// A string: a property's new text, the text put or removed.
        text: []const u8,
        /// A reference `(so)` to our object at this path: a child.
        child: []const u8,
        /// An int32: 0, for a caret moved (as GTK).
        int: i32,
        /// A double: a value in a range (`semantics.Range`).
        number: f64,
    };
};

/// The last frame's tree, kept to compare the next with.
pub const Tracker = struct {
    /// Its window (`Bridge.View.window`): where its paths start.
    window: u32 = 0,
    /// That window's path and its nodes' prefix, made from `window`.
    window_buf: [Bridge.path_prefix.len + 18]u8 = undefined,
    prefix_buf: [Bridge.path_prefix.len + 11]u8 = undefined,
    prev: Snapshot = .{},
    next: Snapshot = .{},
    /// Per node of the frame being diffed.
    info: std.ArrayList(Info) = .empty,
    /// A frame was seen: the next is compared with it.
    started: bool = false,
    /// Changes the last `diff` couldn't send (past `max_events`) wait:
    /// `diff` again, with the same nodes or newer, to send them.
    pending: bool = false,

    pub fn deinit(t: *Tracker, gpa: std.mem.Allocator) void {
        t.prev.deinit(gpa);
        t.next.deinit(gpa);
        t.info.deinit(gpa);
        t.* = undefined;
    }

    /// Compares `nodes` (a frame's tree; `active`: its window has the
    /// keyboard focus) with what the events sent so far say and appends
    /// the events to `out`, at most `max_events` tree events; the rest
    /// are `pending`. Their strings point into the tracker and `nodes`:
    /// valid until the next `diff`, while `nodes` are.
    pub fn diff(t: *Tracker, gpa: std.mem.Allocator, nodes: []const semantics.Node, active: bool, out: *std.ArrayList(Event)) error{OutOfMemory}!void {
        const prefix: []const u8 = if (t.window == 0) Bridge.path_prefix else std.fmt.bufPrint(&t.prefix_buf, Bridge.path_prefix ++ "{d}/", .{t.window}) catch unreachable; // fits
        const window_path: []const u8 = if (t.window == 0) Bridge.window_path else std.fmt.bufPrint(&t.window_buf, Bridge.path_prefix ++ "{d}/window", .{t.window}) catch unreachable;
        try t.next.build(gpa, nodes, &t.info, prefix, window_path);
        t.next.active = active;
        defer std.mem.swap(Snapshot, &t.prev, &t.next);
        const old = &t.prev;
        const new = &t.next;
        if (active != (t.started and old.active)) {
            try out.append(gpa, .{ .kind = .state, .path = window_path, .detail = "active", .detail1 = @intFromBool(active) });
            try out.append(gpa, .{ .kind = if (active) .activate else .deactivate, .path = window_path });
        }
        t.pending = false;
        if (!t.started) {
            t.started = true;
            return;
        }

        for (old.entries.items) |*o| o.match = none;
        // Parents still owed a reread (an earlier turn's) keep owing it.
        new.window_reread = old.window_reread;
        var owed = new.window_reread;
        for (new.entries.items, 0..) |*e, i| {
            const o = old.find(e.key, new.path(@intCast(i))) orelse continue;
            // Another role at the path (an id-less node's index taken by
            // another): another object, gone and come.
            if (old.entries.items[o].role != e.role) continue;
            e.match = o;
            old.entries.items[o].match = @intCast(i);
            e.reread = old.entries.items[o].reread;
            owed = owed or e.reread;
        }
        markMoves(old, new);

        var c: Changes = .{ .gpa = gpa, .out = out, .start = out.items.len, .old = old, .new = new };
        // Subtrees gone, at their tops: under a parent still there.
        for (old.entries.items, 0..) |o, i| {
            if (o.match != none and !new.entries.items[o.match].moved) continue;
            const parent_new = if (o.parent == none) none else old.entries.items[o.parent].match;
            if (o.parent != none and parent_new == none) continue;
            try c.children(parent_new, .{
                .kind = .children,
                .path = if (o.parent == none) window_path else old.path(o.parent),
                .detail = "remove",
                .detail1 = @intCast(@min(o.index, std.math.maxInt(i32))),
                .data = .{ .child = old.path(@intCast(i)) },
            });
        }
        // Subtrees come, at their tops: under a parent there before.
        for (new.entries.items, 0..) |e, i| {
            if (e.match != none and !e.moved) continue;
            if (e.parent != none and new.entries.items[e.parent].match == none) continue;
            try c.children(e.parent, .{
                .kind = .children,
                .path = new.parentPath(e.parent),
                .detail = "add",
                .detail1 = @intCast(@min(e.index, std.math.maxInt(i32))),
                .data = .{ .child = new.path(@intCast(i)) },
            });
        }
        try c.rereads(owed);
        // What changed in the nodes on both. A change not sent keeps the
        // value sent last, so the next turn sees it again.
        for (new.entries.items, 0..) |*e, i| {
            if (e.match == none) continue;
            const o = old.entries.items[e.match];
            const path = new.path(@intCast(i));
            const n = nodes[e.node];
            inline for (@typeInfo(roles.State).@"enum".field_names) |name| {
                const s = @field(roles.State, name);
                if (s != .focused and o.states.has(s) != e.states.has(s)) {
                    if (!try c.add(.{ .kind = .state, .path = path, .detail = comptime dashed(name), .detail1 = @intFromBool(e.states.has(s)) }))
                        e.states.put(s, o.states.has(s));
                }
            }
            if (o.name != e.name and !try c.add(.{ .kind = .property, .path = path, .detail = "accessible-name", .data = .{ .text = n.label } })) e.name = o.name;
            if (o.description != e.description and !try c.add(.{ .kind = .property, .path = path, .detail = "accessible-description", .data = .{ .text = n.description } })) e.description = o.description;
            if (n.window) |w| {
                try c.windowChanged(e, o, w, path, if (o.text_len != none) old.text(e.match) else "");
                continue;
            }
            const field = e.text_len != none and o.text_len != none;
            if (o.value != e.value) {
                if (field) {
                    if (!try c.textChanged(path, old.text(e.match), n.value)) {
                        // Held: this turn keeps the text and caret sent
                        // last, so the next sees the change again.
                        e.value = o.value;
                        try new.keepText(gpa, e, old.text(e.match));
                        e.caret = o.caret;
                        e.anchor = o.anchor;
                        e.caret_chars = o.caret_chars;
                        e.anchor_chars = o.anchor_chars;
                        e.caret_held = o.caret_held;
                        continue;
                    }
                } else if (!try c.add(.{ .kind = .property, .path = path, .detail = "accessible-value", .data = if (n.range) |r| .{ .number = r.value } else .{ .text = n.value } })) e.value = o.value;
            }
            // A large text's caret before (in characters) to a field's.
            if ((field or (o.windowed and e.text_len != none)) and e.caret != none)
                try c.caretMoved(e, o, if (o.text_len != none) old.text(e.match) else "", n.value, path);
        }
        t.pending = c.held;

        // Focus, last: the node it moves to is known by now. Not counted.
        const was = old.focus;
        const is = new.focus;
        if (was != none and (is == none or old.entries.items[was].match != is)) {
            const there = old.entries.items[was].match;
            if (there != none) try out.append(gpa, .{ .kind = .state, .path = new.path(there), .detail = "focused", .detail1 = 0 });
        }
        if (is != none and (was == none or new.entries.items[is].match != was)) {
            try out.append(gpa, .{ .kind = .state, .path = new.path(is), .detail = "focused", .detail1 = 1 });
            try out.append(gpa, .{ .kind = .focus, .path = new.path(is) });
        }
    }
};

/// No entry: the window, for a parent.
const none = std.math.maxInt(u32);

/// One exported node of a frame.
const Entry = struct {
    /// Its path, in `Snapshot.paths`.
    path_at: u32,
    path_len: u32,
    /// The path's hash: its key in `Snapshot.index`.
    key: u64,
    /// The entry of its parent object; `none` for the window.
    parent: u32,
    /// Its index among its parent's children.
    index: u32,
    kids: u32 = 0,
    first_kid: u32 = none,
    role: semantics.Role,
    states: roles.States,
    name: u64,
    description: u64,
    /// `valueHash`.
    value: u64,
    /// Its node in the frame it came from.
    node: u32,
    /// The entry at the same path in the other snapshot; `none` if none.
    match: u32 = none,
    /// Its children changed this turn (for `Changes.rereads`).
    changed: bool = false,
    /// Owed an `add` at -1 (`Changes.rereads`), kept across turns.
    reread: bool = false,
    /// On both, but under another parent or out of order among its
    /// siblings: removed from where it was and added where it is.
    moved: bool = false,
    /// While moves are found: the index under its old parent of the last
    /// child of this one that kept its place; `none` before the first.
    last_kept: u32 = none,
    /// A field's text (`text.isField`), copied into `Snapshot.texts`;
    /// `text_len` is `none` when it isn't kept (over `max_text`).
    text_at: u32 = 0,
    text_len: u32 = none,
    /// A field's caret and the selection's other end, in bytes (`none`
    /// without), and in characters as last sent (`none` until worked
    /// out: only when they change).
    caret: u32 = none,
    anchor: u32 = none,
    caret_chars: u32 = none,
    anchor_chars: u32 = none,
    /// A caret or selection change past the budget: the next turn looks
    /// again.
    caret_held: bool = false,
    /// A large text's (#747): its caret and anchor are in characters,
    /// and so are `caret_chars` and `anchor_chars`.
    windowed: bool = false,
    /// Its edits' generation (`TextWindow.generation`) and how many of
    /// them were sent: a tree sent again, or a turn past the budget,
    /// goes on from there.
    edits_gen: u64 = 0,
    edits_sent: u32 = 0,
};

/// Longest field text the tracker keeps to tell what changed, in bytes;
/// a longer one's changes go as `accessible-value`, without the text.
pub const max_text = 1 << 20;
/// Most field text one snapshot keeps, in bytes.
pub const max_texts = 4 << 20;

/// Per node, while a snapshot is built.
const Info = struct {
    /// Its entry; `none` if it has no path.
    entry: u32,
    /// The nearest entry at or above it; `none` for the window.
    near: u32,
    /// Children seen so far.
    raw_kids: u32 = 0,
    /// Steps below its nearest id (`Bridge.max_steps`).
    steps: u32,
};

const Snapshot = struct {
    entries: std.ArrayList(Entry) = .empty,
    paths: std.ArrayList(u8) = .empty,
    /// Fields' text (`Entry.text_at`).
    texts: std.ArrayList(u8) = .empty,
    index: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// The focused entry, `none` without.
    focus: u32 = none,
    window_kids: u32 = 0,
    window_first: u32 = none,
    window_changed: bool = false,
    window_reread: bool = false,
    /// `Entry.last_kept`, for the window's children.
    window_last_kept: u32 = none,
    active: bool = false,
    /// Its window's path, and what its nodes' paths start with.
    window_path: []const u8 = Bridge.window_path,
    prefix: []const u8 = Bridge.path_prefix,

    fn deinit(s: *Snapshot, gpa: std.mem.Allocator) void {
        s.entries.deinit(gpa);
        s.paths.deinit(gpa);
        s.texts.deinit(gpa);
        s.index.deinit(gpa);
    }

    /// Entry `e`'s text; only for an entry that keeps one.
    fn text(s: *const Snapshot, e: u32) []const u8 {
        const entry = s.entries.items[e];
        return s.texts.items[entry.text_at..][0..entry.text_len];
    }

    /// Makes `t` entry `e`'s text: what was sent last, kept for the next
    /// turn when a change wasn't sent.
    fn keepText(s: *Snapshot, gpa: std.mem.Allocator, e: *Entry, t: []const u8) error{OutOfMemory}!void {
        e.text_at = @intCast(s.texts.items.len);
        e.text_len = @intCast(t.len);
        try s.texts.appendSlice(gpa, t);
    }

    fn path(s: *const Snapshot, e: u32) []const u8 {
        const entry = s.entries.items[e];
        return s.paths.items[entry.path_at..][0..entry.path_len];
    }

    fn parentPath(s: *const Snapshot, e: u32) []const u8 {
        return if (e == none) s.window_path else s.path(e);
    }

    /// The entry at `p` (whose hash is `key`).
    fn find(s: *const Snapshot, key: u64, p: []const u8) ?u32 {
        const e = s.index.get(key) orelse return null;
        return if (std.mem.eql(u8, s.path(e), p)) e else null;
    }

    /// Makes this a copy of `nodes`: their paths named as `Bridge` names
    /// them, in one pass (a node's index among its parent's children is
    /// counted as they come).
    fn build(s: *Snapshot, gpa: std.mem.Allocator, nodes: []const semantics.Node, info_list: *std.ArrayList(Info), prefix: []const u8, window_path: []const u8) error{OutOfMemory}!void {
        s.entries.clearRetainingCapacity();
        s.paths.clearRetainingCapacity();
        s.texts.clearRetainingCapacity();
        s.index.clearRetainingCapacity();
        s.* = .{ .entries = s.entries, .paths = s.paths, .texts = s.texts, .index = s.index, .prefix = prefix, .window_path = window_path };
        try info_list.resize(gpa, nodes.len);
        const info = info_list.items;
        var roots: u32 = 0;
        for (nodes, 0..) |n, i| {
            const raw = if (n.parent) |p| bump(&info[p].raw_kids) else bump(&roots);
            const up = if (n.parent) |p| info[p].near else none;
            const steps: u32 = if (n.id != .none) 0 else if (n.parent) |p| info[p].steps +| 1 else 1;
            info[i] = .{ .entry = none, .near = up, .steps = steps };
            if (steps > Bridge.max_steps) continue;

            var buf: [16 + 11]u8 = undefined;
            const at = s.paths.items.len;
            if (n.id != .none) {
                try s.paths.appendSlice(gpa, prefix);
                try s.paths.appendSlice(gpa, std.fmt.bufPrint(&buf, "{x:0>16}", .{@backingInt(n.id)}) catch unreachable);
            } else {
                if (n.parent) |p| {
                    // The parent has a path: it is fewer steps below an
                    // id. Room first: growing moves the parent's path.
                    try s.paths.ensureUnusedCapacity(gpa, s.entries.items[info[p].entry].path_len);
                    s.paths.appendSliceAssumeCapacity(s.path(info[p].entry));
                } else {
                    try s.paths.appendSlice(gpa, prefix);
                    try s.paths.append(gpa, 'x');
                }
                try s.paths.appendSlice(gpa, std.fmt.bufPrint(&buf, "_{d}", .{raw}) catch unreachable);
            }
            const e: u32 = @intCast(s.entries.items.len);
            const p = s.paths.items[at..];
            const index = if (up == none) bump(&s.window_kids) else bump(&s.entries.items[up].kids);
            if (index == 0) {
                if (up == none) s.window_first = e else s.entries.items[up].first_kid = e;
            }
            try s.entries.append(gpa, .{
                .path_at = @intCast(at),
                .path_len = @intCast(p.len),
                .key = std.hash.Wyhash.hash(0, p),
                .parent = up,
                .index = index,
                .role = n.role,
                .states = roles.nodeStates(n),
                .name = std.hash.Wyhash.hash(0, n.label),
                .description = std.hash.Wyhash.hash(0, n.description),
                .value = valueHash(n),
                .node = @intCast(i),
                .caret = if (n.window) |w| w.caret else if (n.caret) |cr| cr.at else none,
                .anchor = if (n.window) |w| w.anchor else if (n.caret) |cr| cr.anchor else none,
                .caret_chars = if (n.window) |w| w.caret else none,
                .anchor_chars = if (n.window) |w| w.anchor else none,
                .windowed = n.window != null,
            });
            // A large text's window isn't kept: its edits are sent.
            if (n.window == null and atspi_text.isFieldNode(n) and n.value.len <= max_text and s.texts.items.len + n.value.len <= max_texts)
                try s.keepText(gpa, &s.entries.items[e], n.value);
            // Two nodes at one path (a widget id built twice): the first
            // is the one `Bridge` answers for.
            const slot = try s.index.getOrPut(gpa, s.entries.items[e].key);
            if (!slot.found_existing) slot.value_ptr.* = e;
            if (n.state.focused and s.focus == none) s.focus = e;
            info[i].entry = e;
            info[i].near = e;
        }
    }
};

/// Marks the nodes on both snapshots that moved: under another parent,
/// or out of order among the children that stayed with theirs. A
/// parent's children that keep their place keep their order, so once
/// the moved ones are removed, adding them in order at their new index
/// gives libatspi's cached children the new order (its `add` inserts at
/// the index; atspi-event-listener.c, `cache_process_children_changed`).
// ponytail: greedy, the first child of a parent stays: moving the last
// to the front moves all the others. The longest increasing run of old
// indexes would move the fewest, if reorders send too many events.
fn markMoves(old: *const Snapshot, new: *Snapshot) void {
    for (new.entries.items) |*e| {
        if (e.match == none) continue;
        const o = old.entries.items[e.match];
        const same_parent = if (o.parent == none)
            e.parent == none
        else
            old.entries.items[o.parent].match != none and old.entries.items[o.parent].match == e.parent;
        // Entries come in tree order: a parent before its children, and
        // its children in order, so `last` is the last one kept so far.
        const last = if (e.parent == none) &new.window_last_kept else &new.entries.items[e.parent].last_kept;
        if (!same_parent or (last.* != none and o.index < last.*)) {
            e.moved = true;
        } else last.* = o.index;
    }
}

/// What a node's value is, for telling a change: its text and, for a
/// value in a range, where it is in the range to a whole percent. A bar
/// whose text (aria-valuetext) stays while it moves is heard moving, a
/// percent at a time, not for every frame's sliver.
fn valueHash(n: semantics.Node) u64 {
    var h: std.hash.Wyhash = .init(0);
    // The length first, so the text and the percent after it can't run
    // into each other ("Step 2" vs "Step " at 50%).
    h.update(std.mem.asBytes(&n.value.len));
    h.update(n.value);
    if (n.range) |r| {
        const span = r.max - r.min;
        const at = if (span > 0) @round(100 * std.math.clamp((r.value - r.min) / span, 0, 1)) else 0;
        // NaN, from infinities or a NaN value: one place, never a panic.
        const percent: u8 = if (at >= 0 and at <= 100) @intFromFloat(at) else 0;
        h.update(&.{percent});
    }
    return h.final();
}

fn bump(n: *u32) u32 {
    defer n.* +|= 1;
    return n.*;
}

/// The tree events of one turn, counted against `max_events`.
const Changes = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(Event),
    /// Where this turn's tree events start in `out`.
    start: usize,
    old: *const Snapshot,
    new: *Snapshot,
    /// Tree events this turn may still send.
    budget: usize = max_events,
    /// Children events seen this turn.
    structure: usize = 0,
    /// More of them than `max_events`: parents are reread instead.
    overflow: bool = false,
    /// Something wasn't sent: it waits for the next turn.
    held: bool = false,

    /// A state or property change: sent if the budget allows, else held
    /// (false: the caller keeps the value sent last).
    fn add(c: *Changes, e: Event) error{OutOfMemory}!bool {
        if (c.budget == 0) {
            c.held = true;
            return false;
        }
        c.budget -= 1;
        try c.out.append(c.gpa, e);
        return true;
    }

    /// A child added or removed under `parent` (an entry of the new
    /// frame, `none` for the window).
    fn children(c: *Changes, parent: u32, e: Event) error{OutOfMemory}!void {
        if (parent == none) c.new.window_changed = true else c.new.entries.items[parent].changed = true;
        c.structure += 1;
        if (c.overflow) return;
        if (c.structure > max_events) {
            c.overflow = true;
            c.out.shrinkRetainingCapacity(c.start);
            return;
        }
        try c.out.append(c.gpa, e);
    }

    /// After the children events: if they were too many, or parents are
    /// still `owed` a reread (their cached children are stale, so adds
    /// and removes on them would be wrong), every parent whose children
    /// changed is owed one instead of them. Then the owed ones go, as
    /// the budget allows; the rest wait.
    fn rereads(c: *Changes, owed: bool) error{OutOfMemory}!void {
        const new = c.new;
        if (c.overflow or owed) {
            c.out.shrinkRetainingCapacity(c.start);
            new.window_reread = new.window_reread or new.window_changed;
            for (new.entries.items) |*e| e.reread = e.reread or e.changed;
        } else c.budget -= c.structure;
        if (new.window_reread and try c.add(c.reread(none))) new.window_reread = false;
        for (new.entries.items, 0..) |*e, i| {
            if (!e.reread) continue;
            if (!try c.add(c.reread(@intCast(i)))) break;
            e.reread = false;
        }
    }

    /// `old` becoming `new` in a field at `path`: a `delete` of what went
    /// and an `insert` of what came, at the first character that differs
    /// (GTK's TextChanged: detail1 where, detail2 how many characters,
    /// the text). False, sending neither, if the budget can't take both.
    fn textChanged(c: *Changes, path: []const u8, old: []const u8, new: []const u8) error{OutOfMemory}!bool {
        const d = atspi_text.change(old, new);
        const removed = old[d.prefix .. old.len - d.suffix];
        const put = new[d.prefix .. new.len - d.suffix];
        if (c.budget < @as(usize, @intFromBool(removed.len > 0)) + @intFromBool(put.len > 0)) {
            c.held = true;
            return false;
        }
        const at = int32(atspi_text.charsTo(new, d.prefix));
        if (removed.len > 0) _ = try c.add(.{ .kind = .text_changed, .path = path, .detail = "delete", .detail1 = at, .detail2 = int32(atspi_text.count(removed)), .data = .{ .text = removed } });
        if (put.len > 0) _ = try c.add(.{ .kind = .text_changed, .path = path, .detail = "insert", .detail1 = at, .detail2 = int32(atspi_text.count(put)), .data = .{ .text = put } });
        return true;
    }

    /// A large text's node (#747): the app's edits as `TextChanged`
    /// (a delete of how many characters went, its text unknown, then an
    /// insert), and its caret and selection, in the whole's characters, as
    /// `caretMoved` sends them; edits and a caret move past the budget
    /// held for the next turn, each edit sent once per generation.
    /// `old` is the field's text last frame, when it was one.
    fn windowChanged(c: *Changes, e: *Entry, o: Entry, w: semantics.TextWindow, path: []const u8, old: []const u8) error{OutOfMemory}!void {
        const from: u32 = if (w.generation != 0 and o.edits_gen == w.generation) @min(o.edits_sent, w.edits.len) else 0;
        e.edits_gen = w.generation;
        e.edits_sent = from;
        // Where the caret was, in characters: a large text's, or a
        // field's worked out from its text.
        var was0: [2]u32 = .{ o.caret_chars, o.anchor_chars };
        if (was0[0] == none and o.caret != none and o.text_len != none) was0 = .{ chars(old, o.caret), chars(old, o.anchor) };
        for (w.edits[from..]) |d| {
            const n = atspi_text.count(d.inserted);
            if (c.budget < @as(usize, @intFromBool(d.removed > 0)) + @intFromBool(n > 0)) {
                c.held = true;
                e.caret = was0[0];
                e.anchor = was0[1];
                e.caret_chars = was0[0];
                e.anchor_chars = was0[1];
                return;
            }
            if (d.removed > 0) _ = try c.add(.{ .kind = .text_changed, .path = path, .detail = "delete", .detail1 = int32(d.at), .detail2 = int32(d.removed), .data = .{ .text = "" } });
            if (n > 0) _ = try c.add(.{ .kind = .text_changed, .path = path, .detail = "insert", .detail1 = int32(d.at), .detail2 = int32(n), .data = .{ .text = d.inserted } });
            e.edits_sent += 1;
        }
        if (was0[0] == none) return;
        const was = ordered(was0);
        const is = ordered(.{ e.caret, e.anchor });
        const moved = was0[0] != e.caret;
        const selected = !std.meta.eql(was, is) and (was[0] != was[1] or is[0] != is[1]);
        if (c.budget < @as(usize, @intFromBool(moved)) + @intFromBool(selected)) {
            c.held = true;
            e.caret = was0[0];
            e.anchor = was0[1];
            e.caret_chars = was0[0];
            e.anchor_chars = was0[1];
            return;
        }
        if (moved) _ = try c.add(.{ .kind = .caret_moved, .path = path, .detail1 = int32(e.caret), .data = .{ .int = 0 } });
        if (selected) _ = try c.add(.{ .kind = .selection_changed, .path = path, .data = .{ .text = "" } });
    }

    /// A field's caret or selection moving (`e` now, `o` before, over
    /// texts `old` and `new`): `TextCaretMoved` with the caret's new
    /// character offset, `TextSelectionChanged` when what's selected
    /// changed, as GTK. Worked out in characters only when the bytes or
    /// the text changed; both held if the budget can't take them.
    fn caretMoved(c: *Changes, e: *Entry, o: Entry, old: []const u8, new: []const u8, path: []const u8) error{OutOfMemory}!void {
        if (!o.windowed and e.caret == o.caret and e.anchor == o.anchor and e.value == o.value and o.caret_chars != none and !o.caret_held) {
            e.caret_chars = o.caret_chars;
            e.anchor_chars = o.anchor_chars;
            return;
        }
        var was: [2]u32 = .{ o.caret_chars, o.anchor_chars };
        if (was[0] == none and o.caret != none) was = .{ chars(old, o.caret), chars(old, o.anchor) };
        const is: [2]u32 = .{ chars(new, e.caret), chars(new, e.anchor) };
        e.caret_chars = is[0];
        e.anchor_chars = is[1];
        e.caret_held = false;
        if (was[0] == none) return; // no caret before: nothing moved
        const moved = was[0] != is[0];
        const was_sel = ordered(was);
        const is_sel = ordered(is);
        const selected = !std.meta.eql(was_sel, is_sel) and (was_sel[0] != was_sel[1] or is_sel[0] != is_sel[1]);
        if (c.budget < @as(usize, @intFromBool(moved)) + @intFromBool(selected)) {
            c.held = true;
            e.caret_chars = was[0];
            e.anchor_chars = was[1];
            e.caret_held = true;
            return;
        }
        if (moved) _ = try c.add(.{ .kind = .caret_moved, .path = path, .detail1 = int32(is[0]), .data = .{ .int = 0 } });
        if (selected) _ = try c.add(.{ .kind = .selection_changed, .path = path, .data = .{ .text = "" } });
    }

    /// `add` at -1 on `parent`, its first child as the child (libatspi
    /// needs one), itself if it has none left.
    fn reread(c: *const Changes, parent: u32) Event {
        const new = c.new;
        const first = if (parent == none) new.window_first else new.entries.items[parent].first_kid;
        return .{
            .kind = .children,
            .path = new.parentPath(parent),
            .detail = "add",
            .detail1 = -1,
            .data = .{ .child = if (first != none) new.path(first) else new.parentPath(parent) },
        };
    }
};

/// Characters before byte `at` of `t`, as a u32 (saturated).
fn chars(t: []const u8, at: u32) u32 {
    return @intCast(@min(atspi_text.charsTo(t, at), none - 1));
}

fn ordered(p: [2]u32) [2]u32 {
    return .{ @min(p[0], p[1]), @max(p[0], p[1]) };
}

fn int32(n: usize) i32 {
    return @intCast(@min(n, std.math.maxInt(i32)));
}

/// A state's name as AT-SPI sends it: `invalid_entry` → `invalid-entry`.
fn dashed(comptime name: []const u8) []const u8 {
    comptime {
        var buf: [name.len]u8 = undefined;
        for (name, 0..) |ch, i| buf[i] = if (ch == '_') '-' else ch;
        const out = buf;
        return &out;
    }
}

test "valueHash: a text ending in a digit doesn't hash as a shorter text with a range" {
    const at: semantics.Node = .{ .id = @fromBackingInt(@intCast(1)), .role = .progressbar, .label = "", .value = "Step 2", .state = .{}, .bounds = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .parent = null, .depth = 0 };
    var ranged = at;
    ranged.value = "Step ";
    ranged.range = .{ .min = 0, .max = 100, .value = 50 }; // 50 is '2'
    try std.testing.expect(valueHash(at) != valueHash(ranged));
}
