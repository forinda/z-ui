// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The pieces of OAuth 2.0 for native apps that do no I/O, for
//! `SignIn.zig`: PKCE (`verifier`, `challenge`), the authorization URL
//! (`authorizeUrl`), the redirect's query as it comes back
//! (`Callback.parse`), the device authorization and token endpoints'
//! JSON (`parseDevice`, `parseToken`), form bodies (`exchangeBody`,
//! `deviceBody`, `devicePollBody`) and the page the browser shows once
//! the redirect came (`page`).
//!
//! Everything that comes back is untrusted: a callback is a request any
//! local process can make, a scheme URI any app can send (RFC 8252
//! §8.6), an endpoint's body whatever the network gave. So it is
//! bounded (`max_query`, `max_value`, the bodies by `Net`'s limits),
//! strict (a parameter twice is refused, RFC 6749 §3.1; values in
//! RFC 6749's VSCHAR) and never logged.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc8252 (OAuth 2.0 for native
//! apps), https://www.rfc-editor.org/rfc/rfc7636 (PKCE),
//! https://www.rfc-editor.org/rfc/rfc8628 (device authorization grant),
//! https://www.rfc-editor.org/rfc/rfc6749 (OAuth 2.0: §4.1 the code
//! grant, §5.2 error responses, Appendix A the characters).

const std = @import("std");
const Net = @import("Net.zig");

/// A PKCE code verifier's and challenge's length: 32 bytes as
/// base64url without padding (RFC 7636 §4.1, §4.2).
pub const key_len = 43;
/// The longest callback query read (bytes).
pub const max_query = 8 * 1024;
/// The longest `code`, `state` or `error` value taken.
pub const max_value = 4096;
/// The longest device or user code taken (RFC 8628 §3.2).
pub const max_device_code = 1024;
pub const max_user_code = 64;
/// The bounds a device response's `interval` and `expires_in` are
/// clamped to (seconds): a server can't make us poll in a tight loop or
/// keep a sign-in pending for days. An interval is never shortened
/// (RFC 8628 §3.5) but to the code's longest life: past it no poll goes.
pub const min_interval_s = 1;
pub const default_interval_s = 5;
pub const max_expires_s = 1800;
/// The most extra parameters (`Param`s) a sign-in takes.
pub const max_params = 32;

/// An extra parameter for the authorization URL or the device request
/// (`prompt`, `login_hint`, `audience`).
pub const Param = struct { name: []const u8, value: []const u8 };

/// The names zui writes itself; a `Param` with one is refused.
const own_names = [_][]const u8{ "response_type", "client_id", "redirect_uri", "scope", "state", "code_challenge", "code_challenge_method", "grant_type", "code", "code_verifier", "device_code" };

/// The PKCE code verifier for 32 random bytes: base64url, no padding
/// (RFC 7636 §4.1: 43 unreserved characters).
pub fn verifier(bytes: [32]u8) [key_len]u8 {
    var out: [key_len]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&out, &bytes);
    return out;
}

/// The S256 challenge for `v`: base64url of its SHA-256, no padding
/// (RFC 7636 §4.2).
pub fn challenge(v: []const u8) [key_len]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(v, &digest, .{});
    return verifier(digest);
}

/// Whether `url` may be an endpoint: an absolute `https` URL, or `http`
/// to this machine (`127.0.0.1`, `[::1]`: a local server, tests; not the
/// name `localhost`, which a resolver may send elsewhere), with a host, no userinfo, no fragment, no control
/// characters, spaces or backslashes, at most `Net.max_url` bytes.
pub fn checkEndpoint(url: []const u8) error{InvalidUrl}!void {
    if (url.len > Net.max_url) return error.InvalidUrl;
    // A backslash: a browser reads it as `/` in a web URL, std.Uri
    // doesn't, so the two would see different hosts.
    for (url) |c| if (c <= ' ' or c >= 0x7f or c == '\\') return error.InvalidUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (uri.fragment != null or uri.user != null or uri.password != null) return error.InvalidUrl;
    const host = switch (uri.host orelse return error.InvalidUrl) {
        .raw, .percent_encoded => |h| h,
    };
    if (host.len == 0) return error.InvalidUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.InvalidUrl;
    for ([_][]const u8{ "127.0.0.1", "[::1]" }) |h| if (std.ascii.eqlIgnoreCase(host, h)) return;
    return error.InvalidUrl;
}

