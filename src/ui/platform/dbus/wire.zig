// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! D-Bus wire format: signatures, names, marshalling and messages.
//!
//! A D-Bus value is described by a signature, a string of type codes:
//!
//!   y byte  b boolean  n/q int16/uint16  i/u int32/uint32  x/t int64/uint64
//!   d double  s string  o object path  g signature  h unix fd (an index)
//!   v variant  a array  (...) struct  {kv} dict entry (only inside an array)
//!
//! Each value is aligned to its size (strings and arrays to 4 for their
//! length, structs and dict entries to 8, signatures and variants to 1),
//! counted from the start of the message; padding is always zero. A
//! message is a fixed 12-byte header (endianness 'l' or 'B', type, flags,
//! version 1, body length, serial), then an array of header fields a(yv),
//! then padding to 8, then the body. Since the body starts 8-aligned and
//! nothing aligns past 8, a body's offsets align the same counted from the
//! body or from the message.
//!
//! Everything read is untrusted: every read checks bounds, padding and
//! validity, and depth is capped so a nest of variants can't recurse
//! without end. We write little-endian only; we read both.
//!
//! Spec: https://dbus.freedesktop.org/doc/dbus-specification.html#message-protocol

const std = @import("std");
const builtin = @import("builtin");

/// Longest signature, in bytes.
pub const max_signature_len = 255;
/// Most arrays, and separately most structs (dict entries included), a
/// signature may nest.
pub const max_depth = 32;
/// Most containers (arrays, structs, dict entries, variants) a value may
/// nest, counting through variants.
pub const max_total_depth = 64;
/// Longest array, in bytes, not counting the padding before the first element.
pub const max_array_len = 64 << 20;
/// Longest message the spec allows, in bytes.
pub const max_message_len = 128 << 20;
/// Cap for `messageLength` when the caller has no better one: a quarter of
/// the spec's maximum, still far more than any portal or AT-SPI message.
pub const default_max_message_len = 32 << 20;

/// What reading untrusted bytes fails with.
pub const Error = error{Malformed};

// Signatures

/// True if `sig` is a valid signature: at most 255 bytes of complete types.
pub fn validSignature(sig: []const u8) bool {
    if (sig.len > max_signature_len) return false;
    var i: usize = 0;
    while (i < sig.len) i = typeEnd(sig, i, 0, 0) orelse return false;
    return true;
}

/// Length in bytes of the single complete type at the start of `sig`, or
/// null if `sig` doesn't start with one (a bare dict entry doesn't count:
/// it only exists inside an array). Step through a signature with it.
pub fn completeType(sig: []const u8) ?usize {
    return typeEnd(sig, 0, 0, 0);
}

fn isBasic(code: u8) bool {
    return std.mem.findScalar(u8, "ybnqiuxtdsogh", code) != null;
}

/// End of the complete type starting at `sig[i]`, given how many arrays
/// and structs enclose it. Recursion is bounded by `max_depth` of each.
fn typeEnd(sig: []const u8, i: usize, arrays: u8, structs: u8) ?usize {
    if (builtin.is_test) type_steps += 1;
    if (i >= sig.len) return null;
    switch (sig[i]) {
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'h', 'v' => return i + 1,
        'a' => {
            if (arrays == max_depth) return null;
            if (i + 1 < sig.len and sig[i + 1] == '{') {
                if (structs == max_depth) return null;
                if (i + 2 >= sig.len or !isBasic(sig[i + 2])) return null;
                const v = typeEnd(sig, i + 3, arrays + 1, structs + 1) orelse return null;
                if (v >= sig.len or sig[v] != '}') return null;
                return v + 1;
            }
            return typeEnd(sig, i + 1, arrays + 1, structs);
        },
        '(' => {
            if (structs == max_depth) return null;
            var j = i + 1;
            if (j < sig.len and sig[j] == ')') return null;
            while (j < sig.len and sig[j] != ')') j = typeEnd(sig, j, arrays, structs + 1) orelse return null;
            if (j >= sig.len) return null;
            return j + 1;
        },
        else => return null,
    }
}

/// Alignment of a value whose type starts with `code`.
fn typeAlign(code: u8) usize {
    return switch (code) {
        'n', 'q' => 2,
        'b', 'i', 'u', 'h', 's', 'o', 'a' => 4,
        'x', 't', 'd', '(', '{' => 8,
        else => 1, // y, g, v
    };
}

// Names

/// True if `path` is an object path: "/" or "/"-separated non-empty
/// elements of [A-Za-z0-9_], with no trailing "/".
pub fn validObjectPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (path.len == 1) return true;
    if (path[path.len - 1] == '/') return false;
    for (path[1..], path[0 .. path.len - 1]) |c, prev| {
        if (c == '/') {
            if (prev == '/') return false;
        } else if (!isWordChar(c)) return false;
    }
    return true;
}

/// True if `name` is an interface name: at most 255 bytes, two or more
/// "."-separated elements of [A-Za-z0-9_], none starting with a digit.
pub fn validInterfaceName(name: []const u8) bool {
    return dottedName(name, false, false);
}

/// True if `name` is an error name; they follow the rules of interface names.
pub fn validErrorName(name: []const u8) bool {
    return validInterfaceName(name);
}

/// True if `name` is a member (method or signal) name: 1 to 255 bytes of
/// [A-Za-z0-9_], not starting with a digit.
pub fn validMemberName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!isWordChar(c)) return false;
    return true;
}

