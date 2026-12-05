// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! The changelog from the commits: what went into main since the last
//! release, one entry per pull request, grouped the Keep a Changelog way,
//! and the version that follows from it.
//!
//!   zig run tools/changelog.zig -- next 2026-12-06 < log  # tools/release.sh
//!   zig run tools/changelog.zig -- notes 0.2.0
//!   zig run tools/changelog.zig -- breaking "refactor(api)!: …"  # "breaking"
//!
//! `next` reads that log on stdin and, when it holds something for app
//! authors, writes the next version's section into CHANGELOG.md and the
//! version into build.zig.zon, and prints the version; it changes nothing
//! and prints nothing when there's nothing to release. `notes` prints a
//! version's section, the release notes.
//!
//! A pull request can bring change files, `.changes/<name>.md`: each one's
//! text is a line of the changelog in place of the title (which still
//! says the section, and whether it breaks apps). A breaking change has
//! to bring one. The log's records carry them: subject 0x1f body 0x1f
//! each file's text ended by 0x1d, the record ended by 0x1e
//! (tools/release.sh builds it).
//!
//! Otherwise an entry is a pull request's title (the body of GitHub's
//! merge commit, "Merge pull request #N from …"), or a commit's subject
//! pushed to main itself. Titles are conventional commits
//! (https://www.conventionalcommits.org/en/v1.0.0/): `feat` is Added,
//! `fix` Fixed, `refactor` and `perf` Changed; a `!` after the type, or a
//! `BREAKING CHANGE:` footer, marks a breaking change, listed first under
//! Changed. `docs`, `test`, `build`, `ci`, `chore` and `style` aren't for
//! app authors and are left out, unless breaking. A title that isn't a
//! conventional commit goes under Other: never dropped (under Changed if a
//! `!` before its colon or a footer says it breaks something). Titles are
//! written as plain text, scope included: "@" mentions nobody, "[", "]",
//! "<" and "\\" are escaped.
//!
//! The version (https://semver.org/spec/v2.0.0.html): a breaking change
//! bumps the major version (the minor one before 1.0), a feature the
//! minor, anything else the patch.

const std = @import("std");

/// Where an entry goes.
pub const Kind = enum {
    added,
    changed,
    fixed,
    other,

    fn heading(k: Kind) []const u8 {
        return switch (k) {
            .added => "Added",
            .changed => "Changed",
            .fixed => "Fixed",
            .other => "Other",
        };
    }
};

/// One line of the changelog.
pub const Entry = struct {
    kind: Kind,
    breaking: bool = false,
    /// The conventional commit's scope ("widgets"), or empty.
    scope: []const u8 = "",
    /// What changed: the description after the type and scope.
    text: []const u8,
    /// The pull request it came in, if it came in one.
    pr: ?u32 = null,
    /// A change file's text (`.changes/*.md`), written in place of `text`
    /// (and the scope) when there is one.
    note: []const u8 = "",
};

/// The entry for a commit on main's first-parent line (`subject`, `body`
/// as git gives them), or null for one left out.
pub fn parse(subject: []const u8, body: []const u8) ?Entry {
    const r = classify(subject, body);
    return if (r.kept) r.entry else null;
}

/// Whether a pull request titled `title` breaks apps: a `!` before its
/// colon. Such a pull request has to bring a change file.
pub fn isBreaking(title: []const u8) bool {
    return classify(title, "").entry.breaking;
}

/// A commit's entry, and whether it's kept without a change file (left
/// out: docs, tests, build, …; then the entry goes under Other).
fn classify(subject: []const u8, body: []const u8) struct { entry: Entry, kept: bool = true } {
    const e = classifyTitle(subject, body);
    return if (e) |entry| .{ .entry = entry } else .{ .entry = .{ .kind = .other, .text = "", .pr = prOf(subject) }, .kept = false };
}

