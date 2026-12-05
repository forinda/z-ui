// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! App ids: the name a window gives for the app it belongs to, which
//! desktops match against a `.desktop` file of that name to find the app's
//! name and icon (on Wayland, `xdg_toplevel.set_app_id`). Every backend
//! takes the same ids: reverse DNS names, as the Desktop Entry spec asks
//! of a `.desktop` file's name
//! (https://specifications.freedesktop.org/desktop-entry-spec/latest/file-naming.html).

const std = @import("std");

/// Longest id: the D-Bus limit on a well-known name, which the spec's
/// rules are.
pub const max_len = 255;

/// Whether `id` is a reverse DNS name the Desktop Entry spec allows: at
/// most `max_len` bytes, two or more elements split by `.`, each one or
/// more of `A-Z a-z 0-9 _ -`, none starting with a digit.
pub fn valid(id: []const u8) bool {
    if (id.len == 0 or id.len > max_len) return false;
    var elements: usize = 0;
    var it = std.mem.splitScalar(u8, id, '.');
    while (it.next()) |e| {
        if (e.len == 0 or std.ascii.isDigit(e[0])) return false;
        for (e) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
        elements += 1;
    }
    return elements >= 2;
}

const testing = std.testing;

test "reverse DNS names are app ids" {
    try testing.expect(valid("io.github.forinda.swala"));
    try testing.expect(valid("org.example.My_App-2"));
    try testing.expect(valid("a.b"));
    const longest: [max_len - 2]u8 = @splat('b');
    try testing.expect(valid("a." ++ longest));
}

test "anything else isn't" {
    for ([_][]const u8{
        "", "swala", "io..swala", ".io.swala", "io.swala.", "io.1swala", "io.swa la", "io.swala/x",
        "io.swäla",
    }) |id| try testing.expect(!valid(id));
    const long: [max_len]u8 = @splat('b');
    try testing.expect(!valid("a." ++ long));
}
