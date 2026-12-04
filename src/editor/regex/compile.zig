// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! A parsed pattern compiled to a program for the Pike VM (pike.zig):
//! Thompson's construction, with `save` instructions for captures.
//! Alternatives and repetitions become `split`s, whose first branch is
//! preferred: that order is what makes the leftmost match the one a
//! backtracking engine would find (greedy prefers more, lazy fewer).
//!
//! Counted repetition (`a{3,5}`) is spelled out: the program holds the
//! copies, so its size is bounded (`max_insts`) rather than the pattern's.
//!
//! Spec: https://swtch.com/~rsc/regexp/regexp2.html

const std = @import("std");
const syntax = @import("syntax.zig");
const class = @import("class.zig");
const Node = syntax.Node;

/// Instructions a program may have; bigger patterns are refused.
pub const max_insts = 100_000;

/// One instruction of a program.
pub const Inst = union(enum) {
    /// Consumes this code point.
    char: u21,
    /// Consumes a code point in `Program.ranges[start..][0..len]`.
    class: struct { start: u32, len: u32 },
    /// Goes on at both, `x` preferred.
    split: struct { x: u32, y: u32 },
    /// Goes on at this instruction.
    jmp: u32,
    /// Records the position in capture slot `n`.
    save: u32,
    look: syntax.Look,
    /// A match: the thread that gets here first wins.
    match,
};

/// A compiled pattern: instructions, starting at 0.
pub const Program = struct {
    insts: []const Inst,
    /// Every class's ranges, end to end.
    ranges: []const class.Range,
    /// Two per group, the whole match's first: start, end.
    slots: u32,
    /// Group names (index - 1), "" for none.
    names: []const []const u8,

    /// Frees what `compile` allocated.
    pub fn deinit(p: *Program, gpa: std.mem.Allocator) void {
        gpa.free(p.insts);
        gpa.free(p.ranges);
        for (p.names) |n| gpa.free(n);
        gpa.free(p.names);
    }

    /// The ranges of a `class` instruction.
    pub fn classOf(p: *const Program, c: anytype) []const class.Range {
        return p.ranges[c.start..][0..c.len];
    }
};

/// `TooBig`: the program would pass `max_insts` (or its classes, four
/// times that in ranges).
pub const Error = error{ TooBig, OutOfMemory };

/// Compiles `ast` into a program owned by `gpa`: the whole match is
/// group 0, `save 0 ... save 1 match`.
pub fn compile(gpa: std.mem.Allocator, ast: syntax.Ast) Error!Program {
    var c: Compiler = .{ .gpa = gpa };
    defer c.insts.deinit(gpa);
    defer c.ranges.deinit(gpa);
    try c.emit(.{ .save = 0 });
    try c.node(ast.node);
    try c.emit(.{ .save = 1 });
    try c.emit(.match);
    const names = try gpa.alloc([]const u8, ast.names.len);
    var made: usize = 0;
    errdefer {
        for (names[0..made]) |n| gpa.free(n);
        gpa.free(names);
    }
    for (ast.names, names) |n, *out| {
        out.* = try gpa.dupe(u8, n);
        made += 1;
    }
    const insts = try c.insts.toOwnedSlice(gpa);
    errdefer gpa.free(insts);
    return .{
        .insts = insts,
        .ranges = try c.ranges.toOwnedSlice(gpa),
        .slots = 2 * (ast.groups + 1),
        .names = names,
    };
}

