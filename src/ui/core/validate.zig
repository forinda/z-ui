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
//!     const err = try zui.validate.check(f, app.email.items, &email_rules);
//!     const fld = try w.beginField(f, @src(), rect, "Email", .{ .@"error" = err, .show = .when_touched, .submitted = app.submitted });
//!
//! A `Rule` is a plain value (a `Kind`, a tagged union, and an optional
//! message), not comptime reflection over a struct: rules can be built
//! at run time from configuration, and a project's own named rules are
//! a `[]const Rule` it reuses, with nothing about them in zui.
//!
//! `check` gives the first failing rule's message, or null. Messages are
//! English, with the rule's numbers filled in ("At least 8
//! characters."), or the rule's own (`Rule.say`). When the message shows
//! is the field's (`widgets.beginField`'s `show` and `submitted`): not
//! while someone types a first time, once they leave the field or send
//! the form. `form` checks a whole form on submit and focuses the first
//! field to fix.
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
//! - Text that isn't UTF-8 fails before any rule (`bad_text_message`).
//!
//! Every check is linear in the text's length, with no backtracking, and
//! takes untrusted bytes: nothing it is given makes it panic.
//!
//! Spec: https://html.spec.whatwg.org/multipage/input.html#valid-e-mail-address,
//! https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#constraints,
//! https://url.spec.whatwg.org/#absolute-url-with-fragment-string,
//! https://www.unicode.org/reports/tr29/ (grapheme clusters)
// ponytail: numbers in the C locale only ("1.5", not "1,5"); parse by the
// user's locale with #442.
// ponytail: an email's domain is ASCII; IDN domains (bücher.de) need
// IDNA to punycode, as browsers do before checking.
// ponytail: a url's host is checked only for being there; check its
// characters (WHATWG's forbidden host code points) if links get stored.
// ponytail: an override message is used as written; placeholders for the
// rule's numbers come with translations (#441).

const std = @import("std");
const Ui = @import("Ui.zig");
const Id = @import("id.zig").Id;
const grapheme = @import("../text/grapheme.zig");
const open_uri = @import("../platform/portal/open_uri.zig");

/// The longest default message in bytes; a range's numbers too long to
/// fit give "Out of range." instead.
pub const max_message = 128;

/// What `check` says of text that isn't UTF-8, before any rule.
pub const bad_text_message = "This contains bytes that aren't text.";

/// Bounds for a number (`Kind.range`), inclusive; null for none.
pub const Range = struct { min: ?f64 = null, max: ?f64 = null };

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

    /// The app's own check `c`, saying `message` (borrowed) when it fails.
    pub fn custom(c: Custom, message: []const u8) Rule {
        return .{ .kind = .{ .custom = c }, .message = message };
    }

    /// This rule saying `message` (borrowed) instead of its default.
    pub fn say(rule: Rule, message: []const u8) Rule {
        var r = rule;
        r.message = message;
        return r;
    }
};