/// Checks extra parameters: names of RFC 6749's NQCHAR... kept simple:
/// 1 to 64 letters, digits, `_`, `-`, `.`, none of zui's own names, none
/// twice (RFC 6749 §3.1), values of at most `max_value` bytes, at most
/// `max_params` of them.
pub fn checkParams(params: []const Param) error{InvalidOptions}!void {
    if (params.len > max_params) return error.InvalidOptions;
    for (params, 0..) |p, i| {
        if (p.name.len == 0 or p.name.len > 64 or p.value.len > max_value) return error.InvalidOptions;
        for (p.name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return error.InvalidOptions;
        for (own_names) |n| if (std.mem.eql(u8, p.name, n)) return error.InvalidOptions;
        for (params[0..i]) |q| if (std.mem.eql(u8, p.name, q.name)) return error.InvalidOptions;
    }
}

/// Refuses an endpoint whose query names (decoded) a field zui writes
/// or one of `params`: the field would go twice (RFC 6749 §3.1).
fn checkQuery(endpoint: []const u8, params: []const Param) error{InvalidUrl}!void {
    const q = std.mem.indexOfScalar(u8, endpoint, '?') orelse return;
    var pairs = std.mem.splitScalar(u8, endpoint[q + 1 ..], '&');
    while (pairs.next()) |pair| {
        const raw = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];
        var buf: [64]u8 = undefined; // no name of ours or a `Param`'s is longer
        const name = decode(raw, &buf) catch continue;
        for (own_names) |n| if (std.mem.eql(u8, name, n)) return error.InvalidUrl;
        for (params) |p| if (std.mem.eql(u8, name, p.name)) return error.InvalidUrl;
    }
}

/// What the authorization URL carries besides the endpoint.
pub const Authorize = struct {
    client_id: []const u8,
    scope: []const u8 = "",
    redirect_uri: []const u8,
    state: []const u8,
    challenge: []const u8,
    params: []const Param = &.{},
};

/// The URL the browser is sent to (RFC 6749 §4.1.1, RFC 7636 §4.3):
/// `endpoint` (checked by `checkEndpoint`) with `response_type=code`,
/// the client id, redirect URI, scope (when there is one), state, the
/// S256 challenge and the extra parameters, each percent-encoded; the
/// endpoint's own query is kept, unless it names one of those
/// (`InvalidUrl`). In `gpa`; `InvalidUrl` past `Net.max_url`, found as
/// it is built.
pub fn authorizeUrl(gpa: std.mem.Allocator, endpoint: []const u8, a: Authorize) error{ OutOfMemory, InvalidUrl, InvalidOptions }![]u8 {
    try checkEndpoint(endpoint);
    try checkParams(a.params);
    try checkQuery(endpoint, a.params);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, endpoint);
    // A query that is only its `?`, or ends in `&`, needs no separator.
    const q = std.mem.indexOfScalar(u8, endpoint, '?');
    var sep: u8 = if (q == null) '?' else if (q.? == endpoint.len - 1 or endpoint[endpoint.len - 1] == '&') 0 else '&';
    const pairs = [_]Param{
        .{ .name = "response_type", .value = "code" },
        .{ .name = "client_id", .value = a.client_id },
        .{ .name = "redirect_uri", .value = a.redirect_uri },
        .{ .name = "scope", .value = a.scope },
        .{ .name = "state", .value = a.state },
        .{ .name = "code_challenge", .value = a.challenge },
        .{ .name = "code_challenge_method", .value = "S256" },
    };
    for (pairs) |p| {
        if (p.value.len == 0 and std.mem.eql(u8, p.name, "scope")) continue;
        try appendPair(gpa, &out, &sep, p);
        if (out.items.len > Net.max_url) return error.InvalidUrl;
    }
    for (a.params) |p| {
        try appendPair(gpa, &out, &sep, p);
        if (out.items.len > Net.max_url) return error.InvalidUrl;
    }
    return out.toOwnedSlice(gpa);
}

fn appendPair(gpa: std.mem.Allocator, out: *std.ArrayList(u8), sep: *u8, p: Param) error{OutOfMemory}!void {
    if (sep.* != 0) try out.append(gpa, sep.*);
    sep.* = '&';
    try encode(gpa, out, p.name);
    try out.append(gpa, '=');
    try encode(gpa, out, p.value);
}

