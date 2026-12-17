// SPDX-License-Identifier: MIT

//! Translated strings from gettext's `.mo` catalogs.
//!
//! A `.mo` file is a table of original strings, sorted, and a table of
//! their translations, each entry a length and an offset into the file
//! (GNU gettext's "The Format of GNU MO Files"). A message with a
//! context is stored as `context` `\x04` `msgid`; a plural one as
//! `msgid` `\0` `msgid_plural`, its translation the forms joined by
//! `\0`. The translation of the empty string is the header, whose
//! `Plural-Forms: nplurals=N; plural=EXPR;` picks a form for a count:
//! EXPR is C (`?:`, `||`, `&&`, comparisons, `+ - * / %`, `!`, `n`,
//! numbers), as gettext's plural.y parses it.
//!
//! The bytes are untrusted: every length and offset is checked against
//! the file once, in `Catalog.parse`, and the originals must be sorted
//! (lookups are a binary search; the hash table is ignored). The plural
//! expression is parsed into at most `max_nodes` nodes, nested at most
//! `max_depth` deep; one that isn't C or that's too big leaves the
//! English rule (`n != 1`), as GNU gettext does. A division by zero is 0,
//! a form past the catalog's is the first.
//!
//! `load` finds an app's catalog for a locale as gettext does,
//! `<dir>/<name>/LC_MESSAGES/<domain>.mo` with the names `fallbacks`
//! gives: "sr_RS@latin", "sr_RS", "sr@latin", "sr".
//!
//! ponytail: sysdep strings (major revision 1's `<PRIu64>` segments)
//! aren't read, nor the hash table; a script with no glibc modifier name
//! ("zh_Hant") is looked up only by language and territory.
//!
//! Specs: https://www.gnu.org/software/gettext/manual/html_node/MO-Files.html,
//! https://www.gnu.org/software/gettext/manual/html_node/Plural-forms.html,
//! https://www.gnu.org/software/gettext/manual/html_node/Contexts.html.

const std = @import("std");
const locale = @import("locale.zig");
const files = @import("../platform/wayland/files.zig");

const log = std.log.scoped(.core);

/// A malformed catalog: a header, a table or a string outside the file,
/// a string not ended by NUL, originals out of order.
pub const Error = error{Malformed};

/// The largest `.mo` file `load` reads.
pub const max_bytes = 32 << 20;
/// Nodes a plural expression may have.
pub const max_nodes = 128;
/// How deep a plural expression may nest.
pub const max_depth = 32;
/// Plural forms a catalog may have.
pub const max_plurals = 16;

const magic = 0x950412de;

/// A plural expression's node.
const Node = struct {
    op: Op,
    value: u64 = 0,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
};

const Op = enum { n, num, not, mul, div, mod, add, sub, lt, gt, le, ge, eq, ne, @"and", @"or", cond };

