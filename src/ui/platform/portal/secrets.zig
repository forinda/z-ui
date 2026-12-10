// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `zui.secrets`: secrets kept in the desktop's keyring (GNOME Keyring,
//! KWallet, KeePassXC: whatever owns `org.freedesktop.secrets`), filed
//! by the app's id and an account. What an app asks (`Key`), what comes
//! back (`Answer`, `Frame.secrets`), and the Secret Service API's bodies,
//! written and read. The calls go over the desktop's session bus
//! (`portal/SecretService.zig`); this part builds and is tested
//! everywhere.
//!
//! An item's attributes are `xdg:schema` (the app id, as libsecret
//! names a schema) and `account`, so `secret-tool lookup xdg:schema
//! com.example.App account alice` finds what an app stored.
//!
//! Secrets are never logged. Replies from the bus are untrusted: read
//! with every length checked, a value past `max_secret` refused.
//!
//! Spec: https://specifications.freedesktop.org/secret-service-spec/latest/
//! (OpenSession, ReadAlias, SearchItems, Unlock, GetSecret, CreateItem,
//! Delete, Prompt; the "plain" algorithm).

const std = @import("std");
const wire = @import("../dbus/wire.zig");
const app_id = @import("../app_id.zig");

/// What a secret is filed under: the app's id (a reverse DNS name,
/// `com.example.App`) and an account of the app's choosing (a user name,
/// an email, a server), 1 to `max_account` bytes of UTF-8 without NULs.
pub const Key = struct {
    app_id: []const u8,
    account: []const u8,
};

/// What was asked.
pub const Op = enum { store, look_up, delete };

/// Why an answered op has no result.
pub const Error = error{
    OutOfMemory,
    /// No keyring: no session bus, nothing owns `org.freedesktop.secrets`
    /// (or the sandbox hides it), the "plain" session refused, no default
    /// collection, or the bus went. Nothing is kept anywhere else: never
    /// a plain file.
    NoKeyring,
    /// The user dismissed the desktop's prompt (to unlock the keyring, or
    /// to confirm).
    Dismissed,
    /// Still locked after asking to unlock it.
    Locked,
    /// The keyring refused, or answered what can't be read (logged at
    /// info, never the secret).
    Failed,
};

/// What `Frame.storeSecret`, `lookUpSecret` and `deleteSecret` refuse
/// at once, nothing sent.
pub const StartError = error{
    OutOfMemory,
    /// An app id that isn't a reverse DNS name, or an account or label
    /// that isn't UTF-8 without NULs, empty (the account) or past
    /// `max_account`.
    InvalidKey,
    /// A secret past `max_secret`.
    TooLarge,
    /// `max_queued` ops already wait.
    Busy,
    /// No desktop connection (`Ui.connectDesktop`), its bus gone, or not
    /// Linux.
    NoKeyring,
};

/// An op answered (`Frame.secrets`).
pub const Answer = struct {
    /// The id `storeSecret`, `lookUpSecret` or `deleteSecret` gave.
    id: u32,
    op: Op,
    /// A look-up's secret, or null when none is stored; null for a store
    /// and a delete (deleting none is no error). The bytes are the
    /// frame's only: zeroed and freed when the next frame begins, so
    /// copy what's kept (and zero the copy when done with it,
    /// `std.crypto.secureZero`).
    result: Error!?[]const u8,
};

/// The longest account or label.
pub const max_account = 255;
/// The largest secret: a token, a password, a key; not a file.
pub const max_secret = 64 << 10;
/// The most object paths read from a search or an unlock; a delete
/// deletes these, and the rest the next time.
pub const max_items = 32;
/// The most ops waiting their turn (they run one at a time).
pub const max_queued = 16;

/// The Secret Service's bus name, object and interfaces.
pub const service_name = "org.freedesktop.secrets";
pub const service_path = "/org/freedesktop/secrets";
pub const service_iface = "org.freedesktop.Secret.Service";
pub const collection_iface = "org.freedesktop.Secret.Collection";
pub const item_iface = "org.freedesktop.Secret.Item";
pub const session_iface = "org.freedesktop.Secret.Session";
pub const prompt_iface = "org.freedesktop.Secret.Prompt";
/// The path the spec uses for "no object": no prompt needed, no alias.
pub const none_path = "/";
/// The content type a secret is stored with.
pub const content_type = "text/plain";

/// Checks what an op is given.
pub fn check(key: Key, label: []const u8, secret: []const u8) error{ InvalidKey, TooLarge }!void {
    if (!app_id.valid(key.app_id) or key.account.len == 0) return error.InvalidKey;
    for ([_][]const u8{ key.account, label }) |s|
        if (s.len > max_account or !wire.validString(s)) return error.InvalidKey;
    if (secret.len > max_secret) return error.TooLarge;
}