/// The pull request number in a merge commit's or a squash merge's
/// subject.
fn prOf(subject: []const u8) ?u32 {
    const merge = "Merge pull request #";
    if (std.mem.startsWith(u8, subject, merge)) {
        const num = subject[merge.len..];
        return std.fmt.parseInt(u32, num[0 .. std.mem.indexOfScalar(u8, num, ' ') orelse num.len], 10) catch null;
    }
    const t = std.mem.trimEnd(u8, subject, " \t\r\n");
    if (!std.mem.endsWith(u8, t, ")")) return null;
    const i = std.mem.lastIndexOf(u8, t, " (#") orelse return null;
    return std.fmt.parseInt(u32, t[i + 3 .. t.len - 1], 10) catch null;
}

fn classifyTitle(subject: []const u8, body: []const u8) ?Entry {
    var title = std.mem.trim(u8, subject, " \t\r\n");
    var pr: ?u32 = null;
    const merge = "Merge pull request #";
    if (std.mem.startsWith(u8, title, merge)) {
        const num = title[merge.len..];
        pr = std.fmt.parseInt(u32, num[0 .. std.mem.indexOfScalar(u8, num, ' ') orelse num.len], 10) catch null;
        // The pull request's title: the body's first line.
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t\r");
            if (t.len > 0) {
                title = t;
                break;
            }
        }
    } else if (std.mem.endsWith(u8, title, ")")) {
        // A squash merge: "title (#N)".
        if (std.mem.lastIndexOf(u8, title, " (#")) |i| {
            if (std.fmt.parseInt(u32, title[i + 3 .. title.len - 1], 10)) |n| {
                pr = n;
                title = title[0..i];
            } else |_| {}
        }
    }
    const footer = std.mem.indexOf(u8, body, "BREAKING CHANGE:") != null or
        std.mem.indexOf(u8, body, "BREAKING-CHANGE:") != null;
    // A ! before the colon marks a breaking change, even when the rest
    // isn't a conventional commit: never a patch release by mistake.
    const colon = std.mem.indexOf(u8, title, ": ") orelse std.mem.indexOfScalar(u8, title, ':');
    const bang = if (colon) |at| std.mem.indexOfScalar(u8, title[0..at], '!') != null else false;
    const other: Entry = .{ .kind = if (bang or footer) .changed else .other, .breaking = bang or footer, .text = title, .pr = pr };

    // type(scope)!: description
    const c = colon orelse return other;
    if (c + 2 > title.len or title[c + 1] != ' ') return other;
    var head = title[0..c];
    const text = std.mem.trim(u8, title[c + 2 ..], " \t");
    if (std.mem.endsWith(u8, head, "!")) head = head[0 .. head.len - 1];
    var scope: []const u8 = "";
    if (std.mem.indexOfScalar(u8, head, '(')) |open| {
        if (!std.mem.endsWith(u8, head, ")")) return other;
        scope = head[open + 1 .. head.len - 1];
        head = head[0..open];
    }
    if (head.len == 0 or text.len == 0) return other;
    for (head) |b| if (!std.ascii.isLower(b)) return other;

    const breaking = bang or footer;
    const Type = enum { feat, fix, refactor, perf, docs, @"test", build, ci, chore, style };
    const kind: Kind = switch (std.meta.stringToEnum(Type, head) orelse return other) {
        .feat => .added,
        .fix => .fixed,
        .refactor, .perf => .changed,
        // Not for app authors, unless breaking.
        .docs, .@"test", .build, .ci, .chore, .style => if (breaking) .changed else return null,
    };
    return .{ .kind = if (breaking) .changed else kind, .breaking = breaking, .scope = scope, .text = text, .pr = pr };
}

