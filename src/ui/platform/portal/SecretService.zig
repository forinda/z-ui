// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The keyring on the bus: the Secret Service API
//! (`org.freedesktop.secrets`: GNOME Keyring, KWallet's ksecretd,
//! KeePassXC) over the desktop's session bus connection
//! (`Desktop.secrets`), for `Frame.storeSecret`, `lookUpSecret` and
//! `deleteSecret`. secrets.zig has the types and the bodies.
//!
//! Ops run one at a time, first asked first answered, each in a session
//! of its own ("plain", closed when it ends), so nothing carries over
//! between ops and a keyring restarting between them breaks nothing:
//!
//! - store: OpenSession, ReadAlias("default"), Unlock([collection]),
//!   CreateItem (replacing an item with the same attributes);
//! - look up: OpenSession, SearchItems, Unlock(the first locked one)
//!   when none is unlocked, GetSecret;
//! - delete: OpenSession, SearchItems, Unlock(the locked ones), Delete
//!   each (one already gone, NoSuchObject, counts as deleted); a search
//!   that kept `max_items` is made again once they're gone, until one
//!   finds fewer (at most `max_delete_passes` more, then `Failed`).
//!
//! OpenSession goes to `org.freedesktop.secrets`; every later call of
//! the op, its session's Close too, to the unique name that answered it,
//! so a keyring taking the name over meanwhile never gets another's
//! items or session.
//!
//! Unlock, CreateItem and Delete may answer with a prompt: the desktop's
//! dialog (the keyring's password, a confirmation). `Prompt.Prompt` goes
//! out once the bus confirmed both AddMatches it needs (one refused ends
//! the op `Failed`, and is asked again by the next prompt; one confirmed
//! isn't asked again): for `Prompt.Completed`, and for the bus's
//! `NameOwnerChanged` on the unique name that opened the session. A
//! `Completed` counts only on that prompt's path from that unique name
//! (anyone may send us a signal), whoever owns the well-known name by
//! then. That unique name leaving the bus while its prompt shows ends the
//! op `NoKeyring`: its `Completed` won't come. Replies are matched by
//! serial; the bus lets only the callee answer a call.
//!
//! Each op's answer slot is reserved when it is queued, so ending one
//! never allocates; a session whose Close couldn't be queued (out of
//! memory) is kept, its op answered, and closed before the next op
//! begins; out of memory while reading a reply ends that op
//! with `OutOfMemory`, never leaves it hanging. Nothing blocks: the
//! replies come through `take`, from `Desktop.poll`.
//!
//! Secrets are never logged: failures log the step and the error's
//! name. The secret to store, the body carrying it and the secret looked
//! up are zeroed before they are freed (the connection zeroes its own
//! buffers, Connection.zig); a looked-up secret lives until the frame
//! after the one that heard it begins (`takeAnswers`).
//!
//! Spec: https://specifications.freedesktop.org/secret-service-spec/latest/
//!
//! Linux only (the D-Bus client is).
// ponytail: no Secret portal: it hands a sandboxed app a key for a
// keyring file of its own (libsecret's file backend), a file store we
// don't have; in a Flatpak without `--talk-name=org.freedesktop.secrets`
// ops answer `NoKeyring`. An encrypted file (std.crypto's AES-256-GCM)
// keyed by RetrieveSecret lifts it.
// ponytail: no default collection (`ReadAlias` gives "/") is `NoKeyring`;
// GNOME and Plasma make a login one. CreateCollection with the alias
// "default" and its prompt if a desktop doesn't.
// ponytail: no deadline: a keyring that never answers, or a prompt left
// open, keeps its op (and those after it) waiting; the frame loop never
// waits. A deadline on the frame clock and a cancel if apps need them.
// ponytail: a store replaces only in the default collection, and a look
// up reads the first item any collection holds with the key: an older
// one in another collection (KeePassXC with several databases, an alias
// moved) can be what's read. Prefer items under the default alias, or
// delete the others on store, if that bites.
// ponytail: the prompt's window id is "": not modal to the app's window
// (as Desktop's `parent_window`; xdg-foreign fixes both).

const std = @import("std");
const Connection = @import("../dbus/Connection.zig");
const wire = @import("../dbus/wire.zig");
const secrets = @import("secrets.zig");
const log = std.log.scoped(.portal);

const SecretService = @This();

gpa: std.mem.Allocator,
/// Ops asked and not yet answered, the first running.
queue: std.ArrayList(*Job) = .empty,
/// Ops answered, for the next frame (`takeAnswers`); a look-up's secret
/// owned (gpa). Room for every queued op is kept.
answers: std.ArrayList(secrets.Answer) = .empty,
/// The secrets the last frame was given: zeroed and freed by the next
/// `takeAnswers`.
handed: std.ArrayList([]u8) = .empty,
/// Ops answered whose session's Close couldn't be queued: closed before
/// the next op begins. Room for every queued op is kept.
unclosed: std.ArrayList(*Job) = .empty,
/// The AddMatch for `Prompt.Completed`: its serial while unanswered.
completed_serial: u32 = 0,
/// The bus confirmed it.
completed_added: bool = false,
/// The AddMatch for a unique name leaving: its serial while
/// unanswered, and the name asked for.
owner_serial: u32 = 0,
owner_asked_buf: [max_name]u8 = undefined,
owner_asked_len: usize = 0,
/// The unique name whose leaving the bus confirmed it tells us of.
owner_buf: [max_name]u8 = undefined,
owner_len: usize = 0,

/// `watch`: a prompt's AddMatches sent, their replies awaited.
const Step = enum { open, alias, search, unlock, watch, prompt, read, create, delete };

/// An op: what it was asked, where it stands.
const Job = struct {
    id: u32,
    op: secrets.Op,
    /// Holds the strings below (none of them secret).
    arena: std.heap.ArenaAllocator,
    key: secrets.Key,
    label: []const u8 = "",
    /// What to store; owned (gpa), zeroed when freed.
    secret: []u8 = &.{},
    step: Step = .open,
    /// The call on its way; 0 when none is (a prompt shown).
    serial: u32 = 0,
    /// The step a prompt is for.
    after: Step = .open,
    /// OpenSession's session, in `session_buf`.
    session: []const u8 = "",
    session_buf: [max_path]u8 = undefined,
    /// The service's unique name, from OpenSession's reply (in
    /// `sender_buf`): where the op's later calls go, the only sender
    /// whose `Completed` counts.
    sender: []const u8 = "",
    sender_buf: [max_name]u8 = undefined,
    collection: []const u8 = "",
    prompt: []const u8 = "",
    /// The items found (look up: the one read; delete: those deleted).
    items: []const []const u8 = &.{},
    next_item: usize = 0,
    /// Searches again after a full one (delete).
    passes: u8 = 0,

    /// `member` on the keyring that answered OpenSession (the
    /// well-known name when it had no sender).
    fn call(j: *const Job, path: []const u8, iface: []const u8, member: []const u8) Connection.Method {
        return service(if (j.sender.len > 0) j.sender else secrets.service_name, path, iface, member);
    }
};

/// Most searches again a delete makes: `max_items` × 9 items at most.
const max_delete_passes = 8;

/// The longest session path kept: services name theirs in well under
/// it; a longer one is closed at once and the op `Failed`.
const max_path = 256;
/// The bus's word that a name's owner changed: the keyring that opened
/// the session (its unique name, `ownerRule`) leaving while its prompt
/// shows ends the op.
const owner_prefix = "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='";
/// A bus name is at most 255 bytes (the D-Bus spec).
const max_name = 255;
const owner_rule_max = owner_prefix.len + max_name + 1;

/// The match rule for `name` (a unique name, at most `max_name` bytes)
/// leaving the bus, in `buf`.
fn ownerRule(buf: *[owner_rule_max]u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, owner_prefix ++ "{s}'", .{name}) catch unreachable;
}
/// From any sender: the bus matches a well-known sender by its owner
/// now, and the unique name showing a prompt keeps it when another takes
/// the name over; `take` checks the sender.
const completed_match = "type='signal',interface='" ++ secrets.prompt_iface ++ "',member='Completed'";

/// Wipes and frees everything.
pub fn deinit(s: *SecretService) void {
    for (s.queue.items) |j| s.freeJob(j);
    s.queue.deinit(s.gpa);
    for (s.unclosed.items) |j| s.freeJob(j);
    s.unclosed.deinit(s.gpa);
    for (s.answers.items) |a| s.wipeAnswer(a);
    s.answers.deinit(s.gpa);
    s.wipeHanded();
    s.handed.deinit(s.gpa);
    s.* = undefined;
}

