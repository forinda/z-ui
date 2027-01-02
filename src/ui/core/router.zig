// SPDX-License-Identifier: MIT

//! `zui.Router` (#1135): an app's typed back stack of screens. Routes
//! are a `union(enum)`, one variant a screen, each carrying the screen's
//! own values (which project, which file); every payload names itself
//! (`title`) and may guard leaving (`canLeave`: a form with unsaved
//! changes) and free what it holds (`deinit`). Checked at compile time,
//! each missing piece an error naming the declaration to add.
//!
//!     const Route = union(enum) { projects: Projects, settings: Settings };
//!     router: zui.Router(Route, 8),
//!     ... router.push(f, .{ .settings = .{} }) ...
//!     ... ui.navigation(.router, page) ... // the builder's node
//!
//! It keeps a `widgets.Navigation` in step (`nav`) for the navigation
//! view: its back button, Alt+Left, Escape and the mouse's back button
//! pop only what `canLeave` lets go (`Navigation.locked`, known before
//! Back is pressed), and a route popped is freed after the frame that
//! last drew it (`flush`, the next build). `follow` opens deep links
//! (`Route.fromUri`) from another launch (`Frame.activations`).

const std = @import("std");
const log = std.log.scoped(.core);
const Ui = @import("Ui.zig");
const navigation = @import("../widgets/navigation.zig");

/// Checks `R` against the route contract and gives what a router calls.
pub fn Routes(comptime R: type) type {
    comptime {
        const info = @typeInfo(R);
        if (info != .@"union" or info.@"union".tag_type == null) @compileError(@typeName(R) ++ ": routes are a union(enum), one variant a screen");
        for (info.@"union".field_names, info.@"union".field_types) |fname, P| {
            if (P == void) @compileError(@typeName(R) ++ "." ++ fname ++ ": give it a payload type with pub fn title(self: *const Self) []const u8");
            if (@typeInfo(P) != .@"struct") @compileError(@typeName(R) ++ "." ++ fname ++ " carries " ++ @typeName(P) ++ ": a route's payload is a struct with pub fn title(self: *const Self) []const u8");
            if (!@hasDecl(P, "title")) @compileError(@typeName(R) ++ "." ++ fname ++ " (" ++ @typeName(P) ++ ") has no title: every screen names itself (the window's title, the back button, screen readers). Add pub fn title(self: *const " ++ @typeName(P) ++ ") []const u8");
            for (@typeInfo(P).@"struct".decl_names) |d| for ([_][]const u8{ "title", "canLeave", "deinit" }) |k| {
                if (!std.mem.eql(u8, d, k) and std.ascii.eqlIgnoreCase(d, k)) @compileError(@typeName(P) ++ "." ++ d ++ ": did you mean " ++ k ++ "? A route's names are case-sensitive");
            };
        }
    }
    return struct {
        pub fn title(r: *const R) []const u8 {
            return switch (r.*) {
                inline else => |*p| p.title(),
            };
        }
        /// Whether it may be left now: a guard known before Back is pressed.
        pub fn canLeave(r: *const R) bool {
            return switch (r.*) {
                inline else => |*p| if (comptime @hasDecl(@TypeOf(p.*), "canLeave")) p.canLeave() else true,
            };
        }
        pub fn deinit(r: *R, gpa: std.mem.Allocator) void {
            switch (r.*) {
                inline else => |*p| if (comptime @hasDecl(@TypeOf(p.*), "deinit")) p.deinit(gpa),
            }
        }
    };
}

