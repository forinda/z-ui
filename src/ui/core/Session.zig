//! `zui.Session` (#836): a sign-in's whole life, for an app's screens to
//! read: signed out, restoring (from the keyring at start), signing in,
//! signed in (an access token, when it expires, the account), refreshing,
//! expired. On top of `Frame.signIn` (the browser and the redirect),
//! `Frame.fetch` (the token endpoint) and the desktop's keyring
//! (`Frame.storeSecret`, `lookUpSecret`, `deleteSecret`).
//!
//! The app keeps one, calls `update(f)` every frame of the window that
//! hears answers (the main one), and reads `status` and `accessToken()`
//! (`Frame.session` too, once `Ui.session` points at it). A token with a
//! refresh token is refreshed `Options.refresh_margin_s` before it expires
//! (`Frame.redrawAt`, on the wall clock: through a suspend); a refresh
//! the server refuses signs out (the keyring's copy deleted), one that
//! can't reach it leaves the session expired once the token's time is up,
//! tried again at the next `update` after `retry_s`.
//!
//! Tokens are kept in the keyring as a small JSON object, never logged,
//! and zeroed when let go. Without a keyring (no desktop, or none
//! running) the session lives in memory only: `keyring_failed` says so.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc6749 (§5.1 the token
//! response, §6 refreshing), https://www.rfc-editor.org/rfc/rfc8252

const Session = @This();
const std = @import("std");
const Ui = @import("Ui.zig");
const oauth = @import("../net/oauth.zig");
const secrets = @import("../platform/portal/secrets.zig");
const time = @import("../time/time.zig");
const log = std.log.scoped(.core);

// ponytail: one session per app, one account; no token revocation
// endpoint call on sign-out (the keyring's copy and memory are cleared),
// no ID token reading (the account is what the token response or the
// app says). Add them when an app needs them.

/// Where a session is.
pub const Status = enum {
    /// No token: show the sign-in.
    signed_out,
    /// Looking for one in the keyring (after `restore`).
    restoring,
    /// A sign-in under way (the browser, the device code, the exchange).
    signing_in,
    /// A token the app may use.
    signed_in,
    /// A refresh under way; the old token still good to use.
    refreshing,
    /// The token's time is up and no refresh worked yet (one may be on
    /// its way).
    expired,
};

/// How a session reaches its server and keeps its token.
pub const Options = struct {
    /// The token endpoint (code exchange and refresh): `https`, or
    /// `http` to this machine.
    token_url: []const u8,
    client_id: []const u8,
    /// The keyring entry: the app's id, and an account name of the
    /// app's (one per signed-in account).
    key: secrets.Key,
    /// How long before expiry a token is refreshed, in seconds.
    refresh_margin_s: i64 = 60,
    /// How long after a refresh that couldn't reach the server another
    /// is tried, in seconds.
    retry_s: i64 = 30,
};

/// The token in hand: owned, zeroed when let go.
pub const Token = struct {
    access: []u8,
    refresh: ?[]u8 = null,
    /// When it expires, seconds since 1970; null: the server didn't say.
    expires_s: ?i64 = null,
    /// The account, when the token response or the app named one.
    account: ?[]u8 = null,

    fn deinit(t: *Token, gpa: std.mem.Allocator) void {
        wipe(gpa, t.access);
        if (t.refresh) |r| wipe(gpa, r);
        if (t.account) |a| gpa.free(a);
        t.* = undefined;
    }
};

/// Longest token response or stored token read, in bytes.
pub const max_body = 64 * 1024;

gpa: std.mem.Allocator,
opts: Options,
status: Status = .signed_out,
token: ?Token = null,
/// The keyring couldn't take or give the token (none, locked, refused):
/// the session is in memory only.
keyring_failed: bool = false,
/// Why the last sign-in or refresh failed, for the app to say; null
/// after one that worked.
failure: ?Failure = null,
sign_in_id: ?u32 = null,
fetch_id: ?u32 = null,
fetch_kind: enum { exchange, refresh } = .exchange,
secret_id: ?u32 = null,
/// A keyring op that didn't go through, asked again at `owed_at_s`
/// (doubling from `retry_s` to an hour): the keyring holds the token in
/// hand, or nothing after a sign-out, never a stale one.
owed: enum { none, store, delete } = .none,
owed_at_s: i64 = 0,
owed_tries: u5 = 0,
/// A store owed in a delete's place failed: the next try deletes.
delete_next: bool = false,
/// A refresh's earliest next try after one that couldn't reach the
/// server, seconds since 1970.
retry_at_s: ?i64 = null,

/// Why a sign-in or refresh didn't give a token.
pub const Failure = enum {
    /// The browser, the user or the server said no (`SignIn.Error`).
    sign_in,
    /// The token endpoint refused (an OAuth `error`, a non-2xx).
    refused,
    /// The token endpoint couldn't be reached, or answered nonsense.
    unreachable_server,
};

pub fn init(gpa: std.mem.Allocator, opts: Options) Session {
    return .{ .gpa = gpa, .opts = opts };
}

pub fn deinit(s: *Session) void {
    s.drop();
    s.* = undefined;
}

