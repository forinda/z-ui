// SPDX-License-Identifier: MIT

//! `zui.Resource(T)` (#835): data loaded from a server, by key, as a
//! frame reads it. `get` gives a `View`: `loading` until the first answer,
//! `loaded` with the value the app's parse function made of the body,
//! `stale` (the value shown while it's fetched again: older than
//! `Options.fresh_ms`, or `refresh` asked), `failed` with why (the request
//! couldn't start, the network, a status that isn't 2xx, the parse). The
//! key is the URL, fetched with GET through `Net.fetchOwn` (zui's own
//! requests: never in `Frame.fetched`), tried again with backoff as
//! `Net.Request.retry` says (E47's retries).
//!
//! A frame's `get` records the key's version in its window's reads, as a
//! `State`'s (#834): an answer landing builds again only the windows that
//! read it. The loop polls a resource each turn (`Ui.addPoller`): answers
//! are taken, parsed and swapped in there, on the loop's thread, never in
//! a frame, so a `*const T` a frame was given stays for that frame. After
//! frames are built, a key no window's last frame read goes (its request
//! cancelled), as the text run cache drops runs no frame drew.
//!
//! `mutate` shows a change at once (optimistic) and sends the app's
//! request for it; a 2xx answer fetches the key again (the reply's body
//! isn't read), anything else puts back the value before and keeps why
//! in `View.refused` until `clearRefusal` or the next `mutate`. One
//! mutation a key at a time (`error.Busy`); a fetch landing while one is
//! on its way is dropped and the key fetched again after it.
//!
//! The pattern is SWR's and TanStack Query's (stale-while-revalidate,
//! RFC 5861's idea on the client): https://tanstack.com/query/latest
// ponytail: the body is parsed on the loop's thread (a big one shows in
// frame times: parse off it if so); stale keys are fetched again when
// read, not on a timer; one mutation a key; the key is the URL with
// `Options.headers` for all (no request function); no cache shared
// between resources; bodies are held to 1 MiB by default (`Options.limits`)
// and parsed whole (a streaming parse if apps need bigger ones).

const std = @import("std");
const Ui = @import("Ui.zig");
const Net = @import("../net/Net.zig");
const state = @import("state.zig");

/// Why a key has no value, or a mutation was refused.
pub const Failure = union(enum) {
    /// The request couldn't start: `NoIo` outside `Ui.run`, too many
    /// requests, a URL that isn't one. Tried again at the next `get`.
    start: Net.FetchError,
    /// It went out and failed: the network, TLS, a timeout, a body past
    /// `Options.limits`...
    net: Net.Error,
    /// The server answered with a status that isn't 2xx.
    status: u16,
    /// The app's parse function refused the body.
    parse: anyerror,
};

