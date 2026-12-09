// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Test-only: builds OpenType layout tables (GSUB, GPOS, GDEF) in memory,
//! big-endian, child tables after their parents, so gsub.zig's and
//! gpos.zig's tests share one encoder. GSUB and GPOS have the same
//! header, script, feature and lookup lists and contexts; only the
//! lookup types differ.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/chapter2,
//! .../gdef

const std = @import("std");
const testing = std.testing;
const Font = @import("Font.zig");
const test_font = @import("test_font.zig");

/// Test helper: big-endian bytes; child tables appended after their
/// parent, offsets patched in.
pub const Bytes = struct {
    buf: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,

    pub fn u16s(b: *Bytes, vs: []const u16) !void {
        for (vs) |v| try b.buf.appendSlice(b.gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, v)));
    }
    pub fn u32s(b: *Bytes, vs: []const u32) !void {
        for (vs) |v| try b.buf.appendSlice(b.gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    }
    pub fn len(b: *const Bytes) usize {
        return b.buf.items.len;
    }
    /// Reserves a u16 offset field; returns where it is.
    pub fn offset(b: *Bytes) !usize {
        const at = b.len();
        try b.u16s(&.{0});
        return at;
    }
    /// Appends `child` and points the u16 field at `field` to it, counted
    /// from `base`.
    pub fn child(b: *Bytes, field: usize, base: usize, data: []const u8) !void {
        std.mem.writeInt(u16, b.buf.items[field..][0..2], @intCast(b.len() - base), .big);
        try b.buf.appendSlice(b.gpa, data);
    }
};

pub fn bytes(gpa: std.mem.Allocator) Bytes {
    return .{ .gpa = gpa };
}

/// Coverage format 1 (sorted glyphs).
pub fn coverage(gpa: std.mem.Allocator, glyphs: []const u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, @intCast(glyphs.len) });
    try b.u16s(glyphs);
    return b.buf.items;
}

/// Coverage format 2: one range of glyphs.
pub fn coverageRange(gpa: std.mem.Allocator, first: u16, last: u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 2, 1, first, last, 0 });
    return b.buf.items;
}

/// Class definition format 2 from (first, last, class) ranges.
pub fn classDef(gpa: std.mem.Allocator, ranges: []const [3]u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 2, @intCast(ranges.len) });
    for (ranges) |r| try b.u16s(&r);
    return b.buf.items;
}

/// A SequenceLookupRecord: apply lookup `lookup` at input position `at`.
pub const Rec = struct { at: u16, lookup: u16 };

/// ChainContextSubst format 3: a coverage per position.
pub fn chain3(gpa: std.mem.Allocator, back: []const []const u16, input: []const []const u16, ahead: []const []const u16, recs: []const Rec) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{3});
    var fields: [24]usize = undefined;
    var n: usize = 0;
    var covs: [24][]const u16 = undefined;
    for ([_][]const []const u16{ back, input, ahead }) |part| {
        try b.u16s(&.{@intCast(part.len)});
        for (part) |c| {
            fields[n] = try b.offset();
            covs[n] = c;
            n += 1;
        }
    }
    try b.u16s(&.{@intCast(recs.len)});
    for (recs) |r| try b.u16s(&.{ r.at, r.lookup });
    for (0..n) |i| try b.child(fields[i], 0, try coverage(gpa, covs[i]));
    return b.buf.items;
}

/// ContextSubst format 3 (no backtrack or lookahead).
pub fn context3(gpa: std.mem.Allocator, input: []const []const u16, recs: []const Rec) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 3, @intCast(input.len), @intCast(recs.len) });
    var fields: [8]usize = undefined;
    for (input, 0..) |_, i| fields[i] = try b.offset();
    for (recs) |r| try b.u16s(&.{ r.at, r.lookup });
    for (input, 0..) |c, i| try b.child(fields[i], 0, try coverage(gpa, c));
    return b.buf.items;
}

/// A chained context rule: backtrack, input (after the first glyph or
/// class) and lookahead, and the lookups to apply.
pub const ChainRule = struct { back: []const u16, input: []const u16, ahead: []const u16, recs: []const Rec };