/// Queues op `id` (`secret` and `label` for a store) and, when it's the
/// only one, sends its first call over `conn`. Refused at once: what
/// `secrets.check` refuses, `Busy` past `max_queued`, out of memory; a
/// connection error (nothing queued: the caller loses the bus).
pub fn start(s: *SecretService, conn: *Connection, id: u32, op: secrets.Op, key: secrets.Key, label: []const u8, secret: []const u8) (error{ InvalidKey, TooLarge, Busy } || Connection.Error)!void {
    try secrets.check(key, label, secret);
    if (s.queue.items.len >= secrets.max_queued) return error.Busy;
    try s.answers.ensureUnusedCapacity(s.gpa, s.queue.items.len + 1);
    try s.unclosed.ensureUnusedCapacity(s.gpa, s.queue.items.len + 1);
    try s.queue.ensureUnusedCapacity(s.gpa, 1);
    const job = try s.gpa.create(Job);
    job.* = .{ .id = id, .op = op, .arena = .init(s.gpa), .key = undefined };
    errdefer s.freeJob(job);
    const a = job.arena.allocator();
    job.key = .{ .app_id = try a.dupe(u8, key.app_id), .account = try a.dupe(u8, key.account) };
    job.label = try a.dupe(u8, label);
    job.secret = try s.gpa.dupe(u8, secret);
    s.queue.appendAssumeCapacity(job);
    if (s.queue.items.len > 1) return;
    s.closeLeft(conn) catch |e| {
        _ = s.queue.pop();
        return e;
    };
    s.begin(conn) catch |e| {
        _ = s.queue.pop();
        return e;
    };
}

/// Sends the first queued op's OpenSession.
fn begin(s: *SecretService, conn: *Connection) Connection.Error!void {
    const j = s.queue.items[0];
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(s.gpa);
    var w: wire.Writer = .init(s.gpa, &body);
    try written(secrets.writeOpenSession(&w));
    j.step = .open;
    j.serial = try conn.call(service(secrets.service_name, secrets.service_path, secrets.service_iface, "OpenSession"), .{ .signature = "sv", .bytes = body.items });
}

/// Takes `m` when it is the running op's: its call's reply, or its
/// prompt's `Completed`. False for anything else. A connection error
/// (sending the next call) is the caller's: it loses the bus.
pub fn take(s: *SecretService, conn: *Connection, m: wire.Message) Connection.Error!bool {
    const h = m.header;
    const f = h.fields;
    if (h.kind == .method_return or h.kind == .@"error") if (f.reply_serial) |rs| {
        if (rs != 0 and (rs == s.completed_serial or rs == s.owner_serial)) {
            try s.matched(conn, rs, if (h.kind == .@"error") f.error_name orelse "" else null);
            return true;
        }
    };
    if (s.queue.items.len == 0) return false;
    const j = s.queue.items[0];
    switch (h.kind) {
        .method_return, .@"error" => {
            if (j.serial == 0 or f.reply_serial != j.serial) return false;
            j.serial = 0;
            if (h.kind == .@"error") {
                const name = f.error_name orelse "";
                // Gone between SearchItems and Delete (another client
                // deleted it): deleted all the same.
                if (j.step == .delete and std.mem.eql(u8, name, "org.freedesktop.Secret.Error.NoSuchObject")) {
                    s.deleted(conn) catch |e| switch (e) {
                        error.OutOfMemory => try s.finish(conn, error.OutOfMemory),
                        else => |ce| return ce,
                    };
                    return true;
                }
                log.info("keyring: op {d}: {t} refused ({s})", .{ j.id, j.step, name });
                try s.finish(conn, secrets.errorOf(name));
                return true;
            }
            if (j.step == .prompt) return true; // shown: `Completed` says how it went
            s.reply(conn, m) catch |e| switch (e) {
                error.Malformed => {
                    log.info("keyring: op {d}: {t}'s reply ({s}) can't be read", .{ j.id, j.step, f.signature });
                    try s.finish(conn, error.Failed);
                },
                error.OutOfMemory => try s.finish(conn, error.OutOfMemory),
                else => |ce| return ce,
            };
            return true;
        },
        .signal => {
            if ((j.step == .prompt or j.step == .watch) and j.sender.len > 0 and std.mem.eql(u8, f.member orelse "", "NameOwnerChanged")) {
                if (!std.mem.eql(u8, f.interface orelse "", "org.freedesktop.DBus") or
                    !std.mem.eql(u8, f.sender orelse "org.freedesktop.DBus", "org.freedesktop.DBus") or
                    !std.mem.eql(u8, f.signature, "sss")) return false;
                var r = m.reader();
                const name = r.string() catch return false;
                const old = r.string() catch return false;
                const new = r.string() catch return false;
                // Its unique name gone: it left the bus. The well-known
                // name handed over isn't: it can still complete.
                if (!std.mem.eql(u8, name, j.sender) or !std.mem.eql(u8, old, j.sender) or new.len != 0) return false;
                // Its `Completed` will never come.
                log.info("keyring: op {d}: the keyring left while its prompt showed", .{j.id});
                j.serial = 0;
                try s.finish(conn, error.NoKeyring);
                return true;
            }
            if (j.step != .prompt or
                !std.mem.eql(u8, f.member orelse "", "Completed") or
                !std.mem.eql(u8, f.interface orelse "", secrets.prompt_iface) or
                !std.mem.eql(u8, f.path orelse "", j.prompt) or
                !std.mem.eql(u8, f.sender orelse "", j.sender) or
                !std.mem.eql(u8, f.signature, "bv")) return false;
            var r = m.reader();
            const dismissed = secrets.readCompleted(&r) catch true;
            j.serial = 0;
            if (dismissed) {
                try s.finish(conn, error.Dismissed);
                return true;
            }
            s.prompted(conn, j.after) catch |e| switch (e) {
                error.OutOfMemory => try s.finish(conn, error.OutOfMemory),
                else => |ce| return ce,
            };
            return true;
        },
        else => return false,
    }
}

const ReplyError = Connection.Error || wire.Error;