/// Appends `s` percent-encoded: every byte but RFC 3986's unreserved
/// (`A-Z a-z 0-9 - . _ ~`) as `%XX`. Right for a query and for an
/// `application/x-www-form-urlencoded` body alike.
fn encode(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(gpa, c);
        } else try out.print(gpa, "%{X:0>2}", .{c});
    }
}

/// A form body (`application/x-www-form-urlencoded`) of `pairs` then
/// `extra`, in `gpa`; empty values left out.
pub fn formBody(gpa: std.mem.Allocator, pairs: []const Param, extra: []const Param) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var sep: u8 = 0;
    for (pairs) |p| if (p.value.len > 0) try appendPair(gpa, &out, &sep, p);
    for (extra) |p| try appendPair(gpa, &out, &sep, p);
    return out.toOwnedSlice(gpa);
}

/// The token request's body for an authorization code (RFC 6749
/// §4.1.3 with RFC 7636 §4.5's `code_verifier`), in `gpa`.
pub fn exchangeBody(gpa: std.mem.Allocator, code: []const u8, verifier_: []const u8, redirect_uri: []const u8, client_id: []const u8) error{OutOfMemory}![]u8 {
    return formBody(gpa, &.{
        .{ .name = "grant_type", .value = "authorization_code" },
        .{ .name = "code", .value = code },
        .{ .name = "redirect_uri", .value = redirect_uri },
        .{ .name = "client_id", .value = client_id },
        .{ .name = "code_verifier", .value = verifier_ },
    }, &.{});
}

/// The device authorization request's body (RFC 8628 §3.1).
pub fn deviceBody(gpa: std.mem.Allocator, client_id: []const u8, scope: []const u8, params: []const Param) error{OutOfMemory}![]u8 {
    return formBody(gpa, &.{ .{ .name = "client_id", .value = client_id }, .{ .name = "scope", .value = scope } }, params);
}

/// The device access token request's body (RFC 8628 §3.4).
pub fn devicePollBody(gpa: std.mem.Allocator, device_code: []const u8, client_id: []const u8) error{OutOfMemory}![]u8 {
    return formBody(gpa, &.{
        .{ .name = "grant_type", .value = "urn:ietf:params:oauth:grant-type:device_code" },
        .{ .name = "device_code", .value = device_code },
        .{ .name = "client_id", .value = client_id },
    }, &.{});
}

/// What a redirect's query says (RFC 6749 §4.1.2, §4.1.2.1): a `code`
/// or an `error`, and the `state` it answers. Values decoded, in the
/// buffer `parse` was given.
pub const Callback = struct {
    code: ?[]const u8 = null,
    state: ?[]const u8 = null,
    @"error": ?[]const u8 = null,

    /// Reads `query` (after the `?`, before any `#`) into `buf`: pairs
    /// split on `&`, `+` as a space, `%XX` decoded (names too, before
    /// they are matched). `Malformed`: past
    /// `max_query`, a bad escape, `code`, `state` or `error` twice
    /// (RFC 6749 §3.1), empty, past `max_value` or with a character
    /// outside RFC 6749's VSCHAR (`%x20-7E`). Other names are ignored.
    pub fn parse(query: []const u8, buf: *[max_query]u8) error{Malformed}!Callback {
        if (query.len > max_query) return error.Malformed;
        var cb: Callback = .{};
        var used: usize = 0;
        var pairs = std.mem.splitScalar(u8, query, '&');
        while (pairs.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            var name_buf: [5]u8 = undefined; // "state", the longest of ours
            const name = decode(pair[0..eq], &name_buf) catch continue; // longer, or a bad escape: not ours
            const slot: *?[]const u8 = if (std.mem.eql(u8, name, "code"))
                &cb.code
            else if (std.mem.eql(u8, name, "state"))
                &cb.state
            else if (std.mem.eql(u8, name, "error"))
                &cb.@"error"
            else
                continue;
            if (slot.* != null) return error.Malformed;
            const raw = if (eq < pair.len) pair[eq + 1 ..] else "";
            const value = try decode(raw, buf[used..]);
            // RFC 6749 Appendix A: 1*VSCHAR, never empty.
            if (value.len == 0 or value.len > max_value) return error.Malformed;
            for (value) |c| if (c < 0x20 or c > 0x7e) return error.Malformed;
            used += value.len;
            slot.* = value;
        }
        return cb;
    }
};