/// Data of type `T` loaded by key (see the file's header). Made by
/// `init`, freed by `deinit`, both on the loop's thread. `T` with a
/// `pub fn deinit(*T, gpa)` is freed with it, else it is plain data.
pub fn Resource(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The app's reading of a 2xx body (bytes valid for the call);
        /// what it allocates comes from `gpa` and goes with `T.deinit`.
        pub const Parse = *const fn (gpa: std.mem.Allocator, body: []const u8) anyerror!T;

        /// How a resource fetches and how long its values stay fresh.
        pub const Options = struct {
            /// How long a value is fresh: read later, it shows as `stale`
            /// while it is fetched again.
            fresh_ms: u32 = 30_000,
            /// Each fetch's retries (`Net.Request.retry`); null: once.
            retry: ?Net.Retry = .{},
            /// A body past `body_bytes` (1 MiB) is `failed(net TooLarge)`.
            limits: Net.Limits = .{ .body_bytes = 1 << 20 },
            timeouts: Net.Timeouts = .{},
            /// Sent with every fetch; borrowed for the resource's life.
            headers: []const Net.Header = &.{},
        };

        /// Where a key's value is.
        pub const Status = union(enum) {
            /// Nothing yet: the first fetch is on its way.
            loading,
            /// The value, fresh.
            loaded: *const T,
            /// The value, older than `fresh_ms` or being fetched again.
            stale: *const T,
            /// No value came: why.
            failed: Failure,
        };

        /// A key as a frame sees it. Pointers valid for the frame.
        pub const View = struct {
            status: Status,
            /// The value shown, whatever the status (the last one that
            /// came, or a mutation's): null before any.
            last: ?*const T,
            /// Why the last mutation was refused (rolled back).
            refused: ?Failure,
            /// A mutation is on its way.
            mutating: bool,
        };

        const Entry = struct {
            version: state.Version = .{},
            /// The fetch on its way.
            fetch: ?u32 = null,
            value: ?T = null,
            /// When `value` or `failure` came (the frame clock).
            at_ms: i64 = 0,
            /// The last fetch's failure, cleared by a value.
            failure: ?Failure = null,
            /// The mutation on its way, and the value before it.
            mutation: ?u32 = null,
            previous: ?T = null,
            refused: ?Failure = null,
            /// Fetch again once the mutation is answered.
            refetch: bool = false,
            /// `fetch` began before the mutation since: its answer is
            /// dropped (the key fetched again), whenever it lands.
            fetch_stale: bool = false,
        };

        ui: *Ui,
        gpa: std.mem.Allocator,
        parse: Parse,
        opts: Options,
        /// By key (owned); entries at stable addresses (reads point at
        /// their versions).
        entries: std.StringArrayHashMapUnmanaged(*Entry) = .empty,

        /// A resource polled by `ui`'s loop until `deinit`.
        pub fn init(ui: *Ui, gpa: std.mem.Allocator, parse: Parse, opts: Options) error{OutOfMemory}!*Self {
            const r = try gpa.create(Self);
            errdefer gpa.destroy(r);
            r.* = .{ .ui = ui, .gpa = gpa, .parse = parse, .opts = opts };
            try ui.addPoller(.{ .ctx = r, .poll = pollErased, .sweep = sweepErased });
            return r;
        }

        /// Cancels what's on its way and frees every key.
        pub fn deinit(r: *Self) void {
            r.ui.removePoller(r);
            const net = &r.ui.net;
            for (r.entries.keys(), r.entries.values()) |k, e| {
                // Nothing left in `Net`: an answer still coming is
                // destroyed as it lands (`discardOwn`).
                for ([_]?u32{ e.fetch, e.mutation }) |id| if (id) |x| net.discardOwn(x);
                r.ui.forget(&e.version);
                r.drop(k, e);
            }
            r.entries.deinit(r.gpa);
            r.gpa.destroy(r);
        }

        /// `key`'s data for frame `f` (its window built again when it
        /// changes): fetched when not yet, after a failure to start, or
        /// once its value is older than `fresh_ms`.
        pub fn get(r: *Self, f: *Ui.Frame, key: []const u8) error{OutOfMemory}!View {
            const e = try r.entry(key);
            if (e.fetch == null and e.mutation == null and r.due(e, f.time_ms)) r.start(e, key, f.time_ms);
            if (f.reads) |rd| rd.record(.{ .version = &e.version, .seen = e.version.n.load(.monotonic) });
            return r.viewOf(e, f.time_ms);
        }

        /// Fetches `key` again now (shown `stale` meanwhile); after the
        /// mutation on its way, if any. A key not read yet: nothing.
        pub fn refresh(r: *Self, f: *Ui.Frame, key: []const u8) void {
            const e = r.entries.get(key) orelse return;
            if (e.mutation != null) {
                e.refetch = true;
            } else if (e.fetch == null) r.start(e, key, f.time_ms);
        }

        /// Shows `value` (taken over, unless this fails) for `key` at
        /// once and sends `request`; refused, the value before comes
        /// back (see the file's header). `error.Busy` while another
        /// mutation of the key is on its way; `request` refused by `Net`
        /// its error. A fetch on its way is dropped when it lands.
        pub fn mutate(r: *Self, f: *Ui.Frame, key: []const u8, value: T, request: Net.Request) (error{Busy} || Net.FetchError)!void {
            const e = try r.entry(key);
            if (e.mutation != null) return error.Busy;
            // A stream's head is never taken by `takeOwn`: it would wait forever.
            if (request.stream != null) return error.InvalidRequest;
            e.mutation = try r.ui.net.fetchOwn(request, f.time_ms);
            // A fetch begun before it predates it whenever it lands.
            if (e.fetch != null) e.fetch_stale = true;
            e.previous = e.value;
            e.value = value;
            e.failure = null;
            e.refused = null;
            r.bump(e);
        }

        /// Forgets `key`'s refusal (`View.refused`).
        pub fn clearRefusal(r: *Self, key: []const u8) void {
            const e = r.entries.get(key) orelse return;
            if (e.refused == null) return;
            e.refused = null;
            r.bump(e);
        }

        /// Takes the answers that came (`Ui.run` each turn, loop
        /// thread); when to look again (out of memory: soon).
        pub fn poll(r: *Self, now_ms: i64) ?i64 {
            const net = &r.ui.net;
            var again: ?i64 = null;
            var arena: std.heap.ArenaAllocator = .init(r.gpa);
            defer arena.deinit();
            for (r.entries.keys(), r.entries.values()) |k, e| {
                defer _ = arena.reset(.retain_capacity);
                var moved = false;
                // The fetch first: one landing while a mutation waits
                // may predate it.
                if (e.fetch) |id| if (net.takeOwn(id, arena.allocator()) catch blk: {
                    again = now_ms + retry_ms;
                    break :blk null;
                }) |got| {
                    e.fetch = null;
                    moved = true;
                    if (e.mutation != null or e.fetch_stale) e.refetch = true else r.land(e, got.result, now_ms);
                    e.fetch_stale = false;
                };
                if (e.mutation) |id| if (net.takeOwn(id, arena.allocator()) catch blk: {
                    again = now_ms + retry_ms;
                    break :blk null;
                }) |got| {
                    e.mutation = null;
                    moved = true;
                    r.settle(e, got.result);
                    // Kept by the sweep for it: unread, it may go now.
                    r.ui.sweep_owed = true;
                };
                if (e.refetch and e.mutation == null and e.fetch == null) {
                    e.refetch = false;
                    r.start(e, k, now_ms);
                    moved = true;
                }
                if (moved) r.bump(e);
            }
            return again;
        }

        /// Out of memory taking an answer: looked at again this soon.
        const retry_ms = 50;

        /// Drops the keys no window's last frame read (`mark` not on
        /// their versions), but those with a mutation on its way.
        pub fn sweep(r: *Self, mark: u32) void {
            var i = r.entries.count();
            while (i > 0) {
                i -= 1;
                const e = r.entries.values()[i];
                if (e.version.mark == mark or e.mutation != null) continue;
                // Waiting to be tried again or in flight: never sent again,
                // its answer never kept.
                if (e.fetch) |id| r.ui.net.discardOwn(id);
                // Out of the map first: it may hash the key it removes.
                const k = r.entries.keys()[i];
                r.entries.swapRemoveAt(i);
                r.drop(k, e);
            }
        }

        fn pollErased(ctx: *anyopaque, now_ms: i64) ?i64 {
            const r: *Self = @ptrCast(@alignCast(ctx));
            return r.poll(now_ms);
        }

        fn sweepErased(ctx: *anyopaque, mark: u32) void {
            const r: *Self = @ptrCast(@alignCast(ctx));
            r.sweep(mark);
        }

        fn entry(r: *Self, key: []const u8) error{OutOfMemory}!*Entry {
            if (r.entries.get(key)) |e| return e;
            try r.entries.ensureUnusedCapacity(r.gpa, 1);
            const k = try r.gpa.dupe(u8, key);
            errdefer r.gpa.free(k);
            const e = try r.gpa.create(Entry);
            e.* = .{};
            r.entries.putAssumeCapacityNoClobber(k, e);
            return e;
        }

        fn due(r: *const Self, e: *const Entry, now_ms: i64) bool {
            // Not started, or a parse out of memory: nothing the server
            // said, so not held to `fresh_ms`.
            if (e.failure) |x| switch (x) {
                .start => return true,
                .parse => |err| if (err == error.OutOfMemory) return true,
                else => {},
            };
            if (e.value == null and e.failure == null) return true;
            return now_ms - e.at_ms >= r.opts.fresh_ms;
        }

        /// Starts a fetch; a view it changes (a value or failure shown
        /// stale or loading, a new failure to start) builds its readers.
        fn start(r: *Self, e: *Entry, key: []const u8, now_ms: i64) void {
            const was = e.failure;
            e.fetch = r.ui.net.fetchOwn(.{
                .url = key,
                .headers = r.opts.headers,
                .limits = r.opts.limits,
                .timeouts = r.opts.timeouts,
                .retry = r.opts.retry,
            }, now_ms) catch |err| {
                e.failure = .{ .start = err };
                e.at_ms = now_ms;
                const same = if (was) |x| x == .start and x.start == err else false;
                if (!same) r.bump(e);
                return;
            };
            if (was != null or e.value != null) r.bump(e);
        }

        /// A fetch's answer.
        fn land(r: *Self, e: *Entry, result: Net.Error!Net.Response, now_ms: i64) void {
            e.at_ms = now_ms;
            const resp = result catch |err| {
                e.failure = .{ .net = err };
                return;
            };
            if (!resp.ok()) {
                e.failure = .{ .status = resp.status };
                return;
            }
            const v = r.parse(r.gpa, resp.body) catch |err| {
                e.failure = .{ .parse = err };
                return;
            };
            if (e.value) |*old| free(r.gpa, old);
            e.value = v;
            e.failure = null;
        }

        /// A mutation's answer: kept and fetched again, or rolled back.
        fn settle(r: *Self, e: *Entry, result: Net.Error!Net.Response) void {
            const why: Failure = if (result) |resp| (if (resp.ok()) {
                if (e.previous) |*p| free(r.gpa, p);
                e.previous = null;
                e.refetch = true;
                return;
            } else .{ .status = resp.status }) else |err| .{ .net = err };
            if (e.value) |*v| free(r.gpa, v);
            e.value = e.previous;
            e.previous = null;
            e.refused = why;
        }

        fn viewOf(r: *const Self, e: *Entry, now_ms: i64) View {
            const last: ?*const T = if (e.value) |*v| v else null;
            const status: Status = if (e.fetch != null)
                (if (last) |v| .{ .stale = v } else .loading)
            else if (e.failure) |x|
                .{ .failed = x }
            else if (last) |v|
                (if (e.mutation == null and now_ms - e.at_ms >= r.opts.fresh_ms) .{ .stale = v } else .{ .loaded = v })
            else
                .loading;
            return .{ .status = status, .last = last, .refused = e.refused, .mutating = e.mutation != null };
        }

        /// A key's change: its readers built again (loop thread).
        fn bump(r: *Self, e: *Entry) void {
            _ = e.version.n.fetchAdd(1, .release);
            _ = r.ui.state_epoch.fetchAdd(1, .release);
        }

        fn drop(r: *Self, key: []const u8, e: *Entry) void {
            if (e.value) |*v| free(r.gpa, v);
            if (e.previous) |*v| free(r.gpa, v);
            r.gpa.free(key);
            r.gpa.destroy(e);
        }

        fn free(gpa: std.mem.Allocator, v: *T) void {
            const owns = comptime switch (@typeInfo(T)) {
                .@"struct", .@"union", .@"enum" => @hasDecl(T, "deinit"),
                else => false,
            };
            if (owns) v.deinit(gpa);
        }

        /// Test-only: whether anything is on its way.
        fn inFlight(r: *const Self) bool {
            for (r.entries.values()) |e| if (e.fetch != null or e.mutation != null) return true;
            return false;
        }
    };
}