/// True if `name` is a bus name: at most 255 bytes, two or more
/// "."-separated elements of [A-Za-z0-9_-]. A unique name (":1.42")
/// starts with ':' and its elements may start with a digit; a well-known
/// name's may not.
pub fn validBusName(name: []const u8) bool {
    if (name.len > 0 and name[0] == ':') return name.len <= 255 and dottedName(name[1..], true, true);
    return dottedName(name, true, false);
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn dottedName(name: []const u8, dash: bool, digit_first: bool) bool {
    if (name.len > 255) return false;
    var elements: usize = 0;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |element| : (elements += 1) {
        if (element.len == 0) return false;
        if (!digit_first and std.ascii.isDigit(element[0])) return false;
        for (element) |c| if (!(isWordChar(c) or (dash and c == '-'))) return false;
    }
    return elements >= 2;
}

/// Whether `s` may be a D-Bus string (s): UTF-8 without nul bytes.
pub fn validString(s: []const u8) bool {
    return std.mem.findScalar(u8, s, 0) == null and std.unicode.utf8ValidateSlice(s);
}

// Writing

/// Marshals values into a growing list, little-endian.
///
/// Write values in signature order; the writer doesn't track the
/// signature, the caller passes it to `encode`. Containers: `beginArray`
/// then the elements then `endArray`; `structure` before each struct's or
/// dict entry's members; `variant` then its one value.
pub const Writer = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    /// Index in `out` where the message (or body) starts: alignment counts from here.
    start: usize,

    /// `Invalid`: a string, path or signature the spec forbids, or an array over `max_array_len`.
    pub const Error = error{ OutOfMemory, Invalid };

    /// Where an array's length goes and its first element starts; from `beginArray`.
    pub const Array = struct { len_at: usize, first: usize };

    /// A writer appending to `out`, aligning from its current end (a
    /// message's or a body's start: the two align alike).
    pub fn init(gpa: std.mem.Allocator, out: *std.ArrayList(u8)) Writer {
        return .{ .gpa = gpa, .out = out, .start = out.items.len };
    }

    /// Writes a byte (y).
    pub fn byte(w: *Writer, v: u8) Writer.Error!void {
        try w.out.append(w.gpa, v);
    }

    /// Writes a boolean (b) as a uint32 0 or 1.
    pub fn boolean(w: *Writer, v: bool) Writer.Error!void {
        try w.int(u32, @intFromBool(v));
    }

    /// Writes an int16 (n).
    pub fn int16(w: *Writer, v: i16) Writer.Error!void {
        try w.int(u16, @bitCast(v));
    }

    /// Writes a uint16 (q).
    pub fn uint16(w: *Writer, v: u16) Writer.Error!void {
        try w.int(u16, v);
    }

    /// Writes an int32 (i).
    pub fn int32(w: *Writer, v: i32) Writer.Error!void {
        try w.int(u32, @bitCast(v));
    }

    /// Writes a uint32 (u).
    pub fn uint32(w: *Writer, v: u32) Writer.Error!void {
        try w.int(u32, v);
    }

    /// Writes an int64 (x).
    pub fn int64(w: *Writer, v: i64) Writer.Error!void {
        try w.int(u64, @bitCast(v));
    }

    /// Writes a uint64 (t).
    pub fn uint64(w: *Writer, v: u64) Writer.Error!void {
        try w.int(u64, v);
    }

    /// Writes a double (d), IEEE 754.
    pub fn double(w: *Writer, v: f64) Writer.Error!void {
        try w.int(u64, @bitCast(v));
    }

    /// Writes a unix fd (h): the index of the fd among those sent with
    /// the message (and counted in its `unix_fds` field).
    pub fn unixFd(w: *Writer, index: u32) Writer.Error!void {
        try w.int(u32, index);
    }

    /// Writes a string (s). `Invalid` unless UTF-8 without nul bytes.
    pub fn string(w: *Writer, s: []const u8) Writer.Error!void {
        if (!validString(s) or s.len > std.math.maxInt(u32)) return error.Invalid;
        try w.int(u32, @intCast(s.len));
        try w.out.appendSlice(w.gpa, s);
        try w.out.append(w.gpa, 0);
    }

    /// Writes an object path (o). `Invalid` unless `validObjectPath`.
    pub fn objectPath(w: *Writer, path: []const u8) Writer.Error!void {
        if (!validObjectPath(path)) return error.Invalid;
        try w.string(path);
    }

    /// Writes a signature (g). `Invalid` unless `validSignature`.
    pub fn signature(w: *Writer, sig: []const u8) Writer.Error!void {
        if (!validSignature(sig)) return error.Invalid;
        try w.out.append(w.gpa, @intCast(sig.len));
        try w.out.appendSlice(w.gpa, sig);
        try w.out.append(w.gpa, 0);
    }

    /// Starts a variant (v) holding a value of type `sig`, which must be a
    /// single complete type (else `Invalid`); write that value next.
    pub fn variant(w: *Writer, sig: []const u8) Writer.Error!void {
        if (sig.len == 0 or completeType(sig) != sig.len) return error.Invalid;
        try w.signature(sig);
    }

    /// Pads to 8 for a struct or dict entry; write its members next.
    pub fn structure(w: *Writer) Writer.Error!void {
        try w.pad(8);
    }

    /// Starts an array whose element type starts with `elem` (its first
    /// type code, '{' for dict entries): the length, patched by
    /// `endArray`, then the padding to the first element, even for an
    /// empty array.
    pub fn beginArray(w: *Writer, elem: u8) Writer.Error!Array {
        try w.int(u32, 0);
        const len_at = w.out.items.len - 4;
        try w.pad(typeAlign(elem));
        return .{ .len_at = len_at, .first = w.out.items.len };
    }

    /// Ends an array: its length is the bytes since the first element.
    /// `Invalid` over `max_array_len`.
    pub fn endArray(w: *Writer, a: Array) Writer.Error!void {
        const len = w.out.items.len - a.first;
        if (len > max_array_len) return error.Invalid;
        std.mem.writeInt(u32, w.out.items[a.len_at..][0..4], @intCast(len), .little);
    }

    fn pad(w: *Writer, alignment: usize) Writer.Error!void {
        const at = w.out.items.len - w.start;
        const n = std.mem.alignForward(usize, at, alignment) - at;
        @memset(try w.out.addManyAsSlice(w.gpa, n), 0);
    }

    fn int(w: *Writer, comptime T: type, v: T) Writer.Error!void {
        try w.pad(@sizeOf(T));
        std.mem.writeInt(T, try w.out.addManyAsArray(w.gpa, @sizeOf(T)), v, .little);
    }
};

// Reading

