// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! HTTP requests from frames (`Frame.fetch`): each runs off the frame
//! thread, and its answer comes in a later frame's `Frame.fetched`, as a
//! portal's answer comes in `Frame.opened`.
//!
//! Over Zig's `std.http.Client` (HTTP/1.1, TLS 1.2/1.3 with the system's
//! certificates), with what a desktop app needs around it:
//!
//! - Every request is two tasks on the `Io` `run` was given: the work
//!   (connect, send, read) and a watchdog, which waits until the work
//!   ends or must end and then cancels its task: `Io` cancelation
//!   interrupts a blocked connect or read. The frame thread only says
//!   so (`cancel`, `poll`), never waits.
//! - Timeouts on by default (`Timeouts`, httpx's), counted on the frame
//!   clock by `poll`, which `Ui.run` calls each turn: connecting, quiet
//!   between bytes, the whole request. std's client has none.
//! - Limits on by default (`Limits`): the response head, the body as
//!   decompressed (a gzip bomb stops at the limit), redirects.
//! - An HTTP status is an answer, not an error (WHATWG fetch): a 404 is
//!   a `Response`. Errors are what kept an answer from coming
//!   (`Error`: network, TLS, timeout, too large, cancelled, redirects,
//!   a response that isn't HTTP).
//! - Redirects followed here, not by std: `Authorization`, `Cookie` and
//!   `Proxy-Authorization` are dropped once one goes to another origin
//!   (scheme, host, port), as fetch drops `Authorization`.
//! - One way to cancel: the id `fetch` returned (`cancel`). A cancelled
//!   request is answered `error.Cancelled`, body and all.
//!
//! Headers and URLs are never logged: they carry tokens.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc9110 (HTTP semantics),
//! https://fetch.spec.whatwg.org/#http-redirect-fetch (redirects).
// ponytail: no retries. An opt-in for idempotent requests (GET, HEAD,
// PUT, DELETE) after a network error, honouring `Retry-After`, if apps
// keep writing their own (E36, #515).
// ponytail: the app's `Ui.gpa` is used from worker threads: it must be
// thread-safe (std's DebugAllocator and smp_allocator are). A locked
// allocator of our own if an app's isn't.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const Waker = @import("../core/wake.zig");
const log = std.log.scoped(.net);

const Net = @This();

/// Thread-safe: requests allocate from their tasks.
gpa: std.mem.Allocator,
/// Where requests run: `Ui.run` sets it to its `io` when null. Requests
/// need concurrency (`Io.Threaded`).
io: ?Io = null,
/// Woken when an answer is ready (`Ui.run` sets it).
waker: ?*Waker = null,
/// Created with the first request; its connections are kept for the
/// next ones to the same host.
client: ?http.Client = null,
/// Guards `jobs` and `done`.
mutex: Io.Mutex = .init,
/// Held by the request reading the system's certificates.
ca_mutex: Io.Mutex = .init,
/// Requests in flight, then answered and not yet heard.
jobs: std.ArrayList(*Job) = .empty,
done: std.ArrayList(*Job) = .empty,
/// Every request's watchdog task.
group: Io.Group = .init,
next_id: u32 = 1,

/// At most this many requests at once (in flight or unheard).
pub const max_requests = 64;

/// How long a request may take, in ms on the frame clock
/// (`Frame.time_ms`). Each on by default (httpx's 5 s); null turns one
/// off.
pub const Timeouts = struct {
    /// Looking the name up, connecting, the TLS handshake, sending; again
    /// for each redirect.
    connect_ms: ?u32 = 5_000,
    /// Waiting for the next bytes once sent: the head, then each part of
    /// the body. Progress is seen when `poll` runs, so a request may sit
    /// quiet a little longer than this (up to two polls apart); a head
    /// is one wait, however slowly it comes.
    idle_ms: ?u32 = 5_000,
    /// The whole request, from `fetch` to its body's last byte.
    total_ms: ?u32 = 300_000,
};

/// How much a response may be. Past any: `error.TooLarge`, or
/// `error.TooManyRedirects`.
pub const Limits = struct {
    /// The status line and headers, in bytes (at most `max_head_bytes`).
    head_bytes: u32 = 16 * 1024,
    /// The body as decompressed, in bytes.
    body_bytes: u64 = 16 * 1024 * 1024,
    /// Redirects followed before `TooManyRedirects`; 0 follows none (a
    /// redirect is then the answer).
    redirects: u8 = 5,
};

/// The most a head may be (`Limits.head_bytes`): the client's read
/// buffer per connection.
pub const max_head_bytes = 64 * 1024;
/// The longest URL `fetch` takes, in bytes.
pub const max_url = 8 * 1024;
/// The most headers a request may send.
pub const max_headers = 64;

/// An HTTP header, borrowed.
pub const Header = http.Header;
/// An HTTP method.
pub const Method = http.Method;

/// What to ask (`Frame.fetch`). Borrowed: `fetch` copies it.
pub const Request = struct {
    /// An absolute `http` or `https` URL.
    url: []const u8,
    method: Method = .GET,
    /// Sent as given (at most `max_headers`), `Authorization` included;
    /// it, `Cookie` and `Proxy-Authorization` are dropped once a
    /// redirect goes to another origin. `User-Agent`, `Accept-Encoding`
    /// and `Content-Type` replace std's (`zig/<version> (std.http)`,
    /// `gzip, deflate`); `Host`, `Connection`,
    /// `Content-Length` and `Transfer-Encoding` are zui's to send
    /// (`InvalidHeader`).
    headers: []const Header = &.{},
    /// The body to send, with its length. Methods that take none
    /// (`GET`, `HEAD`) refuse one (`InvalidRequest`).
    body: ?[]const u8 = null,
    timeouts: Timeouts = .{},
    limits: Limits = .{},
};

