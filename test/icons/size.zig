// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! An app naming some icons of a generated set (`names`, comma
//! separated), for check_size.zig: its binary should hold those icons'
//! data and nothing of the rest.

const std = @import("std");
const icons = @import("icons");
const names = @import("names").names;

pub fn main() void {
    comptime var it = std.mem.splitScalar(u8, names, ',');
    // As a drawing app would: the icon's data read at run time, so it's
    // in the binary (not folded away at compile time).
    inline while (comptime it.next()) |n| std.mem.doNotOptimizeAway(&@field(icons, n));
}