/// A back stack of at most `max` routes of `Route` (a `union(enum)`,
/// `Routes` checks it), the root at the bottom.
pub fn Router(comptime Route: type, comptime max: usize) type {
    comptime if (max < 1 or max > navigation.max_depth) @compileError("zui.Router: max is 1 to " ++ std.fmt.comptimePrint("{d}", .{navigation.max_depth}) ++ " (widgets.navigation.max_depth)");
    const R = Routes(Route);
    return struct {
        const Self = @This();
        pub const Routes_ = R;

        gpa: std.mem.Allocator,
        routes: [max]Route = undefined,
        len: usize = 0,
        /// Routes popped, freed by the next `flush` (after the frame
        /// that last drew them).
        gone: [max]Route = undefined,
        gone_len: usize = 0,
        /// Past `gone`'s room, popped routes kept until `flush` too.
        more_gone: std.ArrayList(Route) = .empty,
        /// The frame (`Frame.serial`) `flushFor` last freed in: two views
        /// of one router in a frame free its popped routes once, before
        /// either draws.
        flushed_in: u64 = 0,
        /// The navigation view's stack, kept in step.
        nav: navigation.Navigation = .{},
        /// Counts every change of the routes (#1136: a split view opens
        /// its detail when it moves).
        generation: u32 = 0,

        pub fn init(gpa: std.mem.Allocator, root_route: Route) Self {
            var s: Self = .{ .gpa = gpa };
            s.routes[0] = root_route;
            s.len = 1;
            s.nav = .root(nameOf(0), "");
            s.titles();
            return s;
        }

        /// Frees every route.
        pub fn deinit(s: *Self) void {
            s.flush();
            s.more_gone.deinit(s.gpa);
            for (s.routes[0..s.len]) |*r| R.deinit(r, s.gpa);
            s.len = 0;
        }

        /// The route shown.
        pub fn top(s: *Self) *Route {
            return &s.routes[s.len - 1];
        }

        /// The route at `depth` (0 the root).
        pub fn at(s: *Self, depth: usize) *Route {
            return &s.routes[depth];
        }

        /// Whether Back would go anywhere now: a route under the top, and
        /// the top lets go (`canLeave`).
        pub fn canPop(s: *const Self) bool {
            return s.len > 1 and R.canLeave(&s.routes[s.len - 1]);
        }

        /// Whether every route lets go: the window may close.
        pub fn canLeaveAll(s: *const Self) bool {
            for (s.routes[0..s.len]) |*r| if (!R.canLeave(r)) return false;
            return true;
        }

        /// Pushes `route` over the one shown, remembering the widget
        /// focused in `f` (given it back when popped).
        pub fn push(s: *Self, f: *const Ui.Frame, route: Route) error{TooDeep}!void {
            s.sync(); // a Back the view took this frame: over the page it shows
            if (s.len == max) return error.TooDeep;
            s.nav.push(f, nameOf(s.len), "") catch return error.TooDeep;
            s.routes[s.len] = route;
            s.len += 1;
            s.titles();
            s.generation +%= 1;
        }

        /// Pops the top, when it lets go; false when guarded or at the root.
        pub fn pop(s: *Self) bool {
            // A Back the view took this frame first: the guard asked of
            // the route it leaves showing.
            s.sync();
            if (!s.canPop()) return false;
            s.nav.locked = false;
            s.nav.pop();
            s.sync();
            return true;
        }

        /// Pops down to `depth` routes (at least 1), each guarded: stops
        /// at the first that won't go. How many went.
        pub fn popTo(s: *Self, depth: usize) usize {
            s.sync();
            var n: usize = 0;
            while (s.len > @max(1, depth) and s.pop()) n += 1;
            return n;
        }

        /// The top replaced by `route`, unguarded (a step of one flow).
        pub fn replace(s: *Self, route: Route) void {
            s.sync();
            s.drop(s.routes[s.len - 1]);
            s.routes[s.len - 1] = route;
            s.titles();
            s.generation +%= 1;
        }

        /// Only `route`, everything else dropped unguarded (signing out).
        pub fn reset(s: *Self, route: Route) void {
            for (s.routes[0..s.len]) |r| s.drop(r);
            s.routes[0] = route;
            s.len = 1;
            s.nav = .root(nameOf(0), "");
            s.titles();
            s.generation +%= 1;
        }

        /// Opens what other launches asked (`Frame.activations`'s files
        /// and links) that `Route.fromUri(uri) ?Route` names, each pushed.
        pub fn follow(s: *Self, f: *const Ui.Frame) void {
            if (comptime !@hasDecl(Route, "fromUri")) return;
            for (f.activations) |a| for (a.files) |uri| if (Route.fromUri(uri)) |r| {
                s.push(f, r) catch {
                    var c = r; // not kept: freed
                    R.deinit(&c, s.gpa);
                    return;
                };
            };
        }

        /// Frees the routes popped before this frame, and keeps the
        /// navigation view's stack in step with the routes (a pop the
        /// view made: its back button, Escape). Called as the view is
        /// built; any time after the frame that drew them is safe.
        /// `flush`, at most once a frame: what a view popped this frame
        /// stays until the next, whichever view is built after it.
        pub fn flushFor(s: *Self, serial: u64) void {
            if (serial != 0 and serial == s.flushed_in) return;
            s.flushed_in = serial;
            s.flush();
        }

        pub fn flush(s: *Self) void {
            for (s.gone[0..s.gone_len]) |*r| R.deinit(r, s.gpa);
            s.gone_len = 0;
            for (s.more_gone.items) |*r| R.deinit(r, s.gpa);
            s.more_gone.clearRetainingCapacity();
        }

        /// After the navigation view: its pops into the routes. Before:
        /// the guard for the one shown.
        pub fn sync(s: *Self) void {
            while (s.len > @max(1, s.nav.len)) {
                s.len -= 1;
                s.drop(s.routes[s.len]);
                s.generation +%= 1;
            }
            s.nav.locked = !R.canLeave(&s.routes[s.len - 1]);
            s.nav.guarded = true;
            s.titles();
        }

        fn drop(s: *Self, r: Route) void {
            if (s.gone_len < max) {
                s.gone[s.gone_len] = r;
                s.gone_len += 1;
            } else s.more_gone.append(s.gpa, r) catch {
                // ponytail: out of memory with no room to keep it: left
                // unfreed (leaked), as a frame may still draw it; freeing
                // it here would read freed memory.
                log.warn("router: out of memory: a route dropped unfreed", .{});
            };
        }

        /// The navigation stack's titles from the routes'.
        fn titles(s: *Self) void {
            for (s.routes[0..s.len], 0..) |*r, i| if (i < s.nav.len) s.nav.entries[i].setTitle(R.title(r));
        }

        fn nameOf(depth: usize) []const u8 {
            const names = comptime blk: {
                var out: [max][]const u8 = undefined;
                for (&out, 0..) |*n, i| n.* = std.fmt.comptimePrint("route{d}", .{i});
                break :blk out;
            };
            return names[depth];
        }
    };
}

