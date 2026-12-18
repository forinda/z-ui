// SPDX-License-Identifier: MIT

//! A PDF file's structure: where each object is (the cross-reference
//! table or stream, incremental updates through `/Prev`, objects packed
//! in object streams), the trailer, objects looked up on demand, stream
//! data decoded, and the page tree flattened with inherited attributes.
//! A missing or broken cross-reference is rebuilt by scanning the file
//! for objects, as viewers do.
//!
//! Spec: ISO 32000-1 (PDF 1.7), 7.5 File structure, 7.7.3 Page tree.
//!
//! Untrusted input: every offset and count is checked; lookups nest at
//! most `max_nesting` deep and loops (an xref `/Prev` chain, a page tree
//! that contains itself) are cut; decoded streams are held to a limit.

const File = @This();

const std = @import("std");
const icc = @import("../icc.zig");
const syntax = @import("syntax.zig");
const filters = @import("filters.zig");
const crypt_mod = @import("crypt.zig");
const test_pdf = @import("test_pdf.zig");
const testing = std.testing;

const Object = syntax.Object;
const Dict = syntax.Dict;
const Ref = syntax.Ref;
const Token = syntax.Token;

/// Why a file couldn't be read.
pub const Error = error{
    /// No `%PDF-` header near the start.
    NotPdf,
    /// The structure is broken past repair.
    Malformed,
    /// The file ends where more was expected.
    End,
    /// Encrypted, and not with the Standard handler and an empty user
    /// password (`crypt.zig`).
    Encrypted,
    /// A filter or feature not implemented.
    Unsupported,
    /// A decoded stream over its limit.
    TooLarge,
} || std.mem.Allocator.Error;

/// How much `open` takes on.
pub const Options = struct {
    /// Most objects in the cross-reference.
    max_objects: usize = 1 << 22,
    /// Most bytes a cross-reference or object stream decodes to.
    max_stream: usize = 64 << 20,
    /// Most bytes decoded into the file's own memory, all told: cross-
    /// references, object streams, fonts, glyph procedures.
    max_kept: usize = 256 << 20,
};

/// Most lookups inside each other (a stream's length inside an object
/// stream inside ...); also the most references followed in a chain.
pub const max_nesting = 16;
/// Most pages read.
pub const max_pages = 1 << 20;

/// Where an object is: at an offset (with its generation), packed in an
/// object stream (generation 0), or freed by the newest section listing it.
const Entry = union(enum) {
    offset: struct { at: usize, gen: u16 = 0 },
    packed_obj: struct { stream: u32, index: u32 },
    free,

    fn gen(e: Entry) ?u16 {
        return switch (e) {
            .offset => |o| o.gen,
            .packed_obj => 0,
            .free => null,
        };
    }
};

const ObjStm = struct { data: []const u8, first: usize, pairs: []const [2]u64 };

a: std.mem.Allocator,
bytes: []const u8,
opts: Options,
/// Where the header starts: offsets may count from it.
header: usize,
entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
/// The newest trailer (or xref stream dictionary).
trailer: Dict = .{},
cache: std.AutoHashMapUnmanaged(u32, Object) = .empty,
objstms: std.AutoHashMapUnmanaged(u32, ?ObjStm) = .empty,
/// Bytes decoding may still put in the file's own memory
/// (`Options.max_kept`).
kept_left: usize = 0,
/// Bytes decoding may still put elsewhere: while a page runs, what's
/// left of its budget (`beginPage`); otherwise no limit.
page_left: usize = std.math.maxInt(usize),
nesting: u8 = 0,
/// ICC profiles' transforms by stream object (null: one that doesn't
/// read), made once (`colorspace`).
profiles: std.AutoHashMapUnmanaged(u32, ?*const icc.Transform) = .empty,
/// An encrypted file's handler: every object read is decrypted.
crypt: ?crypt_mod.Handler = null,
/// The `Encrypt` dictionary's object, which isn't encrypted.
crypt_num: ?u32 = null,
/// The `Encrypt` dictionary itself, kept past a rebuilt trailer (its
/// crypt filters name the methods of streams' own `/Crypt` filters).
crypt_dict: ?Dict = null,

/// Reads `bytes`' structure. Allocates with `a`, an arena the caller
/// frees with everything read from the file; `bytes` must outlive it.
pub fn open(a: std.mem.Allocator, bytes: []const u8, opts: Options) Error!File {
    const header = std.mem.indexOf(u8, bytes[0..@min(bytes.len, 1024)], "%PDF-") orelse return error.NotPdf;
    var f: File = .{ .a = a, .bytes = bytes, .opts = opts, .header = header, .kept_left = opts.max_kept };
    // A section that won't load leaves the index incomplete (an older
    // revision's objects missing): rebuilt then, even with a catalog.
    const complete = if (f.readXrefs()) true else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
    // An Encrypt dictionary the incomplete index lacks may still be in
    // the file: given up on only once the index is rebuilt.
    f.setUpCrypt() catch |e| if (complete or e != error.Encrypted) return e;
    if (!complete or !try f.usable()) {
        try f.rebuild();
        const had = f.crypt != null;
        try f.setUpCrypt();
        // Object streams scanned before the handler was known were read
        // as ciphertext: scanned again.
        if (!had and f.crypt != null) try f.rebuild();
        if (!try f.usable()) return error.Malformed;
    }
    return f;
}

/// Reads the trailer's `Encrypt` dictionary, if any, into the handler
/// every object read after is decrypted with.
fn setUpCrypt(f: *File) Error!void {
    if (f.crypt != null) return;
    const e = f.trailer.get("Encrypt") orelse return;
    const enc = try f.dictOf(e) orelse return error.Encrypted;
    const id: []const u8 = switch (try f.resolve(f.trailer.get("ID") orelse .null)) {
        .array => |arr| if (arr.len > 0 and arr[0] == .string) arr[0].string else "",
        else => "",
    };
    f.crypt = crypt_mod.Handler.init(enc, id) catch return error.Encrypted;
    f.crypt_dict = enc;
    if (e == .ref) f.crypt_num = e.ref.num;
    // What was read on the way here was read as it is: read again.
    f.cache.clearRetainingCapacity();
    f.objstms.clearRetainingCapacity();
}