/// `raw` with `+` as a space and `%XX` decoded into `out`.
fn decode(raw: []const u8, out: []u8) error{Malformed}![]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (n += 1) {
        if (n >= out.len) return error.Malformed;
        var c = raw[i];
        if (c == '%') {
            if (raw.len - i < 3) return error.Malformed;
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return error.Malformed;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return error.Malformed;
            c = hi * 16 + lo;
            i += 3;
        } else {
            if (c == '+') c = ' ';
            i += 1;
        }
        out[n] = c;
    }
    return out[0..n];
}

/// The device authorization response (RFC 8628 §3.2), checked.
pub const Device = struct {
    device_code: []const u8,
    user_code: []const u8,
    verification_uri: []const u8,
    verification_uri_complete: ?[]const u8 = null,
    /// Seconds, clamped to 1..`max_expires_s`.
    expires_in: u32,
    /// Seconds, at least `min_interval_s`, at most `max_expires_s`
    /// (never shortened otherwise); `default_interval_s` when the server
    /// gave none.
    interval: u32,
};

/// Reads a device authorization response into `arena`. `BadResponse`:
/// not a JSON object of the right types, a field twice, a device code
/// or user code empty, past its bound or not printable ASCII, a
/// verification URI that isn't `https` (or `http` to this machine).
pub fn parseDevice(arena: std.mem.Allocator, body: []const u8) error{ OutOfMemory, BadResponse }!Device {
    const Raw = struct {
        device_code: []const u8,
        user_code: []const u8,
        verification_uri: []const u8,
        verification_uri_complete: ?[]const u8 = null,
        expires_in: i64,
        interval: ?i64 = null,
    };
    const raw = std.json.parseFromSliceLeaky(Raw, arena, body, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadResponse,
    };
    if (!printable(raw.device_code, max_device_code) or !printable(raw.user_code, max_user_code)) return error.BadResponse;
    checkEndpoint(raw.verification_uri) catch return error.BadResponse;
    if (raw.verification_uri_complete) |u| checkEndpoint(u) catch return error.BadResponse;
    return .{
        .device_code = raw.device_code,
        .user_code = raw.user_code,
        .verification_uri = raw.verification_uri,
        .verification_uri_complete = raw.verification_uri_complete,
        .expires_in = @intCast(std.math.clamp(raw.expires_in, 1, max_expires_s)),
        .interval = @intCast(std.math.clamp(raw.interval orelse default_interval_s, min_interval_s, max_expires_s)),
    };
}

fn printable(s: []const u8, max: usize) bool {
    if (s.len == 0 or s.len > max) return false;
    for (s) |c| if (c < 0x20 or c > 0x7e) return false;
    return true;
}

/// What a token endpoint answered (RFC 6749 §5.1, §5.2; RFC 8628
/// §3.5): an access token, or an `error` code.
pub const TokenAnswer = union(enum) {
    token,
    @"error": []const u8,
};

/// Reads a token response: its `error` (whatever the HTTP status:
/// GitHub answers errors with a 200), else `token` when it has an
/// `access_token` string. `BadResponse`: not a JSON object, a field
/// twice or of the wrong type, neither.
pub fn parseToken(arena: std.mem.Allocator, body: []const u8) error{ OutOfMemory, BadResponse }!TokenAnswer {
    const Raw = struct { access_token: ?[]const u8 = null, @"error": ?[]const u8 = null };
    const raw = std.json.parseFromSliceLeaky(Raw, arena, body, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error", .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadResponse,
    };
    if (raw.@"error") |e| return .{ .@"error" = e };
    if (raw.access_token) |t| if (t.len > 0) return .token;
    return error.BadResponse;
}

/// What the browser is told once the redirect came.
pub const Page = enum { signed_in, cancelled, failed, not_found, bad_request, method, too_large };

