// SPDX-License-Identifier: MIT

//! Encrypted PDFs: the Standard security handler, opened with the empty
//! user password (most encrypted PDFs: anyone may read them, the owner
//! password only guards permissions). RC4 of 40 to 128 bits (revisions 2
//! to 4), AES-128 (revision 4, `AESV2`) and AES-256 (revisions 5 and 6,
//! `AESV3`), each object's strings and streams decrypted with its own
//! key.
//!
//! Spec: ISO 32000-1 (PDF 1.7), 7.6 Encryption (Algorithms 1, 2, 4, 5,
//! crypt filters); ISO 32000-2 (PDF 2.0), 7.6.4.3.3 and 7.6.4.3.4
//! (Algorithms 2.A and 2.B, revision 6); Adobe Supplement to ISO 32000,
//! ExtensionLevel 3 (revision 5).
//!
//! Untrusted input: every field's length is checked; a handler that
//! isn't the Standard one, an unknown revision or a user password that
//! isn't empty is `Unsupported` (the file stays `Encrypted`).
// ponytail: no passwords asked for (only the empty one is tried), no
// public-key handlers, and crypt filters other than the stream and
// string defaults (a stream's own `/Crypt` filter naming another one)
// decrypt as the default.

const std = @import("std");
const syntax = @import("syntax.zig");
const testing = std.testing;

const Dict = syntax.Dict;
const Ref = syntax.Ref;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

/// Why a document's encryption can't be undone.
pub const Error = error{Unsupported};

/// How a string or stream is encrypted.
pub const Method = enum { none, rc4, aes128, aes256 };

/// Algorithm 2's padding: what an empty password becomes.
const pad = [32]u8{
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
};