/// `o`, object `ref`, with its strings and stream decrypted.
fn decrypted(f: *File, o: Object, ref: Ref) Error!Object {
    const h = &(f.crypt orelse return o);
    if (f.crypt_num == ref.num) return o;
    return switch (o) {
        .string => |x| .{ .string = try f.decryptBytes(h, ref, x, false) },
        .array => |arr| blk: {
            const out = try f.a.alloc(Object, arr.len);
            for (arr, out) |x, *y| y.* = try f.decrypted(x, ref);
            break :blk .{ .array = out };
        },
        .dict => |d| .{ .dict = try f.decryptedDict(d, ref) },
        .stream => |st| blk: {
            const d = try f.decryptedDict(st.dict, ref);
            // Metadata left in the clear, or a stream naming the
            // Identity crypt filter, stays as it is.
            const t = st.dict.get("Type");
            const own = try f.streamCrypt(st.dict);
            const clear = (!h.metadata and t != null and t.? == .name and std.mem.eql(u8, t.?.name, "Metadata")) or (own != null and own.? == .none);
            var with = h.*;
            if (own) |m| with.streams = m;
            break :blk .{ .stream = .{ .dict = d, .data = if (clear) st.data else try f.decryptBytes(&with, ref, st.data, true) } };
        },
        else => o,
    };
}

/// `data` decrypted into the file's memory, charged to its budget
/// (`Options.max_kept`): past it, `TooLarge` (the object reads as null).
fn decryptBytes(f: *File, h: *const crypt_mod.Handler, ref: Ref, data: []const u8, stream: bool) Error![]const u8 {
    // Identity: the bytes as they are, nothing made to charge.
    if ((if (stream) h.streams else h.strings) == .none) return data;
    if (data.len > f.kept_left) return error.TooLarge;
    f.kept_left -= data.len;
    return h.decrypt(f.a, ref, data, stream);
}

fn decryptedDict(f: *File, d: Dict, ref: Ref) Error!Dict {
    const values = try f.a.alloc(Object, d.values.len);
    for (d.values, values) |x, *y| y.* = try f.decrypted(x, ref);
    return .{ .keys = d.keys, .values = values };
}

/// A stream's own crypt filter (`/Crypt` among its filters): its
/// method, `none` for Identity (named, or by default); null: none named.
fn streamCrypt(f: *File, d: Dict) Error!?crypt_mod.Method {
    // Each entry as what it points at, as `decode` reads them.
    const names = try f.resolve(d.get("Filter") orelse return null);
    const parms: ?Object = if (d.get("DecodeParms") orelse d.get("DP")) |o| try f.resolve(o) else null;
    const p: ?Object = switch (names) {
        .name => |n| if (std.mem.eql(u8, n, "Crypt")) parms else return null,
        .array => |arr| for (arr, 0..) |n_ref, i| {
            const n = try f.resolve(n_ref);
            if (n == .name and std.mem.eql(u8, n.name, "Crypt")) break if (parms) |ps| (if (ps == .array and i < ps.array.len) try f.resolve(ps.array[i]) else null) else null;
        } else return null,
        else => return null,
    };
    const name: ?Object = if (p) |x| (if (x == .dict) (if (x.dict.get("Name")) |nm| try f.resolve(nm) else null) else null) else null;
    if (name == null or name.? != .name) return .none;
    const enc = f.crypt_dict orelse try f.dictOf(f.trailer.get("Encrypt") orelse return .none) orelse return .none;
    // One the handler doesn't name: the document's own method.
    return crypt_mod.methodNamed(enc, name.?.name) catch null;
}

/// Whether the trailer leads to a catalog.
fn usable(f: *File) Error!bool {
    const root = f.trailer.get("Root") orelse return false;
    return (try f.resolve(root)) == .dict;
}

fn int(o: ?Object) ?i64 {
    return switch (o orelse return null) {
        .integer => |i| i,
        else => null,
    };
}

fn readXrefs(f: *File) Error!void {
    const tail_at = f.bytes.len -| 4096;
    const sx = std.mem.lastIndexOf(u8, f.bytes[tail_at..], "startxref") orelse return error.Malformed;
    var p: syntax.Parser = .{ .s = f.bytes, .i = tail_at + sx + "startxref".len, .a = f.a };
    const t = try p.token();
    if (t != .integer or t.integer < 0) return error.Malformed;
    var off: u64 = @intCast(t.integer);
    var seen: [64]u64 = undefined;
    var n: usize = 0;
    while (n < seen.len) {
        for (seen[0..n]) |s| if (s == off) return;
        seen[n] = off;
        n += 1;
        const trailer = try f.section(off);
        if (n == 1) f.trailer = trailer;
        if (int(trailer.get("XRefStm"))) |x| if (x >= 0) {
            _ = f.section(@intCast(x)) catch |e| if (e == error.OutOfMemory) return e;
        };
        const prev = int(trailer.get("Prev")) orelse return;
        if (prev < 0) return;
        off = @intCast(prev);
    }
}