/// The first failing rule's message for `value`, written into `buf`
/// (cut at a character if it doesn't fit), or null when every rule
/// passes. For checks outside a frame; `check` in one.
pub fn checkBuf(buf: []u8, value: []const u8, rules: []const Rule) ?[]const u8 {
    var scratch: [max_message]u8 = undefined;
    const text = failure(value, rules, &scratch) orelse return null;
    var n = @min(buf.len, text.len);
    while (n > 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    @memcpy(buf[0..n], text[0..n]);
    return buf[0..n];
}

/// The first failing rule's message for `value`, in the frame's arena,
/// or null when every rule passes: what a field's `error` takes.
pub fn check(f: *Ui.Frame, value: []const u8, rules: []const Rule) error{OutOfMemory}!?[]const u8 {
    return checkAlloc(f.arena, value, rules);
}

fn checkAlloc(arena: std.mem.Allocator, value: []const u8, rules: []const Rule) error{OutOfMemory}!?[]const u8 {
    var scratch: [max_message]u8 = undefined;
    const text = failure(value, rules, &scratch) orelse return null;
    return try arena.dupe(u8, text);
}

/// One field of a form, for `form`.
pub const Entry = struct {
    /// What was typed. Borrowed.
    value: []const u8,
    rules: []const Rule,
    /// The control focused when this entry is the first to fail (a text
    /// field's `Result.id`); none to focus nothing.
    control: Id = .none,
};

/// Whether every entry passes: call it when the form is sent. When one
/// fails, the first failing entry's control gets focus (none: focus
/// stays), so the user starts on what to fix; each field shows its own
/// error from its `submitted`.
pub fn form(f: *Ui.Frame, entries: []const Entry) bool {
    var scratch: [max_message]u8 = undefined;
    for (entries) |e| if (failure(e.value, e.rules, &scratch) != null) {
        if (e.control != .none and f.input != null) f.focus(e.control);
        return false;
    };
    return true;
}

/// The message of the first rule `value` fails (its own, or the default
/// written into `scratch`), or null.
fn failure(value: []const u8, rules: []const Rule, scratch: *[max_message]u8) ?[]const u8 {
    if (rules.len == 0) return null;
    if (!std.unicode.utf8ValidateSlice(value)) return bad_text_message;
    for (rules) |r| if (!passes(r.kind, value)) return r.message orelse defaultMessage(r.kind, scratch);
    return null;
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

fn defaultMessage(kind: Kind, scratch: *[max_message]u8) []const u8 {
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
            unreachable) catch "Out of range.", // a range with no bounds never fails
        .one_of => "Pick one of the choices.",
        .email => "Enter an email address, like name@example.org.",
        .url => "Enter a web address starting with https://.",
        .integer => "Enter a whole number.",
        .number => "Enter a number.",
        .matches => "Doesn't match.",
        .custom => "This isn't valid.",
    };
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
    return checkBuf(&S.buf, value, rules);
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
    const m = checkBuf(&small, "short", &.{.minLen(8)}) orelse return error.NoMessage;
    try testing.expectEqualStrings("At least 8", m);
    // Cut before a character that doesn't fit whole, never inside it.
    var one: [1]u8 = undefined;
    try testing.expectEqualStrings("", checkBuf(&one, "", &.{Rule.required.say("Écrivez.")}) orelse return error.NoMessage);
    var tiny: [0]u8 = .{};
    try testing.expectEqualStrings("", checkBuf(&tiny, "", &.{.required}) orelse return error.NoMessage);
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

test "#528: check in a frame puts the message in the frame's arena; out of memory comes back as an error" {
    const m = (try checkAlloc(testing.allocator, "x", &.{.minLen(8)})) orelse return error.NoMessage;
    defer testing.allocator.free(m);
    try testing.expectEqualStrings("At least 8 characters.", m);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const text = (try checkAlloc(gpa, "x", &.{.minLen(8)})) orelse return error.NoMessage;
            gpa.free(text);
            try testing.expect((try checkAlloc(gpa, "abcdefgh", &.{.minLen(8)})) == null);
        }
    }.run, .{});
}

const t_ui = @import("../widgets/test_ui.zig");
const text_input = @import("../widgets/text_input.zig");

test "#528: form says whether every entry passes, and gives the first failing one's control focus" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(testing.allocator);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    try a.appendSlice(testing.allocator, "ok");

    var f = try t.frame(400, 200, 1);
    const ra = try text_input.textInput(&f, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, testing.allocator, &a, .{});
    const rb = try text_input.textInput(&f, @src(), .{ .x = 0, .y = 40, .w = 200, .h = 30 }, testing.allocator, &b, .{});
    // Two fields, the second empty and required: not sent, and the
    // second focused even though the first was.
    f.focus(ra.id);
    try testing.expect(!form(&f, &.{
        .{ .value = a.items, .rules = &.{.required}, .control = ra.id },
        .{ .value = b.items, .rules = &.{ .required, .minLen(3) }, .control = rb.id },
    }));
    try testing.expectEqual(rb.id, f.input.?.focused);
    try f.end();
    // All passing: true, focus left alone.
    var g = try t.frame(400, 200, 1);
    _ = try text_input.textInput(&g, @src(), .{ .x = 0, .y = 0, .w = 200, .h = 30 }, testing.allocator, &a, .{});
    g.focus(ra.id);
    try testing.expect(form(&g, &.{.{ .value = a.items, .rules = &.{.required}, .control = ra.id }}));
    try testing.expectEqual(ra.id, g.input.?.focused);
    try g.end();
    // An entry with no control fails without moving focus; one after it
    // with a control doesn't take focus over it either: the first
    // failing one is the one to fix.
    var h = try t.frame(400, 200, 1);
    h.focus(ra.id);
    try testing.expect(!form(&h, &.{
        .{ .value = "", .rules = &.{.required} },
        .{ .value = "", .rules = &.{.required}, .control = rb.id },
    }));
    try testing.expectEqual(ra.id, h.input.?.focused);
    try h.end();
}