/// A release version, major.minor.patch.
pub const Version = struct {
    major: u32,
    minor: u32,
    patch: u32,

    /// `s` as a version, or null.
    pub fn parse(s: []const u8) ?Version {
        var parts: [3]u32 = undefined;
        var it = std.mem.splitScalar(u8, s, '.');
        for (&parts) |*part| part.* = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        if (it.next() != null) return null;
        return .{ .major = parts[0], .minor = parts[1], .patch = parts[2] };
    }

    /// The version after `v` for `entries`.
    pub fn next(v: Version, entries: []const Entry) error{Overflow}!Version {
        var breaking = false;
        var added = false;
        for (entries) |e| {
            breaking = breaking or e.breaking;
            added = added or e.kind == .added;
        }
        const add = std.math.add;
        if (breaking and v.major > 0) return .{ .major = try add(u32, v.major, 1), .minor = 0, .patch = 0 };
        if (breaking or added) return .{ .major = v.major, .minor = try add(u32, v.minor, 1), .patch = 0 };
        return .{ .major = v.major, .minor = v.minor, .patch = try add(u32, v.patch, 1) };
    }

    /// Writes "major.minor.patch".
    pub fn format(v: Version, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}", .{ v.major, v.minor, v.patch });
    }
};

/// The files a release changes, rewritten.
pub const Release = struct {
    version: Version,
    changelog: []u8,
    zon: []u8,
};

/// Errors from files that aren't laid out as expected.
pub const Error = error{ NoVersion, NoUnreleased, NoLinks, Overflow, OutOfMemory, WriteFailed };

/// The release `log` (records of subject 0x1f body, each ended by 0x1e)
/// makes on top of `changelog` and `zon`, dated `date`; null when the log
/// holds nothing for app authors.
pub fn release(gpa: std.mem.Allocator, changelog: []const u8, zon: []const u8, log: []const u8, date: []const u8) Error!?Release {
    // The version now, in the zon.
    const key = ".version = \"";
    const at = std.mem.indexOf(u8, zon, key) orelse return error.NoVersion;
    const v_start = at + key.len;
    const v_end = std.mem.indexOfScalarPos(u8, zon, v_start, '"') orelse return error.NoVersion;
    const now = Version.parse(zon[v_start..v_end]) orelse return error.NoVersion;

    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);
    // Records of subject 0x1f body 0x1f change files (each ended by
    // 0x1d), each ended by 0x1e.
    var records = std.mem.splitScalar(u8, log, 0x1e);
    while (records.next()) |raw| {
        const rec = std.mem.trimStart(u8, raw, "\n");
        if (rec.len == 0) continue;
        var fields = std.mem.splitScalar(u8, rec, 0x1f);
        const subject = fields.first();
        const body = fields.next() orelse "";
        const files = fields.rest();
        const c = classify(subject, body);
        var noted = false;
        var it = std.mem.splitScalar(u8, files, 0x1d);
        while (it.next()) |file| {
            const note = std.mem.trim(u8, file, " \t\r\n");
            if (note.len == 0) continue;
            var e = c.entry;
            e.note = note;
            try entries.append(gpa, e);
            noted = true;
        }
        if (!noted and c.kept) try entries.append(gpa, c.entry);
    }
    if (entries.items.len == 0) return null;
    const next = try now.next(entries.items);

    // Where the new section goes: under "## [Unreleased]", taking what
    // was written there.
    const heading = lineStarting(changelog, "## [Unreleased]") orelse return error.NoUnreleased;
    const after = lineEnd(changelog, heading);
    // The links come after the heading; a section after them ends it.
    const links = lineStartingFrom(changelog, after, "[Unreleased]: ") orelse return error.NoLinks;
    const unreleased_end = @min(lineStartingFrom(changelog, after, "## [") orelse links, links);
    const written = std.mem.trim(u8, changelog[after..unreleased_end], " \t\r\n");
    const url = changelog[links + "[Unreleased]: ".len .. lineEnd(changelog, links)];
    const base = url[0 .. std.mem.indexOf(u8, url, "/compare/") orelse return error.NoLinks];

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(changelog[0..after]);
    try w.print("\n## [{f}] - {s}\n\n", .{ next, date });
    if (written.len > 0) try w.print("{s}\n\n", .{written});
    for ([_]Kind{ .added, .changed, .fixed, .other }) |kind| {
        var any = false;
        // Breaking changes first.
        for ([_]bool{ true, false }) |breaking| for (entries.items) |e| {
            if (e.kind != kind or e.breaking != breaking) continue;
            if (!any) try w.print("### {s}\n\n", .{kind.heading()});
            any = true;
            try w.writeAll("- ");
            if (e.breaking) try w.writeAll("**Breaking:** ");
            if (e.note.len > 0) {
                try writeNote(w, e.note);
            } else {
                if (e.scope.len > 0) {
                    try w.writeAll("**");
                    try writeText(w, e.scope);
                    try w.writeAll(":** ");
                }
                try writeText(w, e.text);
            }
            if (e.pr) |n| try w.print(" ([#{d}]({s}/pull/{d}))", .{ n, base, n });
            try w.writeAll("\n");
        };
        if (any) try w.writeAll("\n");
    }
    try w.writeAll(changelog[unreleased_end..links]);
    try w.print("[Unreleased]: {s}/compare/v{f}...HEAD\n[{f}]: {s}/releases/tag/v{f}\n", .{ base, next, next, base, next });
    const links_end = @min(changelog.len, lineEnd(changelog, links));
    const tail = changelog[links_end..];
    try w.writeAll(if (std.mem.startsWith(u8, tail, "\n")) tail[1..] else tail);

    var new_zon: std.Io.Writer.Allocating = .init(gpa);
    defer new_zon.deinit();
    try new_zon.writer.print("{s}{f}{s}", .{ zon[0..v_start], next, zon[v_end..] });

    const new_changelog = try out.toOwnedSlice();
    errdefer gpa.free(new_changelog);
    return .{ .version = next, .changelog = new_changelog, .zon = try new_zon.toOwnedSlice() };
}

