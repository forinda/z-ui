// SPDX-License-Identifier: MIT

//! One instance per app (`Ui.singleInstance`): the pieces of
//! `org.freedesktop.Application` that build and are tested everywhere:
//! where the object lives (`objectPath`), the arguments a second launch
//! sends (`appendUri`, `writeOpen`, `writePlatformData`), and what the
//! running app makes of a call (`read` → `Activation`). The bus side is
//! in `portal/Desktop.zig` (`claim`).
//!
//! The first instance owns the app id on the session bus and exports
//! the interface at the path made from it; a second launch finds the
//! name taken, calls `Open` with its files (or `Activate` with none) on
//! the owner and exits. Anyone on the bus may call the exported object,
//! so every call is checked: its signature, how many URIs and how long,
//! which schemes (`open_uri.check`: a link the app would open itself),
//! the action's name. URIs with one of the app's own schemes
//! (`Ui.url_schemes`: reverse DNS names it controls, RFC 8252 §7.1) are
//! kept as they came; a launch for one (`Exec=app %U`) hands it on as it
//! is. The launcher's activation token (xdg-activation)
//! rides along in the platform data, so the running window may take
//! focus.
//!
//! Spec: https://specifications.freedesktop.org/desktop-entry-spec/latest/dbus.html
//! (org.freedesktop.Application, the object path);
//! https://wayland.app/protocols/xdg-activation-v1 (the token);
//! https://www.rfc-editor.org/rfc/rfc8089 (file URIs);
//! https://www.rfc-editor.org/rfc/rfc8252#section-7.1 (private-use URI
//! schemes), §8.6 (any app may claim one);
//! https://www.rfc-editor.org/rfc/rfc3986#section-3.1 (scheme syntax).

const std = @import("std");
const wire = @import("../dbus/wire.zig");
const open_uri = @import("open_uri.zig");
const app_id = @import("../app_id.zig");

/// The interface the first instance exports.
pub const interface = "org.freedesktop.Application";
/// The most URIs one `Open` may carry; more is refused whole. A second
/// launch with more sends several calls.
pub const max_files = 64;
/// The longest URI taken (bytes).
pub const max_uri = 4096;
/// The longest action name or activation token taken.
pub const max_action = 64;
/// The longest activation token kept; a longer one is dropped.
pub const max_token = 256;
/// The longest string parameter of an action.
pub const max_parameter = 4096;
/// Most environment entries a hand-off carries; past it none are kept.
pub const max_environ = 1024;
/// Most bytes of environment entries a hand-off carries, all together;
/// past it none are kept.
pub const max_environ_bytes = 256 * 1024;
/// The longest object path: an app id and its leading slash.
pub const max_path = app_id.max_len + 1;

/// What `Ui.singleInstance` found: this launch is the app's instance
/// (the first, or one of its own without a bus), or it handed its
/// arguments to the one running and should exit.
pub const Instance = enum { first, handed_off };

/// What a call asked of the running app.
pub const Kind = enum {
    /// Come to the front: the app was launched again without files.
    activate,
    /// Open `files`.
    open,
    /// Run the app's `action` (a desktop file's `Actions=`, a
    /// notification's), with its `parameter`.
    action,
};

