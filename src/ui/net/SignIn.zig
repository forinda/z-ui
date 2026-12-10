// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Sign-in for native apps (`Frame.signIn`), the one safe shape RFC 8252
//! gives: the system browser (never a web view), PKCE S256 and a random
//! `state` always, and a redirect the app catches. Three ways back, in
//! VS Code's order:
//!
//! - **loopback** (the default): a listener on `127.0.0.1`, any port,
//!   bound before the browser opens; it answers one `GET` with the right
//!   path and `state` with a page saying to go back to the app, then
//!   closes. Anything else gets a 400, 404, 405 or 431 and the listener
//!   keeps waiting: a stray local request can't end a sign-in. It runs
//!   as two tasks on `run`'s `Io`, as `Net`'s requests do: the listener
//!   and a watchdog that ends it (a cancel, the timeout, `deinit`).
//! - **scheme**: a redirect URI of one of the app's declared schemes
//!   (`Ui.url_schemes`, #518), which the desktop hands to the running
//!   app; `claim` takes it out of the frame's activations.
//! - **device** (RFC 8628): when no browser can come back to the app.
//!   The user code and URL go to the app (`Pending.device`) to show; the
//!   token endpoint is polled on the frame clock at the interval it asks
//!   (`slow_down` adds 5 s), through `Net.fetchOwn`.
//!
//! The code flows end with the code, its verifier and the redirect URI:
//! the app exchanges them (`Grant.Code.exchangeBody` and `Frame.fetch`),
//! as the token endpoint is the app's business. The device flow has to
//! ask the token endpoint itself, so it ends with the token response's
//! body, for the app to read.
//!
//! Callbacks are untrusted (any local process can connect, any app can
//! claim a scheme: RFC 8252 §8.6): one whose `state` isn't pending is
//! dropped; pending sign-ins expire. Codes, verifiers, states, tokens
//! and URLs are never logged: ids and errors only.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc8252 (native apps: §7.3
//! loopback, §7.1 schemes, §8.1 PKCE, §8.12 no web views),
//! https://www.rfc-editor.org/rfc/rfc7636 (PKCE),
//! https://www.rfc-editor.org/rfc/rfc8628 (device grant).
// ponytail: no retries: a device poll that fails on the network ends
// the sign-in (RFC 8628 §3.5 allows backing off). Add backoff if real
// networks drop polls.
// ponytail: no OpenID Connect (`nonce`, `id_token`) and no RFC 9207
// `iss` check; with an OIDC story.
// ponytail: the loopback listener is IPv4 only (127.0.0.1, RFC 8252
// §8.3's recommendation); `[::1]` if a provider demands it.
// ponytail: after a loopback callback the window isn't raised: the
// browser hands over no activation token.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Net = @import("Net.zig");
const oauth = @import("oauth.zig");
const application = @import("../platform/portal/application.zig");
const Waker = @import("../core/wake.zig");
const log = std.log.scoped(.net);

const SignIn = @This();

gpa: std.mem.Allocator,
/// Where listeners run (`Ui.run` sets it, as `Net.io`).
io: ?Io = null,
/// Woken when a sign-in ends on a listener task.
waker: ?*Waker = null,
/// Guards each flow's `ended` and result, which listener tasks write.
mutex: Io.Mutex = .init,
group: Io.Group = .init,
flows: std.ArrayList(*Job) = .empty,
next_id: u32 = 1,
/// Scheme redirects of sign-ins that ended, newest last: a callback for
/// one (late, or replayed) is dropped rather than left to the app.
ended_redirects: [max_redirects_kept]?[]u8 = @splat(null),
ended_next: usize = 0,
/// How long one loopback connection may take to send its head (real
/// time): a client that sends nothing can't hold the listener.
request_ms: u32 = default_request_ms,
/// Browser opens (`setOpen`) of sign-ins taken before the portal
/// answered, newest last: that answer is still ours (`openAnswered`).
ended_opens: [max_redirects_kept]?u32 = @splat(null),
ended_opens_next: usize = 0,
/// A device code came since `changed` last said so.
device_changed: bool = false,
/// Own requests of sign-ins that ended while they were in flight:
/// their answers are taken from `Net` and dropped (`poll`).
orphans: [orphan_slots]u32 = @splat(0),

/// The most sign-ins in flight at once.
pub const max_sign_ins = 4;
/// How many ended scheme redirects are remembered (`claim`).
pub const max_redirects_kept = 8;
/// The longest loopback request head read.
pub const max_head = 8 * 1024;
/// How long one loopback connection may take to send its head by
/// default (`request_ms`).
pub const default_request_ms = 10_000;
/// The longest loopback path.
pub const max_path = 256;
/// The most a device endpoint's answer may be.
const max_answer = 64 * 1024;
const orphan_slots = 16;
/// Room a scheme redirect leaves for its callback's query: a callback
/// past `application.max_uri` never reaches the app.
pub const scheme_query_room = 1024;
/// The most loopback connections read at once; more are closed.
// ponytail: a local process holding `max_connections` silent ones for
// `request_ms` each delays the browser's by that much; per-peer limits
// (the browser is one process) if it's seen.
const max_connections = 8;

pub const Param = oauth.Param;

/// How the browser comes back (RFC 8252 §7).
pub const Flow = union(enum) {
    /// `http://127.0.0.1:<any port><path>`; the path starts with `/`,
    /// RFC 3986's unreserved characters and `/` after it.
    loopback: []const u8,
    /// A whole redirect URI (`com.example.app:/oauth2redirect`) whose
    /// scheme is one of `Ui.url_schemes` (#518), at most
    /// `application.max_uri` less `scheme_query_room` bytes: the room
    /// left for the callback's query (code, state...) within what the
    /// desktop hands over.
    scheme: []const u8,
    /// The device grant (RFC 8628): `Options.url` is the device
    /// authorization endpoint; `token_url` is polled.
    device: struct { token_url: []const u8 },
};

/// What `Frame.signIn` asks. Copied.
pub const Options = struct {
    /// The authorization endpoint (code flows), or the device
    /// authorization endpoint: `https`, or `http` to this machine.
    url: []const u8,
    client_id: []const u8,
    /// Space-separated (RFC 6749 §3.3); none when empty.
    scope: []const u8 = "",
    flow: Flow = .{ .loopback = "/" },
    /// Extra parameters (`prompt`, `login_hint`, `audience`); zui's own
    /// names are refused.
    params: []const Param = &.{},
    /// On the frame clock; then `error.Timeout`. The device grant's,
    /// once its code came, is the code's life instead (`expires_in`),
    /// then `error.Expired`.
    timeout_ms: u32 = 300_000,
};

/// Why no grant came: `Net`'s errors (a device poll's network, TLS,
/// timeout...; `Timeout` also for a sign-in left pending; `Cancelled`),
/// and the server's or the user's answer.
pub const Error = Net.Error || error{
    /// `error=access_denied`: the user said no.
    Denied,
    /// Another OAuth error (`invalid_client`, `invalid_scope`,
    /// `unauthorized_client`...).
    Refused,
    /// The device code expired (`expired_token`, or its `expires_in`
    /// passed).
    Expired,
    /// The browser couldn't be opened (the portal failed, or the user
    /// closed its app chooser).
    BrowserFailed,
};

/// What a sign-in ended with.
pub const Grant = union(enum) {
    /// The code flows: exchange it (`exchangeBody`, then `Frame.fetch`
    /// with `Content-Type: application/x-www-form-urlencoded` to the
    /// token endpoint).
    code: Code,
    /// The device flow: the token response's body (JSON) as it came;
    /// read `access_token` and the rest from it.
    token: []const u8,

    pub const Code = struct {
        code: []const u8,
        verifier: []const u8,
        redirect_uri: []const u8,

        /// The token request's form body (RFC 6749 §4.1.3 with RFC 7636
        /// §4.5's verifier), in `arena`.
        pub fn exchangeBody(c: Code, arena: std.mem.Allocator, client_id: []const u8) error{OutOfMemory}![]u8 {
            return oauth.exchangeBody(arena, c.code, c.verifier, c.redirect_uri, client_id);
        }
    };
};

/// A sign-in that ended (`Frame.signed_in`): each id once.
pub const SignedIn = struct { id: u32, result: Error!Grant };

/// What the device authorization endpoint said, for the app to show.
pub const DeviceCode = struct {
    user_code: []const u8,
    verification_uri: []const u8,
    verification_uri_complete: ?[]const u8 = null,
    /// When it expires, on the frame clock.
    expires_ms: i64,
};

/// A sign-in in flight (`Frame.signing_in`).
pub const Pending = struct {
    id: u32,
    flow: std.meta.Tag(Flow),
    /// The authorization URL the browser was sent to (code flows): offer
    /// it to copy when the browser didn't come up. Empty for the device
    /// flow.
    url: []const u8,
    /// The device flow, once its endpoint answered: show the user code
    /// and a link to the verification URI.
    device: ?DeviceCode = null,
};

