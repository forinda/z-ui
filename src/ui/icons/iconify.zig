// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Iconify JSON sets (https://iconify.design/docs/types/iconify-json.html):
//! `prefix`, a default grid (`left`, `top`, `width`, `height`), `icons`
//! with SVG `body` fragments, `aliases` naming a `parent`, and `info`
//! (name, author, license). Shared by the generator
//! (`tools/gen_icons.zig`) and `icons.fromIconify`.
//!
//! An icon or alias resolves to `Props`: its body, its grid, and the
//! rotation and flips Iconify gives it (an alias's grid overrides its
//! parent's, its rotation and flips add to them). `document` wraps that
//! in an `<svg>` as Iconify's `iconToSVG` does: flips, then the
//! rotation around them, the grid turned with it (`rotate`, `hFlip`,
//! `vFlip`: https://iconify.design/docs/types/iconify-icon.html; the
//! order: `iconToSVG` in
//! https://github.com/iconify/iconify/blob/main/packages/utils/src/svg/build.ts).
//!
//! Untrusted input: anything not a set is `Malformed`; alias chains are
//! followed at most `max_alias_depth` steps.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Why a set couldn't be read.
pub const Error = error{
    /// Not an Iconify JSON set.
    Malformed,
} || Allocator.Error;

/// A grid: the viewBox an icon is drawn on.
pub const Box = struct { left: f64 = 0, top: f64 = 0, width: f64 = 16, height: f64 = 16 };

/// An icon or alias as the JSON gives it.
pub const Entry = struct {
    body: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    left: ?f64 = null,
    top: ?f64 = null,
    width: ?f64 = null,
    height: ?f64 = null,
    rotate: ?i64 = null,
    hFlip: ?bool = null,
    vFlip: ?bool = null,
};

/// What a set says about itself.
pub const Info = struct {
    name: ?[]const u8 = null,
    author: ?struct { name: ?[]const u8 = null, url: ?[]const u8 = null } = null,
    license: ?struct { title: ?[]const u8 = null, spdx: ?[]const u8 = null, url: ?[]const u8 = null } = null,
};

/// A set, as read by `parse`.
pub const Set = struct {
    prefix: []const u8,
    info: ?Info = null,
    left: f64 = 0,
    top: f64 = 0,
    width: f64 = 16,
    height: f64 = 16,
    icons: std.json.ArrayHashMap(Entry),
    aliases: ?std.json.ArrayHashMap(Entry) = null,

    /// The set's default grid.
    pub fn grid(s: Set) Box {
        return .{ .left = s.left, .top = s.top, .width = s.width, .height = s.height };
    }

    /// The aliases, or none.
    pub fn aliasMap(s: Set) std.StringArrayHashMapUnmanaged(Entry) {
        return if (s.aliases) |a| a.map else .empty;
    }
};

/// An icon as drawn: its body, grid, and Iconify's transformations.
pub const Props = struct {
    body: []const u8,
    box: Box,
    rotate: u2 = 0,
    h_flip: bool = false,
    v_flip: bool = false,
    /// The icon it is, past aliases.
    icon: []const u8,

    /// Whether `a` and `b` draw their body the same way.
    pub fn same(a: Props, b: Props) bool {
        return std.meta.eql(a.box, b.box) and a.rotate == b.rotate and a.h_flip == b.h_flip and a.v_flip == b.v_flip;
    }
};

/// Most aliases of aliases followed.
pub const max_alias_depth = 8;

/// Reads a set from `json`. Allocates in `arena` (the set borrows from
/// it); every icon has a body and every alias a parent, or `Malformed`.
pub fn parse(arena: Allocator, json: []const u8) Error!Set {
    const set = std.json.parseFromSliceLeaky(Set, arena, json, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Malformed,
    };
    for (set.icons.map.values()) |e| if (e.body == null) return error.Malformed;
    for (set.aliasMap().values()) |e| if (e.parent == null) return error.Malformed;
    return set;
}

/// Icon or alias `name` as drawn; null when the set has no such name,
/// or its alias chain leads nowhere or loops.
pub fn props(set: Set, name: []const u8) ?Props {
    const aliases = set.aliasMap();
    var chain: [max_alias_depth]Entry = undefined;
    var n: usize = 0;
    var at = name;
    const icon = while (true) {
        if (set.icons.map.get(at)) |e| break e;
        if (n == max_alias_depth) return null;
        const al = aliases.get(at) orelse return null;
        chain[n] = al;
        n += 1;
        at = al.parent.?; // parse checked every alias has one
    };
    var p: Props = .{ .body = icon.body.?, .box = boxOf(set.grid(), icon), .rotate = turns(icon), .h_flip = icon.hFlip orelse false, .v_flip = icon.vFlip orelse false, .icon = at };
    // Nearest the icon first: each alias's grid overrides, its
    // transformations add.
    var k = n;
    while (k > 0) {
        k -= 1;
        const e = chain[k];
        p.box = boxOf(p.box, e);
        p.rotate +%= turns(e);
        if (e.hFlip orelse false) p.h_flip = !p.h_flip;
        if (e.vFlip orelse false) p.v_flip = !p.v_flip;
    }
    return p;
}