/// One call from another launch (`Frame.activations`), in the frame's
/// arena.
pub const Activation = struct {
    kind: Kind,
    /// For `open`: local files as absolute paths (a `file:` URI,
    /// decoded), other links (`http`, `https`, `mailto`) and those with
    /// one of the app's schemes (`Ui.url_schemes`) as their URI, as they
    /// came but for the scheme, lowercased (`com.example.app:/cb`). A path starts with `/`, a URI never does. Links with other
    /// schemes are left out.
    files: []const []const u8 = &.{},
    /// For `action`: its name.
    action: []const u8 = "",
    /// For `action`: its parameter when it is one string; null for none
    /// or any other type.
    // ponytail: string parameters only; read other variant types when an
    // app's actions take them.
    parameter: ?[]const u8 = null,
    /// The launcher's xdg-activation token: what lets the window take
    /// focus (`Ui.run` hands it to the window). Empty for none.
    token: []const u8 = "",
    /// #931: the launcher's X11 startup id (`desktop-startup-id`) as it
    /// came, also when an xdg-activation `token` came beside it: what an
    /// X11 window comes forward with (its time) and ends the launch's
    /// busy cursor by. Empty for none.
    startup_id: []const u8 = "",
    /// #666: the folder the launch ran in (absolute), empty when not
    /// said: what a second launch's relative paths and a per-project
    /// tool meant.
    cwd: []const u8 = "",
    /// #666: the launch's environment, `KEY=value` entries in the order
    /// sent (an app starting tools for it uses these, as GApplication's
    /// command line carries `environ`). Empty when not sent or past
    /// `max_environ`/`max_environ_bytes`.
    environ: []const []const u8 = &.{},

    /// A deep copy in `gpa`.
    /// On `OutOfMemory` nothing is left allocated.
    pub fn dupe(a: Activation, gpa: std.mem.Allocator) error{OutOfMemory}!Activation {
        const files = try gpa.alloc([]const u8, a.files.len);
        errdefer gpa.free(files);
        var n: usize = 0;
        errdefer for (files[0..n]) |f| gpa.free(f);
        for (files, a.files) |*to, from| {
            to.* = try gpa.dupe(u8, from);
            n += 1;
        }
        const action = try gpa.dupe(u8, a.action);
        errdefer gpa.free(action);
        const parameter = if (a.parameter) |p| try gpa.dupe(u8, p) else null;
        errdefer if (parameter) |p| gpa.free(p);
        const token = try gpa.dupe(u8, a.token);
        errdefer gpa.free(token);
        const startup_id = try gpa.dupe(u8, a.startup_id);
        errdefer gpa.free(startup_id);
        const cwd = try gpa.dupe(u8, a.cwd);
        errdefer gpa.free(cwd);
        const environ = try gpa.alloc([]const u8, a.environ.len);
        errdefer gpa.free(environ);
        var m: usize = 0;
        errdefer for (environ[0..m]) |e| gpa.free(e);
        for (environ, a.environ) |*to, from| {
            to.* = try gpa.dupe(u8, from);
            m += 1;
        }
        return .{
            .kind = a.kind,
            .files = files,
            .action = action,
            .parameter = parameter,
            .token = token,
            .startup_id = startup_id,
            .cwd = cwd,
            .environ = environ,
        };
    }
};

/// The object path for `id` (a valid app id): a slash, then the id with
/// `.` as `/` and `-` as `_`, as the Desktop Entry spec says.
pub fn objectPath(id: []const u8, buf: *[max_path]u8) []const u8 {
    buf[0] = '/';
    for (id, buf[1..][0..id.len]) |c, *o| o.* = switch (c) {
        '.' => '/',
        '-' => '_',
        else => c,
    };
    return buf[0 .. id.len + 1];
}

/// Appends the URI for a command-line argument: a link the running app
/// would take (`open_uri.check`: `https://...`, `mailto:...`,
/// `file:...`) as it is, else a path, made absolute from `cwd`, as a
/// `file://` URI with every byte outside RFC 3986's unreserved set and
/// `/` percent-encoded. A path stays a path even with `:` or `://` in it
/// (`/tmp/a://b`, `notes:draft.txt`).
pub fn appendUri(gpa: std.mem.Allocator, out: *std.ArrayList(u8), cwd: []const u8, arg: []const u8) error{OutOfMemory}!void {
    return appendUriFor(gpa, out, cwd, arg, &.{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotAppUri => unreachable, // no schemes: never
    };
}

/// `appendUri`, also passing an argument with one of the app's
/// `schemes` (`isAppUri`) through as it is: what a second launch
/// started for a URL (`Exec=app %U`) hands on, its scheme lowercased
/// (RFC 3986 §3.1's canonical form). `NotAppUri`: it has one of
/// `schemes` but isn't one `isAppUri` takes (a space, a control
/// character, too long): refused, never made a file path.
pub fn appendUriFor(gpa: std.mem.Allocator, out: *std.ArrayList(u8), cwd: []const u8, arg: []const u8, schemes: []const []const u8) error{ OutOfMemory, NotAppUri }!void {
    if (declared(arg, schemes)) |colon| {
        if (!isAppUri(arg, schemes)) return error.NotAppUri;
        const from = out.items.len;
        try out.appendSlice(gpa, arg);
        _ = std.ascii.lowerString(out.items[from..][0..colon], out.items[from..][0..colon]);
        return;
    }
    if (arg.len > 0 and arg[0] != '/') if (open_uri.check(arg)) |_| return out.appendSlice(gpa, arg) else |_| {};
    try out.appendSlice(gpa, "file://");
    if (arg.len == 0 or arg[0] != '/') {
        try encodePath(gpa, out, cwd);
        if (cwd.len == 0 or cwd[cwd.len - 1] != '/') try out.append(gpa, '/');
    }
    try encodePath(gpa, out, arg);
}

/// Appends `path` percent-encoded for a `file://` URI: every byte but
/// letters, digits and `-._~/` as `%XX`.
pub fn encodePath(gpa: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) error{OutOfMemory}!void {
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~/", c) != null) {
            try out.append(gpa, c);
        } else {
            try out.print(gpa, "%{X:0>2}", .{c});
        }
    }
}