/// A document's file key and how its strings and streams are encrypted.
pub const Handler = struct {
    key: [32]u8 = @splat(0),
    len: usize,
    streams: Method,
    strings: Method,
    /// Metadata streams are encrypted too (`EncryptMetadata`).
    metadata: bool = true,

    /// The handler for an `Encrypt` dictionary (its values direct) and
    /// the first string of the trailer's `ID`, with the empty user
    /// password.
    pub fn init(enc: Dict, id: []const u8) Error!Handler {
        const filter = enc.get("Filter") orelse return error.Unsupported;
        if (filter != .name or !std.mem.eql(u8, filter.name, "Standard")) return error.Unsupported;
        const v = int(enc.get("V")) orelse 0;
        const r = int(enc.get("R")) orelse return error.Unsupported;
        const o = str(enc.get("O")) orelse return error.Unsupported;
        const u = str(enc.get("U")) orelse return error.Unsupported;
        const metadata = if (enc.get("EncryptMetadata")) |m| !(m == .boolean and !m.boolean) else true;
        var h: Handler = .{ .len = 0, .streams = .rc4, .strings = .rc4, .metadata = metadata };
        switch (v) {
            1, 2 => {
                const bits = if (v == 1) 40 else int(enc.get("Length")) orelse 40;
                if (bits < 40 or bits > 128 or @mod(bits, 8) != 0) return error.Unsupported;
                h.len = @intCast(@divExact(bits, 8));
            },
            4, 5 => {
                h.streams = try methodOf(enc, "StmF");
                h.strings = try methodOf(enc, "StrF");
                h.len = if (v == 5) 32 else 16;
                // RC4 under V 4: the crypt filter's Length, bits by the
                // spec, bytes as Acrobat writes it (MuPDF reads both).
                if (v == 4 and (h.streams == .rc4 or h.strings == .rc4)) {
                    const n = cfLength(enc, if (h.streams == .rc4) "StmF" else "StrF") orelse 128;
                    const bytes = if (n <= 16) n else if (@mod(n, 8) == 0) @divExact(n, 8) else 0;
                    if (bytes < 5 or bytes > 16) return error.Unsupported;
                    h.len = @intCast(bytes);
                }
                if ((h.streams == .aes256 or h.strings == .aes256) != (v == 5)) return error.Unsupported;
            },
            else => return error.Unsupported,
        }
        // Each revision with the versions it goes with: a 40-bit key (R 2)
        // under an AES method would leave AES short of its key.
        const fits = switch (r) {
            2, 3 => v == 1 or v == 2,
            4 => v == 4 or v == 2,
            5, 6 => v == 5,
            else => false,
        };
        if (!fits) return error.Unsupported;
        switch (r) {
            2, 3, 4 => {
                if (o.len < 32 or u.len < 32) return error.Unsupported;
                const p: u32 = @bitCast(@as(i32, @truncate(int(enc.get("P")) orelse return error.Unsupported)));
                if (r == 2) h.len = 5;
                const k = key(o[0..32], p, id, @intCast(r), h.len, metadata);
                @memcpy(h.key[0..h.len], k[0..h.len]);
                const want = userCheck(k[0..h.len], @intCast(r), id);
                const n: usize = if (r == 2) 32 else 16;
                if (!std.mem.eql(u8, want[0..n], u[0..n])) return error.Unsupported;
            },
            5, 6 => {
                const ue = str(enc.get("UE")) orelse return error.Unsupported;
                if (v != 5 or u.len < 48 or ue.len < 32) return error.Unsupported;
                const check = hash(@intCast(r), "", u[32..40]);
                if (!std.mem.eql(u8, &check, u[0..32])) return error.Unsupported;
                const ik = hash(@intCast(r), "", u[40..48]);
                // The file key: UE decrypted, AES-256 CBC with no IV.
                const ctx = Aes256.initDec(ik);
                var prev: [16]u8 = @splat(0);
                for (0..2) |b| {
                    var out: [16]u8 = undefined;
                    ctx.decrypt(&out, ue[b * 16 ..][0..16]);
                    for (h.key[b * 16 ..][0..16], out, prev) |*d, x, pv| d.* = x ^ pv;
                    prev = ue[b * 16 ..][0..16].*;
                }
            },
            else => return error.Unsupported,
        }
        return h;
    }

    /// `data` decrypted, a string or a stream of object `ref`, allocated
    /// with `a`. AES data too short for its IV, or not whole blocks, is
    /// empty; bad padding is kept as it is.
    pub fn decrypt(h: *const Handler, a: std.mem.Allocator, ref: Ref, data: []const u8, stream: bool) std.mem.Allocator.Error![]const u8 {
        const m = if (stream) h.streams else h.strings;
        var ok: [16]u8 = undefined;
        const k = switch (m) {
            .none => return data,
            .aes256 => if (h.len == 32) h.key[0..32] else return "",
            else => blk: {
                var md = Md5.init(.{});
                md.update(h.key[0..h.len]);
                md.update(&.{ @truncate(ref.num), @truncate(ref.num >> 8), @truncate(ref.num >> 16), @truncate(ref.gen), @truncate(ref.gen >> 8) });
                if (m == .aes128) md.update("sAlT");
                md.final(&ok);
                if (m == .aes128 and h.len != 16) return "";
                break :blk ok[0..@min(h.len + 5, 16)];
            },
        };
        if (m == .rc4) {
            const out = try a.alloc(u8, data.len);
            rc4(k, data, out);
            return out;
        }
        if (data.len < 32 or data.len % 16 != 0) return "";
        const out = try a.alloc(u8, data.len - 16);
        if (m == .aes256) cbc(Aes256, k[0..32].*, data, out) else cbc(Aes128, k[0..16].*, data, out);
        // PKCS #7 padding off, when it's there.
        const n = out[out.len - 1];
        if (n >= 1 and n <= 16) {
            for (out[out.len - n ..]) |x| {
                if (x != n) break;
            } else return out[0 .. out.len - n];
        }
        return out;
    }
};

