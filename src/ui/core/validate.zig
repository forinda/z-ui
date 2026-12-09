// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Input validation: a standard set of rules, checked by one function,
//! that apps extend with their own. HTML's constraint validation
//! (`required`, `minlength`, `type=email`) with Zod's extension point.
//!
//!     const email_rules = [_]zui.validate.Rule{
//!         .required,
//!         .maxLen(254),
//!         .email,
//!         .custom(.{ .check = notTaken, .ctx = app }, "That address is already registered."),
//!     };
//!     // per field, each frame:
//!     const issue = zui.validate.check(app.email.items, &email_rules);
//!     const fld = try w.beginField(f, @src(), rect, "Email", .{
//!         .@"error" = try zui.validate.messageOf(f, issue),
//!         .show = .when_touched,
//!         .submitted = app.submitted,
//!     });
//!
//! A `Rule` is a plain value (a `Kind`, a tagged union, and an optional
//! message), not comptime reflection over a struct: rules can be built
//! at run time from configuration, and a project's own named rules are
//! a `[]const Rule` it reuses, with nothing about them in zui.
//!
//! `check` gives the first failing rule's `Issue`, or null; `checkAll`
//! every one, each with a path. An issue is zod's: a `path` to the value
//! (`items[2].qty`, `formatPath`; empty for a value checked alone), a
//! `code` (the rule that failed) and the rule with its parameters. Its
//! text is rendered when asked (`message`, `messageOf`): English with
//! the rule's numbers filled in ("At least 8 characters."), or the
//! rule's own (`Rule.say`); a translation (#441) can be a lookup by code
//! and parameters. When the message shows
//! is the field's (`widgets.beginField`'s `show` and `submitted`): not
//! while someone types a first time, once they leave the field or send
//! the form.
//!
//! Paths are the caller's here (`checkAll`); `zui.Form` walks a whole
//! struct of values, gives each its path and focuses the first field to
//! fix.
//!
//! What each rule passes:
//! - A value of only spaces counts as empty, and an empty value passes
//!   every rule but `required` and `matches`, as HTML's constraints do:
//!   whether something must be there is `required`'s to say.
//! - Lengths count grapheme clusters (UAX #29): the characters someone
//!   sees, so "é" written as e plus an accent, a flag or a family emoji
//!   is one.
//! - `email` is WHATWG HTML's "valid email address" (what `<input
//!   type=email>` takes), not RFC 5322's grammar: a local part of
//!   letters, digits and ``.!#$%&'*+/=?^_`{|}~-``, one `@`, and a domain
//!   of dot-separated labels of 1 to 63 letters, digits and hyphens, not
//!   starting or ending with a hyphen. ASCII only; a single label
//!   (`a@b`) passes, as in HTML.
//! - `url` is an absolute `http` or `https` link with a host:
//!   `open_uri.check`'s rules (no spaces or control characters, UTF-8),
//!   then the scheme, `://`, a host that isn't empty (after any
//!   `user:password@`; `[...]` for IPv6), and a port, if any, of digits
//!   up to 65535.
//! - `integer` and `number` parse the text without its outer spaces
//!   with `std.fmt.parseInt` (an `i64`) and `parseFloat` (finite);
//!   `range` as `number`, then compares.
//! - `date`, `time` and `date_time` read the trimmed text as strict ISO
//!   8601 (`zui.time.iso`, as Temporal reads it): a date alone
//!   (`2026-12-09`, `20261209`), a time alone (`09:30`, `T0930`), a date
//!   and a time (`2026-12-09T09:30`, or a space for the `T`); then
//!   compare it with the bounds, inclusive (a bound that isn't a date or
//!   time clamped, as its message shows it). As Temporal's plain values,
//!   an offset (`09:30-05:00`) and a zone annotation are read and
//!   dropped: a date and time is compared as the wall clock, `Z`
//!   refused; a time without its `T` that also reads as a month and day
//!   (`0930`) is refused. How it failed is the issue's
//!   `failure`, in GOV.UK's order: not the form asked for ("Enter a date
//!   as YYYY-MM-DD."), numbers that don't exist ("Enter a real date.":
//!   30 February, 25:00, the shape right), outside the bounds ("On or
//!   after 9 December 2026.", in words). They're for config-backed and
//!   technical fields; dates people type are `zui.time.natural`'s and the
//!   date field's.
//! - Text that isn't UTF-8 fails before any rule (`bad_text_message`).
//!
//! Every check is linear in the text's length, with no backtracking, and
//! takes untrusted bytes: nothing it is given makes it panic.
//!
//! Spec: https://html.spec.whatwg.org/multipage/input.html#valid-e-mail-address,
//! https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#constraints,
//! https://url.spec.whatwg.org/#absolute-url-with-fragment-string,
//! https://www.unicode.org/reports/tr29/ (grapheme clusters),
//! https://tc39.es/proposal-temporal/#sec-temporal-iso8601grammar (dates
//! and times), https://design-system.service.gov.uk/components/date-input/
//! (their messages' order)
// ponytail: numbers in the C locale only ("1.5", not "1,5"); parse by the
// user's locale with #442.
// ponytail: an email's domain is ASCII; IDN domains (bücher.de) need
// IDNA to punycode, as browsers do before checking.
// ponytail: a url's host is checked only for being there; check its
// characters (WHATWG's forbidden host code points) if links get stored.
// ponytail: bounds are written in English with a 24-hour clock; the
// desktop's clock (#577) and other languages (E31) come with zui.time's.
// ponytail: "impossible" is the text read again with every digit a 1, so
// a year past Temporal's range (+275761), `-000000` and an offset of 25
// hours are "not a real date" too, and basic times (`2400`) "not a time";
// telling them apart needs the parser to say which field failed.
// ponytail: an override message is used as written; placeholders for the
// rule's numbers come with translations (#441).

const std = @import("std");
const Ui = @import("Ui.zig");
const grapheme = @import("../text/grapheme.zig");
const open_uri = @import("../platform/portal/open_uri.zig");
const time_mod = @import("../time/time.zig");
const PlainDate = time_mod.PlainDate;
const PlainTime = time_mod.PlainTime;
const PlainDateTime = time_mod.PlainDateTime;

/// The longest default message in bytes; a range's numbers too long to
/// fit give "Out of range." instead.
pub const max_message = 128;

/// What `check` says of text that isn't UTF-8, before any rule.
pub const bad_text_message = "This contains bytes that aren't text.";

/// Bounds for a number (`Kind.range`), inclusive; null for none.
pub const Range = struct { min: ?f64 = null, max: ?f64 = null };

/// Bounds for a date (`Kind.date`), inclusive; null for none.
pub const DateBounds = struct { min: ?PlainDate = null, max: ?PlainDate = null };

/// Bounds for a time of day (`Kind.time`), inclusive; null for none.
pub const TimeBounds = struct { min: ?PlainTime = null, max: ?PlainTime = null };

/// Bounds for a date and time (`Kind.date_time`), inclusive; null for
/// none.
pub const DateTimeBounds = struct { min: ?PlainDateTime = null, max: ?PlainDateTime = null };

/// Why a date, time or date-and-time rule failed, in GOV.UK's order:
/// the text isn't one in ISO 8601 (`format`), it names a day or time
/// that doesn't exist (`impossible`: 30 February, 25:00), or it's
/// outside the rule's bounds (`bounds`).
pub const Failure = enum { format, impossible, bounds };