const Compiler = struct {
    gpa: std.mem.Allocator,
    insts: std.ArrayList(Inst) = .empty,
    ranges: std.ArrayList(class.Range) = .empty,

    fn pc(c: *const Compiler) u32 {
        return @intCast(c.insts.items.len);
    }

    fn emit(c: *Compiler, i: Inst) Error!void {
        if (c.insts.items.len >= max_insts) return error.TooBig;
        try c.insts.append(c.gpa, i);
    }

    fn node(c: *Compiler, n: Node) Error!void {
        switch (n) {
            .empty => {},
            .char => |cp| try c.emit(.{ .char = cp }),
            .class => |rs| {
                if (c.ranges.items.len + rs.len > max_insts * 4) return error.TooBig;
                const start: u32 = @intCast(c.ranges.items.len);
                try c.ranges.appendSlice(c.gpa, rs);
                try c.emit(.{ .class = .{ .start = start, .len = @intCast(rs.len) } });
            },
            .look => |l| try c.emit(.{ .look = l }),
            .group => |g| {
                if (g.index) |i| try c.emit(.{ .save = 2 * i });
                try c.node(g.node.*);
                if (g.index) |i| try c.emit(.{ .save = 2 * i + 1 });
            },
            .concat => |items| for (items) |item| try c.node(item),
            .alt => |alts| {
                // split L1, next; L1: a; jmp end; next: split L2, ...
                var jumps: std.ArrayList(u32) = .empty;
                defer jumps.deinit(c.gpa);
                for (alts, 0..) |a, k| {
                    if (k + 1 < alts.len) {
                        const split = c.pc();
                        try c.emit(.{ .split = .{ .x = split + 1, .y = 0 } });
                        try c.node(a);
                        try jumps.append(c.gpa, c.pc());
                        try c.emit(.{ .jmp = 0 });
                        c.insts.items[split].split.y = c.pc();
                    } else try c.node(a);
                }
                for (jumps.items) |j| c.insts.items[j].jmp = c.pc();
            },
            .repeat => |r| try c.repeat(r.node.*, r.min, r.max, r.greedy),
        }
    }

    /// A split to `body` and past it, in the order `greedy` prefers.
    fn setSplit(c: *Compiler, at: u32, body: u32, out: u32, greedy: bool) void {
        c.insts.items[at] = .{ .split = if (greedy) .{ .x = body, .y = out } else .{ .x = out, .y = body } };
    }

    /// Whether `n` compiles to no instructions: it can only match the
    /// empty string, and has no groups or assertions. Looks no deeper
    /// than the first node that emits.
    fn emitsNothing(n: Node) bool {
        return switch (n) {
            .empty => true,
            .char, .class, .look, .alt => false, // an alternation splits
            .group => |g| g.index == null and emitsNothing(g.node.*),
            .concat => |items| for (items) |item| {
                if (!emitsNothing(item)) break false;
            } else true,
            .repeat => |r| r.max == 0 or emitsNothing(r.node.*),
        };
    }

    fn repeat(c: *Compiler, body: Node, min: u32, max: ?u32, greedy: bool) Error!void {
        // A body that emits nothing (`(?:)`) repeats to nothing. Not even
        // one copy is compiled: nested counts of it (`(?:(?:){2}){2}`...)
        // would otherwise compile it 2^depth times, emitting nothing for
        // `max_insts` to stop.
        if (emitsNothing(body) or max == 0) return;
        // The required copies: all but the last, which loops when
        // unbounded (`e+`: L: e; split L, out).
        for (0..min -| 1) |_| try c.node(body);
        if (max == null) {
            if (min > 0) {
                const top = c.pc();
                try c.node(body);
                const s = c.pc();
                try c.emit(.{ .jmp = 0 });
                c.setSplit(s, top, c.pc(), greedy);
            } else {
                // `e*` as `(e+)?`: split L, out; L: e; split L, out.
                // Not `L: split body, out; e; jmp L`: when `e` can match
                // nothing, an empty pass jumps back to L, already taken
                // at that position, so the thread dies and a worse branch
                // inside `e` beats leaving the loop (`(|a)*` on "a" would
                // match "a"; rust-lang/regex#779).
                const first = c.pc();
                try c.emit(.{ .jmp = 0 });
                const top = c.pc();
                try c.node(body);
                const again = c.pc();
                try c.emit(.{ .jmp = 0 });
                c.setSplit(first, top, c.pc(), greedy);
                c.setSplit(again, top, c.pc(), greedy);
            }
            return;
        }
        if (min > 0) try c.node(body);
        // The optional copies, each inside the one before: `e?` nested
        // (max - min) deep, so all skip to the same end.
        var splits: std.ArrayList(u32) = .empty;
        defer splits.deinit(c.gpa);
        for (min..max.?) |_| {
            try splits.append(c.gpa, c.pc());
            try c.emit(.{ .jmp = 0 });
            try c.node(body);
        }
        for (splits.items) |s| c.setSplit(s, s + 1, c.pc(), greedy);
    }
};

const testing = std.testing;

fn compiled(pattern: []const u8) !Program {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    return compile(testing.allocator, try syntax.parse(a.allocator(), pattern, null));
}

test "a pattern compiles to saves around its instructions, then match" {
    var p = try compiled("a(b)");
    defer p.deinit(testing.allocator);
    try testing.expectEqual(4, p.slots);
    const want = [_]Inst{ .{ .save = 0 }, .{ .char = 'a' }, .{ .save = 2 }, .{ .char = 'b' }, .{ .save = 3 }, .{ .save = 1 }, .match };
    try testing.expectEqualSlices(Inst, &want, p.insts);
}

test "a star is a split around a plus; lazy prefers out" {
    var p = try compiled("a*?");
    defer p.deinit(testing.allocator);
    try testing.expectEqual(Inst{ .split = .{ .x = 4, .y = 2 } }, p.insts[1]);
    try testing.expectEqual(Inst{ .char = 'a' }, p.insts[2]);
    try testing.expectEqual(Inst{ .split = .{ .x = 4, .y = 2 } }, p.insts[3]);
}

test "counted repetition is spelled out, and too many copies are refused" {
    var p = try compiled("a{2,3}");
    defer p.deinit(testing.allocator);
    var chars: usize = 0;
    for (p.insts) |i| chars += @intFromBool(i == .char);
    try testing.expectEqual(3, chars);
    try testing.expectError(error.TooBig, compiled("(a{1000}){1000}"));
}