/// Whether `scheme` may be declared as the app's (`Ui.url_schemes`):
/// RFC 3986's scheme characters (a letter, then letters, digits, `+`,
/// `-`, `.`) in reverse DNS form, a name the app controls (RFC 8252
/// §7.1): at least one dot, no empty label, at most `app_id.max_len`
/// bytes.
// ponytail: reverse DNS only; dot-less schemes (`vscode:`) are refused.
// Loosen it if an app must answer to a legacy scheme.
pub fn validScheme(scheme: []const u8) bool {
    if (scheme.len == 0 or scheme.len > app_id.max_len or !std.ascii.isAlphabetic(scheme[0])) return false;
    var dots: usize = 0;
    for (scheme, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '+', '-' => {},
        '.' => {
            if (i + 1 == scheme.len or scheme[i + 1] == '.') return false; // an empty label
            dots += 1;
        },
        else => return false,
    };
    return dots > 0;
}

/// Whether `uri` has one of `schemes` (valid ones only, case ignored),
/// something after the colon, at most `max_uri` bytes, no control
/// character or space, and is UTF-8. For an app's own argv at its first
/// launch (single instance hands later launches' through itself).
// ponytail: a declared scheme says the URI is ours to receive, not who
// sent it: any app can claim the same scheme (RFC 8252 §8.6). What
// arrives is untrusted; the app checks it (a sign-in's `state`).
pub fn isAppUri(uri: []const u8, schemes: []const []const u8) bool {
    if (uri.len > max_uri or !open_uri.cleanText(uri)) return false;
    const colon = declared(uri, schemes) orelse return false;
    return colon + 1 < uri.len;
}

/// Where the colon after `uri`'s scheme is when that scheme is one of
/// `schemes` (valid ones, case ignored); null otherwise.
fn declared(uri: []const u8, schemes: []const []const u8) ?usize {
    const colon = std.mem.indexOfScalar(u8, uri, ':') orelse return null;
    for (schemes) |s| if (validScheme(s) and std.ascii.eqlIgnoreCase(uri[0..colon], s)) return colon;
    return null;
}

/// Writes `Open`'s body (as uris, a{sv} platform-data).
pub fn writeOpen(w: *wire.Writer, uris: []const []const u8, token: []const u8) wire.Writer.Error!void {
    return writeOpenWith(w, uris, .{ .token = token });
}

/// `writeOpen` with all of a launch's platform data.
pub fn writeOpenWith(w: *wire.Writer, uris: []const []const u8, data: PlatformData) wire.Writer.Error!void {
    const a = try w.beginArray('s');
    for (uris) |u| try w.string(u);
    try w.endArray(a);
    try writePlatformDataWith(w, data);
}

/// What a launch tells the instance it hands off to, beside its files.
pub const PlatformData = struct {
    /// The launcher's xdg-activation token; empty for none.
    token: []const u8 = "",
    /// #931: the launcher's X11 startup id (`DESKTOP_STARTUP_ID`), as
    /// GApplication's `desktop-startup-id`; empty for none.
    startup_id: []const u8 = "",
    /// The folder the launch ran in (absolute); empty for none.
    cwd: []const u8 = "",
    /// The launch's environment, `KEY=value` entries.
    environ: []const []const u8 = &.{},
};

/// Writes the platform data (a{sv}): `activation-token` when there is
/// one. All `Activate` sends.
pub fn writePlatformData(w: *wire.Writer, token: []const u8) wire.Writer.Error!void {
    return writePlatformDataWith(w, .{ .token = token });
}