/// The answer an error reply named `name` gives: no service (or none
/// this sandbox may see, or "plain" not supported) is `NoKeyring`,
/// `IsLocked` is `Locked`, anything else `Failed`.
pub fn errorOf(name: []const u8) Error {
    const none = [_][]const u8{
        "org.freedesktop.DBus.Error.ServiceUnknown",
        "org.freedesktop.DBus.Error.NameHasNoOwner",
        "org.freedesktop.DBus.Error.AccessDenied",
        "org.freedesktop.DBus.Error.NotSupported",
    };
    for (none) |n| if (std.mem.eql(u8, name, n)) return error.NoKeyring;
    if (std.mem.startsWith(u8, name, "org.freedesktop.DBus.Error.Spawn.")) return error.NoKeyring; // activation failed
    if (std.mem.eql(u8, name, "org.freedesktop.Secret.Error.IsLocked")) return error.Locked;
    return error.Failed;
}

// Bodies sent

/// `OpenSession(s algorithm, v input)`: "plain", no input.
// ponytail: "plain": the secret crosses the session bus in clear, seen
// only by the same user (who can read the unlocked keyring anyway), as
// libsecret's fallback; dh-ietf1024-sha256-aes128-cbc-pkcs7 with
// std.crypto (ff, aes, hkdf) hides it from bus monitors.
pub fn writeOpenSession(w: *wire.Writer) wire.Writer.Error!void {
    try w.string("plain");
    try w.variant("s");
    try w.string("");
}

/// The attributes `key` files a secret under (`a{ss}`).
pub fn writeAttributes(w: *wire.Writer, key: Key) wire.Writer.Error!void {
    const a = try w.beginArray('{');
    try w.structure();
    try w.string("xdg:schema");
    try w.string(key.app_id);
    try w.structure();
    try w.string("account");
    try w.string(key.account);
    try w.endArray(a);
}

/// `CreateItem(a{sv} properties, (oayays) secret, b replace)`: the
/// label and attributes, the secret in `session` (plain: no
/// parameters), replacing an item with the same attributes.
pub fn writeCreateItem(w: *wire.Writer, key: Key, label: []const u8, session: []const u8, secret: []const u8) wire.Writer.Error!void {
    const props = try w.beginArray('{');
    try w.structure();
    try w.string(item_iface ++ ".Label");
    try w.variant("s");
    try w.string(label);
    try w.structure();
    try w.string(item_iface ++ ".Attributes");
    try w.variant("a{ss}");
    try writeAttributes(w, key);
    try w.endArray(props);
    try w.structure();
    try w.objectPath(session);
    try w.endArray(try w.beginArray('y'));
    const value = try w.beginArray('y');
    for (secret) |b| try w.byte(b);
    try w.endArray(value);
    try w.string(content_type);
    try w.boolean(true);
}

/// An `ao` of `paths` (Unlock's argument).
pub fn writePaths(w: *wire.Writer, paths: []const []const u8) wire.Writer.Error!void {
    const a = try w.beginArray('o');
    for (paths) |p| try w.objectPath(p);
    try w.endArray(a);
}

// Replies read

/// OpenSession's reply `(v output, o result)`: the session's path.
pub fn readSession(r: *wire.Reader) wire.Error![]const u8 {
    if (r.peek() != 'v') return error.Malformed;
    try r.skip(); // the output: nothing for "plain"
    const path = try r.objectPath();
    if (std.mem.eql(u8, path, none_path)) return error.Malformed;
    return path;
}

/// Up to `max_items` object paths of an `ao` (the rest checked and
/// skipped), into `out`; returns how many.
pub fn readPaths(r: *wire.Reader, out: *[max_items][]const u8) wire.Error!usize {
    var a = try r.array();
    if (a.peek() != 'o' and a.peek() != null) return error.Malformed;
    var n: usize = 0;
    while (a.peek() != null) {
        const p = try a.objectPath();
        if (n < max_items) {
            out[n] = p;
            n += 1;
        }
    }
    return n;
}

/// GetSecret's reply `(oayays)`: the secret's value, which must be in
/// `session` with no parameters (plain) and at most `max_secret` bytes.
/// Borrows the reply.
pub fn readSecret(r: *wire.Reader, session: []const u8) wire.Error![]const u8 {
    var s = try r.structure();
    const in = try s.objectPath();
    const params = try s.bytes();
    const value = try s.bytes();
    _ = try s.string();
    if (s.peek() != null or r.peek() != null) return error.Malformed;
    if (!std.mem.eql(u8, in, session) or params.len != 0 or value.len > max_secret) return error.Malformed;
    return value;
}

