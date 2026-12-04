// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Crash flags per language (#259): a grammar is C code run over files
//! from anywhere, and a bug in it takes swala down with it. So before
//! a parse swala leaves a file, `crashed-<language>`, in its state
//! directory, and removes it after. If swala dies mid-parse the file
//! stays, and the next start sees it: that language is parsed no more
//! (the small lexer colors it instead) until the file is deleted.
//!
//! Parses of one language can overlap (the worker's, and an embedded
//! block's on the UI thread), so the file comes with the first and goes
//! with the last.

const std = @import("std");
const Io = std.Io;

const log = std.log.scoped(.syntax);

pub const Flags = struct {
    io: Io,
    /// The state directory; null: no flags, nothing is remembered.
    dir: ?Io.Dir,
    /// `dir`'s path, for messages.
    path: []const u8 = "",
    mutex: Io.Mutex = .init,
    /// Parses running, per language.
    running: [max_languages]Entry = @splat(.{}),

    const max_languages = 16;
    const Entry = struct { name: []const u8 = "", count: u32 = 0 };

    pub fn init(io: Io, dir: ?Io.Dir) Flags {
        return .{ .io = io, .dir = dir };
    }

    /// Whether `language` was being parsed when swala last stopped.
    pub fn crashed(f: *Flags, language: []const u8) bool {
        const dir = f.dir orelse return false;
        var buf: [64]u8 = undefined;
        dir.access(f.io, fileName(&buf, language) orelse return false, .{}) catch return false;
        return true;
    }

    /// Before a parse of `language`.
    pub fn enter(f: *Flags, language: []const u8) void {
        const dir = f.dir orelse return;
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        const e = f.entry(language) orelse return;
        e.count += 1;
        if (e.count > 1) return;
        var buf: [64]u8 = undefined;
        const name = fileName(&buf, language) orelse return;
        dir.writeFile(f.io, .{ .sub_path = name, .data = "" }) catch |err|
            log.warn("crash flag {s}: {t}", .{ name, err });
    }

    /// After a parse of `language`, however it ended.
    pub fn leave(f: *Flags, language: []const u8) void {
        const dir = f.dir orelse return;
        f.mutex.lockUncancelable(f.io);
        defer f.mutex.unlock(f.io);
        const e = f.entry(language) orelse return;
        if (e.count == 0) return;
        e.count -= 1;
        if (e.count > 0) return;
        var buf: [64]u8 = undefined;
        const name = fileName(&buf, language) orelse return;
        dir.deleteFile(f.io, name) catch |err|
            log.warn("crash flag {s}: {t}", .{ name, err });
    }

    /// `language`'s count, made on first use; null past `max_languages`.
    fn entry(f: *Flags, language: []const u8) ?*Entry {
        for (&f.running) |*e| if (std.mem.eql(u8, e.name, language)) return e;
        for (&f.running) |*e| if (e.name.len == 0) {
            e.name = language;
            return e;
        };
        return null;
    }
};

/// Where flags are kept: `$XDG_STATE_HOME/swala`, else
/// `$HOME/.local/state/swala`; null without either. Spec:
/// https://specifications.freedesktop.org/basedir-spec/latest/
pub fn stateDir(buf: []u8, xdg_state_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_state_home) |x| if (std.fs.path.isAbsolute(x))
        return std.fmt.bufPrint(buf, "{s}/swala", .{x}) catch null;
    const h = home orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/swala", .{h}) catch null;
}

/// `crashed-<language>`; null for a name too long.
fn fileName(buf: []u8, language: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "crashed-{s}", .{language}) catch null;
}

const testing = std.testing;

fn exists(dir: Io.Dir, name: []const u8) bool {
    dir.access(testing.io, name, .{}) catch return false;
    return true;
}

test "a flag is there while a language is parsed, and stays if swala dies then" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var f: Flags = .init(testing.io, tmp.dir);
    try testing.expect(!f.crashed("zig"));
    f.enter("zig");
    try testing.expect(exists(tmp.dir, "crashed-zig"));
    // Overlapping parses: the flag goes with the last.
    f.enter("zig");
    f.leave("zig");
    try testing.expect(exists(tmp.dir, "crashed-zig"));
    f.enter("json");
    f.leave("zig");
    try testing.expect(!exists(tmp.dir, "crashed-zig"));
    try testing.expect(exists(tmp.dir, "crashed-json"));
    // swala "dies" mid-parse of json: the next start sees it.
    var next: Flags = .init(testing.io, tmp.dir);
    try testing.expect(next.crashed("json"));
    try testing.expect(!next.crashed("zig"));
}

test "without a state directory, flags do nothing" {
    var f: Flags = .init(testing.io, null);
    f.enter("zig");
    f.leave("zig");
    try testing.expect(!f.crashed("zig"));
}

test "flags live in the state directory: $XDG_STATE_HOME, else ~/.local/state" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings("/s/swala", stateDir(&buf, "/s", "/home/u").?);
    try testing.expectEqualStrings("/home/u/.local/state/swala", stateDir(&buf, null, "/home/u").?);
    try testing.expectEqualStrings("/home/u/.local/state/swala", stateDir(&buf, "rel", "/home/u").?);
    try testing.expectEqual(null, stateDir(&buf, null, null));
}