fn int(o: ?syntax.Object) ?i64 {
    return switch (o orelse return null) {
        .integer => |i| i,
        else => null,
    };
}

fn str(o: ?syntax.Object) ?[]const u8 {
    return switch (o orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// A crypt filter's method: `StmF`/`StrF` names one in `CF`, or
/// `Identity` (none).
fn methodOf(enc: Dict, which: []const u8) Error!Method {
    const name = enc.get(which) orelse return .none;
    if (name != .name) return error.Unsupported;
    return methodNamed(enc, name.name);
}

/// The method of the crypt filter named `name` in `enc`'s `CF`
/// (`Identity`: none).
pub fn methodNamed(enc: Dict, name: []const u8) Error!Method {
    if (std.mem.eql(u8, name, "Identity")) return .none;
    const cf = enc.get("CF") orelse return error.Unsupported;
    if (cf != .dict) return error.Unsupported;
    const f = cf.dict.get(name) orelse return error.Unsupported;
    if (f != .dict) return error.Unsupported;
    const cfm = f.dict.get("CFM") orelse return .none;
    if (cfm != .name) return error.Unsupported;
    const M = enum { None, V2, AESV2, AESV3 };
    return switch (std.meta.stringToEnum(M, cfm.name) orelse return error.Unsupported) {
        .None => .none,
        .V2 => .rc4,
        .AESV2 => .aes128,
        .AESV3 => .aes256,
    };
}

/// The `Length` of the crypt filter `which` (`StmF`, `StrF`) names.
fn cfLength(enc: Dict, which: []const u8) ?i64 {
    const name = enc.get(which) orelse return null;
    if (name != .name) return null;
    const cf = enc.get("CF") orelse return null;
    if (cf != .dict) return null;
    const f = cf.dict.get(name.name) orelse return null;
    if (f != .dict) return null;
    return int(f.dict.get("Length"));
}

/// Algorithm 2: the file key from the empty password.
fn key(o: *const [32]u8, p: u32, id: []const u8, r: u8, n: usize, metadata: bool) [16]u8 {
    var md = Md5.init(.{});
    md.update(&pad);
    md.update(o);
    md.update(&std.mem.toBytes(std.mem.nativeToLittle(u32, p)));
    md.update(id);
    if (r >= 4 and !metadata) md.update(&.{ 0xff, 0xff, 0xff, 0xff });
    var k: [16]u8 = undefined;
    md.final(&k);
    if (r >= 3) for (0..50) |_| Md5.hash(k[0..n], &k, .{});
    return k;
}

/// Algorithms 4 and 5: what `U` holds when the user password is empty.
fn userCheck(k: []const u8, r: u8, id: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    if (r == 2) {
        rc4(k, &pad, &out);
        return out;
    }
    var md = Md5.init(.{});
    md.update(&pad);
    md.update(id);
    var x: [16]u8 = undefined;
    md.final(&x);
    rc4(k, &x, out[0..16]);
    var ki: [16]u8 = undefined;
    for (1..20) |i| {
        for (ki[0..k.len], k) |*d, b| d.* = b ^ @as(u8, @intCast(i));
        x = out[0..16].*;
        rc4(ki[0..k.len], &x, out[0..16]);
    }
    // Bytes 16..32 are arbitrary padding (Algorithm 5): never compared.
    @memset(out[16..], 0);
    return out;
}

/// Revision 5's hash (SHA-256 of the password and salt) or revision 6's
/// (Algorithm 2.B), with no user data: the user password's.
fn hash(r: u8, pw: []const u8, salt: []const u8) [32]u8 {
    var k: [64]u8 = undefined;
    var h = Sha256.init(.{});
    h.update(pw);
    h.update(salt);
    h.final(k[0..32]);
    if (r == 5) return k[0..32].*;
    var klen: usize = 32;
    // K1 is 64 copies of the password and K: at most 64 × (127 + 64).
    var k1: [64 * (127 + 64)]u8 = undefined;
    var e: [k1.len]u8 = undefined;
    var round: usize = 0;
    while (true) : (round += 1) {
        const piece = pw.len + klen;
        for (0..64) |i| {
            @memcpy(k1[i * piece ..][0..pw.len], pw);
            @memcpy(k1[i * piece + pw.len ..][0..klen], k[0..klen]);
        }
        const n = 64 * piece;
        // AES-128 CBC, key K[0..16], IV K[16..32], no padding (n is a
        // multiple of 64).
        const ctx = Aes128.initEnc(k[0..16].*);
        var prev: [16]u8 = k[16..32].*;
        var b: usize = 0;
        while (b < n) : (b += 16) {
            var in: [16]u8 = undefined;
            for (&in, k1[b..][0..16], prev) |*d, x, pv| d.* = x ^ pv;
            ctx.encrypt(e[b..][0..16], &in);
            prev = e[b..][0..16].*;
        }
        var sum: u32 = 0;
        for (e[0..16]) |x| sum += x;
        switch (sum % 3) {
            0 => {
                Sha256.hash(e[0..n], k[0..32], .{});
                klen = 32;
            },
            1 => {
                Sha384.hash(e[0..n], k[0..48], .{});
                klen = 48;
            },
            else => {
                Sha512.hash(e[0..n], k[0..64], .{});
                klen = 64;
            },
        }
        // At least 64 rounds, then until the last byte of E is no more
        // than the round number less 32 (bounded: that byte is ≤ 255).
        if (round >= 63 and e[n - 1] <= round + 1 - 32) break;
    }
    return k[0..32].*;
}

/// CBC decryption of `data` (its first block the IV) into `out`.
fn cbc(comptime Aes: type, k: [Aes.key_bits / 8]u8, data: []const u8, out: []u8) void {
    const ctx = Aes.initDec(k);
    var b: usize = 16;
    while (b < data.len) : (b += 16) {
        var x: [16]u8 = undefined;
        ctx.decrypt(&x, data[b..][0..16]);
        for (out[b - 16 ..][0..16], x, data[b - 16 ..][0..16]) |*d, p, iv| d.* = p ^ iv;
    }
}

/// RC4 of `in` into `out` (the same length) with key `k`.
pub fn rc4(k: []const u8, in: []const u8, out: []u8) void {
    var s: [256]u8 = undefined;
    for (&s, 0..) |*x, i| x.* = @intCast(i);
    var j: u8 = 0;
    for (0..256) |i| {
        j +%= s[i] +% k[i % k.len];
        std.mem.swap(u8, &s[i], &s[j]);
    }
    var i: u8 = 0;
    j = 0;
    for (in, out) |c, *o| {
        i +%= 1;
        j +%= s[i];
        std.mem.swap(u8, &s[i], &s[j]);
        o.* = c ^ s[s[i] +% s[j]];
    }
}

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

// The values below are Python's (hashlib and the `cryptography`
// package): another implementation of the same algorithms.
const test_o: [32]u8 = blk: {
    var o: [32]u8 = undefined;
    for (&o, 0..) |*x, i| x.* = i;
    break :blk o;
};
const test_id = hex("0123456789abcdeffedcba9876543210");

fn testDict(a: std.mem.Allocator, pairs: []const struct { []const u8, syntax.Object }) !Dict {
    const keys = try a.alloc([]const u8, pairs.len);
    const values = try a.alloc(syntax.Object, pairs.len);
    for (pairs, keys, values) |p, *k, *v| {
        k.* = p[0];
        v.* = p[1];
    }
    return .{ .keys = keys, .values = values };
}

test "RC4: the usual test vector" {
    var out: [9]u8 = undefined;
    rc4("Key", "Plaintext", &out);
    try testing.expectEqualSlices(u8, &hex("bbf316e8d940af0ad3"), &out);
}

test "revisions 2 and 3: the file key and U from the empty password" {
    const k2 = key(&test_o, @bitCast(@as(i32, -1028)), &test_id, 2, 5, true);
    try testing.expectEqualSlices(u8, &hex("4a543a4970"), k2[0..5]);
    try testing.expectEqualSlices(u8, &hex("78d03225f8435a94d4d79d10f9b0b39d617268cb8f33af37f6c8e442cfee2734"), &userCheck(k2[0..5], 2, &test_id));
    const k3 = key(&test_o, @bitCast(@as(i32, -1028)), &test_id, 3, 16, true);
    try testing.expectEqualSlices(u8, &hex("171a407740aaf188596d654f5ba9722c"), &k3);
    try testing.expectEqualSlices(u8, &hex("4a19fd9d58416e888987d1cccc2c957a"), userCheck(&k3, 3, &test_id)[0..16]);
}

test "revision 2: a 40-bit key, all of U compared, object keys of 10 bytes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var u = hex("78d03225f8435a94d4d79d10f9b0b39d617268cb8f33af37f6c8e442cfee2734");
    const enc = try testDict(a, &.{
        // A Length V 2 allows, but revision 2's key is 40 bits whatever it says.
        .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 2 } },      .{ "R", .{ .integer = 2 } }, .{ "Length", .{ .integer = 128 } },
        .{ "P", .{ .integer = -1028 } },        .{ "O", .{ .string = &test_o } }, .{ "U", .{ .string = &u } },
    });
    const h = try Handler.init(enc, &test_id);
    try testing.expectEqual(5, h.len);
    try testing.expectEqualStrings("Hello, PDF!", try h.decrypt(a, .{ .num = 7, .gen = 0 }, &hex("1e7a8cd10de54c8dbe3ea1"), false));
    // Revision 2 compares all 32 bytes of U.
    u[20] ^= 1;
    try testing.expectError(error.Unsupported, Handler.init(enc, &test_id));
}