/// The running op's call answered: the next call, or its answer.
fn reply(s: *SecretService, conn: *Connection, m: wire.Message) ReplyError!void {
    const j = s.queue.items[0];
    const al = j.arena.allocator();
    const sig = m.header.fields.signature;
    var r = m.reader();
    switch (j.step) {
        .open => {
            if (!std.mem.eql(u8, sig, "vo")) return error.Malformed;
            const session = try secrets.readSession(&r);
            const sender = m.header.fields.sender orelse "";
            if (session.len > max_path or sender.len > max_name) {
                // Can't be kept for later: closed now.
                _ = conn.call(service(if (sender.len > 0) sender else secrets.service_name, session, secrets.session_iface, "Close"), .{}) catch |e| if (e != error.OutOfMemory) return e;
                return error.Malformed;
            }
            j.session = j.session_buf[0..session.len];
            @memcpy(j.session_buf[0..session.len], session);
            j.sender = j.sender_buf[0..sender.len];
            @memcpy(j.sender_buf[0..sender.len], sender);
            if (j.op == .store) {
                var body: std.ArrayList(u8) = .empty;
                defer body.deinit(s.gpa);
                var w: wire.Writer = .init(s.gpa, &body);
                try written(w.string("default"));
                return s.send(conn, .alias, j.call(secrets.service_path, secrets.service_iface, "ReadAlias"), .{ .signature = "s", .bytes = body.items });
            }
            return s.sendSearch(conn);
        },
        .alias => {
            if (!std.mem.eql(u8, sig, "o")) return error.Malformed;
            const path = try r.objectPath();
            if (std.mem.eql(u8, path, secrets.none_path)) {
                log.info("keyring: op {d}: no default collection", .{j.id});
                return s.finish(conn, error.NoKeyring);
            }
            j.collection = try al.dupe(u8, path);
            return s.sendUnlock(conn, &.{j.collection});
        },
        .search => {
            if (!std.mem.eql(u8, sig, "aoao")) return error.Malformed;
            var unlocked: [secrets.max_items][]const u8 = undefined;
            var locked: [secrets.max_items][]const u8 = undefined;
            const nu = try secrets.readPaths(&r, &unlocked);
            const nl = try secrets.readPaths(&r, &locked);
            if (j.op == .look_up) {
                if (nu + nl == 0) return s.finish(conn, null);
                j.items = try al.dupe([]const u8, &.{try al.dupe(u8, if (nu > 0) unlocked[0] else locked[0])});
                if (nu > 0) return s.afterUnlock(conn);
                return s.sendUnlock(conn, j.items);
            }
            // delete: the unlocked, then the locked, at most max_items.
            const nl_kept = @min(nl, secrets.max_items - nu);
            const items = try al.alloc([]const u8, nu + nl_kept);
            for (items[0..nu], unlocked[0..nu]) |*to, from| to.* = try al.dupe(u8, from);
            for (items[nu..], locked[0..nl_kept]) |*to, from| to.* = try al.dupe(u8, from);
            j.items = items;
            if (items.len == 0) return s.finish(conn, null);
            if (nl_kept > 0) return s.sendUnlock(conn, items[nu..]);
            return s.afterUnlock(conn);
        },
        .unlock => {
            if (!std.mem.eql(u8, sig, "aoo")) return error.Malformed;
            try r.skip();
            const prompt = try r.objectPath();
            if (std.mem.eql(u8, prompt, secrets.none_path)) return s.afterUnlock(conn);
            return s.showPrompt(conn, al, prompt, .unlock);
        },
        .read => {
            if (!std.mem.eql(u8, sig, "(oayays)")) return error.Malformed;
            const value = try secrets.readSecret(&r, j.session);
            const owned = try s.gpa.dupe(u8, value);
            return s.finish(conn, owned);
        },
        .create => {
            if (!std.mem.eql(u8, sig, "oo")) return error.Malformed;
            const item = try r.objectPath();
            const prompt = try r.objectPath();
            if (std.mem.eql(u8, prompt, secrets.none_path)) {
                // Neither an item made nor a prompt to make it.
                if (std.mem.eql(u8, item, secrets.none_path)) return error.Malformed;
                return s.finish(conn, null);
            }
            return s.showPrompt(conn, al, prompt, .create);
        },
        .delete => {
            if (!std.mem.eql(u8, sig, "o")) return error.Malformed;
            const prompt = try r.objectPath();
            if (std.mem.eql(u8, prompt, secrets.none_path)) return s.deleted(conn);
            return s.showPrompt(conn, al, prompt, .delete);
        },
        .watch, .prompt => unreachable, // no call on its way, or taken before
    }
}

/// SearchItems for the running op's key.
fn sendSearch(s: *SecretService, conn: *Connection) Connection.Error!void {
    const j = s.queue.items[0];
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(s.gpa);
    var w: wire.Writer = .init(s.gpa, &body);
    try written(secrets.writeAttributes(&w, j.key));
    return s.send(conn, .search, j.call(secrets.service_path, secrets.service_iface, "SearchItems"), .{ .signature = "a{ss}", .bytes = body.items });
}

/// Unlock(`paths`).
fn sendUnlock(s: *SecretService, conn: *Connection, paths: []const []const u8) Connection.Error!void {
    const j = s.queue.items[0];
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(s.gpa);
    var w: wire.Writer = .init(s.gpa, &body);
    try written(secrets.writePaths(&w, paths));
    return s.send(conn, .unlock, j.call(secrets.service_path, secrets.service_iface, "Unlock"), .{ .signature = "ao", .bytes = body.items });
}

/// What was locked is unlocked: the op's own call.
fn afterUnlock(s: *SecretService, conn: *Connection) Connection.Error!void {
    const j = s.queue.items[0];
    switch (j.op) {
        .store => {
            var body: std.ArrayList(u8) = .empty;
            // The body carries the secret: zeroed, as the copy the
            // connection queues is once sent.
            defer wipeList(s.gpa, &body);
            // Room for all of it first: a buffer grown while the secret
            // is written would leave part of it in the block let go.
            try body.ensureTotalCapacityPrecise(s.gpa, 256 + j.label.len + j.key.app_id.len + j.key.account.len + j.session.len + j.secret.len);
            var w: wire.Writer = .init(s.gpa, &body);
            try written(secrets.writeCreateItem(&w, j.key, j.label, j.session, j.secret));
            return s.send(conn, .create, j.call(j.collection, secrets.collection_iface, "CreateItem"), .{ .signature = "a{sv}(oayays)b", .bytes = body.items });
        },
        .look_up => {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(s.gpa);
            var w: wire.Writer = .init(s.gpa, &body);
            try written(w.objectPath(j.session));
            return s.send(conn, .read, j.call(j.items[0], secrets.item_iface, "GetSecret"), .{ .signature = "o", .bytes = body.items });
        },
        .delete => return s.deleteNext(conn),
    }
}

/// Deletes the next item found, or answers when none is left.
fn deleteNext(s: *SecretService, conn: *Connection) Connection.Error!void {
    const j = s.queue.items[0];
    if (j.next_item == j.items.len) {
        // A search keeps `max_items`: one that kept that many may have
        // left some, so search again until one finds fewer.
        if (j.items.len < secrets.max_items) return s.finish(conn, null);
        if (j.passes == max_delete_passes) {
            log.info("keyring: op {d}: still more items after {d} searches", .{ j.id, j.passes });
            return s.finish(conn, error.Failed);
        }
        j.passes += 1;
        j.next_item = 0;
        return s.sendSearch(conn);
    }
    return s.send(conn, .delete, j.call(j.items[j.next_item], secrets.item_iface, "Delete"), .{});
}

fn deleted(s: *SecretService, conn: *Connection) Connection.Error!void {
    s.queue.items[0].next_item += 1; // a pointer: stable
    return s.deleteNext(conn);
}

/// Shows the prompt at `path` for `after`: once the bus confirmed the
/// AddMatches it needs (`matched`), those not yet asked asked first.
fn showPrompt(s: *SecretService, conn: *Connection, al: std.mem.Allocator, path: []const u8, after: Step) Connection.Error!void {
    const j = s.queue.items[0];
    j.prompt = try al.dupe(u8, path);
    j.after = after;
    j.step = .watch;
    j.serial = 0;
    if (!s.completed_added and s.completed_serial == 0) s.completed_serial = try s.addMatch(conn, completed_match);
    if (j.sender.len > 0 and !std.mem.eql(u8, s.owner_buf[0..s.owner_len], j.sender) and
        !(s.owner_serial != 0 and std.mem.eql(u8, s.owner_asked_buf[0..s.owner_asked_len], j.sender)))
    {
        var buf: [owner_rule_max]u8 = undefined;
        s.owner_serial = try s.addMatch(conn, ownerRule(&buf, j.sender));
        @memcpy(s.owner_asked_buf[0..j.sender.len], j.sender);
        s.owner_asked_len = j.sender.len;
    }
    if (s.watched(j)) return s.sendPrompt(conn);
}

/// Whether the bus confirmed the AddMatches `j`'s prompt needs.
fn watched(s: *const SecretService, j: *const Job) bool {
    return s.completed_added and (j.sender.len == 0 or std.mem.eql(u8, s.owner_buf[0..s.owner_len], j.sender));
}

/// Asks the bus for `rule`; its serial.
fn addMatch(s: *SecretService, conn: *Connection, rule: []const u8) Connection.Error!u32 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(s.gpa);
    var w: wire.Writer = .init(s.gpa, &body);
    try written(w.string(rule));
    return conn.call(.{ .destination = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "AddMatch" }, .{ .signature = "s", .bytes = body.items });
}

/// The bus answered the AddMatch with serial `serial`: `refused` the
/// error's name, else null. A refused one is asked again by the next
/// prompt; the running op's prompt shows once both are confirmed, and a
/// refusal ends it `Failed` (its `Completed`, or its keyring leaving,
/// might never be heard).
// ponytail: an owner rule for a unique name no longer watched isn't
// removed (one per keyring restart, gone when we leave the bus);
// RemoveMatch if that ever adds up.
fn matched(s: *SecretService, conn: *Connection, serial: u32, refused: ?[]const u8) Connection.Error!void {
    if (serial == s.completed_serial) {
        s.completed_serial = 0;
        s.completed_added = refused == null;
    } else {
        s.owner_serial = 0;
        if (refused == null) {
            @memcpy(s.owner_buf[0..s.owner_asked_len], s.owner_asked_buf[0..s.owner_asked_len]);
            s.owner_len = s.owner_asked_len;
        }
    }
    if (refused) |name| log.info("keyring: the bus refused a match rule ({s})", .{name});
    if (s.queue.items.len == 0) return;
    const j = s.queue.items[0];
    if (j.step != .watch) return;
    if (refused != null) return s.finish(conn, error.Failed);
    if (s.watched(j)) s.sendPrompt(conn) catch |e| switch (e) {
        error.OutOfMemory => try s.finish(conn, error.OutOfMemory),
        else => |ce| return ce,
    };
}