/// Reads one cross-reference section (a table and its trailer, or an
/// xref stream) at `off`, adding the entries not already known (newer
/// sections are read first). Returns its trailer.
fn section(f: *File, off_in: u64) Error!Dict {
    // Offsets count from the file's start, or from a header after junk.
    var off = off_in;
    if (off >= f.bytes.len) return error.Malformed;
    if (f.header > 0 and !std.mem.startsWith(u8, f.bytes[@intCast(off)..], "xref") and off + f.header < f.bytes.len) {
        var probe: syntax.Parser = .{ .s = f.bytes, .i = @intCast(off), .a = f.a };
        const tk = probe.token() catch Token.array_open;
        if (tk != .integer) off += f.header;
    }
    var p: syntax.Parser = .{ .s = f.bytes, .i = @intCast(off), .a = f.a };
    p.skip();
    if (std.mem.startsWith(u8, f.bytes[p.i..], "xref")) {
        p.i += 4;
        while (true) {
            const t = try p.token();
            if (t == .keyword and std.mem.eql(u8, t.keyword, "trailer")) {
                const d = try p.object();
                return if (d == .dict) d.dict else error.Malformed;
            }
            const count = try p.token();
            if (t != .integer or count != .integer or t.integer < 0 or count.integer < 0) return error.Malformed;
            if (count.integer > f.bytes.len / 6) return error.Malformed;
            for (0..@intCast(count.integer)) |k| {
                const o = try p.token();
                const g = try p.token();
                const kind = try p.token();
                if (o != .integer or g != .integer or kind != .keyword) return error.Malformed;
                const num = std.math.cast(u32, t.integer + @as(i64, @intCast(k))) orelse return error.Malformed;
                if (std.mem.eql(u8, kind.keyword, "n") and o.integer > 0) {
                    const gen = std.math.cast(u16, g.integer) orelse continue;
                    try f.put(num, .{ .offset = .{ .at = @intCast(o.integer), .gen = gen } });
                } else if (std.mem.eql(u8, kind.keyword, "f")) try f.put(num, .free);
            }
        }
    }
    const obj = (try f.indirectAt(&p)).object;
    if (obj != .stream) return error.Malformed;
    const d = obj.stream.dict;
    const w_arr = (try f.resolve(d.get("W") orelse return error.Malformed));
    if (w_arr != .array or w_arr.array.len != 3) return error.Malformed;
    var w: [3]usize = undefined;
    for (&w, w_arr.array) |*x, v| {
        const i = int(v) orelse return error.Malformed;
        if (i < 0 or i > 8) return error.Malformed;
        x.* = @intCast(i);
    }
    const row = w[0] + w[1] + w[2];
    if (row == 0) return error.Malformed;
    const data = (try f.decode(f.a, obj.stream, f.opts.max_stream)).data;
    const size = int(d.get("Size")) orelse return error.Malformed;
    var index: []const Object = &.{ .{ .integer = 0 }, .{ .integer = size } };
    if (d.get("Index")) |ix| {
        const r = try f.resolve(ix);
        if (r == .array) index = r.array;
    }
    var at: usize = 0;
    var k: usize = 0;
    while (k + 1 < index.len) : (k += 2) {
        const start = int(index[k]) orelse return error.Malformed;
        const count = int(index[k + 1]) orelse return error.Malformed;
        if (start < 0 or count < 0) return error.Malformed;
        for (0..@intCast(count)) |j| {
            if (at + row > data.len) return d;
            const fields = [3]u64{ be(data[at..][0..w[0]]), be(data[at + w[0] ..][0..w[1]]), be(data[at + w[0] + w[1] ..][0..w[2]]) };
            at += row;
            const typ = if (w[0] == 0) 1 else fields[0];
            const num = std.math.cast(u32, start + @as(i64, @intCast(j))) orelse return error.Malformed;
            switch (typ) {
                0 => try f.put(num, .free),
                1 => if (fields[1] > 0) try f.put(num, .{ .offset = .{ .at = @intCast(@min(fields[1], f.bytes.len)), .gen = std.math.cast(u16, fields[2]) orelse continue } }),
                2 => try f.put(num, .{ .packed_obj = .{ .stream = std.math.cast(u32, fields[1]) orelse continue, .index = std.math.cast(u32, fields[2]) orelse continue } }),
                else => {},
            }
        }
    }
    return d;
}

fn be(b: []const u8) u64 {
    var v: u64 = 0;
    for (b) |x| v = v << 8 | x;
    return v;
}

/// Adds an entry unless the object is already known.
fn put(f: *File, num: u32, e: Entry) Error!void {
    if (f.entries.count() >= f.opts.max_objects) return error.Malformed;
    const gop = try f.entries.getOrPut(f.a, num);
    if (!gop.found_existing) gop.value_ptr.* = e;
}

/// The indirect object at `p`, a stream's length followed if it's a
/// reference (an object read before the stream's data).
fn indirectAt(f: *File, p: *syntax.Parser) Error!syntax.Indirect {
    const h = try p.indirectHead();
    var len: ?i64 = null;
    if (h.stream) if (h.object.dict.get("Length")) |l| if (l == .ref) {
        len = int(try f.get(l.ref));
    };
    return p.indirectEnd(h, len);
}

/// A reference to object `num` at the generation the index has.
fn refTo(f: *File, num: u32) Ref {
    const e = f.entries.get(num) orelse return .{ .num = num, .gen = 0 };
    return .{ .num = num, .gen = e.gen() orelse 0 };
}

/// Object `ref` (null if missing, freed, of another generation, or broken).
pub fn get(f: *File, ref: Ref) Error!Object {
    // The generation must be the entry's: a reused number's old
    // references find nothing, as do freed objects.
    const e = f.entries.get(ref.num) orelse return .null;
    if (e.gen() != ref.gen) return .null;
    if (f.cache.get(ref.num)) |o| return o;
    if (f.nesting >= max_nesting) return .null;
    f.nesting += 1;
    defer f.nesting -= 1;
    const o: Object = switch (e) {
        .free => unreachable,
        .offset => |off| f.readAt(off.at, ref) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .null,
        },
        .packed_obj => |pk| f.readPacked(pk.stream, pk.index, ref.num) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .null,
        },
    };
    try f.cache.put(f.a, ref.num, o);
    return o;
}

fn readAt(f: *File, off: usize, ref: Ref) Error!Object {
    for ([_]usize{ off, off + f.header }) |at| {
        if (at >= f.bytes.len) continue;
        var p: syntax.Parser = .{ .s = f.bytes, .i = at, .a = f.a };
        const r = f.indirectAt(&p) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (r.ref.num == ref.num and r.ref.gen == ref.gen) return f.decrypted(r.object, ref);
        if (f.header == 0) break;
    }
    return error.Malformed;
}

/// Whether the object `num` at `at` is an object stream: its
/// dictionary read as it is, neither decrypted nor kept (a dictionary's
/// names aren't encrypted).
fn isObjStm(f: *File, at: usize, num: u32) Error!bool {
    var p: syntax.Parser = .{ .s = f.bytes, .i = at, .a = f.a };
    const r = f.indirectAt(&p) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    if (r.ref.num != num or r.object != .stream) return false;
    const t = r.object.stream.dict.get("Type") orelse return false;
    return t == .name and std.mem.eql(u8, t.name, "ObjStm");
}

fn objStm(f: *File, stm: u32) Error!?ObjStm {
    if (f.objstms.get(stm)) |o| return o;
    try f.objstms.put(f.a, stm, null); // a loop back here finds nothing
    const o = try f.get(.{ .num = stm, .gen = 0 });
    if (o != .stream) return null;
    const data = (f.decode(f.a, o.stream, f.opts.max_stream) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    }).data;
    const n = int(o.stream.dict.get("N")) orelse return null;
    const first = int(o.stream.dict.get("First")) orelse return null;
    // Each pair takes four bytes or so ("1 0 "): no more than fit before `first`.
    if (n < 0 or first < 0 or first > data.len or n > @divFloor(first + 1, 4)) return null;
    var p: syntax.Parser = .{ .s = data[0..@intCast(first)], .a = f.a };
    const pairs = try f.a.alloc([2]u64, @intCast(n));
    for (pairs) |*pair| {
        const num = p.token() catch return null;
        const at = p.token() catch return null;
        if (num != .integer or at != .integer or num.integer < 0 or at.integer < 0) return null;
        pair.* = .{ @intCast(num.integer), @intCast(at.integer) };
    }
    const s: ObjStm = .{ .data = data, .first = @intCast(first), .pairs = pairs };
    try f.objstms.put(f.a, stm, s);
    return s;
}

