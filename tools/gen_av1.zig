// SPDX-License-Identifier: MIT

//! Generates src/ui/media/av1/tables.zig from the AV1 specification's
//! markdown (AOMediaCodec/av1-spec): every constant its symbol tables
//! name (`| \`NAME\` | value |`) and every table its code blocks define
//! (`Name[ dims ] = { ... }`), the default CDFs, scans, quantizer lookups
//! and filter taps the decoder reads.
//!
//!   zig run tools/gen_av1.zig -- <av1-spec dir> > src/ui/media/av1/tables.zig
//!
//! A constant's value is an integer expression of numbers and constants
//! (`4096 * 2304`, `1 << SGRPROJ_PARAMS_BITS`); a table's dimensions too.
//! Tables are written with their braces' nesting when it matches their
//! dimensions, else their numbers in order, which must fill them.

const std = @import("std");

const files = [_][]const u8{
    "03.symbols.md",
    "06.bitstream.syntax.md",
    "07.bitstream.semantics.md",
    "08.decoding.process.md",
    "09.parsing.process.md",
    "10.additional.tables.md",
};

const Constant = struct { name: []const u8, expr: []const u8, value: ?i64 = null };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.vector;
    const dir_path = std.mem.span(args[1]);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    var texts: [files.len][]u8 = undefined;
    for (files, 0..) |f, i| texts[i] = try dir.readFileAlloc(io, f, gpa, .limited(4 << 20));
    defer for (texts) |t| gpa.free(t);

    var consts: std.ArrayList(Constant) = .empty;
    defer consts.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |o| gpa.free(o);
        owned.deinit(gpa);
    }
    for (texts) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            // | `NAME` | value | description
            if (!std.mem.startsWith(u8, line, "| `")) continue;
            const end = std.mem.indexOfScalarPos(u8, line, 3, '`') orelse continue;
            const name = line[3..end];
            if (!isConstName(name)) continue;
            const bar = std.mem.indexOfScalarPos(u8, line, end, '|') orelse continue;
            const bar2 = std.mem.indexOfScalarPos(u8, line, bar + 1, '|') orelse line.len;
            const expr = try unescape(gpa, &owned, std.mem.trim(u8, line[bar + 1 .. bar2], " \t`"));
            if (find(consts.items, name) != null) continue;
            try consts.append(gpa, .{ .name = name, .expr = expr });
        }
    }
    // Value tables (`| 0 | DC_PRED | ...`, `| 1 | 3 | RESTORE_SWITCHABLE`):
    // a name in a cell takes the number in the cell before it.
    for (texts) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "|")) continue;
            // A row naming two constants (cfl_alpha_signs' table: signU's
            // and signV's names) says what a value means, not their values.
            var names: usize = 0;
            var scan = std.mem.splitScalar(u8, line[1..], '|');
            while (scan.next()) |raw| {
                const cell = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t`"), ".");
                // ("N", "Y": a yes or no column, not a name.)
                if (isConstName(cell) and std.mem.indexOfScalar(u8, cell, '_') != null) names += 1;
            }
            if (names > 1) continue;
            var cells = std.mem.splitScalar(u8, line[1..], '|');
            var before: []const u8 = "";
            while (cells.next()) |raw| {
                // A stray period after a name ("OBU_SEQUENCE_HEADER.") is the spec's typo.
                const cell = std.mem.trimEnd(u8, std.mem.trim(u8, raw, " \t`"), ".");
                if (isConstName(cell) and find(consts.items, cell) == null and before.len > 0 and
                    std.ascii.isDigit(before[0]) and (std.fmt.parseInt(i64, before, 10) catch null) != null)
                    try consts.append(gpa, .{ .name = cell, .expr = before });
                before = cell;
            }
        }
    }

    // Plain symbol tables (`| SINPI_1_9 | 1321 |`): a name, then a number.
    for (texts) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "| ")) continue;
            var cells = std.mem.splitScalar(u8, line[1..], '|');
            const name = std.mem.trim(u8, cells.next() orelse continue, " \t");
            const value = std.mem.trim(u8, cells.next() orelse continue, " \t");
            if (!isConstName(name) or find(consts.items, name) != null) continue;
            _ = std.fmt.parseInt(i64, value, 10) catch continue;
            try consts.append(gpa, .{ .name = name, .expr = value });
        }
    }

    var out_buf: [1 << 16]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    try w.writeAll(
        \\// SPDX-License-Identifier: MIT
        \\
        \\//! The AV1 specification's constants and tables (AV1 Bitstream &
        \\//! Decoding Process Specification, AOMediaCodec/av1-spec; copyright
        \\//! the Alliance for Open Media, licenses/aom.txt), generated by
        \\//! tools/gen_av1.zig: don't edit by hand.
        \\
        \\
    );
    for (consts.items) |*c| {
        c.value = evaluate(consts.items, c.expr, 0) catch null;
        if (c.value) |v| try w.print("pub const {s} = {d};\n", .{ c.name, v });
    }
    try w.writeAll("\n");

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (texts) |text| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, "\n")) |nl| : (at = nl + 1) {
            // (#987: tables inside a process's code block are indented: Subpel_Filters, Warped_Filters.)
            var line_start = nl + 1;
            while (line_start < text.len and text[line_start] == ' ') line_start += 1;
            if (line_start >= text.len or !std.ascii.isUpper(text[line_start])) continue;
            var i = line_start;
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
            const name = text[line_start..i];
            while (i < text.len and text[i] == ' ') i += 1;
            if (i >= text.len or text[i] != '[') continue;
            var dims: std.ArrayList(usize) = .empty;
            defer dims.deinit(gpa);
            var ok = true;
            while (i < text.len and text[i] == '[') {
                const close = std.mem.indexOfScalarPos(u8, text, i, ']') orelse break;
                const v = evaluate(consts.items, text[i + 1 .. close], 0) catch {
                    ok = false;
                    break;
                };
                try dims.append(gpa, std.math.cast(usize, v) orelse {
                    ok = false;
                    break;
                });
                i = close + 1;
                while (i < text.len and text[i] == ' ') i += 1;
            }
            if (!ok or i + 1 >= text.len or text[i] != '=') continue;
            i += 1;
            while (i < text.len and (text[i] == ' ' or text[i] == '\n')) i += 1;
            if (i >= text.len or text[i] != '{') continue;
            if (seen.contains(name)) continue;
            try seen.put(gpa, name, {});
            const body_end = try matching(text, i);
            emit(gpa, w, consts.items, name, dims.items, text[i .. body_end + 1]) catch |err| switch (err) {
                error.Bad, error.Shape => std.debug.print("skipped {s} ({t})\n", .{ name, err }),
                else => |e| return e,
            };
            at = body_end;
        }
    }
    try w.flush();
}