/// Why a sign-in couldn't start; nothing was sent.
pub const StartError = error{
    OutOfMemory,
    /// An endpoint that isn't `https` (or `http` to this machine).
    InvalidUrl,
    /// No client id, a loopback path that isn't one, a scheme redirect
    /// that isn't a URI, a parameter of zui's own.
    InvalidOptions,
    /// A scheme redirect whose scheme isn't in `Ui.url_schemes`.
    UndeclaredScheme,
    /// No desktop portal to open the browser with.
    NoPortal,
    /// No `Io` (not in `run`) or a single-threaded build.
    NoIo,
    /// No secure randomness (`Io.randomSecure`): never a weaker source.
    NoEntropy,
    /// `max_sign_ins` in flight.
    TooMany,
    /// The loopback listener couldn't be bound.
    NoListener,
};

const Kind = std.meta.Tag(Flow);

/// One sign-in: the frame thread's, but for the outcome, which a
/// listener task writes under `mutex`.
const Job = struct {
    si: *SignIn,
    id: u32,
    kind: Kind,
    state: [oauth.key_len]u8,
    verifier: [oauth.key_len]u8,
    /// Strings it owns (`redirect_uri`, `url`, `client_id`, the device
    /// code), freed and zeroed with it (through `wipe`).
    arena: std.heap.ArenaAllocator,
    wipe: Wipe = undefined,
    redirect_uri: []const u8 = "",
    /// Loopback: the path the redirect comes to. Scheme: the redirect
    /// up to its query, scheme lowercased.
    path: []const u8 = "",
    url: []const u8 = "",
    client_id: []const u8 = "",
    token_url: []const u8 = "",
    deadline_ms: i64,
    /// The portal open of its URL (`setOpen`).
    open_id: ?u32 = null,
    // Loopback.
    server: ?Io.net.Server = null,
    stop: Io.Event = .unset,
    /// Why the frame thread ended a loopback sign-in (a cancel, the
    /// timeout, the browser): its watchdog answers with it. Under
    /// `mutex`.
    cut: ?Error = null,
    /// The listener's answer, written by its task before it stops.
    served: ?Error!void = null,
    /// A connection answered as the redirect: the others are refused.
    won: std.atomic.Value(bool) = .init(false),
    /// Connections being read.
    connections: std.atomic.Value(u32) = .init(0),
    // Device.
    device: ?oauth.Device = null,
    device_expires_ms: i64 = 0,
    fetch_id: ?u32 = null,
    next_poll_ms: i64 = 0,
    interval_ms: i64 = 0,
    /// Set once (under `mutex`): `result` holds the outcome; `code` or
    /// `token` its strings, in `gpa`.
    ended: bool = false,
    outcome: Error!void = {},
    code: ?[]u8 = null,
    token: ?[]u8 = null,

    fn destroy(fl: *Job) void {
        const gpa = fl.si.gpa;
        if (fl.code) |c| {
            std.crypto.secureZero(u8, c);
            gpa.free(c);
        }
        if (fl.token) |t| {
            std.crypto.secureZero(u8, t);
            gpa.free(t);
        }
        if (fl.server) |*sv| sv.deinit(fl.si.io.?);
        std.crypto.secureZero(u8, &fl.verifier);
        std.crypto.secureZero(u8, &fl.state);
        fl.arena.deinit();
        gpa.destroy(fl);
    }
};

pub fn init(gpa: std.mem.Allocator) SignIn {
    return .{ .gpa = gpa };
}

/// Ends every sign-in, waits for listener tasks, frees everything.
pub fn deinit(si: *SignIn) void {
    if (si.io) |io| {
        for (si.flows.items) |fl| fl.stop.set(io);
        si.group.await(io) catch {};
    }
    for (si.flows.items) |fl| fl.destroy();
    si.flows.deinit(si.gpa);
    for (si.ended_redirects) |r| if (r) |x| si.gpa.free(x);
    si.* = undefined;
}

/// Ends every sign-in in flight (answered `Cancelled`), waits for its
/// listener tasks and lets go of `io`: `Ui.run` does when it returns, if
/// it gave `io`, before that `Io` can go. Sign-ins that ended wait for
/// the next `io`.
pub fn release(si: *SignIn, net: *Net) void {
    const io = si.io orelse return;
    for (si.flows.items) |job| if (!si.isEnded(job)) si.end(net, job, error.Cancelled);
    si.group.await(io) catch {};
    si.io = null;
}

/// Starts a sign-in at `now_ms` (the frame clock): a random state and
/// verifier, then the loopback listener bound, or the device request
/// sent through `net`. Returns its id; `urlOf` gives the URL to open in
/// the browser (code flows). `schemes`: the app's (`Ui.url_schemes`).
pub fn start(si: *SignIn, net: *Net, schemes: []const []const u8, opts: Options, now_ms: i64) StartError!u32 {
    const io = si.io orelse return error.NoIo;
    if (builtin.single_threaded) return error.NoIo;
    if (opts.client_id.len == 0 or opts.client_id.len > oauth.max_value or opts.scope.len > oauth.max_value) return error.InvalidOptions;
    try oauth.checkEndpoint(opts.url);
    oauth.checkParams(opts.params) catch return error.InvalidOptions;
    switch (opts.flow) {
        .loopback => |path| if (!validPath(path)) return error.InvalidOptions,
        .scheme => |r| {
            const colon = std.mem.indexOfScalar(u8, r, ':') orelse return error.InvalidOptions;
            const ours = for (schemes) |x| {
                if (application.validScheme(x) and std.ascii.eqlIgnoreCase(x, r[0..colon])) break true;
            } else false;
            if (!ours) return error.UndeclaredScheme;
            if (r.len > application.max_uri - scheme_query_room) return error.InvalidOptions;
            if (!application.isAppUri(r, schemes) or std.mem.indexOfAny(u8, r, "?#") != null) return error.InvalidOptions;
        },
        .device => |d| try oauth.checkEndpoint(d.token_url),
    }
    if (si.flows.items.len >= max_sign_ins) return error.TooMany;
    try si.flows.ensureUnusedCapacity(si.gpa, 1);

    var key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    io.randomSecure(&key) catch return error.NoEntropy;
    const job = try si.gpa.create(Job);
    job.* = .{ .si = si, .id = si.next_id, .kind = opts.flow, .state = undefined, .verifier = oauth.verifier(key), .arena = undefined, .deadline_ms = now_ms +| opts.timeout_ms };
    job.wipe = .{ .child = si.gpa };
    job.arena = .init(job.wipe.allocator());
    errdefer job.destroy();
    io.randomSecure(&key) catch return error.NoEntropy;
    job.state = oauth.verifier(key);
    const a = job.arena.allocator();
    job.client_id = try a.dupe(u8, opts.client_id);
    switch (opts.flow) {
        .loopback => |path| {
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
            job.server = address.listen(io, .{}) catch |e| {
                log.info("sign-in {d}: no loopback listener ({t})", .{ job.id, e });
                return error.NoListener;
            };
            job.path = try a.dupe(u8, path);
            job.redirect_uri = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}{s}", .{ job.server.?.socket.address.getPort(), path });
        },
        .scheme => |r| {
            job.redirect_uri = try a.dupe(u8, r);
            const lower = try a.dupe(u8, r);
            const colon = std.mem.indexOfScalar(u8, r, ':').?;
            _ = std.ascii.lowerString(lower[0..colon], lower[0..colon]);
            job.path = lower;
        },
        .device => |d| job.token_url = try a.dupe(u8, d.token_url),
    }
    if (opts.flow == .device) {
        var tmp: std.heap.ArenaAllocator = .init(si.gpa);
        defer tmp.deinit();
        const body = try oauth.deviceBody(tmp.allocator(), opts.client_id, opts.scope, opts.params);
        job.fetch_id = net.fetchOwn(.{ .url = opts.url, .method = .POST, .headers = &form_headers, .body = body, .limits = .{ .body_bytes = max_answer, .redirects = 0 } }, now_ms) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoIo => error.NoIo,
            error.TooManyRequests => error.TooMany,
            error.InvalidUrl => error.InvalidUrl,
            else => error.InvalidOptions,
        };
    } else {
        job.url = oauth.authorizeUrl(a, opts.url, .{
            .client_id = opts.client_id,
            .scope = opts.scope,
            .redirect_uri = job.redirect_uri,
            .state = &job.state,
            .challenge = &oauth.challenge(&job.verifier),
            .params = opts.params,
        }) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidUrl => error.InvalidUrl,
            error.InvalidOptions => error.InvalidOptions,
        };
    }
    if (opts.flow == .loopback) si.group.concurrent(io, watch, .{job}) catch return error.NoIo;
    si.flows.appendAssumeCapacity(job);
    si.next_id +%= 1;
    if (si.next_id == 0) si.next_id = 1;
    return job.id;
}

const form_headers = [_]Net.Header{
    .{ .name = "Accept", .value = "application/json" },
    .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
};

/// A loopback path: `/`, then RFC 3986's unreserved characters and `/`,
/// no `.` or `..` segment (a browser resolves them, RFC 3986 §5.2.4, and
/// the path it sends would never match).
fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path or path[0] != '/') return false;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._~/", c) == null) return false;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |seg| if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    return true;
}