/// A plural rule: which form a count takes.
pub const Plural = struct {
    nodes: [max_nodes]Node = undefined,
    len: u8 = 0,
    /// How many forms there are.
    count: u32 = 2,

    /// English's (and gettext's default): one for 1, the other otherwise.
    pub const english: Plural = blk: {
        var p: Plural = .{};
        p.nodes[0] = .{ .op = .n };
        p.nodes[1] = .{ .op = .num, .value = 1 };
        p.nodes[2] = .{ .op = .ne, .a = 0, .b = 1 };
        p.len = 3;
        break :blk p;
    };

    /// Parses `Plural-Forms`' value: "nplurals=2; plural=(n != 1);",
    /// the two fields in either order, as gettext finds them. Null when
    /// it isn't one: a count outside 1..`max_plurals` or not ending at
    /// its `;`, an expression that isn't gettext's C, or one past the
    /// budgets.
    pub fn parse(text: []const u8) ?Plural {
        const count_at = std.mem.indexOf(u8, text, "nplurals") orelse return null;
        var count_text = std.mem.trimStart(u8, text[count_at + "nplurals".len ..], " \t");
        if (count_text.len == 0 or count_text[0] != '=') return null;
        count_text = std.mem.trimStart(u8, count_text[1..], " \t");
        const digits = std.mem.indexOfNone(u8, count_text, "0123456789") orelse count_text.len;
        const count = std.fmt.parseInt(u32, count_text[0..digits], 10) catch return null;
        if (count < 1 or count > max_plurals) return null;
        const after = std.mem.trimStart(u8, count_text[digits..], " \t");
        if (after.len > 0 and after[0] != ';' and after[0] != '\n') return null;
        // "plural=" can't be inside "nplurals=": the "s" comes first.
        const rule_at = std.mem.indexOf(u8, text, "plural=") orelse return null;
        var rest = text[rule_at + "plural=".len ..];
        rest = rest[0 .. std.mem.indexOfAny(u8, rest, ";\n") orelse rest.len];
        var p: Parser = .{ .text = rest, .plural = .{ .count = count } };
        _ = p.expr() catch return null;
        if (p.peek() != .end) return null;
        return p.plural;
    }

    /// The form for `n`, below `count` (one past it is the first).
    pub fn form(p: *const Plural, n: u64) u32 {
        if (p.len == 0) return 0;
        const v = p.eval(p.len - 1, n);
        return if (v < p.count) @intCast(v) else 0;
    }

    fn eval(p: *const Plural, i: u8, n: u64) u64 {
        const d = p.nodes[i];
        return switch (d.op) {
            .n => n,
            .num => d.value,
            .not => @intFromBool(p.eval(d.a, n) == 0),
            .mul => p.eval(d.a, n) *% p.eval(d.b, n),
            .div, .mod => {
                const x = p.eval(d.a, n);
                const y = p.eval(d.b, n);
                if (y == 0) return 0;
                return if (d.op == .div) x / y else x % y;
            },
            .add => p.eval(d.a, n) +% p.eval(d.b, n),
            .sub => p.eval(d.a, n) -% p.eval(d.b, n),
            .lt => @intFromBool(p.eval(d.a, n) < p.eval(d.b, n)),
            .gt => @intFromBool(p.eval(d.a, n) > p.eval(d.b, n)),
            .le => @intFromBool(p.eval(d.a, n) <= p.eval(d.b, n)),
            .ge => @intFromBool(p.eval(d.a, n) >= p.eval(d.b, n)),
            .eq => @intFromBool(p.eval(d.a, n) == p.eval(d.b, n)),
            .ne => @intFromBool(p.eval(d.a, n) != p.eval(d.b, n)),
            .@"and" => @intFromBool(p.eval(d.a, n) != 0 and p.eval(d.b, n) != 0),
            .@"or" => @intFromBool(p.eval(d.a, n) != 0 or p.eval(d.b, n) != 0),
            .cond => if (p.eval(d.a, n) != 0) p.eval(d.b, n) else p.eval(d.c, n),
        };
    }
};

const Token = union(enum) { end, n, num: u64, op: []const u8, bad };

/// gettext's plural.y as recursive descent: `?:` lowest, then `||`,
/// `&&`, `== !=`, `< > <= >=`, `+ -`, `* / %`, `!`.
const Parser = struct {
    text: []const u8,
    at: usize = 0,
    depth: u8 = 0,
    plural: Plural,

    const Bad = error{Bad};

    fn peek(p: *Parser) Token {
        while (p.at < p.text.len and (p.text[p.at] == ' ' or p.text[p.at] == '\t')) p.at += 1;
        if (p.at == p.text.len) return .end;
        const c = p.text[p.at];
        if (c == 'n') return .n;
        if (std.ascii.isDigit(c)) {
            const len = std.mem.indexOfNone(u8, p.text[p.at..], "0123456789") orelse p.text.len - p.at;
            return .{ .num = std.fmt.parseInt(u64, p.text[p.at..][0..len], 10) catch return .bad };
        }
        for ([_][]const u8{ "||", "&&", "==", "!=", "<=", ">=" }) |two| if (std.mem.startsWith(u8, p.text[p.at..], two)) return .{ .op = two };
        if (std.mem.indexOfScalar(u8, "?:<>+-*/%!()", c) != null) return .{ .op = p.text[p.at..][0..1] };
        return .bad;
    }

    fn skip(p: *Parser, t: Token) void {
        p.at += switch (t) {
            .n => 1,
            .num => std.mem.indexOfNone(u8, p.text[p.at..], "0123456789") orelse p.text.len - p.at,
            .op => |o| o.len,
            .end, .bad => 0,
        };
    }

    fn take(p: *Parser, op: []const u8) bool {
        const t = p.peek();
        if (t != .op or !std.mem.eql(u8, t.op, op)) return false;
        p.skip(t);
        return true;
    }

    fn add(p: *Parser, d: Node) Bad!u8 {
        if (p.plural.len == max_nodes) return error.Bad;
        p.plural.nodes[p.plural.len] = d;
        p.plural.len += 1;
        return p.plural.len - 1;
    }

    fn expr(p: *Parser) Bad!u8 {
        if (p.depth == max_depth) return error.Bad;
        p.depth += 1;
        defer p.depth -= 1;
        const c = try p.binary(0);
        if (!p.take("?")) return c;
        const yes = try p.expr();
        if (!p.take(":")) return error.Bad;
        const no = try p.expr();
        return p.add(.{ .op = .cond, .a = c, .b = yes, .c = no });
    }

    const levels = [_][]const struct { []const u8, Op }{
        &.{.{ "||", .@"or" }},
        &.{.{ "&&", .@"and" }},
        &.{ .{ "==", .eq }, .{ "!=", .ne } },
        &.{ .{ "<=", .le }, .{ ">=", .ge }, .{ "<", .lt }, .{ ">", .gt } },
        &.{ .{ "+", .add }, .{ "-", .sub } },
        &.{ .{ "*", .mul }, .{ "/", .div }, .{ "%", .mod } },
    };

    /// Left-associative operators of `levels[level]` and tighter.
    fn binary(p: *Parser, level: usize) Bad!u8 {
        if (level == levels.len) return p.unary();
        var left = try p.binary(level + 1);
        next: while (true) {
            for (levels[level]) |o| if (p.take(o[0])) {
                const right = try p.binary(level + 1);
                left = try p.add(.{ .op = o[1], .a = left, .b = right });
                continue :next;
            };
            return left;
        }
    }

    fn unary(p: *Parser) Bad!u8 {
        if (p.take("!")) {
            if (p.depth == max_depth) return error.Bad;
            p.depth += 1;
            defer p.depth -= 1;
            return p.add(.{ .op = .not, .a = try p.unary() });
        }
        const t = p.peek();
        switch (t) {
            .n => {
                p.skip(t);
                return p.add(.{ .op = .n });
            },
            .num => |v| {
                p.skip(t);
                return p.add(.{ .op = .num, .value = v });
            },
            else => {
                if (!p.take("(")) return error.Bad;
                const e = try p.expr();
                if (!p.take(")")) return error.Bad;
                return e;
            },
        }
    }
};