fn readPacked(f: *File, stm: u32, index: u32, num: u32) Error!Object {
    const s = try f.objStm(stm) orelse return error.Malformed;
    // The pair at `index`, or else the one for `num`.
    const pair = if (index < s.pairs.len and s.pairs[index][0] == num) s.pairs[index] else for (s.pairs) |pr| {
        if (pr[0] == num) break pr;
    } else return error.Malformed;
    const at = s.first + pair[1];
    if (at >= s.data.len) return error.Malformed;
    var p: syntax.Parser = .{ .s = s.data, .i = at, .a = f.a };
    return p.object();
}

/// `o`, with references followed (null for a missing object or a chain
/// longer than `max_nesting`).
pub fn resolve(f: *File, o: Object) Error!Object {
    var x = o;
    var hops: usize = 0;
    while (x == .ref) : (hops += 1) {
        if (hops == max_nesting) return .null;
        x = try f.get(x.ref);
    }
    return x;
}

/// A dictionary, or a stream's: null for anything else.
pub fn dictOf(f: *File, o: ?Object) Error!?Dict {
    return switch (try f.resolve(o orelse return null)) {
        .dict => |d| d,
        .stream => |s| s.dict,
        else => null,
    };
}

/// Gives a page `budget` bytes to decode into memory other than the
/// file's own, until `endPage`.
pub fn beginPage(f: *File, budget: usize) void {
    f.page_left = budget;
}

/// Ends the page budget `beginPage` set.
pub fn endPage(f: *File) void {
    f.page_left = std.math.maxInt(usize);
}

/// A stream's data with its filters undone, up to `limit` bytes,
/// allocated with `a` (the file's arena, or one of the caller's), and
/// counted against that memory's budget (`kept_left`, `page_left`).
pub fn decode(f: *File, a: std.mem.Allocator, s: syntax.Stream, limit: usize) Error!filters.Decoded {
    var list: std.ArrayList(filters.Filter) = .empty;
    const names = if (s.dict.get("Filter")) |x| try f.resolve(x) else Object.null;
    const parms = if (s.dict.get("DecodeParms") orelse s.dict.get("DP")) |x| try f.resolve(x) else Object.null;
    switch (names) {
        .name => |n| if (!std.mem.eql(u8, n, "Crypt")) try list.append(a, .{ .name = n, .parms = try f.dictOf(parms) orelse .{} }),
        .array => |arr| for (arr, 0..) |x, i| {
            const n = try f.resolve(x);
            if (n != .name) return error.Malformed;
            // Decryption is done as the object is read.
            if (std.mem.eql(u8, n.name, "Crypt")) continue;
            const pm: ?Object = if (parms == .array and i < parms.array.len) parms.array[i] else null;
            try list.append(a, .{ .name = n.name, .parms = try f.dictOf(pm) orelse .{} });
        },
        .null => {},
        else => return error.Malformed,
    }
    const kept = a.ptr == f.a.ptr and a.vtable == f.a.vtable;
    const left = if (kept) &f.kept_left else &f.page_left;
    // Every buffer the filters make is charged, the middle stages' and a
    // failed stage's too. Data with no filters is the file's own bytes:
    // held to `limit`, it costs nothing.
    return filters.decodeBudgeted(a, s.data, list.items, limit, left);
}

/// Finds every object by scanning for `N G obj`, the last of each
/// number winning (as updates are appended), then the trailer: the last
/// one with a catalog, or else a catalog found among the objects.
fn rebuild(f: *File) Error!void {
    f.entries.clearRetainingCapacity();
    f.cache.clearRetainingCapacity();
    f.objstms.clearRetainingCapacity();
    f.trailer = .{};
    var found: std.AutoHashMapUnmanaged(u32, struct { at: usize, gen: u16 }) = .empty;
    var from: usize = 0;
    const b = f.bytes;
    while (std.mem.indexOfPos(u8, b, from, "obj")) |at| {
        from = at + 3;
        if (at + 3 < b.len and !syntax.Parser.isSpaceByte(b[at + 3]) and b[at + 3] != '<' and b[at + 3] != '[' and b[at + 3] != '(' and b[at + 3] != '/') continue;
        // Back over "N G ".
        var i = at;
        const back = struct {
            fn spaces(s: []const u8, j: *usize) bool {
                const s0 = j.*;
                while (j.* > 0 and syntax.Parser.isSpaceByte(s[j.* - 1])) j.* -= 1;
                return j.* < s0;
            }
            fn digits(s: []const u8, j: *usize) bool {
                const s0 = j.*;
                while (j.* > 0 and std.ascii.isDigit(s[j.* - 1])) j.* -= 1;
                return j.* < s0;
            }
        };
        if (!back.spaces(b, &i)) continue;
        const gen_end = i;
        if (!back.digits(b, &i)) continue;
        const gen = std.fmt.parseInt(u16, b[i..gen_end], 10) catch continue;
        if (!back.spaces(b, &i)) continue;
        const num_end = i;
        if (!back.digits(b, &i)) continue;
        if (i > 0 and !syntax.Parser.isSpaceByte(b[i - 1]) and b[i - 1] != '>' and b[i - 1] != ')' and b[i - 1] != ']') continue;
        const num = std.fmt.parseInt(u32, b[i..num_end], 10) catch continue;
        if (found.count() >= f.opts.max_objects) break;
        try found.put(f.a, num, .{ .at = i, .gen = gen });
    }
    var it = found.iterator();
    while (it.next()) |e| try f.entries.put(f.a, e.key_ptr.*, .{ .offset = .{ .at = e.value_ptr.at, .gen = e.value_ptr.gen } });
    // Objects packed in object streams, unless found directly.
    var nums: std.ArrayList(u32) = .empty;
    var kit = found.keyIterator();
    while (kit.next()) |k| try nums.append(f.a, k.*);
    for (nums.items) |num| {
        // Only object streams are read whole (decrypted, charged once,
        // kept by `objStm`); the rest are read again from the index.
        if (!try f.isObjStm(found.get(num).?.at, num)) continue;
        const s = try f.objStm(num) orelse continue;
        for (s.pairs, 0..) |pr, idx| {
            const n = std.math.cast(u32, pr[0]) orelse continue;
            if (f.entries.count() >= f.opts.max_objects) break;
            const gop = try f.entries.getOrPut(f.a, n);
            if (!gop.found_existing) gop.value_ptr.* = .{ .packed_obj = .{ .stream = num, .index = @intCast(idx) } };
        }
    }
    // What was read before the packed objects were known may have missed
    // a /Length among them (cut short at a stray "endstream", or broken):
    // read again from the full index. The object streams themselves stay.
    f.cache.clearRetainingCapacity();
    // The trailer: the last "trailer" dictionary with a Root.
    from = 0;
    while (std.mem.indexOfPos(u8, b, from, "trailer")) |at| {
        from = at + 7;
        var p: syntax.Parser = .{ .s = b, .i = from, .a = f.a };
        const d = p.object() catch continue;
        if (d == .dict and d.dict.get("Root") != null) f.trailer = d.dict;
    }
    if (try f.usable()) return;
    // Else a catalog among the objects (an xref stream's trailer is gone).
    for (nums.items) |num| {
        const o = try f.get(f.refTo(num));
        const d: Dict = switch (o) {
            .dict => |d| d,
            .stream => |s| s.dict,
            else => continue,
        };
        if (d.get("Encrypt") != null and d.get("Root") != null) {
            f.trailer = d;
            return;
        }
        const t = d.get("Type") orelse continue;
        if (t == .name and std.mem.eql(u8, t.name, "Catalog")) {
            const keys = try f.a.dupe([]const u8, &.{"Root"});
            const values = try f.a.dupe(Object, &.{.{ .ref = f.refTo(num) }});
            f.trailer = .{ .keys = keys, .values = values };
            return;
        }
    }
    // Also objects packed in object streams.
    var eit = f.entries.iterator();
    while (eit.next()) |e| {
        if (e.value_ptr.* != .packed_obj) continue;
        const d = try f.dictOf(try f.get(.{ .num = e.key_ptr.*, .gen = 0 })) orelse continue;
        const t = d.get("Type") orelse continue;
        if (t == .name and std.mem.eql(u8, t.name, "Catalog")) {
            const keys = try f.a.dupe([]const u8, &.{"Root"});
            const values = try f.a.dupe(Object, &.{.{ .ref = .{ .num = e.key_ptr.*, .gen = 0 } }});
            f.trailer = .{ .keys = keys, .values = values };
            return;
        }
    }
}