/// Reads values of a signature out of untrusted bytes, checking each.
///
/// Reads go in signature order; reading a type other than the next one is
/// `Malformed`, as is anything the spec forbids. Opening a container
/// (`array`, `structure`, `variant`) first checks the whole value, then
/// returns a reader of its contents and moves this one past it, so a
/// container left half read never leaves this reader lost. A read of the
/// wrong type leaves the reader as it was; after other errors, drop it.
/// Slices point into the data.
///
/// ponytail: opening a container checks it whole, so opening nested
/// containers one by one costs O(bytes × depth) (depth ≤ 64); `skip` and
/// `decode` check each value once. Track the end of each level instead if
/// deep reads show in profiles.
pub const Reader = struct {
    data: []const u8,
    /// Next byte to read; alignment counts from `data[0]`.
    pos: usize,
    /// Reads stop here: the end of the data or of the enclosing container.
    end: usize,
    endian: std.builtin.Endian,
    /// Types still to read; empty in an array reader.
    sig: []const u8,
    /// An array reader's element type, read again until `end`; else empty.
    elem: []const u8 = "",
    /// Containers this reader is nested in.
    depth: u8 = 0,

    /// A reader of the values of `sig` in `data` (a body, which starts
    /// 8-aligned in its message), in byte order `endian`. Borrows both.
    pub fn init(data: []const u8, sig: []const u8, endian: std.builtin.Endian) Reader {
        return .{ .data = data, .pos = 0, .end = data.len, .endian = endian, .sig = sig };
    }

    /// The type code of the next value, or null when none is left.
    pub fn peek(r: *const Reader) ?u8 {
        if (r.elem.len != 0) return if (r.pos < r.end) r.elem[0] else null;
        return if (r.sig.len > 0) r.sig[0] else null;
    }

    /// Reads a byte (y).
    pub fn byte(r: *Reader) Error!u8 {
        try r.expect('y');
        return r.int(u8);
    }

    /// Reads a boolean (b); any value but 0 and 1 is `Malformed`.
    pub fn boolean(r: *Reader) Error!bool {
        try r.expect('b');
        return switch (try r.int(u32)) {
            0 => false,
            1 => true,
            else => error.Malformed,
        };
    }

    /// Reads an int16 (n).
    pub fn int16(r: *Reader) Error!i16 {
        try r.expect('n');
        return @bitCast(try r.int(u16));
    }

    /// Reads a uint16 (q).
    pub fn uint16(r: *Reader) Error!u16 {
        try r.expect('q');
        return r.int(u16);
    }

    /// Reads an int32 (i).
    pub fn int32(r: *Reader) Error!i32 {
        try r.expect('i');
        return @bitCast(try r.int(u32));
    }

    /// Reads a uint32 (u).
    pub fn uint32(r: *Reader) Error!u32 {
        try r.expect('u');
        return r.int(u32);
    }

    /// Reads an int64 (x).
    pub fn int64(r: *Reader) Error!i64 {
        try r.expect('x');
        return @bitCast(try r.int(u64));
    }

    /// Reads a uint64 (t).
    pub fn uint64(r: *Reader) Error!u64 {
        try r.expect('t');
        return r.int(u64);
    }

    /// Reads a double (d).
    pub fn double(r: *Reader) Error!f64 {
        try r.expect('d');
        return @bitCast(try r.int(u64));
    }

    /// Reads a unix fd (h): an index into the fds sent with the message,
    /// not checked against them.
    pub fn unixFd(r: *Reader) Error!u32 {
        try r.expect('h');
        return r.int(u32);
    }

    /// Reads a string (s): UTF-8 without its nul.
    pub fn string(r: *Reader) Error![]const u8 {
        try r.expect('s');
        return r.text(u32);
    }

    /// Reads an object path (o).
    pub fn objectPath(r: *Reader) Error![]const u8 {
        try r.expect('o');
        const path = try r.text(u32);
        if (!validObjectPath(path)) return error.Malformed;
        return path;
    }

    /// Reads a signature (g).
    pub fn signature(r: *Reader) Error![]const u8 {
        try r.expect('g');
        const sig = try r.text(u8);
        if (!validSignature(sig)) return error.Malformed;
        return sig;
    }

    /// Reads an array of bytes (ay) as one slice.
    pub fn bytes(r: *Reader) Error![]const u8 {
        // A complete type starting "ay" is "ay".
        const next = if (r.elem.len != 0) r.elem else r.sig;
        if (!std.mem.startsWith(u8, next, "ay")) return error.Malformed;
        const a = try r.array();
        return a.data[a.pos..a.end];
    }

    /// Opens an array: a reader whose `peek` is null after the last element.
    pub fn array(r: *Reader) Error!Reader {
        if (r.peek() != 'a') return error.Malformed;
        const before = r.pos;
        const t = try r.take();
        // Checked by `value`: the length and the padding are there.
        const len_at = std.mem.alignForward(usize, before, 4);
        const len = std.mem.readInt(u32, r.data[len_at..][0..4], r.endian);
        const first = std.mem.alignForward(usize, len_at + 4, typeAlign(t[1]));
        return .{ .data = r.data, .pos = first, .end = first + len, .endian = r.endian, .sig = "", .elem = t[1..], .depth = r.depth + 1 };
    }

    /// Opens a struct or a dict entry: a reader of its members.
    pub fn structure(r: *Reader) Error!Reader {
        if (r.peek() != '(' and r.peek() != '{') return error.Malformed;
        const before = r.pos;
        const t = try r.take();
        const first = std.mem.alignForward(usize, before, 8);
        return .{ .data = r.data, .pos = first, .end = r.pos, .endian = r.endian, .sig = t[1 .. t.len - 1], .depth = r.depth + 1 };
    }

    /// Opens a variant: a reader of its one value, whose type `peek` gives.
    pub fn variant(r: *Reader) Error!Reader {
        try r.expect('v');
        const before = r.pos;
        var ends: Ends = .{};
        _ = try r.value("v", 0, r.depth, &ends);
        // Checked by `value`: a length byte, the signature, its nul.
        const len = r.data[before];
        return .{
            .data = r.data,
            .pos = before + len + 2,
            .end = r.pos,
            .endian = r.endian,
            .sig = r.data[before + 1 ..][0..len],
            .depth = r.depth + 1,
        };
    }

    /// Checks and moves past the next value, of any type.
    pub fn skip(r: *Reader) Error!void {
        _ = try r.take();
    }

    /// Checks the next value and moves past it; returns its type, taken
    /// off the signature.
    fn take(r: *Reader) Error![]const u8 {
        var ends: Ends = .{};
        if (r.elem.len != 0) {
            if (r.pos >= r.end) return error.Malformed;
            _ = try r.value(r.elem, 0, r.depth, &ends);
            return r.elem;
        }
        const n = try r.value(r.sig, 0, r.depth, &ends);
        defer r.sig = r.sig[n..];
        return r.sig[0..n];
    }

    /// Takes the next type if it is `code`, a single type code; a mismatch
    /// leaves it in place.
    fn expect(r: *Reader, code: u8) Error!void {
        if (r.peek() != code) return error.Malformed;
        if (r.elem.len == 0) r.sig = r.sig[1..];
    }

    /// Checks the value of the complete type starting at `sig[i]`, moves
    /// past it and returns where the type ends: members are stepped
    /// through as they are read, so the signature is walked once a value.
    /// Recursion is bounded by `max_total_depth`.
    fn value(r: *Reader, sig: []const u8, i: usize, depth: u8, ends: *Ends) Error!usize {
        if (builtin.is_test) type_steps += 1;
        if (i >= sig.len) return error.Malformed;
        switch (sig[i]) {
            'y' => _ = try r.int(u8),
            'b' => if (try r.int(u32) > 1) return error.Malformed,
            'n', 'q' => _ = try r.int(u16),
            'i', 'u', 'h' => _ = try r.int(u32),
            'x', 't', 'd' => _ = try r.int(u64),
            's' => _ = try r.text(u32),
            'o' => if (!validObjectPath(try r.text(u32))) return error.Malformed,
            'g' => if (!validSignature(try r.text(u8))) return error.Malformed,
            'v' => {
                if (depth >= max_total_depth) return error.Malformed;
                const inner = try r.text(u8);
                if (inner.len == 0 or completeType(inner) != inner.len) return error.Malformed;
                var inner_ends: Ends = .{};
                _ = try r.value(inner, 0, depth + 1, &inner_ends);
            },
            'a' => {
                if (depth >= max_total_depth) return error.Malformed;
                const len = try r.int(u32);
                if (len > max_array_len) return error.Malformed;
                const elem = i + 1;
                if (elem >= sig.len) return error.Malformed;
                try r.pad(typeAlign(sig[elem]));
                if (len > r.end - r.pos) return error.Malformed;
                const end = r.pos + len;
                if (sig[elem] == 'y') {
                    r.pos = end;
                    return elem + 1;
                }
                // No element to step through: the type's end, walked once.
                if (len == 0) return ends.of(sig, i);
                // Elements are read within the array, so the last one
                // ends exactly at its length or the read fails.
                const outer = r.end;
                r.end = end;
                defer r.end = outer;
                var after = elem;
                while (r.pos < end) after = try r.value(sig, elem, depth + 1, ends);
                return after;
            },
            '(', '{' => {
                if (depth >= max_total_depth) return error.Malformed;
                try r.pad(8);
                const close: u8 = if (sig[i] == '(') ')' else '}';
                var j = i + 1;
                while (j < sig.len and sig[j] != close) j = try r.value(sig, j, depth + 1, ends);
                if (j >= sig.len) return error.Malformed;
                return j + 1;
            },
            else => return error.Malformed,
        }
        return i + 1;
    }

    /// Where the types of one signature end, found as needed: an empty
    /// array's type is walked once, not once per array.
    const Ends = struct {
        known: std.StaticBitSet(max_signature_len) = .empty,
        at: [max_signature_len]u8 = undefined,

        /// End of the complete type starting at `sig[i]`.
        fn of(e: *Ends, sig: []const u8, i: usize) Error!usize {
            if (sig.len > max_signature_len) return typeEnd(sig, i, 0, 0) orelse error.Malformed;
            if (!e.known.isSet(i)) {
                e.at[i] = @intCast(typeEnd(sig, i, 0, 0) orelse return error.Malformed);
                e.known.set(i);
            }
            return e.at[i];
        }
    };

    /// Skips zero padding up to `alignment`.
    fn pad(r: *Reader, alignment: usize) Error!void {
        const to = std.mem.alignForward(usize, r.pos, alignment);
        if (to > r.end) return error.Malformed;
        if (!std.mem.allEqual(u8, r.data[r.pos..to], 0)) return error.Malformed;
        r.pos = to;
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        try r.pad(@sizeOf(T));
        if (r.end - r.pos < @sizeOf(T)) return error.Malformed;
        defer r.pos += @sizeOf(T);
        return std.mem.readInt(T, r.data[r.pos..][0..@sizeOf(T)], r.endian);
    }

    /// A length of type `L`, that many bytes of UTF-8 and a nul.
    fn text(r: *Reader, comptime L: type) Error![]const u8 {
        const len = try r.int(L);
        if (len >= r.end - r.pos) return error.Malformed;
        const s = r.data[r.pos..][0..len];
        if (r.data[r.pos + len] != 0 or !validString(s)) return error.Malformed;
        r.pos += @as(usize, len) + 1;
        return s;
    }
};

// Messages

/// The header fields a message may carry; strings borrowed.
pub const Fields = struct {
    /// The object a call goes to or a signal comes from.
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    /// The method or signal name.
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    /// The serial of the call a return or an error answers.
    reply_serial: ?u32 = null,
    /// The bus name a message goes to.
    destination: ?[]const u8 = null,
    /// The unique name of the sender, set by the bus.
    sender: ?[]const u8 = null,
    /// The body's signature; empty for no body.
    signature: []const u8 = "",
    /// How many unix fds come with the message.
    unix_fds: ?u32 = null,
};

