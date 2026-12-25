//! `zui.History`: undo and redo of an app's own changes (#837), as
//! commands: each change is a value that knows how to apply itself to
//! the app's state and how to revert it (the command pattern, GoF's
//! Command with undo). Changes made between `begin` and `end` are one
//! step, undone and redone whole; at most `Options.max_steps` steps are
//! kept, the oldest dropped first.
//!
//! The Edit menu and Ctrl+Z / Ctrl+Shift+Z go to the focused text widget
//! first, as `Frame.edit` sends them, else to this history: give the
//! app's action list `actions()` and, when one of them is heard, call
//! `edit` with its op.
//!
//! `Change` is the app's type, with
//!   `pub fn apply(c: *const Change, ctx: Ctx) !void` (do, and redo) and
//!   `pub fn revert(c: *const Change, ctx: Ctx) !void` (undo),
//! and, when it owns memory, `pub fn deinit(c: *Change, gpa) void`,
//! called when the history lets it go. `apply` and `revert` must be all
//! or nothing: one that fails leaves `ctx` as it found it (allocate
//! first, then change), since the history can't know what it touched.
//!
//! When putting back a failed step fails too, the state is part way into
//! that step: the history keeps where (`cut`) and returns
//! `error.Inconsistent`; the next `undo` or `redo` goes on from there to
//! the step's start or end, nothing done twice. `do` waits until then.
//!
//! Spec: https://en.wikipedia.org/wiki/Command_pattern

const std = @import("std");
const Ui = @import("Ui.zig");
const action = @import("action.zig");

// ponytail: one history per caller and no merging of like changes
// (typing joined into one step is `TextHistory`'s). Add a `merge` hook
// on `Change` when an app wants runs of small changes as one step.

/// What a history keeps: at most `max_steps` steps (1 or more).
pub const Options = struct { max_steps: usize = 100 };