/// `Prompt.Prompt` for the running op's prompt.
fn sendPrompt(s: *SecretService, conn: *Connection) Connection.Error!void {
    const j = s.queue.items[0];
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(s.gpa);
    var w: wire.Writer = .init(s.gpa, &body);
    try written(w.string(""));
    return s.send(conn, .prompt, j.call(j.prompt, secrets.prompt_iface, "Prompt"), .{ .signature = "s", .bytes = body.items });
}

/// The prompt for `after` completed (not dismissed).
fn prompted(s: *SecretService, conn: *Connection, after: Step) Connection.Error!void {
    return switch (after) {
        .unlock => s.afterUnlock(conn),
        .create => s.finish(conn, null),
        .delete => s.deleted(conn),
        else => unreachable,
    };
}

/// Calls `method` as the running op's `step`.
fn send(s: *SecretService, conn: *Connection, step: Step, method: Connection.Method, body: Connection.Body) Connection.Error!void {
    const j = s.queue.items[0];
    j.serial = try conn.call(method, body);
    j.step = step;
}

/// The running op is answered `result` (a secret owned): its session
/// closed, the next op begun. A next op that can't begin for lack of
/// memory is answered so in turn.
fn finish(s: *SecretService, conn: *Connection, result: secrets.Error!?[]u8) Connection.Error!void {
    const j = s.queue.orderedRemove(0);
    const r: secrets.Error!?[]const u8 = if (result) |v| v else |e| e;
    s.answers.appendAssumeCapacity(.{ .id = j.id, .op = j.op, .result = r });
    // Nothing of it is needed but its session: what it stores goes now.
    wipe(s.gpa, j.secret);
    j.secret = &.{};
    s.unclosed.appendAssumeCapacity(j);
    try s.closeLeft(conn);
    while (s.queue.items.len > 0) {
        s.begin(conn) catch |e| {
            if (e != error.OutOfMemory) return e;
            const next = s.queue.orderedRemove(0);
            s.answers.appendAssumeCapacity(.{ .id = next.id, .op = next.op, .result = error.OutOfMemory });
            s.freeJob(next);
            continue;
        };
        break;
    }
}

/// Closes the sessions of the ops answered (their replies aren't waited
/// for); those that can't be queued for lack of memory wait for the
/// next try.
fn closeLeft(s: *SecretService, conn: *Connection) Connection.Error!void {
    while (s.unclosed.items.len > 0) {
        const j = s.unclosed.items[0];
        if (j.session.len > 0) {
            _ = conn.call(j.call(j.session, secrets.session_iface, "Close"), .{}) catch |e| {
                if (e != error.OutOfMemory) return e;
                return;
            };
        }
        _ = s.unclosed.orderedRemove(0);
        s.freeJob(j);
    }
}

fn service(destination: []const u8, path: []const u8, iface: []const u8, member: []const u8) Connection.Method {
    return .{ .destination = destination, .path = path, .interface = iface, .member = member };
}

fn written(r: wire.Writer.Error!void) Connection.Error!void {
    r catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => error.Invalid,
    };
}

/// Zeroes `list`'s whole buffer, then frees it.
fn wipeList(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) void {
    std.crypto.secureZero(u8, list.allocatedSlice());
    list.deinit(gpa);
}

/// The bus is gone: every op is answered `NoKeyring`.
pub fn lose(s: *SecretService) void {
    for (s.queue.items) |j| {
        s.answers.appendAssumeCapacity(.{ .id = j.id, .op = j.op, .result = error.NoKeyring });
        s.freeJob(j);
    }
    s.queue.clearRetainingCapacity();
    // Sessions and match rules went with the connection.
    for (s.unclosed.items) |j| s.freeJob(j);
    s.unclosed.clearRetainingCapacity();
    s.completed_serial = 0;
    s.completed_added = false;
    s.owner_serial = 0;
    s.owner_len = 0;
}

/// The answers since the last call, copied into `arena` for a frame;
/// the secrets they carry stay here until the next call, which zeroes
/// and frees them (and those of the call before). On out of memory
/// nothing is taken.
pub fn takeAnswers(s: *SecretService, arena: std.mem.Allocator) error{OutOfMemory}![]const secrets.Answer {
    s.wipeHanded();
    if (s.answers.items.len == 0) return &.{};
    try s.handed.ensureUnusedCapacity(s.gpa, s.answers.items.len);
    const out = try arena.dupe(secrets.Answer, s.answers.items);
    for (s.answers.items) |a| if (a.result) |v| if (v) |bytes| s.handed.appendAssumeCapacity(@constCast(bytes)) else {} else |_| {};
    s.answers.clearRetainingCapacity();
    return out;
}

/// Zeroes and frees the secrets the last frame was given.
pub fn wipeHanded(s: *SecretService) void {
    for (s.handed.items) |bytes| wipe(s.gpa, bytes);
    s.handed.clearRetainingCapacity();
}

fn wipeAnswer(s: *SecretService, a: secrets.Answer) void {
    if (a.result) |v| if (v) |bytes| wipe(s.gpa, @constCast(bytes)) else {} else |_| {}
}

/// Zeroes `bytes` (a secret, or a body carrying one) and frees them.
fn wipe(gpa: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    gpa.free(bytes);
}

fn freeJob(s: *SecretService, j: *Job) void {
    wipe(s.gpa, j.secret);
    j.arena.deinit();
    s.gpa.destroy(j);
}

const testing = std.testing;
const linux = std.os.linux;
const test_bus = @import("../dbus/test_bus.zig");

const test_key: secrets.Key = .{ .app_id = "com.example.App", .account = "alice" };
const session_path = "/org/freedesktop/secrets/session/s1";
const login = "/org/freedesktop/secrets/collection/login";
const item_a = "/org/freedesktop/secrets/collection/login/1";
const item_b = "/org/freedesktop/secrets/collection/login/2";
const prompt_path = "/org/freedesktop/secrets/prompt/p1";
/// The service's unique name, set on what it sends as the bus would.
const keyring_name = ":1.7";

