// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Keeping std's hash maps fast when entries come and go every frame
//! (widget state in core/store.zig, shaped runs in text/run.zig).
//!
//! std.HashMapUnmanaged uses open addressing: a removed entry leaves a
//! tombstone, so lookups for later keys keep probing past it. Inserts
//! reuse only some tombstones, and nothing else clears them: under steady
//! churn the table ends up with no free slot at all, and every lookup
//! for a key that isn't there (each new widget) probes the whole table.

const std = @import("std");

/// Rebuilds `map` without its tombstones once more entries were removed
/// since the last rebuild than are left. A removal leaves a tombstone, and
/// inserts reuse only some of them: under churn (widgets that come and
/// go) the table fills with tombstones until no slot is free, and then a
/// lookup for a key that isn't there, every new widget's, probes the
/// whole table. Rebuilding costs one pass over the live entries, paid
/// for by the removals since the last one. Out of memory, the map stays
/// as it is: correct, only slower.
pub fn compact(map: anytype, gpa: std.mem.Allocator, removed: *usize) void {
    if (removed.* <= map.count()) return;
    const fresh = map.clone(gpa) catch return;
    map.deinit(gpa);
    map.* = fresh;
    removed.* = 0;
}

/// Slots of `map` never used since it was built (test-only: reads the
/// map's metadata). A lookup for a key that isn't there probes until it
/// meets one: with none left, it probes the whole table.
pub fn freeSlots(map: anytype) usize {
    const meta = map.metadata orelse return 0;
    var n: usize = 0;
    for (meta[0..map.capacity()]) |m| n += @intFromBool(m.isFree());
    return n;
}