fn boxOf(base: Box, e: Entry) Box {
    return .{ .left = e.left orelse base.left, .top = e.top orelse base.top, .width = e.width orelse base.width, .height = e.height orelse base.height };
}

fn turns(e: Entry) u2 {
    return @intCast(@mod(e.rotate orelse 0, 4));
}

/// `p` as an SVG document (in `a`), as Iconify's `iconToSVG` makes it.
pub fn document(a: Allocator, p: Props) Allocator.Error![]u8 {
    var box = p.box;
    var rotate = p.rotate;
    var flips: []const u8 = "";
    if (p.h_flip and p.v_flip) {
        rotate +%= 2;
    } else if (p.h_flip) {
        flips = try std.fmt.allocPrint(a, "translate({d} {d}) scale(-1 1)", .{ box.width + box.left, 0 - box.top });
        box.left = 0;
        box.top = 0;
    } else if (p.v_flip) {
        flips = try std.fmt.allocPrint(a, "translate({d} {d}) scale(1 -1)", .{ 0 - box.left, box.height + box.top });
        box.left = 0;
        box.top = 0;
    }
    const turn = switch (rotate) {
        0 => "",
        1 => try std.fmt.allocPrint(a, "rotate(90 {d} {d})", .{ box.height / 2 + box.top, box.height / 2 + box.top }),
        2 => try std.fmt.allocPrint(a, "rotate(180 {d} {d})", .{ box.width / 2 + box.left, box.height / 2 + box.top }),
        3 => try std.fmt.allocPrint(a, "rotate(-90 {d} {d})", .{ box.width / 2 + box.left, box.width / 2 + box.left }),
    };
    if (rotate % 2 == 1) {
        std.mem.swap(f64, &box.left, &box.top);
        std.mem.swap(f64, &box.width, &box.height);
    }
    const open = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"{d} {d} {d} {d}\">";
    if (turn.len == 0 and flips.len == 0)
        return std.fmt.allocPrint(a, open ++ "{s}</svg>", .{ box.left, box.top, box.width, box.height, p.body });
    return std.fmt.allocPrint(a, open ++ "<g transform=\"{s}{s}{s}\">{s}</g></svg>", .{ box.left, box.top, box.width, box.height, turn, if (turn.len > 0 and flips.len > 0) " " else "", flips, p.body });
}

const testing = std.testing;

test "a flipped and turned alias is drawn as Iconify draws it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set = try parse(a,
        \\{"prefix":"t","width":24,"height":16,"icons":{"i":{"body":"B","hFlip":true}},
        \\ "aliases":{"j":{"parent":"i","rotate":1,"hFlip":true},"k":{"parent":"i","vFlip":true},"loop":{"parent":"loop"}}}
    );
    // The flips cancel; a quarter turn swaps the grid.
    try testing.expectEqualStrings("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 16 24\"><g transform=\"rotate(90 8 8)\">B</g></svg>", try document(a, props(set, "j").?));
    // Both flips: half a turn.
    try testing.expectEqualStrings("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 16\"><g transform=\"rotate(180 12 8)\">B</g></svg>", try document(a, props(set, "k").?));
    try testing.expectEqualStrings("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 16\"><g transform=\"translate(24 0) scale(-1 1)\">B</g></svg>", try document(a, props(set, "i").?));
    try testing.expectEqual(null, props(set, "loop"));
    try testing.expectEqual(null, props(set, "nothing"));
    try testing.expectError(error.Malformed, parse(a, "{\"prefix\":\"t\",\"icons\":{},\"aliases\":{\"a\":{}}}"));
}

test "a chain of max_alias_depth aliases reaches its icon; one more doesn't" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a0 -> a1 -> ... -> a7 -> i: eight aliases; z -> a0: nine.
    const set = try parse(a,
        \\{"prefix":"t","icons":{"i":{"body":"B"}},"aliases":{
        \\ "a0":{"parent":"a1"},"a1":{"parent":"a2"},"a2":{"parent":"a3"},"a3":{"parent":"a4"},
        \\ "a4":{"parent":"a5"},"a5":{"parent":"a6"},"a6":{"parent":"a7"},"a7":{"parent":"i"},"z":{"parent":"a0"}}}
    );
    try testing.expectEqualStrings("i", props(set, "a0").?.icon);
    try testing.expectEqual(null, props(set, "z"));
}