/// The whole HTTP response for `p`: a small English page saying to go
/// back to the app (`lang`, a title, a heading, light and dark), or a
/// status for a request that isn't the redirect. Never cached, no
/// referrer, the connection closed.
// ponytail: English only until E31 (#439).
pub fn page(p: Page) []const u8 {
    const head = "Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n";
    return switch (p) {
        .signed_in => comptime ("HTTP/1.1 200 OK\r\n" ++ head ++ "\r\n" ++ html("Signed in", "You can close this tab and go back to the app.")),
        .cancelled => comptime ("HTTP/1.1 200 OK\r\n" ++ head ++ "\r\n" ++ html("Sign-in cancelled", "You can close this tab and go back to the app.")),
        .failed => comptime ("HTTP/1.1 200 OK\r\n" ++ head ++ "\r\n" ++ html("Sign-in failed", "You can close this tab and go back to the app to try again.")),
        .not_found => comptime ("HTTP/1.1 404 Not Found\r\n" ++ head ++ "\r\n" ++ html("Not found", "This isn't the page the app is waiting for.")),
        .bad_request => comptime ("HTTP/1.1 400 Bad Request\r\n" ++ head ++ "\r\n" ++ html("Not this sign-in", "This answer isn't for a sign-in the app is waiting for.")),
        .method => comptime ("HTTP/1.1 405 Method Not Allowed\r\nAllow: GET\r\n" ++ head ++ "\r\n"),
        .too_large => comptime ("HTTP/1.1 431 Request Header Fields Too Large\r\n" ++ head ++ "\r\n"),
    };
}

fn html(comptime title: []const u8, comptime text: []const u8) []const u8 {
    return "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"color-scheme\" content=\"light dark\">" ++
        "<title>" ++ title ++ "</title></head><body style=\"font-family:sans-serif;margin:3em\"><h1>" ++ title ++ "</h1><p>" ++ text ++ "</p></body></html>";
}

const testing = std.testing;

test "PKCE: RFC 7636 Appendix B's verifier and S256 challenge" {
    const bytes = [32]u8{ 116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22, 212, 37, 77, 105, 214, 191, 240, 91, 88, 5, 88, 83, 132, 141, 121 };
    const v = verifier(bytes);
    try testing.expectEqualStrings("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", &v);
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &challenge(&v));
}

test "the authorization URL: every parameter encoded, the endpoint's query kept" {
    const a: Authorize = .{ .client_id = "my app", .scope = "read:user repo", .redirect_uri = "http://127.0.0.1:5000/cb", .state = "s1", .challenge = "c1", .params = &.{.{ .name = "prompt", .value = "select_account" }} };
    const url = try authorizeUrl(testing.allocator, "https://example.org/authorize", a);
    defer testing.allocator.free(url);
    try testing.expectEqualStrings("https://example.org/authorize?response_type=code&client_id=my%20app&redirect_uri=http%3A%2F%2F127.0.0.1%3A5000%2Fcb&scope=read%3Auser%20repo&state=s1&code_challenge=c1&code_challenge_method=S256&prompt=select_account", url);
    const kept = try authorizeUrl(testing.allocator, "https://example.org/a?tenant=x", .{ .client_id = "c", .redirect_uri = "r", .state = "s", .challenge = "h" });
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("https://example.org/a?tenant=x&response_type=code&client_id=c&redirect_uri=r&state=s&code_challenge=h&code_challenge_method=S256", kept);
}

test "endpoints and parameters refused: http to another host, a fragment, zui's own names, past max_url" {
    for ([_][]const u8{ "http://example.org/a", "ftp://example.org", "https://example.org/a#f", "https:///a", "https://exa mple.org", "javascript:alert(1)", "/relative" }) |bad| {
        try testing.expectError(error.InvalidUrl, checkEndpoint(bad));
    }
    for ([_][]const u8{ "https://example.org/a", "http://127.0.0.1:8080/x", "http://[::1]:1/x" }) |ok| try checkEndpoint(ok);
    const a: Authorize = .{ .client_id = "c", .redirect_uri = "r", .state = "s", .challenge = "h", .params = &.{.{ .name = "state", .value = "mine" }} };
    try testing.expectError(error.InvalidOptions, authorizeUrl(testing.allocator, "https://example.org/a", a));
    const long: [Net.max_url]u8 = @splat('a');
    try testing.expectError(error.InvalidUrl, authorizeUrl(testing.allocator, "https://example.org/a", .{ .client_id = &long, .redirect_uri = "r", .state = "s", .challenge = "h" }));
}

test "a callback's code and state decoded; unknown names ignored" {
    var buf: [max_query]u8 = undefined;
    const cb = try Callback.parse("code=a%2Bb+c&state=xyz&session_state=1&iss=https%3A%2F%2Fx", &buf);
    try testing.expectEqualStrings("a+b c", cb.code.?);
    try testing.expectEqualStrings("xyz", cb.state.?);
    try testing.expectEqual(null, cb.@"error");
    const err = try Callback.parse("error=access_denied&state=xyz", &buf);
    try testing.expectEqualStrings("access_denied", err.@"error".?);
}

