// SPDX-License-Identifier: MIT

//! A small XML reader: a document's elements, their attributes and text,
//! as a tree. Enough for SVG; no validation, no namespaces resolved (a
//! prefixed name such as `xlink:href` is kept as written).
//!
//! Spec: XML 1.0 (Fifth Edition), https://www.w3.org/TR/xml/
//!
//! Comments, processing instructions and the DOCTYPE are skipped, and
//! with it any entities it declares: only the five predefined entities
//! and character references are expanded (so entity bombs can't
//! happen). CDATA sections are text.
//!
//! Untrusted input: a document that isn't well-formed (a tag left open,
//! a mismatched end tag, an unterminated construct) is an error, never a
//! crash; elements and nesting depth are capped.

const std = @import("std");
const testing = std.testing;

/// Why a document couldn't be read.
pub const Error = error{
    /// Not well-formed XML.
    Malformed,
    /// More elements, or deeper, than `Options` allows.
    TooLarge,
} || std.mem.Allocator.Error;

/// Most attributes one element has (past it `TooLarge`).
pub const max_attrs = 256;

/// How much `parse` takes on.
pub const Options = struct {
    /// Most elements in the document.
    max_elements: usize = 1 << 18,
    /// Most elements open inside each other.
    max_depth: usize = 256,
};

/// An attribute, its value with entities expanded (in the document's
/// memory); its name borrows the parsed bytes.
pub const Attr = struct { name: []const u8, value: []const u8 };

/// An element: its name, attributes, the text directly in it, and its
/// child elements (indices into `Document.nodes`).
pub const Node = struct {
    /// Borrows the parsed bytes.
    name: []const u8,
    attrs: []const Attr,
    text: []const u8,
    kids: []const u32,
    /// Where each kid stands in `text`: the bytes of text before it
    /// (mixed content in order, as SVG's `<text>` and `<tspan>` need).
    kid_at: []const u32 = &.{},

    /// The value of attribute `name`, if it has it.
    pub fn attr(n: *const Node, name: []const u8) ?[]const u8 {
        for (n.attrs) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }
};

/// A parsed document: its elements, the root first. Owns its memory.
pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    /// Every element, in document order (each before its children).
    nodes: []const Node,

    /// Frees the document.
    pub fn deinit(d: *Document) void {
        d.arena.deinit();
    }

    /// The root element.
    pub fn root(d: *const Document) *const Node {
        return &d.nodes[0];
    }

    /// Element `i` (from a node's `kids`).
    pub fn node(d: *const Document, i: u32) *const Node {
        return &d.nodes[i];
    }
};

const Building = struct {
    name: []const u8,
    attrs: std.ArrayList(Attr) = .empty,
    text: std.ArrayList(u8) = .empty,
    kids: std.ArrayList(u32) = .empty,
    kid_at: std.ArrayList(u32) = .empty,
};