/// Writes the platform data (a{sv}): `activation-token`,
/// `desktop-startup-id` (#931), and as GApplication's command line names
/// them, `cwd` (ay) and `environ` (aay), each byte string ending in a
/// NUL as GLib's do; each only when there is one.
pub fn writePlatformDataWith(w: *wire.Writer, data: PlatformData) wire.Writer.Error!void {
    const a = try w.beginArray('{');
    if (data.token.len > 0) {
        try w.structure();
        try w.string("activation-token");
        try w.variant("s");
        try w.string(data.token);
    }
    if (data.startup_id.len > 0) {
        try w.structure();
        try w.string("desktop-startup-id");
        try w.variant("s");
        try w.string(data.startup_id);
    }
    if (data.cwd.len > 0) {
        try w.structure();
        try w.string("cwd");
        try w.variant("ay");
        try byteString(w, data.cwd);
    }
    if (data.environ.len > 0) {
        try w.structure();
        try w.string("environ");
        try w.variant("aay");
        const e = try w.beginArray('a');
        for (data.environ) |entry| try byteString(w, entry);
        try w.endArray(e);
    }
    try w.endArray(a);
}

fn byteString(w: *wire.Writer, text: []const u8) wire.Writer.Error!void {
    const b = try w.beginArray('y');
    for (text) |c| try w.byte(c);
    try w.byte(0);
    try w.endArray(b);
}

/// What `read` refuses a call with: a method the interface hasn't
/// (`UnknownMethod`), or arguments of the wrong types or past the
/// limits (`Invalid`).
pub const Error = error{ OutOfMemory, UnknownMethod, Invalid };

/// Reads a call of `org.freedesktop.Application` (its member and
/// body) into an `Activation` in `arena`. Untrusted: the signature must
/// be the method's, at most `max_files` URIs of at most `max_uri` bytes,
/// an action name of GAction's characters up to `max_action`. Links
/// `open_uri.check` refuses, and `file:` URIs on other hosts, are left
/// out; a token that isn't printable ASCII up to `max_token` is
/// dropped.
pub fn read(arena: std.mem.Allocator, m: wire.Message) Error!Activation {
    return readFor(arena, m, &.{});
}

/// `read`, also keeping `Open`'s URIs with one of the app's `schemes`
/// (`isAppUri`) as they came, the scheme lowercased (RFC 3986 §3.1);
/// other schemes are still left out.
pub fn readFor(arena: std.mem.Allocator, m: wire.Message, schemes: []const []const u8) Error!Activation {
    const member = m.header.fields.member orelse return error.UnknownMethod;
    const sig = m.header.fields.signature;
    var r = m.reader();
    var a: Activation = undefined;
    if (std.mem.eql(u8, member, "Activate")) {
        if (!std.mem.eql(u8, sig, "a{sv}")) return error.Invalid;
        a = .{ .kind = .activate };
    } else if (std.mem.eql(u8, member, "Open")) {
        if (!std.mem.eql(u8, sig, "asa{sv}")) return error.Invalid;
        a = .{ .kind = .open, .files = try readFiles(arena, &r, schemes) };
    } else if (std.mem.eql(u8, member, "ActivateAction")) {
        if (!std.mem.eql(u8, sig, "sava{sv}")) return error.Invalid;
        const name = r.string() catch return error.Invalid;
        if (!validAction(name)) return error.Invalid;
        a = .{ .kind = .action, .action = try arena.dupe(u8, name) };
        var params = r.array() catch return error.Invalid;
        if (params.peek() != null) {
            var v = params.variant() catch return error.Invalid;
            if (v.peek() == 's') {
                const p = v.string() catch return error.Invalid;
                if (p.len > max_parameter) return error.Invalid;
                a.parameter = try arena.dupe(u8, p);
            }
        }
    } else return error.UnknownMethod;
    try readPlatformData(arena, &r, &a);
    return a;
}

fn readFiles(arena: std.mem.Allocator, r: *wire.Reader, schemes: []const []const u8) Error![]const []const u8 {
    var uris = r.array() catch return error.Invalid;
    var files: std.ArrayList([]const u8) = .empty;
    var n: usize = 0;
    while (uris.peek() != null) : (n += 1) {
        const uri = uris.string() catch return error.Invalid;
        if (n >= max_files or uri.len > max_uri) return error.Invalid;
        var buf: [max_uri]u8 = undefined;
        const kind = open_uri.check(uri) catch {
            if (isAppUri(uri, schemes)) {
                const copy = try arena.dupe(u8, uri);
                const colon = declared(copy, schemes).?;
                _ = std.ascii.lowerString(copy[0..colon], copy[0..colon]);
                try files.append(arena, copy);
            }
            continue;
        };
        const file = switch (kind) {
            .file => open_uri.filePath(uri, &buf) orelse continue,
            .uri => uri,
        };
        try files.append(arena, try arena.dupe(u8, file));
    }
    return files.items;
}