test "a callback with a parameter twice, a bad escape, a control character or too long is refused" {
    var buf: [max_query]u8 = undefined;
    const long: [max_value + 1]u8 = @splat('a');
    for ([_][]const u8{ "code=a&code=b&state=s", "state=a&state=a", "error=x&error=y", "code=%4", "code=%zz", "code=a%0Ab", "code=a%7Fb", "code=" ++ long }) |bad| {
        try testing.expectError(error.Malformed, Callback.parse(bad, &buf));
    }
}

test "a callback's every prefix and every byte flipped parses or is refused, never a panic" {
    var buf: [max_query]u8 = undefined;
    const q = "code=4%2F0AX4XfWh&state=dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk&scope=email+openid";
    for (0..q.len) |n| _ = Callback.parse(q[0..n], &buf) catch {};
    var flipped: [q.len]u8 = q.*;
    for (0..q.len) |i| for (0..8) |bit| {
        flipped[i] ^= @as(u8, 1) << @intCast(bit);
        _ = Callback.parse(&flipped, &buf) catch {};
        flipped[i] = q[i];
    };
}

test "the device response read, interval and expiry clamped; bad ones refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parseDevice(a, "{\"device_code\":\"3584d83530557fdd1f46af8289938c8ef79f9dc5\",\"user_code\":\"WDJB-MJHT\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":900,\"interval\":5,\"extra\":[1,{\"x\":2}]}");
    try testing.expectEqualStrings("WDJB-MJHT", d.user_code);
    try testing.expectEqualStrings("https://github.com/login/device", d.verification_uri);
    try testing.expectEqual(900, d.expires_in);
    try testing.expectEqual(5, d.interval);
    const clamped = try parseDevice(a, "{\"device_code\":\"d\",\"user_code\":\"u\",\"verification_uri\":\"https://x.org\",\"expires_in\":99999999,\"interval\":0}");
    try testing.expectEqual(max_expires_s, clamped.expires_in);
    try testing.expectEqual(min_interval_s, clamped.interval);
    const no_interval = try parseDevice(a, "{\"device_code\":\"d\",\"user_code\":\"u\",\"verification_uri\":\"https://x.org\",\"expires_in\":-5}");
    try testing.expectEqual(default_interval_s, no_interval.interval);
    try testing.expectEqual(1, no_interval.expires_in);
    for ([_][]const u8{
        "{\"device_code\":\"d\",\"verification_uri\":\"https://x.org\",\"expires_in\":9}", // no user code
        "{\"device_code\":\"d\",\"user_code\":5,\"verification_uri\":\"https://x.org\",\"expires_in\":9}",
        "{\"device_code\":\"d\",\"user_code\":\"u\",\"verification_uri\":\"javascript:alert(1)\",\"expires_in\":9}",
        "{\"device_code\":\"d\",\"user_code\":\"u\",\"verification_uri\":\"http://evil.example/\",\"expires_in\":9}",
        "{\"device_code\":\"d\",\"user_code\":\"u\",\"user_code\":\"v\",\"verification_uri\":\"https://x.org\",\"expires_in\":9}",
        "{\"device_code\":\"d\",\"user_code\":\"u\\n\",\"verification_uri\":\"https://x.org\",\"expires_in\":9}",
        "{\"device_code\":\"\",\"user_code\":\"u\",\"verification_uri\":\"https://x.org\",\"expires_in\":9}",
        "[]",
        "device_code=d&user_code=u",
    }) |bad| try testing.expectError(error.BadResponse, parseDevice(a, bad));
}

test "deep nesting in an ignored field is bounded work, never a crash" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try body.appendSlice(testing.allocator, "{\"x\":");
    for (0..30000) |_| try body.append(testing.allocator, '[');
    for (0..30000) |_| try body.append(testing.allocator, ']');
    try body.appendSlice(testing.allocator, ",\"access_token\":\"t\"}");
    _ = parseToken(arena.allocator(), body.items) catch {};
}