const testing = std.testing;
const builtin = @import("builtin");
const TestServer = @import("../net/test_server.zig");

/// The tests' data: the body's text, owned.
const Text = struct {
    text: []u8,

    pub fn deinit(t: *Text, gpa: std.mem.Allocator) void {
        gpa.free(t.text);
    }

    fn parse(gpa: std.mem.Allocator, body: []const u8) anyerror!Text {
        if (std.mem.eql(u8, body, "bad")) return error.Malformed;
        return .{ .text = try gpa.dupe(u8, body) };
    }

    fn of(gpa: std.mem.Allocator, s: []const u8) !Text {
        return .{ .text = try gpa.dupe(u8, s) };
    }
};
const Res = Resource(Text);

/// A Ui with requests on `testing.io` (no `run`), a fake server, frames
/// by hand at `now`.
const H = struct {
    ui: Ui,
    server: TestServer,
    now: i64 = 0,
    buf: [64]u8 = undefined,

    fn init(h: *H) !void {
        h.* = .{ .ui = Ui.init(testing.allocator), .server = try .start(testing.io) };
        h.ui.net.io = testing.io;
    }

    fn deinit(h: *H) void {
        h.ui.deinit();
        h.server.stop();
    }

    fn frame(h: *H) Ui.Frame {
        return .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1, .time_ms = h.now, .reads = &h.ui.reads };
    }

    fn url(h: *H, path: []const u8) []const u8 {
        return h.server.url(&h.buf, path);
    }

    /// Answers the next connection with `bytes`; its request's head
    /// starts with `method`.
    fn serve(h: *H, method: []const u8, bytes: []const u8) !void {
        const c = try h.server.accept();
        defer TestServer.done(c);
        try testing.expect(std.mem.startsWith(u8, try c.readRequest(), method));
        try c.send(bytes);
    }

    /// Polls `r` until nothing is on its way (5 s is the test failing).
    fn settle(h: *H, r: *Res) !void {
        for (0..5000) |_| {
            _ = r.poll(h.now);
            if (!r.inFlight()) return;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimedOut;
    }

    fn view(h: *H, r: *Res, key: []const u8) !Res.View {
        var f = h.frame();
        return r.get(&f, key);
    }
};