/// `Prompt.Completed(b dismissed, v result)`: whether the user dismissed
/// it (the result isn't trusted: the next call finds out).
pub fn readCompleted(r: *wire.Reader) wire.Error!bool {
    const dismissed = try r.boolean();
    if (r.peek() != 'v') return error.Malformed;
    try r.skip();
    return dismissed;
}

const testing = std.testing;

test "an app id that isn't one, an account or label that isn't a D-Bus string or is too long, a secret too big: refused" {
    try check(.{ .app_id = "com.example.App", .account = "alice" }, "Example", "s3cret");
    try testing.expectError(error.InvalidKey, check(.{ .app_id = "example", .account = "alice" }, "", ""));
    try testing.expectError(error.InvalidKey, check(.{ .app_id = "com.example.App", .account = "" }, "", ""));
    try testing.expectError(error.InvalidKey, check(.{ .app_id = "com.example.App", .account = "b\x00c" }, "", ""));
    try testing.expectError(error.InvalidKey, check(.{ .app_id = "com.example.App", .account = "\xff" }, "", ""));
    var big: [max_secret + 1]u8 = @splat('x');
    try testing.expectError(error.InvalidKey, check(.{ .app_id = "com.example.App", .account = big[0 .. max_account + 1] }, "", ""));
    try testing.expectError(error.InvalidKey, check(.{ .app_id = "com.example.App", .account = "a" }, big[0 .. max_account + 1], ""));
    try check(.{ .app_id = "com.example.App", .account = big[0..max_account] }, "", "");
    try testing.expectError(error.TooLarge, check(.{ .app_id = "com.example.App", .account = "b" }, "", &big));
    try check(.{ .app_id = "com.example.App", .account = "b" }, "", big[0..max_secret]);
}

test "error replies: no service is NoKeyring, IsLocked is Locked, the rest Failed" {
    try testing.expectEqual(error.NoKeyring, errorOf("org.freedesktop.DBus.Error.ServiceUnknown"));
    try testing.expectEqual(error.NoKeyring, errorOf("org.freedesktop.DBus.Error.AccessDenied"));
    try testing.expectEqual(error.NoKeyring, errorOf("org.freedesktop.DBus.Error.NotSupported"));
    try testing.expectEqual(error.NoKeyring, errorOf("org.freedesktop.DBus.Error.Spawn.ExecFailed"));
    try testing.expectEqual(error.Locked, errorOf("org.freedesktop.Secret.Error.IsLocked"));
    try testing.expectEqual(error.Failed, errorOf("org.freedesktop.Secret.Error.NoSuchObject"));
    try testing.expectEqual(error.Failed, errorOf(""));
}

test "CreateItem's body: label, attributes, the secret in the session, replace" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try writeCreateItem(&w, .{ .app_id = "com.example.App", .account = "alice" }, "Example token", "/s/1", "s3cret");
    var r: wire.Reader = .init(body.items, "a{sv}(oayays)b", .little);
    var props = try r.array();
    var label = try props.structure();
    try testing.expectEqualStrings("org.freedesktop.Secret.Item.Label", try label.string());
    var lv = try label.variant();
    try testing.expectEqualStrings("Example token", try lv.string());
    var attrs = try props.structure();
    try testing.expectEqualStrings("org.freedesktop.Secret.Item.Attributes", try attrs.string());
    var av = try attrs.variant();
    var map = try av.array();
    const want = [_][2][]const u8{ .{ "xdg:schema", "com.example.App" }, .{ "account", "alice" } };
    for (want) |kv| {
        var e = try map.structure();
        try testing.expectEqualStrings(kv[0], try e.string());
        try testing.expectEqualStrings(kv[1], try e.string());
    }
    try testing.expect(map.peek() == null);
    try testing.expect(props.peek() == null);
    var s = try r.structure();
    try testing.expectEqualStrings("/s/1", try s.objectPath());
    try testing.expectEqual(0, (try s.bytes()).len);
    try testing.expectEqualStrings("s3cret", try s.bytes());
    try testing.expectEqualStrings(content_type, try s.string());
    try testing.expect(try r.boolean());
    try testing.expect(r.peek() == null);
}

test "the writers fail cleanly out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(gpa);
            var w: wire.Writer = .init(gpa, &body);
            try writeCreateItem(&w, .{ .app_id = "com.example.App", .account = "alice" }, "l", "/s/1", "secret");
            try writePaths(&w, &.{ "/a", "/b" });
            try writeOpenSession(&w);
        }
    }.run, .{});
}

