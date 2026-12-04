// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The Pike VM: runs a program (compile.zig) over a haystack one code
//! point at a time, every possible thread at once. A thread is a program
//! counter and its capture slots; threads at one instruction are merged
//! (the first, highest-priority one wins), so a step costs at most the
//! program's size, and a search is linear in the input: no pattern makes
//! it backtrack.
//!
//! Threads are kept in priority order, so the match found is the one a
//! backtracking engine would find first (leftmost, then by the pattern's
//! preferences). Once a thread matches, the threads after it are dropped;
//! those before it may still match longer and win.
//!
//! Epsilon moves (jumps, splits, saves, assertions) are followed with an
//! explicit stack, never recursion: patterns come from users.
//!
//! Spec: https://swtch.com/~rsc/regexp/regexp2.html

const std = @import("std");
const compile = @import("compile.zig");
const class = @import("class.zig");
const syntax = @import("syntax.zig");
const input = @import("input.zig");
const Program = compile.Program;
const Unit = input.Unit;

/// The threads at one position: a sparse set of program counters, in
/// the order added, and each one's capture slots.
const Threads = struct {
    dense: []u32,
    sparse: []u32,
    n: u32 = 0,
    slots: []?usize,
    width: usize,

    fn init(gpa: std.mem.Allocator, insts: usize, width: usize) error{OutOfMemory}!Threads {
        const dense = try gpa.alloc(u32, insts);
        errdefer gpa.free(dense);
        const sparse = try gpa.alloc(u32, insts);
        errdefer gpa.free(sparse);
        return .{ .dense = dense, .sparse = sparse, .slots = try gpa.alloc(?usize, insts * width), .width = width };
    }

    fn deinit(t: *Threads, gpa: std.mem.Allocator) void {
        gpa.free(t.dense);
        gpa.free(t.sparse);
        gpa.free(t.slots);
    }

    fn contains(t: *const Threads, pc: u32) bool {
        const i = t.sparse[pc];
        return i < t.n and t.dense[i] == pc;
    }

    fn insert(t: *Threads, pc: u32) void {
        t.sparse[pc] = t.n;
        t.dense[t.n] = pc;
        t.n += 1;
    }

    fn slotsOf(t: *Threads, pc: u32) []?usize {
        return t.slots[pc * t.width ..][0..t.width];
    }
};

const Frame = union(enum) {
    explore: u32,
    restore: struct { slot: u32, old: ?usize },
};