/// A message header.
pub const Header = struct {
    /// Byte order of the message; `encode` always writes little-endian.
    endian: std.builtin.Endian = .little,
    kind: Kind,
    flags: Flags = .{},
    /// Body length in bytes; `encode` takes it from the body.
    body_len: u32 = 0,
    /// The sender's number for this message, never 0.
    serial: u32,
    fields: Fields,

    /// The message type. Others decode, to be ignored as the spec says.
    pub const Kind = enum(u8) { method_call = 1, method_return = 2, @"error" = 3, signal = 4, _ };

    /// Flags; unknown bits are dropped on decode.
    pub const Flags = packed struct(u8) {
        no_reply_expected: bool = false,
        no_auto_start: bool = false,
        allow_interactive_authorization: bool = false,
        unused: u5 = 0,
    };
};

/// A whole message: a header and its body (borrowed, starting 8-aligned).
pub const Message = struct {
    header: Header,
    body: []const u8,

    /// A reader of the body by its signature.
    pub fn reader(m: Message) Reader {
        return .init(m.body, m.header.fields.signature, m.header.endian);
    }
};

const field_path = 1;
const field_interface = 2;
const field_member = 3;
const field_error_name = 4;
const field_reply_serial = 5;
const field_destination = 6;
const field_sender = 7;
const field_signature = 8;
const field_unix_fds = 9;

/// The length in bytes of the message that `prefix` starts, from its first
/// 16 bytes; null until there are 16. `Malformed` for an endianness other
/// than 'l' or 'B', a version other than 1, a header fields array over
/// `max_array_len` or a message over `max` bytes (`default_max_message_len`
/// if in doubt, never more than `max_message_len` is valid).
pub fn messageLength(prefix: []const u8, max: usize) Error!?usize {
    if (prefix.len < 16) return null;
    const endian: std.builtin.Endian = switch (prefix[0]) {
        'l' => .little,
        'B' => .big,
        else => return error.Malformed,
    };
    if (prefix[3] != 1) return error.Malformed;
    const body_len = std.mem.readInt(u32, prefix[4..8], endian);
    const fields_len = std.mem.readInt(u32, prefix[12..16], endian);
    if (fields_len > max_array_len) return error.Malformed;
    // In u64: a 32-bit usize would overflow on a hostile body length.
    const total = std.mem.alignForward(u64, 16 + @as(u64, fields_len), 8) + body_len;
    if (total > max or total > max_message_len) return error.Malformed;
    return @intCast(total);
}

/// Decodes one whole message, `bytes` exactly (see `messageLength`),
/// checking every header field and the body against its signature.
/// The message borrows `bytes`.
pub fn decode(bytes: []const u8) Error!Message {
    const total = try messageLength(bytes, max_message_len) orelse return error.Malformed;
    if (total != bytes.len) return error.Malformed;
    const endian: std.builtin.Endian = if (bytes[0] == 'l') .little else .big;
    var h: Header = .{
        .endian = endian,
        .kind = @fromBackingInt(@intCast(bytes[1])),
        .flags = @bitCast(bytes[2] & 0b111),
        .body_len = std.mem.readInt(u32, bytes[4..8], endian),
        .serial = std.mem.readInt(u32, bytes[8..12], endian),
        .fields = .{},
    };
    const fields_end = 16 + @as(usize, std.mem.readInt(u32, bytes[12..16], endian));
    var r: Reader = .{ .data = bytes[0..fields_end], .pos = 12, .end = fields_end, .endian = endian, .sig = "a(yv)" };
    var fields = try r.array();
    var seen: u16 = 0;
    while (fields.peek() != null) {
        var field = try fields.structure();
        const code = try field.byte();
        var v = try field.variant();
        if (code == 0) return error.Malformed;
        if (code < 16) {
            const bit = @as(u16, 1) << @intCast(code);
            if (seen & bit != 0) return error.Malformed;
            seen |= bit;
        }
        const f = &h.fields;
        switch (code) {
            field_path => f.path = try v.objectPath(),
            field_interface => f.interface = try v.string(),
            field_member => f.member = try v.string(),
            field_error_name => f.error_name = try v.string(),
            field_reply_serial => f.reply_serial = try v.uint32(),
            field_destination => f.destination = try v.string(),
            field_sender => f.sender = try v.string(),
            field_signature => f.signature = try v.signature(),
            field_unix_fds => f.unix_fds = try v.uint32(),
            else => {}, // unknown fields are ignored, as the spec says
        }
    }
    const body_start = std.mem.alignForward(usize, fields_end, 8);
    if (!std.mem.allEqual(u8, bytes[fields_end..body_start], 0)) return error.Malformed;
    const m: Message = .{ .header = h, .body = bytes[body_start..] };
    if (!headerValid(h) or !bodyValid(m)) return error.Malformed;
    return m;
}

/// Appends `m` to `out`, little-endian, version 1: the fixed header with
/// the serial and flags, the fields that are set, padding, then `m.body`
/// (written with a `Writer`), whose length is taken. `Invalid` if the
/// serial is 0, a field is missing for the message type or not valid, or
/// the body doesn't match `fields.signature`; `out` is left as it was.
pub fn encode(gpa: std.mem.Allocator, out: *std.ArrayList(u8), m: Message) Writer.Error!void {
    var h = m.header;
    h.endian = .little;
    if (!headerValid(h) or !bodyValid(.{ .header = h, .body = m.body })) return error.Invalid;
    if (m.body.len > max_message_len) return error.Invalid;
    const start = out.items.len;
    errdefer out.shrinkRetainingCapacity(start);
    var w: Writer = .init(gpa, out);
    try out.appendSlice(gpa, &.{ 'l', @backingInt(h.kind), @bitCast(h.flags), 1 });
    try w.uint32(@intCast(m.body.len));
    try w.uint32(h.serial);
    const fields = try w.beginArray('(');
    const f = h.fields;
    if (f.path) |s| try writeField(&w, field_path, "o", s);
    if (f.interface) |s| try writeField(&w, field_interface, "s", s);
    if (f.member) |s| try writeField(&w, field_member, "s", s);
    if (f.error_name) |s| try writeField(&w, field_error_name, "s", s);
    if (f.reply_serial) |n| try writeField(&w, field_reply_serial, "u", n);
    if (f.destination) |s| try writeField(&w, field_destination, "s", s);
    if (f.sender) |s| try writeField(&w, field_sender, "s", s);
    if (f.signature.len > 0) try writeField(&w, field_signature, "g", f.signature);
    if (f.unix_fds) |n| try writeField(&w, field_unix_fds, "u", n);
    try w.endArray(fields);
    try w.pad(8);
    if (out.items.len - start + m.body.len > max_message_len) return error.Invalid;
    try out.appendSlice(gpa, m.body);
}

fn writeField(w: *Writer, code: u8, comptime sig: []const u8, v: anytype) Writer.Error!void {
    try w.structure();
    try w.byte(code);
    try w.variant(sig);
    switch (sig[0]) {
        'o' => try w.objectPath(v),
        's' => try w.string(v),
        'g' => try w.signature(v),
        'u' => try w.uint32(v),
        else => comptime unreachable,
    }
}

/// The serial is set, the fields valid, and those the type needs present.
fn headerValid(h: Header) bool {
    const f = h.fields;
    if (h.serial == 0) return false;
    if (f.path) |s| if (!validObjectPath(s)) return false;
    if (f.interface) |s| if (!validInterfaceName(s)) return false;
    if (f.member) |s| if (!validMemberName(s)) return false;
    if (f.error_name) |s| if (!validErrorName(s)) return false;
    if (f.reply_serial) |n| if (n == 0) return false;
    if (f.destination) |s| if (!validBusName(s)) return false;
    if (f.sender) |s| if (!validBusName(s)) return false;
    if (!validSignature(f.signature)) return false;
    return switch (h.kind) {
        .method_call => f.path != null and f.member != null,
        .method_return => f.reply_serial != null,
        .@"error" => f.error_name != null and f.reply_serial != null,
        .signal => f.path != null and f.interface != null and f.member != null,
        _ => @backingInt(h.kind) != 0,
    };
}

/// The body holds exactly the values of its signature.
fn bodyValid(m: Message) bool {
    var r = m.reader();
    while (r.peek() != null) r.skip() catch return false;
    return r.pos == m.body.len;
}