const testing = std.testing;

const Projects = struct {
    pub fn title(_: *const Projects) []const u8 {
        return "Projects";
    }
};
const Editor = struct {
    dirty: bool = false,
    freed: ?*u32 = null,
    pub fn title(_: *const Editor) []const u8 {
        return "Editor";
    }
    pub fn canLeave(e: *const Editor) bool {
        return !e.dirty;
    }
    pub fn deinit(e: *Editor, _: std.mem.Allocator) void {
        if (e.freed) |c| c.* += 1;
    }
};
const TestRoute = union(enum) {
    projects: Projects,
    editor: Editor,
    pub fn fromUri(uri: []const u8) ?TestRoute {
        return if (std.mem.eql(u8, uri, "app:/editor")) .{ .editor = .{} } else null;
    }
};

test "#1135: push, guarded pop, popTo, replace, reset; popped routes freed at the next flush" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    defer f.end() catch {};
    var freed: u32 = 0;
    var r: Router(TestRoute, 4) = .init(testing.allocator, .{ .projects = .{} });
    defer r.deinit();
    try testing.expect(!r.canPop());
    try r.push(&f, .{ .editor = .{ .dirty = true, .freed = &freed } });
    try testing.expectEqualStrings("Editor", r.nav.top().?.title());
    r.sync();
    try testing.expect(r.nav.locked); // the guard, known before Back
    try testing.expect(!r.pop());
    r.top().editor.dirty = false;
    try testing.expect(r.canPop());
    try testing.expect(r.pop());
    try testing.expectEqual(1, r.len);
    try testing.expectEqual(0, freed); // not yet: the frame may still draw it
    r.flush();
    try testing.expectEqual(1, freed);
    try r.push(&f, .{ .editor = .{ .freed = &freed } });
    try r.push(&f, .{ .editor = .{ .freed = &freed } });
    try r.push(&f, .{ .editor = .{ .freed = &freed } });
    try testing.expectError(error.TooDeep, r.push(&f, .{ .projects = .{} }));
    try testing.expectEqual(2, r.popTo(2));
    r.replace(.{ .projects = .{} });
    r.reset(.{ .projects = .{} });
    r.flush();
    try testing.expectEqual(4, freed);
}