/// Where header field `name` starts a line of `header`, if it does.
fn fieldAt(header: []const u8, name: []const u8) ?usize {
    if (std.mem.startsWith(u8, header, name)) return 0;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, header, from, name)) |at| : (from = at + 1) {
        if (header[at - 1] == '\n') return at;
    }
    return null;
}

/// A `.mo` catalog over bytes it borrows: they must outlive it and stay
/// unchanged, as its translations are slices of them.
pub const Catalog = struct {
    bytes: []const u8 = "",
    count: u32 = 0,
    originals: u32 = 0,
    translations: u32 = 0,
    big_endian: bool = false,
    plural: Plural = .english,

    /// No catalog: every string as written.
    pub const none: Catalog = .{};

    /// Checks `bytes` and reads its header's plural rule.
    pub fn parse(bytes: []const u8) Error!Catalog {
        if (bytes.len < 28) return error.Malformed;
        var c: Catalog = .{ .bytes = bytes };
        const first = std.mem.readInt(u32, bytes[0..4], .little);
        if (first != magic) {
            if (first != @byteSwap(@as(u32, magic))) return error.Malformed;
            c.big_endian = true;
        }
        if (c.word(4) >> 16 > 1) return error.Malformed; // major revision 0 or 1
        c.count = c.word(8);
        c.originals = c.word(12);
        c.translations = c.word(16);
        const table = @as(u64, c.count) * 8;
        if (c.originals + table > bytes.len or c.translations + table > bytes.len) return error.Malformed;
        var last: ?[]const u8 = null;
        // msgfmt never shares bytes between originals, so theirs total no
        // more than the file: that bounds the scans below (and each
        // lookup's), however a hostile file points them into one blob.
        var scanned: u64 = 0;
        for (0..c.count) |i| {
            for ([_]u32{ c.originals, c.translations }) |t| {
                const end = @as(u64, c.word(t + 8 * i + 4)) + c.word(t + 8 * i);
                if (end >= bytes.len or bytes[@intCast(end)] != 0) return error.Malformed;
            }
            scanned += c.word(c.originals + 8 * i);
            if (scanned > bytes.len) return error.Malformed;
            const key = keyOf(c.string(c.originals, i));
            if (last) |l| if (std.mem.order(u8, l, key) != .lt) return error.Malformed;
            last = key;
        }
        // The header: the empty original's translation, first when sorted.
        if (c.count > 0 and c.string(c.originals, 0).len == 0) {
            const header = c.string(c.translations, 0);
            if (fieldAt(header, "Plural-Forms:")) |at| {
                const line = header[at + "Plural-Forms:".len ..];
                c.plural = Plural.parse(line[0 .. std.mem.indexOfScalar(u8, line, '\n') orelse line.len]) orelse blk: {
                    log.info("gettext: a catalog's plural rule isn't one: English's kept", .{});
                    break :blk .english;
                };
            }
        }
        return c;
    }

    /// `msgid`'s translation, else `msgid` (gettext).
    pub fn tr(c: *const Catalog, msgid: []const u8) []const u8 {
        return c.single(&.{msgid});
    }

    /// `msgid`'s translation in `context`, else `msgid` (pgettext).
    pub fn trc(c: *const Catalog, context: []const u8, msgid: []const u8) []const u8 {
        return c.single(&.{ context, "\x04", msgid });
    }

    /// The form of `msgid`'s translation for `n`, else `msgid` for 1 and
    /// `plural` otherwise (ngettext).
    pub fn trn(c: *const Catalog, msgid: []const u8, plural: []const u8, n: u64) []const u8 {
        return c.forms(&.{msgid}, plural, n);
    }

    /// `trn` in `context` (npgettext).
    pub fn trnc(c: *const Catalog, context: []const u8, msgid: []const u8, plural: []const u8, n: u64) []const u8 {
        return c.forms(&.{ context, "\x04", msgid }, plural, n);
    }

    fn single(c: *const Catalog, key: []const []const u8) []const u8 {
        const i = c.find(key) orelse return key[key.len - 1];
        const t = keyOf(c.string(c.translations, i));
        return if (t.len > 0) t else key[key.len - 1];
    }

    fn forms(c: *const Catalog, key: []const []const u8, plural: []const u8, n: u64) []const u8 {
        const english = if (n == 1) key[key.len - 1] else plural;
        const i = c.find(key) orelse return english;
        var it = std.mem.splitScalar(u8, c.string(c.translations, i), 0);
        for (0..c.plural.form(n)) |_| _ = it.next();
        const t = it.next() orelse return english;
        return if (t.len > 0) t else english;
    }

    /// The index of the original whose key is `key`'s parts joined.
    fn find(c: *const Catalog, key: []const []const u8) ?usize {
        var lo: usize = 0;
        var hi: usize = c.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (orderParts(keyOf(c.string(c.originals, mid)), key)) {
                .eq => return mid,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    fn word(c: *const Catalog, at: u64) u32 {
        return std.mem.readInt(u32, c.bytes[@intCast(at)..][0..4], if (c.big_endian) .big else .little);
    }

    /// Entry `i` of a table, checked by `parse`.
    fn string(c: *const Catalog, table: u32, i: usize) []const u8 {
        const len = c.word(table + 8 * @as(u64, i));
        const at = c.word(table + 8 * @as(u64, i) + 4);
        return c.bytes[at..][0..len];
    }
};

/// `s` against `parts` joined, without joining them.
fn orderParts(s: []const u8, parts: []const []const u8) std.math.Order {
    var rest = s;
    for (parts) |part| {
        const n = @min(rest.len, part.len);
        switch (std.mem.order(u8, rest[0..n], part[0..n])) {
            .eq => {},
            else => |o| return o,
        }
        if (n < part.len) return .lt;
        rest = rest[n..];
    }
    return if (rest.len > 0) .gt else .eq;
}

/// An original as lookups see it: up to its first NUL (a plural's
/// `msgid`), as msgfmt sorts them with strcmp.
fn keyOf(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
}

/// Room for `fallbacks`' names.
pub const Names = struct {
    bytes: [4][24]u8 = undefined,
    list: [4][]const u8 = undefined,
};

/// The catalog names gettext tries for `l`, most specific first:
/// "sr_RS@latin", "sr_RS", "sr@latin", "sr". Written into `out`.
pub fn fallbacks(l: locale.Locale, out: *Names) []const []const u8 {
    var mod: []const u8 = "";
    for (locale.script_modifiers) |m| if (std.mem.eql(u8, l.script.slice(), m[1])) {
        mod = m[0];
    };
    const lang = l.language.slice();
    const terr = l.territory.slice();
    var n: usize = 0;
    const shapes = [_]struct { bool, bool }{ .{ true, true }, .{ true, false }, .{ false, true }, .{ false, false } };
    for (shapes) |shape| {
        if (shape[0] and terr.len == 0) continue;
        if (shape[1] and mod.len == 0) continue;
        // At most 8 + 1 + 4 + 1 + 10 bytes: it fits.
        var w: std.Io.Writer = .fixed(&out.bytes[n]);
        w.print("{s}{s}{s}{s}{s}", .{ lang, if (shape[0]) "_" else "", if (shape[0]) terr else "", if (shape[1]) "@" else "", if (shape[1]) mod else "" }) catch unreachable;
        out.list[n] = w.buffered();
        n += 1;
    }
    return out.list[0..n];
}

/// A catalog `load` read, with its bytes.
pub const Loaded = struct {
    catalog: Catalog,
    /// What `catalog` borrows: read-only.
    bytes: []const u8,

    /// Frees the bytes: the catalog, and every translation it gave, are
    /// gone with them.
    pub fn deinit(l: *Loaded, gpa: std.mem.Allocator) void {
        gpa.free(l.bytes);
        l.* = undefined;
    }
};

/// Reads `<dir>/<name>/LC_MESSAGES/<domain>.mo` for the first of
/// `fallbacks(l)` that is there and well formed; null for none (one
/// malformed is logged at info and passed over).
pub fn load(gpa: std.mem.Allocator, dir: []const u8, domain: []const u8, l: locale.Locale) error{OutOfMemory}!?Loaded {
    var names: Names = .{};
    for (fallbacks(l, &names)) |name| {
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}/LC_MESSAGES/{s}.mo", .{ dir, name, domain }, 0);
        defer gpa.free(path);
        const bytes = try files.read(gpa, path, max_bytes + 1) orelse continue;
        if (bytes.len <= max_bytes) {
            if (Catalog.parse(bytes)) |c| return .{ .catalog = c, .bytes = bytes } else |_| {}
        }
        log.info("gettext: the {s} catalog for {s} is malformed or too big: passed over", .{ domain, name });
        gpa.free(bytes);
    }
    return null;
}

const testing = std.testing;

/// A `.mo` file of `entries` (original, translation), sorted as msgfmt does.
fn buildMo(gpa: std.mem.Allocator, entries: []const [2][]const u8, big_endian: bool) ![]u8 {
    const sorted = try gpa.dupe([2][]const u8, entries);
    defer gpa.free(sorted);
    std.mem.sort([2][]const u8, sorted, {}, struct {
        fn lt(_: void, x: [2][]const u8, y: [2][]const u8) bool {
            return std.mem.order(u8, keyOf(x[0]), keyOf(y[0])) == .lt;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const n: u32 = @intCast(sorted.len);
    const orig: u32 = 28;
    const trans: u32 = orig + 8 * n;
    var data: u32 = trans + 8 * n;
    const endian: std.builtin.Endian = if (big_endian) .big else .little;
    for ([_]u32{ magic, 0, n, orig, trans, 0, data }) |v| try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeTo(u32, v, endian)));
    for (0..2) |side| for (sorted) |e| {
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeTo(u32, @intCast(e[side].len), endian)));
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeTo(u32, data, endian)));
        data += @intCast(e[side].len + 1);
    };
    for (0..2) |side| for (sorted) |e| {
        try out.appendSlice(gpa, e[side]);
        try out.append(gpa, 0);
    };
    return out.toOwnedSlice(gpa);
}