/// An app's own check: true when `value` passes. `ctx` is passed back as
/// given (the app's state: names already taken); never called with an
/// empty value or text that isn't UTF-8.
pub const Custom = struct {
    check: *const fn (ctx: ?*const anyopaque, value: []const u8) bool,
    ctx: ?*const anyopaque = null,
};

/// What a rule checks.
pub const Kind = union(enum) {
    /// Not empty (nor only spaces).
    required,
    /// At least this many characters (grapheme clusters).
    min_len: usize,
    /// At most this many characters (grapheme clusters).
    max_len: usize,
    /// A number within the bounds.
    range: Range,
    /// Exactly one of these (bytes compared). Borrowed.
    one_of: []const []const u8,
    /// An email address, as HTML's `type=email`.
    email,
    /// An absolute http or https link with a host.
    url,
    /// A whole number that fits an `i64`.
    integer,
    /// A finite number.
    number,
    /// The same bytes as this other value (a password's confirmation).
    /// Borrowed. An empty value doesn't match a filled one.
    matches: []const u8,
    /// The app's own check.
    custom: Custom,
    /// A date in ISO 8601 (`2026-12-09`), within the bounds.
    date: DateBounds,
    /// A time of day in ISO 8601 (`09:30`), within the bounds.
    time: TimeBounds,
    /// A date and time in ISO 8601 (`2026-12-09T09:30`, or a space for
    /// the `T`), within the bounds.
    date_time: DateTimeBounds,
};

/// One rule: what it checks and, if not the default, what it says.
/// Build them as `.required`, `.minLen(8)`, `Rule.minLen(8).say("...")`,
/// or as a plain struct from configuration.
pub const Rule = struct {
    kind: Kind,
    /// Said instead of the default message; borrowed.
    message: ?[]const u8 = null,

    /// Not empty.
    pub const required: Rule = .{ .kind = .required };
    /// An email address.
    pub const email: Rule = .{ .kind = .email };
    /// An http or https link.
    pub const url: Rule = .{ .kind = .url };
    /// A whole number.
    pub const integer: Rule = .{ .kind = .integer };
    /// A number.
    pub const number: Rule = .{ .kind = .number };

    /// At least `n` characters.
    pub fn minLen(n: usize) Rule {
        return .{ .kind = .{ .min_len = n } };
    }

    /// At most `n` characters.
    pub fn maxLen(n: usize) Rule {
        return .{ .kind = .{ .max_len = n } };
    }

    /// A number from `min` to `max`, inclusive; null for no bound.
    pub fn range(min: ?f64, max: ?f64) Rule {
        return .{ .kind = .{ .range = .{ .min = min, .max = max } } };
    }

    /// One of `choices` (borrowed).
    pub fn oneOf(choices: []const []const u8) Rule {
        return .{ .kind = .{ .one_of = choices } };
    }

    /// Equal to `other` (borrowed): a confirmation.
    pub fn matches(other: []const u8) Rule {
        return .{ .kind = .{ .matches = other } };
    }

    /// The app's own check `c`, saying `words` (borrowed) when it fails.
    pub fn custom(c: Custom, words: []const u8) Rule {
        return .{ .kind = .{ .custom = c }, .message = words };
    }

    /// A date from `min` to `max`, inclusive; null for no bound. "In
    /// the past" is `.date(null, f.today())`, built each frame.
    pub fn date(min: ?PlainDate, max: ?PlainDate) Rule {
        return .{ .kind = .{ .date = .{ .min = min, .max = max } } };
    }

    /// A time of day from `min` to `max`, inclusive; null for no bound.
    pub fn time(min: ?PlainTime, max: ?PlainTime) Rule {
        return .{ .kind = .{ .time = .{ .min = min, .max = max } } };
    }

    /// A date and time from `min` to `max`, inclusive; null for no
    /// bound.
    pub fn dateTime(min: ?PlainDateTime, max: ?PlainDateTime) Rule {
        return .{ .kind = .{ .date_time = .{ .min = min, .max = max } } };
    }

    /// This rule saying `words` (borrowed) instead of its default.
    pub fn say(rule: Rule, words: []const u8) Rule {
        var r = rule;
        r.message = words;
        return r;
    }
};

/// What kind of problem an issue is: the rule that failed (as its
/// `Kind`'s tag), or `bad_text` for text that isn't UTF-8. Stays the
/// same when a rule's message is overridden, so code can tell issues
/// apart without reading their text.
pub const Code = enum { bad_text, required, min_len, max_len, range, one_of, email, url, integer, number, matches, custom, date, time, date_time };

comptime {
    // Every rule has the code of its name.
    for (@typeInfo(Kind).@"union".field_names) |name| std.debug.assert(@hasField(Code, name));
}

/// One step of a path to a value: a field's name or an array index.
pub const PathSegment = union(enum) {
    /// Borrowed.
    field: []const u8,
    index: usize,
};

/// What's wrong with a value, as zod's issues: where (`path`, empty for
/// a value checked alone), what (`code`) and the rule that failed, with
/// its parameters and its own message if it has one (`rule`; null for
/// `bad_text`). The text for the user is rendered when asked
/// (`message`), so a translation can be a lookup by code and
/// parameters. `{f}` prints "path: message", or the message alone.
pub const Issue = struct {
    /// From the checked root to the value; borrowed.
    path: []const PathSegment = &.{},
    code: Code,
    /// The failing rule (a copy: its slices borrowed); null for
    /// `bad_text`.
    rule: ?Rule = null,
    /// How a `date`, `time` or `date_time` rule failed; null for the
    /// other codes.
    failure: ?Failure = null,

    pub fn format(issue: Issue, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (issue.path.len > 0) {
            try formatPath(issue.path, w);
            try w.writeAll(": ");
        }
        var scratch: [max_message]u8 = undefined;
        try w.writeAll(textOf(issue, &scratch));
    }
};

/// Writes `path` as zod and JavaScript do: names joined by dots, indexes
/// in brackets (`items[2].qty`); nothing for an empty path.
pub fn formatPath(path: []const PathSegment, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (path, 0..) |seg, k| switch (seg) {
        .field => |name| {
            if (k > 0) try w.writeByte('.');
            try w.writeAll(name);
        },
        .index => |n| try w.print("[{d}]", .{n}),
    };
}

/// The issue of the first rule `value` fails, or null when every rule
/// passes (or there are none). The path is empty. Text that isn't UTF-8
/// fails before any rule (`bad_text`). Nothing is allocated.
pub fn check(value: []const u8, rules: []const Rule) ?Issue {
    if (rules.len == 0) return null;
    if (!std.unicode.utf8ValidateSlice(value)) return .{ .code = .bad_text };
    for (rules) |r| if (!passes(r.kind, value)) return issueOf(r, value);
    return null;
}

/// Appends an issue to `list` for every rule `value` fails, in the
/// rules' order, each with `path` (borrowed: it must outlive the list).
/// Text that isn't UTF-8 is one `bad_text` issue (no rule can read it).
/// A caller wanting one issue per path shows the first.
pub fn checkAll(gpa: std.mem.Allocator, list: *std.ArrayList(Issue), path: []const PathSegment, value: []const u8, rules: []const Rule) error{OutOfMemory}!void {
    if (rules.len == 0) return;
    if (!std.unicode.utf8ValidateSlice(value)) return list.append(gpa, .{ .path = path, .code = .bad_text });
    for (rules) |r| if (!passes(r.kind, value)) {
        var issue = issueOf(r, value);
        issue.path = path;
        try list.append(gpa, issue);
    };
}