test "metadata left in the clear changes the file key (revision 4)" {
    const k = key(&test_o, @bitCast(@as(i32, -1028)), &test_id, 4, 16, false);
    try testing.expectEqualSlices(u8, &hex("30281278305101ab5c57bf7cef1141be"), &k);
}

test "revision 6: Algorithm 2.B, and the file key out of UE" {
    try testing.expectEqualSlices(u8, &hex("972a93fd748c96db7be45a8619e8c3003f96277ae50a7db1fab6c91e4eb4f44e"), &hash(6, "", &.{ 40, 41, 42, 43, 44, 45, 46, 47 }));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var u: [48]u8 = undefined;
    u[0..32].* = hex("972a93fd748c96db7be45a8619e8c3003f96277ae50a7db1fab6c91e4eb4f44e");
    for (u[32..48], 40..) |*x, i| x.* = @intCast(i);
    const cf = try testDict(a, &.{.{ "StdCF", .{ .dict = try testDict(a, &.{.{ "CFM", .{ .name = "AESV3" } }}) } }});
    const enc = try testDict(a, &.{
        .{ "Filter", .{ .name = "Standard" } },             .{ "V", .{ .integer = 5 } },       .{ "R", .{ .integer = 6 } },
        .{ "O", .{ .string = &(@as([48]u8, @splat(0))) } }, .{ "U", .{ .string = &u } },       .{ "UE", .{ .string = &hex("dce6ef7d1d657b849c7e8c2a81ff730fd4a4e2c131dcc15424f9cc8e00dc4877") } },
        .{ "CF", .{ .dict = cf } },                         .{ "StmF", .{ .name = "StdCF" } }, .{ "StrF", .{ .name = "StdCF" } },
    });
    const h = try Handler.init(enc, &test_id);
    var want: [32]u8 = undefined;
    for (&want, 100..) |*x, i| x.* = @intCast(i);
    try testing.expectEqualSlices(u8, &want, &h.key);
    const data = hex("c8c9cacbcccdcecfd0d1d2d3d4d5d6d70e5841f854d65fc7e89ee086a52c20d9");
    try testing.expectEqualStrings("Hello, PDF!", try h.decrypt(a, .{ .num = 7, .gen = 0 }, &data, false));
    // A wrong U: another password is needed.
    u[0] ^= 1;
    try testing.expectError(error.Unsupported, Handler.init(enc, &test_id));
}