/// Writes a title as plain text: no mention of anyone (a zero-width
/// space after "@"), no links, images or HTML ("[", "]", "<" escaped, and
/// "\\" itself, so a title's own backslashes can't undo that).
fn writeText(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |b| switch (b) {
        '@' => try w.writeAll("@\u{200B}"),
        '[', ']', '<', '\\' => try w.print("\\{c}", .{b}),
        '\r', '\n' => try w.writeByte(' '),
        else => try w.writeByte(b),
    };
}

/// Writes a change file's text as a list item: its markdown kept (it was
/// reviewed in its pull request), lines after the first indented under
/// the item, blank lines dropped (one item), "@" mentioning nobody.
fn writeNote(w: *std.Io.Writer, note: []const u8) std.Io.Writer.Error!void {
    var lines = std.mem.splitScalar(u8, note, '\n');
    var first = true;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (!first) try w.writeAll("\n  ");
        first = false;
        for (line) |b| if (b == '@') try w.writeAll("@\u{200B}") else try w.writeByte(b);
    }
}

/// The section for `version` in `changelog` without its heading: the
/// release notes; null when there's none.
pub fn notes(changelog: []const u8, version: []const u8) ?[]const u8 {
    var buf: [64]u8 = undefined;
    const heading = std.fmt.bufPrint(&buf, "## [{s}]", .{version}) catch return null;
    const at = lineStarting(changelog, heading) orelse return null;
    const start = lineEnd(changelog, at);
    const end = @min(
        lineStartingFrom(changelog, start, "## [") orelse changelog.len,
        lineStartingFrom(changelog, start, "[Unreleased]: ") orelse changelog.len,
    );
    return std.mem.trim(u8, changelog[start..end], " \t\r\n");
}

/// Where the first line starting with `prefix` starts.
fn lineStarting(text: []const u8, prefix: []const u8) ?usize {
    return lineStartingFrom(text, 0, prefix);
}