/// The issue's text for the user, written into `buf` (cut at a
/// character if it doesn't fit; `max_message` bytes hold every default
/// one): the rule's own message, else the default English with the
/// rule's numbers filled in ("At least 8 characters.").
pub fn message(issue: Issue, buf: []u8) []const u8 {
    var scratch: [max_message]u8 = undefined;
    const t = textOf(issue, &scratch);
    var n = @min(buf.len, t.len);
    while (n > 0 and n < t.len and t[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(buf[0..n], t[0..n]);
    return buf[0..n];
}

/// `issue`'s text in the frame's arena, or null for no issue: what a
/// field's `error` takes.
pub fn messageOf(f: *Ui.Frame, issue: ?Issue) error{OutOfMemory}!?[]const u8 {
    return messageAlloc(f.arena, issue);
}

fn messageAlloc(arena: std.mem.Allocator, issue: ?Issue) error{OutOfMemory}!?[]const u8 {
    var scratch: [max_message]u8 = undefined;
    return try arena.dupe(u8, textOf(issue orelse return null, &scratch));
}

/// The issue of rule `r`, which `value` fails.
fn issueOf(r: Rule, value: []const u8) Issue {
    // Every Kind is a Code (checked above).
    var issue: Issue = .{ .code = std.meta.stringToEnum(Code, @tagName(r.kind)).?, .rule = r };
    switch (r.kind) {
        .date, .time, .date_time => issue.failure = temporalFailure(r.kind, std.mem.trim(u8, value, " \t\r\n\x0c")),
        else => {},
    }
    return issue;
}

/// The issue's text: the rule's own, a fixed string or the default
/// written into `scratch`.
fn textOf(issue: Issue, scratch: *[max_message]u8) []const u8 {
    const r = issue.rule orelse return bad_text_message;
    return r.message orelse defaultMessage(r.kind, issue.failure, scratch);
}

fn passes(kind: Kind, value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\x0c");
    switch (kind) {
        .required => return trimmed.len > 0,
        .matches => |other| return std.mem.eql(u8, value, other),
        else => if (trimmed.len == 0) return true,
    }
    return switch (kind) {
        .required, .matches => unreachable, // answered above
        .min_len => |n| clusters(value, n) >= n,
        .max_len => |n| clusters(value, n + 1) <= n,
        .range => |r| if (toNumber(trimmed)) |v| (r.min == null or v >= r.min.?) and (r.max == null or v <= r.max.?) else false,
        .one_of => |choices| for (choices) |c| {
            if (std.mem.eql(u8, value, c)) break true;
        } else false,
        .email => isEmail(trimmed),
        .url => isUrl(trimmed),
        .integer => if (std.fmt.parseInt(i64, trimmed, 10)) |_| true else |_| false,
        .number => toNumber(trimmed) != null,
        .custom => |c| c.check(c.ctx, value),
        .date, .time, .date_time => temporalFailure(kind, trimmed) == null,
    };
}

/// The grapheme clusters in `value`, counted up to `limit`.
fn clusters(value: []const u8, limit: usize) usize {
    var it: grapheme.Iterator = .{ .bytes = value };
    var n: usize = 0;
    while (n < limit and it.next() != null) n += 1;
    return n;
}

fn toNumber(s: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn defaultMessage(kind: Kind, failure: ?Failure, scratch: *[max_message]u8) []const u8 {
    return switch (kind) {
        .required => "This is required.",
        .min_len => |n| std.fmt.bufPrint(scratch, "At least {d} character{s}.", .{ n, plural(n) }) catch unreachable, // fits: a usize is at most 20 digits
        .max_len => |n| std.fmt.bufPrint(scratch, "At most {d} character{s}.", .{ n, plural(n) }) catch unreachable,
        .range => |r| (if (r.min != null and r.max != null)
            std.fmt.bufPrint(scratch, "Between {d} and {d}.", .{ r.min.?, r.max.? })
        else if (r.min) |min|
            std.fmt.bufPrint(scratch, "At least {d}.", .{min})
        else if (r.max) |max|
            std.fmt.bufPrint(scratch, "At most {d}.", .{max})
        else
            return "Enter a number.") catch "Out of range.", // no bounds: only text that isn't a number fails
        .one_of => "Pick one of the choices.",
        .email => "Enter an email address, like name@example.org.",
        .url => "Enter a web address starting with https://.",
        .integer => "Enter a whole number.",
        .number => "Enter a number.",
        .matches => "Doesn't match.",
        .custom => "This isn't valid.",
        .date, .time, .date_time => temporalMessage(kind, failure orelse .format, scratch),
    };
}

/// How `text` fails a date, time or date-and-time rule, or null when it
/// passes. Text that doesn't read, but would with every digit a 1, has
/// the shape and impossible numbers (`2026-13-45`, `25:00`).
fn temporalFailure(kind: Kind, text: []const u8) ?Failure {
    const inside = readTemporal(kind, text) catch {
        var ones: [time_mod.iso.max_text]u8 = undefined;
        if (text.len > ones.len) return .format;
        // Annotations as written: `[u-ca=iso8601]` stays honoured.
        const values = std.mem.indexOfScalar(u8, text, '[') orelse text.len;
        for (text, ones[0..text.len], 0..) |c, *o, i| o.* = if (i < values and std.ascii.isDigit(c)) '1' else c;
        _ = readTemporal(kind, ones[0..text.len]) catch return .format;
        return .impossible;
    };
    return if (inside) null else .bounds;
}

/// Reads `text` as `kind` asks, strict ISO 8601 by `zui.time.iso`:
/// whether its value is within the bounds. A date rule takes a date
/// alone, a time rule a time alone, a date-and-time rule both.
fn readTemporal(kind: Kind, text: []const u8) time_mod.iso.ParseError!bool {
    const iso = time_mod.iso;
    switch (kind) {
        .date => |b| {
            const p = try iso.parse(text);
            if (p.time != null) return error.Invalid;
            return within(p.date, b.min, b.max);
        },
        .time => |b| {
            if (iso.parse(text)) |_| return error.Invalid else |_| {} // a date with it
            return within(try iso.parseTime(text), b.min, b.max);
        },
        .date_time => |b| {
            const p = try iso.parse(text);
            if (p.utc) return error.Invalid;
            return within(PlainDateTime{ .date = p.date, .time = p.time orelse return error.Invalid }, b.min, b.max);
        },
        else => unreachable, // only the temporal rules come here
    }
}

/// `v` within `min` and `max`, each clamped first, as its message shows
/// it (`zui.time.format` clamps): a bound of 30 February is 28 February.
fn within(v: anytype, min: ?@TypeOf(v), max: ?@TypeOf(v)) bool {
    if (min) |m| if (v.compare(clamped(m)) == .lt) return false;
    if (max) |m| if (v.compare(clamped(m)) == .gt) return false;
    return true;
}

fn clamped(v: anytype) @TypeOf(v) {
    return switch (@TypeOf(v)) {
        PlainDate => v.clamped(),
        PlainTime => .{ .hour = @min(v.hour, 23), .minute = @min(v.minute, 59), .second = @min(v.second, 59), .nanosecond = @min(v.nanosecond, 999_999_999) },
        PlainDateTime => .{ .date = v.date.clamped(), .time = clamped(v.time) },
        else => @compileError("not a bound: " ++ @typeName(@TypeOf(v))),
    };
}

/// A date, time or date-and-time rule's default text: the form asked
/// for, "real" for numbers that don't exist, the bounds in words (COGA:
/// "9 December 2026", not digits).
fn temporalMessage(kind: Kind, failure: Failure, scratch: *[max_message]u8) []const u8 {
    switch (failure) {
        .format => return switch (kind) {
            .date => "Enter a date as YYYY-MM-DD.",
            .time => "Enter a time as HH:MM.",
            else => "Enter a date and time as YYYY-MM-DD HH:MM.",
        },
        .impossible => return switch (kind) {
            .date => "Enter a real date.",
            .time => "Enter a real time.",
            else => "Enter a real date and time.",
        },
        .bounds => {
            var w: std.Io.Writer = .fixed(scratch);
            (switch (kind) {
                .date => |b| writeBounds(&w, b, "On or"),
                .time => |b| writeBounds(&w, b, "At or"),
                .date_time => |b| writeBounds(&w, b, "On or"),
                else => unreachable, // only the temporal rules come here
            }) catch return "Out of range.";
            return w.buffered();
        },
    }
}

fn writeBounds(w: *std.Io.Writer, b: anytype, comptime lead: []const u8) time_mod.FormatError!void {
    if (b.min != null and b.max != null) {
        try w.writeAll("Between ");
        try writeValue(w, b.min.?);
        try w.writeAll(" and ");
        try writeValue(w, b.max.?);
    } else if (b.min) |m| {
        try w.writeAll(lead ++ " after ");
        try writeValue(w, m);
    } else if (b.max) |m| {
        try w.writeAll(lead ++ " before ");
        try writeValue(w, m);
    } else return error.WriteFailed; // no bounds: nothing is outside them
    try w.writeByte('.');
}

/// A bound as people read it: a long date, a time to the minute unless
/// it has seconds, and its fraction of a second when it has one (the
/// time is last in English's date and time).
fn writeValue(w: *std.Io.Writer, v: anytype) time_mod.FormatError!void {
    const T = @TypeOf(v);
    const t: ?PlainTime = switch (T) {
        PlainDate => null,
        PlainTime => v,
        PlainDateTime => v.time,
        else => @compileError("not a bound: " ++ @typeName(T)),
    };
    try switch (T) {
        PlainDate => time_mod.format(w, v, .{ .date = .long }),
        PlainTime => time_mod.format(w, v, .{ .time = timeStyle(v) }),
        else => time_mod.format(w, v, .{ .date = .long, .time = timeStyle(v.time) }),
    };
    const ns = @min((t orelse return).nanosecond, 999_999_999);
    if (ns == 0) return;
    var digits: [9]u8 = undefined;
    _ = std.fmt.bufPrint(&digits, "{d:0>9}", .{ns}) catch unreachable; // 9 digits
    try w.print(".{s}", .{std.mem.trimEnd(u8, &digits, "0")});
}

fn timeStyle(t: PlainTime) time_mod.Style {
    return if (t.second == 0 and t.nanosecond == 0) .short else .medium;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// WHATWG's valid email address (see the file's header).
fn isEmail(s: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    const local = s[0..at];
    if (local.len == 0) return false;
    for (local) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) == null) return false;
    var labels = std.mem.splitScalar(u8, s[at + 1 ..], '.');
    while (labels.next()) |l| {
        if (l.len == 0 or l.len > 63) return false;
        if (!std.ascii.isAlphanumeric(l[0]) or !std.ascii.isAlphanumeric(l[l.len - 1])) return false;
        for (l) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

/// An absolute http or https link with a host (see the file's header).
fn isUrl(s: []const u8) bool {
    _ = open_uri.check(s) catch return false;
    const rest = for ([_][]const u8{ "http://", "https://" }) |p| {
        if (std.ascii.startsWithIgnoreCase(s, p)) break s[p.len..];
    } else return false;
    var host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |a| host = host[a + 1 ..];
    var port: []const u8 = "";
    if (std.mem.startsWith(u8, host, "[")) {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        if (close == 1) return false;
        const after = host[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return false;
            port = after[1..];
        }
    } else if (std.mem.indexOfScalar(u8, host, ':')) |c| {
        port = host[c + 1 ..];
        host = host[0..c];
    }
    if (host.len == 0) return false;
    for (port) |c| if (!std.ascii.isDigit(c)) return false;
    if (port.len > 0) _ = std.fmt.parseInt(u16, port, 10) catch return false;
    return true;
}

const testing = std.testing;

/// The message `rules` give `value`, checked in a buffer of
/// `max_message` bytes.
fn msg(value: []const u8, rules: []const Rule) ?[]const u8 {
    const S = struct {
        threadlocal var buf: [max_message]u8 = undefined;
    };
    const issue = check(value, rules) orelse return null;
    return message(issue, &S.buf);
}

/// The code of the issue `rules` give `value`, or null.
fn codeOf(value: []const u8, rules: []const Rule) ?Code {
    const issue = check(value, rules) orelse return null;
    std.debug.assert(issue.path.len == 0); // one value: no path
    return issue.code;
}

/// The message `rules` give `value`; `error.NoMessage` if they pass.
fn said(value: []const u8, rules: []const Rule) ![]const u8 {
    return msg(value, rules) orelse error.NoMessage;
}

fn fails(value: []const u8, rule: Rule) bool {
    return msg(value, &.{rule}) != null;
}

test "#528: required fails on empty and on spaces only, passes on any text" {
    try testing.expectEqualStrings("This is required.", try said("", &.{.required}));
    try testing.expect(fails(" \t\n", .required));
    try testing.expect(!fails("a", .required));
    try testing.expect(!fails(" a ", .required));
}

test "#528: min_len and max_len count characters as seen (grapheme clusters): empty, exactly the limit, one past it" {
    // An empty value is for `required`: lengths let it pass.
    try testing.expect(!fails("", .minLen(3)));
    try testing.expect(fails("ab", .minLen(3)));
    try testing.expect(!fails("abc", .minLen(3)));
    try testing.expect(!fails("abc", .maxLen(3)));
    try testing.expect(fails("abcd", .maxLen(3)));
    // "é" as e + combining acute is one character, two code points,
    // three bytes; a flag is one, two code points, eight bytes; a family
    // joined by ZWJ is one.
    try testing.expect(!fails("e\u{301}e\u{301}e\u{301}", .maxLen(3)));
    try testing.expect(fails("e\u{301}e\u{301}", .minLen(3)));
    try testing.expect(!fails("\u{1F1F3}\u{1F1F4}", .maxLen(1)));
    try testing.expect(!fails("\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", .maxLen(1)));
    try testing.expect(fails("\u{1F1F3}\u{1F1F4}\u{1F1F3}\u{1F1F4}", .maxLen(1)));
    // The numbers go in the message, singular for one.
    try testing.expectEqualStrings("At least 8 characters.", try said("short", &.{.minLen(8)}));
    try testing.expectEqualStrings("At most 1 character.", try said("ab", &.{.maxLen(1)}));
    try testing.expectEqualStrings("At most 3 characters.", try said("abcd", &.{.maxLen(3)}));
}

test "#528: range parses the trimmed text as a number: inside, on each bound, just past it, open ends" {
    const r: Rule = .range(1, 10);
    try testing.expect(!fails("", r));
    try testing.expect(!fails("1", r));
    try testing.expect(!fails(" 10 ", r));
    try testing.expect(!fails("5.5", r));
    try testing.expect(fails("0.999", r));
    try testing.expect(fails("10.001", r));
    try testing.expect(fails("ten", r));
    try testing.expect(fails("nan", r));
    try testing.expectEqualStrings("Between 1 and 10.", try said("11", &.{r}));
    try testing.expectEqualStrings("Between 0.5 and 2.25.", try said("3", &.{.range(0.5, 2.25)}));
    try testing.expectEqualStrings("At least 0.", try said("-1", &.{.range(0, null)}));
    try testing.expectEqualStrings("At most 100.", try said("101", &.{.range(null, 100)}));
    try testing.expect(!fails("-1e9", .range(null, 100)));
    // A number too long for the buffer: a message without it.
    try testing.expectEqualStrings("Out of range.", try said("0", &.{.range(1e300, null)}));
    // No bounds: any number passes, anything else asks for a number.
    try testing.expect(!fails("-1e9", .range(null, null)));
    try testing.expectEqualStrings("Enter a number.", try said("ten", &.{.range(null, null)}));
}

test "#528: integer and number: trimmed, signs, what each refuses" {
    try testing.expect(!fails("", .integer));
    try testing.expect(!fails("42", .integer));
    try testing.expect(!fails(" -7 ", .integer));
    try testing.expect(!fails("+7", .integer));
    try testing.expect(fails("4.2", .integer));
    try testing.expect(fails("4x", .integer));
    try testing.expect(fails("99999999999999999999999", .integer)); // past i64
    try testing.expectEqualStrings("Enter a whole number.", try said("x", &.{.integer}));
    try testing.expect(!fails("4.2", .number));
    try testing.expect(!fails("-1e3", .number));
    try testing.expect(fails("inf", .number));
    try testing.expect(fails("nan", .number));
    try testing.expect(fails("1,5", .number)); // a decimal comma waits for locales (#442)
    try testing.expectEqualStrings("Enter a number.", try said("x", &.{.number}));
}

test "#528: one_of passes only one of the choices, exactly" {
    const r: Rule = .oneOf(&.{ "red", "green" });
    try testing.expect(!fails("", r));
    try testing.expect(!fails("red", r));
    try testing.expect(fails("Red", r));
    try testing.expect(fails("blue", r));
    try testing.expectEqualStrings("Pick one of the choices.", try said("blue", &.{r}));
}

test "#528: email follows WHATWG's valid email address: what passes and what is refused" {
    const pass = [_][]const u8{
        "a@b",
        "ada@example.org",
        " ada@example.org ", // trimmed, as HTML's value sanitization does
        "first.last+tag@sub.example.co.uk",
        "!#$%&'*+/=?^_`{|}~-@x-y.z",
        "a@x12345678901234567890123456789012345678901234567890123456789012", // a 63-char label
        "..@example.org", // WHATWG lets dots anywhere in the local part
    };
    for (pass) |v| testing.expect(!fails(v, .email)) catch |e| {
        std.debug.print("refused: {s}\n", .{v});
        return e;
    };
    const refuse = [_][]const u8{
        "ada",
        "@example.org",
        "ada@",
        "ada@@example.org",
        "a@b@c",
        "ada @example.org",
        "ada@exa mple.org",
        "ada@-example.org",
        "ada@example-.org",
        "ada@example..org",
        "ada@.example.org",
        "ada@example.org.",
        "ada@ex_ample.org",
        "a@x123456789012345678901234567890123456789012345678901234567890123", // a 64-char label
        "\"ada\"@example.org",
        "ada(comment)@example.org",
        "ädä@example.org",
        "ada@bücher.de", // IDN domains: browsers send punycode, we take none
    };
    for (refuse) |v| testing.expect(fails(v, .email)) catch |e| {
        std.debug.print("passed: {s}\n", .{v});
        return e;
    };
    try testing.expect(!fails("", .email));
    try testing.expectEqualStrings("Enter an email address, like name@example.org.", try said("x", &.{.email}));
}

test "#528: url passes absolute http and https links with a host, nothing else" {
    const pass = [_][]const u8{
        "http://example.org",
        "https://example.org/",
        "HTTPS://Example.org/a/b?c=d#e",
        " https://example.org ",
        "https://user:pw@example.org:8080/x",
        "http://[::1]:80/",
        "http://localhost",
        "https://example.org:",
        "https://bücher.de/",
    };
    for (pass) |v| testing.expect(!fails(v, .url)) catch |e| {
        std.debug.print("refused: {s}\n", .{v});
        return e;
    };
    const refuse = [_][]const u8{
        "example.org",
        "//example.org",
        "ftp://example.org",
        "mailto:ada@example.org",
        "file:///etc/passwd",
        "javascript:alert(1)",
        "https:example.org",
        "https://",
        "https:///path",
        "https://user@/x",
        "https://exa mple.org",
        "https://example.org:80x",
        "https://example.org:65536",
        "http://[::1",
        "http://[]/",
        "https://example.org/\x07",
    };
    for (refuse) |v| testing.expect(fails(v, .url)) catch |e| {
        std.debug.print("passed: {s}\n", .{v});
        return e;
    };
    try testing.expectEqualStrings("Enter a web address starting with https://.", try said("x", &.{.url}));
}

test "#528: matches compares with the other value, empty included" {
    try testing.expect(!fails("secret12", .matches("secret12")));
    try testing.expect(fails("secret1", .matches("secret12")));
    try testing.expect(fails("", .matches("secret12")));
    try testing.expect(!fails("", .matches("")));
    try testing.expectEqualStrings("Doesn't match.", try said("x", &.{.matches("y")}));
}

test "#528: custom rules call their function with its context; messages can be overridden; the first failing rule speaks" {
    const Taken = struct {
        names: []const []const u8,
        fn notTaken(ctx: ?*const anyopaque, value: []const u8) bool {
            const t: *const @This() = @ptrCast(@alignCast(ctx.?));
            for (t.names) |n| if (std.mem.eql(u8, n, value)) return false;
            return true;
        }
    };
    const taken: Taken = .{ .names = &.{"ada@example.org"} };
    const rules = [_]Rule{
        .required,
        .maxLen(254),
        .email,
        .custom(.{ .check = Taken.notTaken, .ctx = &taken }, "That address is already registered."),
    };
    try testing.expectEqualStrings("This is required.", try said("", &rules));
    try testing.expectEqualStrings("Enter an email address, like name@example.org.", try said("ada", &rules));
    try testing.expectEqualStrings("That address is already registered.", try said("ada@example.org", &rules));
    try testing.expect(msg("bob@example.org", &rules) == null);
    // An override replaces the default text, numbers and all.
    try testing.expectEqualStrings("Eight or more, please.", try said("short", &.{Rule.minLen(8).say("Eight or more, please.")}));
    // A project's own named rules: a slice of rules reused anywhere,
    // and built at run time from configuration just the same.
    const username = [_]Rule{ .required, .minLen(3), .maxLen(20) };
    try testing.expect(msg("ab", &username) != null);
    var from_config: [2]Rule = undefined;
    from_config[0] = .{ .kind = .{ .max_len = 2 } };
    from_config[1] = .{ .kind = .integer, .message = "Digits only." };
    try testing.expectEqualStrings("Digits only.", try said("ab", &from_config));
    // No rules: nothing to say.
    try testing.expect(msg("anything", &.{}) == null);
}

test "#528: malformed UTF-8 fails with its own message, before any rule; no rules, nothing checked" {
    try testing.expectEqualStrings(bad_text_message, try said("ab\xffcd", &.{.minLen(1)}));
    try testing.expectEqualStrings(bad_text_message, try said("\xc3", &.{.required}));
    try testing.expect(msg("\xff", &.{}) == null);
}

test "#528: a buffer too small for the message gets the message cut at a character, never overrun" {
    var small: [10]u8 = undefined;
    try testing.expectEqualStrings("At least 8", message(check("short", &.{.minLen(8)}) orelse return error.NoMessage, &small));
    // Cut before a character that doesn't fit whole, never inside it.
    var one: [1]u8 = undefined;
    try testing.expectEqualStrings("", message(check("", &.{Rule.required.say("Écrivez.")}) orelse return error.NoMessage, &one));
    var tiny: [0]u8 = .{};
    try testing.expectEqualStrings("", message(check("", &.{.required}) orelse return error.NoMessage, &tiny));
}

test "#528: random bytes through every rule never panic, in time linear in their length" {
    var prng: std.Random.DefaultPrng = .init(528);
    const rnd = prng.random();
    const choices = [_][]const u8{ "a", "b" };
    const Yes = struct {
        fn yes(_: ?*const anyopaque, _: []const u8) bool {
            return true;
        }
    };
    const every = [_]Rule{
        .required,                             .minLen(2), .maxLen(5), .range(-1, 1), .oneOf(&choices),
        .email,                                .url,       .integer,   .number,       .matches("ab"),
        .custom(.{ .check = Yes.yes }, "No."),
    };
    var bytes: [64]u8 = undefined;
    // From the characters the rules care about, and any byte.
    const alphabet = "@.-+:/[]0123456789eE aZ\xc3\xa9\xff\xe2\x80\x8d";
    for (0..20_000) |k| {
        const len = rnd.uintLessThan(usize, bytes.len + 1);
        for (bytes[0..len]) |*b| b.* = if (k % 2 == 0) rnd.int(u8) else alphabet[rnd.uintLessThan(usize, alphabet.len)];
        for (every) |r| _ = msg(bytes[0..len], &.{r});
    }
    // A megabyte of one character: every rule goes through it in one pass.
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    big[big.len / 2] = '@';
    for (every) |r| _ = msg(big, &.{r});
    try testing.expectEqualStrings("At most 5 characters.", try said(big, &.{.maxLen(5)}));
}

test "#528: an issue keeps its rule's parameters and override; its message is rendered when asked, into a buffer or the frame's arena" {
    const issue = check("x", &.{.minLen(8)}) orelse return error.NoMessage;
    try testing.expectEqual(Code.min_len, issue.code);
    try testing.expectEqual(8, issue.rule.?.kind.min_len);
    try testing.expect(issue.rule.?.message == null);
    var buf: [max_message]u8 = undefined;
    try testing.expectEqualStrings("At least 8 characters.", message(issue, &buf));
    const said_own = check("x", &.{Rule.minLen(8).say("Longer.")}) orelse return error.NoMessage;
    try testing.expectEqual(8, said_own.rule.?.kind.min_len);
    try testing.expectEqualStrings("Longer.", message(said_own, &buf));
    const bad = check("\xff", &.{.required}) orelse return error.NoMessage;
    try testing.expect(bad.rule == null);
    try testing.expectEqualStrings(bad_text_message, message(bad, &buf));
    // In an arena (a frame's): out of memory comes back as an error.
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const text = (try messageAlloc(gpa, check("x", &.{.minLen(8)}))) orelse return error.NoMessage;
            defer gpa.free(text);
            try testing.expectEqualStrings("At least 8 characters.", text);
            try testing.expect((try messageAlloc(gpa, check("abcdefgh", &.{.minLen(8)}))) == null);
        }
    }.run, .{});
}

test "#528: checkAll keeps every failing rule's issue, in order, each with the path given; text that isn't UTF-8 is one issue" {
    var list: std.ArrayList(Issue) = .empty;
    defer list.deinit(testing.allocator);
    const items: []const PathSegment = &.{ .{ .field = "items" }, .{ .index = 2 }, .{ .field = "qty" } };
    try checkAll(testing.allocator, &list, items, "x", &.{ .required, .minLen(2), .integer, .range(1, 9) });
    try testing.expectEqual(3, list.items.len);
    for (list.items, [_]Code{ .min_len, .integer, .range }) |issue, code| {
        try testing.expectEqual(code, issue.code);
        try testing.expectEqual(items.ptr, issue.path.ptr);
    }
    // Appended after what's there: a form's fields go in one list.
    try checkAll(testing.allocator, &list, &.{.{ .field = "email" }}, "\xffx", &.{ .required, .email, .minLen(9) });
    try testing.expectEqual(4, list.items.len);
    try testing.expectEqual(Code.bad_text, list.items[3].code);
    try checkAll(testing.allocator, &list, &.{}, "fine", &.{.required});
    try testing.expectEqual(4, list.items.len);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var l: std.ArrayList(Issue) = .empty;
            defer l.deinit(gpa);
            try checkAll(gpa, &l, &.{}, "x", &.{ .minLen(2), .integer });
        }
    }.run, .{});
}