test "a token response: its error whatever the status, a token, or a bad response" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("authorization_pending", (try parseToken(a, "{\"error\":\"authorization_pending\",\"error_description\":\"wait\"}")).@"error");
    try testing.expectEqual(TokenAnswer.token, try parseToken(a, "{\"access_token\":\"gho_x\",\"token_type\":\"bearer\",\"scope\":\"\"}"));
    for ([_][]const u8{ "access_token=gho_x&scope=", "{}", "{\"access_token\":\"\"}", "{\"access_token\":5}", "{\"error\":\"a\",\"error\":\"b\"}" }) |bad| {
        try testing.expectError(error.BadResponse, parseToken(a, bad));
    }
}

test "form bodies for the code exchange and the device flow" {
    const ex = try exchangeBody(testing.allocator, "4/0A+b", "dBjf", "http://127.0.0.1:1/cb", "c id");
    defer testing.allocator.free(ex);
    try testing.expectEqualStrings("grant_type=authorization_code&code=4%2F0A%2Bb&redirect_uri=http%3A%2F%2F127.0.0.1%3A1%2Fcb&client_id=c%20id&code_verifier=dBjf", ex);
    const dev = try deviceBody(testing.allocator, "c", "", &.{.{ .name = "audience", .value = "a" }});
    defer testing.allocator.free(dev);
    try testing.expectEqualStrings("client_id=c&audience=a", dev);
    const poll = try devicePollBody(testing.allocator, "dc", "c");
    defer testing.allocator.free(poll);
    try testing.expectEqualStrings("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&device_code=dc&client_id=c", poll);
}

fn urlAll(gpa: std.mem.Allocator) !void {
    const u = try authorizeUrl(gpa, "https://example.org/a", .{ .client_id = "c", .scope = "s", .redirect_uri = "r", .state = "s", .challenge = "h", .params = &.{.{ .name = "p", .value = "v" }} });
    gpa.free(u);
    const b = try exchangeBody(gpa, "c", "v", "r", "i");
    gpa.free(b);
}

test "out of memory building a URL or a body leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, urlAll, .{});
}

test "review: endpoints with a backslash or userinfo are refused; an endpoint ending in & keeps its ?" {
    for ([_][]const u8{ "http://evil.example\\@127.0.0.1/", "http://u@127.0.0.1@evil.example/", "https://user:pw@example.org/a", "https://example.org\\a" }) |bad| {
        try testing.expectError(error.InvalidUrl, checkEndpoint(bad));
    }
    const u = try authorizeUrl(testing.allocator, "https://x.org/a&", .{ .client_id = "c", .redirect_uri = "r", .state = "s", .challenge = "h" });
    defer testing.allocator.free(u);
    try testing.expect(std.mem.startsWith(u8, u, "https://x.org/a&?response_type=code&"));
}

test "review: an empty code or state is malformed (RFC 6749 A.11, A.5); a query of max_query is read, one more isn't" {
    var buf: [max_query]u8 = undefined;
    for ([_][]const u8{ "code=&state=s", "code&state=s", "code=c&state=" }) |bad| try testing.expectError(error.Malformed, Callback.parse(bad, &buf));
    var q: [max_query + 1]u8 = @splat('a');
    @memcpy(q[0..5], "code=");
    @memcpy(q[max_query - 8 ..][0..8], "&state=s");
    try testing.expectError(error.Malformed, Callback.parse(&q, &buf)); // the code past max_value
    try testing.expectError(error.Malformed, Callback.parse(&q, &buf));
    @memcpy(q[0..5], "xode=");
    _ = try Callback.parse(q[0..max_query], &buf);
    try testing.expectError(error.Malformed, Callback.parse(&q, &buf));
}

test "review: device and token bodies, every prefix and every byte flipped, read or are refused, never a panic" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bodies = [_][]const u8{
        "{\"device_code\":\"3584d83530557fdd1f46af8289938c8ef79f9dc5\",\"user_code\":\"WDJB-MJHT\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":900,\"interval\":5}",
        "{\"access_token\":\"gho_16C7e42F292c6912E7710c838347Ae178B4a\",\"token_type\":\"bearer\",\"scope\":\"repo,gist\"}",
    };
    for (bodies) |b| {
        for (0..b.len) |n| {
            _ = parseDevice(arena.allocator(), b[0..n]) catch {};
            _ = parseToken(arena.allocator(), b[0..n]) catch {};
        }
        const flipped = try arena.allocator().dupe(u8, b);
        for (0..b.len) |i| for (0..8) |bit| {
            flipped[i] ^= @as(u8, 1) << @intCast(bit);
            _ = parseDevice(arena.allocator(), flipped) catch {};
            _ = parseToken(arena.allocator(), flipped) catch {};
            flipped[i] = b[i];
        };
    }
}

