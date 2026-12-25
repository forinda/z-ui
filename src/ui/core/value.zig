// SPDX-License-Identifier: MIT

//! Plain values as zui keeps them: a struct of text
//! (`std.ArrayList(u8)`), rows (`std.ArrayList(Row)`), nested structs,
//! bools, numbers, enums and optionals of them. `zui.Form` copies,
//! compares and hashes its values with these; `zui.Persisted` reads them
//! from JSON (RFC 8259, https://www.rfc-editor.org/rfc/rfc8259) and
//! writes them back.
//!
//! JSON's shapes: text a string (UTF-8), rows an array, a struct an
//! object by field name, a bool, a number, an enum its tag's name as a
//! string, null an optional's none. JSON has no infinities or NaN:
//! a float's are the strings "inf", "-inf" and "nan". Read from an
//! untrusted file: any shape or number that doesn't fit is `Malformed`,
//! a field missing takes its default (none: `Malformed`), unknown fields
//! are ignored.

const std = @import("std");

/// What a value is: text, a list of rows, a struct of fields, or a
/// scalar (bool, number, enum or an optional of one).
pub const Kind = enum { text, list, record, scalar };

/// What `Kind` a type is; any other type is a compile error.
pub fn kindOf(comptime S: type) Kind {
    if (S == std.ArrayList(u8)) return .text;
    return switch (@typeInfo(S)) {
        .@"struct" => if (@hasField(S, "items") and @hasField(S, "capacity") and @typeInfo(@FieldType(S, "items")) == .pointer and
            S == std.ArrayList(@typeInfo(@FieldType(S, "items")).pointer.child)) .list else .record,
        .bool, .int, .float, .@"enum" => .scalar,
        .optional => |o| if (kindOf(o.child) == .scalar) .scalar else @compileError("zui: an optional holds a scalar, not " ++ @typeName(o.child)),
        else => @compileError("zui: a value can't be a " ++ @typeName(S)),
    };
}

/// A list's row type.
pub fn Elem(comptime S: type) type {
    return @typeInfo(@FieldType(S, "items")).pointer.child;
}

/// A value as the rules read it: text as is, a number as `{d}` (`{e}`
/// past `buf`), a bool "true" or "", an enum its tag's name, null "".
pub fn textOf(comptime S: type, v: S, buf: *[64]u8) []const u8 {
    if (comptime kindOf(S) == .text) return v.items;
    if (comptime kindOf(S) == .list) {
        // A multi-select's texts, joined: `required` is "pick one".
        // ponytail: cut at 64 bytes, so a length rule past that sees
        // 64; a count rule (pick at most n) when asked.
        var n: usize = 0;
        for (v.items, 0..) |item, k| for ([_][]const u8{ if (k > 0) ", " else "", item.items }) |part| {
            const take = @min(part.len, buf.len - n);
            @memcpy(buf[n..][0..take], part[0..take]);
            n += take;
        };
        return buf[0..n];
    }
    return switch (@typeInfo(S)) {
        .bool => if (v) "true" else "",
        .int => std.fmt.bufPrint(buf, "{d}", .{v}) catch unreachable, // an int fits 64 bytes
        .float => std.fmt.bufPrint(buf, "{d}", .{v}) catch std.fmt.bufPrint(buf, "{e}", .{v}) catch unreachable,
        .@"enum" => @tagName(v),
        .optional => |o| if (v) |inner| textOf(o.child, inner, buf) else "",
        else => comptime unreachable, // kindOf allows nothing else
    };
}

/// A deep copy of `v` (text and rows new, from `gpa`); all or nothing.
pub fn dupeValue(gpa: std.mem.Allocator, comptime S: type, v: S) error{OutOfMemory}!S {
    switch (comptime kindOf(S)) {
        .scalar => return v,
        .text => {
            var out: S = .empty;
            try out.appendSlice(gpa, v.items);
            return out;
        },
        .list => {
            var out: S = .empty;
            errdefer freeValue(gpa, S, &out);
            try out.ensureTotalCapacityPrecise(gpa, v.items.len);
            for (v.items) |row| out.appendAssumeCapacity(try dupeValue(gpa, Elem(S), row));
            return out;
        },
        .record => {
            var out: S = v;
            const info = @typeInfo(S).@"struct";
            var done: usize = 0;
            errdefer inline for (info.field_names, info.field_types, 0..) |name, FT, k| if (k < done) freeValue(gpa, FT, &@field(out, name));
            inline for (info.field_names, info.field_types, 0..) |name, FT, k| {
                @field(out, name) = try dupeValue(gpa, FT, @field(v, name));
                done = k + 1;
            }
            return out;
        },
    }
}