/// A history of `Change`s applied to a `Ctx` (a pointer to the app's
/// state, or whatever `apply` and `revert` take).
pub fn History(comptime Ctx: type, comptime Change: type) type {
    comptime {
        if (!@hasDecl(Change, "apply") or !@hasDecl(Change, "revert"))
            @compileError(@typeName(Change) ++ " needs `apply` and `revert` (zui.History)");
    }
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        opts: Options,
        /// Every change kept, oldest first; `ends[i]` is where step i
        /// ends in it.
        changes: std.ArrayList(Change) = .empty,
        ends: std.ArrayList(usize) = .empty,
        /// Steps done: those before it can be undone, those from it on
        /// redone.
        done: usize = 0,
        /// Changes of the step `begin` opened, not ended yet; null with
        /// none open.
        open: ?usize = null,
        /// A step left part way (`error.Inconsistent`): its index, and how
        /// many of the changes held so far are applied (its first `at`).
        cut: ?struct { step: usize, at: usize } = null,

        pub fn init(gpa: std.mem.Allocator, opts: Options) Self {
            return .{ .gpa = gpa, .opts = .{ .max_steps = @max(opts.max_steps, 1) } };
        }

        pub fn deinit(h: *Self) void {
            for (h.changes.items) |*c| free(h.gpa, c);
            h.changes.deinit(h.gpa);
            h.ends.deinit(h.gpa);
            h.* = undefined;
        }

        /// Opens a step: changes `do`ne until `end` are undone and
        /// redone together. Nested `begin`s join the open step.
        pub fn begin(h: *Self) void {
            if (h.open == null) h.open = 0;
        }

        /// Closes the step `begin` opened; one with no change is no step.
        pub fn end(h: *Self) void {
            h.open = null;
        }

        /// Applies `change` to `ctx` and keeps it: a step of its own, or
        /// part of the one `begin` opened. What was undone can't be redone
        /// after. Out of memory, or `apply` failing, leaves the state and
        /// the history as they were (`change` not kept: freed if it has a
        /// `deinit`).
        pub fn do(h: *Self, ctx: Ctx, change: Change) !void {
            var c = change;
            errdefer free(h.gpa, &c);
            // The state is part way into a step: finish it first.
            if (h.cut != null) return error.Inconsistent;
            // Room first, so nothing fails once the change is applied.
            try h.changes.ensureUnusedCapacity(h.gpa, 1);
            try h.ends.ensureUnusedCapacity(h.gpa, 1);
            try c.apply(ctx);
            h.dropRedo();
            h.changes.appendAssumeCapacity(c);
            if (h.open) |n| {
                if (n > 0) {
                    h.ends.items[h.ends.items.len - 1] = h.changes.items.len;
                } else {
                    h.ends.appendAssumeCapacity(h.changes.items.len);
                    h.done += 1;
                }
                h.open = n + 1;
            } else {
                h.ends.appendAssumeCapacity(h.changes.items.len);
                h.done += 1;
            }
            h.cap();
        }

        pub fn canUndo(h: *const Self) bool {
            return h.cut != null or h.done > 0;
        }

        pub fn canRedo(h: *const Self) bool {
            return h.cut != null or h.done < h.ends.items.len;
        }

        /// Where step `k`'s changes start and end.
        fn span(h: *const Self, k: usize) struct { usize, usize } {
            return .{ if (k > 0) h.ends.items[k - 1] else 0, h.ends.items[k] };
        }

        /// Reverts a cut step's applied changes from `cut.at` down: the
        /// step undone, or a new cut where a revert failed.
        fn undoCut(h: *Self, ctx: Ctx) !bool {
            const c = &h.cut.?;
            const from, _ = h.span(c.step);
            while (c.at > from) {
                try h.changes.items[c.at - 1].revert(ctx);
                c.at -= 1;
            }
            h.done = c.step;
            h.cut = null;
            return true;
        }

        /// Applies a cut step's changes from `cut.at` on: the step done, or
        /// a new cut where an apply failed.
        fn redoCut(h: *Self, ctx: Ctx) !bool {
            const c = &h.cut.?;
            _, const to = h.span(c.step);
            while (c.at < to) {
                try h.changes.items[c.at].apply(ctx);
                c.at += 1;
            }
            h.done = c.step + 1;
            h.cut = null;
            return true;
        }

        /// Reverts the last step done, its changes last first; false with
        /// none. A `revert` failing puts back the changes of that step it
        /// had reverted (applied again, first first) and returns its error:
        /// the step stays done. One of those failing too leaves the step cut
        /// there (`error.Inconsistent`); an undo after goes on from the cut.
        pub fn undo(h: *Self, ctx: Ctx) !bool {
            h.open = null;
            if (h.cut != null) return h.undoCut(ctx);
            if (!h.canUndo()) return false;
            const from, const to = h.span(h.done - 1);
            var i = to;
            while (i > from) : (i -= 1) {
                h.changes.items[i - 1].revert(ctx) catch |e| {
                    for (h.changes.items[i..to], i..) |*c, k| c.apply(ctx) catch {
                        // Applied: the step's first `k`.
                        h.cut = .{ .step = h.done - 1, .at = k };
                        return error.Inconsistent;
                    };
                    return e;
                };
            }
            h.done -= 1;
            return true;
        }

        /// Applies again the step last undone, first first; false with
        /// none. A failing `apply` reverts what it had applied and returns
        /// its error: the step stays undone (`error.Inconsistent` and a
        /// cut, as `undo`'s, when that fails too).
        pub fn redo(h: *Self, ctx: Ctx) !bool {
            h.open = null;
            if (h.cut != null) return h.redoCut(ctx);
            if (!h.canRedo()) return false;
            const from, const to = h.span(h.done);
            for (h.changes.items[from..to], from..) |*c, i| {
                c.apply(ctx) catch |e| {
                    var j = i;
                    while (j > from) : (j -= 1) h.changes.items[j - 1].revert(ctx) catch {
                        // Applied: the step's first `j`.
                        h.cut = .{ .step = h.done, .at = j };
                        return error.Inconsistent;
                    };
                    return e;
                };
            }
            h.done += 1;
            return true;
        }

        /// The app's Undo and Redo, for its action list (and so its Edit
        /// menu and its shortcuts): Ctrl+Z, Ctrl+Shift+Z, enabled when
        /// the focused text widget or this history has something to undo
        /// or redo. When one is heard, call `edit` with its op (`opOf`).
        /// A focused text field keeps its own Ctrl+Z (`action.dispatch`).
        pub fn actions(h: *const Self, f: *const Ui.Frame) [2]action.Action {
            return .{
                .{ .name = undo_name, .label = "Undo", .shortcut = .ctrl(.z), .enabled = h.canEdit(f, .undo) },
                .{ .name = redo_name, .label = "Redo", .shortcut = .{ .key = .z, .mods = .{ .ctrl = true, .shift = true } }, .enabled = h.canEdit(f, .redo) },
            };
        }

        /// Undo or redo, wherever it goes: the focused text widget's when
        /// it takes it (`Frame.canEdit`, sent by `Frame.edit`), else this
        /// history's. True when something was undone or redone here.
        pub fn edit(h: *Self, f: *Ui.Frame, ctx: Ctx, op: Ui.EditOp) !bool {
            if (f.canEdit(op)) {
                f.edit(op);
                return false;
            }
            return switch (op) {
                .undo => h.undo(ctx),
                .redo => h.redo(ctx),
                else => false,
            };
        }

        /// Whether undo or redo goes anywhere: the focused text widget,
        /// or this history.
        pub fn canEdit(h: *const Self, f: *const Ui.Frame, op: Ui.EditOp) bool {
            if (f.canEdit(op)) return true;
            return switch (op) {
                .undo => h.canUndo(),
                .redo => h.canRedo(),
                else => false,
            };
        }

        /// Forgets every step, done or undone (the state stays as it is).
        pub fn clear(h: *Self) void {
            for (h.changes.items) |*c| free(h.gpa, c);
            h.changes.clearRetainingCapacity();
            h.ends.clearRetainingCapacity();
            h.done = 0;
            h.open = null;
            h.cut = null;
        }

        fn dropRedo(h: *Self) void {
            if (h.open != null and h.open.? > 0) return; // within its own step
            const keep = if (h.done > 0) h.ends.items[h.done - 1] else 0;
            for (h.changes.items[keep..]) |*c| free(h.gpa, c);
            h.changes.shrinkRetainingCapacity(keep);
            h.ends.shrinkRetainingCapacity(h.done);
        }

        fn cap(h: *Self) void {
            while (h.ends.items.len > h.opts.max_steps) {
                const n = h.ends.items[0];
                for (h.changes.items[0..n]) |*c| free(h.gpa, c);
                h.changes.replaceRangeAssumeCapacity(0, n, &.{});
                _ = h.ends.orderedRemove(0);
                for (h.ends.items) |*e| e.* -= n;
                h.done -= 1;
            }
        }

        fn free(gpa: std.mem.Allocator, c: *Change) void {
            if (@hasDecl(Change, "deinit")) c.deinit(gpa);
        }
    };
}