/// Whether `t` is an activation token or startup id zui passes on: 1 to
/// `max_token` bytes of printable ASCII, no space. What a launch sends
/// and what the running instance takes.
pub fn passable(t: []const u8) bool {
    if (t.len == 0 or t.len > max_token) return false;
    for (t) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

/// The platform data that ends every call: the `activation-token`
/// (empty when there's none or it isn't a token we'd pass on; #931: none,
/// the `desktop-startup-id`), `cwd`
/// (absolute, no NUL inside, at most `max_uri` bytes; else none) and
/// `environ` (`KEY=value` entries; malformed ones left out, all of them
/// past `max_environ` or `max_environ_bytes`). Untrusted.
fn readPlatformData(arena: std.mem.Allocator, r: *wire.Reader, a: *Activation) Error!void {
    var data = r.array() catch return error.Invalid;
    // #931: an X11 launch's startup id stands for the token when no
    // activation-token comes, before or after it.
    var activation = false;
    while (data.peek() != null) {
        var entry = data.structure() catch return error.Invalid;
        const key = entry.string() catch return error.Invalid;
        var v = entry.variant() catch return error.Invalid;
        const is_token = std.mem.eql(u8, key, "activation-token");
        if (is_token or std.mem.eql(u8, key, "desktop-startup-id")) {
            if (v.peek() != 's') continue;
            const t = v.string() catch return error.Invalid;
            if (!passable(t)) continue;
            const copy = try arena.dupe(u8, t);
            if (!is_token) a.startup_id = copy;
            if (activation and !is_token) continue;
            a.token = copy;
            activation = activation or is_token;
        } else if (std.mem.eql(u8, key, "cwd")) {
            if (!std.mem.eql(u8, v.sig, "ay")) continue;
            const c = unterminated(v.bytes() catch return error.Invalid);
            if (c.len == 0 or c.len > max_uri or c[0] != '/' or std.mem.indexOfScalar(u8, c, 0) != null) continue;
            a.cwd = try arena.dupe(u8, c);
        } else if (std.mem.eql(u8, key, "environ")) {
            if (!std.mem.eql(u8, v.sig, "aay")) continue;
            var list = v.array() catch return error.Invalid;
            var kept: std.ArrayList([]const u8) = .empty;
            var count: usize = 0;
            var total: usize = 0;
            var over = false;
            while (list.peek() != null) {
                const e = unterminated(list.bytes() catch return error.Invalid);
                count += 1;
                total += e.len;
                if (count > max_environ or total > max_environ_bytes) over = true;
                if (over) continue;
                const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
                if (eq == 0 or std.mem.indexOfScalar(u8, e, 0) != null) continue;
                try kept.append(arena, try arena.dupe(u8, e));
            }
            a.environ = if (over) &.{} else kept.items;
        }
    }
}

/// A byte string without the NUL GLib ends it with.
fn unterminated(b: []const u8) []const u8 {
    return if (b.len > 0 and b[b.len - 1] == 0) b[0 .. b.len - 1] else b;
}

/// Whether `name` may be an action's: 1 to `max_action` of
/// `A-Z a-z 0-9 - .`, as GAction names are.
fn validAction(name: []const u8) bool {
    if (name.len == 0 or name.len > max_action) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return false;
    return true;
}

const testing = std.testing;

test "the object path is the app id with dots as slashes, dashes as underscores" {
    var buf: [max_path]u8 = undefined;
    try testing.expectEqualStrings("/org/example/App", objectPath("org.example.App", &buf));
    try testing.expectEqualStrings("/io/github/forinda/my_app", objectPath("io.github.forinda.my-app", &buf));
}

test "arguments become file URIs: relative to the cwd, percent-encoded; URIs pass as they are" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendUri(testing.allocator, &out, "/home/me", "a b#1%.txt");
    try testing.expectEqualStrings("file:///home/me/a%20b%231%25.txt", out.items);
    out.clearRetainingCapacity();
    try appendUri(testing.allocator, &out, "/home/me", "/tmp/é");
    try testing.expectEqualStrings("file:///tmp/%C3%A9", out.items);
    out.clearRetainingCapacity();
    try appendUri(testing.allocator, &out, "/", "x");
    try testing.expectEqualStrings("file:///x", out.items);
    out.clearRetainingCapacity();
    try appendUri(testing.allocator, &out, "/home/me", "https://example.org/a");
    try testing.expectEqualStrings("https://example.org/a", out.items);
}