/// The access token to send, while signed in (or refreshing with the old
/// one still good); null otherwise.
pub fn accessToken(s: *const Session) ?[]const u8 {
    const t = s.token orelse return null;
    return switch (s.status) {
        .signed_in, .refreshing => t.access,
        else => null,
    };
}

/// Looks for a token in the keyring (at start): `restoring` until the
/// answer, then signed in, expired (refreshed if it can be) or signed out.
pub fn restore(s: *Session, f: *Ui.Frame) void {
    // Not while a sign-out's delete is still owed: it would bring the
    // token back.
    if (s.status != .signed_out or s.owed != .none) return;
    s.secret_id = f.lookUpSecret(s.opts.key) catch {
        s.keyring_failed = true;
        return;
    };
    s.status = .restoring;
}

/// Starts a sign-in (`Frame.signIn`); the token comes from its grant.
pub fn signIn(s: *Session, f: *Ui.Frame, opts: Ui.SignInOptions) !void {
    s.dropFetch(f);
    if (s.sign_in_id) |id| f.cancelSignIn(id);
    s.sign_in_id = try f.signIn(opts);
    s.status = .signing_in;
    s.failure = null;
}

/// Takes a token the app got its own way (its own exchange): signed in,
/// kept in the keyring. `body` is a token response (RFC 6749 §5.1).
pub fn adopt(s: *Session, f: *Ui.Frame, body: []const u8) !void {
    s.dropFetch(f);
    // A sign-in still under way would replace this one: it's let go.
    if (s.sign_in_id) |id| f.cancelSignIn(id);
    s.sign_in_id = null;
    try s.take(f, body, false);
}

/// Whether a sign-out's delete of the keyring's copy hasn't gone through
/// yet (asked again meanwhile): tell the user the token may still be kept.
pub fn signOutIncomplete(s: *const Session) bool {
    return s.owed == .delete;
}

/// A token request on its way is nobody's now (a new identity coming).
fn dropFetch(s: *Session, f: *Ui.Frame) void {
    if (s.fetch_id) |id| f.cancel(id);
    // A refresh let go: the token as it was (`update` sees its expiry).
    if (s.status == .refreshing) s.status = .signed_in;
    s.fetch_id = null;
    s.retry_at_s = null;
}

/// Signs out: the token let go, the keyring's copy deleted.
pub fn signOut(s: *Session, f: *Ui.Frame) void {
    if (s.sign_in_id) |id| f.cancelSignIn(id);
    // Answers still on their way are nobody's now.
    s.sign_in_id = null;
    s.dropFetch(f);
    s.drop();
    s.status = .signed_out;
    s.forget(f);
}

/// Takes this frame's answers (sign-in, token endpoint, keyring) and
/// refreshes a token near its expiry. Every frame of the window that
/// hears answers.
pub fn update(s: *Session, f: *Ui.Frame) !void {
    if (s.owed != .none and s.secret_id == null and f.now().epochSeconds() >= s.owed_at_s) {
        switch (s.owed) {
            .store => if (s.token != null) s.store(f) else {
                s.owed = .none;
            },
            // Signed in again meanwhile: storing that token replaces the
            // stale copy.
            .delete => if (s.token != null and !s.delete_next) s.store(f) else s.forget(f),
            .none => {},
        }
    }
    for (f.secrets) |a| if (s.secret_id != null and a.id == s.secret_id.?) {
        s.secret_id = null;
        try s.secretAnswer(f, a);
    };
    for (f.signed_in) |a| if (s.sign_in_id != null and a.id == s.sign_in_id.?) {
        s.sign_in_id = null;
        try s.granted(f, a.result);
    };
    for (f.fetched) |a| if (s.fetch_id != null and a.id == s.fetch_id.?) {
        s.fetch_id = null;
        try s.answered(f, a.result);
    };
    const now = f.now().epochSeconds();
    // A frame at the next thing due: a keyring op owed, the refresh, its
    // retry, the expiry, whichever comes first.
    var due: ?i64 = if (s.owed != .none and s.secret_id == null) s.owed_at_s else null;
    defer if (due) |d| if (time.Instant.fromEpochSeconds(d)) |at| f.redrawAt(at) else |_| {};
    const t = s.token orelse return;
    const exp = t.expires_s orelse return;
    // Expired is expired, a refresh on its way or not.
    if (now >= exp and (s.status == .signed_in or s.status == .refreshing)) s.status = .expired;
    if (s.fetch_id == null and (s.status == .signed_in or s.status == .expired)) {
        if (t.refresh != null and now >= exp - s.opts.refresh_margin_s) {
            if (s.retry_at_s == null or now >= s.retry_at_s.?) try s.refresh(f);
        }
    }
    const soonest = struct {
        fn of(a: ?i64, b: i64) ?i64 {
            return if (a) |x| @min(x, b) else b;
        }
    }.of;
    if (s.fetch_id == null) {
        if (t.refresh != null and now < exp - s.opts.refresh_margin_s) due = soonest(due, exp - s.opts.refresh_margin_s);
        if (s.retry_at_s) |at| if (at > now) {
            due = soonest(due, at);
        };
    }
    if (now < exp) due = soonest(due, exp);
}

