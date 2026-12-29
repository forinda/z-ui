// SPDX-License-Identifier: MIT

//! A file's or folder's access on Windows given to the current user alone
//! (#467, #1054): a protected DACL (not inherited from its folder) with
//! one ACE granting the user's SID everything. The debug server's socket
//! file takes it; so do the folders `zui.paths.create` makes, theirs
//! inherited by what's made inside them. Referenced only on Windows.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/secauthz/creating-a-dacl
//! https://learn.microsoft.com/en-us/windows/win32/api/aclapi/nf-aclapi-setnamedsecurityinfow

const std = @import("std");

const HANDLE = *anyopaque;

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) c_int;
extern "advapi32" fn GetTokenInformation(token: HANDLE, class: u32, info: *anyopaque, len: u32, ret: *u32) callconv(.winapi) c_int;
extern "advapi32" fn GetLengthSid(sid: *anyopaque) callconv(.winapi) u32;
extern "advapi32" fn InitializeAcl(acl: *anyopaque, len: u32, revision: u32) callconv(.winapi) c_int;
extern "advapi32" fn AddAccessAllowedAceEx(acl: *anyopaque, revision: u32, flags: u32, mask: u32, sid: *anyopaque) callconv(.winapi) c_int;
extern "advapi32" fn SetNamedSecurityInfoW(name: [*:0]u16, kind: u32, info: u32, owner: ?*anyopaque, group: ?*anyopaque, dacl: ?*anyopaque, sacl: ?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn GetNamedSecurityInfoW(name: [*:0]const u16, kind: u32, info: u32, owner: ?*?*anyopaque, group: ?*?*anyopaque, dacl: ?*?*Acl, sacl: ?*?*anyopaque, sd: *?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn GetSecurityDescriptorControl(sd: *anyopaque, control: *u16, revision: *u32) callconv(.winapi) c_int;

const TOKEN_QUERY = 0x0008;
const TokenUser = 1;
const ACL_REVISION = 2;
/// Every right on a file or folder, spelled out: a generic right with
/// inheritance would be split into two ACEs.
const FILE_ALL_ACCESS = 0x001F01FF;
const SE_FILE_OBJECT = 1;
const DACL_SECURITY_INFORMATION = 0x00000004;
const PROTECTED_DACL_SECURITY_INFORMATION = 0x80000000;
const OBJECT_INHERIT_ACE = 0x1;
const CONTAINER_INHERIT_ACE = 0x2;
const SE_DACL_PROTECTED = 0x1000;

/// An ACL's header (winnt.h's `ACL`).
const Acl = extern struct { revision: u8, sbz1: u8, size: u16, count: u16, sbz2: u16 };

/// How the user's ACE is set.
pub const Options = struct {
    /// A folder: the ACE inherited by files and folders made inside it.
    inherit: bool = false,
};

/// Sets `path`'s DACL to the current user alone, not inherited from its
/// folder. Any step failing: `AccessDenied` (the caller then gives up on
/// what it was making, rather than leave it open to others).
pub fn ownerOnly(path: [*:0]const u16, opts: Options) error{AccessDenied}!void {
    var token: HANDLE = undefined;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return error.AccessDenied;
    defer _ = CloseHandle(token);
    // TOKEN_USER: the SID's pointer and attributes, then the SID.
    var user: [256]u8 align(8) = undefined;
    var len: u32 = 0;
    if (GetTokenInformation(token, TokenUser, &user, user.len, &len) == 0) return error.AccessDenied;
    const sid: *anyopaque = @as(*const *anyopaque, @ptrCast(&user)).*;
    var acl: [256]u8 align(4) = undefined;
    const acl_len: u32 = 8 + 8 + GetLengthSid(sid); // ACL header, the ACE's header and mask, the SID
    if (acl_len > acl.len) return error.AccessDenied;
    if (InitializeAcl(&acl, acl_len, ACL_REVISION) == 0) return error.AccessDenied;
    const flags: u32 = if (opts.inherit) OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE else 0;
    if (AddAccessAllowedAceEx(&acl, ACL_REVISION, flags, FILE_ALL_ACCESS, sid) == 0) return error.AccessDenied;
    if (SetNamedSecurityInfoW(@constCast(path), SE_FILE_OBJECT, DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, null, null, &acl, null) != 0) return error.AccessDenied;
}

/// Test-only: `path`'s DACL as tests check it: protected (not inherited)
/// and how many ACEs; null when it can't be read.
pub fn describe(path: [*:0]const u16) ?struct { protected: bool, aces: u16 } {
    var dacl: ?*Acl = null;
    var sd: ?*anyopaque = null;
    if (GetNamedSecurityInfoW(path, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION, null, null, &dacl, null, &sd) != 0) return null;
    defer _ = LocalFree(sd);
    var control: u16 = 0;
    var revision: u32 = 0;
    if (GetSecurityDescriptorControl(sd orelse return null, &control, &revision) == 0) return null;
    return .{ .protected = control & SE_DACL_PROTECTED != 0, .aces = if (dacl) |d| d.count else 0 };
}

/// `path` (WTF-8) as a NUL-ended UTF-16 path in `buf`; null when it doesn't fit.
pub fn wide(buf: []u16, path: []const u8) ?[*:0]const u16 {
    if (buf.len == 0) return null;
    // std's conversion doesn't check room: the length first.
    const need = std.unicode.calcWtf16LeLen(path) catch return null;
    if (need > buf.len - 1) return null;
    const n = std.unicode.wtf8ToWtf16Le(buf[0 .. buf.len - 1], path) catch return null;
    buf[n] = 0;
    return buf[0..n :0];
}

test "#1054 review: a path longer than the buffer is null, never written past it" {
    var buf: [8]u16 = undefined;
    try std.testing.expect(wide(&buf, "C:\\abcd") != null); // 7 units and the NUL
    try std.testing.expectEqual(null, wide(&buf, "C:\\abcde"));
    try std.testing.expect(wide(&buf, "C:\\\u{1F600}\u{1F600}") != null); // 3 + 2 × 2 units: fits at 7
    try std.testing.expectEqual(null, wide(&buf, "C:\\\u{1F600}\u{1F600}x"));
    try std.testing.expectEqual(null, wide(buf[0..0], ""));
}