/// Writes an `Open` body (as, a{sv}) for `uris` with `token`.
fn openBody(body: *std.ArrayList(u8), uris: []const []const u8, token: []const u8) !wire.Message {
    var w: wire.Writer = .init(testing.allocator, body);
    try writeOpen(&w, uris, token);
    return .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "Open", .signature = "asa{sv}" } }, .body = body.items };
}

test "Open: file URIs as paths, web links as they are, the activation token kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const m = try openBody(&body, &.{ "file:///home/me/a%20b.txt", "https://example.org", "javascript:alert(1)", "file://elsewhere/x" }, "tok-1");
    const a = try read(arena.allocator(), m);
    try testing.expectEqual(.open, a.kind);
    try testing.expectEqual(2, a.files.len);
    try testing.expectEqualStrings("/home/me/a b.txt", a.files[0]);
    try testing.expectEqualStrings("https://example.org", a.files[1]);
    try testing.expectEqualStrings("tok-1", a.token);
}

test "Activate and ActivateAction: the token, the action and a string parameter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try writePlatformData(&w, "");
    var a = try read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "Activate", .signature = "a{sv}" } }, .body = body.items });
    try testing.expectEqual(.activate, a.kind);
    try testing.expectEqualStrings("", a.token);

    body.clearRetainingCapacity();
    w = .init(testing.allocator, &body);
    try w.string("new-window");
    const params = try w.beginArray('v');
    try w.variant("s");
    try w.string("/tmp");
    try w.endArray(params);
    try writePlatformData(&w, "t");
    a = try read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "ActivateAction", .signature = "sava{sv}" } }, .body = body.items });
    try testing.expectEqual(.action, a.kind);
    try testing.expectEqualStrings("new-window", a.action);
    try testing.expectEqualStrings("/tmp", a.parameter.?);
    try testing.expectEqualStrings("t", a.token);
}

test "#666: the launcher's working folder and environment come with the call; malformed entries are left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try writePlatformDataWith(&w, .{ .token = "t", .cwd = "/home/me/app", .environ = &.{ "PATH=/usr/bin", "noequals", "=leading", "NUL=a\x00b", "EMPTY=" } });
    const a = try read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "Activate", .signature = "a{sv}" } }, .body = body.items });
    try testing.expectEqualStrings("t", a.token);
    try testing.expectEqualStrings("/home/me/app", a.cwd);
    try testing.expectEqual(2, a.environ.len);
    try testing.expectEqualStrings("PATH=/usr/bin", a.environ[0]);
    try testing.expectEqualStrings("EMPTY=", a.environ[1]);
}

test "#666: a relative folder is no folder; an environment past its limits is none, the call still taken" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var many: [max_environ + 1][]const u8 = undefined;
    for (&many) |*e| e.* = "A=1";
    var w: wire.Writer = .init(testing.allocator, &body);
    try writeOpenWith(&w, &.{"file:///tmp/a"}, .{ .cwd = "relative/dir", .environ = &many });
    const a = try read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "Open", .signature = "asa{sv}" } }, .body = body.items });
    try testing.expectEqual(1, a.files.len);
    try testing.expectEqualStrings("", a.cwd);
    try testing.expectEqual(0, a.environ.len);
}

test "anyone may call: wrong signatures, too many files, long URIs, bad action names are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    // Open with Activate's signature.
    var m = try openBody(&body, &.{"file:///a"}, "");
    m.header.fields.signature = "as";
    try testing.expectError(error.Invalid, read(arena.allocator(), m));
    m.header.fields.member = "Quit";
    try testing.expectError(error.UnknownMethod, read(arena.allocator(), m));
    // Past max_files.
    body.clearRetainingCapacity();
    const many: [max_files + 1][]const u8 = @splat("file:///a");
    try testing.expectError(error.Invalid, read(arena.allocator(), try openBody(&body, &many, "")));
    // A URI past max_uri.
    body.clearRetainingCapacity();
    const long: [max_uri]u8 = @splat('a');
    try testing.expectError(error.Invalid, read(arena.allocator(), try openBody(&body, &.{"file:///" ++ long}, "")));
    // A token that isn't printable ASCII is dropped, not kept.
    body.clearRetainingCapacity();
    const t = try read(arena.allocator(), try openBody(&body, &.{"file:///a"}, "a\nb"));
    try testing.expectEqualStrings("", t.token);
    // Action names: GAction's characters only.
    const long_name: [max_action + 1]u8 = @splat('a');
    for ([_][]const u8{ "", "a b", "a/b", &long_name }) |name| {
        body.clearRetainingCapacity();
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.string(name);
        const p = try w.beginArray('v');
        try w.endArray(p);
        try writePlatformData(&w, "");
        try testing.expectError(error.Invalid, read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "ActivateAction", .signature = "sava{sv}" } }, .body = body.items }));
    }
}

