// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! What changed between two frames' semantic trees, as AT-SPI events: a
//! screen reader hears focus move, a checkbox get checked, a label's text
//! change or a dialog open from these, not from walking the tree again.
//!
//! `Tracker.diff` compares a frame's nodes with the last frame's. Between
//! frames it keeps a compact copy of what it compares, its own memory and
//! never the frame's: each exported node's path (the key objects are
//! matched by, as `Bridge` names them; another role at a path is another
//! object), its role, its AT-SPI state set, hashes of
//! its label, description and value, its parent, its index there and its
//! child count. One hash map from path to entry makes the diff O(nodes).
//!
//! The events, as GTK 4 sends them (gtk/a11y/gtkatspicontext.c):
//!
//! - `Object:StateChanged` (detail the state's name, detail1 1 or 0) for
//!   each state that changed: checked, pressed, expanded, sensitive and
//!   enabled, invalid-entry, selected (a tab shown)...;
//! - focus moving: `StateChanged` `focused` 0 on the node that had it, 1
//!   on the one that has it, then `Focus:Focus` on that one, as GTK 3's
//!   ATK bridge does (GTK 4 sends only the states; Orca takes either);
//! - `Object:PropertyChange` `accessible-name`, `accessible-description`
//!   or `accessible-value` with the new text;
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
    /// The any_data: the new text of a property, else "0" (as GTK).
    text: []const u8 = "0",
    /// For `children`: the child's path, sent as the any_data `(so)`.
    child: ?[]const u8 = null,

    pub const Kind = enum { state, property, children, focus, activate, deactivate };
};

/// The last frame's tree, kept to compare the next with.
pub const Tracker = struct {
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
        try t.next.build(gpa, nodes, &t.info);
        t.next.active = active;
        defer std.mem.swap(Snapshot, &t.prev, &t.next);
        const old = &t.prev;
        const new = &t.next;
        if (active != (t.started and old.active)) {
            try out.append(gpa, .{ .kind = .state, .path = Bridge.window_path, .detail = "active", .detail1 = @intFromBool(active) });
            try out.append(gpa, .{ .kind = if (active) .activate else .deactivate, .path = Bridge.window_path });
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
                .path = if (o.parent == none) Bridge.window_path else old.path(o.parent),
                .detail = "remove",
                .detail1 = @intCast(@min(o.index, std.math.maxInt(i32))),
                .child = old.path(@intCast(i)),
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
                .child = new.path(@intCast(i)),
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
            if (o.name != e.name and !try c.add(.{ .kind = .property, .path = path, .detail = "accessible-name", .text = n.label })) e.name = o.name;
            if (o.description != e.description and !try c.add(.{ .kind = .property, .path = path, .detail = "accessible-description", .text = n.description })) e.description = o.description;
            if (o.value != e.value and !try c.add(.{ .kind = .property, .path = path, .detail = "accessible-value", .text = n.value })) e.value = o.value;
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
};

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

    fn deinit(s: *Snapshot, gpa: std.mem.Allocator) void {
        s.entries.deinit(gpa);
        s.paths.deinit(gpa);
        s.index.deinit(gpa);
    }

    fn path(s: *const Snapshot, e: u32) []const u8 {
        const entry = s.entries.items[e];
        return s.paths.items[entry.path_at..][0..entry.path_len];
    }

    fn parentPath(s: *const Snapshot, e: u32) []const u8 {
        return if (e == none) Bridge.window_path else s.path(e);
    }

    /// The entry at `p` (whose hash is `key`).
    fn find(s: *const Snapshot, key: u64, p: []const u8) ?u32 {
        const e = s.index.get(key) orelse return null;
        return if (std.mem.eql(u8, s.path(e), p)) e else null;
    }

    /// Makes this a copy of `nodes`: their paths named as `Bridge` names
    /// them, in one pass (a node's index among its parent's children is
    /// counted as they come).
    fn build(s: *Snapshot, gpa: std.mem.Allocator, nodes: []const semantics.Node, info_list: *std.ArrayList(Info)) error{OutOfMemory}!void {
        s.entries.clearRetainingCapacity();
        s.paths.clearRetainingCapacity();
        s.index.clearRetainingCapacity();
        s.* = .{ .entries = s.entries, .paths = s.paths, .index = s.index };
        try info_list.resize(gpa, nodes.len);
        const info = info_list.items;
        var roots: u32 = 0;
        for (nodes, 0..) |n, i| {
            const raw = if (n.parent) |p| bump(&info[p].raw_kids) else bump(&roots);
            const up = if (n.parent) |p| info[p].near else none;
            const steps: u32 = if (n.id != .none) 0 else if (n.parent) |p| info[p].steps +| 1 else 1;
            info[i] = .{ .entry = none, .near = up, .steps = steps };
            if (steps > Bridge.max_steps) continue;

            var buf: [Bridge.path_prefix.len + 16 + 11]u8 = undefined;
            const at = s.paths.items.len;
            if (n.id != .none) {
                try s.paths.appendSlice(gpa, std.fmt.bufPrint(&buf, Bridge.path_prefix ++ "{x:0>16}", .{@backingInt(n.id)}) catch unreachable);
            } else {
                if (n.parent) |p| {
                    // The parent has a path: it is fewer steps below an
                    // id. Room first: growing moves the parent's path.
                    try s.paths.ensureUnusedCapacity(gpa, s.entries.items[info[p].entry].path_len);
                    s.paths.appendSliceAssumeCapacity(s.path(info[p].entry));
                } else try s.paths.appendSlice(gpa, Bridge.path_prefix ++ "x");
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
                .states = roles.statesOf(n.role, n.state, n.bounds.w, n.bounds.h),
                .name = std.hash.Wyhash.hash(0, n.label),
                .description = std.hash.Wyhash.hash(0, n.description),
                .value = std.hash.Wyhash.hash(0, n.value),
                .node = @intCast(i),
            });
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
            .child = if (first != none) new.path(first) else new.parentPath(parent),
        };
    }
};

/// A state's name as AT-SPI sends it: `invalid_entry` → `invalid-entry`.
fn dashed(comptime name: []const u8) []const u8 {
    comptime {
        var buf: [name.len]u8 = undefined;
        for (name, 0..) |ch, i| buf[i] = if (ch == '_') '-' else ch;
        const out = buf;
        return &out;
    }
}