/// Where the first line from `from` (a line's start) starting with
/// `prefix` starts.
fn lineStartingFrom(text: []const u8, from: usize, prefix: []const u8) ?usize {
    var i = from;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], prefix)) return i;
        i = lineEnd(text, i);
    }
    return null;
}

/// Where the line holding `at` ends, after its newline.
fn lineEnd(text: []const u8, at: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |nl| nl + 1 else text.len;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.vector;
    const usage = "usage: changelog next <date> < log | changelog notes <version> | changelog breaking <title>\n";
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(16 << 20);
    if (args.len != 3) return fail(io, usage);
    const mode = std.mem.span(args[1]);
    const arg = std.mem.span(args[2]);
    if (std.mem.eql(u8, mode, "breaking")) {
        try std.Io.File.stdout().writeStreamingAll(io, if (isBreaking(arg)) "breaking\n" else "not breaking\n");
        return;
    }

    const changelog = try cwd.readFileAlloc(io, "CHANGELOG.md", gpa, limit);
    defer gpa.free(changelog);
    if (std.mem.eql(u8, mode, "notes")) {
        const text = notes(changelog, arg) orelse return fail(io, "no such version in CHANGELOG.md\n");
        try std.Io.File.stdout().writeStreamingAll(io, text);
        try std.Io.File.stdout().writeStreamingAll(io, "\n");
    } else if (std.mem.eql(u8, mode, "next")) {
        var buf: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
        const log = try stdin.interface.allocRemaining(gpa, limit);
        defer gpa.free(log);
        const zon = try cwd.readFileAlloc(io, "build.zig.zon", gpa, limit);
        defer gpa.free(zon);
        const r = release(gpa, changelog, zon, log, arg) catch |err| switch (err) {
            error.NoVersion => fail(io, "no .version in build.zig.zon\n"),
            error.NoUnreleased => fail(io, "no \"## [Unreleased]\" heading in CHANGELOG.md\n"),
            error.NoLinks => fail(io, "no \"[Unreleased]: <url>/compare/...\" link in CHANGELOG.md\n"),
            else => |e| return e,
        } orelse return;
        defer gpa.free(r.changelog);
        defer gpa.free(r.zon);
        try cwd.writeFile(io, .{ .sub_path = "CHANGELOG.md", .data = r.changelog });
        try cwd.writeFile(io, .{ .sub_path = "build.zig.zon", .data = r.zon });
        var out: [32]u8 = undefined;
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&out, "{f}\n", .{r.version}));
    } else return fail(io, usage);
}

/// Says what's wrong and exits with 1: a message, not a stack trace.
fn fail(io: std.Io, message: []const u8) noreturn {
    std.Io.File.stderr().writeStreamingAll(io, "changelog: ") catch {};
    std.Io.File.stderr().writeStreamingAll(io, message) catch {};
    std.process.exit(1);
}

const testing = std.testing;

test "a merged pull request's entry is its title, with its number" {
    const e = parse("Merge pull request #341 from forinda/323-text-area", "feat(widgets): multi-line text area with undo\n").?;
    try testing.expectEqual(Kind.added, e.kind);
    try testing.expectEqualStrings("widgets", e.scope);
    try testing.expectEqualStrings("multi-line text area with undo", e.text);
    try testing.expectEqual(341, e.pr.?);
    try testing.expect(!e.breaking);
}

test "types land in their sections; what isn't for app authors is left out" {
    try testing.expectEqual(Kind.fixed, parse("fix(core): a frame that took input is built again", "").?.kind);
    try testing.expectEqual(Kind.changed, parse("refactor(api): review the public API", "").?.kind);
    try testing.expectEqual(Kind.changed, parse("perf: faster", "").?.kind);
    try testing.expectEqual(null, parse("docs: a typo", ""));
    try testing.expectEqual(null, parse("chore(release): v0.2.0", ""));
    try testing.expectEqual(null, parse("Merge pull request #9 from a/b", "ci: cache zig\n"));
    // A squash merge's "(#N)".
    const sq = parse("fix: caret at the end (#12)", "").?;
    try testing.expectEqual(12, sq.pr.?);
    try testing.expectEqualStrings("caret at the end", sq.text);
}