fn expectLoaded(v: Res.View, text: []const u8) !void {
    try testing.expect(v.status == .loaded);
    try testing.expectEqualStrings(text, v.status.loaded.text);
}

test "Resource #835: a key loads (loading, then loaded); two reads are one request; a frame's read is recorded" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    try testing.expect((try h.view(r, key)).status == .loading);
    try testing.expect((try h.view(r, key)).status == .loading);
    try testing.expectEqual(1, r.entries.count());
    try testing.expectEqual(1, h.ui.reads.list.items.len);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
    try h.settle(r); // a second request would never be answered
    try testing.expect(h.ui.reads.changed()); // the reader is built again
    try expectLoaded(try h.view(r, key), "one");
}

test "Resource #835: a failure the server keeps answering is retried, then failed with its status; the last value kept" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{ .fresh_ms = 1 << 30, .retry = .{ .attempts = 1, .base_ms = 10 } });
    defer r.deinit();
    const key = h.url("/a");
    _ = try h.view(r, key);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
    try h.settle(r);
    var f = h.frame();
    r.refresh(&f, key);
    try testing.expectEqualStrings("one", (try h.view(r, key)).status.stale.text);
    try h.serve("GET", "HTTP/1.1 500 Oops\r\nContent-Length: 0\r\n\r\n");
    // Parked to be tried again, then sent again on the frame clock.
    for (0..5000) |_| {
        h.ui.net.mutex.lockUncancelable(testing.io);
        const parked = h.ui.net.waiting.items.len;
        h.ui.net.mutex.unlock(testing.io);
        if (parked == 1) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    _ = h.ui.net.poll(h.now);
    h.now += 1000;
    _ = h.ui.net.poll(h.now);
    try h.serve("GET", "HTTP/1.1 500 Oops\r\nContent-Length: 0\r\n\r\n");
    try h.settle(r);
    const v = try h.view(r, key);
    try testing.expectEqual(Failure{ .status = 500 }, v.status.failed);
    try testing.expectEqualStrings("one", v.last.?.text);
}