/// A GetSecret reply's body, for the reader's tests.
fn secretBody(out: *std.ArrayList(u8), session: []const u8, params: []const u8, value: []const u8) !void {
    var w: wire.Writer = .init(testing.allocator, out);
    try w.structure();
    try w.objectPath(session);
    const p = try w.beginArray('y');
    for (params) |b| try w.byte(b);
    try w.endArray(p);
    const v = try w.beginArray('y');
    for (value) |b| try w.byte(b);
    try w.endArray(v);
    try w.string(content_type);
}

test "GetSecret's reply: the value in our session; another session, parameters, too big, cut short or flipped: an error" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    try secretBody(&body, "/s/1", "", "s3cret");
    var r: wire.Reader = .init(body.items, "(oayays)", .little);
    try testing.expectEqualStrings("s3cret", try readSecret(&r, "/s/1"));
    r = .init(body.items, "(oayays)", .little);
    try testing.expectError(error.Malformed, readSecret(&r, "/s/2"));
    r = .init(body.items, "(oayay)", .little);
    try testing.expectError(error.Malformed, readSecret(&r, "/s/1"));
    r = .init(body.items, "(oayays)s", .little);
    try testing.expectError(error.Malformed, readSecret(&r, "/s/1"));
    // Every prefix, every byte flipped: an error or a value of ours, never
    // a panic or a read out of bounds.
    for (0..body.items.len) |n| {
        r = .init(body.items[0..n], "(oayays)", .little);
        try testing.expectError(error.Malformed, readSecret(&r, "/s/1"));
    }
    for (0..body.items.len) |i| {
        const copy = try testing.allocator.dupe(u8, body.items);
        defer testing.allocator.free(copy);
        copy[i] ^= 0xff;
        r = .init(copy, "(oayays)", .little);
        if (readSecret(&r, "/s/1")) |v| try testing.expect(v.len <= max_secret) else |_| {}
    }
    body.clearRetainingCapacity();
    try secretBody(&body, "/s/1", "iv", "s3cret");
    r = .init(body.items, "(oayays)", .little);
    try testing.expectError(error.Malformed, readSecret(&r, "/s/1"));
    body.clearRetainingCapacity();
    const big = try testing.allocator.alloc(u8, max_secret + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try secretBody(&body, "/s/1", "", big);
    r = .init(body.items, "(oayays)", .little);
    try testing.expectError(error.Malformed, readSecret(&r, "/s/1"));
}

test "paths past max_items are skipped; the wrong types are refused" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    const a = try w.beginArray('o');
    for (0..max_items + 3) |i| {
        var buf: [16]u8 = undefined;
        try w.objectPath(try std.fmt.bufPrint(&buf, "/i/{d}", .{i}));
    }
    try w.endArray(a);
    var out: [max_items][]const u8 = undefined;
    var r: wire.Reader = .init(body.items, "ao", .little);
    try testing.expectEqual(max_items, try readPaths(&r, &out));
    try testing.expectEqualStrings("/i/0", out[0]);
    try testing.expectEqualStrings("/i/31", out[max_items - 1]);
    r = .init(body.items, "as", .little);
    try testing.expectError(error.Malformed, readPaths(&r, &out));
    for (0..body.items.len) |n| {
        r = .init(body.items[0..n], "ao", .little);
        try testing.expectError(error.Malformed, readPaths(&r, &out));
    }
}

test "Completed: dismissed or not; the wrong signature is refused" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.boolean(true);
    try w.variant("s");
    try w.string("");
    var r: wire.Reader = .init(body.items, "bv", .little);
    try testing.expect(try readCompleted(&r));
    r = .init(body.items, "b", .little);
    try testing.expectError(error.Malformed, readCompleted(&r));
    r = .init(body.items, "bs", .little);
    try testing.expectError(error.Malformed, readCompleted(&r));
}

test "OpenSession's reply: the session path, never /" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try w.variant("s");
    try w.string("");
    try w.objectPath("/org/freedesktop/secrets/session/s1");
    var r: wire.Reader = .init(body.items, "vo", .little);
    try testing.expectEqualStrings("/org/freedesktop/secrets/session/s1", try readSession(&r));
    r = .init(body.items, "so", .little);
    try testing.expectError(error.Malformed, readSession(&r));
    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.variant("s");
    try w.string("");
    try w.objectPath("/");
    r = .init(body.items, "vo", .little);
    try testing.expectError(error.Malformed, readSession(&r));
}