fn refresh(s: *Session, f: *Ui.Frame) !void {
    const t = s.token.?;
    const body = try formBody(f.arena, &.{
        .{ "grant_type", "refresh_token" },
        .{ "refresh_token", t.refresh.? },
        .{ "client_id", s.opts.client_id },
    });
    s.fetch_id = s.postToken(f, body) catch |e| {
        log.info("session: a refresh can't start ({t})", .{e});
        s.retry_at_s = f.now().epochSeconds() + s.opts.retry_s;
        return;
    };
    s.fetch_kind = .refresh;
    // An expired token stays expired while the refresh is on its way:
    // `refreshing` keeps a token still good to use.
    if (s.status == .signed_in) s.status = .refreshing;
}

fn granted(s: *Session, f: *Ui.Frame, result: anyerror!@import("../net/SignIn.zig").Grant) !void {
    // Out of memory midway: signed out, never left signing in.
    errdefer if (s.status == .signing_in) {
        s.status = .signed_out;
    };
    const grant = result catch |e| {
        log.info("session: sign-in failed ({t})", .{e});
        s.status = .signed_out;
        s.failure = .sign_in;
        return;
    };
    s.dropFetch(f);
    switch (grant) {
        .token => |body| try s.take(f, body, false),
        .code => |c| {
            const body = try oauth.exchangeBody(f.arena, c.code, c.verifier, c.redirect_uri, s.opts.client_id);
            s.fetch_id = s.postToken(f, body) catch |e| {
                log.info("session: the exchange can't start ({t})", .{e});
                s.status = .signed_out;
                s.failure = .unreachable_server;
                return;
            };
            s.fetch_kind = .exchange;
        },
    }
}

fn answered(s: *Session, f: *Ui.Frame, result: anyerror!@import("../net/Net.zig").Response) !void {
    const was_refresh = s.fetch_kind == .refresh;
    // Out of memory taking the answer: the session where it can go on
    // from (a refresh tried again), never stuck waiting for an answer
    // already taken.
    errdefer if (was_refresh) s.unreached(f) else {
        s.status = .signed_out;
    };
    const r = result catch |e| {
        log.info("session: the token endpoint can't be reached ({t})", .{e});
        s.failure = .unreachable_server;
        if (was_refresh) s.unreached(f) else s.status = .signed_out;
        return;
    };
    // A server down for now (408, 429, 5xx) isn't a refusal: tried again.
    const transient = r.status == 408 or r.status == 429 or r.status >= 500;
    const verdict = oauth.parseToken(f.arena, r.body) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadResponse => {
            if (r.ok() or transient) {
                s.failure = .unreachable_server;
                if (was_refresh) s.unreached(f) else s.status = .signed_out;
            } else s.refused(f, was_refresh);
            return;
        },
    };
    switch (verdict) {
        // RFC 6749 §5.2 and its registry: these two are the server's
        // trouble, not the grant's.
        .@"error" => |code| if (transient or std.mem.eql(u8, code, "temporarily_unavailable") or std.mem.eql(u8, code, "server_error")) {
            s.failure = .unreachable_server;
            if (was_refresh) s.unreached(f) else s.status = .signed_out;
        } else s.refused(f, was_refresh),
        .token => if (!r.ok()) s.refused(f, was_refresh) else s.take(f, r.body, was_refresh) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadResponse => {
                s.failure = .unreachable_server;
                if (was_refresh) s.unreached(f) else s.status = .signed_out;
            },
        },
    }
}

/// The server said no: signed out, the keyring's copy deleted.
fn refused(s: *Session, f: *Ui.Frame, was_refresh: bool) void {
    s.failure = .refused;
    s.drop();
    s.status = .signed_out;
    if (was_refresh) s.forget(f);
}

/// A refresh that didn't reach the server: the old token while it lasts,
/// tried again after `retry_s`.
fn unreached(s: *Session, f: *Ui.Frame) void {
    const now = f.now().epochSeconds();
    if (s.token == null) {
        s.status = .signed_out;
        return;
    }
    s.retry_at_s = now + s.opts.retry_s;
    const exp = if (s.token) |t| t.expires_s else null;
    s.status = if (exp != null and now >= exp.?) .expired else .signed_in;
}

/// A token response (or the keyring's copy) in hand: signed in, stored.
fn take(s: *Session, f: *Ui.Frame, body: []const u8, refreshed: bool) error{ OutOfMemory, BadResponse }!void {
    var t = try parse(s.gpa, body, f.now().epochSeconds());
    // A refresh that left the refresh token out keeps the old one (§6);
    // a new sign-in (maybe another account) never does.
    if (refreshed and t.refresh == null) if (s.token) |old| if (old.refresh) |r| {
        t.refresh = s.gpa.dupe(u8, r) catch |e| {
            t.deinit(s.gpa);
            return e;
        };
    };
    s.drop();
    s.token = t;
    s.status = .signed_in;
    s.failure = null;
    s.retry_at_s = null;
    s.store(f);
}