test "revision 4 with AESV2: each object's key salted, padding off" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k3 = key(&test_o, @bitCast(@as(i32, -1028)), &test_id, 4, 16, true);
    const u = userCheck(&k3, 4, &test_id);
    const cf = try testDict(a, &.{.{ "StdCF", .{ .dict = try testDict(a, &.{.{ "CFM", .{ .name = "AESV2" } }}) } }});
    const enc = try testDict(a, &.{
        .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 4 } }, .{ "R", .{ .integer = 4 } }, .{ "P", .{ .integer = -1028 } },
        .{ "O", .{ .string = &test_o } },       .{ "U", .{ .string = &u } }, .{ "CF", .{ .dict = cf } },  .{ "StmF", .{ .name = "StdCF" } },
        .{ "StrF", .{ .name = "Identity" } },
    });
    const h = try Handler.init(enc, &test_id);
    try testing.expectEqual(Method.aes128, h.streams);
    try testing.expectEqual(Method.none, h.strings);
    const data = hex("101112131415161718191a1b1c1d1e1f6bac851ab18cd8ccbbdd7d8af348f468");
    try testing.expectEqualStrings("Hello, PDF!", try h.decrypt(a, .{ .num = 7, .gen = 0 }, &data, true));
    // AESV3 under V 4: refused, the user check passing or not.
    const cf3 = try testDict(a, &.{.{ "StdCF", .{ .dict = try testDict(a, &.{.{ "CFM", .{ .name = "AESV3" } }}) } }});
    var enc3 = enc;
    const values = try a.dupe(syntax.Object, enc.values);
    for (enc.keys, values) |k, *v| if (std.mem.eql(u8, k, "CF")) {
        v.* = .{ .dict = cf3 };
    };
    enc3.values = values;
    try testing.expectError(error.Unsupported, Handler.init(enc3, &test_id));
    // Strings by Identity: as they are.
    try testing.expectEqualStrings("abc", try h.decrypt(a, .{ .num = 7, .gen = 0 }, "abc", false));
    // Cut short or not whole blocks: nothing, never a read past the end.
    try testing.expectEqualStrings("", try h.decrypt(a, .{ .num = 7, .gen = 0 }, data[0..20], true));
    try testing.expectEqualStrings("", try h.decrypt(a, .{ .num = 7, .gen = 0 }, data[0..16], true));
}