test "#1135: a pop the navigation view made (Back, Escape) reaches the routes; deep links push" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    defer f.end() catch {};
    var r: Router(TestRoute, 4) = .init(testing.allocator, .{ .projects = .{} });
    defer r.deinit();
    try r.push(&f, .{ .editor = .{} });
    r.nav.pop(); // as its back button does
    r.sync();
    try testing.expectEqual(1, r.len);
    const files = [_][]const u8{ "app:/editor", "app:/nothing" };
    f.activations = &.{.{ .kind = .open, .files = &files }};
    r.follow(&f);
    try testing.expectEqual(2, r.len);
    try testing.expect(r.top().* == .editor);
}

test "#1135 review: two Backs in one frame pass a dirty editor under a clean page never" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    defer f.end() catch {};
    var r: Router(TestRoute, 4) = .init(testing.allocator, .{ .projects = .{} });
    defer r.deinit();
    try r.push(&f, .{ .editor = .{ .dirty = true } });
    try r.push(&f, .{ .editor = .{} });
    r.sync();
    r.nav.pop(); // Back
    r.nav.pop(); // and Escape, the same frame
    r.sync();
    try testing.expectEqual(2, r.len); // the dirty one stays
    try testing.expect(r.nav.locked);
}

test "#1135 review: a Back the view took this frame counts before push, replace and popTo" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    defer f.end() catch {};
    var r: Router(TestRoute, 4) = .init(testing.allocator, .{ .projects = .{} });
    defer r.deinit();
    // Push after a pending Back: over the page shown, and kept.
    try r.push(&f, .{ .editor = .{} });
    try r.push(&f, .{ .editor = .{} });
    r.sync();
    r.nav.pop();
    try r.push(&f, .{ .projects = .{} });
    r.sync();
    try testing.expectEqual(3, r.len);
    try testing.expectEqual(3, r.nav.len);
    try testing.expect(r.top().* == .projects);
    // Replace after a pending Back: the page shown is replaced.
    r.nav.pop();
    r.replace(.{ .projects = .{} });
    r.sync();
    try testing.expectEqual(2, r.len);
    try testing.expect(r.top().* == .projects);
    // popTo after a pending Back: no more than asked.
    try r.push(&f, .{ .editor = .{} });
    r.sync();
    r.nav.pop();
    try testing.expectEqual(0, r.popTo(2));
    try testing.expectEqual(2, r.len);
}

test "#1135 review: two views of one router in a frame free its popped routes once, not while drawn" {
    const t_ui = @import("../widgets/test_ui.zig");
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var f = try t.frame(100, 100, 1);
    defer f.end() catch {};
    var freed: u32 = 0;
    var r: Router(TestRoute, 4) = .init(testing.allocator, .{ .projects = .{} });
    defer r.deinit();
    try r.push(&f, .{ .editor = .{ .freed = &freed } });
    r.sync();
    r.flushFor(f.serial); // the first view
    r.nav.pop(); // its Escape
    r.sync();
    r.flushFor(f.serial); // the second, the same frame: kept
    try testing.expectEqual(0, freed);
    r.flushFor(f.serial + 1); // the next frame
    try testing.expectEqual(1, freed);
}
