// SPDX-License-Identifier: MIT

//! #1062: the desktop services `Ui.Desktop` gives on Windows beside its dialogs: the keyring (Credential Manager's
//! generic credentials, `Keyring`), keeping awake (`SetThreadExecutionState`, `executionState`) and system-wide
//! shortcuts (`RegisterHotKey`, `Hotkeys`). The parts that build anywhere are tested anywhere; the calls on
//! windows-latest.
//!
//! Credential Manager: https://learn.microsoft.com/en-us/windows/win32/api/wincred/nf-wincred-credwritew
//! SetThreadExecutionState: https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-setthreadexecutionstate
//! RegisterHotKey: https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-registerhotkey

const std = @import("std");
const builtin = @import("builtin");
const secrets = @import("../portal/secrets.zig");
const inhibit = @import("../portal/inhibit.zig");
const keys = @import("../key.zig");
const input = @import("input.zig");

const log = std.log.scoped(.win32);
const windows = builtin.os.tag == .windows;

// ---------------------------------------------------------------- keyring

/// The largest secret Credential Manager keeps (`CRED_MAX_CREDENTIAL_BLOB_SIZE`, 5 × 512 bytes): past it `TooLarge`.
pub const max_secret = 5 * 512;
/// The longest target name, in UTF-16 units with its NUL: "zui:" and the two parts in hex are within it.
const max_target = 4 + 2 * 255 + 1 + 2 * secrets.max_account + 1;

/// The credential's name: `zui:<app id>:<account>`, each in hex (Credential Manager matches names case aside:
/// review of #1078, so `Alice` and `alice` are two), NUL-ended UTF-16 into `buf`; null past its room. What people
/// read is the credential's user name (the account) and comment (the label).
pub fn targetName(buf: *[max_target]u16, key: secrets.Key) ?[:0]u16 {
    var utf8: [max_target]u8 = undefined;
    const text = std.fmt.bufPrint(&utf8, "zui:{x}:{x}", .{ key.app_id, key.account }) catch return null;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], text) catch return null;
    buf[n] = 0;
    return buf[0..n :0];
}

test "#1062: a credential's name is zui:<app id>:<account> in hex, so accounts apart only by case stay apart" {
    var buf: [max_target]u16 = undefined;
    var back: [max_target]u8 = undefined;
    const name = targetName(&buf, .{ .app_id = "org.A", .account = "Al" }).?;
    try std.testing.expectEqualStrings("zui:6f72672e41:416c", back[0..try std.unicode.utf16LeToUtf8(&back, name)]);
    var other: [max_target]u16 = undefined;
    var back2: [max_target]u8 = undefined;
    const lower = targetName(&other, .{ .app_id = "org.A", .account = "al" }).?;
    try std.testing.expectEqualStrings("zui:6f72672e41:616c", back2[0..try std.unicode.utf16LeToUtf8(&back2, lower)]);
    const long: [secrets.max_account]u8 = @splat('\xff');
    try std.testing.expect(targetName(&buf, .{ .app_id = "org.A", .account = &long }) != null);
}

/// The keyring's answers between frames, as the Secret Service's (`takeAnswers`, `wipeHanded`): each op done at
/// once on the frame's thread (Credential Manager is local, no prompt), its answer heard by the next frame.
pub const Keyring = struct {
    gpa: std.mem.Allocator,
    answers: std.ArrayList(secrets.Answer) = .empty,
    /// The secrets the last frame was given: zeroed and freed when the next one takes its own.
    handed: std.ArrayList([]u8) = .empty,

    pub fn deinit(k: *Keyring) void {
        k.wipeHanded();
        for (k.answers.items) |a| wipeAnswer(k.gpa, a);
        k.answers.deinit(k.gpa);
        k.handed.deinit(k.gpa);
    }

    /// Does `op` now and queues its answer as `id`. Refused at once: what `secrets.check` refuses, a secret past
    /// `max_secret`, out of memory.
    pub fn run(k: *Keyring, id: u32, op: secrets.Op, key: secrets.Key, label: []const u8, secret: []const u8) secrets.StartError!void {
        try secrets.check(key, label, secret);
        if (secret.len > max_secret) return error.TooLarge;
        try k.answers.ensureUnusedCapacity(k.gpa, 1);
        try k.handed.ensureUnusedCapacity(k.gpa, k.answers.items.len + 1);
        k.answers.appendAssumeCapacity(.{ .id = id, .op = op, .result = if (windows) credential(k.gpa, op, key, label, secret) else error.NoKeyring });
    }

    pub fn takeAnswers(k: *Keyring, arena: std.mem.Allocator) error{OutOfMemory}![]const secrets.Answer {
        k.wipeHanded();
        if (k.answers.items.len == 0) return &.{};
        const out = try arena.dupe(secrets.Answer, k.answers.items);
        for (k.answers.items) |a| if (a.result) |v| if (v) |bytes| k.handed.appendAssumeCapacity(@constCast(bytes)) else {} else |_| {};
        k.answers.clearRetainingCapacity();
        return out;
    }

    /// Zeroes and frees the secrets the last frame was given.
    pub fn wipeHanded(k: *Keyring) void {
        for (k.handed.items) |bytes| wipe(k.gpa, bytes);
        k.handed.clearRetainingCapacity();
    }
};