/// The names `History.actions` gives Undo and Redo.
pub const undo_name = "undo";
pub const redo_name = "redo";

/// The op of an action `History.actions` gave, by its name; null for
/// another's.
pub fn opOf(name: []const u8) ?Ui.EditOp {
    if (std.mem.eql(u8, name, undo_name)) return .undo;
    if (std.mem.eql(u8, name, redo_name)) return .redo;
    return null;
}

const testing = std.testing;

/// A list of numbers, changed by inserts and removals.
const Doc = struct {
    items: std.ArrayList(i32) = .empty,
    gpa: std.mem.Allocator,
    /// `revert` fails on this value, for the rollback tests.
    poison: ?i32 = null,
    /// `apply` fails on this value.
    poison_apply: ?i32 = null,
};

const Edit = union(enum) {
    insert: struct { at: usize, value: i32 },
    remove: struct { at: usize, value: i32 },

    pub fn apply(e: *const Edit, d: *Doc) !void {
        if (d.poison_apply) |p| if (e.* == .insert and e.insert.value == p) return error.Poisoned;
        switch (e.*) {
            .insert => |i| try d.items.insert(d.gpa, i.at, i.value),
            .remove => |r| _ = d.items.orderedRemove(r.at),
        }
    }
    pub fn revert(e: *const Edit, d: *Doc) !void {
        if (d.poison) |p| if (e.* == .insert and e.insert.value == p) return error.Poisoned;
        switch (e.*) {
            .insert => |i| _ = d.items.orderedRemove(i.at),
            .remove => |r| try d.items.insert(d.gpa, r.at, r.value),
        }
    }
};

const H = History(*Doc, Edit);

fn expectItems(d: *const Doc, want: []const i32) !void {
    try testing.expectEqualSlices(i32, want, d.items.items);
}

test "#837: a step of several changes is undone and redone whole" {
    var d: Doc = .{ .gpa = testing.allocator };
    defer d.items.deinit(testing.allocator);
    var h: H = .init(testing.allocator, .{});
    defer h.deinit();
    try h.do(&d, .{ .insert = .{ .at = 0, .value = 1 } });
    h.begin();
    try h.do(&d, .{ .insert = .{ .at = 1, .value = 2 } });
    try h.do(&d, .{ .insert = .{ .at = 2, .value = 3 } });
    try h.do(&d, .{ .remove = .{ .at = 0, .value = 1 } });
    h.end();
    try expectItems(&d, &.{ 2, 3 });
    try testing.expect(try h.undo(&d));
    try expectItems(&d, &.{1});
    try testing.expect(try h.undo(&d));
    try expectItems(&d, &.{});
    try testing.expect(!try h.undo(&d));
    try testing.expect(try h.redo(&d));
    try testing.expect(try h.redo(&d));
    try expectItems(&d, &.{ 2, 3 });
    try testing.expect(!try h.redo(&d));
}