const testing = std.testing;

/// Test-only: type codes visited while walking signatures and values, to
/// count the work a check does without timing it.
var type_steps: usize = 0;

/// The `Hello` call every client sends first, built by hand from the spec:
/// fixed header, then the fields array a(yv) (path, interface, member,
/// destination), each struct 8-aligned, then padding to 8. No body.
const hello_vector =
    "l\x01\x00\x01" ++ "\x00\x00\x00\x00" ++ "\x01\x00\x00\x00" ++ "\x6d\x00\x00\x00" ++
    // 16: path, 'o'
    "\x01\x01o\x00" ++ "\x15\x00\x00\x00" ++ "/org/freedesktop/DBus\x00" ++ "\x00\x00" ++
    // 48: interface, 's'
    "\x02\x01s\x00" ++ "\x14\x00\x00\x00" ++ "org.freedesktop.DBus\x00" ++ "\x00\x00\x00" ++
    // 80: member, 's'
    "\x03\x01s\x00" ++ "\x05\x00\x00\x00" ++ "Hello\x00" ++ "\x00\x00" ++
    // 96: destination, 's'; the array ends at 125, padded to 128
    "\x06\x01s\x00" ++ "\x14\x00\x00\x00" ++ "org.freedesktop.DBus\x00" ++ "\x00\x00\x00";

const hello_header: Header = .{
    .kind = .method_call,
    .serial = 1,
    .fields = .{
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = "Hello",
        .destination = "org.freedesktop.DBus",
    },
};

/// A big-endian signal from path /a, interface a.b, member C, carrying one
/// u32 (0x01020304), written by hand.
const be_signal =
    "B\x04\x00\x01" ++ "\x00\x00\x00\x04" ++ "\x00\x00\x00\x07" ++ "\x00\x00\x00\x37" ++
    "\x01\x01o\x00" ++ "\x00\x00\x00\x02" ++ "/a\x00" ++ "\x00\x00\x00\x00\x00" ++
    "\x02\x01s\x00" ++ "\x00\x00\x00\x03" ++ "a.b\x00" ++ "\x00\x00\x00\x00" ++
    "\x03\x01s\x00" ++ "\x00\x00\x00\x01" ++ "C\x00" ++ "\x00\x00\x00\x00\x00\x00" ++
    "\x08\x01g\x00" ++ "\x01u\x00" ++ "\x00" ++
    "\x01\x02\x03\x04";

/// Encodes a call with a body of most types, for the corruption tests.
fn sampleMessage(gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var w: Writer = .init(gpa, &body);
    try w.string("héllo");
    const dict = try w.beginArray('{');
    try w.structure();
    try w.string("k");
    try w.variant("(ib)");
    try w.structure();
    try w.int32(-3);
    try w.boolean(true);
    try w.structure();
    try w.string("n");
    try w.variant("ad");
    const ad = try w.beginArray('d');
    try w.double(1.5);
    try w.endArray(ad);
    try w.endArray(dict);
    try w.objectPath("/x/y");
    try w.byte(7);
    try encode(gpa, out, .{
        .header = .{
            .kind = .method_call,
            .serial = 9,
            .fields = .{ .path = "/p", .member = "M", .signature = "sa{sv}oy" },
        },
        .body = body.items,
    });
}

test "valid signatures pass and malformed ones fail" {
    for ([_][]const u8{ "", "y", "ybnqiuxtdsoghv", "ai", "a{sv}", "a{ia(ss)}", "(i)", "(ia{sv}(v))", "aai", "a(ii)" }) |s|
        try testing.expect(validSignature(s));
    for ([_][]const u8{ "()", "a", "aa", "(", ")", "(i", "i)", "{sv}", "a{vs}", "a{s}", "a{sss}", "a{(i)s}", "z", "a{sv", "(a{sv)}", "\x00" }) |s|
        try testing.expect(!validSignature(s));
}

test "signatures stop at 255 bytes and 32 levels of each container" {
    const long_ok: [255]u8 = @splat('y');
    const long_bad: [256]u8 = @splat('y');
    try testing.expect(validSignature(&long_ok));
    try testing.expect(!validSignature(&long_bad));
    try testing.expect(validSignature(&(@as([32]u8, @splat('a')) ++ "y".*)));
    try testing.expect(!validSignature(&(@as([33]u8, @splat('a')) ++ "y".*)));
    try testing.expect(validSignature(&(@as([32]u8, @splat('(')) ++ "y".* ++ @as([32]u8, @splat(')')))));
    try testing.expect(!validSignature(&(@as([33]u8, @splat('(')) ++ "y".* ++ @as([33]u8, @splat(')')))));
}

test "completeType steps through one complete type at a time" {
    var sig: []const u8 = "ia{sv}(yv)aai";
    var seen: [4][]const u8 = undefined;
    var n: usize = 0;
    while (sig.len > 0) : (n += 1) {
        const len = completeType(sig).?;
        seen[n] = sig[0..len];
        sig = sig[len..];
    }
    try testing.expectEqual(4, n);
    try testing.expectEqualStrings("a{sv}", seen[1]);
    try testing.expectEqualStrings("(yv)", seen[2]);
    try testing.expectEqual(null, completeType("{sv}"));
    try testing.expectEqual(null, completeType(""));
}

test "object paths" {
    for ([_][]const u8{ "/", "/a", "/org/freedesktop/DBus", "/a_1/B2" }) |p| try testing.expect(validObjectPath(p));
    for ([_][]const u8{ "", "a", "/a/", "//", "/a//b", "/a-b", "/é" }) |p| try testing.expect(!validObjectPath(p));
}

test "interface, error and member names" {
    for ([_][]const u8{ "a.b", "org.freedesktop.DBus", "_a.b_2" }) |s| {
        try testing.expect(validInterfaceName(s));
        try testing.expect(validErrorName(s));
    }
    for ([_][]const u8{ "", "a", ".a.b", "a.b.", "a..b", "a.1b", "a.b-c" }) |s| {
        try testing.expect(!validInterfaceName(s));
        try testing.expect(!validErrorName(s));
    }
    const long: [256]u8 = @splat('a');
    try testing.expect(!validInterfaceName("a." ++ long[0..254]));
    try testing.expect(validInterfaceName("a." ++ long[0..253]));
    for ([_][]const u8{ "Hello", "_x", "a1" }) |s| try testing.expect(validMemberName(s));
    for ([_][]const u8{ "", "1a", "a.b", "a-b", &long }) |s| try testing.expect(!validMemberName(s));
}

test "bus names, unique and well-known" {
    for ([_][]const u8{ ":1.42", ":1.0-x", ":a.b", "org.freedesktop.DBus", "a-b.c_d" }) |s| try testing.expect(validBusName(s));
    for ([_][]const u8{ "", ":", ":1", ":1.", "a", "a.1b", ".a.b", "a..b", "a.b.", "a.b c" }) |s| try testing.expect(!validBusName(s));
    const long: [256]u8 = @splat('a');
    try testing.expect(!validBusName("a." ++ long[0..254]));
}

test "every basic type round trips" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var w: Writer = .init(gpa, &out);
    try w.byte(0xab);
    try w.boolean(true);
    try w.int16(-2);
    try w.uint16(0xfffe);
    try w.int32(-70000);
    try w.uint32(0xdeadbeef);
    try w.int64(-(1 << 40));
    try w.uint64(1 << 63);
    try w.double(-2.25);
    try w.string("zuì");
    try w.objectPath("/a/b");
    try w.signature("a{sv}");
    try w.unixFd(3);

    var r: Reader = .init(out.items, "ybnqiuxtdsogh", .little);
    try testing.expectEqual(0xab, try r.byte());
    try testing.expectEqual(true, try r.boolean());
    try testing.expectEqual(-2, try r.int16());
    try testing.expectEqual(0xfffe, try r.uint16());
    try testing.expectEqual(-70000, try r.int32());
    try testing.expectEqual(0xdeadbeef, try r.uint32());
    try testing.expectEqual(-(1 << 40), try r.int64());
    try testing.expectEqual(1 << 63, try r.uint64());
    try testing.expectEqual(-2.25, try r.double());
    try testing.expectEqualStrings("zuì", try r.string());
    try testing.expectEqualStrings("/a/b", try r.objectPath());
    try testing.expectEqualStrings("a{sv}", try r.signature());
    try testing.expectEqual(3, try r.unixFd());
    try testing.expectEqual(null, r.peek());
    try testing.expectEqual(out.items.len, r.pos);
}