test "a breaking change, by ! or a footer, even of a type left out otherwise" {
    const bang = parse("feat(api)!: zui.text holds all of text", "").?;
    try testing.expect(bang.breaking);
    try testing.expectEqual(Kind.changed, bang.kind);
    const footer = parse("refactor: rename", "BREAKING CHANGE: Ui.decorations is Ui.title_bar\n").?;
    try testing.expect(footer.breaking);
    try testing.expect(parse("build!: zig 0.18", "").?.breaking);
}

test "a title that isn't a conventional commit is kept, under Other" {
    const e = parse("Merge pull request #5 from a/b", "Make it faster\n").?;
    try testing.expectEqual(Kind.other, e.kind);
    try testing.expectEqualStrings("Make it faster", e.text);
    try testing.expectEqual(5, e.pr.?);
    try testing.expectEqual(Kind.other, parse("feature: no such type", "").?.kind);
}

test "the version follows from the entries" {
    const v = Version.parse("0.1.0").?;
    const fix: Entry = .{ .kind = .fixed, .text = "x" };
    const feat: Entry = .{ .kind = .added, .text = "x" };
    const breaking: Entry = .{ .kind = .changed, .breaking = true, .text = "x" };
    try testing.expectEqual(Version{ .major = 0, .minor = 1, .patch = 1 }, try v.next(&.{fix}));
    try testing.expectEqual(Version{ .major = 0, .minor = 2, .patch = 0 }, try v.next(&.{ fix, feat }));
    try testing.expectEqual(Version{ .major = 0, .minor = 2, .patch = 0 }, try v.next(&.{breaking}));
    const one = Version.parse("1.4.2").?;
    try testing.expectEqual(Version{ .major = 2, .minor = 0, .patch = 0 }, try one.next(&.{ feat, breaking }));
    try testing.expectEqual(Version{ .major = 1, .minor = 5, .patch = 0 }, try one.next(&.{feat}));
    try testing.expectEqual(null, Version.parse("1.2"));
    try testing.expectEqual(null, Version.parse("1.2.x"));
}

const test_changelog =
    \\# Changelog
    \\
    \\Intro.
    \\
    \\## [Unreleased]
    \\
    \\A word on this release.
    \\
    \\## [0.1.0] - 2026-12-05
    \\
    \\The first release.
    \\
    \\[Unreleased]: https://github.com/forinda/z-ui/compare/v0.1.0...HEAD
    \\[0.1.0]: https://github.com/forinda/z-ui/releases/tag/v0.1.0
    \\
;

const test_zon =
    \\.{
    \\    .name = .z_ui,
    \\    .version = "0.1.0",
    \\}
    \\
;

fn record(comptime subject: []const u8, comptime body: []const u8) []const u8 {
    return subject ++ "\x1f" ++ body ++ "\x1e";
}