/// An answer: any HTTP status, 404 and 500 included (`ok` for 2xx).
/// In the frame's arena.
pub const Response = struct {
    /// The HTTP status code (`std.http.Status` has names for them).
    status: u16,
    /// As received, in order; names as the server wrote them.
    headers: []const Header,
    /// Decompressed (gzip, deflate).
    body: []const u8,
    /// The URL that answered, after redirects.
    url: []const u8,

    /// Whether the status is a success (200–299).
    pub fn ok(r: Response) bool {
        return r.status >= 200 and r.status < 300;
    }

    /// The first header named `name` (case aside), or null.
    pub fn header(r: Response, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

/// Why no answer came.
pub const Error = error{
    /// The name wasn't found, the connection was refused, reset or cut
    /// short.
    Network,
    /// The TLS handshake failed: a certificate that isn't trusted or
    /// doesn't name the host, or no common protocol.
    Tls,
    /// A deadline in `Timeouts` passed.
    Timeout,
    /// The head or body passed `Limits`.
    TooLarge,
    /// The app cancelled it (`cancel`).
    Cancelled,
    /// More redirects than `Limits.redirects`.
    TooManyRedirects,
    /// The server's answer isn't HTTP as zui reads it: a malformed head,
    /// a redirect to nowhere, an encoding it can't decompress (zstd).
    BadResponse,
    OutOfMemory,
};

/// A request answered (`Frame.fetched`).
pub const Fetched = struct {
    /// What `fetch` returned.
    id: u32,
    result: Error!Response,
};

/// Why `fetch` refused a request (nothing sent).
pub const FetchError = error{
    OutOfMemory,
    /// Not an absolute `http` or `https` URL.
    InvalidUrl,
    /// A header name that isn't a token, a value with CR, LF or NUL, or
    /// one zui sends itself.
    InvalidHeader,
    /// A body with a method that takes none.
    InvalidRequest,
    /// `max_requests` already in flight or unheard.
    TooManyRequests,
    /// No `Io` to run requests on (`Ui.run` sets one), or one without
    /// concurrency.
    NoIo,
};

/// A header's name and value as byte ranges of a job's `resp_text`.
const HeaderAt = struct { name: [2]usize, value: [2]usize };

/// The request state shared by the frame thread (`fetch`, `poll`,
/// `cancel`, `take`), the work and its watchdog.
const Job = struct {
    net: *Net,
    id: u32,
    /// The request's strings, one allocation, sliced below.
    owned: []u8,
    url: []const u8,
    method: Method,
    headers: []Header,
    body: ?[]u8,
    timeouts: Timeouts,
    limits: Limits,
    /// Set when the work ended, or to end it: a cancel, a deadline,
    /// `deinit`.
    stop: Io.Event = .unset,
    /// The app cancelled (`cancel`): answered `Cancelled` whatever came.
    cancelled: std.atomic.Value(bool) = .init(false),
    /// `poll` ended it on a deadline: answered `Timeout` unless it was
    /// already done.
    timed_out: std.atomic.Value(bool) = .init(false),
    /// Connected (and sent): the idle timeout applies, not connect's.
    connected: std.atomic.Value(bool) = .init(false),
    /// Moves on with every step and every part of the body: `poll` sees
    /// bytes coming.
    progress: std.atomic.Value(u64) = .init(0),
    /// `poll`'s, on the frame clock: when it started, the progress last
    /// seen and since when.
    started_ms: i64,
    seen: u64 = 0,
    since_ms: i64,
    /// What came, written by the work before it sets `stop`.
    outcome: Error!void = {},
    status: u16 = 0,
    resp_headers: std.ArrayList(HeaderAt) = .empty,
    resp_text: std.ArrayList(u8) = .empty,
    resp_body: std.ArrayList(u8) = .empty,
    final_url: std.ArrayList(u8) = .empty,

    fn destroy(job: *Job) void {
        const gpa = job.net.gpa;
        gpa.free(job.owned);
        gpa.free(job.headers);
        job.resp_headers.deinit(gpa);
        job.resp_text.deinit(gpa);
        job.resp_body.deinit(gpa);
        job.final_url.deinit(gpa);
        gpa.destroy(job);
    }

    fn step(job: *Job) void {
        _ = job.progress.fetchAdd(1, .release);
    }
};

pub fn init(gpa: std.mem.Allocator) Net {
    return .{ .gpa = gpa };
}

/// Ends the requests in flight, waits for their tasks and frees
/// everything, answers not heard included.
pub fn deinit(net: *Net) void {
    if (net.io) |io| {
        {
            net.mutex.lockUncancelable(io);
            defer net.mutex.unlock(io);
            for (net.jobs.items) |j| j.stop.set(io);
        }
        net.group.await(io) catch {};
        if (net.client) |*c| c.deinit();
    }
    for (net.jobs.items) |j| j.destroy();
    for (net.done.items) |j| j.destroy();
    net.jobs.deinit(net.gpa);
    net.done.deinit(net.gpa);
    net.* = undefined;
}

/// Starts `request` at `now_ms` (the frame clock, which `poll`'s
/// deadlines count on): returns its id at once; the answer comes from
/// `take`. Copies what it needs of `request`.
pub fn fetch(net: *Net, request: Request, now_ms: i64) FetchError!u32 {
    const io = net.io orelse return error.NoIo;
    if (builtin.single_threaded) return error.NoIo;
    try check(request);
    const gpa = net.gpa;
    var size: usize = request.url.len + (if (request.body) |b| b.len else 0);
    for (request.headers) |h| size += h.name.len + h.value.len;
    const owned = try gpa.alloc(u8, size);
    errdefer gpa.free(owned);
    const headers = try gpa.alloc(Header, request.headers.len);
    errdefer gpa.free(headers);
    var at: usize = 0;
    const url = copyInto(owned, &at, request.url);
    for (headers, request.headers) |*to, from| to.* = .{ .name = copyInto(owned, &at, from.name), .value = copyInto(owned, &at, from.value) };
    const body: ?[]u8 = if (request.body) |b| copyInto(owned, &at, b) else null;
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    job.* = .{
        .net = net,
        .id = net.next_id,
        .owned = owned,
        .url = url,
        .method = request.method,
        .headers = headers,
        .body = body,
        .timeouts = request.timeouts,
        .limits = request.limits,
        .started_ms = now_ms,
        .since_ms = now_ms,
    };
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    if (net.jobs.items.len + net.done.items.len >= max_requests) return error.TooManyRequests;
    // Room for its answer now: a task never allocates to hand it over.
    try net.jobs.ensureUnusedCapacity(gpa, 1);
    try net.done.ensureTotalCapacity(gpa, net.jobs.items.len + net.done.items.len + 1);
    if (net.client == null) net.client = .{ .allocator = gpa, .io = io, .read_buffer_size = max_head_bytes };
    net.group.concurrent(io, watch, .{job}) catch return error.NoIo;
    net.jobs.appendAssumeCapacity(job);
    net.next_id +%= 1;
    if (net.next_id == 0) net.next_id = 1;
    return job.id;
}

/// Ends request `id`: it is answered `error.Cancelled`, whatever came
/// (an answer not taken yet included). An id already taken, or never
/// given, does nothing.
pub fn cancel(net: *Net, id: u32) void {
    const io = net.io orelse return;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.jobs.items) |j| if (j.id == id) {
        j.cancelled.store(true, .release);
        j.stop.set(io);
        return;
    };
    for (net.done.items) |j| if (j.id == id) {
        j.cancelled.store(true, .release);
        return;
    };
}

/// Checks the requests in flight against their timeouts at `now_ms`
/// (the frame clock) and ends those past one (answered `Timeout`).
/// Returns when the next deadline is, if any: call again then.
pub fn poll(net: *Net, now_ms: i64) ?i64 {
    const io = net.io orelse return null;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    var next: ?i64 = null;
    for (net.jobs.items) |j| {
        if (j.stop.isSet()) continue;
        const p = j.progress.load(.acquire);
        if (p != j.seen) {
            j.seen = p;
            j.since_ms = now_ms;
        }
        const due = deadlineOf(j) orelse continue;
        if (now_ms >= due) {
            j.timed_out.store(true, .release);
            j.stop.set(io);
            continue;
        }
        next = if (next) |n| @min(n, due) else due;
    }
    return next;
}

fn deadlineOf(j: *const Job) ?i64 {
    var due: ?i64 = if (j.timeouts.total_ms) |t| j.started_ms + t else null;
    const quiet = if (j.connected.load(.acquire)) j.timeouts.idle_ms else j.timeouts.connect_ms;
    if (quiet) |t| due = @min(due orelse std.math.maxInt(i64), j.since_ms + t);
    return due;
}

/// Waits in real time until the requests already ending (a deadline
/// `poll` passed, a cancel, an answer in) are handed over to `take`.
/// For a stepped clock (a headless window), which would otherwise run
/// past its end before the worker hands over what the clock decided.
// ponytail: with libc linked, a name lookup can hold this up (see
// `watch`); headless tests don't resolve names.
pub fn settle(net: *Net) void {
    const io = net.io orelse return;
    while (net.ending()) io.sleep(.fromMilliseconds(1), .awake) catch return;
}

fn ending(net: *Net) bool {
    const io = net.io.?;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.jobs.items) |j| if (j.stop.isSet()) return true;
    return false;
}