fn secretAnswer(s: *Session, f: *Ui.Frame, a: secrets.Answer) error{OutOfMemory}!void {
    const bytes = a.result catch |e| {
        log.info("session: the keyring couldn't answer ({t})", .{e});
        s.keyring_failed = true;
        if (s.status == .restoring) s.status = .signed_out;
        switch (a.op) {
            .store => s.owe(f, .store, e),
            .delete => s.owe(f, .delete, e),
            .look_up => {},
        }
        return;
    };
    // Only the op owed, done, settles it; a store settles a delete too
    // only with a token in hand: the latest op (answers of ops it replaced
    // are dropped by `secret_id`), so the keyring holds that token, not a
    // stale one.
    const settles = switch (a.op) {
        .store => s.owed == .store or (s.owed == .delete and s.token != null),
        .delete => s.owed == .delete,
        .look_up => false,
    };
    if (settles) {
        s.owed = .none;
        s.owed_tries = 0;
        // A delete done with a token in hand: that token still to keep.
        if (a.op == .delete and s.token != null) {
            s.owed = .store;
            s.owed_at_s = f.now().epochSeconds();
        }
    }
    // The keyring works again.
    if (s.owed == .none) s.keyring_failed = false;
    if (a.op != .look_up or s.status != .restoring) return;
    const stored = bytes orelse {
        s.drop();
        s.status = .signed_out;
        return;
    };
    const t = restoreFrom(s.gpa, stored) catch |e| {
        // Out of memory says nothing of the copy: kept, restore asked again.
        if (e == error.OutOfMemory) {
            s.status = .signed_out;
            return error.OutOfMemory;
        }
        log.info("session: the keyring's token doesn't read; signed out", .{});
        s.drop();
        s.status = .signed_out;
        s.forget(f);
        return;
    };
    s.drop();
    s.token = t;
    const now = f.now().epochSeconds();
    s.status = if (t.expires_s != null and now >= t.expires_s.?) .expired else .signed_in;
}

fn store(s: *Session, f: *Ui.Frame) void {
    const t = s.token orelse return;
    // An op this one replaces: its answer is nobody's.
    s.secret_id = null;
    if (s.owed == .store) s.owed = .none;
    const blob = toJson(f.arena, t) catch |e| return s.owe(f, .store, e);
    defer std.crypto.secureZero(u8, blob);
    s.secret_id = f.storeSecret(s.opts.key, blob, "Sign-in") catch |e| {
        log.info("session: no keyring to keep the token in ({t})", .{e});
        s.keyring_failed = true;
        s.owe(f, .store, e);
        return;
    };
}

/// A keyring op to ask again after a backoff. A store with no keyring
/// isn't owed (nothing kept anywhere); a delete always is: an earlier run
/// may have left a copy there.
fn owe(s: *Session, f: *Ui.Frame, what: @TypeOf(s.owed), e: anyerror) void {
    // A delete owed stays owed whatever else fails; a store that failed in
    // its place (signed in again) gives way to the delete next time.
    if (s.owed == .delete and what == .store) {
        s.delete_next = true;
    } else if (e == error.NoKeyring and what == .store) {
        if (s.owed == .store) s.owed = .none;
        return;
    } else s.owed = what;
    const wait = @min(s.opts.retry_s << @min(s.owed_tries, 7), 3600);
    s.owed_at_s = f.now().epochSeconds() + wait;
    s.owed_tries +|= 1;
}

/// Deletes the keyring's copy; one that doesn't go through is asked
/// again (`owe`).
fn forget(s: *Session, f: *Ui.Frame) void {
    s.secret_id = null;
    // Owed until its own answer says it's done: a store taking its place
    // (`secret_id`) or a keyring that never answers leaves it owed.
    s.owed = .delete;
    s.delete_next = false;
    s.owed_at_s = f.now().epochSeconds();
    s.secret_id = f.deleteSecret(s.opts.key) catch |e| {
        log.info("session: the keyring's copy can't be deleted now ({t})", .{e});
        s.keyring_failed = true;
        s.owe(f, .delete, e);
        return;
    };
}

fn drop(s: *Session) void {
    if (s.token) |*t| t.deinit(s.gpa);
    s.token = null;
}

fn wipe(gpa: std.mem.Allocator, b: []u8) void {
    std.crypto.secureZero(u8, b);
    gpa.free(b);
}

/// Posts `body` to the token endpoint: `https`, or `http` to this
/// machine only (`oauth.checkEndpoint`), and no redirect followed (one
/// would carry the code or refresh token elsewhere).
fn postToken(s: *const Session, f: *Ui.Frame, body: []const u8) !u32 {
    try oauth.checkEndpoint(s.opts.token_url);
    return f.fetch(tokenRequest(s.opts.token_url, body));
}

fn tokenRequest(url: []const u8, body: []const u8) Ui.FetchRequest {
    return .{
        .url = url,
        .method = .POST,
        .headers = &.{
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
            .{ .name = "Accept", .value = "application/json" },
        },
        .body = body,
        .limits = .{ .body_bytes = max_body, .redirects = 0 },
    };
}