/// The authorization URL of sign-in `id` (code flows), for the browser;
/// empty for the device flow or an id it doesn't know.
pub fn urlOf(si: *const SignIn, id: u32) []const u8 {
    for (si.flows.items) |fl| if (fl.id == id) return fl.url;
    return "";
}

/// Notes that sign-in `id`'s URL went to the portal as open `open_id`
/// (`openAnswered` then hears it).
pub fn setOpen(si: *SignIn, id: u32, open_id: u32) void {
    for (si.flows.items) |fl| if (fl.id == id) {
        fl.open_id = open_id;
    };
}

/// Ends sign-in `id`: heard as `error.Cancelled`. One already ended or
/// unknown: nothing.
pub fn cancel(si: *SignIn, net: *Net, id: u32) void {
    for (si.flows.items) |job| if (job.id == id) si.end(net, job, error.Cancelled);
}

/// Ends sign-in `id` with `BrowserFailed`: its URL couldn't be sent to
/// the portal.
pub fn browserFailed(si: *SignIn, net: *Net, id: u32) void {
    for (si.flows.items) |job| if (job.id == id) si.end(net, job, error.BrowserFailed);
}

/// Ends `job` with `err` from the frame thread: at once, or (loopback)
/// through its watchdog. Already ended: nothing, but a cancel wins over
/// a loopback answer not yet taken.
fn end(si: *SignIn, net: *Net, job: *Job, err: Error) void {
    const io = si.io.?;
    si.mutex.lockUncancelable(io);
    defer si.mutex.unlock(io);
    if (job.kind == .loopback) {
        if (job.cut == null or err == error.Cancelled) job.cut = err;
        if (job.ended and err == error.Cancelled) job.outcome = err; // answered, not taken
        job.stop.set(io);
        return;
    }
    if (job.ended) {
        if (err == error.Cancelled) job.outcome = err;
        return;
    }
    job.ended = true;
    job.outcome = err;
    si.orphan(net, job);
}

/// Lets go of `job`'s own request, if one is out: an answer already
/// come dropped now, else cancelled and its answer dropped when it
/// comes (`poll`).
fn orphan(si: *SignIn, net: *Net, job: *Job) void {
    const f = job.fetch_id orelse return;
    job.fetch_id = null;
    if (net.dropOwn(f)) return;
    net.cancel(f);
    for (&si.orphans) |*o| if (o.* == 0) {
        o.* = f;
        break;
    } else log.info("sign-in {d}: its request's answer is kept until the app ends", .{job.id});
}

/// Ends `job` with what came (frame thread; not loopback).
fn finishWith(si: *SignIn, job: *Job, outcome: Error!void, token: ?[]u8) void {
    const io = si.io.?;
    si.mutex.lockUncancelable(io);
    defer si.mutex.unlock(io);
    job.ended = true;
    job.outcome = outcome;
    job.token = token;
    if (outcome) |_| {} else |e| log.info("sign-in {d} ended: {t}", .{ job.id, e });
}

/// Takes a URI from another launch (`Frame.activations`) when it is a
/// scheme sign-in's redirect (its scheme, case aside, and path): true,
/// and the app never sees it. Its `state` pending: the sign-in ends with
/// its code or error; any other (a replay, a forgery): dropped, logged
/// by id. A redirect of a sign-in that ended is taken and dropped too.
pub fn claim(si: *SignIn, uri: []const u8) bool {
    const base_end = std.mem.indexOfAny(u8, uri, "?#") orelse uri.len;
    const base = uri[0..base_end];
    var ours = false;
    for (si.flows.items) |job| {
        if (job.kind == .scheme and sameRedirect(job.path, base)) ours = true;
    }
    if (!ours) {
        for (si.ended_redirects) |r| if (r) |x| if (sameRedirect(x, base)) return true;
        return false;
    }
    var query = if (base_end < uri.len and uri[base_end] == '?') uri[base_end + 1 ..] else "";
    if (std.mem.indexOfScalar(u8, query, '#')) |h| query = query[0..h];
    var buf: [oauth.max_query]u8 = undefined;
    const cb = oauth.Callback.parse(query, &buf) catch {
        log.info("a sign-in redirect that can't be read, dropped", .{});
        return true;
    };
    // Several sign-ins may share a redirect: the one whose state it is.
    for (si.flows.items) |job| {
        if (job.kind != .scheme or !sameRedirect(job.path, base) or si.isEnded(job) or !stateIs(job, cb.state)) continue;
        if (cb.@"error") |e| {
            si.finishWith(job, errorOf(e), null);
        } else if (cb.code) |c| {
            const copy = si.gpa.dupe(u8, c) catch {
                si.finishWith(job, error.OutOfMemory, null);
                return true;
            };
            job.code = copy;
            si.finishWith(job, {}, null);
        } else log.info("sign-in {d}: a redirect with neither a code nor an error, dropped", .{job.id});
        return true;
    }
    log.info("a sign-in redirect that isn't a pending sign-in's answer, dropped", .{});
    return true;
}

/// Whether two scheme redirects are one: the scheme case aside, the
/// rest exactly.
fn sameRedirect(a: []const u8, b: []const u8) bool {
    const ca = std.mem.indexOfScalar(u8, a, ':') orelse return false;
    const cb = std.mem.indexOfScalar(u8, b, ':') orelse return false;
    return std.ascii.eqlIgnoreCase(a[0..ca], b[0..cb]) and std.mem.eql(u8, a[ca..], b[cb..]);
}

/// Whether `state` is `job`'s, compared in constant time.
fn stateIs(job: *const Job, state: ?[]const u8) bool {
    const s = state orelse return false;
    if (s.len != oauth.key_len) return false;
    return std.crypto.timing_safe.eql([oauth.key_len]u8, s[0..oauth.key_len].*, job.state);
}

/// An OAuth error code as zui's error.
fn errorOf(code: []const u8) Error {
    return if (std.mem.eql(u8, code, "access_denied")) error.Denied else error.Refused;
}

/// Takes the portal's answer to a sign-in's browser open: true when it
/// is one (the app never sees it); a failed or cancelled open ends that
/// sign-in with `BrowserFailed`. One of a sign-in already taken is
/// still taken, and dropped.
pub fn openAnswered(si: *SignIn, net: *Net, open_id: u32, opened: bool) bool {
    for (si.flows.items) |job| if (job.open_id == open_id) {
        job.open_id = null;
        if (!opened) si.end(net, job, error.BrowserFailed);
        return true;
    };
    for (&si.ended_opens) |*o| if (o.* == open_id) {
        o.* = null;
        return true;
    };
    return false;
}

/// Checks deadlines at `now_ms` and moves device flows on (their
/// answers taken from `net`, their next poll sent). Returns when to
/// call again, if anything waits.
pub fn poll(si: *SignIn, net: *Net, now_ms: i64) error{OutOfMemory}!?i64 {
    var wipe: Wipe = .{ .child = si.gpa };
    var tmp: std.heap.ArenaAllocator = .init(wipe.allocator());
    defer tmp.deinit();
    for (&si.orphans) |*o| if (o.* != 0) {
        if (net.dropOwn(o.*)) o.* = 0;
    };
    for (si.flows.items) |job| {
        if (si.isEnded(job)) continue;
        // The deadline first: an answer that came after it (taken by a
        // late frame) doesn't count.
        if (now_ms >= job.deadline_ms) {
            const expired = job.kind == .device and job.device != null and now_ms >= job.device_expires_ms;
            si.end(net, job, if (expired) error.Expired else error.Timeout);
            continue;
        }
        if (job.kind == .device) si.moveDevice(net, job, now_ms, tmp.allocator()) catch |e| {
            // Out of memory taking or reading its answer: the answer
            // left in `net` is dropped with the sign-in.
            si.finishWith(job, e, null);
            si.orphan(net, job);
        };
    }
    return si.due();
}

/// When `poll` next has something to do, if anything waits; nothing
/// else done. `Ui.run` asks again after its frames, which may have
/// started sign-ins.
pub fn due(si: *SignIn) ?i64 {
    var next: ?i64 = null;
    for (si.flows.items) |job| {
        if (si.isEnded(job)) continue;
        var at = job.deadline_ms;
        if (job.kind == .device and job.device != null and job.fetch_id == null) at = @min(at, job.next_poll_ms);
        next = @min(next orelse at, at);
    }
    return next;
}

fn isEnded(si: *SignIn, job: *Job) bool {
    const io = si.io.?;
    si.mutex.lockUncancelable(io);
    defer si.mutex.unlock(io);
    return job.ended or job.cut != null;
}