test "nested containers round trip" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var w: Writer = .init(gpa, &out);
    // a{sv}: {"a": <(i as)>, "b": <aai>}
    const dict = try w.beginArray('{');
    try w.structure();
    try w.string("a");
    try w.variant("(ias)");
    try w.structure();
    try w.int32(5);
    const strs = try w.beginArray('s');
    try w.string("x");
    try w.string("yz");
    try w.endArray(strs);
    try w.structure();
    try w.string("b");
    try w.variant("aai");
    const outer = try w.beginArray('a');
    for (0..2) |i| {
        const inner = try w.beginArray('i');
        for (0..i + 1) |j| try w.int32(@intCast(j));
        try w.endArray(inner);
    }
    try w.endArray(outer);
    try w.endArray(dict);
    // ay, then an empty a(ii), then y
    const bytes = try w.beginArray('y');
    try w.byte(1);
    try w.byte(2);
    try w.endArray(bytes);
    const empty = try w.beginArray('(');
    try w.endArray(empty);
    try w.byte(9);

    var r: Reader = .init(out.items, "a{sv}aya(ii)y", .little);
    var d = try r.array();
    var e = try d.structure();
    try testing.expectEqualStrings("a", try e.string());
    var v = try e.variant();
    try testing.expectEqual('(', v.peek().?);
    var s = try v.structure();
    try testing.expectEqual(5, try s.int32());
    var a = try s.array();
    try testing.expectEqualStrings("x", try a.string());
    try testing.expectEqualStrings("yz", try a.string());
    try testing.expectEqual(null, a.peek());
    e = try d.structure();
    try testing.expectEqualStrings("b", try e.string());
    v = try e.variant();
    var aa = try v.array();
    var count: usize = 0;
    while (aa.peek() != null) {
        var ai = try aa.array();
        while (ai.peek() != null) _ = try ai.int32();
        count += 1;
    }
    try testing.expectEqual(2, count);
    try testing.expectEqual(null, d.peek());
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, try r.bytes());
    var none = try r.array();
    try testing.expectEqual(null, none.peek());
    try testing.expectEqual(9, try r.byte());
    try testing.expectEqual(null, r.peek());
}

test "an array's padding before its first element is written but not counted" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var w: Writer = .init(gpa, &out);
    try w.byte(1);
    const a = try w.beginArray('t');
    try w.uint64(2);
    try w.endArray(a);
    const empty = try w.beginArray('(');
    try w.endArray(empty);
    try testing.expectEqualSlices(u8, "\x01\x00\x00\x00" ++ "\x08\x00\x00\x00" ++
        "\x02\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00", out.items);
}

test "a writer aligns from where its message started" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "xyz");
    var w: Writer = .init(gpa, &out);
    try w.byte(1);
    try w.uint32(2);
    try testing.expectEqualSlices(u8, "xyz" ++ "\x01\x00\x00\x00" ++ "\x02\x00\x00\x00", out.items);
}

test "the writer refuses invalid strings, paths, signatures and variants" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var w: Writer = .init(gpa, &out);
    try testing.expectError(error.Invalid, w.string("a\x00b"));
    try testing.expectError(error.Invalid, w.string("\xff"));
    try testing.expectError(error.Invalid, w.objectPath("a/b"));
    try testing.expectError(error.Invalid, w.signature("a"));
    try testing.expectError(error.Invalid, w.variant("ii"));
    try testing.expectError(error.Invalid, w.variant(""));
}

test "big-endian values read in their byte order" {
    const body = "\x00\x05" ++ "\x00\x00" ++ "\xff\xff\xff\xfe" ++ "\x00\x00\x00\x00\x00\x00\x01\x00" ++
        "\x00\x00\x00\x02" ++ "hi\x00" ++ "\x00" ++ "\x00\x00\x00\x08" ++ "\x00\x00\x00\x01\x00\x00\x00\x02";
    var r: Reader = .init(body, "qitsau", .big);
    try testing.expectEqual(5, try r.uint16());
    try testing.expectEqual(-2, try r.int32());
    try testing.expectEqual(256, try r.uint64());
    try testing.expectEqualStrings("hi", try r.string());
    var a = try r.array();
    try testing.expectEqual(1, try a.uint32());
    try testing.expectEqual(2, try a.uint32());
    try testing.expectEqual(null, a.peek());
}

test "the Hello call is encoded byte for byte" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encode(gpa, &out, .{ .header = hello_header, .body = "" });
    try testing.expectEqualSlices(u8, hello_vector, out.items);
    try testing.expectEqual(128, try messageLength(hello_vector[0..16], default_max_message_len));
}

test "the Hello call decodes" {
    const m = try decode(hello_vector);
    try testing.expectEqual(.little, m.header.endian);
    try testing.expectEqual(.method_call, m.header.kind);
    try testing.expectEqual(1, m.header.serial);
    try testing.expectEqualStrings("/org/freedesktop/DBus", m.header.fields.path.?);
    try testing.expectEqualStrings("org.freedesktop.DBus", m.header.fields.interface.?);
    try testing.expectEqualStrings("Hello", m.header.fields.member.?);
    try testing.expectEqualStrings("org.freedesktop.DBus", m.header.fields.destination.?);
    try testing.expectEqual(null, m.header.fields.sender);
    try testing.expectEqualStrings("", m.header.fields.signature);
    try testing.expectEqual(0, m.body.len);
}

test "a big-endian signal decodes" {
    const m = try decode(be_signal);
    try testing.expectEqual(.big, m.header.endian);
    try testing.expectEqual(.signal, m.header.kind);
    try testing.expectEqual(7, m.header.serial);
    try testing.expectEqualStrings("/a", m.header.fields.path.?);
    try testing.expectEqualStrings("a.b", m.header.fields.interface.?);
    try testing.expectEqualStrings("C", m.header.fields.member.?);
    var r = m.reader();
    try testing.expectEqual(0x01020304, try r.uint32());
}

test "a message with a body, flags and every field round trips" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try encode(gpa, &out, .{
        .header = .{
            .kind = .@"error",
            .flags = .{ .no_reply_expected = true, .allow_interactive_authorization = true },
            .serial = 0x10203,
            .fields = .{
                .path = "/p",
                .interface = "a.b",
                .member = "m",
                .error_name = "a.Error",
                .reply_serial = 4,
                .destination = ":1.2",
                .sender = "org.x",
                .signature = "s",
                .unix_fds = 1,
            },
        },
        .body = "\x02\x00\x00\x00ok\x00",
    });
    try testing.expectEqual(out.items.len, try messageLength(out.items, default_max_message_len));
    const m = try decode(out.items);
    const h = m.header;
    try testing.expectEqual(.@"error", h.kind);
    try testing.expect(h.flags.no_reply_expected and !h.flags.no_auto_start and h.flags.allow_interactive_authorization);
    try testing.expectEqual(0x10203, h.serial);
    try testing.expectEqual(7, h.body_len);
    try testing.expectEqualStrings("a.Error", h.fields.error_name.?);
    try testing.expectEqual(4, h.fields.reply_serial.?);
    try testing.expectEqualStrings(":1.2", h.fields.destination.?);
    try testing.expectEqualStrings("org.x", h.fields.sender.?);
    try testing.expectEqual(1, h.fields.unix_fds.?);
    var r = m.reader();
    try testing.expectEqualStrings("ok", try r.string());
}