fn wipeAnswer(gpa: std.mem.Allocator, a: secrets.Answer) void {
    if (a.result) |v| if (v) |bytes| wipe(gpa, @constCast(bytes)) else {} else |_| {}
}

fn wipe(gpa: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    gpa.free(bytes);
}

const CREDENTIALW = extern struct {
    Flags: u32 = 0,
    Type: u32,
    TargetName: [*:0]const u16,
    Comment: ?[*:0]const u16 = null,
    LastWritten: [2]u32 = .{ 0, 0 },
    CredentialBlobSize: u32 = 0,
    CredentialBlob: ?[*]u8 = null,
    Persist: u32 = 0,
    AttributeCount: u32 = 0,
    Attributes: ?*anyopaque = null,
    TargetAlias: ?[*:0]const u16 = null,
    UserName: ?[*:0]const u16 = null,
};
const CRED_TYPE_GENERIC = 1;
const CRED_PERSIST_LOCAL_MACHINE = 2;
const ERROR_NOT_FOUND = 1168;
/// A logon session with no credential store (a service's, an SSH key's): no keyring there.
const ERROR_NO_SUCH_LOGON_SESSION = 1312;

const advapi32 = struct {
    extern "advapi32" fn CredWriteW(cred: *const CREDENTIALW, flags: u32) callconv(.winapi) i32;
    extern "advapi32" fn CredReadW(target: [*:0]const u16, kind: u32, flags: u32, cred: *?*CREDENTIALW) callconv(.winapi) i32;
    extern "advapi32" fn CredDeleteW(target: [*:0]const u16, kind: u32, flags: u32) callconv(.winapi) i32;
    extern "advapi32" fn CredFree(buf: *anyopaque) callconv(.winapi) void;
};
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

/// One op through Credential Manager: a store replacing what's there, a look-up's secret copied (null when none),
/// a delete of none no error.
fn credential(gpa: std.mem.Allocator, op: secrets.Op, key: secrets.Key, label: []const u8, secret: []const u8) secrets.Error!?[]const u8 {
    var target_buf: [max_target]u16 = undefined;
    const target = targetName(&target_buf, key) orelse return error.Failed;
    switch (op) {
        .store => {
            var user_buf: [secrets.max_account + 1]u16 = undefined;
            var label_buf: [secrets.max_account + 1]u16 = undefined;
            const user = wide(&user_buf, key.account) orelse return error.Failed;
            const comment = wide(&label_buf, label) orelse return error.Failed;
            const cred: CREDENTIALW = .{
                .Type = CRED_TYPE_GENERIC,
                .TargetName = target.ptr,
                .Comment = comment.ptr,
                .CredentialBlobSize = @intCast(secret.len),
                .CredentialBlob = @constCast(secret.ptr),
                .Persist = CRED_PERSIST_LOCAL_MACHINE,
                .UserName = user.ptr,
            };
            if (advapi32.CredWriteW(&cred, 0) == 0) return failed("store", GetLastError());
            return null;
        },
        .look_up => {
            var got: ?*CREDENTIALW = null;
            if (advapi32.CredReadW(target.ptr, CRED_TYPE_GENERIC, 0, &got) == 0) {
                const err = GetLastError();
                return if (err == ERROR_NOT_FOUND) null else failed("look up", err);
            }
            const c = got.?;
            defer advapi32.CredFree(c);
            const blob = if (c.CredentialBlob) |b| b[0..c.CredentialBlobSize] else &.{};
            defer std.crypto.secureZero(u8, @constCast(blob));
            return try gpa.dupe(u8, blob);
        },
        .delete => {
            if (advapi32.CredDeleteW(target.ptr, CRED_TYPE_GENERIC, 0) == 0) {
                const err = GetLastError();
                if (err != ERROR_NOT_FOUND) return failed("delete", err);
            }
            return null;
        },
    }
}