/// The service on one end of a socket pair and the bus on the other,
/// peer-to-peer: the test plays the bus and the keyring, setting
/// senders as the bus does.
const Pair = struct {
    s: SecretService,
    conn: Connection,
    bus: Connection,
    serial: u32 = 100,

    fn init(gpa: std.mem.Allocator) !Pair {
        var sp: [2]linux.fd_t = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &sp)) != .SUCCESS) return error.TestSocket;
        return .{
            .s = .{ .gpa = gpa },
            .conn = .{ .gpa = gpa, .fd = sp[0], .unix_fds = false, .guid = @splat('0') },
            .bus = .{ .gpa = testing.allocator, .fd = sp[1], .unix_fds = false, .guid = @splat('0') }, // the test's, whatever the app's side uses
        };
    }

    fn deinit(p: *Pair) void {
        p.s.deinit();
        p.conn.deinit();
        p.bus.deinit();
    }

    /// The app's side reads what came and gives it to the service, as
    /// `Desktop.poll` does.
    fn pump(p: *Pair) !void {
        try p.conn.receive();
        while (try p.conn.next()) |got| {
            var m = got;
            defer m.deinit(p.conn.gpa);
            _ = try p.s.take(&p.conn, m.message);
        }
        if (p.conn.wantsWrite()) try p.conn.flush();
    }

    /// The next call to the keyring: `member` of `iface` at `path`.
    /// Caller frees.
    fn takeCall(p: *Pair, path: []const u8, iface: []const u8, member: []const u8) !Connection.Received {
        var m = try waitFor(&p.bus);
        errdefer m.deinit(p.bus.gpa);
        const f = m.message.header.fields;
        if (!std.mem.eql(u8, member, f.member orelse "")) std.debug.print("got {?s}, want {s}\n", .{ f.member, member });
        try testing.expectEqualStrings(member, f.member.?);
        try testing.expectEqualStrings(path, f.path.?);
        try testing.expectEqualStrings(iface, f.interface.?);
        // OpenSession to the well-known name, the rest to the unique
        // name that answered it.
        if (std.mem.eql(u8, member, "OpenSession")) try testing.expectEqualStrings(secrets.service_name, f.destination.?) else if (!std.mem.eql(u8, member, "AddMatch")) try testing.expectEqualStrings(keyring_name, f.destination.?);
        return m;
    }

    /// Sends a message as the bus relays it, from `sender`.
    fn sendFrom(p: *Pair, header: wire.Header, body: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        p.serial += 1;
        var h = header;
        h.serial = p.serial;
        try wire.encode(testing.allocator, &out, .{ .header = h, .body = body });
        try test_bus.writeAll(p.bus.fd, out.items);
    }

    /// The keyring answers `call` with `body` of `sig`.
    fn answer(p: *Pair, call: wire.Message, sig: []const u8, body: []const u8) !void {
        try p.sendFrom(.{ .kind = .method_return, .serial = 0, .fields = .{ .reply_serial = call.header.serial, .sender = keyring_name, .signature = sig } }, body);
    }

    /// The keyring refuses `call` with `name`.
    fn refuse(p: *Pair, call: wire.Message, name: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.string("no");
        try p.sendFrom(.{ .kind = .@"error", .serial = 0, .fields = .{ .reply_serial = call.header.serial, .error_name = name, .sender = keyring_name, .signature = "s" } }, body.items);
    }

    /// One object path in reply to `call`.
    fn answerPath(p: *Pair, call: wire.Message, path: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(path);
        try p.answer(call, "o", body.items);
    }

    /// Two object paths (CreateItem's `oo`) in reply to `call`.
    fn answerPaths(p: *Pair, call: wire.Message, a: []const u8, b: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.objectPath(a);
        try w.objectPath(b);
        try p.answer(call, "oo", body.items);
    }

    /// The bus's AddMatch for `rule`, unanswered. Caller frees.
    fn takeAddMatch(p: *Pair, rule: []const u8) !Connection.Received {
        var add = try waitFor(&p.bus);
        errdefer add.deinit(testing.allocator);
        try testing.expectEqualStrings("AddMatch", add.message.header.fields.member.?);
        var r = add.message.reader();
        try testing.expectEqualStrings(rule, try r.string());
        return add;
    }

    /// The bus answers the AddMatch for `Completed` and the one for the
    /// keyring leaving; nothing (no Prompt) goes before both are.
    fn takeMatch(p: *Pair) !void {
        var add = try p.takeAddMatch(completed_match);
        defer add.deinit(testing.allocator);
        var buf: [owner_rule_max]u8 = undefined;
        var owner = try p.takeAddMatch(ownerRule(&buf, keyring_name));
        defer owner.deinit(testing.allocator);
        try p.expectQuiet();
        try p.bus.reply(add.message, .{});
        try p.pump();
        try p.expectQuiet();
        try p.bus.reply(owner.message, .{});
        try p.pump();
    }

    /// The bus's `NameOwnerChanged(name, old, new)`, sent as from `from`.
    fn ownerChanged(p: *Pair, name: []const u8, old: []const u8, new: []const u8, from: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.string(name);
        try w.string(old);
        try w.string(new);
        try p.sendFrom(.{ .kind = .signal, .serial = 0, .fields = .{ .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "NameOwnerChanged", .sender = from, .signature = "sss" } }, body.items);
        try p.pump();
    }

    /// OpenSession("plain", "") answered with `session_path`.
    fn openSession(p: *Pair) !void {
        var m = try p.takeCall(secrets.service_path, secrets.service_iface, "OpenSession");
        defer m.deinit(testing.allocator);
        try testing.expectEqualStrings("sv", m.message.header.fields.signature);
        var r = m.message.reader();
        try testing.expectEqualStrings("plain", try r.string());
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.variant("s");
        try w.string("");
        try w.objectPath(session_path);
        try p.answer(m.message, "vo", body.items);
        try p.pump();
    }

    /// SearchItems with `key`'s attributes, answered with `unlocked`
    /// and `locked`.
    fn search(p: *Pair, unlocked: []const []const u8, locked: []const []const u8) !void {
        var m = try p.takeCall(secrets.service_path, secrets.service_iface, "SearchItems");
        defer m.deinit(testing.allocator);
        try testing.expectEqualStrings("a{ss}", m.message.header.fields.signature);
        var r = m.message.reader();
        var attrs = try r.array();
        var e = try attrs.structure();
        try testing.expectEqualStrings("xdg:schema", try e.string());
        try testing.expectEqualStrings(test_key.app_id, try e.string());
        e = try attrs.structure();
        try testing.expectEqualStrings("account", try e.string());
        try testing.expectEqualStrings(test_key.account, try e.string());
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try secrets.writePaths(&w, unlocked);
        try secrets.writePaths(&w, locked);
        try p.answer(m.message, "aoao", body.items);
        try p.pump();
    }

    /// Unlock of `want`, answered with `prompt` ("/" for none).
    fn unlock(p: *Pair, want: []const []const u8, with: []const u8) !void {
        var m = try p.takeCall(secrets.service_path, secrets.service_iface, "Unlock");
        defer m.deinit(testing.allocator);
        var r = m.message.reader();
        var a = try r.array();
        for (want) |path| try testing.expectEqualStrings(path, try a.objectPath());
        try testing.expect(a.peek() == null);
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try secrets.writePaths(&w, if (std.mem.eql(u8, with, "/")) want else &.{});
        try w.objectPath(with);
        try p.answer(m.message, "aoo", body.items);
        try p.pump();
    }

    /// `Prompt.Prompt("")` on `prompt_path` (after the AddMatch when
    /// `first`), answered; then `Completed(dismissed)` from `from`.
    fn prompt(p: *Pair, first: bool, dismissed: bool, from: []const u8) !void {
        if (first) try p.takeMatch();
        var m = try p.takeCall(prompt_path, secrets.prompt_iface, "Prompt");
        defer m.deinit(testing.allocator);
        var r = m.message.reader();
        try testing.expectEqualStrings("", try r.string());
        try p.answer(m.message, "", "");
        try p.pump();
        try p.completed(prompt_path, dismissed, from);
    }

    /// `Completed(dismissed, v)` on `path`, from `from`.
    fn completed(p: *Pair, path: []const u8, dismissed: bool, from: []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.boolean(dismissed);
        try w.variant("ao");
        try w.endArray(try w.beginArray('o'));
        try p.sendFrom(.{ .kind = .signal, .serial = 0, .fields = .{ .path = path, .interface = secrets.prompt_iface, .member = "Completed", .sender = from, .signature = "bv" } }, body.items);
        try p.pump();
    }

    /// GetSecret on `item`, answered with `value`.
    fn getSecret(p: *Pair, item: []const u8, value: []const u8) !void {
        var m = try p.takeCall(item, secrets.item_iface, "GetSecret");
        defer m.deinit(testing.allocator);
        var r = m.message.reader();
        try testing.expectEqualStrings(session_path, try r.objectPath());
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        try w.structure();
        try w.objectPath(session_path);
        try w.endArray(try w.beginArray('y'));
        const v = try w.beginArray('y');
        for (value) |b| try w.byte(b);
        try w.endArray(v);
        try w.string("text/plain");
        try p.answer(m.message, "(oayays)", body.items);
        try p.pump();
    }

    /// The session closed (its reply ignored).
    fn close(p: *Pair) !void {
        var m = try p.takeCall(session_path, secrets.session_iface, "Close");
        defer m.deinit(testing.allocator);
        try p.answer(m.message, "", "");
        try p.pump();
    }

    /// Takes the answers, expecting `want` (ids, results; a secret's
    /// bytes compared).
    fn expectAnswers(p: *Pair, want: []const secrets.Answer) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = try p.s.takeAnswers(arena.allocator());
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| {
            try testing.expectEqual(w.id, g.id);
            try testing.expectEqual(w.op, g.op);
            const wv = w.result catch |e| {
                try testing.expectError(e, g.result);
                continue;
            };
            const gv = try g.result;
            if (wv) |bytes| try testing.expectEqualStrings(bytes, gv.?) else try testing.expectEqual(null, gv);
        }
    }

    /// Nothing more was sent.
    fn expectQuiet(p: *Pair) !void {
        try p.bus.receive();
        if (try p.bus.next()) |got| {
            var m = got;
            defer m.deinit(p.bus.gpa);
            std.debug.print("unexpected {?s}\n", .{m.message.header.fields.member});
            return error.TestUnexpectedMessage;
        }
    }
};