/// A device flow's step: its answer taken, or its next poll sent.
fn moveDevice(si: *SignIn, net: *Net, job: *Job, now_ms: i64, tmp: std.mem.Allocator) error{OutOfMemory}!void {
    if (job.fetch_id) |f| {
        const got = (try net.takeOwn(f, tmp)) orelse return;
        job.fetch_id = null;
        const r = got.result catch |e| return si.finishWith(job, e, null);
        if (job.device == null) {
            // The device authorization endpoint's answer.
            if (!r.ok()) return si.finishWith(job, tokenError(tmp, r.body), null);
            const d = oauth.parseDevice(job.arena.allocator(), r.body) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadResponse => return si.finishWith(job, error.BadResponse, null),
            };
            job.device = d;
            job.interval_ms = @as(i64, d.interval) * 1000;
            job.next_poll_ms = now_ms + job.interval_ms;
            job.device_expires_ms = now_ms + @as(i64, d.expires_in) * 1000;
            // From now on the code's own life, not `timeout_ms` (RFC 8628 §3.5).
            job.deadline_ms = job.device_expires_ms;
            si.device_changed = true;
            return;
        }
        const answer = oauth.parseToken(tmp, r.body) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadResponse => return si.finishWith(job, error.BadResponse, null),
        };
        switch (answer) {
            .token => {
                // A token only in a 2xx (RFC 6749 §5.1); errors in any.
                if (!r.ok()) return si.finishWith(job, error.BadResponse, null);
                const body = try si.gpa.dupe(u8, r.body);
                si.finishWith(job, {}, body);
            },
            .@"error" => |e| {
                if (std.mem.eql(u8, e, "authorization_pending")) {
                    job.next_poll_ms = now_ms + job.interval_ms;
                } else if (std.mem.eql(u8, e, "slow_down")) {
                    job.interval_ms += 5000; // RFC 8628 §3.5
                    job.next_poll_ms = now_ms + job.interval_ms;
                } else if (std.mem.eql(u8, e, "expired_token")) {
                    si.finishWith(job, error.Expired, null);
                } else si.finishWith(job, errorOf(e), null);
            },
        }
        return;
    }
    const d = job.device orelse return;
    if (now_ms < job.next_poll_ms or now_ms >= job.deadline_ms) return;
    const body = try oauth.devicePollBody(tmp, d.device_code, job.client_id);
    job.fetch_id = net.fetchOwn(.{ .url = job.token_url, .method = .POST, .headers = &form_headers, .body = body, .limits = .{ .body_bytes = max_answer, .redirects = 0 } }, now_ms) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return si.finishWith(job, error.Network, null);
    };
}

/// A device endpoint's error answer as zui's error.
fn tokenError(tmp: std.mem.Allocator, body: []const u8) Error {
    const answer = oauth.parseToken(tmp, body) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadResponse => error.BadResponse,
    };
    return switch (answer) {
        .token => error.BadResponse,
        .@"error" => |e| errorOf(e),
    };
}

/// How many sign-ins ended and wait to be taken.
pub fn endedCount(si: *SignIn) usize {
    const io = si.io orelse return 0;
    si.mutex.lockUncancelable(io);
    defer si.mutex.unlock(io);
    var n: usize = 0;
    for (si.flows.items) |job| n += @intFromBool(job.ended);
    return n;
}

/// Whether sign-ins ended and wait to be taken.
pub fn answered(si: *SignIn) bool {
    return si.endedCount() > 0;
}

/// Whether a device code came since this last said so: a frame to show
/// it.
pub fn changed(si: *SignIn) bool {
    defer si.device_changed = false;
    return si.device_changed;
}

/// Whether sign-ins are in flight.
pub fn busy(si: *const SignIn) bool {
    return si.flows.items.len > 0;
}

/// The sign-ins that ended, oldest first, into `arena`; each once. On
/// out of memory none is taken.
pub fn take(si: *SignIn, arena: std.mem.Allocator) error{OutOfMemory}![]const SignedIn {
    const io = si.io orelse return &.{};
    si.mutex.lockUncancelable(io);
    defer si.mutex.unlock(io);
    var n: usize = 0;
    for (si.flows.items) |job| n += @intFromBool(job.ended);
    const out = try arena.alloc(SignedIn, n);
    var i: usize = 0;
    for (si.flows.items) |job| if (job.ended) {
        out[i] = .{ .id = job.id, .result = if (job.outcome) |_| switch (job.kind) {
            .device => .{ .token = try arena.dupe(u8, job.token.?) },
            .loopback, .scheme => .{ .code = .{
                .code = try arena.dupe(u8, job.code.?),
                .verifier = try arena.dupe(u8, &job.verifier),
                .redirect_uri = try arena.dupe(u8, job.redirect_uri),
            } },
        } else |e| e };
        i += 1;
    };
    var keep: usize = 0;
    for (si.flows.items) |job| {
        if (!job.ended) {
            si.flows.items[keep] = job;
            keep += 1;
            continue;
        }
        if (job.kind == .scheme) si.remember(job.path);
        if (job.open_id) |o| {
            si.ended_opens[si.ended_opens_next] = o;
            si.ended_opens_next = (si.ended_opens_next + 1) % max_redirects_kept;
        }
        job.destroy();
    }
    si.flows.shrinkRetainingCapacity(keep);
    return out;
}

/// Keeps an ended scheme redirect, so `claim` drops what comes for it.
fn remember(si: *SignIn, redirect: []const u8) void {
    const copy = si.gpa.dupe(u8, redirect) catch return; // then it reaches the app: harmless, its state is gone
    const slot = &si.ended_redirects[si.ended_next];
    if (slot.*) |old| si.gpa.free(old);
    slot.* = copy;
    si.ended_next = (si.ended_next + 1) % max_redirects_kept;
}

/// The sign-ins in flight, into `arena`.
pub fn pending(si: *SignIn, arena: std.mem.Allocator) error{OutOfMemory}![]const Pending {
    var out: std.ArrayList(Pending) = .empty;
    for (si.flows.items) |job| {
        if (si.isEnded(job)) continue;
        try out.append(arena, .{ .id = job.id, .flow = job.kind, .url = try arena.dupe(u8, job.url), .device = if (job.device) |d| .{
            .user_code = try arena.dupe(u8, d.user_code),
            .verification_uri = try arena.dupe(u8, d.verification_uri),
            .verification_uri_complete = if (d.verification_uri_complete) |u| try arena.dupe(u8, u) else null,
            .expires_ms = job.device_expires_ms,
        } else null });
    }
    return out.items;
}

/// The loopback watchdog: runs the listener until it answers or must
/// end (a cancel, the timeout, the browser failing, `deinit`), closes
/// it, and hands the outcome over.
fn watch(job: *Job) void {
    const si = job.si;
    const io = si.io.?;
    if (io.concurrent(serve, .{job})) |work_| {
        var work = work_;
        job.stop.waitUncancelable(io);
        work.cancel(io);
    } else |_| {
        log.info("sign-in {d}: no thread to listen on", .{job.id});
        job.served = error.Network;
    }
    job.server.?.deinit(io);
    job.server = null;
    {
        si.mutex.lockUncancelable(io);
        defer si.mutex.unlock(io);
        job.outcome = if (job.cut) |c| (if (c == error.Cancelled or job.served == null) c else job.served.?) else job.served orelse error.Cancelled;
        job.ended = true; // `take` may free it from here on
    }
    if (si.waker) |w| w.wake();
}

/// The listener: one connection at a time until the redirect came.
fn serve(job: *Job) void {
    const io = job.si.io.?;
    defer job.stop.set(io);
    // Each connection on a task of its own: one that sends nothing (a
    // browser's preconnect, a local process) holds only itself.
    var conns: Io.Group = .init;
    defer conns.cancel(io);
    while (true) {
        const stream = job.server.?.accept(io) catch |e| switch (e) {
            error.Canceled => return,
            else => {
                log.info("sign-in {d}: the listener failed ({t})", .{ job.id, e });
                listenerFailed(job);
                return;
            },
        };
        if (job.connections.fetchAdd(1, .acq_rel) >= max_connections) {
            _ = job.connections.fetchSub(1, .acq_rel);
            stream.close(io);
            continue;
        }
        conns.concurrent(io, connection, .{ job, stream }) catch {
            _ = job.connections.fetchSub(1, .acq_rel);
            stream.close(io);
        };
    }
}

/// The listener ended on an error: `Network`, unless a callback won
/// first. It takes `won` as a connection does, so `served` has one
/// writer, read by `watch` once the tasks are joined.
fn listenerFailed(job: *Job) void {
    if (job.won.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) job.served = error.Network;
}

/// One connection: its request answered; the redirect stops the
/// listener.
fn connection(job: *Job, stream_: Io.net.Stream) void {
    const io = job.si.io.?;
    var stream = stream_;
    defer _ = job.connections.fetchSub(1, .acq_rel);
    defer stream.close(io);
    const won = answerRequest(job, &stream) catch return;
    linger(io, &stream) catch return;
    if (won) job.stop.set(io);
}

/// How long a connection waits for the browser to close it once
/// answered (`linger`).
const linger_ms = 1000;

/// Lets the browser read the page before the connection goes: the end
/// of what was sent marked (a FIN: with no Content-Length it is what
/// ends the page), then what the browser still sends read and dropped
/// until it closes, at most `linger_ms`. Closed at once, a socket with
/// bytes unread resets the connection, and a reset can throw the page
/// away before the browser reads it (Apache's lingering close).
fn linger(io: Io, stream: *Io.net.Stream) error{Canceled}!void {
    stream.shutdown(io, .send) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    // Without a read deadline (`readSome`), a browser keeping the
    // connection open would hold the sign-in: on Windows the page is
    // ended by the FIN alone.
    if (builtin.os.tag == .windows) return;
    const deadline: Io.Timeout = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(linger_ms), .clock = .awake } }).toDeadline(io);
    var buf: [1024]u8 = undefined;
    while (true) {
        const got = readSome(io, stream, &buf, deadline) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return, // gone quiet, or gone
        };
        if (got == 0) return;
    }
}