fn failed(what: []const u8, err: u32) error{ Failed, NoKeyring } {
    if (err == ERROR_NO_SUCH_LOGON_SESSION) {
        log.info("keyring: this logon session keeps no credentials", .{});
        return error.NoKeyring;
    }
    log.info("keyring: {s} refused (error {d})", .{ what, err });
    return error.Failed;
}

fn wide(buf: []u16, text: []const u8) ?[:0]u16 {
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], text) catch return null;
    buf[n] = 0;
    return buf[0..n :0];
}

test "#1062: a secret stored is looked up, replaced, deleted; a look-up of none and a delete of none no error" {
    if (!windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var k: Keyring = .{ .gpa = gpa };
    defer k.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const key: secrets.Key = .{ .app_id = "org.forinda.zui.Test", .account = "zui-test-1062" };
    try k.run(1, .delete, key, "", "");
    try k.run(2, .store, key, "zui test", "first");
    // A session without a credential store (CI's, an SSH key's): nothing to test against.
    if (k.answers.items[1].result) |_| {} else |e| if (e == error.NoKeyring) return error.SkipZigTest;
    try k.run(3, .store, key, "zui test", "s3cret");
    try k.run(4, .look_up, key, "", "");
    const got = try k.takeAnswers(arena.allocator());
    try std.testing.expectEqual(4, got.len);
    for (got[0..3]) |a| try std.testing.expectEqual(null, try a.result);
    try std.testing.expectEqualStrings("s3cret", (try got[3].result).?);
    try k.run(5, .delete, key, "", "");
    try k.run(6, .look_up, key, "", "");
    try k.run(7, .delete, key, "", "");
    const after = try k.takeAnswers(arena.allocator());
    for (after) |a| try std.testing.expectEqual(null, try a.result);
}

test "#1062: a secret past Credential Manager's limit, or a key secrets.check refuses, is refused at once" {
    var k: Keyring = .{ .gpa = std.testing.allocator };
    defer k.deinit();
    const big: [max_secret + 1]u8 = @splat('x');
    try std.testing.expectError(error.TooLarge, k.run(1, .store, .{ .app_id = "org.example.A", .account = "a" }, "", &big));
    try std.testing.expectError(error.InvalidKey, k.run(2, .look_up, .{ .app_id = "org.example.A", .account = "" }, "", ""));
    try std.testing.expectEqual(0, k.answers.items.len);
}

// ------------------------------------------------------------- keep awake

const ES_SYSTEM_REQUIRED: u32 = 0x1;
const ES_DISPLAY_REQUIRED: u32 = 0x2;
const ES_CONTINUOUS: u32 = 0x80000000;

/// What `SetThreadExecutionState` is told for `what`: idle keeps the screen and the system on, sleep the system;
/// logging out and switching users Windows holds off for no app (`ponytail:`).
pub fn executionState(what: inhibit.Inhibit) u32 {
    var s: u32 = ES_CONTINUOUS;
    if (what.idle) s |= ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED;
    if (what.sleep) s |= ES_SYSTEM_REQUIRED;
    return s;
}

test "#1062: keeping awake: idle the screen and system, sleep the system, nothing ES_CONTINUOUS alone" {
    try std.testing.expectEqual(ES_CONTINUOUS, executionState(.{}));
    try std.testing.expectEqual(ES_CONTINUOUS | ES_SYSTEM_REQUIRED, executionState(.{ .sleep = true }));
    try std.testing.expectEqual(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED, executionState(.{ .idle = true, .logout = true }));
}

extern "kernel32" fn SetThreadExecutionState(flags: u32) callconv(.winapi) u32;

/// Tells Windows what this thread holds off, when it changed (`last`: what it was told). Called on the frame's
/// thread, whose state it is.
pub fn keepAwake(last: *u32, what: inhibit.Inhibit) void {
    const s = executionState(what);
    if (s == last.*) return;
    last.* = s;
    if (windows) _ = SetThreadExecutionState(s);
}

// ---------------------------------------------------------------- hotkeys

const MOD_ALT = 0x1;
const MOD_CONTROL = 0x2;
const MOD_SHIFT = 0x4;
const MOD_WIN = 0x8;
const MOD_NOREPEAT = 0x4000;
pub const WM_HOTKEY = 0x0312;

/// A shortcut as `RegisterHotKey` takes it: its modifiers and virtual key; null for a key with none.
pub fn hotkeyOf(key: keys.Key, mods: keys.Mods) ?struct { mods: u32, vk: u32 } {
    const vk = vkOf(key) orelse return null;
    var m: u32 = MOD_NOREPEAT;
    if (mods.alt) m |= MOD_ALT;
    if (mods.ctrl) m |= MOD_CONTROL;
    if (mods.shift) m |= MOD_SHIFT;
    if (mods.super) m |= MOD_WIN;
    return .{ .mods = m, .vk = vk };
}

/// The virtual key `input.keyOf` reads as `key`: extended keys first, so Insert is Insert, not the keypad's 0.
fn vkOf(key: keys.Key) ?u32 {
    for ([_]bool{ true, false }) |extended| {
        var vk: u32 = 1;
        while (vk < 0xff) : (vk += 1) if (input.keyOf(vk, .{ .code = 0, .extended = extended, .repeat = false }) == key) return vk;
    }
    return null;
}

test "#1062: a shortcut's hotkey: modifiers, no repeats, the key's virtual key; Insert and the keypad's 0 apart" {
    const h = hotkeyOf(.s, .{ .ctrl = true, .shift = true }).?;
    try std.testing.expectEqual(MOD_NOREPEAT | MOD_CONTROL | MOD_SHIFT, h.mods);
    try std.testing.expectEqual(0x53, h.vk);
    try std.testing.expectEqual(0x2d, hotkeyOf(.insert, .{ .super = true }).?.vk);
    try std.testing.expectEqual(0x60, hotkeyOf(.kp_0, .{}).?.vk);
    try std.testing.expectEqual(0x70 + 4, hotkeyOf(.f5, .{ .alt = true }).?.vk);
}

/// Hotkeys heard on this thread's queue (`Window`'s pump puts each `WM_HOTKEY` with no window here), by their id;
/// the most kept between polls, `max_heard`.
pub threadlocal var heard: [max_heard]u16 = undefined;
pub threadlocal var heard_len: u8 = 0;
const max_heard = 16;

/// What the pump calls for a `WM_HOTKEY`.
pub fn hear(id: usize) void {
    if (heard_len < max_heard and id <= std.math.maxInt(u16)) {
        heard[heard_len] = @intCast(id);
        heard_len += 1;
    }
}

const user32 = struct {
    extern "user32" fn RegisterHotKey(hwnd: ?*anyopaque, id: i32, mods: u32, vk: u32) callconv(.winapi) i32;
    extern "user32" fn UnregisterHotKey(hwnd: ?*anyopaque, id: i32) callconv(.winapi) i32;
};

/// A press of a bound shortcut, as `GlobalShortcuts.Pressed` (its id in a fixed buffer). Its own, so this file
/// doesn't bring the portal's (and its Linux tests) to Windows.
pub const Pressed = struct {
    buf: [max_id]u8 = undefined,
    len: u8 = 0,

    pub fn id(p: *const Pressed) []const u8 {
        return p.buf[0..p.len];
    }
};
/// A shortcut to bind, as `GlobalShortcuts.Shortcut` (what `Ui` hands either).
pub const Shortcut = struct { id: []const u8, description: []const u8, trigger: []const u8, key: ?keys.Key = null, mods: keys.Mods = .{} };
/// As the portal's: the most bound, the longest id, the most presses kept.
const max_shortcuts = 64;
const max_id = 64;
const max_events = 32;

/// The shortcuts bound system wide, on the frame's thread's queue: `set` again only when the list changed.
pub const Hotkeys = struct {
    gpa: std.mem.Allocator,
    /// Each bound one's id, by place: hotkey id i + 1.
    names: std.ArrayList([]u8) = .empty,
    bound: std.ArrayList(bool) = .empty,
    hash: u64 = 0,
    has_list: bool = false,
    /// Presses heard, for the next frame (`Frame.global_shortcuts`).
    activated: std.ArrayList(Pressed) = .empty,
    /// Nothing for Windows to ask again: never set.
    news: bool = false,

    pub fn deinit(h: *Hotkeys) void {
        h.unbind();
        h.activated.deinit(h.gpa);
        h.names.deinit(h.gpa);
        h.bound.deinit(h.gpa);
    }

    pub fn clearActivated(h: *Hotkeys) void {
        h.activated.clearRetainingCapacity();
    }

    fn unbind(h: *Hotkeys) void {
        for (h.names.items, h.bound.items, 0..) |name, b, i| {
            if (b and windows) _ = user32.UnregisterHotKey(null, @intCast(i + 1));
            h.gpa.free(name);
        }
        h.names.clearRetainingCapacity();
        h.bound.clearRetainingCapacity();
    }

    /// Binds `list` in place of what was bound; the same list as last time does nothing. A shortcut another app
    /// holds is logged and left out, the rest bound.
    pub fn set(h: *Hotkeys, list: []const Shortcut) error{OutOfMemory}!void {
        var hasher: std.hash.Wyhash = .init(0);
        for (list) |s| {
            hasher.update(s.id);
            hasher.update(std.mem.asBytes(&s.key));
            hasher.update(std.mem.asBytes(&s.mods));
        }
        const hash = hasher.final();
        if (h.has_list and hash == h.hash) return;
        const n = @min(list.len, max_shortcuts);
        try h.names.ensureTotalCapacity(h.gpa, n);
        try h.bound.ensureTotalCapacity(h.gpa, n);
        h.unbind();
        h.hash = hash;
        h.has_list = true;
        for (list[0..n], 0..) |s, i| {
            const name = h.gpa.dupe(u8, s.id) catch {
                h.has_list = false; // asked again by the next frame
                return error.OutOfMemory;
            };
            h.names.appendAssumeCapacity(name);
            // Review of #1078: an id a press can't carry is left unbound, as the portal's.
            if (s.id.len > max_id) {
                h.bound.appendAssumeCapacity(false);
                continue;
            }
            const key = s.key orelse {
                h.bound.appendAssumeCapacity(false);
                continue;
            };
            const hk = hotkeyOf(key, s.mods) orelse {
                h.bound.appendAssumeCapacity(false);
                continue;
            };
            const ok = !windows or user32.RegisterHotKey(null, @intCast(i + 1), hk.mods, hk.vk) != 0;
            if (!ok) log.info("global shortcut {s} ({s}) is another app's: not bound", .{ s.id, s.trigger });
            h.bound.appendAssumeCapacity(ok and windows);
        }
    }

    /// Moves the presses the pump heard into `activated`; true when there were any.
    pub fn take(h: *Hotkeys) error{OutOfMemory}!bool {
        defer heard_len = 0;
        if (heard_len == 0) return false;
        try h.activated.ensureUnusedCapacity(h.gpa, heard_len);
        var any = false;
        for (heard[0..heard_len]) |id| {
            if (id == 0 or id > h.names.items.len or !h.bound.items[id - 1]) continue;
            if (h.activated.items.len >= max_events) break;
            const name = h.names.items[id - 1];
            if (name.len > max_id) continue;
            var p: Pressed = .{ .len = @intCast(name.len) };
            @memcpy(p.buf[0..name.len], name);
            h.activated.appendAssumeCapacity(p);
            any = true;
        }
        return any;
    }
};

test "#1062: hotkeys heard become presses of the bound shortcuts by id; unknown, unbound and the same list again nothing" {
    const gpa = std.testing.allocator;
    var h: Hotkeys = .{ .gpa = gpa };
    defer h.deinit();
    const list = [_]Shortcut{
        .{ .id = "record", .description = "Record", .trigger = "", .key = .r, .mods = .{ .ctrl = true, .alt = true } },
        .{ .id = "none", .description = "", .trigger = "" },
    };
    try h.set(&list);
    try std.testing.expectEqual(2, h.names.items.len);
    h.bound.items[0] = true; // as RegisterHotKey would have (a session with no desktop refuses it)
    hear(1);
    hear(2);
    hear(9);
    try std.testing.expect(try h.take());
    try std.testing.expectEqual(1, h.activated.items.len);
    try std.testing.expectEqualStrings("record", h.activated.items[0].id());
    try std.testing.expectEqual(0, heard_len);
    try std.testing.expect(!try h.take());
    const kept = h.names.items[0].ptr;
    try h.set(&list);
    try std.testing.expectEqual(kept, h.names.items[0].ptr);
}