/// The next message on `c` within 2 s (a service that never sends fails
/// the test instead of hanging it).
fn waitFor(c: *Connection) !Connection.Received {
    var waited: u32 = 0;
    while (waited < 2000) : (waited += 10) {
        if (try c.next()) |m| return m;
        var fds = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 10);
        try c.receive();
    }
    return error.TestTimeout;
}

/// Store's calls up to CreateItem (returned, unanswered): OpenSession,
/// ReadAlias("default") → login, Unlock([login]) with no prompt.
fn storeUpToCreate(p: *Pair) !Connection.Received {
    try p.openSession();
    var alias = try p.takeCall(secrets.service_path, secrets.service_iface, "ReadAlias");
    defer alias.deinit(testing.allocator);
    var r = alias.message.reader();
    try testing.expectEqualStrings("default", try r.string());
    try p.answerPath(alias.message, login);
    try p.pump();
    try p.unlock(&.{login}, "/");
    return p.takeCall(login, secrets.collection_iface, "CreateItem");
}

test "store: a plain session, the default collection unlocked, CreateItem replacing; answered, the session closed" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 7, .store, test_key, "Example token", "s3cret");
    var create = try storeUpToCreate(&p);
    defer create.deinit(testing.allocator);
    try testing.expectEqualStrings("a{sv}(oayays)b", create.message.header.fields.signature);
    var r = create.message.reader();
    try r.skip();
    var s = try r.structure();
    try testing.expectEqualStrings(session_path, try s.objectPath());
    _ = try s.bytes();
    try testing.expectEqualStrings("s3cret", try s.bytes());
    try testing.expect(try r.boolean()); // replace
    try p.expectAnswers(&.{});
    try p.answerPaths(create.message, item_a, "/");
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 7, .op = .store, .result = null }});
    try p.expectQuiet();
}

test "look up: SearchItems finds an unlocked item, GetSecret reads it" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{item_a}, &.{item_b});
    try p.getSecret(item_a, "s3cret");
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = "s3cret" }});
}

test "look up: nothing stored is null, nothing read" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{});
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = null }});
    try p.expectQuiet();
}

test "a locked collection: Unlock gives a prompt, shown; completed, the secret is read" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{ item_b, item_a });
    try p.unlock(&.{item_b}, prompt_path);
    try p.prompt(true, false, keyring_name);
    try p.getSecret(item_b, "unlocked");
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = "unlocked" }});
}

test "a prompt dismissed is Dismissed, nothing read; the next op's prompt needs no second AddMatch" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.s.start(&p.conn, 2, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, prompt_path);
    try p.prompt(true, true, keyring_name);
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = error.Dismissed }});
    // The second op starts once the first ends.
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, prompt_path);
    try p.prompt(false, false, keyring_name);
    try p.getSecret(item_a, "x");
    try p.close();
    try p.expectAnswers(&.{.{ .id = 2, .op = .look_up, .result = "x" }});
}

test "a Completed on another path or from another sender is ignored" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, prompt_path);
    try p.takeMatch();
    var m = try p.takeCall(prompt_path, secrets.prompt_iface, "Prompt");
    try p.answer(m.message, "", "");
    m.deinit(testing.allocator);
    try p.pump();
    try p.completed("/org/freedesktop/secrets/prompt/other", true, keyring_name);
    try p.completed(prompt_path, true, ":1.99");
    try p.expectQuiet();
    try p.expectAnswers(&.{});
    try p.completed(prompt_path, false, keyring_name);
    try p.getSecret(item_a, "ok");
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = "ok" }});
}

test "still locked after unlocking: Locked" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, "/");
    var m = try p.takeCall(item_a, secrets.item_iface, "GetSecret");
    defer m.deinit(testing.allocator);
    try p.refuse(m.message, "org.freedesktop.Secret.Error.IsLocked");
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = error.Locked }});
}

test "delete: the locked ones unlocked, each deleted, a prompt waited for" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 3, .delete, test_key, "", "");
    try p.openSession();
    try p.search(&.{item_a}, &.{item_b});
    try p.unlock(&.{item_b}, "/");
    var da = try p.takeCall(item_a, secrets.item_iface, "Delete");
    try p.answerPath(da.message, prompt_path);
    da.deinit(testing.allocator);
    try p.pump();
    try p.prompt(true, false, keyring_name);
    var db = try p.takeCall(item_b, secrets.item_iface, "Delete");
    try p.answerPath(db.message, "/");
    db.deinit(testing.allocator);
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 3, .op = .delete, .result = null }});
}

test "the keyring leaving while its prompt shows: NoKeyring, the next op runs; its name handed over, another name's leaving, or a lookalike not from the bus, changes nothing" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.s.start(&p.conn, 2, .delete, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, prompt_path);
    try p.takeMatch();
    var m = try p.takeCall(prompt_path, secrets.prompt_iface, "Prompt");
    defer m.deinit(testing.allocator);
    try p.answer(m.message, "", "");
    try p.pump();
    try p.ownerChanged("org.example.Other", keyring_name, "", "org.freedesktop.DBus");
    try p.ownerChanged(keyring_name, keyring_name, "", ":1.66");
    try p.ownerChanged(":1.8", ":1.8", "", "org.freedesktop.DBus");
    // Another keyring takes the name: the one showing the prompt is
    // still there, its `Completed` still counts.
    try p.ownerChanged(secrets.service_name, keyring_name, ":1.9", "org.freedesktop.DBus");
    try p.expectAnswers(&.{});
    // Then it leaves the bus.
    try p.ownerChanged(keyring_name, keyring_name, "", "org.freedesktop.DBus");
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = error.NoKeyring }});
    try p.openSession();
    try p.search(&.{}, &.{});
    try p.close();
    try p.expectAnswers(&.{.{ .id = 2, .op = .delete, .result = null }});
}

test "delete: an item gone before its Delete (NoSuchObject) counts as deleted" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 3, .delete, test_key, "", "");
    try p.openSession();
    try p.search(&.{ item_a, item_b }, &.{});
    var da = try p.takeCall(item_a, secrets.item_iface, "Delete");
    defer da.deinit(testing.allocator);
    try p.refuse(da.message, "org.freedesktop.Secret.Error.NoSuchObject");
    try p.pump();
    var db = try p.takeCall(item_b, secrets.item_iface, "Delete");
    defer db.deinit(testing.allocator);
    try p.answerPath(db.message, "/");
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 3, .op = .delete, .result = null }});
}

test "delete: more matches than one search keeps are all deleted, searching again until none is left" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    var names: [secrets.max_items + 1][64]u8 = undefined;
    var paths: [secrets.max_items + 1][]const u8 = undefined;
    for (&names, &paths, 0..) |*n, *path, k| path.* = try std.fmt.bufPrint(n, "/org/freedesktop/secrets/collection/login/{d}", .{k + 10});
    try p.s.start(&p.conn, 3, .delete, test_key, "", "");
    try p.openSession();
    try p.search(&paths, &.{});
    for (paths[0..secrets.max_items]) |path| {
        var d = try p.takeCall(path, secrets.item_iface, "Delete");
        defer d.deinit(testing.allocator);
        try p.answerPath(d.message, "/");
        try p.pump();
    }
    try p.expectAnswers(&.{});
    try p.search(paths[secrets.max_items..], &.{});
    var d = try p.takeCall(paths[secrets.max_items], secrets.item_iface, "Delete");
    defer d.deinit(testing.allocator);
    try p.answerPath(d.message, "/");
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 3, .op = .delete, .result = null }});
}

test "a Completed that comes before Prompt's own reply counts; the late reply is ignored" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, prompt_path);
    try p.takeMatch();
    var m = try p.takeCall(prompt_path, secrets.prompt_iface, "Prompt");
    defer m.deinit(testing.allocator);
    try p.completed(prompt_path, false, keyring_name);
    try p.answer(m.message, "", "");
    try p.pump();
    try p.getSecret(item_a, "x");
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = "x" }});
}