/// Reads what has come on a stream, by `deadline`; 0 at its end. A
/// stream read (`net_read`), not `Socket.receiveTimeout`: that is a
/// datagram receive, which Windows refuses on a TCP stream.
fn readSome(io: Io, stream: *Io.net.Stream, buf: []u8, deadline: Io.Timeout) !usize {
    var data = [_][]u8{buf};
    if (builtin.os.tag == .windows) {
        // ponytail: Zig 0.17's Threaded Io has no socket read with a
        // timeout on Windows (ConcurrencyUnavailable), so there a read
        // waits without `deadline`: a quiet connection holds its slot
        // until it closes or the sign-in ends (the listener's group
        // cancels it). Use the deadline once std supports it.
        return (try (try io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } })).net_read).data_len;
    }
    const r = try (try io.operateTimeout(.{ .net_read = .{
        .socket_handle = stream.socket.handle,
        .data = &data,
    } }, deadline)).net_read;
    return r.data_len;
}

/// Reads one request and answers it; true when it was the redirect.
fn answerRequest(job: *Job, stream: *Io.net.Stream) error{Canceled}!bool {
    const io = job.si.io.?;
    var buf: [max_head]u8 = undefined;
    var n: usize = 0;
    const deadline: Io.Timeout = (Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(job.si.request_ms), .clock = .awake } }).toDeadline(io);
    const end_ = while (true) {
        if (std.mem.indexOf(u8, buf[0..n], "\r\n\r\n")) |e| break e;
        if (n == buf.len) {
            send(io, stream, .too_large);
            return false;
        }
        const got = readSome(io, stream, buf[n..], deadline) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return false, // gone quiet, or gone
        };
        if (got == 0) return false;
        n += got;
    };
    const line_end = std.mem.indexOf(u8, buf[0..end_], "\r\n") orelse end_;
    var parts = std.mem.splitScalar(u8, buf[0..line_end], ' ');
    const method = parts.next() orelse "";
    const target = parts.next() orelse "";
    if (!std.mem.eql(u8, method, "GET")) {
        send(io, stream, .method);
        return false;
    }
    const target_end = std.mem.indexOfScalar(u8, target, '#') orelse target.len;
    const q = std.mem.indexOfScalar(u8, target[0..target_end], '?') orelse target_end;
    if (!std.mem.eql(u8, target[0..q], job.path)) {
        send(io, stream, .not_found);
        return false;
    }
    var qbuf: [oauth.max_query]u8 = undefined;
    const cb = oauth.Callback.parse(if (q < target_end) target[q + 1 .. target_end] else "", &qbuf) catch {
        send(io, stream, .bad_request);
        return false;
    };
    if (!stateIs(job, cb.state)) {
        log.info("sign-in {d}: a request that isn't its answer, refused", .{job.id});
        send(io, stream, .bad_request);
        return false;
    }
    if (cb.code == null and cb.@"error" == null) {
        send(io, stream, .bad_request);
        return false;
    }
    if (job.won.swap(true, .acq_rel)) { // another connection had it
        send(io, stream, .bad_request);
        return false;
    }
    if (cb.@"error") |e| {
        const err = errorOf(e);
        job.served = err;
        send(io, stream, if (err == error.Denied) .cancelled else .failed);
        return true;
    }
    const c = cb.code.?;
    job.code = job.si.gpa.dupe(u8, c) catch {
        job.served = error.OutOfMemory;
        send(io, stream, .failed);
        return true;
    };
    job.served = {};
    send(io, stream, .signed_in);
    return true;
}

fn send(io: Io, stream: *Io.net.Stream, p: oauth.Page) void {
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(oauth.page(p)) catch return;
    w.interface.flush() catch {};
}

/// An allocator over `child` that zeroes what it lets go of: the arenas
/// that hold device codes, token bodies and the requests carrying them.
const Wipe = struct {
    child: std.mem.Allocator,

    fn allocator(w: *Wipe) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Wipe = @ptrCast(@alignCast(ctx));
        return w.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const w: *Wipe = @ptrCast(@alignCast(ctx));
        if (new_len < memory.len) std.crypto.secureZero(u8, memory[new_len..]);
        return w.child.rawResize(memory, a, new_len, ra);
    }
    /// Never moves: a move goes through `alloc`, a copy and `free`.
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const w: *Wipe = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, memory);
        w.child.rawFree(memory, a, ra);
    }
};

const testing = std.testing;
const TestServer = @import("test_server.zig");

const Case = struct {
    net: Net,
    si: SignIn,
    arena: std.heap.ArenaAllocator,

    fn init() Case {
        var c: Case = .{ .net = .init(testing.allocator), .si = .init(testing.allocator), .arena = .init(testing.allocator) };
        c.net.io = testing.io;
        c.si.io = testing.io;
        return c;
    }

    fn deinit(c: *Case) void {
        c.si.deinit();
        c.net.deinit();
        c.arena.deinit();
    }

    /// The sign-ins that ended, waiting (real time, at most 5 s).
    fn wait(c: *Case, n: usize) ![]const SignedIn {
        for (0..5000) |_| {
            if (c.si.endedCount() >= n) return c.si.take(c.arena.allocator());
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimedOut;
    }
};

/// A URL's query parameter, undecoded.
fn queryParam(url: []const u8, name: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, url, '?') orelse return null;
    var it = std.mem.splitScalar(u8, url[q + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], name)) return pair[eq + 1 ..];
    }
    return null;
}

/// The port of a loopback redirect in an authorization URL.
fn portOf(url: []const u8) !u16 {
    const r = queryParam(url, "redirect_uri").?; // http%3A%2F%2F127.0.0.1%3A<port>%2F...
    const at = std.mem.indexOf(u8, r, "127.0.0.1%3A").? + "127.0.0.1%3A".len;
    const end_at = std.mem.indexOfPos(u8, r, at, "%2F") orelse r.len;
    return std.fmt.parseInt(u16, r[at..end_at], 10);
}

/// The browser: connects to the listener, sends `request`, returns the
/// response (in `buf`).
fn browse(port: u16, request: []const u8, buf: []u8) ![]const u8 {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(testing.io, &wbuf);
    try w.interface.writeAll(request);
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(testing.io, &rbuf);
    const n = try r.interface.readSliceShort(buf);
    return buf[0..n];
}

fn getRequest(buf: []u8, path_and_query: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{path_and_query}) catch unreachable;
}

const loopback_opts: Options = .{ .url = "https://example.org/authorize", .client_id = "c", .scope = "read", .flow = .{ .loopback = "/cb" } };

test "loopback: the right state on the right path gives the code, its verifier and the redirect; then it's closed" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const id = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    const url = try c.arena.allocator().dupe(u8, c.si.urlOf(id)); // the sign-in's, freed once taken
    try testing.expect(std.mem.startsWith(u8, url, "https://example.org/authorize?response_type=code&client_id=c&redirect_uri=http%3A%2F%2F127.0.0.1%3A"));
    const port = try portOf(url);
    const state = queryParam(url, "state").?;
    var req: [512]u8 = undefined;
    var resp: [4096]u8 = undefined;
    const page = try browse(port, getRequest(&req, try std.fmt.bufPrint(resp[2048..], "/cb?code=the-code&state={s}", .{state})), resp[0..2048]);
    try testing.expect(std.mem.startsWith(u8, page, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.indexOf(u8, page, "Signed in") != null);
    const got = try c.wait(1);
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(id, got[0].id);
    const code = (try got[0].result).code;
    try testing.expectEqualStrings("the-code", code.code);
    try testing.expectEqualStrings(queryParam(url, "code_challenge").?, &oauth.challenge(code.verifier));
    var expect_buf: [64]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expect_buf, "http://127.0.0.1:{d}/cb", .{port}), code.redirect_uri);
    // One request, then closed.
    try testing.expectError(error.ConnectionRefused, browse(port, getRequest(&req, "/cb"), &resp));
    try testing.expectEqual(0, (try c.si.take(c.arena.allocator())).len); // once
    try testing.expect(!c.si.busy());
}

test "loopback: a wrong state, a wrong path, a POST and a huge head are refused, and it keeps waiting" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const id = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    const url = try c.arena.allocator().dupe(u8, c.si.urlOf(id));
    const port = try portOf(url);
    var req: [512]u8 = undefined;
    var resp: [2048]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, try browse(port, getRequest(&req, "/cb?code=x&state=forged"), &resp), "HTTP/1.1 400 "));
    try testing.expect(std.mem.startsWith(u8, try browse(port, getRequest(&req, "/cb?code=x"), &resp), "HTTP/1.1 400 "));
    try testing.expect(std.mem.startsWith(u8, try browse(port, getRequest(&req, "/other?code=x"), &resp), "HTTP/1.1 404 "));
    try testing.expect(std.mem.startsWith(u8, try browse(port, "POST /cb HTTP/1.1\r\nContent-Length: 0\r\n\r\n", &resp), "HTTP/1.1 405 "));
    var huge: [max_head]u8 = @splat('a'); // all of it read: a close with bytes unread would reset the connection
    @memcpy(huge[0..21], "GET /cb HTTP/1.1\r\nX: ");
    try testing.expect(std.mem.startsWith(u8, try browse(port, &huge, &resp), "HTTP/1.1 431 "));
    try testing.expectEqual(0, c.si.endedCount());
    // The browser, at last.
    var q: [128]u8 = undefined;
    _ = try browse(port, getRequest(&req, try std.fmt.bufPrint(&q, "/cb?state={s}&code=ok", .{queryParam(url, "state").?})), &resp);
    try testing.expectEqualStrings("ok", (try (try c.wait(1))[0].result).code.code);
}