/// Whether answers wait to be taken.
pub fn answered(net: *Net) bool {
    const io = net.io orelse return false;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    return net.done.items.len > 0;
}

/// Whether requests are in flight.
pub fn busy(net: *Net) bool {
    const io = net.io orelse return false;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    return net.jobs.items.len > 0;
}

/// The answers since the last call, oldest first, copied into `arena`
/// (bodies, headers, URLs); each taken once. On out of memory none is
/// taken: they wait for the next call.
// ponytail: bodies copied into the arena under the lock, held twice
// for a moment (64 × `body_bytes` at worst). Hand the buffers over,
// freed the frame after, if big answers show in frame times.
pub fn take(net: *Net, arena: std.mem.Allocator) error{OutOfMemory}![]const Fetched {
    const io = net.io orelse return &.{};
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    const out = try arena.alloc(Fetched, net.done.items.len);
    for (out, net.done.items) |*to, j| try answerOf(arena, j, to);
    for (net.done.items) |j| j.destroy();
    net.done.clearRetainingCapacity();
    return out;
}

fn answerOf(arena: std.mem.Allocator, j: *const Job, to: *Fetched) error{OutOfMemory}!void {
    to.id = j.id;
    if (j.cancelled.load(.acquire)) {
        to.result = error.Cancelled;
        return;
    }
    j.outcome catch |err| {
        to.result = err;
        return;
    };
    const headers = try arena.alloc(Header, j.resp_headers.items.len);
    const text = try arena.dupe(u8, j.resp_text.items);
    for (headers, j.resp_headers.items) |*h, at| h.* = .{ .name = text[at.name[0]..at.name[1]], .value = text[at.value[0]..at.value[1]] };
    to.result = .{
        .status = j.status,
        .headers = headers,
        .body = try arena.dupe(u8, j.resp_body.items),
        .url = try arena.dupe(u8, j.final_url.items),
    };
}

fn copyInto(buf: []u8, at: *usize, s: []const u8) []u8 {
    @memcpy(buf[at.*..][0..s.len], s);
    defer at.* += s.len;
    return buf[at.*..][0..s.len];
}

fn check(request: Request) FetchError!void {
    if (request.url.len > max_url) return error.InvalidUrl;
    if (std.mem.indexOfAny(u8, request.url, "\r\n\x00 \t") != null) return error.InvalidUrl;
    const uri = std.Uri.parse(request.url) catch return error.InvalidUrl;
    if (!isWeb(uri.scheme) or uri.host == null or uri.host.?.isEmpty()) return error.InvalidUrl;
    if (request.headers.len > max_headers) return error.InvalidHeader;
    for (request.headers) |h| {
        if (h.name.len == 0) return error.InvalidHeader;
        for (h.name) |c| if (!isTokenChar(c)) return error.InvalidHeader;
        if (std.mem.indexOfAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
        for ([_][]const u8{ "content-length", "transfer-encoding", "host", "connection" }) |own|
            if (std.ascii.eqlIgnoreCase(h.name, own)) return error.InvalidHeader;
    }
    if (request.body != null and !request.method.requestHasBody()) return error.InvalidRequest;
}

fn isWeb(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
}

/// RFC 9110 §5.6.2's tchar.
fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

/// The watchdog: starts the work, waits until it ends or must end (a
/// cancel, a deadline, `deinit`), ends it, and hands the answer over.
/// Never on the frame thread: with libc linked, a name lookup can't be
/// interrupted, and ending it waits for that.
// ponytail: with libc linked (getaddrinfo), a cancelled or timed-out
// request is answered only when its name lookup returns, and `deinit`
// waits for it. Lift when std resolves with getaddrinfo_a/gai_cancel.
fn watch(job: *Job) void {
    const net = job.net;
    const io = net.io.?;
    var work = io.concurrent(perform, .{job}) catch {
        log.info("request {d}: no thread to run it on", .{job.id});
        job.outcome = error.Network;
        net.finish(job);
        return;
    };
    job.stop.waitUncancelable(io);
    work.cancel(io); // done: nothing; else interrupted where it blocks
    if (job.timed_out.load(.acquire)) job.outcome catch {
        job.outcome = error.Timeout; // cut short: its own error is how the cut looked
    };
    if (job.cancelled.load(.acquire)) job.outcome = error.Cancelled;
    net.finish(job);
}

fn finish(net: *Net, job: *Job) void {
    const io = net.io.?;
    {
        net.mutex.lockUncancelable(io);
        defer net.mutex.unlock(io);
        const i = std.mem.indexOfScalar(*Job, net.jobs.items, job).?; // put there by fetch
        _ = net.jobs.orderedRemove(i);
        net.done.appendAssumeCapacity(job); // room made by fetch
    }
    // Its id and error only: URLs and headers carry tokens.
    if (job.outcome) |_| {} else |err| log.info("request {d} failed: {t}", .{ job.id, err });
    if (net.waker) |w| w.wake();
}

/// The work: the request and its redirects, the answer into `job`.
fn perform(job: *Job) void {
    job.outcome = exchange(job);
    job.stop.set(job.net.io.?);
}

fn exchange(job: *Job) Error!void {
    const net = job.net;
    const gpa = net.gpa;
    const client = &net.client.?; // made by fetch
    var url: std.ArrayList(u8) = .empty;
    defer url.deinit(gpa);
    try url.appendSlice(gpa, job.url);
    var method = job.method;
    var body = job.body;
    // Credentials go only while every hop stayed on the first origin.
    var private = true;
    // The body's headers go with the body (fetch's redirect step 11).
    var body_headers = true;
    var hops: u8 = 0;
    var extra: std.ArrayList(Header) = .empty;
    defer extra.deinit(gpa);
    while (true) {
        const uri = std.Uri.parse(url.items) catch return error.BadResponse;
        var own: http.Client.Request.Headers = .{ .authorization = .omit };
        extra.clearRetainingCapacity();
        for (job.headers) |h| {
            if (!private and isPrivate(h.name)) continue;
            if (!body_headers and isBodyHeader(h.name)) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                own.user_agent = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) {
                own.accept_encoding = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                own.content_type = .{ .override = h.value };
            } else try extra.append(gpa, h);
        }
        job.connected.store(false, .release);
        job.step();
        // The first HTTPS request reads the system's certificates. Two
        // at once would each read them and swap them in under the
        // other's handshake (std's Client frees the old set): the first
        // goes alone.
        const lone = isHttps(uri) and !caLoaded(client, net.io.?);
        if (lone) net.ca_mutex.lock(net.io.?) catch return error.Network;
        var req = client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            // ponytail: a connection per request, closed after it: no
            // stale pooled connection to fail on, no framing left over
            // for the next. Keep-alive with one retry on a reused
            // connection (RFC 9112 §9.3.1) if apps fetch in bursts.
            .keep_alive = false,
            .headers = own,
            .extra_headers = extra.items,
        }) catch |err| {
            if (lone) net.ca_mutex.unlock(net.io.?);
            return connectError(err);
        };
        if (lone) net.ca_mutex.unlock(net.io.?);
        defer req.deinit();
        // Anything cut short: the connection closes rather than reading
        // on to reuse it (`deinit` would drain the body, unbounded).
        errdefer if (req.connection) |c| {
            c.closing = true;
        };
        req.reader.max_head_len = @min(job.limits.head_bytes, max_head_bytes);
        if (method.requestHasBody()) {
            // Sent in pieces, each progress: a slow upload isn't idle.
            const b = body orelse &.{};
            req.transfer_encoding = .{ .content_length = b.len };
            var bw = req.sendBodyUnflushed(&.{}) catch return error.Network;
            req.connection.?.flush() catch return error.Network;
            job.connected.store(true, .release);
            job.step();
            var at: usize = 0;
            while (at < b.len) {
                const n = @min(b.len - at, 16 * 1024);
                bw.writer.writeAll(b[at..][0..n]) catch return error.Network;
                bw.flush() catch return error.Network;
                at += n;
                job.step();
            }
            bw.end() catch return error.Network;
            req.connection.?.flush() catch return error.Network;
        } else {
            req.sendBodiless() catch return error.Network;
            job.connected.store(true, .release);
        }
        job.step();
        const head = try receiveHead(&req);
        job.step();
        job.status = head.status;

        if (isRedirect(head.status) and job.limits.redirects > 0) if (head.parsed.location) |location| {
            if (hops == job.limits.redirects) return error.TooManyRedirects;
            hops += 1;
            var aux: [max_url]u8 = undefined;
            if (location.len > aux.len) return error.BadResponse;
            // Written into the next request line as it is: no controls
            // or spaces (std's parser leaves a bare LF in a value).
            for (location) |c| if (c <= ' ' or c == 0x7f) return error.BadResponse;
            @memcpy(aux[0..location.len], location);
            var rest: []u8 = &aux;
            const next = uri.resolveInPlace(location.len, &rest) catch return error.BadResponse;
            if (!isWeb(next.scheme) or next.host == null) return error.BadResponse;
            var next_url: Io.Writer.Allocating = .init(gpa);
            defer next_url.deinit();
            next.writeToStream(&next_url.writer, .{ .scheme = true, .authority = true, .port = true, .path = true, .query = true }) catch return error.OutOfMemory;
            if (!sameOrigin(uri, next)) private = false;
            url.clearRetainingCapacity();
            try url.appendSlice(gpa, next_url.written());
            // 303 asks for a GET; so do 301 and 302 after a POST, as
            // browsers do. 307 and 308 send the same again.
            if ((head.status == 303 and method != .HEAD) or ((head.status == 301 or head.status == 302) and method == .POST)) {
                method = .GET;
                body = null;
                body_headers = false;
            }
            if (req.connection) |c| c.closing = true; // its body unread
            continue;
        };

        // The answer: its headers before its body (reading invalidates
        // them).
        var it = head.parsed.iterateHeaders();
        while (it.next()) |h| {
            const n0 = job.resp_text.items.len;
            try job.resp_text.appendSlice(gpa, h.name);
            const v0 = job.resp_text.items.len;
            try job.resp_text.appendSlice(gpa, h.value);
            try job.resp_headers.append(gpa, .{ .name = .{ n0, v0 }, .value = .{ v0, job.resp_text.items.len } });
        }
        try job.final_url.appendSlice(gpa, url.items);
        if (method == .HEAD or head.status < 200 or head.status == 204 or head.status == 304) {
            req.reader.state = .ready; // no body: nothing to drain
            return;
        }
        try readBody(job, &req, head.parsed);
        return;
    }
}