test "#837: a change after an undo drops what could be redone; an empty step is none" {
    var d: Doc = .{ .gpa = testing.allocator };
    defer d.items.deinit(testing.allocator);
    var h: H = .init(testing.allocator, .{});
    defer h.deinit();
    try h.do(&d, .{ .insert = .{ .at = 0, .value = 1 } });
    try h.do(&d, .{ .insert = .{ .at = 1, .value = 2 } });
    _ = try h.undo(&d);
    try h.do(&d, .{ .insert = .{ .at = 1, .value = 9 } });
    try testing.expect(!h.canRedo());
    try expectItems(&d, &.{ 1, 9 });
    h.begin();
    h.end();
    try testing.expectEqual(2, h.ends.items.len);
    _ = try h.undo(&d);
    _ = try h.undo(&d);
    try expectItems(&d, &.{});
}

test "#837: at most max_steps steps, the oldest dropped" {
    var d: Doc = .{ .gpa = testing.allocator };
    defer d.items.deinit(testing.allocator);
    var h: H = .init(testing.allocator, .{ .max_steps = 2 });
    defer h.deinit();
    for (0..4) |i| try h.do(&d, .{ .insert = .{ .at = i, .value = @intCast(i) } });
    try testing.expect(try h.undo(&d));
    try testing.expect(try h.undo(&d));
    try testing.expect(!try h.undo(&d));
    try expectItems(&d, &.{ 0, 1 });
    try testing.expect(try h.redo(&d));
    try expectItems(&d, &.{ 0, 1, 2 });
}