fn formBody(arena: std.mem.Allocator, fields: []const [2][]const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (fields, 0..) |kv, i| {
        if (i > 0) out.writer.writeByte('&') catch return error.OutOfMemory;
        for ([_][]const u8{ kv[0], kv[1] }, 0..) |part, j| {
            if (j == 1) out.writer.writeByte('=') catch return error.OutOfMemory;
            for (part) |c| switch (c) {
                'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => out.writer.writeByte(c) catch return error.OutOfMemory,
                else => out.writer.print("%{X:0>2}", .{c}) catch return error.OutOfMemory,
            };
        }
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// A token response (RFC 6749 §5.1) as a `Token`: `access_token`
/// required, `refresh_token`, `expires_in` (seconds from `now_s`, 1 to
/// ten years), an `account` the app's server may add. Untrusted: at
/// most `max_body`, fields of the wrong type `BadResponse`.
fn parse(gpa: std.mem.Allocator, body: []const u8, now_s: i64) error{ OutOfMemory, BadResponse }!Token {
    if (body.len > max_body) return error.BadResponse;
    const Raw = struct { access_token: []const u8, refresh_token: ?[]const u8 = null, expires_in: ?i64 = null, account: ?[]const u8 = null };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const raw = std.json.parseFromSliceLeaky(Raw, arena_state.allocator(), body, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadResponse,
    };
    defer std.crypto.secureZero(u8, @constCast(raw.access_token));
    defer if (raw.refresh_token) |x| std.crypto.secureZero(u8, @constCast(x));
    if (raw.access_token.len == 0) return error.BadResponse;
    const ten_years = 10 * 365 * 24 * 3600;
    const expires: ?i64 = if (raw.expires_in) |e| (if (e < 1 or e > ten_years) return error.BadResponse else now_s + e) else null;
    return build(gpa, raw.access_token, raw.refresh_token, expires, raw.account);
}

/// The keyring's copy (`toJson`) back as a `Token`.
fn restoreFrom(gpa: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, BadResponse }!Token {
    if (bytes.len > max_body) return error.BadResponse;
    const Raw = struct { access_token: []const u8, refresh_token: ?[]const u8 = null, expires_at: ?i64 = null, account: ?[]const u8 = null };
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const raw = std.json.parseFromSliceLeaky(Raw, arena_state.allocator(), bytes, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadResponse,
    };
    defer std.crypto.secureZero(u8, @constCast(raw.access_token));
    defer if (raw.refresh_token) |x| std.crypto.secureZero(u8, @constCast(x));
    if (raw.access_token.len == 0) return error.BadResponse;
    return build(gpa, raw.access_token, raw.refresh_token, raw.expires_at, raw.account);
}

fn build(gpa: std.mem.Allocator, access: []const u8, refresh_: ?[]const u8, expires_s: ?i64, account: ?[]const u8) error{OutOfMemory}!Token {
    const a = try gpa.dupe(u8, access);
    errdefer wipe(gpa, a);
    const r: ?[]u8 = if (refresh_) |x| (if (x.len == 0) null else try gpa.dupe(u8, x)) else null;
    errdefer if (r) |x| wipe(gpa, x);
    const acc: ?[]u8 = if (account) |x| try gpa.dupe(u8, x) else null;
    return .{ .access = a, .refresh = r, .expires_s = expires_s, .account = acc };
}

fn toJson(arena: std.mem.Allocator, t: Token) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(.{ .access_token = t.access, .refresh_token = t.refresh, .expires_at = t.expires_s, .account = t.account }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

const testing = std.testing;
const builtin = @import("builtin");
const TestServer = @import("../net/test_server.zig");

/// Test-only: a `Ui` with `run`'s Io for fetches, a fake token endpoint,
/// and frames built by hand at a wall clock the test moves.
const T = struct {
    ui: Ui,
    server: TestServer,
    arena: std.heap.ArenaAllocator,
    now_s: i64 = 1_000_000,
    buf: [64]u8 = undefined,

    fn init(t: *T) !void {
        t.* = .{ .ui = Ui.init(testing.allocator), .server = try .start(testing.io), .arena = .init(testing.allocator) };
        t.ui.net.io = testing.io;
    }

    fn deinit(t: *T) void {
        t.ui.deinit();
        t.server.stop();
        t.arena.deinit();
    }

    fn frame(t: *T) Ui.Frame {
        return .{ .arena = t.arena.allocator(), .width = 1, .height = 1, .scale = 1, .net = &t.ui.net, .wall = .{ .ns = @as(i96, t.now_s) * std.time.ns_per_s }, .reads = &t.ui.reads };
    }

    fn session(t: *T) Session {
        return .init(testing.allocator, .{ .token_url = t.server.url(&t.buf, "/token"), .client_id = "app", .key = .{ .app_id = "org.example.App", .account = "me" } });
    }

    /// Answers the token endpoint's next request with `bytes`, gives the
    /// request's body back (in the arena), and the next frame has the
    /// answer.
    fn serve(t: *T, bytes: []const u8) ![]const u8 {
        const c = try t.server.accept();
        defer TestServer.done(c);
        const head = try c.readHead();
        var len: usize = 0;
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
            len = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " "), 10);
        };
        const body = try t.arena.allocator().alloc(u8, len);
        try c.reader.interface.readSliceAll(body);
        try c.send(bytes);
        return body;
    }

    /// The frame after the token endpoint's answer.
    fn answered(t: *T) !Ui.Frame {
        for (0..5000) |_| {
            if (!t.ui.net.busy()) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        } else return error.TestTimedOut;
        var f = t.frame();
        f.fetched = try t.ui.net.take(t.arena.allocator());
        return f;
    }
};

fn ok(comptime json: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ json.len, json });
}

fn status400(comptime json: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ json.len, json });
}

const code_grant: @import("../net/SignIn.zig").Grant = .{ .code = .{ .code = "abc", .verifier = "ver", .redirect_uri = "http://127.0.0.1:5/cb" } };