const Head = struct {
    status: u16,
    parsed: http.Client.Response.Head,
};

/// Reads the response head: its status line checked before std's parser
/// sees it (std's `parseInt3` takes any three bytes), informational
/// heads (100 Continue) passed over.
fn receiveHead(req: *http.Client.Request) Error!Head {
    var informational: u8 = 0;
    while (true) {
        const bytes = req.reader.receiveHead() catch |err| return switch (err) {
            error.HttpHeadersOversize => error.TooLarge,
            error.HttpRequestTruncated, error.HttpConnectionClosing => error.Network,
            error.ReadFailed => readError(req),
        };
        // std checks the limit only before reading more: a head that
        // came in one read may pass it.
        if (bytes.len > req.reader.max_head_len) return error.TooLarge;
        const status, const parsed = try parseHead(bytes);
        if (status < 200) {
            informational += 1;
            if (informational > 4) return error.BadResponse;
            req.reader.state = .ready;
            continue;
        }
        const c = req.connection.?; // set while the request lives
        c.closing = !parsed.keep_alive or !req.keep_alive;
        req.response_transfer_encoding = parsed.transfer_encoding;
        req.response_content_length = parsed.content_length;
        return .{ .status = status, .parsed = parsed };
    }
}

/// A response head: its status checked first, then std's parse.
fn parseHead(bytes: []const u8) Error!struct { u16, http.Client.Response.Head } {
    const status = statusOf(bytes) orelse return error.BadResponse;
    return .{ status, http.Client.Response.Head.parse(bytes) catch return error.BadResponse };
}

/// The status of a head's line `HTTP/1.x NNN`, or null when it isn't
/// one (RFC 9112 §4).
fn statusOf(head: []const u8) ?u16 {
    if (head.len < 12) return null;
    if (!std.mem.eql(u8, head[0..7], "HTTP/1.") or (head[7] != '0' and head[7] != '1') or head[8] != ' ') return null;
    var status: u16 = 0;
    for (head[9..12]) |c| {
        if (!std.ascii.isDigit(c)) return null;
        status = status * 10 + (c - '0');
    }
    if (status < 100 or status > 599) return null;
    if (head.len > 12 and head[12] != ' ' and head[12] != '\r') return null;
    return status;
}

fn readBody(job: *Job, req: *http.Client.Request, head: http.Client.Response.Head) Error!void {
    const gpa = job.net.gpa;
    const limit = job.limits.body_bytes;
    switch (head.content_encoding) {
        .identity, .gzip, .deflate => {},
        .zstd, .compress => return error.BadResponse, // not offered
    }
    if (head.content_encoding == .identity) if (head.content_length) |n| if (n > limit) return error.TooLarge;
    const window: []u8 = if (head.content_encoding == .identity) &.{} else try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    // Done with std's framing: its chunk parser takes sizes that
    // overflow it and letters past `f` as digits.
    req.reader.state = .ready;
    var transfer_buf: [64]u8 = undefined;
    var transfer: Transfer = .init(req.reader.in, &transfer_buf, if (head.transfer_encoding == .chunked)
        .chunk_size
    else if (head.content_length) |n| .{ .length = n } else .until_close);
    var decompress: http.Decompress = undefined;
    const reader = decompress.init(&transfer.interface, window, head.content_encoding);
    var out: Io.Writer.Allocating = .fromArrayList(gpa, &job.resp_body);
    defer job.resp_body = out.toArrayList();
    const failed = struct {
        fn of(t: *const Transfer, d: *const http.Decompress, r: *http.Client.Request) Error {
            if (t.err) |e| return e;
            if (d.* == .flate) if (d.flate.err != null) return error.BadResponse;
            return readError(r);
        }
    }.of;
    while (true) {
        const room: u64 = limit - out.written().len;
        _ = reader.stream(&out.writer, .limited64(room +| 1)) catch |err| switch (err) {
            error.EndOfStream => break,
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return failed(&transfer, &decompress, req),
        };
        job.step();
        if (out.written().len > limit) return error.TooLarge;
    }
    if (head.content_encoding == .identity) return;
    // The compressed stream ended: so must its transfer (a chunked
    // body's last chunk read), with nothing after it, and its check
    // must match (std reads it, doesn't compare it).
    if (transfer.interface.bufferedLen() > 0) return error.BadResponse;
    var extra: [1]u8 = undefined;
    const n = transfer.interface.readSliceShort(&extra) catch return failed(&transfer, &decompress, req);
    if (n > 0) return error.BadResponse;
    const body = out.written();
    switch (decompress.flate.container_metadata) {
        .gzip => |g| if (g.crc != std.hash.Crc32.hash(body) or g.count != @as(u32, @truncate(body.len))) return error.BadResponse,
        .zlib => |z| if (z.adler != std.hash.Adler32.hash(body)) return error.BadResponse,
        .raw => {},
    }
}