test "revision 4 with RC4 (V2): the crypt filter's Length sets the key, in bytes or bits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { i64, usize }{ .{ 5, 5 }, .{ 40, 5 }, .{ 16, 16 }, .{ 128, 16 } }) |c| {
        const k = key(&test_o, @bitCast(@as(i32, -1028)), &test_id, 4, c[1], true);
        const u = userCheck(k[0..c[1]], 4, &test_id);
        const cf = try testDict(a, &.{.{ "StdCF", .{ .dict = try testDict(a, &.{ .{ "CFM", .{ .name = "V2" } }, .{ "Length", .{ .integer = c[0] } } }) } }});
        const enc = try testDict(a, &.{
            .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 4 } }, .{ "R", .{ .integer = 4 } }, .{ "P", .{ .integer = -1028 } },
            .{ "O", .{ .string = &test_o } },       .{ "U", .{ .string = &u } }, .{ "CF", .{ .dict = cf } },  .{ "StmF", .{ .name = "StdCF" } },
            .{ "StrF", .{ .name = "StdCF" } },
        });
        const h = try Handler.init(enc, &test_id);
        try testing.expectEqual(c[1], h.len);
    }
}

test "revision 3 RC4 objects: a key per object number and generation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k3 = key(&test_o, @bitCast(@as(i32, -1028)), &test_id, 3, 16, true);
    var u = userCheck(&k3, 3, &test_id);
    const enc = try testDict(a, &.{
        .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 2 } },      .{ "R", .{ .integer = 3 } }, .{ "Length", .{ .integer = 128 } },
        .{ "P", .{ .integer = -1028 } },        .{ "O", .{ .string = &test_o } }, .{ "U", .{ .string = &u } },
    });
    const h = try Handler.init(enc, &test_id);
    var ct: [11]u8 = undefined;
    rc4(&hex("e1e2c0e913221909e6f549603797da48"), "Hello, PDF!", &ct);
    try testing.expectEqualStrings("Hello, PDF!", try h.decrypt(a, .{ .num = 7, .gen = 0 }, &ct, false));
    try testing.expect(!std.mem.eql(u8, "Hello, PDF!", try h.decrypt(a, .{ .num = 8, .gen = 0 }, &ct, false)));
    // Only U's first 16 bytes count in revision 3.
    u[20] ^= 1;
    _ = try Handler.init(enc, &test_id);
    u[0] ^= 1;
    try testing.expectError(error.Unsupported, Handler.init(enc, &test_id));
}