/// A page: its dictionary, and what it inherits from the tree above it.
pub const Page = struct {
    dict: Dict,
    resources: Dict,
    /// The page's box (x0, y0, x1, y1), in default user space units.
    media: [4]f64,
    /// The part shown (within `media`).
    crop: [4]f64,
    /// Clockwise turn when shown: 0, 90, 180 or 270.
    rotate: u16,
};

const Inherited = struct { resources: ?Dict = null, media: ?[4]f64 = null, crop: ?[4]f64 = null, rotate: ?i64 = null };

/// The pages, in order.
pub fn pages(f: *File) Error![]const Page {
    const cat = try f.dictOf(f.trailer.get("Root")) orelse return error.Malformed;
    var out: std.ArrayList(Page) = .empty;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try f.walk(cat.get("Pages") orelse return error.Malformed, .{}, 0, &seen, &out);
    return out.items;
}

fn walk(f: *File, node: Object, inh_in: Inherited, depth: usize, seen: *std.AutoHashMapUnmanaged(u32, void), out: *std.ArrayList(Page)) Error!void {
    if (depth > 64 or out.items.len >= max_pages) return;
    if (node == .ref) {
        const gop = try seen.getOrPut(f.a, node.ref.num);
        if (gop.found_existing) return;
    }
    const d = try f.dictOf(node) orelse return;
    var inh = inh_in;
    if (try f.dictOf(d.get("Resources"))) |r| inh.resources = r;
    if (try f.rect(d.get("MediaBox"))) |r| inh.media = r;
    if (try f.rect(d.get("CropBox"))) |r| inh.crop = r;
    if (d.get("Rotate")) |r| if (int(try f.resolve(r))) |v| {
        inh.rotate = v;
    };
    const kids = if (d.get("Kids")) |k| try f.resolve(k) else Object.null;
    if (kids == .array) {
        for (kids.array) |k| try f.walk(k, inh, depth + 1, seen, out);
        return;
    }
    const media = inh.media orelse .{ 0, 0, 612, 792 };
    const rot: i64 = @mod(@divFloor(inh.rotate orelse 0, 90), 4) * 90;
    try out.append(f.a, .{
        .dict = d,
        .resources = inh.resources orelse .{},
        .media = media,
        .crop = if (inh.crop) |c| intersect(c, media) else media,
        .rotate = @intCast(rot),
    });
}

/// A rectangle array, its corners put in order; null if it isn't one.
pub fn rect(f: *File, o: ?Object) Error!?[4]f64 {
    const arr = try f.resolve(o orelse return null);
    if (arr != .array or arr.array.len != 4) return null;
    var v: [4]f64 = undefined;
    for (&v, arr.array) |*x, e| {
        x.* = (try f.resolve(e)).number() orelse return null;
        if (!std.math.isFinite(x.*)) return null;
    }
    return .{ @min(v[0], v[2]), @min(v[1], v[3]), @max(v[0], v[2]), @max(v[1], v[3]) };
}

fn intersect(a: [4]f64, b: [4]f64) [4]f64 {
    const r = [4]f64{ @max(a[0], b[0]), @max(a[1], b[1]), @min(a[2], b[2]), @min(a[3], b[3]) };
    return if (r[2] > r[0] and r[3] > r[1]) r else b;
}

fn testFile(arena: *std.heap.ArenaAllocator, o: test_pdf.Options) !File {
    const bytes = try test_pdf.build(arena.allocator(), o);
    return open(arena.allocator(), bytes, .{});
}

const three_pages = [_][]const u8{
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 3 /MediaBox [0 0 612 792] /Resources << /Font << /F1 7 0 R >> >> >>",
    "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
    "<< /Type /Pages /Parent 2 0 R /Kids [5 0 R] /Count 2 /Rotate 90 >>",
    "<< /Type /Page /Parent 4 0 R /MediaBox [0 0 200 100] /CropBox [10 10 190 90] /Resources << >> >>",
    "<< /Length 8 0 R >>\nstream\nBT ET\nendstream",
    "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    "5",
};

test "a classic xref: objects, references followed, a stream with an indirect length" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &three_pages });
    const cat = (try f.resolve(f.trailer.get("Root").?)).dict;
    try testing.expectEqualStrings("Catalog", cat.get("Type").?.name);
    const s = (try f.get(.{ .num = 6, .gen = 0 })).stream;
    try testing.expectEqualStrings("BT ET", s.data);
    try testing.expectEqualStrings("BT ET", (try f.decode(f.a, s, 1 << 20)).data);
    try testing.expectEqual(Object.null, try f.get(.{ .num = 99, .gen = 0 }));
}