test "#528: each rule's issue has its own code, overrides keep it; text that isn't UTF-8 is bad_text" {
    try testing.expectEqual(Code.required, codeOf("", &.{.required}).?);
    try testing.expectEqual(Code.min_len, codeOf("a", &.{.minLen(2)}).?);
    try testing.expectEqual(Code.max_len, codeOf("abc", &.{.maxLen(2)}).?);
    try testing.expectEqual(Code.range, codeOf("5", &.{.range(0, 1)}).?);
    try testing.expectEqual(Code.one_of, codeOf("c", &.{.oneOf(&.{"a"})}).?);
    try testing.expectEqual(Code.email, codeOf("x", &.{.email}).?);
    try testing.expectEqual(Code.url, codeOf("x", &.{.url}).?);
    try testing.expectEqual(Code.integer, codeOf("x", &.{.integer}).?);
    try testing.expectEqual(Code.number, codeOf("x", &.{.number}).?);
    try testing.expectEqual(Code.matches, codeOf("x", &.{.matches("y")}).?);
    const No = struct {
        fn no(_: ?*const anyopaque, _: []const u8) bool {
            return false;
        }
    };
    try testing.expectEqual(Code.custom, codeOf("x", &.{.custom(.{ .check = No.no }, "No.")}).?);
    try testing.expectEqual(Code.min_len, codeOf("a", &.{Rule.minLen(2).say("Longer.")}).?);
    try testing.expectEqual(Code.bad_text, codeOf("\xff", &.{.required}).?);
    try testing.expect(codeOf("ok", &.{.required}) == null);
}