/// ChainContextSubst format 1 (glyph sequences) or 2 (class sequences,
/// with one class definition used for all three parts): rule sets per
/// first glyph (format 1, in coverage order) or per first class (format 2).
pub fn chainRules(gpa: std.mem.Allocator, format: u16, cov: []const u8, classes: ?[]const u8, sets: []const []const ChainRule) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{format});
    const cf = try b.offset();
    var class_fields: [3]usize = undefined;
    if (format == 2) for (&class_fields) |*f| {
        f.* = try b.offset();
    };
    try b.u16s(&.{@intCast(sets.len)});
    var fields: [8]usize = undefined;
    for (sets, 0..) |_, i| fields[i] = try b.offset();
    try b.child(cf, 0, cov);
    if (format == 2) {
        // All three class fields point at the same class definition.
        std.mem.writeInt(u16, b.buf.items[class_fields[0]..][0..2], @intCast(b.len()), .big);
        std.mem.writeInt(u16, b.buf.items[class_fields[1]..][0..2], @intCast(b.len()), .big);
        try b.child(class_fields[2], 0, classes.?);
    }
    for (sets, 0..) |set, i| {
        if (set.len == 0) continue; // a null offset: no rules
        var s = bytes(gpa);
        try s.u16s(&.{@intCast(set.len)});
        var rf: [8]usize = undefined;
        for (set, 0..) |_, j| rf[j] = try s.offset();
        for (set, 0..) |r, j| {
            var q = bytes(gpa);
            try q.u16s(&.{@intCast(r.back.len)});
            try q.u16s(r.back);
            try q.u16s(&.{@intCast(r.input.len + 1)});
            try q.u16s(r.input);
            try q.u16s(&.{@intCast(r.ahead.len)});
            try q.u16s(r.ahead);
            try q.u16s(&.{@intCast(r.recs.len)});
            for (r.recs) |rec| try q.u16s(&.{ rec.at, rec.lookup });
            try s.child(rf[j], 0, q.buf.items);
        }
        try b.child(fields[i], 0, s.buf.items);
    }
    return b.buf.items;
}

/// An Extension subtable (GSUB lookup type 7, GPOS 9) wrapping a
/// subtable of `kind`.
pub fn extension(gpa: std.mem.Allocator, kind: u16, subtable: []const u8) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, kind });
    try b.u32s(&.{8});
    try b.buf.appendSlice(gpa, subtable);
    return b.buf.items;
}

/// A lookup: its type, flag, subtables, and its mark filtering set
/// (written when the flag has UseMarkFilteringSet, 0x10).
pub const Lookup = struct { kind: u16, flag: u16 = 0, subtables: []const []const u8, set: u16 = 0 };
/// A feature: its tag and the lookups it names.
pub const Feature = struct { tag: *const [4]u8, lookups: []const u16 };

/// A GSUB or GPOS table: one script (`script`, default LangSys using every
/// feature), the features, the lookups.
pub fn layoutTable(gpa: std.mem.Allocator, script: *const [4]u8, features: []const Feature, lookups: []const Lookup) ![]const u8 {
    var all: [16]u16 = undefined;
    for (0..features.len) |i| all[i] = @intCast(i);
    return layoutScripts(gpa, &.{.{ .tag = script, .features = all[0..features.len] }}, features, lookups);
}

/// A script and the features its default LangSys lists (by index), and
/// its required feature.
pub const Script = struct { tag: *const [4]u8, features: []const u16, required: u16 = 0xffff };

