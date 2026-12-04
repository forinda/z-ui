// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Generates src/ui/text/linebreak_tables.zig from the Unicode Character
//! Database: LineBreak.txt, EastAsianWidth.txt, emoji-data.txt and
//! UnicodeData.txt, all from one Unicode version.
//!
//!   zig run tools/gen_linebreak.zig -- <ucd dir> 17.0.0 > src/ui/text/linebreak_tables.zig
//!
//! Sources (download them into one directory, the <ucd dir>):
//!   https://www.unicode.org/Public/17.0.0/ucd/LineBreak.txt
//!   https://www.unicode.org/Public/17.0.0/ucd/EastAsianWidth.txt
//!   https://www.unicode.org/Public/17.0.0/ucd/emoji/emoji-data.txt
//!   https://www.unicode.org/Public/17.0.0/ucd/UnicodeData.txt
//! The resolution follows UAX #14 revision 55 (Unicode 17.0.0), LB1:
//!   https://www.unicode.org/reports/tr14/tr14-55.html#LB1
//!
//! Each code point gets one byte: its line break class in bits 0-5 (in
//! `class_names` order, after UAX #14's LB1 resolution: AI, SG and XX
//! become AL, SA becomes CM for marks (Mn, Mc) and AL otherwise, CJ
//! becomes NS; QU splits into QU_Pi and QU_Pf by general category, for
//! LB15a and LB15b), East_Asian_Width F, W or H in bit 6 (LB19a, LB30),
//! and Extended_Pictographic of an unassigned code point (Cn) in bit 7
//! (LB30b). Runs of equal bytes become ranges.

const std = @import("std");

/// The classes the tables hold, in the order of `linebreak.Class`.
const class_names = [_][]const u8{
    "AL", "BK", "CR",    "LF",    "NL", "CM", "ZWJ", "WJ", "ZW", "GL", "SP",
    "B2", "BA", "BB",    "HY",    "HH", "CB", "CL",  "CP", "EX", "IN", "NS",
    "OP", "QU", "QU_Pi", "QU_Pf", "IS", "NU", "PO",  "PR", "SY", "AK", "AP",
    "AS", "VF", "VI",    "EB",    "EM", "H2", "H3",  "HL", "ID", "JL", "JV",
    "JT", "RI",
};