test "what isn't the Standard handler, or doesn't fit it, is unsupported" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][]const struct { []const u8, syntax.Object }{
        &.{.{ "Filter", .{ .name = "Adobe.PubSec" } }},
        &.{ .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 2 } }, .{ "R", .{ .integer = 3 } }, .{ "O", .{ .string = "short" } }, .{ "U", .{ .string = "short" } }, .{ "P", .{ .integer = 0 } } },
        &.{ .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 2 } }, .{ "R", .{ .integer = 3 } }, .{ "Length", .{ .integer = 129 } }, .{ "O", .{ .string = &test_o } }, .{ "U", .{ .string = &test_o } }, .{ "P", .{ .integer = 0 } } },
        &.{ .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 9 } }, .{ "R", .{ .integer = 3 } }, .{ "O", .{ .string = &test_o } }, .{ "U", .{ .string = &test_o } }, .{ "P", .{ .integer = 0 } } },
        &.{ .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 5 } }, .{ "R", .{ .integer = 6 } }, .{ "O", .{ .string = &test_o } }, .{ "U", .{ .string = &test_o } }, .{ "StmF", .{ .name = "X" } } },
        // Revision 2's 40-bit key under AESV2 (V 4): refused, never a
        // short AES key.
        &.{ .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 4 } }, .{ "R", .{ .integer = 2 } }, .{ "O", .{ .string = &test_o } }, .{ "U", .{ .string = &hex("78d03225f8435a94d4d79d10f9b0b39d617268cb8f33af37f6c8e442cfee2734") } }, .{ "P", .{ .integer = -1028 } }, .{ "CF", .{ .dict = try testDict(a, &.{.{ "S", .{ .dict = try testDict(a, &.{.{ "CFM", .{ .name = "AESV2" } }}) } }}) } }, .{ "StmF", .{ .name = "S" } } },
        // AES-256 belongs to V 5 only.
        &.{ .{ "Filter", .{ .name = "Standard" } }, .{ "V", .{ .integer = 4 } }, .{ "R", .{ .integer = 4 } }, .{ "O", .{ .string = &test_o } }, .{ "U", .{ .string = &test_o } }, .{ "P", .{ .integer = 0 } }, .{ "CF", .{ .dict = try testDict(a, &.{.{ "S", .{ .dict = try testDict(a, &.{.{ "CFM", .{ .name = "AESV3" } }}) } }}) } }, .{ "StmF", .{ .name = "S" } } },
    };
    for (cases) |c| try testing.expectError(error.Unsupported, Handler.init(try testDict(a, c), &test_id));
}