/// Frees what `dupeValue` made; `v` is left empty.
pub fn freeValue(gpa: std.mem.Allocator, comptime S: type, v: *S) void {
    switch (comptime kindOf(S)) {
        .scalar => {},
        .text => v.deinit(gpa),
        .list => {
            for (v.items) |*row| freeValue(gpa, Elem(S), row);
            v.deinit(gpa);
        },
        .record => inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, FT| freeValue(gpa, FT, &@field(v, name)),
    }
}

/// Whether `a` and `b` hold the same values, deeply.
pub fn eqlValue(comptime S: type, a: *const S, b: *const S) bool {
    switch (comptime kindOf(S)) {
        .scalar => return std.meta.eql(a.*, b.*),
        .text => return std.mem.eql(u8, a.items, b.items),
        .list => {
            if (a.items.len != b.items.len) return false;
            for (a.items, b.items) |*x, *y| if (!eqlValue(Elem(S), x, y)) return false;
            return true;
        },
        .record => {
            inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, FT| if (!eqlValue(FT, &@field(a, name), &@field(b, name))) return false;
            return true;
        },
    }
}

/// Feeds `v`'s values, deeply, to `h`.
pub fn hashValue(comptime S: type, v: *const S, h: *std.hash.Wyhash) void {
    switch (comptime kindOf(S)) {
        .scalar => {
            var buf: [64]u8 = undefined;
            const t = textOf(S, v.*, &buf);
            h.update(std.mem.asBytes(&t.len));
            h.update(t);
            // null and false read "" as an empty text would: tell them
            // apart from 0.
            if (@typeInfo(S) == .optional) h.update(&.{@intFromBool(v.* == null)});
        },
        .text => {
            h.update(std.mem.asBytes(&v.items.len));
            h.update(v.items);
        },
        .list => {
            h.update(std.mem.asBytes(&v.items.len));
            for (v.items) |*row| hashValue(Elem(S), row, h);
        },
        .record => inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, FT| hashValue(FT, &@field(v, name), h),
    }
}

/// Why `fromJson` refused a value.
pub const ReadError = error{ OutOfMemory, Malformed };

/// Why `toJson` couldn't write a value: text that isn't UTF-8 (JSON
/// can't hold it) or an enum value with no name; or the writer's.
pub const WriteError = std.json.Stringify.Error || error{InvalidValue};

/// `S` read from `j` (parsed from an untrusted file): a deep copy in
/// `gpa`, all or nothing (free with `freeValue`).
pub fn fromJson(gpa: std.mem.Allocator, comptime S: type, j: std.json.Value) ReadError!S {
    switch (comptime kindOf(S)) {
        .scalar => return scalarFromJson(S, j),
        .text => {
            // std.json's scanner has checked it is UTF-8.
            const str = switch (j) {
                .string => |t| t,
                else => return error.Malformed,
            };
            var out: S = .empty;
            try out.appendSlice(gpa, str);
            return out;
        },
        .list => {
            const rows = switch (j) {
                .array => |a| a.items,
                else => return error.Malformed,
            };
            var out: S = .empty;
            errdefer freeValue(gpa, S, &out);
            try out.ensureTotalCapacityPrecise(gpa, rows.len);
            for (rows) |row| out.appendAssumeCapacity(try fromJson(gpa, Elem(S), row));
            return out;
        },
        .record => {
            const obj = switch (j) {
                .object => |o| o,
                else => return error.Malformed,
            };
            const info = @typeInfo(S).@"struct";
            var out: S = undefined;
            var done: usize = 0;
            errdefer inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FT, attrs, k| {
                if (!attrs.@"comptime" and k < done) freeValue(gpa, FT, &@field(out, name));
            };
            inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, FT, attrs, k| {
                if (!attrs.@"comptime") {
                    if (obj.get(name)) |field| {
                        @field(out, name) = try fromJson(gpa, FT, field);
                    } else if (comptime attrs.defaultValue(FT)) |default| {
                        @field(out, name) = try dupeValue(gpa, FT, default);
                    } else return error.Malformed;
                }
                done = k + 1;
            }
            return out;
        },
    }
}