test "delete with nothing stored is answered, nothing deleted" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 3, .delete, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{});
    try p.close();
    try p.expectAnswers(&.{.{ .id = 3, .op = .delete, .result = null }});
}

test "no service, or one the sandbox hides: NoKeyring; the next op asks again" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .store, test_key, "l", "s");
    try p.s.start(&p.conn, 2, .look_up, test_key, "", "");
    for ([_][]const u8{ "org.freedesktop.DBus.Error.ServiceUnknown", "org.freedesktop.DBus.Error.AccessDenied" }) |name| {
        var m = try p.takeCall(secrets.service_path, secrets.service_iface, "OpenSession");
        defer m.deinit(testing.allocator);
        try p.refuse(m.message, name);
        try p.pump();
    }
    try p.expectAnswers(&.{ .{ .id = 1, .op = .store, .result = error.NoKeyring }, .{ .id = 2, .op = .look_up, .result = error.NoKeyring } });
    try p.expectQuiet(); // no session to close
}

test "no default collection: NoKeyring" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .store, test_key, "l", "s");
    try p.openSession();
    var alias = try p.takeCall(secrets.service_path, secrets.service_iface, "ReadAlias");
    defer alias.deinit(testing.allocator);
    try p.answerPath(alias.message, "/");
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .store, .result = error.NoKeyring }});
}

test "malformed replies are Failed and the next op runs: a session of the wrong type, a secret too big" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.s.start(&p.conn, 2, .look_up, test_key, "", "");
    var m = try p.takeCall(secrets.service_path, secrets.service_iface, "OpenSession");
    try p.answerPath(m.message, session_path); // "o", not "vo"
    m.deinit(testing.allocator);
    try p.pump();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = error.Failed }});
    try p.openSession();
    try p.search(&.{item_a}, &.{});
    const big = try testing.allocator.alloc(u8, secrets.max_secret + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try p.getSecret(item_a, big);
    try p.close();
    try p.expectAnswers(&.{.{ .id = 2, .op = .look_up, .result = error.Failed }});
}

test "ops queue: a store then a look-up are answered in order; past max_queued Busy" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .store, test_key, "l", "new");
    try p.s.start(&p.conn, 2, .look_up, test_key, "", "");
    for (2..secrets.max_queued) |i| try p.s.start(&p.conn, @intCast(i + 1), .delete, test_key, "", "");
    try testing.expectError(error.Busy, p.s.start(&p.conn, 99, .delete, test_key, "", ""));
    var create = try storeUpToCreate(&p);
    try p.answerPaths(create.message, item_a, "/");
    create.deinit(testing.allocator);
    try p.pump();
    try p.close();
    try p.openSession();
    try p.search(&.{item_a}, &.{});
    try p.getSecret(item_a, "new");
    try p.close();
    try p.expectAnswers(&.{ .{ .id = 1, .op = .store, .result = null }, .{ .id = 2, .op = .look_up, .result = "new" } });
}

test "after OpenSession every call, Close too, goes to the unique name that answered it, not to whoever owns the name now" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .delete, test_key, "", "");
    try p.openSession();
    try p.search(&.{item_a}, &.{}); // takeCall checks each destination
    var d = try p.takeCall(item_a, secrets.item_iface, "Delete");
    defer d.deinit(testing.allocator);
    try p.answerPath(d.message, "/");
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .delete, .result = null }});
}

test "an AddMatch the bus refuses: the op Failed, its Prompt never sent; the next prompt asks again only for that rule" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.s.start(&p.conn, 2, .look_up, test_key, "", "");
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, prompt_path);
    var buf: [owner_rule_max]u8 = undefined;
    {
        var add = try p.takeAddMatch(completed_match);
        defer add.deinit(testing.allocator);
        var owner = try p.takeAddMatch(ownerRule(&buf, keyring_name));
        defer owner.deinit(testing.allocator);
        try p.bus.reply(add.message, .{});
        try p.bus.replyError(owner.message, "org.freedesktop.DBus.Error.LimitsExceeded", "too many");
        try p.pump();
    }
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = error.Failed }});
    try p.openSession();
    try p.search(&.{}, &.{item_a});
    try p.unlock(&.{item_a}, prompt_path);
    {
        var owner = try p.takeAddMatch(ownerRule(&buf, keyring_name));
        defer owner.deinit(testing.allocator);
        try p.expectQuiet();
        try p.bus.reply(owner.message, .{});
        try p.pump();
    }
    try p.prompt(false, false, keyring_name);
    try p.getSecret(item_a, "x");
    try p.close();
    try p.expectAnswers(&.{.{ .id = 2, .op = .look_up, .result = "x" }});
}

test "CreateItem answering neither an item nor a prompt is Failed" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .store, test_key, "l", "s");
    var create = try storeUpToCreate(&p);
    defer create.deinit(testing.allocator);
    try p.answerPaths(create.message, "/", "/");
    try p.pump();
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .store, .result = error.Failed }});
}

test "out of memory right after OpenSession: its session is closed all the same" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{});
    p.s.gpa = failing.allocator();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    failing.fail_index = failing.alloc_index;
    try p.openSession();
    p.s.gpa = testing.allocator;
    try p.close();
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = error.OutOfMemory }});
}

test "a Close that couldn't be queued is sent later; the op's answer isn't held back" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.openSession();
    var m = try p.takeCall(secrets.service_path, secrets.service_iface, "SearchItems");
    defer m.deinit(testing.allocator);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(testing.allocator);
    var w: wire.Writer = .init(testing.allocator, &body);
    try secrets.writePaths(&w, &.{});
    try secrets.writePaths(&w, &.{});
    try p.answer(m.message, "aoao", body.items);
    var got = try waitFor(&p.conn);
    defer got.deinit(testing.allocator);
    // Close can't be queued: out of memory.
    p.conn.out.clearAndFree(testing.allocator);
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 0 });
    p.conn.gpa = failing.allocator();
    try testing.expect(try p.s.take(&p.conn, got.message));
    p.conn.gpa = testing.allocator;
    try p.expectAnswers(&.{.{ .id = 1, .op = .look_up, .result = null }});
    try p.expectQuiet();
    // The next op closes it first.
    try p.s.start(&p.conn, 2, .look_up, test_key, "", "");
    if (p.conn.wantsWrite()) try p.conn.flush();
    try p.close();
    try p.openSession();
    try p.search(&.{}, &.{});
    try p.close();
    try p.expectAnswers(&.{.{ .id = 2, .op = .look_up, .result = null }});
}

test "the bus gone: every op is NoKeyring" {
    var p: Pair = try .init(testing.allocator);
    defer p.deinit();
    try p.s.start(&p.conn, 1, .look_up, test_key, "", "");
    try p.s.start(&p.conn, 2, .store, test_key, "l", "s");
    p.s.lose();
    try p.expectAnswers(&.{ .{ .id = 1, .op = .look_up, .result = error.NoKeyring }, .{ .id = 2, .op = .store, .result = error.NoKeyring } });
}

/// An allocator that notes, of every block freed, whether it held
/// `text` when it was freed: a secret left behind.
const Watch = struct {
    child: std.mem.Allocator,
    text: []const u8,
    leaked: usize = 0,
    freed: usize = 0,

    fn allocator(w: *Watch) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        return w.child.rawAlloc(len, alignment, ra);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        // Growing moves (alloc, copy, free): the old block is let go
        // holding what it held.
        if (new_len > memory.len) {
            w.check(memory);
            return false;
        }
        return w.child.rawResize(memory, alignment, new_len, ra);
    }
    fn remap(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        // Every move goes through alloc, copy and free: a block grown
        // past is let go holding what it held.
        if (new_len > memory.len) w.check(memory);
        return null;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const w: *Watch = @ptrCast(@alignCast(ctx));
        w.freed += 1;
        w.check(memory);
        w.child.rawFree(memory, alignment, ra);
    }
    /// Counts `memory` as leaked when it holds any 16 bytes of the text
    /// (all of it when shorter). A debug build's `Allocator.free` fills
    /// a block with undefined bytes before `free` sees it, so a block
    /// left behind by growth is checked where it is let go: `remap`
    /// and `resize`, which come first with its bytes still there.
    fn check(w: *Watch, memory: []const u8) void {
        const n = @min(16, w.text.len);
        var i: usize = 0;
        while (i + n <= w.text.len) : (i += 8) if (std.mem.indexOf(u8, memory, w.text[i..][0..n]) != null) {
            w.leaked += 1;
            return;
        };
    }
};