test "pages: flattened in order, attributes inherited" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &three_pages });
    const ps = try f.pages();
    try testing.expectEqual(2, ps.len);
    try testing.expectEqual([4]f64{ 0, 0, 612, 792 }, ps[0].media);
    try testing.expectEqual(ps[0].media, ps[0].crop);
    try testing.expectEqual(0, ps[0].rotate);
    try testing.expect(ps[0].resources.get("Font") != null);
    try testing.expectEqual([4]f64{ 0, 0, 200, 100 }, ps[1].media);
    try testing.expectEqual([4]f64{ 10, 10, 190, 90 }, ps[1].crop);
    try testing.expectEqual(90, ps[1].rotate);
    try testing.expect(ps[1].resources.get("Font") == null); // its own
}

test "what the document keeps decoded is budgeted; a page's own decoding apart" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &.{
        "<< /Type /Catalog /Pages 3 0 R >>",
        "<< /Filter /ASCIIHexDecode /Length 9 >>\nstream\n41424344>\nendstream",
    } });
    f.kept_left = 6;
    const s = (try f.get(.{ .num = 2, .gen = 0 })).stream;
    try testing.expectEqualStrings("ABCD", (try f.decode(f.a, s, 1 << 20)).data);
    try testing.expectError(error.TooLarge, f.decode(f.a, s, 1 << 20));
    var page: std.heap.ArenaAllocator = .init(testing.allocator);
    defer page.deinit();
    f.beginPage(5);
    try testing.expectEqualStrings("ABCD", (try f.decode(page.allocator(), s, 1 << 20)).data);
    try testing.expectError(error.TooLarge, f.decode(page.allocator(), s, 1 << 20));
    f.endPage();
    try testing.expectEqualStrings("ABCD", (try f.decode(page.allocator(), s, 1 << 20)).data);
}

test "an xref stream, objects in an object stream" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &three_pages, .xref_stream = true, .object_stream = true });
    try testing.expectEqualStrings("Helvetica", (try f.get(.{ .num = 7, .gen = 0 })).dict.get("BaseFont").?.name);
    try testing.expectEqual(2, (try f.pages()).len);
    try testing.expectEqualStrings("BT ET", (try f.get(.{ .num = 6, .gen = 0 })).stream.data);
}

test "an incremental update replaces objects" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &three_pages, .update = &.{.{ .num = 7, .body = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>" }} });
    try testing.expectEqualStrings("Courier", (try f.get(.{ .num = 7, .gen = 0 })).dict.get("BaseFont").?.name);
    try testing.expectEqual(2, (try f.pages()).len);
}

test "a broken xref is rebuilt by scanning" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &three_pages, .broken_xref = true });
    try testing.expectEqual(2, (try f.pages()).len);
    // Objects in an object stream are found too.
    var g = try testFile(&arena, .{ .objects = &three_pages, .xref_stream = true, .object_stream = true, .broken_xref = true });
    try testing.expectEqual(2, (try g.pages()).len);
    try testing.expectEqualStrings("Helvetica", (try g.get(.{ .num = 7, .gen = 0 })).dict.get("BaseFont").?.name);
}

test "loops are cut: a page tree containing itself, a /Prev chain, references to themselves" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [2 0 R 3 0 R 2 0 R] >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "4 0 R",
    } });
    try testing.expectEqual(1, (try f.pages()).len);
    try testing.expectEqual(Object.null, try f.resolve(.{ .ref = .{ .num = 4, .gen = 0 } }));
    // An xref whose /Prev is itself (its real offset, not the header's).
    const bytes = try test_pdf.build(arena.allocator(), .{ .objects = &three_pages });
    const xref_at = std.mem.lastIndexOf(u8, bytes, "xref\n0 ").?;
    const prev = try std.fmt.allocPrint(arena.allocator(), "trailer\n<< /Prev {d} /Size", .{xref_at});
    const loop = try std.mem.replaceOwned(u8, arena.allocator(), bytes, "trailer\n<< /Size", prev);
    var g = try open(arena.allocator(), loop, .{});
    try testing.expectEqual(2, (try g.pages()).len);
}

test "not PDF, encrypted, or garbage: errors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.NotPdf, open(a, "hello", .{}));
    try testing.expectError(error.Malformed, open(a, "%PDF-1.4\nnothing here", .{}));
    const bytes = try test_pdf.build(a, .{ .objects = &three_pages });
    const enc = try std.mem.replaceOwned(u8, a, bytes, "trailer\n<< /Size", "trailer\n<< /Encrypt << /Filter /Standard >> /Size");
    try testing.expectError(error.Encrypted, open(a, enc, .{}));
}

test "an update whose older section won't load: the index rebuilt before the Encrypt dictionary is given up on" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = @embedFile("../testdata/pdf/aes128.pdf");
    // An update naming only object 9, its trailer's Prev past the end:
    // the objects before it, the Encrypt dictionary too, missing.
    const obj_at = base.len + 1;
    const head = try std.fmt.allocPrint(a, "{s}\n9 0 obj\nnull\nendobj\n", .{base});
    const xref_at = head.len;
    const bytes = try std.fmt.allocPrint(a, "{s}xref\n0 1\n0000000000 65535 f \n9 1\n{d:0>10} 00000 n \ntrailer\n<< /Size 10 /Root 1 0 R /Encrypt 5 0 R /ID [<8a1f00c3b2d4e5f60718293a4b5c6d7e> <8a1f00c3b2d4e5f60718293a4b5c6d7e>] /Prev 99999999 >>\nstartxref\n{d}\n%%EOF\n", .{ head, obj_at, xref_at });
    var f = try open(a, bytes, .{});
    try testing.expect(f.crypt != null);
    try testing.expect((try f.pages()).len > 0);
}

test "review of #830: an encrypted file's xref rebuilt decrypts nothing more than one that reads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = @embedFile("../testdata/pdf/aes128.pdf");
    const whole = try open(a, base, .{});
    // startxref pointing nowhere: the index rebuilt by scanning, twice
    // (the second pass once the handler is known).
    const at = std.mem.lastIndexOf(u8, base, "startxref").?;
    const broken = try std.fmt.allocPrint(a, "{s}startxref\n1\n%%EOF\n", .{base[0..at]});
    var f = try open(a, broken, .{});
    try testing.expect(f.crypt != null);
    try testing.expectEqual(whole.opts.max_kept - whole.kept_left, f.opts.max_kept - f.kept_left);
    try testing.expect((try f.pages()).len > 0);
}

test "Identity crypt filters pass bytes through, charging nothing" {
    var f: File = .{ .a = testing.allocator, .bytes = "", .opts = .{}, .header = 0, .kept_left = 1 };
    var h: crypt_mod.Handler = undefined;
    h.streams = .none;
    h.strings = .none;
    const data = "longer than what's left";
    try testing.expectEqual(data.ptr, (try f.decryptBytes(&h, .{ .num = 1, .gen = 0 }, data, true)).ptr);
    try testing.expectEqual(data.ptr, (try f.decryptBytes(&h, .{ .num = 1, .gen = 0 }, data, false)).ptr);
    try testing.expectEqual(1, f.kept_left);
}

