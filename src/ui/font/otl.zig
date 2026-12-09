// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Pieces the OpenType layout tables (GSUB, GPOS, GDEF) share: coverage
//! tables (which glyphs a subtable applies to, and their index) and class
//! definitions (glyph → class), plus bounds-checked big-endian reads.
//! Malformed data reads as "not covered" or class 0, never out of bounds.
//!
//! Spec: https://learn.microsoft.com/typography/opentype/spec/chapter2

const std = @import("std");

/// `glyph`'s index in a coverage table, null when not covered.
pub fn coverageIndex(table: []const u8, glyph: u16) ?u16 {
    const format = be(u16, table, 0) orelse return null;
    const n = be(u16, table, 2) orelse return null;
    var lo: usize = 0;
    var hi: usize = n;
    switch (format) {
        1 => while (lo < hi) { // sorted glyphs
            const mid = (lo + hi) / 2;
            const g = be(u16, table, 4 + 2 * mid) orelse return null;
            if (g == glyph) return @intCast(mid);
            if (g < glyph) lo = mid + 1 else hi = mid;
        },
        2 => while (lo < hi) { // sorted ranges: start, end, first index
            const mid = (lo + hi) / 2;
            const at = 4 + 6 * mid;
            const first = be(u16, table, at) orelse return null;
            const last = be(u16, table, at + 2) orelse return null;
            if (glyph < first) {
                hi = mid;
            } else if (glyph > last) {
                lo = mid + 1;
            } else return std.math.add(u16, be(u16, table, at + 4) orelse return null, glyph - first) catch null;
        },
        else => {},
    }
    return null;
}

/// `glyph`'s class in a class definition table; 0 when not listed.
pub fn classOf(table: []const u8, glyph: u16) u16 {
    switch (be(u16, table, 0) orelse return 0) {
        1 => { // a run of classes from a start glyph
            const first = be(u16, table, 2) orelse return 0;
            const n = be(u16, table, 4) orelse return 0;
            if (glyph < first or glyph - first >= n) return 0;
            return be(u16, table, 6 + 2 * @as(usize, glyph - first)) orelse 0;
        },
        2 => { // sorted ranges: start, end, class
            var lo: usize = 0;
            var hi: usize = be(u16, table, 2) orelse return 0;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const at = 4 + 6 * mid;
                const first = be(u16, table, at) orelse return 0;
                const last = be(u16, table, at + 2) orelse return 0;
                if (glyph < first) {
                    hi = mid;
                } else if (glyph > last) {
                    lo = mid + 1;
                } else return be(u16, table, at + 4) orelse 0;
            }
            return 0;
        },
        else => return 0,
    }
}

/// The default language system of a GSUB or GPOS table's script for
/// the text: the first of `tags` the font has, else `DFLT`, else the
/// misspelt `dflt` some fonts have, else `latn` (old fonts put every
/// script's features there), as HarfBuzz picks; null when the font has
/// none of them or the script has no default language system.
pub fn langSys(table: []const u8, tags: []const [4]u8) ?[]const u8 {
    const scripts = sub(table, 0, be(u16, table, 4) orelse return null) orelse return null;
    const n = be(u16, scripts, 0) orelse return null;
    const fallback = [_][4]u8{ "DFLT".*, "dflt".*, "latn".* };
    for ([_][]const [4]u8{ tags, &fallback }) |list| for (list) |want| {
        for (0..n) |i| {
            const rec = 2 + 6 * i;
            if (rec + 6 > scripts.len) break;
            if (!std.mem.eql(u8, scripts[rec..][0..4], &want)) continue;
            const script = sub(scripts, 0, be(u16, scripts, rec + 4).?) orelse return null;
            const off = be(u16, script, 0) orelse return null;
            if (off == 0) return null;
            return sub(script, 0, off);
        }
    };
    return null;
}

/// `bytes[off..]`, null when `off` is past the end.
pub fn sub(bytes: []const u8, base: usize, off: usize) ?[]const u8 {
    const at = std.math.add(usize, base, off) catch return null;
    if (at > bytes.len) return null;
    return bytes[at..];
}

/// The big-endian `T` at `off` in `bytes`; null when it doesn't fit.
pub fn be(comptime T: type, bytes: []const u8, off: usize) ?T {
    if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .big);
}