const french_header = "Content-Type: text/plain; charset=UTF-8\nPlural-Forms: nplurals=2; plural=(n > 1);\n";

test "a catalog's strings, with contexts and plurals; what it lacks as written" {
    for ([_]bool{ false, true }) |big| {
        const mo = try buildMo(testing.allocator, &.{
            .{ "", french_header },
            .{ "Open", "Ouvrir" },
            .{ "Close", "Fermer" },
            .{ "menu\x04File", "Fichier" },
            .{ "%d file\x00%d files", "%d fichier\x00%d fichiers" },
            .{ "verb\x04Save\x00Saves", "Enregistrer\x00Enregistrements" },
            .{ "Draft", "" },
            .{ "%d row\x00%d rows", "\x00%d lignes" },
        }, big);
        defer testing.allocator.free(mo);
        const c = try Catalog.parse(mo);
        try testing.expectEqualStrings("Ouvrir", c.tr("Open"));
        try testing.expectEqualStrings("Fermer", c.tr("Close"));
        try testing.expectEqualStrings("Quit", c.tr("Quit"));
        try testing.expectEqualStrings("Clos", c.tr("Clos")); // a prefix of an original
        try testing.expectEqualStrings("Closed", c.tr("Closed"));
        // Empty translations: as written.
        try testing.expectEqualStrings("Draft", c.tr("Draft"));
        try testing.expectEqualStrings("%d row", c.trn("%d row", "%d rows", 1));
        try testing.expectEqualStrings("%d lignes", c.trn("%d row", "%d rows", 2));
        try testing.expectEqualStrings("File", c.tr("File")); // only in a context
        try testing.expectEqualStrings("Fichier", c.trc("menu", "File"));
        try testing.expectEqualStrings("File", c.trc("toolbar", "File"));
        // French: 0 and 1 singular.
        try testing.expectEqualStrings("%d fichier", c.trn("%d file", "%d files", 0));
        try testing.expectEqualStrings("%d fichier", c.trn("%d file", "%d files", 1));
        try testing.expectEqualStrings("%d fichiers", c.trn("%d file", "%d files", 2));
        try testing.expectEqualStrings("Enregistrements", c.trnc("verb", "Save", "Saves", 5));
        try testing.expectEqualStrings("%d dir", c.trn("%d dir", "%d dirs", 1));
        try testing.expectEqualStrings("%d dirs", c.trn("%d dir", "%d dirs", 3));
        // A plural message isn't found as a plain one's translation: its
        // first form is.
        try testing.expectEqualStrings("%d fichier", c.tr("%d file"));
    }
    const none: Catalog = .none;
    try testing.expectEqualStrings("Open", none.tr("Open"));
    try testing.expectEqualStrings("2 files", none.trn("1 file", "2 files", 2));
}