test "an argument is a link only when it starts with a scheme we'd open; a path with :// in it is a path" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendUri(testing.allocator, &out, "/home/me", "mailto:team@example.org");
    try testing.expectEqualStrings("mailto:team@example.org", out.items);
    out.clearRetainingCapacity();
    try appendUri(testing.allocator, &out, "/home/me", "/tmp/a://report");
    try testing.expectEqualStrings("file:///tmp/a%3A//report", out.items);
    out.clearRetainingCapacity();
    try appendUri(testing.allocator, &out, "/home/me", "notes:draft.txt");
    try testing.expectEqualStrings("file:///home/me/notes%3Adraft.txt", out.items);
    out.clearRetainingCapacity();
    try appendUri(testing.allocator, &out, "/home/me", "file:///tmp/x");
    try testing.expectEqualStrings("file:///tmp/x", out.items);
}

fn dupeFree(gpa: std.mem.Allocator, a: Activation) !void {
    const d = try a.dupe(gpa);
    for (d.files) |f| gpa.free(f);
    gpa.free(d.files);
    gpa.free(d.action);
    if (d.parameter) |p| gpa.free(p);
    gpa.free(d.token);
    gpa.free(d.startup_id);
}

test "Activation.dupe frees what it copied when an allocation fails" {
    const a: Activation = .{ .kind = .action, .files = &.{ "/a", "https://b" }, .action = "x", .parameter = "p", .token = "t", .startup_id = "s_TIME1" };
    try testing.checkAllAllocationFailures(testing.allocator, dupeFree, .{a});
}

test "a declared scheme is reverse DNS in RFC 3986's scheme characters" {
    for ([_][]const u8{ "com.example.App", "com.example.app+cb", "io.github.me.my-app" }) |ok| try testing.expect(validScheme(ok));
    const long: [app_id.max_len + 1]u8 = @splat('a');
    for ([_][]const u8{ "", "example", "1com.x", ".com.x", "com..x", "com.x.", "com x", "http", "com.x:", "com.é.x", &long }) |bad| {
        try testing.expect(!validScheme(bad));
    }
}

test "isAppUri: only declared, valid schemes, case ignored, clean text" {
    const ours: []const []const u8 = &.{ "com.example.App", "example" };
    try testing.expect(isAppUri("COM.EXAMPLE.APP:/cb?code=1", ours));
    try testing.expect(isAppUri("com.example.App:/cb", ours));
    const long: [max_uri]u8 = @splat('a');
    for ([_][]const u8{
        "org.other.App:/x", // not declared
        "example:/x", // declared, but not a scheme we take
        "com.example.App:", // nothing after the colon
        "com.example.Appx:/x", // a longer scheme
        "com.example.App", // no colon
        ":/x",
        "com.example.App:/a\nb",
        "com.example.App:/a b",
        "com.example.App:/a\x7f",
        "com.example.App:/\xff",
        "com.example.App:/" ++ long,
    }) |bad| try testing.expect(!isAppUri(bad, ours));
}

test "Open keeps URIs of the app's schemes as they came and drops the rest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const uris: []const []const u8 = &.{ "com.example.App:/callback?code=x", "org.other.App:/x", "javascript:alert(1)", "com.example.App:/a b", "file:///tmp/a" };
    const a = try readFor(arena.allocator(), try openBody(&body, uris, ""), &.{"com.example.App"});
    try testing.expectEqual(2, a.files.len);
    try testing.expectEqualStrings("com.example.app:/callback?code=x", a.files[0]);
    try testing.expectEqualStrings("/tmp/a", a.files[1]);
    // None declared: as before.
    const b = try read(arena.allocator(), try openBody(&body, uris, ""));
    try testing.expectEqual(1, b.files.len);
    try testing.expectEqualStrings("/tmp/a", b.files[0]);
}