/// A GSUB or GPOS table with several scripts.
pub fn layoutScripts(gpa: std.mem.Allocator, scripts: []const Script, features: []const Feature, lookups: []const Lookup) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, 0 });
    const sl = try b.offset();
    const fl = try b.offset();
    const ll = try b.offset();
    // ScriptList → Script → default LangSys.
    {
        var s = bytes(gpa);
        try s.u16s(&.{@intCast(scripts.len)});
        var fields: [8]usize = undefined;
        for (scripts, 0..) |sp, i| {
            try s.buf.appendSlice(gpa, sp.tag);
            fields[i] = try s.offset();
        }
        for (scripts, 0..) |sp, i| {
            var sc = bytes(gpa);
            const lso = try sc.offset();
            try sc.u16s(&.{0}); // no other language systems
            var ls = bytes(gpa);
            try ls.u16s(&.{ 0, sp.required, @intCast(sp.features.len) });
            try ls.u16s(sp.features);
            try sc.child(lso, 0, ls.buf.items);
            try s.child(fields[i], 0, sc.buf.items);
        }
        try b.child(sl, 0, s.buf.items);
    }
    {
        var f = bytes(gpa);
        try f.u16s(&.{@intCast(features.len)});
        var fields: [16]usize = undefined;
        for (features, 0..) |ft, i| {
            try f.buf.appendSlice(gpa, ft.tag);
            fields[i] = try f.offset();
        }
        for (features, 0..) |ft, i| {
            var q = bytes(gpa);
            try q.u16s(&.{ 0, @intCast(ft.lookups.len) });
            try q.u16s(ft.lookups);
            try f.child(fields[i], 0, q.buf.items);
        }
        try b.child(fl, 0, f.buf.items);
    }
    {
        var l = bytes(gpa);
        try l.u16s(&.{@intCast(lookups.len)});
        var fields: [128]usize = undefined;
        for (lookups, 0..) |_, i| fields[i] = try l.offset();
        for (lookups, 0..) |lk, i| {
            var q = bytes(gpa);
            try q.u16s(&.{ lk.kind, lk.flag, @intCast(lk.subtables.len) });
            var sf: [8]usize = undefined;
            for (lk.subtables, 0..) |_, j| sf[j] = try q.offset();
            if (lk.flag & 0x10 != 0) try q.u16s(&.{lk.set});
            for (lk.subtables, 0..) |st, j| try q.child(sf[j], 0, st);
            try l.child(fields[i], 0, q.buf.items);
        }
        try b.child(ll, 0, l.buf.items);
    }
    return b.buf.items;
}

/// A GDEF table whose glyph classes come from `classes` ranges.
pub fn gdefTable(gpa: std.mem.Allocator, classes: []const [3]u16) ![]const u8 {
    return gdefFull(gpa, classes, &.{}, &.{});
}

/// A GDEF table, version 1.2: glyph classes, mark attachment classes
/// (both from (first, last, class) ranges) and mark glyph sets.
pub fn gdefFull(gpa: std.mem.Allocator, classes: []const [3]u16, attach: []const [3]u16, sets: []const []const u16) ![]const u8 {
    var b = bytes(gpa);
    try b.u16s(&.{ 1, 2 });
    const cd = try b.offset();
    try b.u16s(&.{ 0, 0 }); // attach list, lig caret list
    const ac = try b.offset();
    const ms = try b.offset();
    try b.child(cd, 0, try classDef(gpa, classes));
    if (attach.len > 0) try b.child(ac, 0, try classDef(gpa, attach));
    if (sets.len > 0) {
        var s = bytes(gpa);
        try s.u16s(&.{ 1, @intCast(sets.len) });
        const first = s.len();
        for (sets) |_| try s.u32s(&.{0});
        for (sets, 0..) |set, i| {
            std.mem.writeInt(u32, s.buf.items[first + 4 * i ..][0..4], @intCast(s.len()), .big);
            try s.buf.appendSlice(gpa, try coverage(gpa, set));
        }
        try b.child(ms, 0, s.buf.items);
    }
    return b.buf.items;
}

/// The tables a test font is given.
pub const Tables = struct { gsub: ?[]const u8 = null, gpos: ?[]const u8 = null, gdef: ?[]const u8 = null };

/// A test font (test_font.zig's) with the given layout tables.
pub fn fontWith(gpa: std.mem.Allocator, tables: Tables) !Font {
    var t: test_font.TestFont = .{};
    const data = try gpa.dupe(u8, try t.build(false));
    t.deinit();
    var f = try Font.parse(data);
    f.tables.gsub = tables.gsub;
    f.tables.gpos = tables.gpos;
    f.tables.gdef = tables.gdef;
    return f;
}