test "plural rules: gettext's expressions, Arabic's six forms, Polish, Russian; malformed ones refused" {
    const arabic = Plural.parse("nplurals=6; plural=n==0 ? 0 : n==1 ? 1 : n==2 ? 2 : n%100>=3 && n%100<=10 ? 3 : n%100>=11 ? 4 : 5;").?;
    try testing.expectEqual(6, arabic.count);
    for ([_][2]u64{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 }, .{ 3, 3 }, .{ 10, 3 }, .{ 103, 3 }, .{ 11, 4 }, .{ 99, 4 }, .{ 100, 5 }, .{ 102, 5 } }) |c|
        try testing.expectEqual(c[1], arabic.form(c[0]));
    const polish = Plural.parse("nplurals=3; plural=(n==1 ? 0 : n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2);").?;
    for ([_][2]u64{ .{ 1, 0 }, .{ 2, 1 }, .{ 4, 1 }, .{ 5, 2 }, .{ 12, 2 }, .{ 22, 1 }, .{ 25, 2 }, .{ 0, 2 } }) |c|
        try testing.expectEqual(c[1], polish.form(c[0]));
    const russian = Plural.parse("nplurals=3; plural=(n%10==1 && n%100!=11 ? 0 : n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2);").?;
    for ([_][2]u64{ .{ 1, 0 }, .{ 21, 0 }, .{ 11, 2 }, .{ 3, 1 }, .{ 13, 2 }, .{ 111, 2 }, .{ 101, 0 } }) |c|
        try testing.expectEqual(c[1], russian.form(c[0]));
    const japanese = Plural.parse("nplurals=1; plural=0;").?;
    try testing.expectEqual(0, japanese.form(7));
    // Every operator, and precedence: * before +, + before <, < before ==.
    const ops = Plural.parse("nplurals=9; plural=!(n - 1) + 2 * n / 2 % 3 - (n < 2) + (n > 5) + (n <= 1) + (n >= 9) == 1 || n == 0;").?;
    _ = ops.form(4);
    try testing.expectEqual(1, ops.form(0));
    try testing.expectEqual(2, (Plural.parse("nplurals=4; plural=1 + 1 * 2 > 2 ? 2 : 3;").?).form(0));
    try testing.expectEqual(7, (Plural.parse("nplurals=8; plural=1 + 2 * 3;").?).form(0));
    const not = Plural.parse("nplurals=2; plural=!n;").?;
    try testing.expectEqual(1, not.form(0));
    try testing.expectEqual(0, not.form(3));
    // A division by zero is 0; a form past the count is the first.
    try testing.expectEqual(0, (Plural.parse("nplurals=3; plural=n / 0;").?).form(5));
    try testing.expectEqual(0, (Plural.parse("nplurals=2; plural=n % 0;").?).form(5));
    try testing.expectEqual(0, (Plural.parse("nplurals=2; plural=n;").?).form(7));
    try testing.expectEqual(1, (Plural.parse("nplurals=2; plural=n;").?).form(1));
    // Not C, unbalanced, empty, out of range, nested too deep, too big.
    for ([_][]const u8{
        "nplurals=2; plural=n !== 1;",
        "nplurals=2; plural=(n != 1;",
        "nplurals=2; plural=n != 1);",
        "nplurals=2; plural=;",
        "nplurals=2; plural=n ? 1;",
        "nplurals=2; plural=x;",
        "nplurals=2; plural=-n;",
        "nplurals=0; plural=0;",
        "nplurals=17; plural=0;",
        "nplurals=two; plural=0;",
        "nplurals 12; plural=0;",
        "nplurals=2; plural=n ? 1 0;",
        "plural=n != 1;",
        "nplurals=2;",
        "nplurals=2; plural=99999999999999999999999;",
    }) |bad| try testing.expectEqual(null, Plural.parse(bad));
    const deep = "nplurals=2; plural=" ++ @as([40]u8, @splat('(')) ++ "n" ++ @as([40]u8, @splat(')')) ++ ";";
    try testing.expectEqual(null, Plural.parse(deep));
    const wide = "nplurals=2; plural=n" ++ @as([200]u8, @splat('+')) ++ ";";
    try testing.expectEqual(null, Plural.parse(wide));
    var big: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&big);
    try w.writeAll("nplurals=2; plural=n");
    for (0..100) |_| try w.writeAll("+n");
    try w.writeAll(";");
    try testing.expectEqual(null, Plural.parse(w.buffered()));
}