test "loopback: the page is read to its end, with bytes the listener left unread too" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const id = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    const port = try portOf(c.si.urlOf(id));
    var resp: [2048]u8 = undefined;
    // A body the listener never reads: closed with it unread, the
    // connection is reset and the page can be lost on its way.
    const head = "GET /other HTTP/1.1\r\nContent-Length: 16384\r\n\r\n";
    var req: [head.len + 16384]u8 = @splat('a');
    @memcpy(req[0..head.len], head);
    const page = try browse(port, &req, &resp);
    try testing.expectEqualStrings(oauth.page(.not_found), page);
}

test "loopback: access_denied is Denied, another error Refused" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    var req: [512]u8 = undefined;
    var resp: [2048]u8 = undefined;
    var q: [128]u8 = undefined;
    const a = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    const page = try browse(try portOf(c.si.urlOf(a)), getRequest(&req, try std.fmt.bufPrint(&q, "/cb?error=access_denied&state={s}", .{queryParam(c.si.urlOf(a), "state").?})), &resp);
    try testing.expect(std.mem.indexOf(u8, page, "cancelled") != null);
    try testing.expectError(error.Denied, (try c.wait(1))[0].result);
    const b = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    _ = try browse(try portOf(c.si.urlOf(b)), getRequest(&req, try std.fmt.bufPrint(&q, "/cb?error=invalid_scope&state={s}", .{queryParam(c.si.urlOf(b), "state").?})), &resp);
    try testing.expectError(error.Refused, (try c.wait(1))[0].result);
}

test "loopback: a client that sends nothing doesn't hold the listener" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    c.si.request_ms = 100;
    const id = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    const url = try c.arena.allocator().dupe(u8, c.si.urlOf(id));
    const port = try portOf(url);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var silent = try address.connect(testing.io, .{ .mode = .stream });
    defer silent.close(testing.io);
    // The silent one is dropped after `request_ms`; the browser's comes next.
    var req: [512]u8 = undefined;
    var resp: [2048]u8 = undefined;
    var q: [128]u8 = undefined;
    _ = try browse(port, getRequest(&req, try std.fmt.bufPrint(&q, "/cb?state={s}&code=ok", .{queryParam(url, "state").?})), &resp);
    try testing.expectEqualStrings("ok", (try (try c.wait(1))[0].result).code.code);
}

test "loopback: the timeout on the frame clock, cancel, and deinit with one waiting" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const a = try c.si.start(&c.net, &.{}, .{ .url = loopback_opts.url, .client_id = "c", .timeout_ms = 1000 }, 0);
    const port = try portOf(c.si.urlOf(a));
    try testing.expectEqual(1000, (try c.si.poll(&c.net, 10)).?);
    _ = try c.si.poll(&c.net, 1000);
    try testing.expectError(error.Timeout, (try c.wait(1))[0].result);
    var resp: [256]u8 = undefined;
    var req: [512]u8 = undefined;
    try testing.expectError(error.ConnectionRefused, browse(port, getRequest(&req, "/"), &resp));
    const b = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    c.si.cancel(&c.net, b);
    try testing.expectError(error.Cancelled, (try c.wait(1))[0].result);
    _ = try c.si.start(&c.net, &.{}, loopback_opts, 0); // left waiting: deinit ends it
}