/// Reads `bytes` as an XML document. The caller frees it with
/// `Document.deinit`. Text and attribute values are copied; element and
/// attribute names borrow `bytes`, which must stay alive and unchanged
/// while the document is used.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, opts: Options) Error!Document {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var nodes: std.ArrayList(Building) = .empty;
    var stack: std.ArrayList(u32) = .empty;
    var done = false; // the root has ended
    var p: usize = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0;
    while (p < bytes.len) {
        if (bytes[p] != '<') {
            const end = std.mem.indexOfScalarPos(u8, bytes, p, '<') orelse bytes.len;
            const text = bytes[p..end];
            p = end;
            if (stack.items.len == 0) {
                for (text) |c| if (!isSpace(c)) return error.Malformed;
                continue;
            }
            try decode(a, &nodes.items[stack.getLast()].text, text);
            continue;
        }
        const rest = bytes[p..];
        if (std.mem.startsWith(u8, rest, "<?")) {
            p += 2 + (std.mem.indexOf(u8, rest[2..], "?>") orelse return error.Malformed) + 2;
        } else if (std.mem.startsWith(u8, rest, "<!--")) {
            p += 4 + (std.mem.indexOf(u8, rest[4..], "-->") orelse return error.Malformed) + 3;
        } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
            const n = std.mem.indexOf(u8, rest[9..], "]]>") orelse return error.Malformed;
            if (stack.items.len == 0) return error.Malformed;
            try nodes.items[stack.getLast()].text.appendSlice(a, rest[9..][0..n]);
            p += 9 + n + 3;
        } else if (std.mem.startsWith(u8, rest, "<!")) {
            // A DOCTYPE, its internal subset in brackets: skipped.
            if (nodes.items.len > 0) return error.Malformed;
            var depth: usize = 0;
            var i: usize = 2;
            while (true) : (i += 1) {
                if (i >= rest.len) return error.Malformed;
                switch (rest[i]) {
                    '[' => depth += 1,
                    ']' => depth -|= 1,
                    '>' => if (depth == 0) break,
                    else => {},
                }
            }
            p += i + 1;
        } else if (std.mem.startsWith(u8, rest, "</")) {
            var i: usize = 2;
            const name = nameAt(rest, &i);
            while (i < rest.len and isSpace(rest[i])) i += 1;
            if (i >= rest.len or rest[i] != '>') return error.Malformed;
            const top = stack.pop() orelse return error.Malformed;
            if (!std.mem.eql(u8, nodes.items[top].name, name)) return error.Malformed;
            if (stack.items.len == 0) done = true;
            p += i + 1;
        } else {
            if (done) return error.Malformed; // a second root
            var i: usize = 1;
            const name = nameAt(rest, &i);
            if (name.len == 0) return error.Malformed;
            if (nodes.items.len >= opts.max_elements) return error.TooLarge;
            if (stack.items.len >= opts.max_depth) return error.TooLarge;
            var b: Building = .{ .name = name };
            var closed = false;
            while (true) {
                const before = i;
                while (i < rest.len and isSpace(rest[i])) i += 1;
                if (i >= rest.len) return error.Malformed;
                if (rest[i] == '>') {
                    i += 1;
                    break;
                }
                if (rest[i] == '/') {
                    if (i + 1 >= rest.len or rest[i + 1] != '>') return error.Malformed;
                    i += 2;
                    closed = true;
                    break;
                }
                if (i == before) return error.Malformed; // attributes need space between
                const an = nameAt(rest, &i);
                if (an.len == 0) return error.Malformed;
                while (i < rest.len and isSpace(rest[i])) i += 1;
                if (i >= rest.len or rest[i] != '=') return error.Malformed;
                i += 1;
                while (i < rest.len and isSpace(rest[i])) i += 1;
                if (i >= rest.len or (rest[i] != '"' and rest[i] != '\'')) return error.Malformed;
                const q = rest[i];
                const end = std.mem.indexOfScalarPos(u8, rest, i + 1, q) orelse return error.Malformed;
                const raw = rest[i + 1 .. end];
                if (std.mem.indexOfScalar(u8, raw, '<') != null) return error.Malformed;
                // Well-formed XML names each attribute once (XML 1.0 3.1,
                // "Unique Att Spec"); at most `max_attrs` an element, so
                // the check stays small.
                if (b.attrs.items.len >= max_attrs) return error.TooLarge;
                for (b.attrs.items) |x| if (std.mem.eql(u8, x.name, an)) return error.Malformed;
                var value: std.ArrayList(u8) = .empty;
                try decode(a, &value, raw);
                try b.attrs.append(a, .{ .name = an, .value = value.items });
                i = end + 1;
            }
            const id: u32 = @intCast(nodes.items.len);
            try nodes.append(a, b);
            if (stack.items.len > 0) {
                const parent = &nodes.items[stack.getLast()];
                try parent.kids.append(a, id);
                // Text past 4 GiB in one element: too large, not a trap.
                try parent.kid_at.append(a, std.math.cast(u32, parent.text.items.len) orelse return error.TooLarge);
            }
            if (closed) {
                if (stack.items.len == 0) done = true;
            } else try stack.append(a, id);
            p += i;
        }
    }
    if (!done or stack.items.len > 0) return error.Malformed;
    const out = try a.alloc(Node, nodes.items.len);
    for (nodes.items, out) |b, *n| n.* = .{ .name = b.name, .attrs = b.attrs.items, .text = b.text.items, .kids = b.kids.items, .kid_at = b.kid_at.items };
    return .{ .arena = arena, .nodes = out };
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// The name at `i` (up to a space or a delimiter), moving `i` past it.
fn nameAt(s: []const u8, i: *usize) []const u8 {
    const start = i.*;
    while (i.* < s.len) : (i.* += 1) switch (s[i.*]) {
        ' ', '\t', '\n', '\r', '/', '>', '<', '=', '"', '\'' => break,
        else => {},
    };
    return s[start..i.*];
}

/// Appends `raw` with the predefined entities and character references
/// expanded; anything else after `&` is kept as written.
fn decode(a: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) Error!void {
    var i: usize = 0;
    while (i < raw.len) {
        const amp = std.mem.indexOfScalarPos(u8, raw, i, '&') orelse {
            try out.appendSlice(a, raw[i..]);
            return;
        };
        try out.appendSlice(a, raw[i..amp]);
        i = amp;
        const semi = std.mem.indexOfScalarPos(u8, raw, amp, ';') orelse {
            try out.appendSlice(a, raw[amp..]);
            return;
        };
        const name = raw[amp + 1 .. semi];
        const named = [_][2][]const u8{ .{ "lt", "<" }, .{ "gt", ">" }, .{ "amp", "&" }, .{ "quot", "\"" }, .{ "apos", "'" } };
        const found: ?[]const u8 = for (named) |e| {
            if (std.mem.eql(u8, e[0], name)) break e[1];
        } else null;
        if (found) |v| {
            try out.appendSlice(a, v);
        } else if (name.len > 1 and name[0] == '#') {
            const hex = name[1] == 'x' or name[1] == 'X';
            const digits = if (hex) name[2..] else name[1..];
            const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return error.Malformed;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch return error.Malformed;
            if (cp == 0) return error.Malformed;
            try out.appendSlice(a, buf[0..n]);
        } else {
            try out.appendSlice(a, raw[amp .. semi + 1]);
        }
        i = semi + 1;
    }
}