test "a header without a plural rule, or a malformed one, keeps English's" {
    for ([_][]const u8{ "Content-Type: text/plain; charset=UTF-8\n", "Plural-Forms: nplurals=2; plural=n ? ;\n" }) |header| {
        const mo = try buildMo(testing.allocator, &.{ .{ "", header }, .{ "a file\x00files", "un fichier\x00des fichiers" } }, false);
        defer testing.allocator.free(mo);
        const c = try Catalog.parse(mo);
        try testing.expectEqualStrings("un fichier", c.trn("a file", "files", 1));
        try testing.expectEqualStrings("des fichiers", c.trn("a file", "files", 0));
    }
    // A translation with fewer forms than the rule: the English.
    const mo = try buildMo(testing.allocator, &.{ .{ "", "Plural-Forms: nplurals=3; plural=n > 2 ? 2 : n;\n" }, .{ "one\x00many", "un\x00deux" } }, false);
    defer testing.allocator.free(mo);
    const c = try Catalog.parse(mo);
    try testing.expectEqualStrings("deux", c.trn("one", "many", 1));
    try testing.expectEqualStrings("many", c.trn("one", "many", 5));
}

test "malformed catalogs: refused, never read past; every prefix and byte flip of a good one is safe" {
    const good = try buildMo(testing.allocator, &.{ .{ "", french_header }, .{ "Open", "Ouvrir" }, .{ "%d file\x00%d files", "%d fichier\x00%d fichiers" } }, false);
    defer testing.allocator.free(good);
    _ = try Catalog.parse(good);
    try testing.expectError(error.Malformed, Catalog.parse(""));
    try testing.expectError(error.Malformed, Catalog.parse(good[0..27]));
    var bad = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(bad);
    bad[0] ^= 1; // magic
    try testing.expectError(error.Malformed, Catalog.parse(bad));
    @memcpy(bad, good);
    bad[6] = 2; // major revision 2
    try testing.expectError(error.Malformed, Catalog.parse(bad));
    @memcpy(bad, good);
    std.mem.writeInt(u32, bad[8..12], 0x40000000, .little); // count past the file
    try testing.expectError(error.Malformed, Catalog.parse(bad));
    @memcpy(bad, good);
    std.mem.writeInt(u32, bad[12..16], 0xfffffff8, .little); // table offset wraps
    try testing.expectError(error.Malformed, Catalog.parse(bad));
    @memcpy(bad, good);
    bad[bad.len - 1] = 'x'; // the last string not ended by NUL
    try testing.expectError(error.Malformed, Catalog.parse(bad));
    // Originals out of order.
    @memcpy(bad, good);
    const t = 28;
    var e1: [8]u8 = bad[t + 8 ..][0..8].*;
    @memcpy(bad[t + 8 ..][0..8], bad[t + 16 ..][0..8]);
    @memcpy(bad[t + 16 ..][0..8], &e1);
    try testing.expectError(error.Malformed, Catalog.parse(bad));
    // Prefixes and flips: an error or a catalog whose lookups stay in it.
    for (0..good.len) |n| if (Catalog.parse(good[0..n])) |c| {
        _ = c.tr("Open");
        _ = c.trn("%d file", "%d files", 2);
    } else |_| {};
    for (0..good.len) |i| for ([_]u8{ 0x01, 0x80, 0xff }) |x| {
        @memcpy(bad, good);
        bad[i] ^= x;
        if (Catalog.parse(bad)) |c| {
            _ = c.tr("Open");
            _ = c.trc("menu", "File");
            _ = c.trn("%d file", "%d files", 2);
        } else |_| {}
    };
}