test "review: a device response's interval is never shortened; past the code's life it never polls" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const d = try parseDevice(arena.allocator(), "{\"device_code\":\"d\",\"user_code\":\"u\",\"verification_uri\":\"https://x.org/d\",\"expires_in\":900,\"interval\":120}");
    try testing.expectEqual(120, d.interval);
    const none = try parseDevice(arena.allocator(), "{\"device_code\":\"d\",\"user_code\":\"u\",\"verification_uri\":\"https://x.org/d\",\"expires_in\":900}");
    try testing.expectEqual(default_interval_s, none.interval);
}

test "review: the endpoint's query or the extras naming a field zui writes, or one twice, are refused" {
    const base: Authorize = .{ .client_id = "new", .redirect_uri = "r", .state = "s", .challenge = "h" };
    for ([_][]const u8{ "https://example.org/a?client_id=old", "https://example.org/a?tenant=x&%73tate=y", "https://example.org/a?x=1&scope" }) |e| {
        try testing.expectError(error.InvalidUrl, authorizeUrl(testing.allocator, e, base));
    }
    var a = base;
    a.params = &.{.{ .name = "audience", .value = "x" }};
    try testing.expectError(error.InvalidUrl, authorizeUrl(testing.allocator, "https://example.org/a?audience=y", a));
    a.params = &.{ .{ .name = "audience", .value = "x" }, .{ .name = "audience", .value = "y" } };
    try testing.expectError(error.InvalidOptions, authorizeUrl(testing.allocator, "https://example.org/a", a));
    const kept = try authorizeUrl(testing.allocator, "https://example.org/a?tenant=x", base);
    testing.allocator.free(kept);
}

test "review: a nonempty query ending in ? gets an &" {
    const url = try authorizeUrl(testing.allocator, "https://example.org/a?tenant=x?", .{ .client_id = "c", .redirect_uri = "r", .state = "s", .challenge = "h" });
    defer testing.allocator.free(url);
    try testing.expectEqualStrings("https://example.org/a?tenant=x?&response_type=code&client_id=c&redirect_uri=r&state=s&code_challenge=h&code_challenge_method=S256", url);
    const bare = try authorizeUrl(testing.allocator, "https://example.org/a?", .{ .client_id = "c", .redirect_uri = "r", .state = "s", .challenge = "h" });
    defer testing.allocator.free(bare);
    try testing.expect(std.mem.startsWith(u8, bare, "https://example.org/a?response_type=code&"));
}

test "review: a callback's names are decoded before they are matched" {
    var buf: [max_query]u8 = undefined;
    const cb = try Callback.parse("code=ok&%73tate=s", &buf);
    try testing.expectEqualStrings("s", cb.state.?);
    try testing.expectError(error.Malformed, Callback.parse("state=s&%73tate=t", &buf));
    _ = try Callback.parse("code=ok&x%zz=1", &buf); // a bad escape in a name that isn't ours: ignored
}

test "review: the URL's limit holds as it is built: many long extras end it early" {
    var params: [max_params]Param = undefined;
    const spaces: [max_value]u8 = @splat(' ');
    var names: [max_params][8]u8 = undefined;
    for (&params, &names, 0..) |*p, *n, i| p.* = .{ .name = std.fmt.bufPrint(n, "x{d}", .{i}) catch unreachable, .value = &spaces };
    // Built in a fixed budget: growing past the limit before refusing
    // would be OutOfMemory here, not InvalidUrl. The same on every
    // system, where a count of bytes allocated depends on how often the
    // allocator could grow in place.
    var budget: [4 * Net.max_url]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&budget);
    try testing.expectError(error.InvalidUrl, authorizeUrl(fixed.allocator(), "https://example.org/a", .{ .client_id = "c", .redirect_uri = "r", .state = "s", .challenge = "h", .params = &params }));
    var too_many: [max_params + 1]Param = @splat(.{ .name = "x", .value = "" });
    for (&too_many, 0..) |*p, i| p.name = names[i % max_params][0..2];
    try testing.expectError(error.InvalidOptions, checkParams(&too_many));
}

test "review: plain http only to a loopback address, never the name localhost" {
    try testing.expectError(error.InvalidUrl, checkEndpoint("http://localhost/x"));
    try checkEndpoint("https://localhost/x");
}