/// Signs `s` in through a code grant answered with `body`.
fn signedIn(t: *T, s: *Session, comptime body: []const u8) !void {
    s.sign_in_id = 7;
    s.status = .signing_in;
    var f = t.frame();
    f.signed_in = &.{.{ .id = 7, .result = code_grant }};
    try s.update(&f);
    const req = try t.serve(ok(body));
    try testing.expect(std.mem.indexOf(u8, req, "grant_type=authorization_code") != null);
    try testing.expect(std.mem.indexOf(u8, req, "code_verifier=ver") != null);
    var g = try t.answered();
    try s.update(&g);
}

test "#836: a code grant exchanged: signed in with the token, its expiry and account; no keyring: memory only" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    try signedIn(&t, &s, "{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\",\"expires_in\":3600,\"account\":\"ada\"}");
    try testing.expectEqual(Status.signed_in, s.status);
    try testing.expectEqualStrings("tok1", s.accessToken().?);
    try testing.expectEqual(t.now_s + 3600, s.token.?.expires_s.?);
    try testing.expectEqualStrings("ada", s.token.?.account.?);
    try testing.expect(s.keyring_failed);
}

test "#836: refreshed before expiry, the frame asked at that time; the old refresh token kept when none comes" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    try signedIn(&t, &s, "{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\",\"expires_in\":600}");
    var f = t.frame();
    try s.update(&f);
    try testing.expectEqual(@as(i96, t.now_s + 600 - 60) * std.time.ns_per_s, f.redraw_at.?.ns);
    t.now_s += 541; // inside the margin
    var g = t.frame();
    try s.update(&g);
    try testing.expectEqual(Status.refreshing, s.status);
    try testing.expectEqualStrings("tok1", s.accessToken().?); // still usable
    // While it's on its way, a frame at the expiry all the same.
    try testing.expectEqual(@as(i96, t.now_s + 59) * std.time.ns_per_s, g.redraw_at.?.ns);
    const req = try t.serve(ok("{\"access_token\":\"tok2\",\"expires_in\":600}"));
    try testing.expect(std.mem.indexOf(u8, req, "grant_type=refresh_token") != null);
    try testing.expect(std.mem.indexOf(u8, req, "refresh_token=ref1") != null);
    var h = try t.answered();
    try s.update(&h);
    try testing.expectEqual(Status.signed_in, s.status);
    try testing.expectEqualStrings("tok2", s.accessToken().?);
    try testing.expectEqualStrings("ref1", s.token.?.refresh.?);
}

test "#836: a refresh refused (revoked) signs out" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    try signedIn(&t, &s, "{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\",\"expires_in\":600}");
    t.now_s += 600;
    var f = t.frame();
    try s.update(&f);
    _ = try t.serve(status400("{\"error\":\"invalid_grant\"}"));
    var g = try t.answered();
    try s.update(&g);
    try testing.expectEqual(Status.signed_out, s.status);
    try testing.expectEqual(Failure.refused, s.failure.?);
    try testing.expect(s.token == null and s.accessToken() == null);
}

test "#836: a refresh that can't reach the server: the token while it lasts, then expired, tried again after retry_s" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    try signedIn(&t, &s, "{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\",\"expires_in\":600}");
    t.now_s += 550;
    var f = t.frame();
    try s.update(&f);
    _ = try t.serve("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nnot");
    var g = try t.answered();
    try s.update(&g);
    try testing.expectEqual(Status.signed_in, s.status);
    try testing.expectEqual(Failure.unreachable_server, s.failure.?);
    try testing.expectEqual(t.now_s + 30, s.retry_at_s.?);
    t.now_s += 60; // past expiry, past the retry time
    var h = t.frame();
    try s.update(&h);
    try testing.expectEqual(Status.expired, s.status); // a refresh on its way
    try testing.expect(s.accessToken() == null and s.fetch_id != null);
    _ = try t.serve("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\n\r\n");
    var k = try t.answered();
    try s.update(&k);
    // A 503 is the server down for now: tried again, not signed out.
    try testing.expectEqual(Status.expired, s.status);
    try testing.expect(s.token != null and s.retry_at_s != null);
}

test "#836: restored from the keyring: signed in, expired, or signed out when it doesn't read; no keyring signed out" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    var f = t.frame();
    s.restore(&f);
    try testing.expectEqual(Status.signed_out, s.status);
    try testing.expect(s.keyring_failed);
    const cases = [_]struct { stored: ?[]const u8, want: Status }{
        .{ .stored = "{\"access_token\":\"tok\",\"expires_at\":2000000}", .want = .signed_in },
        .{ .stored = "{\"access_token\":\"tok\",\"expires_at\":10}", .want = .expired },
        .{ .stored = "{\"access_token\":\"\"}", .want = .signed_out },
        .{ .stored = "{\"access_token\":7}", .want = .signed_out },
        .{ .stored = "not json", .want = .signed_out },
        .{ .stored = null, .want = .signed_out },
    };
    for (cases) |c| {
        s.status = .restoring;
        s.secret_id = 3;
        var g = t.frame();
        g.secrets = &.{.{ .id = 3, .op = .look_up, .result = c.stored }};
        try s.update(&g);
        try testing.expectEqual(c.want, s.status);
        try testing.expectEqual(c.want != .signed_out, s.token != null);
    }
}

