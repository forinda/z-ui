// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Widget state that outlives a frame: a scroll offset, whether a section
//! is open, text being edited. Each widget ID owns at most one value, of
//! any plain type, created from the type's defaults the first time it is
//! asked for. State of widgets that weren't built in a frame is dropped
//! when the next frame begins, so a widget that goes away takes its state
//! with it.

const std = @import("std");
const Id = @import("id.zig").Id;
const compact = @import("../hash_map.zig").compact;

/// Per-widget state, keyed by ID.
pub const Store = struct {
    gpa: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(Id, Entry) = .empty,
    /// Frames begun so far; entries remember the last one that used them.
    frame: u64 = 0,
    /// Entries removed since the table was last rebuilt (`compact`).
    removed: usize = 0,

    const Entry = struct {
        /// `typeId` of the value, to catch an ID reused with another type.
        type_id: *const anyopaque,
        bytes: []align(max_align) u8,
        used: u64,
    };

    /// Largest alignment a state type may have.
    pub const max_align = 16;

    /// What getting state fails with.
    pub const Error = error{
        OutOfMemory,
        /// The ID already holds a value of another type.
        StateTypeMismatch,
    };

    /// An empty store.
    pub fn init(gpa: std.mem.Allocator) Store {
        return .{ .gpa = gpa };
    }

    /// Frees every widget's state.
    pub fn deinit(s: *Store) void {
        var it = s.entries.valueIterator();
        while (it.next()) |e| s.gpa.free(e.bytes);
        s.entries.deinit(s.gpa);
    }

    /// The state of type `T` for `id`, created on first use as `T{}` (its
    /// defaults) for a struct, zero for anything else. The pointer is
    /// valid until the next `beginFrame`. `T` must be plain data: nothing
    /// is freed but its own bytes.
    pub fn get(s: *Store, comptime T: type, id: Id) Error!*T {
        comptime std.debug.assert(@alignOf(T) <= max_align);
        const slot = try s.entries.getOrPut(s.gpa, id);
        if (slot.found_existing) {
            const e = slot.value_ptr;
            if (e.type_id != typeId(T) or e.bytes.len != @sizeOf(T)) return error.StateTypeMismatch;
        } else {
            errdefer s.entries.removeByPtr(slot.key_ptr);
            const bytes = try s.gpa.alignedAlloc(u8, .fromByteUnits(max_align), @sizeOf(T));
            const value: *T = @ptrCast(bytes.ptr);
            value.* = switch (@typeInfo(T)) {
                .@"struct" => .{},
                else => std.mem.zeroes(T),
            };
            slot.value_ptr.* = .{ .type_id = typeId(T), .bytes = bytes, .used = 0 };
        }
        slot.value_ptr.used = s.frame;
        return @ptrCast(slot.value_ptr.bytes.ptr);
    }

    /// Starts a frame: drops the state no widget asked for during the
    /// last one.
    pub fn beginFrame(s: *Store) void {
        s.frame += 1;
        // Removing while iterating is fine: the map leaves a tombstone and
        // doesn't move entries until it grows.
        var it = s.entries.iterator();
        while (it.next()) |e| if (e.value_ptr.used + 1 < s.frame) {
            s.gpa.free(e.value_ptr.bytes);
            s.entries.removeByPtr(e.key_ptr);
            s.removed += 1;
        };
        compact(&s.entries, s.gpa, &s.removed);
    }
};

/// An address unique to `T` (names aren't: a type declared in a generic
/// function has one name for every instance).
fn typeId(comptime T: type) *const anyopaque {
    return &struct {
        const Of = T;
        var byte: u8 = 0;
    }.byte;
}

const testing = std.testing;
const Counter = struct { n: u32 = 7 };
const a: Id = @fromBackingInt(@intCast(1));
const b: Id = @fromBackingInt(@intCast(2));

test "state starts from the type's defaults and lasts across frames" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    s.beginFrame();
    const c = try s.get(Counter, a);
    try testing.expectEqual(7, c.n);
    c.n = 8;
    s.beginFrame();
    try testing.expectEqual(8, (try s.get(Counter, a)).n);
    try testing.expectEqual(7, (try s.get(Counter, b)).n);
}

test "state a frame didn't use is dropped" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    s.beginFrame();
    (try s.get(Counter, a)).n = 1;
    (try s.get(Counter, b)).n = 1;
    s.beginFrame();
    _ = try s.get(Counter, a); // b not built this frame
    s.beginFrame();
    try testing.expectEqual(1, (try s.get(Counter, a)).n);
    try testing.expectEqual(7, (try s.get(Counter, b)).n); // new again
    try testing.expectEqual(2, s.entries.count());
}

test "an id reused with another type is an error, not a reinterpretation" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    s.beginFrame();
    _ = try s.get(Counter, a);
    try testing.expectError(error.StateTypeMismatch, s.get(f64, a));
}

fn Generic(comptime T: type) type {
    const State = struct { v: T = 0 };
    return State; // same @typeName for every T
}

test "two types with the same name are still different types" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    s.beginFrame();
    _ = try s.get(Generic(u8), a);
    try testing.expectError(error.StateTypeMismatch, s.get(Generic(u64), a));
}

test "zero-size state works" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    s.beginFrame();
    _ = try s.get(struct {}, a);
}

test "out of memory leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var s: Store = .init(gpa);
            defer s.deinit();
            s.beginFrame();
            _ = try s.get(Counter, a);
            _ = try s.get(Counter, b);
        }
    }.run, .{});
}

test "widgets coming and going don't fill the table with tombstones" {
    var s: Store = .init(testing.allocator);
    defer s.deinit();
    // A scrolling list with keyed rows: 50 new ids a frame, each built
    // for one frame.
    var next: u64 = 1;
    for (0..1000) |_| {
        s.beginFrame();
        for (0..50) |_| {
            _ = try s.get(Counter, @fromBackingInt(next));
            next += 1;
        }
        // Removed entries leave tombstones; with no free slot left, every
        // new id's lookup would probe the whole table.
        try testing.expect(@import("../hash_map.zig").freeSlots(s.entries) > 0);
    }
    try testing.expect(s.entries.count() <= 100);
}