test "a stream's own /Crypt filter: Identity left as it is, a named one's method used" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = struct {
        fn f(al: std.mem.Allocator, text: []const u8) !Dict {
            var p: syntax.Parser = .{ .s = text, .a = al };
            return (try p.object()).dict;
        }
    }.f;
    var f: File = .{ .a = a, .bytes = "", .opts = .{}, .header = 0 };
    f.trailer = try parse(a, "<< /Encrypt << /Filter /Standard /V 4 /R 4 /CF << /StdCF << /CFM /AESV2 >> /Plain << /CFM /V2 >> >> /StmF /StdCF /StrF /StdCF >> >>");
    const Case = struct { []const u8, ?crypt_mod.Method };
    for ([_]Case{
        .{ "<< /Filter /FlateDecode >>", null },
        .{ "<< /Filter /Crypt >>", .none },
        .{ "<< /Filter /Crypt /DecodeParms << /Name /Identity >> >>", .none },
        .{ "<< /Filter /Crypt /DecodeParms << /Name /Plain >> >>", .rc4 },
        .{ "<< /Filter [/Crypt /FlateDecode] /DecodeParms [<< /Name /StdCF >> null] >>", .aes128 },
        .{ "<< /Filter [/FlateDecode /Crypt] /DecodeParms [null << /Name /Plain >>] >>", .rc4 },
    }) |c| try testing.expectEqual(c[1], try f.streamCrypt(try parse(a, c[0])));
    // Indirect filters and parameters are what they point at: 5 0 R is
    // << /Name /StdCF >>, 6 0 R /Crypt, 7 0 R [/Crypt].
    for ([_]struct { u32, []const u8 }{ .{ 5, "<< /Name /StdCF >>" }, .{ 6, "/Crypt" }, .{ 7, "[/Crypt]" } }) |o| {
        try f.entries.put(a, o[0], .{ .offset = .{ .at = 0 } });
        var p: syntax.Parser = .{ .s = o[1], .a = a };
        try f.cache.put(a, o[0], try p.object());
    }
    for ([_]Case{
        .{ "<< /Filter /Crypt /DecodeParms 5 0 R >>", .aes128 },
        .{ "<< /Filter 6 0 R /DecodeParms << /Name /Plain >> >>", .rc4 },
        .{ "<< /Filter 7 0 R /DecodeParms [5 0 R] >>", .aes128 },
        .{ "<< /Filter [6 0 R] /DecodeParms [<< /Name 8 0 R >>] >>", .none },
    }) |c| try testing.expectEqual(c[1], try f.streamCrypt(try parse(a, c[0])));
    // A rebuilt trailer without Encrypt: the handler's dictionary, kept.
    f.crypt_dict = (try f.dictOf(f.trailer.get("Encrypt").?)).?;
    f.trailer = .{};
    try testing.expectEqual(crypt_mod.Method.rc4, try f.streamCrypt(try parse(a, "<< /Filter /Crypt /DecodeParms << /Name /Plain >> >>")));
}

test "an encrypted file opens with the empty user password: its strings and streams decrypted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Revision 3, RC4 128 (O, P and ID as crypt.zig's tests: U from
    // Python's implementation).
    const o_hex = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";
    const id_hex = "0123456789abcdeffedcba9876543210";
    const enc_body = "<< /Filter /Standard /V 2 /R 3 /Length 128 /P -1028 /O <" ++ o_hex ++ "> /U <4a19fd9d58416e888987d1cccc2c957a00000000000000000000000000000000> >>";
    var enc_parser: syntax.Parser = .{ .s = enc_body, .a = a };
    var id: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&id, id_hex);
    const h = try crypt_mod.Handler.init((try enc_parser.object()).dict, &id);
    // RC4 both ways: what decrypts encrypts.
    const hexOf = struct {
        fn f(al: std.mem.Allocator, b: []const u8) ![]const u8 {
            return std.fmt.allocPrint(al, "{x}", .{b});
        }
    }.f;
    const lang = try hexOf(a, try h.decrypt(a, .{ .num = 1, .gen = 0 }, "en-GB", false));
    const page_data = "0 0 m 10 10 l S";
    const stream = try h.decrypt(a, .{ .num = 4, .gen = 0 }, page_data, true);
    // The Crypt filter's default is Identity: that stream is stored as it is.
    const stream6 = page_data;
    const objects = [_][]const u8{
        try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /Lang <{s}> >>", .{lang}),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Contents 4 0 R >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ stream.len, stream }),
        enc_body,
        try std.fmt.allocPrint(a, "<< /Length {d} /Filter /Crypt >>\nstream\n{s}\nendstream", .{ stream6.len, stream6 }),
        try std.fmt.allocPrint(a, "<< /Length {d} /Filter [/Crypt] >>\nstream\n{s}\nendstream", .{ stream6.len, stream6 }),
    };
    // A table, a stream, and a broken one rebuilt by scanning (objects
    // read on the way there are read again, decrypted).
    for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true } }) |shape| {
        var f = try testFile(&arena, .{ .objects = &objects, .xref_stream = shape[0], .broken_xref = shape[1], .trailer = "/Encrypt 5 0 R /ID [<" ++ id_hex ++ "> <" ++ id_hex ++ ">]" });
        const cat = (try f.dictOf(f.trailer.get("Root"))).?;
        try testing.expectEqualStrings("en-GB", cat.get("Lang").?.string);
        const s4 = try f.get(.{ .num = 4, .gen = 0 });
        try testing.expectEqualStrings(page_data, (try f.decode(a, s4.stream, 1 << 20)).data);
        // A stream naming the Crypt filter (Identity): read as it is, the
        // filter skipped.
        for ([_]u32{ 6, 7 }) |num| {
            const sn = try f.get(.{ .num = num, .gen = 0 });
            try testing.expectEqualStrings(page_data, (try f.decode(a, sn.stream, 1 << 20)).data);
        }
        // The Encrypt dictionary itself is read as it is.
        try testing.expectEqualStrings(o_hex[0..2], try hexOf(a, (try f.dictOf(f.trailer.get("Encrypt"))).?.get("O").?.string[0..1]));
    }
    // Decrypted bytes count against the file's budget: the stream past it
    // reads as nothing.
    const small = try test_pdf.build(a, .{ .objects = &objects, .trailer = "/Encrypt 5 0 R /ID [<" ++ id_hex ++ "> <" ++ id_hex ++ ">]" });
    var g = try open(a, small, .{ .max_kept = 8 });
    try testing.expectEqual(Object.null, try g.get(.{ .num = 4, .gen = 0 }));
    // Another ID: the empty password doesn't open it.
    try testing.expectError(error.Encrypted, testFile(&arena, .{ .objects = &objects, .trailer = "/Encrypt 5 0 R /ID [<00> <00>]" }));
}