test "#836: token responses read defensively" {
    const bad = [_][]const u8{
        "{\"access_token\":\"\"}",
        "{\"access_token\":\"t\",\"expires_in\":0}",
        "{\"access_token\":\"t\",\"expires_in\":-5}",
        "{\"access_token\":\"t\",\"expires_in\":999999999999}",
        "{\"access_token\":\"t\",\"access_token\":\"u\"}",
        "{\"refresh_token\":\"r\"}",
        "[]",
        "",
    };
    for (bad) |b| try testing.expectError(error.BadResponse, parse(testing.allocator, b, 0));
    var tk = try parse(testing.allocator, "{\"access_token\":\"t\",\"refresh_token\":\"\",\"scope\":\"x\"}", 0);
    defer tk.deinit(testing.allocator);
    try testing.expect(tk.refresh == null and tk.expires_s == null);
    const Run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var x = try parse(gpa, "{\"access_token\":\"t\",\"refresh_token\":\"r\",\"account\":\"a\",\"expires_in\":5}", 0);
            x.deinit(gpa);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            var y = try parse(gpa, "{\"access_token\":\"t\",\"refresh_token\":\"r\",\"expires_in\":5}", 0);
            defer y.deinit(gpa);
            var z = try restoreFrom(gpa, try toJson(arena.allocator(), y));
            defer z.deinit(gpa);
            try testing.expectEqualStrings("r", z.refresh.?);
            try testing.expectEqual(5, z.expires_s.?);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "#836: a sign-in that fails, and signing out, leave no token" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    s.sign_in_id = 4;
    s.status = .signing_in;
    var f = t.frame();
    f.signed_in = &.{.{ .id = 4, .result = error.Denied }};
    try s.update(&f);
    try testing.expectEqual(Status.signed_out, s.status);
    try testing.expectEqual(Failure.sign_in, s.failure.?);
    var g = t.frame();
    try s.adopt(&g, "{\"access_token\":\"tok\"}");
    try testing.expectEqualStrings("tok", s.accessToken().?);
    s.signOut(&g);
    try testing.expect(s.accessToken() == null and s.status == .signed_out);
}

test "#836: Ui.session is the frames' f.session" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var s: Session = .init(testing.allocator, .{ .token_url = "https://example.com/t", .client_id = "a", .key = .{ .app_id = "a.b", .account = "c" } });
    defer s.deinit();
    ui.session = &s;
    const f = try ui.begin(10, 10, 1);
    try testing.expect(f.session == &s);
}

test "#836 review: the token endpoint must be https (or this machine); a redirect isn't followed" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    // http to another host: refused before anything is sent.
    var bad: Session = .init(testing.allocator, .{ .token_url = "http://example.com/token", .client_id = "a", .key = .{ .app_id = "a.b", .account = "c" } });
    defer bad.deinit();
    bad.sign_in_id = 7;
    bad.status = .signing_in;
    var f = t.frame();
    f.signed_in = &.{.{ .id = 7, .result = code_grant }};
    try bad.update(&f);
    try testing.expect(bad.fetch_id == null and bad.status == .signed_out);
    // A 307 to elsewhere is the answer, not followed: no token.
    var s = t.session();
    defer s.deinit();
    s.sign_in_id = 8;
    s.status = .signing_in;
    var g = t.frame();
    g.signed_in = &.{.{ .id = 8, .result = code_grant }};
    try s.update(&g);
    _ = try t.serve("HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:1/steal\r\nContent-Length: 0\r\n\r\n");
    var h = try t.answered();
    try s.update(&h);
    try testing.expectEqual(Status.signed_out, s.status);
}

test "#836 review: signing out drops answers still on their way; a new sign-in never inherits the old refresh token" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    try signedIn(&t, &s, "{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\",\"expires_in\":600}");
    t.now_s += 560;
    var f = t.frame();
    try s.update(&f); // a refresh on its way
    const id = s.fetch_id.?;
    s.signOut(&f);
    try testing.expect(s.fetch_id == null and s.sign_in_id == null and s.retry_at_s == null);
    var g = t.frame();
    g.fetched = &.{.{ .id = id, .result = error.Network }};
    try s.update(&g);
    try testing.expectEqual(Status.signed_out, s.status);
    // Another account's sign-in: no refresh token of its own, none kept.
    try s.adopt(&g, "{\"access_token\":\"a1\",\"refresh_token\":\"r1\"}");
    try s.adopt(&g, "{\"access_token\":\"b1\"}");
    try testing.expect(s.token.?.refresh == null);
}