test "#528: a path reads as zod formats it: names joined by dots, indexes in brackets" {
    const Case = struct { path: []const PathSegment, text: []const u8 };
    const cases = [_]Case{
        .{ .path = &.{}, .text = "" },
        .{ .path = &.{.{ .field = "email" }}, .text = "email" },
        .{ .path = &.{ .{ .field = "address" }, .{ .field = "street" } }, .text = "address.street" },
        .{ .path = &.{ .{ .field = "items" }, .{ .index = 2 }, .{ .field = "qty" } }, .text = "items[2].qty" },
        .{ .path = &.{ .{ .index = 0 }, .{ .index = 11 } }, .text = "[0][11]" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatPath(c.path, &w);
        try testing.expectEqualStrings(c.text, w.buffered());
    }
    // `{f}` on an issue: its path and message.
    var issue = check("", &.{.required}).?;
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("This is required.", try std.fmt.bufPrint(&buf, "{f}", .{issue}));
    issue.path = &.{ .{ .field = "items" }, .{ .index = 2 } };
    try testing.expectEqualStrings("items[2]: This is required.", try std.fmt.bufPrint(&buf, "{f}", .{issue}));
}

test "#583: date takes strict ISO 8601 dates alone; an empty value passes; bad text fails first" {
    const r: Rule = .date(null, null);
    try testing.expect(!fails("", r));
    try testing.expect(!fails("  ", r));
    try testing.expect(!fails("2026-12-09", r));
    try testing.expect(!fails(" 2026-12-09 ", r));
    try testing.expect(!fails("20261209", r));
    try testing.expect(!fails("+002026-12-09", r));
    try testing.expect(!fails("2024-02-29", r));
    // People's dates are #588's (natural.parse), not a strict rule's.
    for ([_][]const u8{ "9 Dec 2026", "09/12/2026", "2026-12-9", "2026/12/09", "tomorrow", "2026-12", "2026-12-09T09:30", "2026-1209" }) |v|
        testing.expect(fails(v, r)) catch |e| {
            std.debug.print("passed: {s}\n", .{v});
            return e;
        };
    try testing.expectEqual(Code.date, codeOf("x", &.{r}).?);
    try testing.expectEqualStrings("Enter a date as YYYY-MM-DD.", try said("9 Dec 2026", &.{r}));
    try testing.expectEqualStrings(bad_text_message, try said("2026-12-0\xff", &.{r}));
}

test "#583: a date that doesn't exist is told apart from text that isn't one (GOV.UK's order)" {
    const r: Rule = .date(.{ .year = 2026, .month = 1, .day = 1 }, null);
    for ([_][]const u8{ "2026-02-30", "2025-02-29", "2026-13-01", "2026-00-10", "2026-12-32", "20261340" }) |v| {
        const issue = check(v, &.{r}) orelse return error.Passed;
        try testing.expectEqual(Failure.impossible, issue.failure.?);
    }
    try testing.expectEqualStrings("Enter a real date.", try said("2026-02-30", &.{r}));
    try testing.expectEqual(Failure.format, check("2026-02-3x", &.{r}).?.failure.?);
    // Only the temporal rules say why.
    try testing.expect(check("x", &.{.email}).?.failure == null);
}

test "#583: date passes and fails at its bounds, which the message gives in words" {
    const dec1: PlainDate = .{ .year = 2026, .month = 12, .day = 1 };
    const dec31: PlainDate = .{ .year = 2026, .month = 12, .day = 31 };
    const both: Rule = .date(dec1, dec31);
    try testing.expect(fails("2026-11-30", both));
    try testing.expect(!fails("2026-12-01", both));
    try testing.expect(!fails("2026-12-31", both));
    try testing.expect(fails("2027-01-01", both));
    try testing.expectEqual(Failure.bounds, check("2027-01-01", &.{both}).?.failure.?);
    try testing.expectEqualStrings("Between 1 December 2026 and 31 December 2026.", try said("2027-01-01", &.{both}));
    try testing.expectEqualStrings("On or after 1 December 2026.", try said("2026-11-30", &.{.date(dec1, null)}));
    try testing.expect(!fails("9999-12-31", .date(dec1, null)));
    try testing.expectEqualStrings("On or before 31 December 2026.", try said("2027-01-01", &.{.date(null, dec31)}));
    try testing.expect(!fails("-000001-01-01", .date(null, dec31)));
    // "In the past": today as the last day, built each frame.
    try testing.expect(fails("2026-12-10", .date(null, .{ .year = 2026, .month = 12, .day = 9 })));
    // Bounds at Temporal's ends.
    try testing.expect(!fails("-271821-04-19", .date(PlainDate.min, PlainDate.max)));
    try testing.expect(!fails("+275760-09-13", .date(PlainDate.min, PlainDate.max)));
    try testing.expect(fails("+275760-09-14", .date(PlainDate.min, PlainDate.max)));
}

test "#583: time takes strict ISO 8601 times of day, at its bounds" {
    const nine: PlainTime = .{ .hour = 9 };
    const five: PlainTime = .{ .hour = 17 };
    const r: Rule = .time(nine, five);
    try testing.expect(!fails("", r));
    try testing.expect(!fails("09:00", r));
    try testing.expect(!fails("T0930", r)); // "0930" alone also reads as 30 September: refused, as Temporal does
    try testing.expect(!fails("12:00:30.5", r));
    try testing.expect(!fails("17:00", r));
    try testing.expect(fails("17:00:00.000000001", r));
    try testing.expect(fails("08:59:59", r));
    try testing.expectEqualStrings("Between 09:00 and 17:00.", try said("18:00", &.{r}));
    try testing.expectEqualStrings("At or after 09:00.", try said("08:00", &.{.time(nine, null)}));
    try testing.expectEqualStrings("At or before 17:00.", try said("18:00", &.{.time(null, five)}));
    // Seconds in a bound are shown, so the message tells the truth.
    try testing.expectEqualStrings("At or after 09:00:30.", try said("09:00", &.{.time(.{ .hour = 9, .second = 30 }, null)}));
    for ([_][]const u8{ "9:30", "9.30", "09:30 AM", "noon", "2026-12-09T09:30", "1214" }) |v|
        testing.expect(fails(v, r)) catch |e| {
            std.debug.print("passed: {s}\n", .{v});
            return e;
        };
    try testing.expectEqual(Code.time, codeOf("x", &.{r}).?);
    try testing.expectEqualStrings("Enter a time as HH:MM.", try said("9:30", &.{r}));
    try testing.expectEqualStrings("Enter a real time.", try said("25:00", &.{r}));
    try testing.expectEqualStrings("Enter a real time.", try said("09:61", &.{r}));
}

test "#583: date_time takes a strict ISO 8601 date and time, at its bounds" {
    const from: PlainDateTime = .{ .date = .{ .year = 2026, .month = 12, .day = 9 }, .time = .{ .hour = 9, .minute = 30 } };
    const to: PlainDateTime = .{ .date = .{ .year = 2026, .month = 12, .day = 10 }, .time = .{ .hour = 17 } };
    const r: Rule = .dateTime(from, to);
    try testing.expect(!fails("", r));
    try testing.expect(!fails("2026-12-09T09:30", r));
    try testing.expect(!fails("2026-12-09 09:30", r));
    try testing.expect(!fails("2026-12-10T17:00:00", r));
    try testing.expect(fails("2026-12-09T09:29:59", r));
    try testing.expect(fails("2026-12-10T17:00:01", r));
    try testing.expectEqualStrings("Between 9 December 2026 at 09:30 and 10 December 2026 at 17:00.", try said("2027-01-01T00:00", &.{r}));
    try testing.expectEqualStrings("On or after 9 December 2026 at 09:30.", try said("2026-01-01T00:00", &.{.dateTime(from, null)}));
    try testing.expectEqualStrings("On or before 10 December 2026 at 17:00.", try said("2027-01-01T00:00", &.{.dateTime(null, to)}));
    // A date alone isn't a date and time; nor is a time alone.
    for ([_][]const u8{ "2026-12-09", "09:30", "2026-12-09T9:30", "9 Dec 2026 09:30" }) |v|
        testing.expect(fails(v, r)) catch |e| {
            std.debug.print("passed: {s}\n", .{v});
            return e;
        };
    try testing.expectEqual(Code.date_time, codeOf("x", &.{r}).?);
    try testing.expectEqualStrings("Enter a date and time as YYYY-MM-DD HH:MM.", try said("2026-12-09", &.{r}));
    try testing.expectEqualStrings("Enter a real date and time.", try said("2026-02-30 09:30", &.{r}));
    try testing.expectEqualStrings("Enter a real date and time.", try said("2026-12-09 24:00", &.{r}));
}

test "#583: an override speaks for every way a temporal rule fails; messages fit max_message" {
    const r = Rule.date(.{ .year = 2026, .month = 1, .day = 1 }, null).say("Pick a day this year.");
    try testing.expectEqualStrings("Pick a day this year.", try said("x", &.{r}));
    try testing.expectEqualStrings("Pick a day this year.", try said("2026-02-30", &.{r}));
    try testing.expectEqualStrings("Pick a day this year.", try said("2025-12-31", &.{r}));
    // The longest bounds there are: every default fits.
    const far: PlainDateTime = .{ .date = .{ .year = -271821, .month = 9, .day = 30 }, .time = .{ .hour = 23, .minute = 59, .second = 59 } };
    const rules = [_]Rule{ .date(far.date, far.date), .time(far.time, far.time), .dateTime(far, far) };
    for (rules, [_][]const u8{ "+275760-09-13", "00:00", "+275760-09-13T00:00" }) |rule, v| {
        const issue = check(v, &.{rule}) orelse return error.Passed;
        try testing.expectEqual(Failure.bounds, issue.failure.?);
        var buf: [max_message]u8 = undefined;
        const text = message(issue, &buf);
        try testing.expect(text.len < max_message);
        try testing.expect(text[text.len - 1] == '.');
    }
}

test "#583: hostile text and bounds that aren't dates never panic" {
    var prng: std.Random.DefaultPrng = .init(583);
    const rnd = prng.random();
    const junk: PlainDate = .{ .year = std.math.minInt(i32), .month = 15, .day = 0 };
    const junk_time: PlainTime = .{ .hour = 31, .minute = 63, .second = 63, .nanosecond = std.math.maxInt(u30) };
    const every = [_]Rule{
        .date(null, null),                                                                     .date(PlainDate.min, PlainDate.max), .date(junk, junk),
        .time(null, null),                                                                     .time(junk_time, junk_time),         .dateTime(null, null),
        .dateTime(.{ .date = junk, .time = junk_time }, .{ .date = junk, .time = junk_time }),
    };
    // Every prefix and one-byte mutation of good text.
    const good = "+002026-12-09T09:30:15.123456789+01:00[Europe/Paris]";
    var bytes: [good.len]u8 = undefined;
    for (0..good.len + 1) |n| for (every) |r| {
        _ = msg(good[0..n], &.{r});
    };
    for (0..good.len) |i| for ([_]u8{ 0, '0', '9', ':', '-', 'T', ' ', '+', 0xff }) |b| {
        @memcpy(&bytes, good);
        bytes[i] = b;
        for (every) |r| _ = msg(&bytes, &.{r});
    };
    const alphabet = "0123456789-:+TZ .,[]=!x\xff";
    var buf: [48]u8 = undefined;
    for (0..20_000) |_| {
        const len = rnd.uintLessThan(usize, buf.len + 1);
        for (buf[0..len]) |*b| b.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        for (every) |r| _ = msg(buf[0..len], &.{r});
    }
    // Past the parser's limit: refused, not read.
    const big = try testing.allocator.alloc(u8, 1 << 16);
    defer testing.allocator.free(big);
    @memset(big, '1');
    for (every) |r| try testing.expect(fails(big, r));
}

test "#583: a bound that isn't a date or time is checked as the message shows it, clamped" {
    // 30 February is shown as 28 February: 28 February passes.
    const feb30: Rule = .date(.{ .year = 2026, .month = 2, .day = 30 }, null);
    try testing.expect(!fails("2026-02-28", feb30));
    try testing.expectEqualStrings("On or after 28 February 2026.", try said("2026-02-27", &.{feb30}));
    // Minute 63 is shown as 59: 10:00 passes.
    const late: Rule = .time(.{ .hour = 9, .minute = 63 }, null);
    try testing.expect(!fails("10:00", late));
    try testing.expectEqualStrings("At or after 09:59.", try said("09:58", &.{late}));
    const dt: Rule = .dateTime(.{ .date = .{ .year = 2026, .month = 4, .day = 31 }, .time = .{ .hour = 30 } }, null);
    try testing.expect(!fails("2026-04-30T23:00", dt)); // 31 April at hour 30: 30 April at 23:00
    try testing.expect(fails("2026-04-30T22:59:59", dt));
}

test "#583: offsets, annotations, Z, a lower-case t and a leap second, as Temporal's plain values read them" {
    const r: Rule = .dateTime(null, .{ .date = .{ .year = 2026, .month = 12, .day = 9 }, .time = .{ .hour = 17 } });
    // The offset is dropped: the wall-clock time is compared.
    try testing.expect(!fails("2026-12-09T17:00-12:00", r));
    try testing.expect(fails("2026-12-09T17:01+14:00", r));
    try testing.expect(!fails("2026-12-09t09:30", r));
    try testing.expect(!fails("2026-12-09T09:30[Europe/Paris][u-ca=iso8601]", r));
    // A UTC instant has no local date and time.
    try testing.expectEqual(Failure.format, check("2026-12-09T09:30Z", &.{r}).?.failure.?);
    // Annotations zui can't honour.
    try testing.expectEqual(Failure.format, check("2026-12-09T09:30[u-ca=gregory]", &.{r}).?.failure.?);
    try testing.expectEqual(Failure.format, check("2026-12-09[!foo=bar]", &.{.date(null, null)}).?.failure.?);
    try testing.expect(!fails("09:30-05:00", .time(null, null)));
    // A leap second is read as 59.
    try testing.expectEqual(Failure.bounds, check("23:59:60", &.{.time(null, .{ .hour = 17 })}).?.failure.?);
    try testing.expect(!fails("23:59:60", .time(null, .{ .hour = 23, .minute = 59, .second = 59 })));
}

test "review of #589: a bound's fraction of a second is shown, so the message tells the truth" {
    const half: PlainTime = .{ .hour = 9, .nanosecond = 500_000_000 };
    try testing.expectEqualStrings("At or after 09:00:00.5.", try said("09:00:00", &.{.time(half, null)}));
    try testing.expectEqualStrings("At or after 09:00:00.000000001.", try said("09:00", &.{.time(.{ .hour = 9, .nanosecond = 1 }, null)}));
    const from: PlainDateTime = .{ .date = .{ .year = 2026, .month = 12, .day = 9 }, .time = half };
    try testing.expectEqualStrings("On or after 9 December 2026 at 09:00:00.5.", try said("2026-12-09T09:00", &.{.dateTime(from, null)}));
}

test "review of #589: impossible numbers with a supported annotation are impossible, its digits kept" {
    try testing.expectEqual(Failure.impossible, check("2026-13-45[u-ca=iso8601]", &.{.date(null, null)}).?.failure.?);
    try testing.expectEqual(Failure.format, check("2026-13-45[u-ca=gregory]", &.{.date(null, null)}).?.failure.?);
}