/// A response body's framing (RFC 9112 §6.3, §7.1): a length, chunks,
/// or until the connection closes; read as an `Io.Reader` of the body's
/// bytes. Chunk sizes are 1 to 16 hex digits, every chunk ends in CRLF,
/// extensions and trailers are bounded.
const Transfer = struct {
    in: *Io.Reader,
    interface: Io.Reader,
    mode: Mode,
    /// Why a read failed, when the framing said so (else the
    /// connection's: `readError`).
    err: ?Error = null,
    trailers: usize = 0,

    const Mode = union(enum) { length: u64, chunk_size, chunk_data: u64, chunk_end, trailers, until_close, done };
    /// The longest chunk-size line, extensions included, and all
    /// trailers together.
    const max_line = 1024;
    const max_trailers = 16 * 1024;

    fn init(in: *Io.Reader, buffer: []u8, mode: Mode) Transfer {
        return .{ .in = in, .mode = mode, .interface = .{
            .vtable = &.{ .stream = stream },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const t: *Transfer = @alignCast(@fieldParentPtr("interface", r));
        while (true) switch (t.mode) {
            .done => return error.EndOfStream,
            .until_close => return t.in.stream(w, limit) catch |err| switch (err) {
                error.EndOfStream => {
                    t.mode = .done;
                    return error.EndOfStream;
                },
                else => |e| return e,
            },
            .length => |left| {
                if (left == 0) {
                    t.mode = .done;
                    continue;
                }
                const n = t.in.stream(w, limit.min(.limited64(left))) catch |err| return t.cut(err);
                t.mode = .{ .length = left - n };
                return n;
            },
            .chunk_data => |left| {
                const n = t.in.stream(w, limit.min(.limited64(left))) catch |err| return t.cut(err);
                t.mode = if (n == left) .chunk_end else .{ .chunk_data = left - n };
                return n;
            },
            .chunk_size => t.mode = try t.size(),
            .chunk_end => {
                try t.crlf();
                t.mode = .chunk_size;
            },
            .trailers => {
                // Lines up to an empty one: read, not kept.
                var line: usize = 0;
                while (true) {
                    const c = t.in.takeByte() catch |err| return t.cut(err);
                    t.trailers += 1;
                    if (t.trailers > max_trailers) return t.bad(error.TooLarge);
                    if (c == '\r') {
                        if ((t.in.takeByte() catch |err| return t.cut(err)) != '\n') return t.bad(error.BadResponse);
                        if (line == 0) break;
                        line = 0;
                    } else line += 1;
                }
                t.mode = .done;
            },
        };
    }

    /// A chunk-size line: the next mode.
    fn size(t: *Transfer) Io.Reader.StreamError!Mode {
        var n: u64 = 0;
        var digits: usize = 0;
        var c = t.in.takeByte() catch |err| return t.cut(err);
        while (std.fmt.charToDigit(c, 16)) |d| {
            digits += 1;
            if (digits > 16) return t.bad(error.BadResponse);
            n = n * 16 + d;
            c = t.in.takeByte() catch |err| return t.cut(err);
        } else |_| {}
        if (digits == 0) return t.bad(error.BadResponse);
        // Extensions, skipped: `;` then anything printable to the line's end.
        var line = digits;
        while (c != '\r') {
            if (line == digits and c != ';' and c != ' ' and c != '\t') return t.bad(error.BadResponse);
            if (c < 0x20 and c != '\t') return t.bad(error.BadResponse);
            line += 1;
            if (line > max_line) return t.bad(error.BadResponse);
            c = t.in.takeByte() catch |err| return t.cut(err);
        }
        if ((t.in.takeByte() catch |err| return t.cut(err)) != '\n') return t.bad(error.BadResponse);
        return if (n == 0) .trailers else .{ .chunk_data = n };
    }

    fn crlf(t: *Transfer) Io.Reader.StreamError!void {
        const a = t.in.takeByte() catch |err| return t.cut(err);
        const b = t.in.takeByte() catch |err| return t.cut(err);
        if (a != '\r' or b != '\n') return t.bad(error.BadResponse);
    }

    /// The connection ended (or failed) inside the body.
    fn cut(t: *Transfer, err: anyerror) Io.Reader.StreamError {
        switch (err) {
            error.EndOfStream => t.err = error.Network,
            error.WriteFailed => return error.WriteFailed,
            else => {}, // ReadFailed: the connection's, `readError`
        }
        return error.ReadFailed;
    }

    fn bad(t: *Transfer, err: Error) Io.Reader.StreamError {
        t.err = err;
        return error.ReadFailed;
    }
};

/// What a failed read was: the TLS layer's or the connection's.
fn readError(req: *http.Client.Request) Error {
    const c = req.connection orelse return error.Network;
    // Over TLS, a read that failed with the socket fine failed in TLS.
    if (c.protocol == .tls and c.stream_reader.err == null) return error.Tls;
    return error.Network;
}

fn connectError(err: http.Client.RequestError) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => error.Tls,
        error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName => error.BadResponse,
        else => error.Network,
    };
}