/// Markdown's escapes (`1 \\<\\< BITS`) taken out of an expression.
fn unescape(gpa: std.mem.Allocator, owned: *std.ArrayList([]u8), text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    const out = try gpa.alloc(u8, text.len);
    var n: usize = 0;
    for (text) |c| if (c != '\\') {
        out[n] = c;
        n += 1;
    };
    try owned.append(gpa, out);
    return out[0..n];
}

fn isConstName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isUpper(name[0])) return false;
    for (name) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
    return true;
}

fn find(consts: []const Constant, name: []const u8) ?*const Constant {
    for (consts) |*c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

/// An integer expression: numbers, constants, + - * / << >> and parentheses,
/// C's precedence.
fn evaluate(consts: []const Constant, expr: []const u8, depth: u8) error{Bad}!i64 {
    if (depth > 16) return error.Bad;
    var p: Parser = .{ .s = expr, .consts = consts, .depth = depth };
    const v = try p.shift();
    p.space();
    if (p.i != p.s.len) return error.Bad;
    return v;
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,
    consts: []const Constant,
    depth: u8,

    fn space(p: *Parser) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t')) p.i += 1;
    }

    fn shift(p: *Parser) error{Bad}!i64 {
        var v = try p.sum();
        while (true) {
            p.space();
            if (std.mem.startsWith(u8, p.s[p.i..], "<<")) {
                p.i += 2;
                v = std.math.shl(i64, v, try p.sum());
            } else if (std.mem.startsWith(u8, p.s[p.i..], ">>")) {
                p.i += 2;
                v = std.math.shr(i64, v, try p.sum());
            } else return v;
        }
    }

    fn sum(p: *Parser) error{Bad}!i64 {
        var v = try p.product();
        while (true) {
            p.space();
            if (p.i >= p.s.len) return v;
            switch (p.s[p.i]) {
                '+' => {
                    p.i += 1;
                    v += try p.product();
                },
                '-' => {
                    p.i += 1;
                    v -= try p.product();
                },
                else => return v,
            }
        }
    }

    fn product(p: *Parser) error{Bad}!i64 {
        var v = try p.atom();
        while (true) {
            p.space();
            if (p.i >= p.s.len) return v;
            switch (p.s[p.i]) {
                '*' => {
                    p.i += 1;
                    v *= try p.atom();
                },
                '/' => {
                    p.i += 1;
                    const d = try p.atom();
                    if (d == 0) return error.Bad;
                    v = @divTrunc(v, d);
                },
                else => return v,
            }
        }
    }

    fn atom(p: *Parser) error{Bad}!i64 {
        p.space();
        if (p.i >= p.s.len) return error.Bad;
        const c = p.s[p.i];
        if (c == '(') {
            p.i += 1;
            const v = try p.shift();
            p.space();
            if (p.i >= p.s.len or p.s[p.i] != ')') return error.Bad;
            p.i += 1;
            return v;
        }
        if (c == '-') {
            p.i += 1;
            return -(try p.atom());
        }
        const start = p.i;
        while (p.i < p.s.len and (std.ascii.isAlphanumeric(p.s[p.i]) or p.s[p.i] == '_')) p.i += 1;
        const word = p.s[start..p.i];
        if (word.len == 0) return error.Bad;
        if (std.ascii.isDigit(word[0])) return std.fmt.parseInt(i64, word, 0) catch error.Bad;
        const k = find(p.consts, word) orelse return error.Bad;
        return evaluate(p.consts, k.expr, p.depth + 1);
    }
};