test "refused at start: endpoints, options, undeclared schemes, too many" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    try testing.expectError(error.InvalidUrl, c.si.start(&c.net, &.{}, .{ .url = "http://example.org/a", .client_id = "c" }, 0));
    try testing.expectError(error.InvalidOptions, c.si.start(&c.net, &.{}, .{ .url = loopback_opts.url, .client_id = "" }, 0));
    try testing.expectError(error.InvalidOptions, c.si.start(&c.net, &.{}, .{ .url = loopback_opts.url, .client_id = "c", .flow = .{ .loopback = "cb" } }, 0));
    try testing.expectError(error.InvalidOptions, c.si.start(&c.net, &.{}, .{ .url = loopback_opts.url, .client_id = "c", .flow = .{ .loopback = "/a b" } }, 0));
    try testing.expectError(error.UndeclaredScheme, c.si.start(&c.net, &.{"com.example.App"}, .{ .url = loopback_opts.url, .client_id = "c", .flow = .{ .scheme = "org.other.App:/cb" } }, 0));
    try testing.expectError(error.InvalidOptions, c.si.start(&c.net, &.{"com.example.App"}, .{ .url = loopback_opts.url, .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb?x=1" } }, 0));
    for (0..max_sign_ins) |_| _ = try c.si.start(&c.net, &.{"com.example.App"}, .{ .url = loopback_opts.url, .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb" } }, 0);
    try testing.expectError(error.TooMany, c.si.start(&c.net, &.{}, loopback_opts, 0));
}

test "scheme: the redirect with the pending state is claimed; others are left, forgeries and replays dropped" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const schemes: []const []const u8 = &.{"com.example.App"};
    const id = try c.si.start(&c.net, schemes, .{ .url = loopback_opts.url, .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb" } }, 0);
    const url = try c.arena.allocator().dupe(u8, c.si.urlOf(id));
    try testing.expectEqualStrings("com.example.App%3A%2Fcb", queryParam(url, "redirect_uri").?);
    const state = queryParam(url, "state").?;
    var buf: [256]u8 = undefined;
    try testing.expect(!c.si.claim("com.example.app:/other?code=x")); // another path: the app's
    try testing.expect(!c.si.claim("org.other.app:/cb?code=x"));
    try testing.expect(c.si.claim("com.example.app:/cb?code=x&state=forged")); // taken, dropped
    try testing.expect(c.si.claim("com.example.app:/cb?code=x&state=a&state=b"));
    try testing.expectEqual(0, c.si.endedCount());
    try testing.expect(c.si.claim(try std.fmt.bufPrint(&buf, "com.example.app:/cb?code=the%20code&state={s}", .{state})));
    const got = try c.si.take(c.arena.allocator());
    try testing.expectEqual(1, got.len);
    const code = (try got[0].result).code;
    try testing.expectEqualStrings("the code", code.code);
    try testing.expectEqualStrings("com.example.App:/cb", code.redirect_uri);
    // A replay after it ended: taken and dropped, never the app's.
    try testing.expect(c.si.claim(try std.fmt.bufPrint(&buf, "com.example.app:/cb?code=again&state={s}", .{state})));
    try testing.expectEqual(0, c.si.endedCount());
}

test "the browser open failing ends the sign-in; its answer isn't the app's" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const id = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    c.si.setOpen(id, 7);
    try testing.expect(!c.si.openAnswered(&c.net, 8, false));
    try testing.expect(c.si.openAnswered(&c.net, 7, true)); // opened: still pending
    try testing.expectEqual(0, c.si.endedCount());
    const b = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    c.si.setOpen(b, 9);
    try testing.expect(c.si.openAnswered(&c.net, 9, false));
    try testing.expectError(error.BrowserFailed, (try c.wait(1))[0].result);
}

/// A device flow against `server` (both endpoints).
const Device = struct {
    c: Case,
    server: TestServer,
    id: u32 = 0,

    fn start(d: *Device) !void {
        var a: [64]u8 = undefined;
        var t: [64]u8 = undefined;
        d.id = try d.c.si.start(&d.c.net, &.{}, .{ .url = d.server.url(&a, "/device"), .client_id = "c", .scope = "repo", .flow = .{ .device = .{ .token_url = d.server.url(&t, "/token") } } }, 0);
    }

    /// Answers the next request with a JSON `body` (`status`); returns
    /// its head and body in `out`.
    fn answer(d: *Device, status: []const u8, body: []const u8, out: []u8) ![]const u8 {
        const conn = try d.server.accept();
        defer TestServer.done(conn);
        const head = try conn.readRequest();
        const n = @min(out.len, head.len);
        @memcpy(out[0..n], head[0..n]);
        var resp: [1024]u8 = undefined;
        try conn.send(try std.fmt.bufPrint(&resp, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ status, body.len, body }));
        return out[0..n];
    }

    /// Polls until the own answer is taken (real time) at `now_ms`.
    fn settle(d: *Device, now_ms: i64) !void {
        for (0..5000) |_| {
            _ = try d.c.si.poll(&d.c.net, now_ms);
            for (d.c.si.flows.items) |fl| if (fl.fetch_id == null) return;
            if (d.c.si.flows.items.len == 0) return;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TestTimedOut;
    }
};

const device_answer = "{\"device_code\":\"dc\",\"user_code\":\"WDJB-MJHT\",\"verification_uri\":\"https://example.org/device\",\"expires_in\":900,\"interval\":5}";

test "device: the code shown, pending at the interval, slow_down adds 5 s, then the token's body" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
    defer d.server.stop();
    defer d.c.deinit();
    try d.start();
    var head: [1024]u8 = undefined;
    const h = try d.answer("200 OK", device_answer, &head);
    try testing.expect(std.mem.startsWith(u8, h, "POST /device "));
    try testing.expectEqualStrings("application/json", TestServer.headerOf(h, "accept").?);
    try d.settle(0);
    try testing.expect(d.c.si.changed());
    const p = try d.c.si.pending(d.c.arena.allocator());
    try testing.expectEqualStrings("WDJB-MJHT", p[0].device.?.user_code);
    try testing.expectEqual(900_000, p[0].device.?.expires_ms);
    // Nothing before the interval; the poll at it.
    try testing.expectEqual(5000, (try d.c.si.poll(&d.c.net, 4999)).?);
    _ = try d.c.si.poll(&d.c.net, 5000);
    _ = try d.answer("400 Bad Request", "{\"error\":\"authorization_pending\"}", &head);
    try d.settle(5000);
    try testing.expectEqual(10_000, (try d.c.si.poll(&d.c.net, 5001)).?);
    _ = try d.c.si.poll(&d.c.net, 10_000);
    _ = try d.answer("200 OK", "{\"error\":\"slow_down\"}", &head);
    try d.settle(10_000);
    try testing.expectEqual(20_000, (try d.c.si.poll(&d.c.net, 10_001)).?); // 10 s now
    _ = try d.c.si.poll(&d.c.net, 20_000);
    const tok = "{\"access_token\":\"gho_x\",\"token_type\":\"bearer\"}";
    _ = try d.answer("200 OK", tok, &head);
    try d.settle(20_000);
    const got = try d.c.si.take(d.c.arena.allocator());
    try testing.expectEqualStrings(tok, (try got[0].result).token);
    try testing.expectEqual(0, (try d.c.net.take(d.c.arena.allocator())).len); // never the app's
}

test "device: expired_token, access_denied, a body that isn't JSON, and the code's expiry" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const Want = struct { status: []const u8, body: []const u8, err: Error };
    for ([_]Want{
        .{ .status = "400 Bad Request", .body = "{\"error\":\"expired_token\"}", .err = error.Expired },
        .{ .status = "400 Bad Request", .body = "{\"error\":\"access_denied\"}", .err = error.Denied },
        .{ .status = "400 Bad Request", .body = "{\"error\":\"invalid_client\"}", .err = error.Refused },
        .{ .status = "500 Oops", .body = "<html>", .err = error.BadResponse },
    }) |w| {
        var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
        defer d.server.stop();
        defer d.c.deinit();
        try d.start();
        var head: [1024]u8 = undefined;
        _ = try d.answer("200 OK", device_answer, &head);
        try d.settle(0);
        _ = try d.c.si.poll(&d.c.net, 5000);
        const h = try d.answer(w.status, w.body, &head);
        try testing.expect(std.mem.indexOf(u8, h, "POST /token ") != null);
        try d.settle(5000);
        try testing.expectError(w.err, (try d.c.si.take(d.c.arena.allocator()))[0].result);
    }
    // No answer before the code expires.
    var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
    defer d.server.stop();
    defer d.c.deinit();
    try d.start();
    var head: [1024]u8 = undefined;
    _ = try d.answer("200 OK", "{\"device_code\":\"dc\",\"user_code\":\"U\",\"verification_uri\":\"https://example.org/d\",\"expires_in\":3}", &head);
    try d.settle(0);
    _ = try d.c.si.poll(&d.c.net, 3000);
    try testing.expectError(error.Expired, (try d.c.si.take(d.c.arena.allocator()))[0].result);
}

fn startAll(gpa: std.mem.Allocator) !void {
    var net: Net = .init(gpa);
    net.io = testing.io;
    defer net.deinit();
    var si: SignIn = .init(gpa);
    si.io = testing.io;
    defer si.deinit();
    _ = try si.start(&net, &.{"com.example.App"}, .{ .url = "https://example.org/a", .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb" } }, 0);
    _ = try si.start(&net, &.{}, loopback_opts, 0);
}

test "out of memory starting one leaks nothing, no listener left" {
    if (builtin.single_threaded) return error.SkipZigTest;
    try testing.checkAllAllocationFailures(testing.allocator, startAll, .{});
}

test "two sign-ins ending in one turn are both taken, each once" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const schemes: []const []const u8 = &.{"com.example.App"};
    var ids: [2]u32 = undefined;
    var uris: [2][128]u8 = undefined;
    var lens: [2]usize = undefined;
    for (&ids, 0..) |*id, i| {
        const path = if (i == 0) "com.example.App:/a" else "com.example.App:/b";
        id.* = try c.si.start(&c.net, schemes, .{ .url = "https://example.org/a", .client_id = "c", .flow = .{ .scheme = path } }, 0);
        const u = try std.fmt.bufPrint(&uris[i], "{s}?code={d}&state={s}", .{ path, i, queryParam(c.si.urlOf(id.*), "state").? });
        lens[i] = u.len;
    }
    for (0..2) |i| try testing.expect(c.si.claim(uris[i][0..lens[i]]));
    const got = try c.si.take(c.arena.allocator());
    try testing.expectEqual(2, got.len);
    try testing.expectEqual(ids[0], got[0].id);
    try testing.expectEqualStrings("1", (try got[1].result).code.code);
    try testing.expectEqual(0, (try c.si.take(c.arena.allocator())).len);
}

test "review: two scheme sign-ins on one redirect: the callback ends the one whose state it carries" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const schemes: []const []const u8 = &.{"com.example.App"};
    const opts: Options = .{ .url = "https://example.org/a", .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb" } };
    _ = try c.si.start(&c.net, schemes, opts, 0);
    const b = try c.si.start(&c.net, schemes, opts, 0);
    var buf: [256]u8 = undefined;
    try testing.expect(c.si.claim(try std.fmt.bufPrint(&buf, "com.example.app:/cb?code=x&state={s}", .{queryParam(c.si.urlOf(b), "state").?})));
    const got = try c.si.take(c.arena.allocator());
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(b, got[0].id);
}

test "review: a device sign-in lives as long as its code, not the 5 minute default" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
    defer d.server.stop();
    defer d.c.deinit();
    try d.start();
    var head: [1024]u8 = undefined;
    _ = try d.answer("200 OK", device_answer, &head); // expires_in 900
    try d.settle(0);
    for (0..70) |i| { // every 5 s up to 350 s: pending each time
        const at: i64 = @intCast((i + 1) * 5000);
        _ = try d.c.si.poll(&d.c.net, at);
        try testing.expectEqual(0, d.c.si.endedCount()); // else no request comes
        _ = try d.answer("400 Bad Request", "{\"error\":\"authorization_pending\"}", &head);
        try d.settle(at);
    }
    try testing.expectEqual(0, d.c.si.endedCount());
}

test "review: the device endpoint's error, a token in a 500, a cancel while a poll is out" {
    if (builtin.single_threaded) return error.SkipZigTest;
    {
        var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
        defer d.server.stop();
        defer d.c.deinit();
        try d.start();
        var head: [1024]u8 = undefined;
        _ = try d.answer("400 Bad Request", "{\"error\":\"invalid_client\"}", &head);
        try d.settle(0);
        try testing.expectError(error.Refused, (try d.c.si.take(d.c.arena.allocator()))[0].result);
    }
    {
        var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
        defer d.server.stop();
        defer d.c.deinit();
        try d.start();
        var head: [1024]u8 = undefined;
        _ = try d.answer("200 OK", device_answer, &head);
        try d.settle(0);
        _ = try d.c.si.poll(&d.c.net, 5000);
        _ = try d.answer("500 Oops", "{\"access_token\":\"t\"}", &head);
        try d.settle(5000);
        try testing.expectError(error.BadResponse, (try d.c.si.take(d.c.arena.allocator()))[0].result);
    }
    {
        var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
        defer d.server.stop();
        defer d.c.deinit();
        try d.start();
        var head: [1024]u8 = undefined;
        _ = try d.answer("200 OK", device_answer, &head);
        try d.settle(0);
        _ = try d.c.si.poll(&d.c.net, 5000); // a poll out
        d.c.si.cancel(&d.c.net, d.id);
        try testing.expectError(error.Cancelled, (try d.c.si.take(d.c.arena.allocator()))[0].result);
        // Its answer is drained, never the app's.
        for (0..5000) |_| {
            _ = try d.c.si.poll(&d.c.net, 5001);
            if (!d.c.net.busy() and d.c.si.orphans[0] == 0) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        try testing.expectEqual(0, d.c.si.orphans[0]);
        try testing.expectEqual(0, (try d.c.net.take(d.c.arena.allocator())).len);
    }
}

test "review: loopback: an idle connection opened first doesn't hold the browser's; an empty code is refused; a cancel wins over a code not taken" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    c.si.request_ms = 3000; // the idle one would hold the listener that long
    const id = try c.si.start(&c.net, &.{}, loopback_opts, 0);
    const url = try c.arena.allocator().dupe(u8, c.si.urlOf(id));
    const port = try portOf(url);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var idle = try address.connect(testing.io, .{ .mode = .stream });
    defer idle.close(testing.io);
    try testing.io.sleep(.fromMilliseconds(20), .awake); // accepted first
    var req: [512]u8 = undefined;
    var resp: [2048]u8 = undefined;
    var q: [128]u8 = undefined;
    const state = queryParam(url, "state").?;
    const before = Io.Clock.awake.now(testing.io);
    try testing.expect(std.mem.startsWith(u8, try browse(port, getRequest(&req, try std.fmt.bufPrint(&q, "/cb?state={s}&code=", .{state})), &resp), "HTTP/1.1 400 "));
    try testing.expect(Io.Clock.awake.now(testing.io).toMilliseconds() - before.toMilliseconds() < 1000);
    _ = try browse(port, getRequest(&req, try std.fmt.bufPrint(&q, "/cb?state={s}&code=ok#frag", .{state})), &resp);
    for (0..5000) |_| {
        if (c.si.endedCount() == 1) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    c.si.cancel(&c.net, id);
    try testing.expectError(error.Cancelled, (try c.wait(1))[0].result);
}

fn takeAll(gpa: std.mem.Allocator, si: *SignIn) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try si.take(arena.allocator());
}

test "review: take out of memory takes none" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const id = try c.si.start(&c.net, &.{"com.example.App"}, .{ .url = "https://example.org/a", .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb" } }, 0);
    var buf: [256]u8 = undefined;
    try testing.expect(c.si.claim(try std.fmt.bufPrint(&buf, "com.example.app:/cb?code=x&state={s}", .{queryParam(c.si.urlOf(id), "state").?})));
    var failing: std.testing.FailingAllocator = .init(c.arena.allocator(), .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, c.si.take(failing.allocator()));
    try testing.expectEqualStrings("x", (try (try c.si.take(c.arena.allocator()))[0].result).code.code);
}

/// Waits (real time) until `net` has no request in flight.
fn quiet(net: *Net) !void {
    for (0..5000) |_| {
        if (!net.busy()) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

test "review: an own answer that can't be copied for want of memory is dropped, not kept" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
    defer d.server.stop();
    defer d.c.deinit();
    try d.start();
    var head: [1024]u8 = undefined;
    _ = try d.answer("200 OK", device_answer, &head);
    try quiet(&d.c.net);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    d.c.si.gpa = failing.allocator();
    _ = try d.c.si.poll(&d.c.net, 0);
    d.c.si.gpa = testing.allocator;
    try testing.expectError(error.OutOfMemory, (try d.c.si.take(d.c.arena.allocator()))[0].result);
    _ = try d.c.si.poll(&d.c.net, 1);
    try testing.expectEqual(0, d.c.net.done.items.len);
}

test "review: an own answer that can't be copied is dropped at once, even with every orphan slot taken" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
    defer d.server.stop();
    defer d.c.deinit();
    try d.start();
    var head: [1024]u8 = undefined;
    _ = try d.answer("200 OK", device_answer, &head);
    try quiet(&d.c.net);
    d.c.si.orphans = @splat(std.math.maxInt(u32)); // all taken
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    d.c.si.gpa = failing.allocator();
    _ = try d.c.si.poll(&d.c.net, 0);
    d.c.si.gpa = testing.allocator;
    try testing.expectEqual(0, d.c.net.done.items.len);
    try testing.expectError(error.OutOfMemory, (try d.c.si.take(d.c.arena.allocator()))[0].result);
}

test "review: a device answer that came after the deadline doesn't count" {
    if (builtin.single_threaded) return error.SkipZigTest;
    {
        var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
        defer d.server.stop();
        defer d.c.deinit();
        try d.start(); // timeout_ms: 300 s
        var head: [1024]u8 = undefined;
        _ = try d.answer("200 OK", device_answer, &head);
        try quiet(&d.c.net);
        _ = try d.c.si.poll(&d.c.net, 300_000); // the frame comes late
        const got = try d.c.si.take(d.c.arena.allocator());
        try testing.expectEqual(1, got.len);
        try testing.expectError(error.Timeout, got[0].result);
    }
    {
        var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
        defer d.server.stop();
        defer d.c.deinit();
        try d.start();
        var head: [1024]u8 = undefined;
        _ = try d.answer("200 OK", "{\"device_code\":\"dc\",\"user_code\":\"U\",\"verification_uri\":\"https://example.org/d\",\"expires_in\":30,\"interval\":5}", &head);
        try d.settle(0);
        _ = try d.c.si.poll(&d.c.net, 5000);
        _ = try d.answer("200 OK", "{\"access_token\":\"t\"}", &head);
        try quiet(&d.c.net);
        _ = try d.c.si.poll(&d.c.net, 30_000); // the code expired before this frame
        const got = try d.c.si.take(d.c.arena.allocator());
        try testing.expectEqual(1, got.len);
        try testing.expectError(error.Expired, got[0].result);
    }
}

/// An allocator that notes whether a block it lets go of still holds
/// `text` (the debug `Allocator.free` fills blocks before `free` sees
/// them; an arena's go straight to `rawFree`).
const Watch = struct {
    child: std.mem.Allocator,
    text: []const u8,
    leaked: usize = 0,

    fn allocator(w: *Watch) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        return w.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        return w.child.rawResize(memory, a, new_len, ra);
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, memory, w.text) != null) w.leaked += 1;
        w.child.rawFree(memory, a, ra);
    }
};