fn isHttps(uri: std.Uri) bool {
    return std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

/// Whether the client has read the system's certificates.
fn caLoaded(client: *http.Client, io: Io) bool {
    if (http.Client.disable_tls) return true;
    client.ca_bundle_lock.lockSharedUncancelable(io);
    defer client.ca_bundle_lock.unlockShared(io);
    return client.now != null;
}

/// Headers about a request's body, left out once a redirect drops it.
fn isBodyHeader(name: []const u8) bool {
    for ([_][]const u8{ "content-type", "content-encoding", "content-language", "content-location" }) |p| if (std.ascii.eqlIgnoreCase(name, p)) return true;
    return false;
}

fn isRedirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

/// Headers that carry credentials (RFC 9110 §11.6.2, §11.7.1; RFC 6265
/// §5.4).
fn isPrivate(name: []const u8) bool {
    for ([_][]const u8{ "authorization", "cookie", "proxy-authorization" }) |p| if (std.ascii.eqlIgnoreCase(name, p)) return true;
    return false;
}

/// Whether two URLs are one origin: scheme, host and port (RFC 6454 §4).
fn sameOrigin(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    var ha: [Io.net.HostName.max_len]u8 = undefined;
    var hb: [Io.net.HostName.max_len]u8 = undefined;
    const host_a = (a.host orelse return false).toRaw(&ha) catch return false;
    const host_b = (b.host orelse return false).toRaw(&hb) catch return false;
    if (!std.ascii.eqlIgnoreCase(host_a, host_b)) return false;
    return portOf(a) == portOf(b);
}

fn portOf(u: std.Uri) u16 {
    return u.port orelse if (std.ascii.eqlIgnoreCase(u.scheme, "https")) 443 else 80;
}

const testing = std.testing;
const TestServer = @import("test_server.zig");

/// Waits (real time, at most 5 s) until request answers are ready, and
/// takes them.
fn waitAnswers(net: *Net, arena: std.mem.Allocator, n: usize) ![]const Fetched {
    return waitAnswersFor(net, arena, n, 5000);
}

fn waitAnswersFor(net: *Net, arena: std.mem.Allocator, n: usize, ms: usize) ![]const Fetched {
    const io = net.io.?;
    var waited: usize = 0;
    while (true) : (waited += 1) {
        {
            net.mutex.lockUncancelable(io);
            defer net.mutex.unlock(io);
            if (net.done.items.len >= n) break;
        }
        if (waited > ms) return error.TestTimedOut;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return net.take(arena);
}

const TestCase = struct {
    net: Net,
    server: TestServer,
    arena: std.heap.ArenaAllocator,

    fn init() !TestCase {
        var t: TestCase = .{ .net = .init(testing.allocator), .server = try .start(testing.io), .arena = .init(testing.allocator) };
        t.net.io = testing.io;
        return t;
    }

    fn deinit(t: *TestCase) void {
        t.net.deinit();
        t.server.stop();
        t.arena.deinit();
    }

    fn url(t: *const TestCase, buf: []u8, path: []const u8) []const u8 {
        return t.server.url(buf, path);
    }

    /// Accepts one connection, reads the request and answers `bytes`;
    /// returns the request head (in the arena).
    fn answer(t: *TestCase, bytes: []const u8) ![]const u8 {
        const c = try t.server.accept();
        defer TestServer.done(c);
        const head = try t.arena.allocator().dupe(u8, try c.readRequest());
        try c.send(bytes);
        return head;
    }

    fn one(t: *TestCase) !Fetched {
        const got = try waitAnswers(&t.net, t.arena.allocator(), 1);
        try testing.expectEqual(1, got.len);
        return got[0];
    }
};

test "a 200's status, headers and body come back with its id" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/hello"), .headers = &.{.{ .name = "X-Test", .value = "1" }} }, 0);
    const head = try t.answer("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello");
    try testing.expect(std.mem.startsWith(u8, head, "GET /hello HTTP/1.1\r\n"));
    try testing.expectEqualStrings("1", TestServer.headerOf(head, "x-test").?);
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    const r = try got.result;
    try testing.expectEqual(200, r.status);
    try testing.expect(r.ok());
    try testing.expectEqualStrings("text/plain", r.header("content-type").?);
    try testing.expectEqualStrings("hello", r.body);
    try testing.expectEqualStrings(t.url(&buf, "/hello"), r.url);
}

test "a 404 is an answer, not an error" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/nope") }, 0);
    _ = try t.answer("HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\n\r\ngone");
    const r = try (try t.one()).result;
    try testing.expectEqual(404, r.status);
    try testing.expect(!r.ok());
    try testing.expectEqualStrings("gone", r.body);
}

test "a chunked body is put together" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n4\r\ndefg\r\n0\r\n\r\n");
    try testing.expectEqualStrings("abcdefg", (try (try t.one()).result).body);
}

/// `data` gzipped (stored blocks: what a server may send).
fn gzipStored(out: []u8, data: []const u8) []const u8 {
    var w: Io.Writer = .fixed(out);
    w.writeAll(&.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff }) catch unreachable;
    var rest = data;
    while (true) {
        const n = @min(rest.len, 0xffff);
        const last = n == rest.len;
        w.writeByte(@intFromBool(last)) catch unreachable;
        w.writeInt(u16, @intCast(n), .little) catch unreachable;
        w.writeInt(u16, ~@as(u16, @intCast(n)), .little) catch unreachable;
        w.writeAll(rest[0..n]) catch unreachable;
        rest = rest[n..];
        if (last) break;
    }
    w.writeInt(u32, std.hash.Crc32.hash(data), .little) catch unreachable;
    w.writeInt(u32, @truncate(data.len), .little) catch unreachable;
    return w.buffered();
}

test "a gzip body is decompressed" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const body = gzipStored(&gz, "squeezed text");
    var resp: [256]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const head = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    try testing.expect(TestServer.headerOf(head, "accept-encoding") != null);
    try testing.expectEqualStrings("squeezed text", (try (try t.one()).result).body);
}

test "a gzip body in chunks is decompressed, its last chunk read" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const body = gzipStored(&gz, "squeezed text");
    var resp: [256]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ body.len, body }));
    try testing.expectEqualStrings("squeezed text", (try (try t.one()).result).body);
}

test "a gzip bomb stops at the body limit" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    // 1 MiB of zeros in a fixed-Huffman deflate of a few hundred bytes:
    // a literal 0 then length-258 matches at distance 1.
    var gz: std.ArrayList(u8) = .empty;
    defer gz.deinit(testing.allocator);
    try gz.appendSlice(testing.allocator, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff });
    try appendZerosDeflate(&gz, 1 << 20);
    try gz.appendSlice(testing.allocator, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }); // CRC and size: never reached
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = 64 * 1024 } }, 0);
    var head: [128]u8 = undefined;
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send(try std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gz.items.len}));
    c.send(gz.items) catch {}; // the client may hang up first
    try testing.expectError(error.TooLarge, (try t.one()).result);
}

/// A fixed-Huffman deflate block of `n` zero bytes (n ≥ 1).
fn appendZerosDeflate(out: *std.ArrayList(u8), n: usize) !void {
    var bits: u64 = 0;
    var nbits: u6 = 0;
    const Put = struct {
        fn put(o: *std.ArrayList(u8), b: *u64, nb: *u6, value: u64, count: u6) !void {
            b.* |= value << nb.*;
            nb.* += count;
            while (nb.* >= 8) {
                try o.append(testing.allocator, @truncate(b.*));
                b.* >>= 8;
                nb.* -= 8;
            }
        }
        /// Huffman codes go most significant bit first.
        fn code(o: *std.ArrayList(u8), b: *u64, nb: *u6, value: u64, count: u6) !void {
            var rev: u64 = 0;
            for (0..count) |i| rev |= ((value >> @intCast(i)) & 1) << @intCast(count - 1 - i);
            try put(o, b, nb, rev, count);
        }
    };
    try Put.put(out, &bits, &nbits, 1, 1); // final
    try Put.put(out, &bits, &nbits, 1, 2); // fixed Huffman
    try Put.code(out, &bits, &nbits, 0x30, 8); // literal 0
    var left = n - 1;
    while (left >= 258) : (left -= 258) {
        try Put.code(out, &bits, &nbits, 0b11000101, 8); // length 258: code 285
        try Put.code(out, &bits, &nbits, 0, 5); // distance 1
    }
    while (left > 0) : (left -= 1) try Put.code(out, &bits, &nbits, 0x30, 8);
    try Put.code(out, &bits, &nbits, 0, 7); // end of block: 256
    if (nbits > 0) try Put.put(out, &bits, &nbits, 0, 8 - nbits);
}

test "a body past the limit is too large, said by its length or as it comes" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = 4 } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    try testing.expectError(error.TooLarge, (try t.one()).result);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = 4 } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n");
    try testing.expectError(error.TooLarge, (try t.one()).result);
}

