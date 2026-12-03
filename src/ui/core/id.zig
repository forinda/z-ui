// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Stable widget IDs. An immediate-mode UI rebuilds every widget each
//! frame, so a widget is recognised from one frame to the next by an ID
//! made from where it is created in the source (`@src()`), a key the app
//! chooses (an index in a loop, a record's id), and the scope it is
//! created in (its parent's ID). The same call with the same key in the
//! same scope gets the same ID every frame.
//!
//! Two widgets with the same ID share state, so `@src()` must name where
//! each widget is created: a reusable widget function takes `comptime
//! src: std.builtin.SourceLocation` from its caller (one `@src()` inside
//! it would give every instance one ID), and widgets created in a loop
//! pass the loop index or a record's id as the key.

const std = @import("std");

/// A widget ID. 0 is never produced (it means "none").
pub const Id = enum(u64) {
    none = 0,
    _,

    /// The ID of the widget created at `src` with `key`, inside `scope`.
    pub fn of(scope: Id, comptime src: std.builtin.SourceLocation, key: u64) Id {
        const site = comptime std.hash.Wyhash.hash(0, std.fmt.comptimePrint("{s}:{s}:{d}:{d}", .{ src.module, src.file, src.line, src.column }));
        var h: std.hash.Wyhash = .init(@backingInt(scope));
        h.update(std.mem.asBytes(&site));
        h.update(std.mem.asBytes(&key));
        const v = h.final();
        return @fromBackingInt(@intCast(if (v == 0) 1 else v));
    }
};

const testing = std.testing;

fn here(scope: Id, key: u64) Id {
    return .of(scope, @src(), key);
}

test "the same place, key and scope give the same id" {
    try testing.expectEqual(here(.none, 1), here(.none, 1));
    try testing.expect(here(.none, 1) != .none);
}

test "a different key, place or scope gives a different id" {
    const a = here(.none, 1);
    try testing.expect(a != here(.none, 2));
    try testing.expect(a != Id.of(.none, @src(), 1));
    try testing.expect(Id.of(.none, @src(), 1) != Id.of(.none, @src(), 1)); // one line, two columns
    try testing.expect(a != here(a, 1));
    // Keys and scopes don't cancel out.
    try testing.expect(here(here(.none, 1), 2) != here(here(.none, 2), 1));
}
