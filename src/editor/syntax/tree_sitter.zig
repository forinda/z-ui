// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! tree-sitter's C runtime as swala builds it (vendor/tree-sitter, #251):
//! its C API (`c`, translated from `api.h` at build time) and the
//! grammars compiled in. The Zig binding over it (`Parser`, `Tree`,
//! `Node`, `Query`) comes with #252; until then this file only proves the
//! runtime builds, links and parses on every platform CI runs.
//!
//! tree-sitter: https://tree-sitter.github.io/tree-sitter/

const std = @import("std");

/// The C API, `vendor/tree-sitter/lib/include/tree_sitter/api.h`.
pub const c = @import("tree_sitter_c");

/// The JSON grammar (vendor/tree-sitter-json).
pub extern fn tree_sitter_json() ?*const c.TSLanguage;

const testing = std.testing;

fn kind(n: c.TSNode) []const u8 {
    return std.mem.span(c.ts_node_type(n));
}

test "the runtime parses JSON with the vendored grammar" {
    const p = c.ts_parser_new() orelse return error.OutOfMemory;
    defer c.ts_parser_delete(p);
    try testing.expect(c.ts_parser_set_language(p, tree_sitter_json()));

    const text = "{\"a\": [1, true]}";
    const tree = c.ts_parser_parse_string(p, null, text, text.len) orelse return error.OutOfMemory;
    defer c.ts_tree_delete(tree);
    const root = c.ts_tree_root_node(tree);
    try testing.expectEqualStrings("document", kind(root));
    try testing.expect(!c.ts_node_has_error(root));
    const object = c.ts_node_named_child(root, 0);
    try testing.expectEqualStrings("object", kind(object));
    try testing.expectEqual(@as(u32, 0), c.ts_node_start_byte(object));
    try testing.expectEqual(@as(u32, text.len), c.ts_node_end_byte(object));
}

test "JSON numbers with exponents are one number each (RFC 8259)" {
    const p = c.ts_parser_new() orelse return error.OutOfMemory;
    defer c.ts_parser_delete(p);
    try testing.expect(c.ts_parser_set_language(p, tree_sitter_json()));
    for ([_][]const u8{ "1e2", "1e+2", "1e-2", "-1.5E+10" }) |text| {
        const tree = c.ts_parser_parse_string(p, null, text.ptr, @intCast(text.len)) orelse return error.OutOfMemory;
        defer c.ts_tree_delete(tree);
        const root = c.ts_tree_root_node(tree);
        errdefer std.debug.print("{s}: {s}\n", .{ text, c.ts_node_string(root) });
        try testing.expect(!c.ts_node_has_error(root));
        const number = c.ts_node_named_child(root, 0);
        try testing.expectEqualStrings("number", kind(number));
        try testing.expectEqual(@as(u32, @intCast(text.len)), c.ts_node_end_byte(number));
    }
}

test "malformed text gives a tree with errors, not a crash" {
    const p = c.ts_parser_new() orelse return error.OutOfMemory;
    defer c.ts_parser_delete(p);
    try testing.expect(c.ts_parser_set_language(p, tree_sitter_json()));
    for ([_][]const u8{ "{\"a\": [1, }", "]]]", "\xff\xfe\x00{", "" }) |text| {
        const tree = c.ts_parser_parse_string(p, null, text.ptr, @intCast(text.len)) orelse return error.OutOfMemory;
        defer c.ts_tree_delete(tree);
        // Empty text is a valid, empty document: only that it parses.
        if (text.len > 0) try testing.expect(c.ts_node_has_error(c.ts_tree_root_node(tree)));
    }
}