/// A VM for one program, its memory kept from search to search.
pub const Vm = struct {
    gpa: std.mem.Allocator,
    prog: *const Program,
    clist: Threads,
    nlist: Threads,
    stack: std.ArrayList(Frame) = .empty,
    /// Raised, `exec` gives up (no match); checked every `stop_every` steps.
    stop: ?*const std.atomic.Value(bool) = null,
    /// The slots of the thread being followed.
    scratch: []?usize,
    /// Epsilon moves and steps taken, all told: tests check a search is
    /// linear with it.
    steps: usize = 0,
    /// Capture slots copied, all told (tests check captures cost what
    /// they should).
    copied: usize = 0,

    /// `slots`: how many capture slots to keep (2: the whole match only;
    /// `prog.slots`: every group). Saves past them are skipped.
    pub fn init(gpa: std.mem.Allocator, prog: *const Program, slots: usize) error{OutOfMemory}!Vm {
        const width = @min(slots, prog.slots);
        var clist = try Threads.init(gpa, prog.insts.len, width);
        errdefer clist.deinit(gpa);
        var nlist = try Threads.init(gpa, prog.insts.len, width);
        errdefer nlist.deinit(gpa);
        return .{ .gpa = gpa, .prog = prog, .clist = clist, .nlist = nlist, .scratch = try gpa.alloc(?usize, width) };
    }

    /// Frees the thread lists and stack.
    pub fn deinit(vm: *Vm) void {
        vm.clist.deinit(vm.gpa);
        vm.nlist.deinit(vm.gpa);
        vm.stack.deinit(vm.gpa);
        vm.gpa.free(vm.scratch);
    }

    const stop_every = 4096;

    /// Whether the stop flag is up.
    pub fn stopped(vm: *const Vm) bool {
        const s = vm.stop orelse return false;
        return s.load(.monotonic);
    }

    /// Searches from `from` for the leftmost-first match; its slots go to
    /// `out` (`width` long). `pre`, if not null, has `find(cursor, pos)
    /// ?usize`: the next position at or after `pos` a match can start at,
    /// so the VM skips to it when no thread is running. `anchored`: the
    /// match must start at `from`.
    /// A raised stop flag ends it with no match.
    pub fn exec(vm: *Vm, cursor: anytype, from: usize, out: []?usize, pre: anytype, anchored: bool) error{OutOfMemory}!bool {
        var clist = &vm.clist;
        var nlist = &vm.nlist;
        clist.n = 0;
        // A search cut short (out of memory) may have left frames.
        vm.stack.clearRetainingCapacity();
        var matched = false;
        var pos = from;
        var prev = cursor.unitBefore(pos);
        var unit = cursor.unitAt(pos);
        var until_check: u32 = stop_every;
        while (true) {
            until_check -= 1;
            if (until_check == 0) {
                if (vm.stopped()) return false;
                until_check = stop_every;
            }
            if (!matched and !anchored and clist.n == 0) {
                if (@TypeOf(pre) != @TypeOf(null)) if (pre) |p| {
                    const at = p.find(cursor, pos) orelse break;
                    if (at != pos) {
                        pos = at;
                        prev = cursor.unitBefore(pos);
                        unit = cursor.unitAt(pos);
                    }
                };
            }
            if (!matched and (!anchored or pos == from)) {
                @memset(vm.scratch, null);
                try vm.add(clist, 0, pos, cursor, prev, unit);
            }
            if (clist.n == 0) break;
            nlist.n = 0;
            const npos = pos + unit.len;
            const next = if (unit.len > 0) cursor.unitAt(npos) else Unit.end;
            for (clist.dense[0..clist.n]) |pc| {
                const takes = switch (vm.prog.insts[pc]) {
                    .match => {
                        @memcpy(out, clist.slotsOf(pc));
                        matched = true;
                        break; // threads after this one have lower priority
                    },
                    .char => |c| unit.cp == c,
                    .class => |c| if (unit.cp) |cp| class.contains(vm.prog.classOf(c), cp) else false,
                    else => false, // epsilon moves: followed when added
                };
                if (takes) {
                    vm.copied += vm.scratch.len;
                    @memcpy(vm.scratch, clist.slotsOf(pc));
                    try vm.add(nlist, pc + 1, npos, cursor, unit, next);
                }
            }
            if (unit.len == 0) break; // the end: nothing more to read
            std.mem.swap(*Threads, &clist, &nlist);
            pos = npos;
            prev = unit;
            unit = next;
        }
        return matched;
    }

    /// Adds a thread at `pc` with slots `scratch`, following epsilon
    /// moves at `pos` (between `prev` and `next`).
    fn add(vm: *Vm, list: *Threads, pc0: u32, pos: usize, cursor: anytype, prev: Unit, next: Unit) error{OutOfMemory}!void {
        try vm.stack.append(vm.gpa, .{ .explore = pc0 });
        while (vm.stack.pop()) |frame| {
            vm.steps += 1;
            switch (frame) {
                .restore => |r| vm.scratch[r.slot] = r.old,
                .explore => |pc| {
                    if (list.contains(pc)) continue;
                    list.insert(pc);
                    switch (vm.prog.insts[pc]) {
                        .jmp => |t| try vm.stack.append(vm.gpa, .{ .explore = t }),
                        .split => |s| {
                            try vm.stack.append(vm.gpa, .{ .explore = s.y });
                            try vm.stack.append(vm.gpa, .{ .explore = s.x });
                        },
                        .save => |n| {
                            if (n < vm.scratch.len) {
                                try vm.stack.append(vm.gpa, .{ .restore = .{ .slot = n, .old = vm.scratch[n] } });
                                vm.scratch[n] = pos;
                            }
                            try vm.stack.append(vm.gpa, .{ .explore = pc + 1 });
                        },
                        .look => |l| if (holds(l, pos, cursor.len, prev, next)) try vm.stack.append(vm.gpa, .{ .explore = pc + 1 }),
                        .char, .class, .match => {
                            vm.copied += vm.scratch.len;
                            @memcpy(list.slotsOf(pc), vm.scratch);
                        },
                    }
                },
            }
        }
    }
};

/// Whether assertion `l` holds at `pos`, between `prev` and `next`.
pub fn holds(l: syntax.Look, pos: usize, len: usize, prev: Unit, next: Unit) bool {
    return switch (l) {
        .start_text => pos == 0,
        .end_text => pos == len,
        .start_line => pos == 0 or prev.cp == '\n',
        .end_line => pos == len or next.cp == '\n',
        .word => isWord(prev) != isWord(next),
        .not_word => isWord(prev) == isWord(next),
    };
}

fn isWord(u: Unit) bool {
    return if (u.cp) |cp| class.isWord(cp) else false;
}