test "every prefix and thousands of mutations: a file or an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const plain = try test_pdf.build(testing.allocator, .{ .objects = &three_pages });
    defer testing.allocator.free(plain);
    const packed_file = try test_pdf.build(testing.allocator, .{ .objects = &three_pages, .xref_stream = true, .object_stream = true });
    defer testing.allocator.free(packed_file);
    var prng: std.Random.DefaultPrng = .init(2392);
    const r = prng.random();
    // Encrypted files too: a broken Encrypt dictionary, IV or padding.
    const aes128 = @embedFile("../testdata/pdf/aes128.pdf");
    const aes256 = @embedFile("../testdata/pdf/aes256.pdf");
    const work = try testing.allocator.alloc(u8, @max(plain.len, packed_file.len, aes128.len, aes256.len));
    defer testing.allocator.free(work);
    for ([_][]const u8{ plain, packed_file, aes128, aes256 }) |seed| {
        for (0..seed.len + 3000) |i| {
            _ = arena.reset(.retain_capacity);
            const bytes = if (i < seed.len) seed[0..i] else blk: {
                @memcpy(work[0..seed.len], seed);
                for (0..1 + r.uintLessThan(usize, 4)) |_| work[r.uintLessThan(usize, seed.len)] = switch (r.uintLessThan(u8, 3)) {
                    0 => "<>[]()/0123456789 Rnobjfx\n"[r.uintLessThan(usize, 26)],
                    else => r.int(u8),
                };
                break :blk work[0..seed.len];
            };
            var f = open(arena.allocator(), bytes, .{}) catch continue;
            const ps = f.pages() catch continue;
            for (ps) |p| if (p.dict.get("Contents")) |c| {
                const o = f.resolve(c) catch continue;
                if (o == .stream) _ = f.decode(f.a, o.stream, 1 << 16) catch {};
            };
        }
    }
}

test "review of #369: a stream is held to the caller's limit, filtered or not; a failed decode still costs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var f = try testFile(&arena, .{ .objects = &.{
        "<< /Type /Catalog /Pages 4 0 R >>",
        "<< /Length 4 >>\nstream\nABCD\nendstream",
        "<< /Filter /ASCIIHexDecode /Length 9 >>\nstream\n41424344>\nendstream",
    } });
    const raw = (try f.get(.{ .num = 2, .gen = 0 })).stream;
    try testing.expectError(error.TooLarge, f.decode(f.a, raw, 3));
    try testing.expectEqualStrings("ABCD", (try f.decode(f.a, raw, 4)).data);
    f.kept_left = 2;
    const hex = (try f.get(.{ .num = 3, .gen = 0 })).stream;
    try testing.expectError(error.TooLarge, f.decode(f.a, hex, 1 << 20));
    try testing.expect(f.kept_left < 2); // what it decoded before stopping is charged
}

test "review of #369: a rebuilt xref drops streams read before their packed /Length was found" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Ten streams whose data holds "endstream", each with its length in
    // an object stream (objects 13 to 22).
    var objs: std.ArrayList([]const u8) = .empty;
    try objs.appendSlice(a, &.{ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [] /Count 0 >>" });
    for (0..10) |k| try objs.append(a, try std.fmt.allocPrint(a, "<< /Length {d} 0 R >>\nstream\nAB\nendstream\nCD\nendstream", .{13 + k}));
    for (0..10) |_| try objs.append(a, "15");
    var f = try testFile(&arena, .{ .objects = objs.items, .xref_stream = true, .object_stream = true, .broken_xref = true });
    for (3..13) |num| try testing.expectEqualStrings("AB\nendstream\nCD", (try f.get(.{ .num = @intCast(num), .gen = 0 })).stream.data);
}

test "review of #369: an older xref section that won't load means the index is rebuilt" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try test_pdf.build(a, .{ .objects = &three_pages, .update = &.{.{ .num = 1, .body = three_pages[0] }} });
    // The update's /Prev points at nothing.
    const at = std.mem.lastIndexOf(u8, bytes, "/Prev ").? + "/Prev ".len;
    const end = std.mem.indexOfScalarPos(u8, bytes, at, ' ').?;
    @memset(bytes[at..end], '9');
    var f = try open(a, bytes, .{});
    try testing.expectEqual(2, (try f.pages()).len);
}

test "review of #369: an object freed by an update stays freed; one made later is found" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try test_pdf.build(a, .{ .objects = &three_pages, .update = &.{.{ .num = 10, .body = "(new)" }} });
    // The update also frees object 7 (generation 1 next).
    const x2 = std.mem.lastIndexOf(u8, bytes, "\nxref\n").? + "\nxref\n".len;
    const freed = try std.mem.concat(a, u8, &.{ bytes[0..x2], "7 1\n0000000000 00001 f \n", bytes[x2..] });
    var f = try open(a, freed, .{});
    try testing.expectEqual(Object.null, try f.get(.{ .num = 7, .gen = 0 }));
    try testing.expectEqualStrings("new", (try f.get(.{ .num = 10, .gen = 0 })).string);
}

test "review of #369: a reference names its generation: 7 0 R isn't 7 1 obj" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try test_pdf.build(a, .{ .objects = &three_pages, .update = &.{.{ .num = 7, .body = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>" }} });
    const obj = std.mem.lastIndexOf(u8, bytes, "7 0 obj").?;
    bytes[obj + 2] = '1';
    const row = std.mem.lastIndexOf(u8, bytes, " 00000 n").?;
    bytes[row + 5] = '1';
    var f = try open(a, bytes, .{});
    try testing.expectEqual(Object.null, try f.get(.{ .num = 7, .gen = 0 }));
    try testing.expectEqualStrings("Courier", (try f.get(.{ .num = 7, .gen = 1 })).dict.get("BaseFont").?.name);
    try testing.expect((try f.get(.{ .num = 2, .gen = 0 })) == .dict);
    try testing.expectEqual(Object.null, try f.get(.{ .num = 2, .gen = 3 }));
}

test "review of #369: a broken xref with an update breaks the last startxref" {
    const bytes = try test_pdf.build(testing.allocator, .{ .objects = &three_pages, .update = &.{.{ .num = 7, .body = "<< >>" }}, .broken_xref = true });
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.endsWith(u8, bytes, "startxref\n999999\n%%EOF\n"));
}