test "review: the device code and the token are wiped before their memory goes" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const code = "dc-0123456789abcdef";
    for ([_][]const u8{ code, "gho_0123456789abcdef" }) |secret| {
        var d: Device = .{ .c = .init(), .server = try .start(testing.io) };
        defer d.server.stop();
        var w: Watch = .{ .child = testing.allocator, .text = secret };
        d.c.si.gpa = w.allocator();
        try d.start();
        var head: [1024]u8 = undefined;
        _ = try d.answer("200 OK", "{\"device_code\":\"" ++ code ++ "\",\"user_code\":\"U\",\"verification_uri\":\"https://example.org/d\",\"expires_in\":900,\"interval\":5}", &head);
        try d.settle(0);
        _ = try d.c.si.poll(&d.c.net, 5000);
        _ = try d.answer("200 OK", "{\"access_token\":\"gho_0123456789abcdef\"}", &head);
        try d.settle(5000);
        _ = try d.c.si.take(d.c.arena.allocator());
        d.c.deinit();
        try testing.expectEqual(0, w.leaked);
    }
}

test "review: a browser open's answer after the sign-in was cancelled and taken is still not the app's" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    const id = try c.si.start(&c.net, &.{"com.example.App"}, .{ .url = "https://example.org/a", .client_id = "c", .flow = .{ .scheme = "com.example.App:/cb" } }, 0);
    c.si.setOpen(id, 7);
    c.si.cancel(&c.net, id);
    try testing.expectError(error.Cancelled, (try c.si.take(c.arena.allocator()))[0].result);
    try testing.expect(c.si.openAnswered(&c.net, 7, true));
    try testing.expect(!c.si.openAnswered(&c.net, 7, true)); // once
}

test "review: loopback paths a browser would rewrite are refused" {
    for ([_][]const u8{ "/a/../cb", "/./cb", "/..", "/a/.", "/a/./b" }) |p| try testing.expect(!validPath(p));
    for ([_][]const u8{ "/cb", "/a.b/..c/...", "/" }) |p| try testing.expect(validPath(p));
}

test "review: a scheme redirect leaves room for the callback's query" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var c: Case = .init();
    defer c.deinit();
    var buf: [application.max_uri]u8 = undefined;
    const prefix = "com.example.App:/";
    @memcpy(buf[0..prefix.len], prefix);
    @memset(buf[prefix.len..], 'a');
    const opts = struct {
        fn of(r: []const u8) Options {
            return .{ .url = "https://example.org/a", .client_id = "c", .flow = .{ .scheme = r } };
        }
    }.of;
    try testing.expectError(error.InvalidOptions, c.si.start(&c.net, &.{"com.example.App"}, opts(buf[0 .. application.max_uri - 100]), 0));
    _ = try c.si.start(&c.net, &.{"com.example.App"}, opts(buf[0 .. application.max_uri - scheme_query_room]), 0);
}

test "review: a listener failing after a callback won keeps the callback's result" {
    var job: Job = .{ .si = undefined, .id = 1, .kind = .loopback, .state = undefined, .verifier = undefined, .arena = undefined, .deadline_ms = 0 };
    job.won.store(true, .release);
    job.served = {};
    listenerFailed(&job);
    try job.served.?;
    var none: Job = .{ .si = undefined, .id = 2, .kind = .loopback, .state = undefined, .verifier = undefined, .arena = undefined, .deadline_ms = 0 };
    listenerFailed(&none);
    try testing.expectError(error.Network, none.served.?);
    try testing.expect(none.won.load(.acquire)); // no connection wins after it
}