test "a release writes the next version's section, the links and the zon" {
    const log = comptime record("Merge pull request #345 from a/b", "fix(core): focus kept after a dialog\n") ++ "\n" ++
        record("Merge pull request #344 from a/c", "feat(build)!: changelog from commits\n") ++ "\n" ++
        record("Merge pull request #343 from a/d", "docs: words\n") ++ "\n";
    const r = (try release(testing.allocator, test_changelog, test_zon, log, "2026-12-06")).?;
    defer testing.allocator.free(r.changelog);
    defer testing.allocator.free(r.zon);
    try testing.expectEqual(Version{ .major = 0, .minor = 2, .patch = 0 }, r.version);
    try testing.expectEqualStrings(
        \\.{
        \\    .name = .z_ui,
        \\    .version = "0.2.0",
        \\}
        \\
    , r.zon);
    try testing.expectEqualStrings(
        \\# Changelog
        \\
        \\Intro.
        \\
        \\## [Unreleased]
        \\
        \\## [0.2.0] - 2026-12-06
        \\
        \\A word on this release.
        \\
        \\### Changed
        \\
        \\- **Breaking:** **build:** changelog from commits ([#344](https://github.com/forinda/z-ui/pull/344))
        \\
        \\### Fixed
        \\
        \\- **core:** focus kept after a dialog ([#345](https://github.com/forinda/z-ui/pull/345))
        \\
        \\## [0.1.0] - 2026-12-05
        \\
        \\The first release.
        \\
        \\[Unreleased]: https://github.com/forinda/z-ui/compare/v0.2.0...HEAD
        \\[0.2.0]: https://github.com/forinda/z-ui/releases/tag/v0.2.0
        \\[0.1.0]: https://github.com/forinda/z-ui/releases/tag/v0.1.0
        \\
    , r.changelog);
}

test "nothing for app authors, no release" {
    const log = comptime record("Merge pull request #3 from a/b", "docs: words\n") ++ record("chore(release): v0.2.0", "");
    try testing.expectEqual(null, try release(testing.allocator, test_changelog, test_zon, log, "2026-12-06"));
    try testing.expectEqual(null, try release(testing.allocator, test_changelog, test_zon, "", "2026-12-06"));
}

test "files laid out otherwise are errors, not guesses" {
    const log = comptime record("fix: x", "");
    try testing.expectError(error.NoVersion, release(testing.allocator, test_changelog, ".{}", log, "d"));
    try testing.expectError(error.NoUnreleased, release(testing.allocator, "# Changelog\n", test_zon, log, "d"));
}

test "a version's notes are its section, up to the next one or the links" {
    try testing.expectEqualStrings("The first release.", notes(test_changelog, "0.1.0").?);
    try testing.expectEqualStrings("A word on this release.", notes(test_changelog, "Unreleased").?);
    try testing.expectEqual(null, notes(test_changelog, "9.9.9"));
}

test "a ! marks a breaking change even in a title that isn't otherwise conventional; it goes under Changed" {
    for ([_][]const u8{ "Feat!: x", "feature!: x", "fix!(api): x", "feat!: " }) |t| {
        const e = parse(t, "").?;
        try testing.expect(e.breaking);
        try testing.expectEqual(Kind.changed, e.kind);
    }
    const footer = parse("Make it faster", "BREAKING CHANGE: no more x\n").?;
    try testing.expectEqual(Kind.changed, footer.kind);
    // Only a ! before the colon counts.
    try testing.expect(!parse("Make it faster: really!", "").?.breaking);
}

test "a version that would overflow is an error, not a crash" {
    const big = Version.parse("4294967295.4294967295.4294967295").?;
    const breaking: Entry = .{ .kind = .changed, .breaking = true, .text = "x" };
    try testing.expectError(error.Overflow, big.next(&.{breaking}));
}

test "headings and links out of order are errors, not crashes" {
    const log = comptime record("fix: x", "");
    const links_first =
        \\[Unreleased]: https://x/compare/v0.1.0...HEAD
        \\## [Unreleased]
        \\
    ;
    try testing.expectError(error.NoLinks, release(testing.allocator, links_first, test_zon, log, "d"));
    const heading_after_links =
        \\## [Unreleased]
        \\
        \\[Unreleased]: https://x/compare/v0.1.0...HEAD
        \\## [0.0.1]
        \\
    ;
    const r = (try release(testing.allocator, heading_after_links, test_zon, log, "d")).?;
    defer testing.allocator.free(r.changelog);
    defer testing.allocator.free(r.zon);
}

test "titles can't mention people or add links and markup to the notes" {
    const log = comptime record("Merge pull request #7 from a/b", "fix: thanks @someone, see [this](http://x) <b>\n");
    const r = (try release(testing.allocator, test_changelog, test_zon, log, "d")).?;
    defer testing.allocator.free(r.changelog);
    defer testing.allocator.free(r.zon);
    try testing.expect(std.mem.indexOf(u8, r.changelog, "- thanks @\u{200B}someone, see \\[this\\](http://x) \\<b> ([#7]") != null);
}

fn change(comptime subject: []const u8, comptime body: []const u8, comptime notes_: []const []const u8) []const u8 {
    var out: []const u8 = subject ++ "\x1f" ++ body ++ "\x1f";
    for (notes_) |n| out = out ++ n ++ "\x1d";
    return out ++ "\x1e";
}

test "a change file's text replaces the title's; the title still says where it goes" {
    const log = comptime change("Merge pull request #341 from a/b", "feat(widgets): multi-line text area with undo\n", &.{
        "**Text area:** a multi-line field: wrapped lines,\nUp and Down keep the column.\n",
    }) ++ "\n" ++ change("Merge pull request #342 from a/c", "refactor(api)!: review the public API\n", &.{
        "Text APIs moved under `zui.text` (`zui.run` → `zui.text.run`); thanks @someone.",
    });
    const r = (try release(testing.allocator, test_changelog, test_zon, log, "d")).?;
    defer testing.allocator.free(r.changelog);
    defer testing.allocator.free(r.zon);
    const want =
        \\### Added
        \\
        \\- **Text area:** a multi-line field: wrapped lines,
        \\  Up and Down keep the column. ([#341](https://github.com/forinda/z-ui/pull/341))
        \\
        \\### Changed
        \\
        \\- **Breaking:** Text APIs moved under `zui.text` (`zui.run` → `zui.text.run`); thanks @
    ++ "\u{200B}" ++
        \\someone. ([#342](https://github.com/forinda/z-ui/pull/342))
        \\
    ;
    try testing.expect(std.mem.indexOf(u8, r.changelog, want) != null);
}

test "each change file in a pull request is a line; one in a pull request left out still counts" {
    const log = comptime change("Merge pull request #9 from a/b", "fix(text): two fixes\n", &.{ "First.", "Second." }) ++
        change("Merge pull request #10 from a/c", "docs: a guide\n", &.{"A new guide to themes."});
    const r = (try release(testing.allocator, test_changelog, test_zon, log, "d")).?;
    defer testing.allocator.free(r.changelog);
    defer testing.allocator.free(r.zon);
    try testing.expect(std.mem.indexOf(u8, r.changelog, "- First. ([#9]") != null);
    try testing.expect(std.mem.indexOf(u8, r.changelog, "- Second. ([#9]") != null);
    try testing.expect(std.mem.indexOf(u8, r.changelog, "### Other\n\n- A new guide to themes. ([#10]") != null);
    // A change file alone doesn't make a breaking change or a feature: a patch.
    try testing.expectEqual(Version{ .major = 0, .minor = 1, .patch = 1 }, r.version);
}

test "whether a title is a breaking change, for the pull request check" {
    try testing.expect(isBreaking("refactor(api)!: zui.text"));
    try testing.expect(isBreaking("Feat!: x"));
    try testing.expect(!isBreaking("feat(widgets): text area"));
    try testing.expect(!isBreaking(""));
    // Titles of types left out of the changelog have an answer too.
    try testing.expect(!isBreaking("build: changelog and release notes from pull request titles"));
    try testing.expect(isBreaking("build!: zig 0.18"));
    try testing.expect(!isBreaking("Merge pull request #1 from a/b"));
}

test "the scope and backslashes are plain text too" {
    const log = comptime record("Merge pull request #8 from a/b", "fix(@someone): a \\[click\\](http://x)\n");
    const r = (try release(testing.allocator, test_changelog, test_zon, log, "d")).?;
    defer testing.allocator.free(r.changelog);
    defer testing.allocator.free(r.zon);
    try testing.expect(std.mem.indexOf(u8, r.changelog, "- **@\u{200B}someone:** a \\\\\\[click\\\\\\](http://x) ([#8]") != null);
}