test "fallbacks: gettext's names, most specific first" {
    var buf: Names = .{};
    const sr = fallbacks(locale.parse("sr_RS@latin").?, &buf);
    try testing.expectEqual(4, sr.len);
    for ([_][]const u8{ "sr_RS@latin", "sr_RS", "sr@latin", "sr" }, sr) |want, got| try testing.expectEqualStrings(want, got);
    const pt = fallbacks(locale.parse("pt_BR.UTF-8").?, &buf);
    try testing.expectEqual(2, pt.len);
    try testing.expectEqualStrings("pt_BR", pt[0]);
    try testing.expectEqualStrings("pt", pt[1]);
    const de = fallbacks(locale.parse("de").?, &buf);
    try testing.expectEqual(1, de.len);
    try testing.expectEqualStrings("de", de[0]);
    // A script with no glibc name: language and territory only.
    const zh = fallbacks(locale.parse("zh_Hant_TW").?, &buf);
    try testing.expectEqual(2, zh.len);
    try testing.expectEqualStrings("zh_TW", zh[0]);
    try testing.expectEqualStrings("zh", zh[1]);
}

test "load: the most specific catalog there, a malformed one passed over, none at all" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const fr = try buildMo(testing.allocator, &.{ .{ "", french_header }, .{ "Open", "Ouvrir" } }, false);
    defer testing.allocator.free(fr);
    try tmp.dir.createDirPath(io, "fr/LC_MESSAGES");
    try tmp.dir.writeFile(io, .{ .sub_path = "fr/LC_MESSAGES/app.mo", .data = fr });
    try tmp.dir.createDirPath(io, "fr_CA/LC_MESSAGES");
    try tmp.dir.writeFile(io, .{ .sub_path = "fr_CA/LC_MESSAGES/app.mo", .data = "not a catalog" });
    // Too big: passed over, whatever it holds.
    const huge = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(huge);
    @memset(huge, 0);
    const big_fr = try buildMo(testing.allocator, &.{ .{ "", french_header }, .{ "Open", "Trop gros" } }, false);
    defer testing.allocator.free(big_fr);
    @memcpy(huge[0..big_fr.len], big_fr);
    try tmp.dir.createDirPath(io, "fr_BE/LC_MESSAGES");
    try tmp.dir.writeFile(io, .{ .sub_path = "fr_BE/LC_MESSAGES/app.mo", .data = huge });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];
    testing.log_level = .err; // its info is expected (#606)
    var got = (try load(testing.allocator, dir, "app", locale.parse("fr_CA").?)).?;
    defer got.deinit(testing.allocator);
    try testing.expectEqualStrings("Ouvrir", got.catalog.tr("Open"));
    var be = (try load(testing.allocator, dir, "app", locale.parse("fr_BE").?)).?;
    defer be.deinit(testing.allocator);
    try testing.expectEqualStrings("Ouvrir", be.catalog.tr("Open"));
    try testing.expectEqual(null, try load(testing.allocator, dir, "app", locale.parse("de_DE").?));
    try testing.expectEqual(null, try load(testing.allocator, dir, "other", locale.parse("fr").?));
}