/// The index of the brace closing the one at `open`.
fn matching(text: []const u8, open: usize) !usize {
    var depth: usize = 0;
    for (text[open..], open..) |c, i| switch (c) {
        '{' => depth += 1,
        '}' => {
            depth -= 1;
            if (depth == 0) return i;
        },
        else => {},
    };
    return error.Unclosed;
}

const Node = union(enum) { num: i64, list: []Node };

fn emit(gpa: std.mem.Allocator, w: *std.Io.Writer, consts: []const Constant, name: []const u8, dims: []const usize, body: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Comments out: `// ...` to the line's end, `/* ... */`.
    var clean: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < body.len) {
        if (std.mem.startsWith(u8, body[k..], "//")) {
            k = std.mem.indexOfScalarPos(u8, body, k, '\n') orelse body.len;
        } else if (std.mem.startsWith(u8, body[k..], "/*")) {
            k = (std.mem.indexOfPos(u8, body, k, "*/") orelse return error.Bad) + 2;
        } else {
            try clean.append(arena, body[k]);
            k += 1;
        }
    }
    var i: usize = 0;
    const tree = try parseList(arena, consts, clean.items, &i);
    var flat: std.ArrayList(i64) = .empty;
    try flatten(arena, tree, &flat);
    var total: usize = 1;
    for (dims) |d| total *= d;
    if (flat.items.len != total) return error.Shape;
    var lo: i64 = 0;
    var hi: i64 = 0;
    for (flat.items) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    const ty = if (lo >= 0 and hi <= 255) "u8" else if (lo >= 0 and hi <= 65535) "u16" else if (lo >= -128 and hi <= 127) "i8" else if (lo >= -32768 and hi <= 32767) "i16" else "i32";
    try w.print("pub const {s}: ", .{name});
    for (dims) |d| try w.print("[{d}]", .{d});
    try w.print("{s} = ", .{ty});
    var at: usize = 0;
    try write(w, flat.items, dims, &at);
    try w.writeAll(";\n\n");
}

fn parseList(arena: std.mem.Allocator, consts: []const Constant, s: []const u8, i: *usize) ![]Node {
    std.debug.assert(s[i.*] == '{');
    i.* += 1;
    var items: std.ArrayList(Node) = .empty;
    while (i.* < s.len) {
        const c = s[i.*];
        if (c == '}') {
            i.* += 1;
            return items.items;
        } else if (c == '{') {
            try items.append(arena, .{ .list = try parseList(arena, consts, s, i) });
        } else if (c == ',' or std.ascii.isWhitespace(c)) {
            i.* += 1;
        } else {
            // An element: an expression up to the next comma or brace.
            const start = i.*;
            while (i.* < s.len and s[i.*] != ',' and s[i.*] != '}' and s[i.*] != '{') i.* += 1;
            var text: std.ArrayList(u8) = .empty;
            for (s[start..i.*]) |ch| try text.append(arena, if (std.ascii.isWhitespace(ch)) ' ' else ch);
            const expr = std.mem.trim(u8, text.items, " ");
            if (evaluate(consts, expr, 0)) |v| {
                try items.append(arena, .{ .num = v });
            } else |_| {
                // A comma the spec left out (Split_Tx_Size: "TX_32X32
                // TX_4X8"): words that each read are each an element.
                var words = std.mem.tokenizeScalar(u8, expr, ' ');
                while (words.next()) |word| try items.append(arena, .{ .num = try evaluate(consts, word, 0) });
            }
        }
    }
    return error.Unclosed;
}

fn flatten(arena: std.mem.Allocator, nodes: []const Node, out: *std.ArrayList(i64)) !void {
    for (nodes) |n| switch (n) {
        .num => |v| try out.append(arena, v),
        .list => |l| try flatten(arena, l, out),
    };
}

fn write(w: *std.Io.Writer, flat: []const i64, dims: []const usize, at: *usize) !void {
    if (dims.len == 0) {
        try w.print("{d}", .{flat[at.*]});
        at.* += 1;
        return;
    }
    try w.writeAll(".{");
    for (0..dims[0]) |k| {
        if (k > 0) try w.writeAll(", ");
        try write(w, flat, dims[1..], at);
    }
    try w.writeAll("}");
}