test "a head past the limit is too large" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .head_bytes = 64 } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nX-Long: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\nContent-Length: 0\r\n\r\n");
    try testing.expectError(error.TooLarge, (try t.one()).result);
}

test "a malformed head is a bad response" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "HTTP/1.1 OK\r\n\r\n",
        "SSH-2.0-OpenSSH_9.6\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Encoding: br\r\nContent-Length: 0\r\n\r\n",
    }) |bytes| {
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(bytes);
        try testing.expectError(error.BadResponse, (try t.one()).result);
    }
}

test "a cut-short body is a network error" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhal");
    try testing.expectError(error.Network, (try t.one()).result);
}

test "nothing listening is a network error" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    t.server.stop();
    t.server = try .start(testing.io); // a port of its own; the first's is closed
    _ = try t.net.fetch(.{ .url = url }, 0);
    try testing.expectError(error.Network, (try t.one()).result);
}

/// Waits (real time) until request `i`'s progress stays put for 20 ms:
/// the work is blocked, waiting for the server.
fn waitQuiet(net: *Net) !void {
    var last: u64 = std.math.maxInt(u64);
    var still: usize = 0;
    for (0..5000) |_| {
        const p = p: {
            net.mutex.lockUncancelable(testing.io);
            defer net.mutex.unlock(testing.io);
            break :p net.jobs.items[0].progress.load(.acquire);
        };
        still = if (p == last) still + 1 else 0;
        last = p;
        if (still >= 20) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

test "a server that answers nothing times out on the frame clock" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .timeouts = .{ .idle_ms = 1000, .total_ms = null } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try waitQuiet(&t.net);
    try testing.expectEqual(6000, t.net.poll(5000)); // what it did since is seen at 5000
    try testing.expectEqual(6000, t.net.poll(5999));
    try testing.expect(!t.net.answered());
    try testing.expectEqual(null, t.net.poll(6000));
    try testing.expectError(error.Timeout, (try t.one()).result);
}

test "a server that keeps sending, slowly, passes the total timeout" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .timeouts = .{ .idle_ms = 100, .total_ms = 250 } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n");
    // A byte every 50 ms of the frame clock: never idle, never done.
    var now: i64 = 0;
    while (!t.net.answered()) : (now += 50) {
        try testing.expect(now <= 250);
        c.send("x") catch {};
        try waitQuiet(&t.net);
        _ = t.net.poll(now);
        if (now == 250) break;
    }
    try testing.expectError(error.Timeout, (try t.one()).result);
}

test "deadlines: connecting, then quiet between bytes, and the whole; each off with null" {
    var net: Net = .init(testing.allocator);
    var job: Job = .{ .net = &net, .id = 1, .owned = &.{}, .url = "", .method = .GET, .headers = &.{}, .body = null, .timeouts = .{ .connect_ms = 300, .idle_ms = 1000, .total_ms = 5000 }, .limits = .{}, .started_ms = 100, .since_ms = 100 };
    try testing.expectEqual(400, deadlineOf(&job));
    job.connected.store(true, .release);
    try testing.expectEqual(1100, deadlineOf(&job));
    job.since_ms = 4500; // bytes came late on
    try testing.expectEqual(5100, deadlineOf(&job));
    job.timeouts.total_ms = null;
    try testing.expectEqual(5500, deadlineOf(&job));
    job.timeouts.idle_ms = null;
    try testing.expectEqual(null, deadlineOf(&job));
}

test "a redirect is followed, and one to another origin drops credentials" {
    var t: TestCase = try .init();
    defer t.deinit();
    var other: TestServer = try .start(testing.io);
    defer other.stop();
    var buf: [64]u8 = undefined;
    var obuf: [64]u8 = undefined;
    const creds: []const Header = &.{
        .{ .name = "Authorization", .value = "Bearer secret" },
        .{ .name = "Cookie", .value = "session=1" },
        .{ .name = "X-Kept", .value = "yes" },
    };
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/a"), .headers = creds }, 0);
    var resp: [256]u8 = undefined;
    // Same origin first: kept.
    _ = try t.answer("HTTP/1.1 302 Found\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n");
    const same = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 301 Moved\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{other.url(&obuf, "/c")}));
    try testing.expect(std.mem.startsWith(u8, same, "GET /b "));
    try testing.expectEqualStrings("Bearer secret", TestServer.headerOf(same, "authorization").?);
    // Then another port: another origin.
    const c = try other.accept();
    defer TestServer.done(c);
    const moved = try c.readRequest();
    try testing.expect(std.mem.startsWith(u8, moved, "GET /c "));
    try testing.expect(TestServer.headerOf(moved, "authorization") == null);
    try testing.expect(TestServer.headerOf(moved, "cookie") == null);
    try testing.expectEqualStrings("yes", TestServer.headerOf(moved, "x-kept").?);
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const r = try (try t.one()).result;
    try testing.expectEqualStrings("ok", r.body);
    try testing.expectEqualStrings(other.url(&obuf, "/c"), r.url);
}

test "a redirect loop stops at the limit" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/loop"), .limits = .{ .redirects = 2 } }, 0);
    for (0..3) |_| _ = try t.answer("HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\n\r\n");
    try testing.expectError(error.TooManyRedirects, (try t.one()).result);
}

test "a 303 after a POST is a GET without the body; a 307 keeps both" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/form"), .method = .POST, .body = "a=1", .headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }} }, 0);
    const post = try t.answer("HTTP/1.1 307 Temporary Redirect\r\nLocation: /again\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, post, "POST /form "));
    try testing.expectEqualStrings("application/x-www-form-urlencoded", TestServer.headerOf(post, "content-type").?);
    const again = try t.answer("HTTP/1.1 303 See Other\r\nLocation: /done\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, again, "POST /again "));
    try testing.expectEqualStrings("3", TestServer.headerOf(again, "content-length").?);
    const get = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, get, "GET /done "));
    try testing.expect(TestServer.headerOf(get, "content-length") == null);
    try testing.expectEqual(200, (try (try t.one()).result).status);
}

test "a request cancelled mid-body is answered cancelled; so is one answered and not heard" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\npart");
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    t.net.cancel(id);
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    try testing.expectError(error.Cancelled, got.result);

    const id2 = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    while (!t.net.answered()) try testing.io.sleep(.fromMilliseconds(1), .awake);
    t.net.cancel(id2);
    t.net.cancel(12345); // never given: nothing
    try testing.expectError(error.Cancelled, (try t.one()).result);
}

test "requests that can't be sent are refused at once" {
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    try testing.expectError(error.NoIo, net.fetch(.{ .url = "http://example.org/" }, 0));
    net.io = testing.io;
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "ftp://example.org/" }, 0));
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "/relative" }, 0));
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "http:///nohost" }, 0));
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "http://example.org/a b" }, 0));
    try testing.expectError(error.InvalidHeader, net.fetch(.{ .url = "http://example.org/", .headers = &.{.{ .name = "X", .value = "a\r\nInjected: 1" }} }, 0));
    try testing.expectError(error.InvalidHeader, net.fetch(.{ .url = "http://example.org/", .headers = &.{.{ .name = "Bad Name", .value = "1" }} }, 0));
    try testing.expectError(error.InvalidHeader, net.fetch(.{ .url = "http://example.org/", .headers = &.{.{ .name = "Content-Length", .value = "1" }} }, 0));
    try testing.expectError(error.InvalidRequest, net.fetch(.{ .url = "http://example.org/", .body = "x" }, 0));
}