fn classIndex(name: []const u8) ?u8 {
    for (class_names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
    return null;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.vector;
    const dir = std.mem.span(args[1]);
    const version = std.mem.span(args[2]);

    // General categories: two letters per code point, "Cn" when unlisted.
    const gc = try gpa.alloc([2]u8, 0x110000);
    defer gpa.free(gc);
    @memset(gc, "Cn".*);
    {
        const text = try read(gpa, io, dir, "UnicodeData.txt");
        defer gpa.free(text);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first: ?u21 = null;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var f = std.mem.splitScalar(u8, line, ';');
            const cp = try std.fmt.parseInt(u21, f.next().?, 16);
            const name = f.next().?;
            const cat = f.next().?;
            if (std.mem.endsWith(u8, name, "First>")) {
                first = cp;
                continue;
            }
            const lo = if (std.mem.endsWith(u8, name, "Last>")) first.? else cp;
            for (lo..@as(usize, cp) + 1) |c| gc[c] = cat[0..2].*;
        }
    }

    const props = try gpa.alloc(u8, 0x110000);
    defer gpa.free(props);
    @memset(props, classIndex("AL").?); // XX (unlisted) resolves to AL
    try load(gpa, io, dir, "LineBreak.txt", props, gc, struct {
        fn f(fields: []const []const u8, cat: [2]u8) ?u8 {
            const name = fields[1];
            const resolved: []const u8 = if (std.mem.eql(u8, name, "AI") or std.mem.eql(u8, name, "SG") or std.mem.eql(u8, name, "XX"))
                "AL"
            else if (std.mem.eql(u8, name, "SA"))
                (if (std.mem.eql(u8, &cat, "Mn") or std.mem.eql(u8, &cat, "Mc")) "CM" else "AL")
            else if (std.mem.eql(u8, name, "CJ"))
                "NS"
            else if (std.mem.eql(u8, name, "QU") and std.mem.eql(u8, &cat, "Pi"))
                "QU_Pi"
            else if (std.mem.eql(u8, name, "QU") and std.mem.eql(u8, &cat, "Pf"))
                "QU_Pf"
            else
                name;
            return classIndex(resolved) orelse std.debug.panic("unknown line break class {s}", .{name});
        }
    }.f, 0x3f);
    try load(gpa, io, dir, "EastAsianWidth.txt", props, gc, struct {
        fn f(fields: []const []const u8, _: [2]u8) ?u8 {
            const w = fields[1];
            return if (std.mem.eql(u8, w, "F") or std.mem.eql(u8, w, "W") or std.mem.eql(u8, w, "H")) 1 << 6 else null;
        }
    }.f, 0);
    try load(gpa, io, dir, "emoji-data.txt", props, gc, struct {
        fn f(fields: []const []const u8, cat: [2]u8) ?u8 {
            return if (std.mem.eql(u8, fields[1], "Extended_Pictographic") and std.mem.eql(u8, &cat, "Cn")) 1 << 7 else null;
        }
    }.f, 0);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print(
        \\// This Source Code Form is subject to the terms of the Mozilla Public
        \\// License, v. 2.0. If a copy of the MPL was not distributed with this
        \\// file, You can obtain one at https://mozilla.org/MPL/2.0/.
        \\
        \\//! GENERATED by tools/gen_linebreak.zig from Unicode {s}; do not edit.
        \\//! Code point ranges with their packed line break properties (see the
        \\//! generator for the bit layout). Data: Unicode, Inc., Unicode License v3.
        \\
        \\pub const unicode_version = "{s}";
        \\
        \\pub const Range = struct {{ lo: u21, hi: u21, props: u8 }};
        \\
        \\/// Sorted, non-overlapping; code points not listed have props 0 (AL).
        \\pub const ranges = [_]Range{{
        \\
    , .{ version, version });
    var lo: u32 = 0;
    var n: usize = 0;
    for (1..0x110001) |cp| {
        if (cp < 0x110000 and props[cp] == props[lo]) continue;
        if (props[lo] != 0) {
            try w.print("    .{{ .lo = 0x{X}, .hi = 0x{X}, .props = 0x{X:0>2} }},\n", .{ lo, cp - 1, props[lo] });
            n += 1;
        }
        lo = @intCast(cp);
    }
    try w.writeAll("};\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
    std.debug.print("{d} ranges\n", .{n});
}

fn read(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ![]u8 {
    var path_buf: [4096]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name });
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 << 20));
}

/// Reads "XXXX(..YYYY)? ; field # comment" lines and puts the byte
/// `value(fields, category)` returns into each code point: replacing the
/// bits in `replace`, ORed into the rest.
fn load(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8, props: []u8, gc: []const [2]u8, value: fn ([]const []const u8, [2]u8) ?u8, replace: u8) !void {
    const text = try read(gpa, io, dir, name);
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        var fields: [4][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, line, ';');
        while (it.next()) |f| : (count += 1) {
            if (count == fields.len) break;
            fields[count] = std.mem.trim(u8, f, " \t");
        }
        const dots = std.mem.indexOf(u8, fields[0], "..");
        const lo = try std.fmt.parseInt(u21, fields[0][0 .. dots orelse fields[0].len], 16);
        const hi = if (dots) |d| try std.fmt.parseInt(u21, fields[0][d + 2 ..], 16) else lo;
        for (lo..@as(usize, hi) + 1) |cp| {
            const v = value(fields[0..count], gc[cp]) orelse continue;
            props[cp] = (props[cp] & ~replace) | v;
        }
    }
}