test "Resource #835: a body the parse refuses is failed(parse); one past the limits failed(net TooLarge)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{ .limits = .{ .body_bytes = 4 } });
    defer r.deinit();
    _ = try h.view(r, h.url("/bad"));
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbad");
    try h.settle(r);
    try testing.expectEqual(Failure{ .parse = error.Malformed }, (try h.view(r, h.url("/bad"))).status.failed);
    _ = try h.view(r, h.url("/big"));
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123456789");
    try h.settle(r);
    const v = try h.view(r, h.url("/big"));
    try testing.expectEqual(Failure{ .net = error.TooLarge }, v.status.failed);
    try testing.expectEqual(null, v.last);
}

test "Resource #835: read past fresh_ms a value is stale while fetched again, then the new one" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{ .fresh_ms = 1000 });
    defer r.deinit();
    const key = h.url("/a");
    _ = try h.view(r, key);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
    try h.settle(r);
    h.now = 999;
    try expectLoaded(try h.view(r, key), "one");
    try testing.expect(!r.inFlight());
    h.now = 1000;
    try testing.expectEqualStrings("one", (try h.view(r, key)).status.stale.text);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\ntwo");
    try h.settle(r);
    try expectLoaded(try h.view(r, key), "two");
}

test "Resource #835: outside run (no Io) a key is failed(start NoIo), tried again at the next read" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    const r = try Res.init(&ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    var f: Ui.Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1 };
    try testing.expectEqual(Failure{ .start = error.NoIo }, (try r.get(&f, "http://127.0.0.1:1/")).status.failed);
    try testing.expect(r.due(r.entries.values()[0], 0));
}