test "heads: every prefix and every byte flipped reads or is refused, never a panic" {
    const good = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nLocation: /x\r\nTransfer-Encoding: chunked\r\n\r\n";
    _ = try parseHead("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n");
    for ([_][]const u8{ "HTTP/1.1 9z9 OK\r\n\r\n", "HTTP/1.1 \xff\xff\xff OK\r\n\r\n", "HTTP/2 200 OK\r\n\r\n", "HTTP/1.1 099 Low\r\n\r\n", "HTTP/1.1 2000 OK\r\n\r\n", "HTTP/1.1 600 X\r\n\r\n" }) |bad|
        try testing.expectError(error.BadResponse, parseHead(bad));
    for (0..good.len) |n| _ = parseHead(good[0..n]) catch {};
    var flipped: [good.len]u8 = undefined;
    for (0..good.len) |i| for (0..256) |b| {
        flipped = good.*;
        flipped[i] = @intCast(b);
        _ = parseHead(&flipped) catch {};
    };
}

test "an origin is scheme, host and port: a subdomain, a port, https are others" {
    const u = struct {
        fn of(s: []const u8) std.Uri {
            return std.Uri.parse(s) catch unreachable;
        }
    }.of;
    try testing.expect(sameOrigin(u("http://Example.org/a"), u("http://example.org:80/b?c")));
    try testing.expect(!sameOrigin(u("http://example.org/"), u("http://a.example.org/")));
    try testing.expect(!sameOrigin(u("http://example.org/"), u("http://example.org:8080/")));
    try testing.expect(!sameOrigin(u("https://example.org/"), u("http://example.org/")));
}

test "a chunked body cut short is a network error; a chunk that isn't one is a bad response" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nab");
    try testing.expectError(error.Network, (try t.one()).result);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcXY0\r\n\r\n");
    try testing.expectError(error.BadResponse, (try t.one()).result);
}

test "a gzip body cut short is an error, not a short body" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const body = gzipStored(&gz, "squeezed text");
    var resp: [256]u8 = undefined;
    for ([_]usize{ 5, 15, body.len - 4 }) |cut| {
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n{s}", .{body[0..cut]}));
        try testing.expect(std.meta.isError((try t.one()).result));
    }
}

test "two requests at once are each answered once" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const a = try t.net.fetch(.{ .url = t.url(&buf, "/a") }, 0);
    const b = try t.net.fetch(.{ .url = t.url(&buf, "/b") }, 0);
    try testing.expect(a != b);
    for (0..2) |_| {
        const c = try t.server.accept();
        defer TestServer.done(c);
        const head = try c.readRequest();
        try c.send(if (std.mem.startsWith(u8, head, "GET /a ")) "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na" else "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nb");
    }
    const got = try waitAnswers(&t.net, t.arena.allocator(), 2);
    try testing.expectEqual(2, got.len);
    for (got) |g| try testing.expectEqualStrings(if (g.id == a) "a" else "b", (try g.result).body);
    try testing.expectEqual(0, (try t.net.take(t.arena.allocator())).len);
}

test "answers taken without memory stay for the next take" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    while (!t.net.answered()) try testing.io.sleep(.fromMilliseconds(1), .awake);
    var failing: std.testing.FailingAllocator = .init(t.arena.allocator(), .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, t.net.take(failing.allocator()));
    try testing.expectEqualStrings("hello", (try (try t.one()).result).body);
}

test "live: a GET over TLS with the system's certificates, and one the store refuses (ZUI_NET_LIVE=1)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (testing.environ.getPosix("ZUI_NET_LIVE") == null) return error.SkipZigTest;
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try net.fetch(.{ .url = "https://example.com/" }, 0);
    _ = try net.fetch(.{ .url = "https://expired.badssl.com/" }, 0);
    const got = try waitAnswersFor(&net, arena.allocator(), 2, 60_000);
    for (got) |g| {
        if (g.result) |r| {
            std.debug.print("\nnet live {d}: {d} {s}, {d} bytes\n", .{ g.id, r.status, r.url, r.body.len });
        } else |err| std.debug.print("\nnet live {d}: {t}\n", .{ g.id, err });
    }
    try testing.expectEqual(200, (try got[0].result).status);
    try testing.expectError(error.Tls, got[1].result);
}

test "review: chunk sizes a server makes up are refused, never a panic" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "ffffffffffffffff\r\nab",
        "1fffffffffffffffe\r\nab\r\n0\r\n\r\n",
        "zz\r\nab\r\n0\r\n\r\n",
        "\r\nab\r\n0\r\n\r\n",
        "2\nab\r\n0\r\n\r\n",
    }) |chunks| {
        var resp: [256]u8 = undefined;
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{s}", .{chunks}));
        try testing.expect(std.meta.isError((try t.one()).result));
    }
}

test "review: a Location with a line break or a space is a bad response, not a request line" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "/a\nX-Injected: 1", "/a b", "/a\x00b" }) |location| {
        var resp: [256]u8 = undefined;
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{location}));
        try testing.expectError(error.BadResponse, (try t.one()).result);
    }
}

test "review: a GET after a 303 leaves the body's headers behind" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/form"), .method = .POST, .body = "a=1", .headers = &.{
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "Content-Language", .value = "en" },
    } }, 0);
    _ = try t.answer("HTTP/1.1 303 See Other\r\nLocation: /done\r\nContent-Length: 0\r\n\r\n");
    const get = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(TestServer.headerOf(get, "content-type") == null);
    try testing.expect(TestServer.headerOf(get, "content-language") == null);
    _ = try t.one();
}

test "review: sending a body counts as progress under the idle timeout, not connecting" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const big = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/up"), .method = .PUT, .body = big, .timeouts = .{ .connect_ms = 100, .idle_ms = 10_000, .total_ms = null } }, 0);
    const c = try t.server.accept(); // the head, not the body: the sender stalls
    defer TestServer.done(c);
    try waitQuiet(&t.net);
    try testing.expectEqual(10_000, t.net.poll(0));
}

test "review: a gzip body whose check doesn't match, or with bytes after it, is a bad response" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const good = gzipStored(&gz, "squeezed text");
    var bad: [128]u8 = undefined;
    @memcpy(bad[0..good.len], good);
    bad[good.len - 5] ^= 1; // the CRC
    var extra: [140]u8 = undefined;
    @memcpy(extra[0..good.len], good);
    @memcpy(extra[good.len..][0..4], "junk");
    for ([_][]const u8{ bad[0..good.len], extra[0 .. good.len + 4] }) |body| {
        var resp: [256]u8 = undefined;
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
        try testing.expectError(error.BadResponse, (try t.one()).result);
    }
}

test "review: no body after HEAD, 204 or 304, and a 100 Continue is passed over" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .method = .HEAD }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n");
    const head = try (try t.one()).result;
    try testing.expectEqual(0, head.body.len);
    try testing.expectEqualStrings("1000", head.header("content-length").?);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 204 No Content\r\n\r\n");
    try testing.expectEqual(204, (try (try t.one()).result).status);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectEqualStrings("ok", (try (try t.one()).result).body);
}

test "review: no limit on the body is no limit, not an overflow" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = std.math.maxInt(u64) } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectEqualStrings("ok", (try (try t.one()).result).body);
}

test "review: ending the requests while one waits on a silent server returns, leaking nothing" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try waitQuiet(&t.net);
    // t.deinit ends it.
}