/// A scalar from JSON: a number within its type, a float's infinities
/// and NaN by name, an enum by its tag's name, null an optional's none.
fn scalarFromJson(comptime S: type, j: std.json.Value) error{Malformed}!S {
    switch (@typeInfo(S)) {
        .bool => return switch (j) {
            .bool => |b| b,
            else => error.Malformed,
        },
        .int => return switch (j) {
            .integer => |n| std.math.cast(S, n) orelse error.Malformed,
            // Past an i64, as written: a u64's top half too.
            .number_string => |t| std.fmt.parseInt(S, t, 10) catch error.Malformed,
            else => error.Malformed,
        },
        .float => {
            const f: f64 = switch (j) {
                .float => |x| x,
                .integer => |n| @floatFromInt(n),
                .string => |t| if (std.mem.eql(u8, t, "inf"))
                    std.math.inf(f64)
                else if (std.mem.eql(u8, t, "-inf"))
                    -std.math.inf(f64)
                else if (std.mem.eql(u8, t, "nan"))
                    std.math.nan(f64)
                else
                    return error.Malformed,
                // Past an i64, as written: a float when it holds it.
                .number_string => |t| blk: {
                    const x = std.fmt.parseFloat(f64, t) catch return error.Malformed;
                    if (std.math.isInf(x)) return error.Malformed;
                    break :blk x;
                },
                else => return error.Malformed,
            };
            const out: S = @floatCast(f);
            // A finite number too large for the type isn't its infinity.
            if (std.math.isInf(out) and !std.math.isInf(f)) return error.Malformed;
            return out;
        },
        .@"enum" => return switch (j) {
            .string => |t| std.meta.stringToEnum(S, t) orelse error.Malformed,
            else => error.Malformed,
        },
        .optional => |o| return switch (j) {
            .null => null,
            else => try scalarFromJson(o.child, j),
        },
        else => comptime unreachable, // kindOf allows nothing else
    }
}

/// Writes `v` as JSON to `w`.
pub fn toJson(comptime S: type, v: *const S, w: *std.json.Stringify) WriteError!void {
    switch (comptime kindOf(S)) {
        .scalar => try scalarToJson(S, v.*, w),
        .text => {
            if (!std.unicode.utf8ValidateSlice(v.items)) return error.InvalidValue;
            try w.write(v.items);
        },
        .list => {
            try w.beginArray();
            for (v.items) |*row| try toJson(Elem(S), row, w);
            try w.endArray();
        },
        .record => {
            const info = @typeInfo(S).@"struct";
            try w.beginObject();
            inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attrs| if (!attrs.@"comptime") {
                try w.objectField(name);
                try toJson(FT, &@field(v, name), w);
            };
            try w.endObject();
        },
    }
}

fn scalarToJson(comptime S: type, v: S, w: *std.json.Stringify) WriteError!void {
    switch (@typeInfo(S)) {
        .bool, .int => try w.write(v),
        .float => {
            // f80 and f128 pass through an f64: one it can't hold
            // wouldn't read back the same, so it isn't written.
            const f: f64 = @floatCast(v);
            if (@as(S, @floatCast(f)) != v and !std.math.isNan(v)) return error.InvalidValue;
            if (std.math.isNan(f)) return w.write("nan");
            if (std.math.isInf(f)) return w.write(if (f > 0) "inf" else "-inf");
            try w.write(f);
        },
        .@"enum" => try w.write(std.enums.tagName(S, v) orelse return error.InvalidValue),
        .optional => |o| if (v) |inner| try scalarToJson(o.child, inner, w) else try w.write(null),
        else => comptime unreachable, // kindOf allows nothing else
    }
}

const testing = std.testing;

const Color = enum { red, green };
const Row = struct { name: std.ArrayList(u8) = .empty, qty: u32 = 0 };
const Sample = struct {
    title: std.ArrayList(u8) = .empty,
    rows: std.ArrayList(Row) = .empty,
    tags: std.ArrayList(std.ArrayList(u8)) = .empty,
    inner: struct { on: bool = false, ratio: f64 = 0.5 } = .{},
    color: Color = .red,
    due: ?i32 = null,
    big: u64 = 0,
    small: f32 = 0,
};

/// `text` read as JSON into `S`, through an arena for the tree.
fn readText(comptime S: type, text: []const u8) ReadError!S {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const j = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch return error.Malformed;
    return fromJson(testing.allocator, S, j);
}

fn writeText(comptime S: type, v: *const S, out: *std.Io.Writer.Allocating) WriteError!void {
    var w: std.json.Stringify = .{ .writer = &out.writer };
    try toJson(S, v, &w);
}