test "Resource #835: a sweep drops the keys not marked (cancelling a fetch), keeps those marked and those mutating" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    _ = try h.view(r, h.url("/gone"));
    h.ui.reads.clear();
    _ = try h.view(r, h.url("/kept"));
    h.ui.reads.mark(7);
    r.sweep(7);
    try testing.expectEqual(1, r.entries.count());
    try testing.expect(r.entries.get(h.url("/kept")) != null);
    // The cancelled one destroyed as it ends: nothing of it kept.
    for (0..5000) |_| {
        h.ui.net.mutex.lockUncancelable(testing.io);
        const left = h.ui.net.jobs.items.len + h.ui.net.done.items.len;
        h.ui.net.mutex.unlock(testing.io);
        if (left == 1) break; // /kept's
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    var f = h.frame();
    try r.mutate(&f, h.url("/m"), try Text.of(testing.allocator, "x"), .{ .url = h.url("/m"), .method = .POST, .body = "x" });
    r.sweep(8);
    try testing.expect(r.entries.get(h.url("/m")) != null);
}

test "review of #997: a mutation ending asks the loop to sweep again, so its unread key goes" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    const key = h.url("/m");
    var f = h.frame();
    try r.mutate(&f, key, try Text.of(testing.allocator, "x"), .{ .url = key, .method = .POST, .body = "x" });
    h.ui.sweep_owed = false;
    r.sweep(8);
    try testing.expect(r.entries.get(key) != null);
    try h.serve("POST", "HTTP/1.1 204 No Content\r\n\r\n");
    for (0..5000) |_| {
        _ = r.poll(h.now);
        if (r.entries.get(key).?.mutation == null) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    try testing.expect(h.ui.sweep_owed);
    r.sweep(9);
    try testing.expect(r.entries.get(key) == null);
}

test "Resource #835: deinit with a fetch and a mutation on their way frees everything" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    var f = h.frame();
    _ = try r.get(&f, h.url("/a"));
    try r.mutate(&f, h.url("/a"), try Text.of(testing.allocator, "x"), .{ .url = h.url("/a"), .method = .POST, .body = "x" });
    r.deinit();
    try testing.expectEqual(0, h.ui.reads.list.items.len); // its reads forgotten
}

/// Loads `key` as "one" for the mutation tests.
fn loadOne(h: *H, r: *Res, key: []const u8) !void {
    _ = try h.view(r, key);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
    try h.settle(r);
}

test "Resource #835: a mutation shows at once; refused (403) or failing (the network) it is rolled back and kept as refused" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    try loadOne(&h, r, key);
    var f = h.frame();
    const post: Net.Request = .{ .url = key, .method = .POST, .body = "two" };
    try r.mutate(&f, key, try Text.of(testing.allocator, "two"), post);
    var v = try h.view(r, key);
    try expectLoaded(v, "two");
    try testing.expect(v.mutating);
    // One at a time.
    var busy = try Text.of(testing.allocator, "three");
    defer busy.deinit(testing.allocator);
    try testing.expectError(error.Busy, r.mutate(&f, key, busy, post));
    try h.serve("POST", "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
    try h.settle(r);
    v = try h.view(r, key);
    try expectLoaded(v, "one");
    try testing.expectEqual(Failure{ .status = 403 }, v.refused.?);
    r.clearRefusal(key);
    try testing.expectEqual(null, (try h.view(r, key)).refused);
    // The connection cut with no answer.
    try r.mutate(&f, key, try Text.of(testing.allocator, "two"), post);
    {
        const c = try h.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
    }
    try h.settle(r);
    v = try h.view(r, key);
    try expectLoaded(v, "one");
    try testing.expect(v.refused.? == .net);
}