test "elements, attributes, text, nesting" {
    var doc = try parse(testing.allocator,
        \\<?xml version="1.0"?>
        \\<!DOCTYPE svg [ <!ENTITY a "b"> ]>
        \\<!-- a comment -->
        \\<svg width="10" a:b='x &amp; &lt;&#65;&#x42;'>
        \\  <g><rect/></g>
        \\  <text>hi <![CDATA[<there>]]></text>
        \\</svg>
    , .{});
    defer doc.deinit();
    const root = doc.root();
    try testing.expectEqualStrings("svg", root.name);
    try testing.expectEqualStrings("10", root.attr("width").?);
    try testing.expectEqualStrings("x & <AB", root.attr("a:b").?);
    try testing.expectEqual(null, root.attr("height"));
    const kids = root.kids;
    try testing.expectEqual(2, kids.len);
    try testing.expectEqualStrings("g", doc.node(kids[0]).name);
    try testing.expectEqualStrings("rect", doc.node(doc.node(kids[0]).kids[0]).name);
    try testing.expectEqualStrings("hi <there>", doc.node(kids[1]).text);
}

test "documents that aren't well-formed are errors" {
    for ([_][]const u8{
        "",
        "plain text",
        "<svg>",
        "<svg></g>",
        "<svg><g></svg>",
        "<svg a=\"1></svg>",
        "<svg a></svg>",
        "<svg><!-- no end </svg>",
        "<svg/><svg/>",
        "<svg>&unknown;</svg>x",
        "</svg>",
    }) |s| {
        if (parse(testing.allocator, s, .{})) |d| {
            var dd = d;
            dd.deinit();
            std.debug.print("accepted: {s}\n", .{s});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Malformed, err);
    }
}

test "too deep or too many elements is an error" {
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(testing.allocator);
    for (0..300) |_| try deep.appendSlice(testing.allocator, "<g>");
    for (0..300) |_| try deep.appendSlice(testing.allocator, "</g>");
    try testing.expectError(error.TooLarge, parse(testing.allocator, deep.items, .{ .max_depth = 256 }));
    try testing.expectError(error.TooLarge, parse(testing.allocator, "<a><b/><b/><b/></a>", .{ .max_elements = 3 }));
}

test "every prefix and thousands of mutations: a tree or an error, never a crash" {
    const al = testing.allocator;
    const seed =
        \\<?xml version="1.0"?><!DOCTYPE x [<!ENTITY e "f">]><svg xmlns="u" a='1&amp;2&#x41;'>
        \\<g><rect x="1"/><!-- c --><![CDATA[t]]>&lt;</g></svg>
    ;
    for (0..seed.len) |n| {
        if (parse(al, seed[0..n], .{})) |d| {
            var dd = d;
            dd.deinit();
        } else |_| {}
    }
    var prng: std.Random.DefaultPrng = .init(2380);
    const r = prng.random();
    var work: [seed.len]u8 = undefined;
    for (0..5000) |_| {
        @memcpy(&work, seed);
        for (0..1 + r.uintLessThan(usize, 4)) |_| work[r.uintLessThan(usize, work.len)] = switch (r.uintLessThan(u8, 3)) {
            0 => "<>/&;\"'=![]-?#x"[r.uintLessThan(usize, 15)],
            else => r.int(u8),
        };
        if (parse(al, &work, .{})) |d| {
            var dd = d;
            dd.deinit();
        } else |_| {}
    }
}

test "mixed content: where each kid stands in its parent's text" {
    var doc = try parse(testing.allocator, "<t>ab<k>x</k>c<k/>de</t>", .{});
    defer doc.deinit();
    const root = doc.node(0);
    try testing.expectEqualStrings("abcde", root.text);
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, root.kid_at);
}

test "#1023 review: an attribute twice is Malformed; past max_attrs on one element TooLarge" {
    try std.testing.expectError(error.Malformed, parse(std.testing.allocator, "<a x=\"1\" y=\"2\" x=\"3\"/>", .{}));
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    try many.appendSlice(std.testing.allocator, "<a");
    for (0..max_attrs + 1) |i| try many.print(std.testing.allocator, " a{d}=\"\"", .{i});
    try many.appendSlice(std.testing.allocator, "/>");
    try std.testing.expectError(error.TooLarge, parse(std.testing.allocator, many.items, .{}));
}