test "a second launch passes an argument of the app's scheme on as it is; undeclared, it's a path" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendUriFor(testing.allocator, &out, "/home/me", "com.example.App:/cb?state=s", &.{"com.example.App"});
    try testing.expectEqualStrings("com.example.app:/cb?state=s", out.items);
    out.clearRetainingCapacity();
    try appendUri(testing.allocator, &out, "/home/me", "com.example.App:/cb");
    try testing.expectEqualStrings("file:///home/me/com.example.App%3A/cb", out.items);
    out.clearRetainingCapacity();
    try appendUriFor(testing.allocator, &out, "/home/me", "notes:draft.txt", &.{"com.example.App"});
    try testing.expectEqualStrings("file:///home/me/notes%3Adraft.txt", out.items);
}

test "review: an argument of the app's scheme that isn't clean is refused, never made a path" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for ([_][]const u8{ "com.example.App:/cb?code=abc def", "COM.example.app:/a\x01", "com.example.App:" }) |bad| {
        try testing.expectError(error.NotAppUri, appendUriFor(testing.allocator, &out, "/home/me", bad, &.{"com.example.App"}));
        try testing.expectEqual(0, out.items.len);
    }
}

test "review: the scheme reaches the app lowercased, the rest as it came" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    const a = try readFor(arena.allocator(), try openBody(&body, &.{"COM.Example.APP:/CB?code=X"}, ""), &.{"com.example.App"});
    try testing.expectEqualStrings("com.example.app:/CB?code=X", a.files[0]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try out.appendSlice(testing.allocator, "x ");
    try appendUriFor(testing.allocator, &out, "/", "Com.Example.App:/Q", &.{"com.example.App"});
    try testing.expectEqualStrings("x com.example.app:/Q", out.items);
}

test "#931: an X11 launch's desktop-startup-id is the token when there's no activation-token; the activation-token wins; a bad one is dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    // The token, then the startup id kept beside it.
    const Case = struct { PlatformData, []const u8, []const u8 };
    for ([_]Case{
        .{ .{ .startup_id = "launcher-2_TIME9" }, "launcher-2_TIME9", "launcher-2_TIME9" },
        .{ .{ .token = "xdg-tok", .startup_id = "launcher-2_TIME9" }, "xdg-tok", "launcher-2_TIME9" },
        .{ .{ .startup_id = "has space" }, "", "" },
        .{ .{ .startup_id = "\x01" }, "", "" },
        .{ .{ .token = "xdg-tok", .startup_id = "bad one" }, "xdg-tok", "" },
        .{ .{}, "", "" },
    }) |c| {
        body.clearRetainingCapacity();
        var w: wire.Writer = .init(testing.allocator, &body);
        try writePlatformDataWith(&w, c[0]);
        const a = try read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "Activate", .signature = "a{sv}" } }, .body = body.items });
        try testing.expectEqualStrings(c[1], a.token);
        try testing.expectEqualStrings(c[2], a.startup_id);
    }
    // The startup id first, the activation-token after it: still the
    // activation-token.
    body.clearRetainingCapacity();
    var w: wire.Writer = .init(testing.allocator, &body);
    const d = try w.beginArray('{');
    for ([_][2][]const u8{ .{ "desktop-startup-id", "x_TIME1" }, .{ "activation-token", "xdg-tok" }, .{ "desktop-startup-id", "y_TIME2" } }) |e| {
        try w.structure();
        try w.string(e[0]);
        try w.variant("s");
        try w.string(e[1]);
    }
    try w.endArray(d);
    const a = try read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "Activate", .signature = "a{sv}" } }, .body = body.items });
    try testing.expectEqualStrings("xdg-tok", a.token);
    try testing.expectEqualStrings("y_TIME2", a.startup_id);
}

fn readStartup(gpa: std.mem.Allocator, body: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try read(arena.allocator(), .{ .header = .{ .kind = .method_call, .serial = 1, .fields = .{ .member = "Activate", .signature = "a{sv}" } }, .body = body });
    try testing.expectEqualStrings("xdg-tok", a.token);
    try testing.expectEqualStrings("launcher-2_TIME9", a.startup_id);
}

test "#931: reading a desktop-startup-id beside a token: an allocation failing is OutOfMemory, never a half-read activation" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try writePlatformDataWith(&w, .{ .token = "xdg-tok", .startup_id = "launcher-2_TIME9", .cwd = "/home/me" });
    try testing.checkAllAllocationFailures(testing.allocator, readStartup, .{body.items});
}