test "overlapping originals refused: their scans bounded by the file's size" {
    // msgfmt never shares one string between originals: entries pointing
    // into one blob (each a longer suffix, so they sort) would cost every
    // comparison the blob again. Their lengths may total no more than
    // the file.
    const n = 50;
    const blob_len = 200;
    const table = 28;
    const strings = table + 16 * n;
    const size = strings + blob_len + 1 + 1;
    var bytes: [size]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], magic, .little);
    std.mem.writeInt(u32, bytes[8..12], n, .little);
    std.mem.writeInt(u32, bytes[12..16], table, .little);
    std.mem.writeInt(u32, bytes[16..20], table + 8 * n, .little);
    @memset(bytes[strings .. strings + blob_len], 'a');
    const empty = strings + blob_len + 1; // "" for every translation
    for (0..n) |i| {
        const len: u32 = @intCast(blob_len - n + 1 + i); // shortest "a…a" first
        const o = table + 8 * i;
        std.mem.writeInt(u32, bytes[o..][0..4], len, .little);
        std.mem.writeInt(u32, bytes[o + 4 ..][0..4], @intCast(strings + blob_len - len), .little);
        const t = table + 8 * n + 8 * i;
        std.mem.writeInt(u32, bytes[t..][0..4], 0, .little);
        std.mem.writeInt(u32, bytes[t + 4 ..][0..4], empty, .little);
    }
    try testing.expectError(error.Malformed, Catalog.parse(&bytes));
}

test "Plural-Forms as gettext reads it: the count ends at its field, either order, the field at a line's start" {
    try testing.expectEqual(null, Plural.parse("nplurals=2oops; plural=0;"));
    try testing.expect(Plural.parse("nplurals=2 ; plural=(n > 1);") != null);
    // plural= first: French, the first form at 0.
    const fr = Plural.parse("plural=(n > 1); nplurals=2;").?;
    try testing.expectEqual(2, fr.count);
    try testing.expectEqual(0, fr.form(0));
    try testing.expectEqual(1, fr.form(2));
    // Another field naming Plural-Forms: before the real one.
    const mo = try buildMo(testing.allocator, &.{
        .{ "", "X-Notes: see Plural-Forms: below\nPlural-Forms: nplurals=2; plural=(n > 1);\n" },
        .{ "a file\x00files", "un fichier\x00des fichiers" },
    }, false);
    defer testing.allocator.free(mo);
    const c = try Catalog.parse(mo);
    try testing.expectEqualStrings("un fichier", c.trn("a file", "files", 0));
}