test "Resource #835: a mutation answered 2xx fetches the key again; a fetch landing meanwhile (refresh and mutate in one frame) is dropped" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    try loadOne(&h, r, key);
    var f = h.frame();
    r.refresh(&f, key);
    try r.mutate(&f, key, try Text.of(testing.allocator, "two"), .{ .url = key, .method = .POST, .body = "two" });
    // Both connect; the fetch is answered first, with the old value.
    const a = try h.server.accept();
    defer TestServer.done(a);
    const b = try h.server.accept();
    defer TestServer.done(b);
    const get_conn, const post_conn = if (std.mem.startsWith(u8, try a.readRequest(), "GET")) .{ a, b } else .{ b, a };
    _ = try b.readRequest(); // a's was read just above, whichever it is
    try get_conn.send("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nold");
    const e = r.entries.get(key).?;
    for (0..5000) |_| {
        _ = r.poll(h.now);
        if (e.fetch == null) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    var v = try h.view(r, key);
    try expectLoaded(v, "two"); // the mutation wins
    try testing.expect(v.mutating);
    try post_conn.send("HTTP/1.1 204 No Content\r\n\r\n");
    for (0..5000) |_| {
        _ = r.poll(h.now);
        if (e.mutation == null) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    // Fetched again: the value shown is the mutation's meanwhile.
    try testing.expectEqualStrings("two", (try h.view(r, key)).status.stale.text);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nthree");
    try h.settle(r);
    v = try h.view(r, key);
    try expectLoaded(v, "three");
    try testing.expectEqual(null, v.refused);
}

test "review of #997: a fetch begun before a mutation that lands after it is accepted doesn't replace its value" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    try loadOne(&h, r, key);
    var f = h.frame();
    r.refresh(&f, key);
    try r.mutate(&f, key, try Text.of(testing.allocator, "two"), .{ .url = key, .method = .POST, .body = "two" });
    const a = try h.server.accept();
    defer TestServer.done(a);
    const b = try h.server.accept();
    defer TestServer.done(b);
    const get_conn, const post_conn = if (std.mem.startsWith(u8, try a.readRequest(), "GET")) .{ a, b } else .{ b, a };
    _ = try b.readRequest();
    // The mutation is accepted first, then the old fetch answers.
    try post_conn.send("HTTP/1.1 204 No Content\r\n\r\n");
    const e = r.entries.get(key).?;
    for (0..5000) |_| {
        _ = r.poll(h.now);
        if (e.mutation == null) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    try get_conn.send("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nold");
    for (0..5000) |_| {
        _ = r.poll(h.now);
        if (e.refetch == false and e.fetch != null and !e.fetch_stale) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    try testing.expectEqualStrings("two", (try h.view(r, key)).status.stale.text);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nthree");
    try h.settle(r);
    try expectLoaded(try h.view(r, key), "three");
}

test "review of #997: a fetch started on a loaded key builds its other readers again (it shows stale)" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    try loadOne(&h, r, key);
    h.ui.reads.clear();
    try expectLoaded(try h.view(r, key), "one"); // another window's read
    var f = h.frame();
    f.reads = null;
    r.refresh(&f, key);
    try testing.expect(h.ui.reads.changed());
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
    try h.settle(r);
}

test "review of #997: a streamed mutation is refused before it's sent, the value not taken" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    var f = h.frame();
    var v = try Text.of(testing.allocator, "x");
    defer v.deinit(testing.allocator);
    try testing.expectError(error.InvalidRequest, r.mutate(&f, key, v, .{ .url = key, .method = .POST, .body = "x", .stream = .{} }));
    try testing.expect(!r.inFlight());
}

test "Resource #835: out of memory reading a key fails the read and leaks nothing" {
    const Case = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(testing.allocator);
            defer ui.deinit();
            const r = try Res.init(&ui, gpa, Text.parse, .{});
            defer r.deinit();
            var f: Ui.Frame = .{ .arena = testing.allocator, .width = 1, .height = 1, .scale = 1 };
            _ = try r.get(&f, "http://127.0.0.1:1/a");
            _ = try r.get(&f, "http://127.0.0.1:1/b");
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}

test "Resource #835: out of memory taking an answer leaves it for the next poll" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    const r = try Res.init(&h.ui, failing.allocator(), Text.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    _ = try h.view(r, key);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
    // Until the answer is in, every allocation fails: it stays in Net.
    while (h.ui.net.busy()) try testing.io.sleep(.fromMilliseconds(1), .awake);
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(@as(?i64, h.now + 50), r.poll(h.now));
    try testing.expect(r.inFlight());
    failing.fail_index = std.math.maxInt(usize);
    try h.settle(r);
    try expectLoaded(try h.view(r, key), "one");
}