test "#838 value: a struct of text, rows, nested structs, enums, optionals and floats goes to JSON and back" {
    var v: Sample = .{ .color = .green, .due = -3, .big = std.math.maxInt(u64), .small = 1.25 };
    defer freeValue(testing.allocator, Sample, &v);
    try v.title.appendSlice(testing.allocator, "Grocery \"list\" é");
    try v.rows.append(testing.allocator, .{ .qty = 2 });
    try v.rows.items[0].name.appendSlice(testing.allocator, "eggs");
    try v.tags.append(testing.allocator, .empty);
    try v.tags.items[0].appendSlice(testing.allocator, "home");
    v.inner = .{ .on = true, .ratio = 0.1 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeText(Sample, &v, &out);
    var back = try readText(Sample, out.written());
    defer freeValue(testing.allocator, Sample, &back);
    try testing.expect(eqlValue(Sample, &v, &back));
}

test "#838 value: infinities and NaN are strings" {
    const F = struct { a: f64 = 0, b: f64 = 0, c: f32 = 0 };
    const v: F = .{ .a = std.math.inf(f64), .b = -std.math.inf(f64), .c = std.math.nan(f32) };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeText(F, &v, &out);
    try testing.expectEqualStrings("{\"a\":\"inf\",\"b\":\"-inf\",\"c\":\"nan\"}", out.written());
    const back = try readText(F, out.written());
    try testing.expect(std.math.isPositiveInf(back.a) and std.math.isNegativeInf(back.b) and std.math.isNan(back.c));
}

test "#838 value: a missing field takes its default, unknown ones are ignored, one without a default is Malformed" {
    var v = try readText(Sample, "{\"color\":\"green\",\"later\":[1,2]}");
    defer freeValue(testing.allocator, Sample, &v);
    try testing.expectEqual(Color.green, v.color);
    try testing.expectEqual(@as(f64, 0.5), v.inner.ratio);
    const Strict = struct { n: u8 };
    try testing.expectError(error.Malformed, readText(Strict, "{}"));
    try testing.expectEqual(@as(u8, 7), (try readText(Strict, "{\"n\":7}")).n);
}

test "#838 value: shapes and numbers that don't fit are Malformed" {
    const Strict = struct { n: u8 = 0, f: f32 = 0, e: Color = .red, o: ?bool = null };
    for ([_][]const u8{
        "[]",            "{\"n\":256}",  "{\"n\":-1}",                      "{\"n\":1.5}",     "{\"n\":\"1\"}",
        "{\"n\":1e400}", "{\"f\":1e39}", "{\"f\":1e400}",                   "{\"f\":\"one\"}", "{\"e\":\"blue\"}",
        "{\"e\":0}",     "{\"o\":0}",    "{\"n\":99999999999999999999999}",
    }) |text| try testing.expectError(error.Malformed, readText(Strict, text));
    try testing.expectError(error.Malformed, readText(Sample, "{\"title\":3}"));
    try testing.expectError(error.Malformed, readText(Sample, "{\"rows\":{}}"));
    try testing.expectError(error.Malformed, readText(Sample, "{\"rows\":[{\"qty\":-1}]}"));
    try testing.expectError(error.Malformed, readText(Sample, "{\"inner\":[]}"));
    const ok = try readText(Strict, "{\"n\":255,\"f\":2,\"o\":null}");
    try testing.expectEqual(@as(u8, 255), ok.n);
    try testing.expectEqual(@as(f32, 2), ok.f);
    // Past an i64 written as an integer: a float that holds it (review of #997).
    const F = struct { f: f64 = 0 };
    try testing.expectEqual(@as(f64, 9223372036854775808), (try readText(F, "{\"f\":9223372036854775808}")).f);
    try testing.expectError(error.Malformed, readText(F, "{\"f\":1" ++ @as([400]u8, @splat('0')) ++ "}"));
}

test "#838 value: text that isn't UTF-8 isn't written" {
    var v: Sample = .{};
    defer freeValue(testing.allocator, Sample, &v);
    try v.title.appendSlice(testing.allocator, "\xff");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.InvalidValue, writeText(Sample, &v, &out));
}

test "review of #997 value: an f80 or f128 an f64 can't hold isn't written, one it holds is" {
    const F = struct { q: f128 = 0, x: f80 = 0 };
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.InvalidValue, writeText(F, &.{ .q = 0x1.000000000000001p0 }, &out));
    out.clearRetainingCapacity();
    try testing.expectError(error.InvalidValue, writeText(F, &.{ .x = 0x1.000000000000001p0 }, &out));
    out.clearRetainingCapacity();
    try writeText(F, &.{ .q = 0.5, .x = std.math.inf(f80) }, &out);
    const back = try readText(F, out.written());
    try testing.expectEqual(@as(f128, 0.5), back.q);
    try testing.expect(std.math.isInf(back.x));
}

test "#838 value: reading is all or nothing when memory runs out" {
    const text = "{\"title\":\"t\",\"rows\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"tags\":[\"x\",\"y\"]}";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const j = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, jv: std.json.Value) !void {
            var v = try fromJson(gpa, Sample, jv);
            freeValue(gpa, Sample, &v);
        }
    }.run, .{j});
}