test "#836 review: a keyring store or delete that fails is asked again after a backoff; restore waits for it" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    var f = t.frame();
    try s.adopt(&f, "{\"access_token\":\"tok\"}");
    // The keyring said no to the store: owed, after retry_s, doubling.
    s.secret_id = 5;
    var g = t.frame();
    g.secrets = &.{.{ .id = 5, .op = .store, .result = error.Locked }};
    try s.update(&g);
    try testing.expect(s.owed == .store and s.owed_at_s == t.now_s + 30);
    // A sign-out's delete refused: the copy may stay, so it's owed, and
    // restore won't bring it back meanwhile.
    s.signOut(&g);
    s.secret_id = 6;
    var h = t.frame();
    h.secrets = &.{.{ .id = 6, .op = .delete, .result = error.Dismissed }};
    try s.update(&h);
    try testing.expect(s.signOutIncomplete());
    const first_wait = s.owed_at_s - t.now_s;
    try testing.expect(first_wait > 30); // later tries wait longer
    var k = t.frame();
    s.restore(&k);
    try testing.expectEqual(Status.signed_out, s.status);
    try testing.expect(s.secret_id == null);
    // Its time come, asked again: no keyring now, so still owed (an
    // earlier run may have left a copy), later still.
    t.now_s += first_wait;
    var m = t.frame();
    try s.update(&m);
    try testing.expect(s.signOutIncomplete());
    try testing.expectEqual(t.now_s + first_wait * 2, s.owed_at_s);
    // A store's answer never settles a delete owed; the delete's does.
    s.secret_id = 9;
    var n = t.frame();
    n.secrets = &.{.{ .id = 9, .op = .store, .result = null }};
    try s.update(&n);
    try testing.expect(s.signOutIncomplete());
    s.secret_id = 10;
    var o = t.frame();
    o.secrets = &.{.{ .id = 10, .op = .delete, .result = null }};
    try s.update(&o);
    try testing.expect(!s.signOutIncomplete() and s.owed_tries == 0);
}

test "#836 review: a new identity drops a refresh still on its way" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    try signedIn(&t, &s, "{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\",\"expires_in\":600}");
    t.now_s += 560;
    var f = t.frame();
    try s.update(&f);
    const old = s.fetch_id.?;
    try s.adopt(&f, "{\"access_token\":\"other\"}");
    try testing.expect(s.fetch_id == null);
    // The old refresh's answer, had it come, is nobody's.
    var g = t.frame();
    g.fetched = &.{.{ .id = old, .result = error.Network }};
    try s.update(&g);
    try testing.expectEqualStrings("other", s.accessToken().?);
}

test "#836 review: a sign-out's delete stays owed until its own answer; a store of a new sign-in's token settles it" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    var f = t.frame();
    try s.adopt(&f, "{\"access_token\":\"a\"}");
    s.signOut(&f);
    try testing.expect(s.signOutIncomplete());
    // A new sign-in's token stored over the stale copy: settled.
    try s.adopt(&f, "{\"access_token\":\"b\"}");
    s.secret_id = 11;
    var g = t.frame();
    g.secrets = &.{.{ .id = 11, .op = .store, .result = null }};
    try s.update(&g);
    try testing.expect(!s.signOutIncomplete());
}

test "#836 review: a store failing while a delete is owed moves the backoff on and the next try deletes" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    var f = t.frame();
    try s.adopt(&f, "{\"access_token\":\"a\"}");
    s.signOut(&f); // no keyring here: the delete owed
    const at = s.owed_at_s;
    try s.adopt(&f, "{\"access_token\":\"b\"}");
    s.secret_id = 12;
    var g = t.frame();
    g.secrets = &.{.{ .id = 12, .op = .store, .result = error.Locked }};
    try s.update(&g);
    try testing.expect(s.signOutIncomplete() and s.delete_next);
    try testing.expect(s.owed_at_s > at);
    t.now_s = s.owed_at_s;
    var h = t.frame();
    try s.update(&h); // the delete asked (NoKeyring here: owed again, later)
    try testing.expect(!s.delete_next and s.signOutIncomplete());
}

test "#836 review: a token expiring while its refresh is on its way is expired; frames asked for an owed keyring op" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    try signedIn(&t, &s, "{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\",\"expires_in\":100}");
    t.now_s += 50;
    var f = t.frame();
    try s.update(&f);
    try testing.expectEqual(Status.refreshing, s.status);
    t.now_s += 60; // past the expiry, no answer yet
    var g = t.frame();
    try s.update(&g);
    try testing.expectEqual(Status.expired, s.status);
    try testing.expect(s.accessToken() == null);
    _ = try t.serve(ok("{\"error\":\"temporarily_unavailable\"}"));
    var h = try t.answered();
    try s.update(&h);
    try testing.expect(s.token != null); // kept for another try
    // Signed out with the delete owed: a frame asked at its time.
    s.signOut(&h);
    var k = t.frame();
    try s.update(&k);
    try testing.expectEqual(@as(i96, s.owed_at_s) * std.time.ns_per_s, k.redraw_at.?.ns);
}

test "#836 review: a delete done with a token in hand owes its store; a keyring op that works clears keyring_failed" {
    var t: T = undefined;
    try t.init();
    defer t.deinit();
    var s = t.session();
    defer s.deinit();
    var f = t.frame();
    try s.adopt(&f, "{\"access_token\":\"a\"}");
    try testing.expect(s.keyring_failed);
    s.owed = .delete;
    s.secret_id = 4;
    var g = t.frame();
    g.secrets = &.{.{ .id = 4, .op = .delete, .result = null }};
    try s.update(&g);
    try testing.expect(s.owed == .store);
    s.secret_id = 5;
    var h = t.frame();
    h.secrets = &.{.{ .id = 5, .op = .store, .result = null }};
    try s.update(&h);
    try testing.expect(s.owed == .none and !s.keyring_failed);
}