test "messageLength waits for 16 bytes and rejects bad endianness, version and size" {
    try testing.expectEqual(null, try messageLength(hello_vector[0..15], default_max_message_len));
    var bad = hello_vector[0..16].*;
    bad[0] = 'x';
    try testing.expectError(error.Malformed, messageLength(&bad, default_max_message_len));
    bad = hello_vector[0..16].*;
    bad[3] = 2;
    try testing.expectError(error.Malformed, messageLength(&bad, default_max_message_len));
    try testing.expectError(error.Malformed, messageLength(hello_vector, 127));
    bad = hello_vector[0..16].*;
    std.mem.writeInt(u32, bad[12..16], max_array_len + 1, .little);
    try testing.expectError(error.Malformed, messageLength(&bad, std.math.maxInt(usize)));
    bad = hello_vector[0..16].*;
    std.mem.writeInt(u32, bad[4..8], 0xffff_ffff, .little);
    try testing.expectError(error.Malformed, messageLength(&bad, max_message_len));
}

test "review of #475: a huge body length is Malformed, not an overflow on 32-bit targets" {
    const prefix = "l\x01\x00\x01" ++ "\xff\xff\xff\xff" ++ "\x01\x00\x00\x00" ++ "\x00\x00\x00\x04";
    try testing.expectError(error.Malformed, messageLength(prefix, default_max_message_len));
}

test "every truncated prefix of a message is rejected" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try sampleMessage(gpa, &out);
    _ = try decode(out.items);
    for (0..out.items.len) |n| {
        const prefix = out.items[0..n];
        if (try messageLength(prefix, default_max_message_len)) |total| try testing.expect(total > n);
        try testing.expectError(error.Malformed, decode(prefix));
    }
}

test "a corrupted message never crashes decoding" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try sampleMessage(gpa, &out);
    const copy = try gpa.dupe(u8, out.items);
    defer gpa.free(copy);
    for (0..copy.len) |i| {
        for ([_]u8{ 0x01, 0x80, 0xff }) |flip| {
            @memcpy(copy, out.items);
            copy[i] ^= flip;
            exercise(copy);
        }
    }
    var prng: std.Random.DefaultPrng = .init(329);
    const random = prng.random();
    for (0..2000) |_| {
        @memcpy(copy, out.items);
        for (0..random.intRangeAtMost(usize, 2, 6)) |_| copy[random.uintLessThan(usize, copy.len)] = random.int(u8);
        exercise(copy);
    }
}

/// Decodes `bytes` and, if that worked, walks the whole body.
fn exercise(bytes: []const u8) void {
    const m = decode(bytes) catch return;
    var r = m.reader();
    while (r.peek() != null) r.skip() catch return;
}

/// Writes `levels` variants, each holding the next, around a byte.
fn nestedVariants(gpa: std.mem.Allocator, out: *std.ArrayList(u8), levels: usize) !void {
    var w: Writer = .init(gpa, out);
    for (0..levels) |_| try w.variant("v");
    try w.variant("y");
    try w.byte(5);
}

test "variants nested past the depth limit are rejected" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try nestedVariants(gpa, &out, max_total_depth - 1);
    var ok: Reader = .init(out.items, "v", .little);
    try ok.skip();
    out.clearRetainingCapacity();
    try nestedVariants(gpa, &out, 1000);
    var bomb: Reader = .init(out.items, "v", .little);
    try testing.expectError(error.Malformed, bomb.skip());
}

test "arrays nested through variants past the depth limit are rejected" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var w: Writer = .init(gpa, &out);
    const deep = @as([32]u8, @splat('a'));
    // v → 32 arrays → v → 32 arrays → y: 66 levels
    try w.variant(&(deep ++ "v".*));
    var marks: [64]Writer.Array = undefined;
    for (marks[0..32]) |*m| m.* = try w.beginArray('a');
    try w.variant(&(deep ++ "y".*));
    for (marks[32..64]) |*m| m.* = try w.beginArray('a');
    var i: usize = 64;
    while (i > 0) {
        i -= 1;
        try w.endArray(marks[i]);
    }
    var r: Reader = .init(out.items, "v", .little);
    try testing.expectError(error.Malformed, r.skip());
}

/// A signal whose body is `elems` elements of `depth` structs nested
/// around `members` bytes: a((...(yy...y)...)).
fn nestedStructs(gpa: std.mem.Allocator, out: *std.ArrayList(u8), depth: usize, members: usize, elems: usize) !void {
    var sig: std.ArrayList(u8) = .empty;
    defer sig.deinit(gpa);
    try sig.append(gpa, 'a');
    try sig.appendNTimes(gpa, '(', depth);
    try sig.appendNTimes(gpa, 'y', members);
    try sig.appendNTimes(gpa, ')', depth);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    var w: Writer = .init(gpa, &body);
    const a = try w.beginArray('(');
    for (0..elems) |_| {
        for (0..depth) |_| try w.structure();
        for (0..members) |_| try w.byte(1);
    }
    try w.endArray(a);
    try encode(gpa, out, .{
        .header = .{ .kind = .signal, .serial = 1, .fields = .{ .path = "/a", .interface = "a.b", .member = "C", .signature = sig.items } },
        .body = body.items,
    });
}

test "review of #475: deeply nested structs cost no more to check than flat ones" {
    // 32 structs around a byte against one struct of 32 bytes: as many
    // type codes per element, so as many steps, not one walk of the rest
    // of the signature per member at every level.
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var steps: [2]usize = undefined;
    for (&steps, [_]usize{ max_depth, 1 }, [_]usize{ 1, max_depth }) |*s, depth, members| {
        out.clearRetainingCapacity();
        try nestedStructs(gpa, &out, depth, members, 1000);
        type_steps = 0;
        _ = try decode(out.items);
        s.* = type_steps;
    }
    if (steps[0] > 2 * steps[1]) {
        std.debug.print("nested: {d} steps, flat: {d}\n", .{ steps[0], steps[1] });
        return error.TestUnexpectedResult;
    }
}

test "review of #475: a 255-byte signature reads without overflow" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // As the signature header field: a body of 255 bytes.
    const ys: [max_signature_len]u8 = @splat('y');
    const body: [max_signature_len]u8 = @splat(7);
    try encode(gpa, &out, .{ .header = .{ .kind = .signal, .serial = 1, .fields = .{ .path = "/a", .interface = "a.b", .member = "C", .signature = &ys } }, .body = &body });
    const m = try decode(out.items);
    try testing.expectEqualStrings(&ys, m.header.fields.signature);
    var r = m.reader();
    for (0..max_signature_len) |_| try testing.expectEqual(7, try r.byte());
    try testing.expectEqual(null, r.peek());

    // As a variant's: a struct of 253 bytes.
    var sig: [max_signature_len]u8 = @splat('y');
    sig[0] = '(';
    sig[sig.len - 1] = ')';
    var vbody: std.ArrayList(u8) = .empty;
    defer vbody.deinit(gpa);
    var w: Writer = .init(gpa, &vbody);
    try w.variant(&sig);
    try w.structure();
    for (0..sig.len - 2) |_| try w.byte(7);
    out.clearRetainingCapacity();
    try encode(gpa, &out, .{ .header = .{ .kind = .signal, .serial = 1, .fields = .{ .path = "/a", .interface = "a.b", .member = "C", .signature = "v" } }, .body = vbody.items });
    var vr = (try decode(out.items)).reader();
    var v = try vr.variant();
    try testing.expectEqualStrings(&sig, v.sig);
    var st = try v.structure();
    for (0..sig.len - 2) |_| try testing.expectEqual(7, try st.byte());
    try testing.expectEqual(null, st.peek());
}

test "review of #475: empty arrays skip their element type in constant time" {
    // 10000 empty arrays of a 252-code struct against 10000 of bytes: each
    // takes about one step, not a walk of its element type.
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var long: [254]u8 = @splat('y');
    @memcpy(long[0..3], "aa(");
    long[long.len - 1] = ')';
    var steps: [2]usize = undefined;
    for (&steps, [_][]const u8{ &long, "aay" }) |*s, sig| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        var w: Writer = .init(gpa, &body);
        const a = try w.beginArray('a');
        for (0..10000) |_| try w.endArray(try w.beginArray(sig[2]));
        try w.endArray(a);
        out.clearRetainingCapacity();
        try encode(gpa, &out, .{ .header = .{ .kind = .signal, .serial = 1, .fields = .{ .path = "/a", .interface = "a.b", .member = "C", .signature = sig } }, .body = body.items });
        type_steps = 0;
        _ = try decode(out.items);
        s.* = type_steps;
    }
    if (steps[0] > 2 * steps[1]) {
        std.debug.print("long: {d} steps, bytes: {d}\n", .{ steps[0], steps[1] });
        return error.TestUnexpectedResult;
    }
}