test "#837: out of memory, or apply failing, leaves the state and the history as they were" {
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var d: Doc = .{ .gpa = gpa };
            defer d.items.deinit(gpa);
            var h: H = .init(gpa, .{});
            defer h.deinit();
            h.do(&d, .{ .insert = .{ .at = 0, .value = 1 } }) catch |e| {
                try expectItems(&d, &.{});
                try testing.expect(!h.canUndo());
                return e;
            };
            h.begin();
            h.do(&d, .{ .insert = .{ .at = 1, .value = 2 } }) catch |e| {
                // Nothing applied or kept.
                try expectItems(&d, &.{1});
                try testing.expectEqual(1, h.done);
                try testing.expectEqual(1, h.changes.items.len);
                return e;
            };
            h.end();
            _ = try h.undo(&d);
            try expectItems(&d, &.{1});
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "#837: a revert failing mid-step puts back what it reverted; the step stays done" {
    var d: Doc = .{ .gpa = testing.allocator };
    defer d.items.deinit(testing.allocator);
    var h: H = .init(testing.allocator, .{});
    defer h.deinit();
    h.begin();
    try h.do(&d, .{ .insert = .{ .at = 0, .value = 1 } });
    try h.do(&d, .{ .insert = .{ .at = 1, .value = 2 } });
    try h.do(&d, .{ .insert = .{ .at = 2, .value = 3 } });
    h.end();
    d.poison = 2;
    try testing.expectError(error.Poisoned, h.undo(&d));
    try expectItems(&d, &.{ 1, 2, 3 });
    try testing.expect(h.canUndo() and !h.canRedo());
    d.poison = null;
    try testing.expect(try h.undo(&d));
    try expectItems(&d, &.{});
}

test "#837 review: putting back a failed step that fails too keeps where it was cut; undo or redo go on from there" {
    var d: Doc = .{ .gpa = testing.allocator };
    defer d.items.deinit(testing.allocator);
    var h: H = .init(testing.allocator, .{});
    defer h.deinit();
    h.begin();
    try h.do(&d, .{ .insert = .{ .at = 0, .value = 1 } });
    try h.do(&d, .{ .insert = .{ .at = 1, .value = 2 } });
    h.end();
    // Undo reverts 2, then fails on 1; applying 2 again fails too: cut
    // with 1 applied, `do` refused until it's settled.
    d.poison = 1;
    d.poison_apply = 2;
    try testing.expectError(error.Inconsistent, h.undo(&d));
    try expectItems(&d, &.{1});
    try testing.expect(h.canUndo() and h.canRedo());
    try testing.expectError(error.Inconsistent, h.do(&d, .{ .insert = .{ .at = 0, .value = 9 } }));
    // Undo goes on from the cut: 1 reverted once the poison is gone.
    try testing.expectError(error.Poisoned, h.undo(&d)); // still poisoned: still cut
    d.poison = null;
    try testing.expect(try h.undo(&d));
    try expectItems(&d, &.{});
    try testing.expect(!h.canUndo() and h.canRedo());
    // Redo the same way: applies 1, fails on 2, reverting 1 fails: cut
    // with 1 applied; a redo then finishes the step, 1 not applied twice.
    d.poison_apply = 2;
    d.poison = 1;
    try testing.expectError(error.Inconsistent, h.redo(&d));
    try expectItems(&d, &.{1});
    d.poison_apply = null;
    try testing.expect(try h.redo(&d));
    try expectItems(&d, &.{ 1, 2 });
    try testing.expect(h.canUndo() and !h.canRedo());
}

test "#837: a change's deinit is called when the history lets it go" {
    const Owned = struct {
        text: []u8,
        pub fn apply(_: *const @This(), _: *u32) !void {}
        pub fn revert(_: *const @This(), _: *u32) !void {}
        pub fn deinit(o: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(o.text);
        }
    };
    var n: u32 = 0;
    var h: History(*u32, Owned) = .init(testing.allocator, .{ .max_steps = 1 });
    defer h.deinit();
    for (0..3) |_| try h.do(&n, .{ .text = try testing.allocator.dupe(u8, "x") }); // capped
    _ = try h.undo(&n);
    try h.do(&n, .{ .text = try testing.allocator.dupe(u8, "y") }); // drops the redo
}

/// A text field over an app's list with its history: Ctrl+Z through the
/// app's actions, and F5 as an Edit menu's Undo.
const RouteApp = struct {
    gpa: std.mem.Allocator,
    doc: Doc,
    h: H,
    text: std.ArrayList(u8) = .empty,
    field_history: @import("../widgets/edit.zig").TextHistory,
    fn build(app: *RouteApp, f: *Ui.Frame) !void {
        _ = try @import("../widgets/text_input.zig").textInput(f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, app.gpa, &app.text, .{ .history = &app.field_history });
        for (f.events) |e| if (e == .key and e.key.pressed and e.key.sym == .f5) {
            _ = try app.h.edit(f, &app.doc, .undo);
        };
        const acts = app.h.actions(f);
        for (try action.dispatch(f, &acts)) |k| if (opOf(acts[k].name)) |op| {
            _ = try app.h.edit(f, &app.doc, op);
        };
    }
};

fn press(w: anytype, sym: @import("../platform/key.zig").Key, mods: @import("../platform/key.zig").Mods) void {
    w.inject(.{ .key = .{ .sym = sym, .code = 0, .mods = mods, .pressed = true } });
    w.inject(.{ .key = .{ .sym = sym, .code = 0, .mods = mods, .pressed = false } });
}

test "#837: the Edit menu's Undo and Ctrl+Z go to the focused text field first, else the app's history" {
    const Headless = @import("../platform/headless/Window.zig");
    var w: Headless = try .open(testing.allocator, 300, 100, 1);
    defer w.close();
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var app: RouteApp = .{ .gpa = testing.allocator, .doc = .{ .gpa = testing.allocator }, .h = .init(testing.allocator, .{}), .field_history = .init(testing.allocator) };
    defer app.doc.items.deinit(testing.allocator);
    defer app.h.deinit();
    defer app.text.deinit(testing.allocator);
    defer app.field_history.deinit();
    try app.h.do(&app.doc, .{ .insert = .{ .at = 0, .value = 1 } });
    try app.h.do(&app.doc, .{ .insert = .{ .at = 1, .value = 2 } });
    // Nothing focused: Ctrl+Z and the menu's Undo are the app's.
    try ui.run(std.testing.io, &w, &app, RouteApp.build);
    press(&w, .z, .{ .ctrl = true });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, RouteApp.build);
    try expectItems(&app.doc, &.{1});
    press(&w, .z, .{ .ctrl = true, .shift = true });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, RouteApp.build);
    try expectItems(&app.doc, &.{ 1, 2 });
    // The field focused with an edit of its own: both go to it.
    w.inject(.{ .pointer_motion = .{ .x = 10, .y = 10 } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = true, .x = 10, .y = 10 } });
    w.inject(.{ .pointer_button = .{ .button = .left, .pressed = false, .x = 10, .y = 10 } });
    w.inject(.{ .text = .init("hi") });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, RouteApp.build);
    try testing.expectEqualStrings("hi", app.text.items);
    press(&w, .z, .{ .ctrl = true });
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, RouteApp.build);
    try testing.expectEqualStrings("", app.text.items);
    try expectItems(&app.doc, &.{ 1, 2 });
    press(&w, .f5, .{});
    w.advance(1000);
    try ui.run(std.testing.io, &w, &app, RouteApp.build);
    try expectItems(&app.doc, &.{ 1, 2 }); // the field took it
}