test "no block freed holds the secret: what was stored, what was looked up, once the next frame takes its answers" {
    var watch: Watch = .{ .child = testing.allocator, .text = "s3cret-value" };
    {
        var p: Pair = try .init(watch.allocator());
        defer p.deinit();
        try p.s.start(&p.conn, 1, .store, test_key, "l", "s3cret-value");
        var create = try storeUpToCreate(&p);
        try p.answerPaths(create.message, item_a, "/");
        create.deinit(testing.allocator);
        try p.pump();
        try p.close();
        try p.s.start(&p.conn, 2, .look_up, test_key, "", "");
        try p.openSession();
        try p.search(&.{item_a}, &.{});
        try p.getSecret(item_a, "s3cret-value");
        try p.close();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const got = try p.s.takeAnswers(arena.allocator());
        try testing.expectEqualStrings("s3cret-value", (try got[1].result).?);
        const freed = watch.freed;
        _ = try p.s.takeAnswers(arena.allocator()); // the next frame
        try testing.expect(watch.freed > freed);
        // One still to free, wiped by deinit: an op queued, never sent.
        try p.s.start(&p.conn, 3, .store, test_key, "l", "s3cret-value");
        p.s.lose();
    }
    try testing.expectEqual(0, watch.leaked);
}

test "no block freed holds any part of a long secret stored: the body carrying it never grows past a copy" {
    var long: [4096]u8 = undefined;
    for (0..long.len / 8) |k| _ = std.fmt.bufPrint(long[k * 8 ..][0..8], "s{d:0>6}-", .{k}) catch unreachable;
    var watch: Watch = .{ .child = testing.allocator, .text = &long };
    {
        var p: Pair = try .init(watch.allocator());
        defer p.deinit();
        try p.s.start(&p.conn, 1, .store, test_key, "A label long enough to matter, more or less", &long);
        var create = try storeUpToCreate(&p);
        try p.answerPaths(create.message, item_a, "/");
        create.deinit(testing.allocator);
        try p.pump();
        try p.close();
    }
    try testing.expectEqual(0, watch.leaked);
}

/// Plays a keyring that finds `item_a` holding "s3cret" and answers
/// every call, until op `id` is answered.
fn serveUntilAnswered(p: *Pair) !void {
    while (p.s.answers.items.len == 0) {
        var m = try waitFor(&p.bus);
        defer m.deinit(testing.allocator);
        const member = m.message.header.fields.member orelse "";
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(testing.allocator);
        var w: wire.Writer = .init(testing.allocator, &body);
        if (std.mem.eql(u8, member, "OpenSession")) {
            try w.variant("s");
            try w.string("");
            try w.objectPath(session_path);
            try p.answer(m.message, "vo", body.items);
        } else if (std.mem.eql(u8, member, "SearchItems")) {
            // Locked: an Unlock and its prompt every time.
            try secrets.writePaths(&w, &.{});
            try secrets.writePaths(&w, &.{item_a});
            try p.answer(m.message, "aoao", body.items);
        } else if (std.mem.eql(u8, member, "ReadAlias")) {
            try w.objectPath(login);
            try p.answer(m.message, "o", body.items);
        } else if (std.mem.eql(u8, member, "Unlock")) {
            try secrets.writePaths(&w, &.{});
            try w.objectPath(prompt_path);
            try p.answer(m.message, "aoo", body.items);
        } else if (std.mem.eql(u8, member, "Prompt")) {
            try p.answer(m.message, "", "");
            try p.pump();
            try p.completed(prompt_path, false, keyring_name);
        } else if (std.mem.eql(u8, member, "CreateItem")) {
            try w.objectPath(item_a);
            try w.objectPath("/");
            try p.answer(m.message, "oo", body.items);
        } else if (std.mem.eql(u8, member, "Delete")) {
            try w.objectPath("/");
            try p.answer(m.message, "o", body.items);
        } else if (std.mem.eql(u8, member, "GetSecret")) {
            try w.structure();
            try w.objectPath(session_path);
            try w.endArray(try w.beginArray('y'));
            const v = try w.beginArray('y');
            for ("s3cret") |b| try w.byte(b);
            try w.endArray(v);
            try w.string("text/plain");
            try p.answer(m.message, "(oayays)", body.items);
        } else try p.answer(m.message, "", "");
        try p.pump();
    }
}

test "out of memory while an op runs (store, look up, delete, each through a prompt): it still ends (done, or OutOfMemory), nothing leaks" {
    inline for (.{ secrets.Op.store, secrets.Op.look_up, secrets.Op.delete }) |op| {
        try testing.checkAllAllocationFailures(testing.allocator, struct {
            fn run(gpa: std.mem.Allocator) !void {
                var p: Pair = try .init(gpa);
                defer p.deinit();
                try p.s.start(&p.conn, 1, op, test_key, "l", if (op == .store) "s3cret" else "");
                try serveUntilAnswered(&p);
                var arena: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena.deinit();
                const got = try p.s.takeAnswers(arena.allocator());
                try testing.expectEqual(1, got.len);
                if (got[0].result) |v| {
                    if (op == .look_up) try testing.expectEqualStrings("s3cret", v.?) else try testing.expectEqual(null, v);
                } else |e| {
                    try testing.expectEqual(error.OutOfMemory, e);
                    return e;
                }
            }
        }.run, .{});
    }
}

/// Runs op `id` on a real keyring, polling up to 60 s (a prompt waits for
/// the person at the desktop), and gives its answer (the secret copied
/// into `buf`).
fn runLive(s: *SecretService, conn: *Connection, buf: []u8) !secrets.Error!?[]const u8 {
    var waited: u32 = 0;
    while (s.answers.items.len == 0 and waited < 60_000) : (waited += 50) {
        var fds = [_]linux.pollfd{.{ .fd = conn.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&fds, 1, 50);
        try conn.receive();
        while (try conn.next()) |got| {
            var m = got;
            defer m.deinit(conn.gpa);
            _ = try s.take(conn, m.message);
        }
        if (conn.wantsWrite()) try conn.flush();
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try s.takeAnswers(arena.allocator());
    if (got.len == 0) return error.TestTimeout;
    const v = got[0].result catch |e| return e;
    const bytes = v orelse return null;
    @memcpy(buf[0..bytes.len], bytes);
    return buf[0..bytes.len];
}

test "live: store, look up and delete a test secret in the desktop's keyring (ZUI_SECRET_LIVE=1)" {
    if (testing.environ.getPosix("ZUI_SECRET_LIVE") == null) return error.SkipZigTest;
    const gpa = testing.allocator;
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    var conn = try Connection.openSession(gpa, &env, Connection.default_timeout_ms);
    defer conn.deinit();
    var s: SecretService = .{ .gpa = gpa };
    defer s.deinit();
    // A key of this run's own: nothing stored before is touched.
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    var account_buf: [64]u8 = undefined;
    const account = try std.fmt.bufPrint(&account_buf, "zui-live-test-{d}-{d}", .{ ts.sec, ts.nsec });
    const k: secrets.Key = .{ .app_id = "org.zui.LiveTest", .account = account };
    var buf: [64]u8 = undefined;
    try s.start(&conn, 1, .store, k, "zui live test (safe to delete)", "zui-live-value");
    std.debug.print("\nsecret live: store {any}\n", .{try runLive(&s, &conn, &buf)});
    var cleaned = false;
    // Deleted even when what follows fails, as far as it can be.
    defer if (!cleaned) {
        if (s.start(&conn, 9, .delete, k, "", "")) {
            if (runLive(&s, &conn, &buf)) |_| {} else |_| {}
        } else |_| {}
    };
    try s.start(&conn, 2, .look_up, k, "", "");
    const found = try runLive(&s, &conn, &buf);
    std.debug.print("secret live: look up {s}\n", .{if (found) |v| if (v != null) "found" else "none" else |e| @errorName(e)});
    try testing.expectEqualStrings("zui-live-value", (try found).?);
    try s.start(&conn, 3, .delete, k, "", "");
    cleaned = true;
    std.debug.print("secret live: delete {any}\n", .{try runLive(&s, &conn, &buf)});
    try s.start(&conn, 4, .look_up, k, "", "");
    try testing.expectEqual(null, try (try runLive(&s, &conn, &buf)));
}