test "huge array lengths are rejected" {
    var r: Reader = .init("\xff\xff\xff\x7f\x01\x02", "ay", .little);
    try testing.expectError(error.Malformed, r.skip());
    r = .init("\x01\x00\x00\x04" ++ "\x00\x00\x00\x00", "ai", .little);
    try testing.expectError(error.Malformed, r.array());
}

test "nonzero padding is rejected" {
    var r: Reader = .init("\x01\x00\x00\x00" ++ "\x02\x00\x00\x00", "yu", .little);
    _ = try r.byte();
    _ = try r.uint32();
    r = .init("\x01\x00\x01\x00" ++ "\x02\x00\x00\x00", "yu", .little);
    _ = try r.byte();
    try testing.expectError(error.Malformed, r.uint32());
    // the padding before an empty array's first struct
    r = .init("\x00\x00\x00\x00" ++ "\x00\x00\x00\x01", "a(i)", .little);
    try testing.expectError(error.Malformed, r.skip());
}

test "invalid UTF-8, interior nuls, missing nuls and bad booleans are rejected" {
    for ([_][]const u8{
        "\x01\x00\x00\x00\xff\x00",
        "\x03\x00\x00\x00a\x00b\x00",
        "\x01\x00\x00\x00ab",
        "\x05\x00\x00\x00ab\x00",
    }) |body| {
        var r: Reader = .init(body, "s", .little);
        try testing.expectError(error.Malformed, r.string());
    }
    var r: Reader = .init("\x02\x00\x00\x00", "b", .little);
    try testing.expectError(error.Malformed, r.boolean());
    r = .init("\x02\x00\x00\x00a/\x00", "o", .little);
    try testing.expectError(error.Malformed, r.objectPath());
    r = .init("\x01a\x00", "g", .little);
    try testing.expectError(error.Malformed, r.signature());
    r = .init("\x02ii\x00\x00\x00\x00\x00\x00\x00\x00\x00", "v", .little);
    try testing.expectError(error.Malformed, r.variant());
}

test "an array's elements must end at its stated length" {
    // 6 bytes of u32s: the second element runs past the end
    var r: Reader = .init("\x06\x00\x00\x00" ++ "\x01\x00\x00\x00\x02\x00\x00\x00", "au", .little);
    try testing.expectError(error.Malformed, r.array());
    r = .init("\x08\x00\x00\x00" ++ "\x01\x00\x00\x00\x02\x00\x00\x00", "au", .little);
    var a = try r.array();
    _ = try a.uint32();
    _ = try a.uint32();
    try testing.expectEqual(null, a.peek());
    try testing.expectError(error.Malformed, a.uint32());
}

test "a read of the wrong type is Malformed" {
    var r: Reader = .init("\x01\x00\x00\x00", "u", .little);
    try testing.expectError(error.Malformed, r.int32());
    try testing.expectEqual(1, try r.uint32());
    try testing.expectError(error.Malformed, r.byte());
    r = .init("", "ab", .little);
    try testing.expectError(error.Malformed, r.skip());
}

test "skip moves past a value of any type" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try sampleMessage(gpa, &out);
    const m = try decode(out.items);
    var r = m.reader();
    try r.skip();
    try r.skip();
    try testing.expectEqualStrings("/x/y", try r.objectPath());
    try r.skip();
    try testing.expectEqual(null, r.peek());
    try testing.expectError(error.Malformed, r.skip());
}

test "each message type needs its header fields" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // a call turned into a return (no reply serial) or an error (no error
    // name or reply serial)
    for ([_]u8{ 2, 3 }) |kind| {
        var bytes = hello_vector.*;
        bytes[1] = kind;
        try testing.expectError(error.Malformed, decode(&bytes));
    }
    var bytes = hello_vector.*;
    bytes[1] = 0;
    try testing.expectError(error.Malformed, decode(&bytes));
    // an unknown type decodes, to be ignored
    bytes[1] = 9;
    try testing.expectEqual(@as(Header.Kind, @fromBackingInt(@intCast(9))), (try decode(&bytes)).header.kind);
    bytes = hello_vector.*;
    bytes[8] = 0; // serial 0
    try testing.expectError(error.Malformed, decode(&bytes));

    const Case = struct { kind: Header.Kind, fields: Fields };
    for ([_]Case{
        .{ .kind = .method_call, .fields = .{ .path = "/a" } },
        .{ .kind = .method_call, .fields = .{ .member = "M" } },
        .{ .kind = .method_return, .fields = .{} },
        .{ .kind = .method_return, .fields = .{ .reply_serial = 0 } },
        .{ .kind = .@"error", .fields = .{ .reply_serial = 1 } },
        .{ .kind = .@"error", .fields = .{ .error_name = "a.B" } },
        .{ .kind = .signal, .fields = .{ .path = "/a", .member = "M" } },
        .{ .kind = .method_call, .fields = .{ .path = "/a", .member = "a.b" } },
        .{ .kind = .method_call, .fields = .{ .path = "/a", .member = "M", .interface = "ab" } },
        .{ .kind = .method_call, .fields = .{ .path = "/a", .member = "M", .destination = "a" } },
        .{ .kind = .method_call, .fields = .{ .path = "/a", .member = "M", .sender = "1" } },
        .{ .kind = .@"error", .fields = .{ .reply_serial = 1, .error_name = "E" } },
        .{ .kind = .method_call, .fields = .{ .path = "/a", .member = "M", .signature = "a" } },
    }) |c| {
        try testing.expectError(error.Invalid, encode(gpa, &out, .{
            .header = .{ .kind = c.kind, .serial = 1, .fields = c.fields },
            .body = "",
        }));
        try testing.expectEqual(0, out.items.len);
    }
    var h = hello_header;
    h.serial = 0;
    try testing.expectError(error.Invalid, encode(gpa, &out, .{ .header = h, .body = "" }));
    // a body needs a signature that matches it
    try testing.expectError(error.Invalid, encode(gpa, &out, .{ .header = hello_header, .body = "\x01" }));
    try testing.expectEqual(0, out.items.len);
}

test "unknown header fields are skipped; repeated and mistyped ones are not" {
    var bytes = hello_vector.*;
    bytes[96] = 0x7f; // destination becomes an unknown field
    const m = try decode(&bytes);
    try testing.expectEqual(null, m.header.fields.destination);
    bytes[96] = 2; // a second interface
    try testing.expectError(error.Malformed, decode(&bytes));
    bytes = hello_vector.*;
    bytes[96] = 5; // a reply serial held as a string
    try testing.expectError(error.Malformed, decode(&bytes));
    bytes = hello_vector.*;
    bytes[96] = 0; // field code 0
    try testing.expectError(error.Malformed, decode(&bytes));
    bytes = hello_vector.*;
    bytes[127] = 1; // nonzero padding after the fields
    try testing.expectError(error.Malformed, decode(&bytes));
}

test "a body must match its signature exactly" {
    const gpa = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const header: Header = .{ .kind = .signal, .serial = 1, .fields = .{ .path = "/a", .interface = "a.b", .member = "C", .signature = "y" } };
    try testing.expectError(error.Invalid, encode(gpa, &out, .{ .header = header, .body = "\x01\x02" }));
    try testing.expectError(error.Invalid, encode(gpa, &out, .{ .header = header, .body = "" }));
    try encode(gpa, &out, .{ .header = header, .body = "\x01" });
    _ = try decode(out.items);
    // the same message with a byte the signature doesn't account for
    try out.append(gpa, 2);
    std.mem.writeInt(u32, out.items[4..8], 2, .little);
    try testing.expectError(error.Malformed, decode(out.items));
}