/// Test-only: an app on two headless windows reading `key` in the main
/// one; the second counts its frames once the main one saw the value.
const Reader = struct {
    ui: *Ui,
    r: *Res,
    server: *TestServer,
    keys: [2][]const u8,
    seen: std.ArrayList(std.meta.Tag(Res.Status)) = .empty,
    frames: [2]u32 = .{ 0, 0 },
    after: u32 = 0,
    loaded: bool = false,

    fn build(app: *Reader, f: *Ui.Frame) !void {
        for (f.events) |e| if (e == .close) return;
        const i: usize = @intCast(@backingInt(f.window_id));
        app.frames[i] += 1;
        if (i == 1) {
            if (app.loaded) app.after += 1;
            return;
        }
        // The first key in the first frame, the second after.
        const key = app.keys[if (app.frames[0] == 1) 0 else 1];
        const v = try app.r.get(f, key);
        try app.seen.append(testing.allocator, v.status);
        if (v.status == .loaded) app.loaded = true;
        if (v.status != .loading or app.r.entries.get(key).?.fetch == null) return;
        const c = try app.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        // Answered before the frame ends: the headless clock runs ahead
        // of the worker's real time otherwise.
        while (app.ui.net.busy()) try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
};

test "Resource #835: in run, an answer builds again only the window that read the key; a key no frame reads any more goes" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Headless = @import("../platform/headless/Window.zig");
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var server: TestServer = try .start(testing.io);
    defer server.stop();
    const r = try Res.init(&ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    var bufs: [2][64]u8 = undefined;
    var app: Reader = .{ .ui = &ui, .r = r, .server = &server, .keys = .{ server.url(&bufs[0], "/a"), server.url(&bufs[1], "/b") } };
    defer app.seen.deinit(testing.allocator);
    var win: Headless = try .open(testing.allocator, 8, 4, 1);
    defer win.close();
    _ = try ui.openWindow(.{ .width = 4, .height = 4 });
    win.advance(1000);
    try ui.run(testing.io, &win, &app, Reader.build);
    // /a loading in the first frame; /b (its answer built the frame
    // again) loading, then loaded.
    try testing.expectEqualSlices(std.meta.Tag(Res.Status), &.{ .loading, .loading, .loaded }, app.seen.items);
    try testing.expectEqual(0, app.after);
    try testing.expectEqual(1, r.entries.count());
    try testing.expect(r.entries.get(app.keys[1]) != null);
}

test "#835 review: resources freed mid-request 70 times leave nothing in Net; the next fetch still starts" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    // Bodies are kept to a mebibyte unless the app says otherwise.
    try testing.expectEqual(1 << 20, (Res.Options{}).limits.body_bytes);
    for (0..70) |_| {
        const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{ .retry = null });
        _ = try h.view(r, h.url("/a")); // never answered
        r.deinit();
        for (0..5000) |_| {
            if (!h.ui.net.busy()) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        } else return error.TestTimedOut;
    }
    try testing.expectEqual(0, h.ui.net.done.items.len);
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{});
    defer r.deinit();
    try testing.expect((try h.view(r, h.url("/b"))).status == .loading);
}

test "#835 review: a key swept while its fetch waits to be tried again is never sent again" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const key = h.url("/a");
    // Nobody listens there any more: refused, parked to be tried again.
    const other: TestServer = try .start(testing.io);
    h.server.stop();
    h.server = other;
    const r = try Res.init(&h.ui, testing.allocator, Text.parse, .{ .retry = .{ .attempts = 5, .base_ms = 10 } });
    defer r.deinit();
    _ = try h.view(r, key);
    for (0..5000) |_| {
        h.ui.net.mutex.lockUncancelable(testing.io);
        const parked = h.ui.net.waiting.items.len;
        h.ui.net.mutex.unlock(testing.io);
        if (parked == 1) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    h.ui.reads.clear();
    h.ui.reads.mark(3);
    r.sweep(3);
    try testing.expectEqual(0, r.entries.count());
    try testing.expectEqual(0, h.ui.net.waiting.items.len);
    try testing.expectEqual(null, h.ui.net.poll(1_000_000));
    try testing.expect(!h.ui.net.busy());
    try testing.expectEqual(0, h.ui.net.done.items.len);
}

test "#835 review: a parse out of memory is transient: the next read fetches again" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const Oom = struct {
        fn parse(gpa: std.mem.Allocator, body: []const u8) anyerror!Text {
            if (std.mem.eql(u8, body, "oom")) return error.OutOfMemory;
            return Text.parse(gpa, body);
        }
    };
    const r = try Res.init(&h.ui, testing.allocator, Oom.parse, .{});
    defer r.deinit();
    const key = h.url("/a");
    _ = try h.view(r, key);
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\noom");
    try h.settle(r);
    _ = try h.view(r, key); // the same instant: fetched again
    try testing.expect(r.inFlight());
    try h.serve("GET", "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\none");
    try h.settle(r);
    try expectLoaded(try h.view(r, key), "one");
}
