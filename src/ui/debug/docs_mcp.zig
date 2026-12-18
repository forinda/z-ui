// SPDX-License-Identifier: MIT

//! `zui-docs-mcp`'s tools: the published docs site
//! (https://zui.forinda.org/) served to AI tools over MCP
//! (https://modelcontextprotocol.io/specification), with `mcp.zig`'s
//! protocol and stdio framing. The site publishes every page as markdown
//! beside its HTML and lists them in `pages.json` (llmstxt.org's
//! proposal); the tools read those:
//!
//! - `list_pages`: every page's path, title, group and description.
//! - `read_page(path)`: a page's markdown.
//! - `search_docs(query, limit)`: pages ranked by `text.fuzzy` on titles
//!   and by how often the query's words appear, with the lines matched.
//! - `features(area)`: the Features page's rows.
//! - `example(name)`: an example's source, embedded when built.
//!
//! The site is untrusted: every answer bounded (`max_page`, `max_index`,
//! `max_pages`), malformed `pages.json` an error result, never a crash.
//! Only pages `pages.json` lists are fetched, and only under the site's
//! URL: a tool's argument never names a URL. What was read is kept for
//! `ttl_ms`, then read again.

const std = @import("std");
const Io = std.Io;
const mcp = @import("mcp.zig");
const fuzzy = @import("../text/fuzzy.zig");
const Net = @import("../net/Net.zig");

/// Where the docs are published.
pub const default_site = "https://zui.forinda.org";
/// The most a page's markdown may be, in bytes.
pub const max_page = 1 << 20;
/// The most `pages.json` may be, in bytes.
pub const max_index = 1 << 20;
/// The most pages `pages.json` may list; past it, `Malformed`.
pub const max_pages = 1000;
/// The most page text kept at once; a search past it reads no more
/// pages, a page read past it isn't kept.
// ponytail: one budget for the whole cache; per-page eviction if the
// site ever outgrows it.
pub const max_cached = 64 << 20;
/// How long what was read is kept before it's read again, in ms.
pub const ttl_ms = 15 * 60 * 1000;
/// The most results a search gives.
pub const max_results = 20;
/// The longest query a search takes, in bytes, and the most words.
pub const max_query = 256;
pub const max_words = 8;
/// The most page text a search scans, in bytes times the query's words;
/// past it, the rest of the pages by title alone.
pub const max_search_work = 64 << 20;

/// Why a source couldn't give a URL's bytes.
pub const GetError = error{
    OutOfMemory,
    /// 404.
    NotFound,
    /// Past the limit asked.
    TooLarge,
    /// The site couldn't be reached, or answered with an error.
    Unreachable,
};

/// An example's source, embedded when the server was built.
pub const Example = struct { name: []const u8, source: []const u8 };

/// The server's name, what it's for, and its tools.
pub const info: mcp.Info = .{
    .name = "zui-docs-mcp",
    .instructions = "The z-ui docs (zui, a desktop UI framework in Zig, and swala, the editor on it), as published. Start with search_docs or list_pages, then read_page. features says what is built, area by area; example gives a whole example app's source.",
    .tools = &.{
        .{ .name = "list_pages", .description = "Every docs page: its path (for read_page), title, group and a line on what it covers.", .schema = "{\"type\":\"object\",\"properties\":{}}" },
        .{ .name = "read_page", .description = "A docs page's text, as markdown.", .schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\",\"description\":\"the page's path, as list_pages gives it: /guide/getting-started\"}},\"required\":[\"path\"]}" },
        .{ .name = "search_docs", .description = "Docs pages for a query, best first: each page's path, title and the lines that matched.", .schema = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\",\"description\":\"at most this many pages; 5 by default, 20 at most\"}},\"required\":[\"query\"]}" },
        .{ .name = "features", .description = "What zui has built, from the Features page: each row's area, feature, status and what it covers.", .schema = "{\"type\":\"object\",\"properties\":{\"area\":{\"type\":\"string\",\"description\":\"only this area (Platform, Rendering, Fonts and text, Input, UI core, Widgets, Accessibility, App plumbing, Tooling, Packaging, swala); all by default\"}}}" },
        .{ .name = "example", .description = "An example app's whole source, from the zui release this server was built from.", .schema = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\",\"description\":\"hello, form, signup, todo or widgets\"}},\"required\":[\"name\"]}" },
    },
};

/// Handles one MCP message for `docs` (`mcp.serveStdio`'s handler).
pub fn handle(arena: std.mem.Allocator, line: []const u8, docs: anytype) error{OutOfMemory}!?[]const u8 {
    return mcp.handleWith(arena, line, info, docs);
}

/// A page as `pages.json` lists it.
pub const Page = struct {
    path: []const u8,
    title: []const u8,
    description: []const u8 = "",
    group: ?[]const u8 = null,
    markdown: []const u8,
};

/// The docs of `site` (no trailing slash), read through `source`:
/// `source.get(gpa, url, limit) GetError![]u8` (owned by `gpa`) and
/// `source.nowMs() i64`.
pub fn Docs(comptime Source: type) type {
    return struct {
        const D = @This();

        gpa: std.mem.Allocator,
        source: Source,
        site: []const u8,
        examples: []const Example,
        /// What was read: pages.json's pages and the pages' text.
        cache: std.heap.ArenaAllocator,
        pages: ?[]const Page = null,
        bodies: std.StringHashMapUnmanaged([]const u8) = .empty,
        cached: usize = 0,
        /// The most page text kept (`max_cached`); a page past it is read
        /// for the call alone.
        budget: usize = max_cached,
        /// What a search may scan (`max_search_work`).
        search_work: usize = max_search_work,
        read_at: i64 = 0,
        /// Why the last call was refused (`error.Refused`).
        why: []const u8 = "",

        pub fn init(gpa: std.mem.Allocator, source: Source, site: []const u8, examples: []const Example) D {
            return .{ .gpa = gpa, .source = source, .site = site, .examples = examples, .cache = .init(gpa) };
        }

        pub fn deinit(d: *D) void {
            d.cache.deinit();
        }

        /// A tool call (`mcp.handleWith`): its result as JSON.
        pub fn callTool(d: *D, arena: std.mem.Allocator, name: []const u8, args: ?std.json.Value) error{OutOfMemory}![]const u8 {
            const result = d.run(arena, name, args) catch |err| return mcp.toolText(arena, switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unreachable => "the docs site can't be reached, or answered with an error",
                error.NotFound => "the docs site doesn't have that page",
                error.TooLarge => "the docs site's answer is too large",
                error.Malformed => "the docs site's pages.json couldn't be read",
                error.Refused => d.why,
            }, true);
            return mcp.toolText(arena, result, false);
        }

        const RunError = GetError || error{ Malformed, Refused };

        fn refuse(d: *D, why: []const u8) RunError {
            d.why = why;
            return error.Refused;
        }

        fn run(d: *D, arena: std.mem.Allocator, name: []const u8, args: ?std.json.Value) RunError![]const u8 {
            if (std.mem.eql(u8, name, "example")) {
                const want = argString(args, "name") orelse return d.refuse(try d.exampleNames(arena, "name is missing; "));
                for (d.examples) |e| if (std.mem.eql(u8, e.name, want)) return e.source;
                return d.refuse(try d.exampleNames(arena, "no such example; "));
            }
            const pages = try d.index();
            if (std.mem.eql(u8, name, "list_pages")) {
                const Listed = struct { path: []const u8, title: []const u8, group: ?[]const u8, description: []const u8 };
                const out = try arena.alloc(Listed, pages.len);
                for (pages, out) |p, *o| o.* = .{ .path = p.path, .title = p.title, .group = p.group, .description = p.description };
                return mcp.stringify(arena, out);
            }
            if (std.mem.eql(u8, name, "read_page")) {
                const path = argString(args, "path") orelse return d.refuse("path is missing");
                const page = find(pages, path) orelse return d.refuse("no such page; list_pages lists them");
                return d.body(arena, page);
            }
            if (std.mem.eql(u8, name, "search_docs")) {
                const query = std.mem.trim(u8, argString(args, "query") orelse "", " \t\r\n");
                if (query.len == 0) return d.refuse("query is missing");
                if (query.len > max_query) return d.refuse("query is too long");
                var words: std.ArrayList([]const u8) = .empty;
                var it = std.mem.tokenizeAny(u8, query, " \t\r\n");
                while (it.next()) |word| {
                    if (words.items.len == max_words) return d.refuse("query has too many words");
                    try words.append(arena, word);
                }
                const limit: usize = if (argInt(args, "limit")) |n| @intCast(std.math.clamp(n, 1, max_results)) else 5;
                return d.search(arena, pages, query, words.items, limit);
            }
            if (std.mem.eql(u8, name, "features")) {
                const page = find(pages, "/design/features") orelse return error.NotFound;
                return d.features(arena, try d.body(arena, page), argString(args, "area"));
            }
            unreachable; // mcp.handleWith calls only `info.tools`
        }

        fn exampleNames(d: *D, arena: std.mem.Allocator, prefix: []const u8) error{OutOfMemory}![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, prefix);
            try out.appendSlice(arena, "the examples are:");
            for (d.examples) |e| try out.print(arena, " {s}", .{e.name});
            return out.items;
        }

        /// pages.json's pages, read again once `ttl_ms` passed.
        fn index(d: *D) RunError![]const Page {
            const now = d.source.nowMs();
            if (d.pages) |p| if (now - d.read_at < ttl_ms) return p;
            _ = d.cache.reset(.free_all);
            d.pages = null;
            d.bodies = .empty;
            d.cached = 0;
            const a = d.cache.allocator();
            const url = try std.fmt.allocPrint(a, "{s}/pages.json", .{d.site});
            const bytes = try d.source.get(d.gpa, url, max_index);
            defer d.gpa.free(bytes);
            const listed = std.json.parseFromSliceLeaky([]const Page, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Malformed,
            };
            if (listed.len > max_pages) return error.Malformed;
            // Only pages whose markdown is under the site: pages.json can't
            // send a fetch elsewhere.
            var kept: std.ArrayList(Page) = .empty;
            const under = try std.fmt.allocPrint(a, "{s}/", .{d.site});
            for (listed) |p| {
                if (!std.mem.startsWith(u8, p.markdown, under)) continue;
                const rest = p.markdown[under.len..];
                if (std.mem.indexOf(u8, rest, "..") != null or std.mem.indexOfAny(u8, rest, "?#\\ ") != null) continue;
                if (!std.mem.startsWith(u8, p.path, "/")) continue;
                try kept.append(a, p);
            }
            d.pages = kept.items;
            d.read_at = now;
            return kept.items;
        }

        /// A page's markdown, read once while the cache holds; past its
        /// budget, read into `arena` for this call alone.
        fn body(d: *D, arena: std.mem.Allocator, page: Page) RunError![]const u8 {
            if (d.bodies.get(page.path)) |b| return b;
            const bytes = try d.source.get(d.gpa, page.markdown, max_page);
            defer d.gpa.free(bytes);
            // Tool text is a JSON string: a page that isn't UTF-8 isn't one.
            if (!std.unicode.utf8ValidateSlice(bytes)) return d.refuse("the docs site's page isn't UTF-8 text");
            if (bytes.len > d.budget -| d.cached) return arena.dupe(u8, bytes);
            const a = d.cache.allocator();
            const kept = try a.dupe(u8, bytes);
            try d.bodies.put(a, page.path, kept);
            d.cached += kept.len;
            return kept;
        }

        fn search(d: *D, arena: std.mem.Allocator, pages: []const Page, query: []const u8, words: []const []const u8, limit: usize) RunError![]const u8 {
            const Hit = struct { path: []const u8, title: []const u8, score: f32, lines: []const []const u8 };
            var hits: std.ArrayList(Hit) = .empty;
            // The site unreachable (down, slow, timing out): the rest by
            // title alone, so a search waits on one failed read, not one
            // per page. A page gone (404) doesn't stop it.
            var reachable = true;
            // A page past the cache's budget read once: no more (each
            // would stay in the call's memory).
            var room = true;
            // Each word scans the text once: within the budget.
            var work = d.search_work;
            for (pages) |p| {
                var score: f32 = 0;
                if (fuzzy.score(query, p.title)) |s| score += 10 + @max(s, 0);
                // ponytail: past `max_cached` a search reads no more pages
                // (the site is ~40 of them); evict by use if it grows.
                const whole: []const u8 = if (work == 0) "" else if (d.bodies.get(p.path)) |b| b else if (reachable and room and d.cached < d.budget) read: {
                    const t = d.body(arena, p) catch |err| break :read err;
                    if (d.bodies.get(p.path) == null) room = false;
                    break :read t;
                } catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NotFound, error.TooLarge, error.Malformed, error.Refused => "", // searched by title alone
                    else => blk: {
                        reachable = false;
                        break :blk "";
                    },
                } else "";
                const text = if (whole.len *| words.len <= work) whole else "";
                work -= text.len * words.len;
                var lines: std.ArrayList([]const u8) = .empty;
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |line| {
                    var found: usize = 0;
                    for (words) |word| found += count(line, word);
                    if (found == 0) continue;
                    score += @floatFromInt(found);
                    if (lines.items.len < 3) try lines.append(arena, cut(std.mem.trim(u8, line, " \t\r"), 200));
                }
                if (score > 0) try hits.append(arena, .{ .path = p.path, .title = p.title, .score = score, .lines = lines.items });
            }
            std.mem.sort(Hit, hits.items, {}, struct {
                fn lt(_: void, a: Hit, b: Hit) bool {
                    return a.score > b.score;
                }
            }.lt);
            return mcp.stringify(arena, hits.items[0..@min(limit, hits.items.len)]);
        }

        fn features(d: *D, arena: std.mem.Allocator, md: []const u8, area: ?[]const u8) RunError![]const u8 {
            const Row = struct { area: []const u8, feature: []const u8, status: []const u8, what: []const u8 };
            var rows: std.ArrayList(Row) = .empty;
            var heading: []const u8 = "";
            var it = std.mem.splitScalar(u8, md, '\n');
            while (it.next()) |raw| {
                const line = std.mem.trimEnd(u8, raw, " \r");
                if (std.mem.startsWith(u8, line, "## ")) {
                    heading = line[3..];
                    continue;
                }
                if (heading.len == 0 or !std.mem.startsWith(u8, line, "|")) continue;
                if (area) |want| if (std.ascii.findIgnoreCase(heading, want) == null) continue;
                var cells: [4][]const u8 = undefined;
                if (try splitRow(arena, line, &cells) != 4) continue;
                if (std.mem.eql(u8, cells[0], "Feature") or std.mem.startsWith(u8, cells[0], "---")) continue;
                try rows.append(arena, .{ .area = heading, .feature = cells[0], .status = try stripTags(arena, cells[1]), .what = cells[2] });
            }
            if (rows.items.len == 0) return d.refuse("no such area on the Features page");
            return mcp.stringify(arena, rows.items);
        }
    };
}

/// The page `path` names, written as list_pages gives it or loosely
/// (no leading slash, a trailing slash, `.md`).
fn find(pages: []const Page, path: []const u8) ?Page {
    var p = std.mem.trim(u8, path, " ");
    if (std.mem.endsWith(u8, p, ".md")) p = p[0 .. p.len - 3];
    if (std.mem.endsWith(u8, p, "/index")) p = p[0 .. p.len - "index".len];
    p = std.mem.trim(u8, p, "/");
    for (pages) |page| if (std.mem.eql(u8, std.mem.trim(u8, page.path, "/"), p)) return page;
    return null;
}

fn argString(args: ?std.json.Value, key: []const u8) ?[]const u8 {
    const a = args orelse return null;
    if (a != .object) return null;
    const v = a.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn argInt(args: ?std.json.Value, key: []const u8) ?i64 {
    const a = args orelse return null;
    if (a != .object) return null;
    const v = a.object.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

/// How often `word` is in `line`, case aside (ASCII).
fn count(line: []const u8, word: []const u8) usize {
    if (word.len == 0) return 0;
    var n: usize = 0;
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(line, at, word)) |i| {
        n += 1;
        at = i + word.len;
    }
    return n;
}

/// `s` cut to at most `max` bytes, at a UTF-8 boundary.
fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

/// A markdown table row's cells, trimmed, `\|` as `|`; returns how many
/// there are (only the first `cells.len` kept).
fn splitRow(arena: std.mem.Allocator, line: []const u8, cells: [][]const u8) error{OutOfMemory}!usize {
    var n: usize = 0;
    var cell: std.ArrayList(u8) = .empty;
    var i: usize = 1; // past the leading |
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len and line[i + 1] == '|') {
            try cell.append(arena, '|');
            i += 1;
        } else if (line[i] == '|') {
            if (n < cells.len) cells[n] = std.mem.trim(u8, cell.items, " ");
            n += 1;
            cell = .empty;
        } else try cell.append(arena, line[i]);
    }
    return n;
}

/// `s` without its HTML tags.
fn stripTags(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var in_tag = false;
    for (s) |c| switch (c) {
        '<' => in_tag = true,
        '>' => in_tag = false,
        else => if (!in_tag) try out.append(arena, c),
    };
    return std.mem.trim(u8, out.items, " ");
}

/// The docs read over HTTP(S) through `Net`, a page at a time, the caller
/// waiting (an MCP server answers one call at a time).
pub const Http = struct {
    net: *Net,
    io: Io,

    /// No redirect is followed: one could lead anywhere, the machine's
    /// own services too, and its body be served as the site's.
    pub fn get(h: *Http, gpa: std.mem.Allocator, url: []const u8, limit: usize) GetError![]u8 {
        const id = h.net.fetch(.{ .url = url, .limits = .{ .body_bytes = limit, .redirects = 0 }, .timeouts = .{ .total_ms = 60_000 } }, h.nowMs()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unreachable,
        };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        while (true) {
            _ = h.net.poll(h.nowMs());
            for (try h.net.take(arena.allocator())) |answer| if (answer.id == id) {
                const r = answer.result catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.TooLarge => error.TooLarge,
                    else => error.Unreachable,
                };
                if (r.status == 404) return error.NotFound;
                if (!r.ok()) return error.Unreachable;
                return gpa.dupe(u8, r.body);
            };
            h.io.sleep(.fromMilliseconds(2), .awake) catch return error.Unreachable;
        }
    }

    pub fn nowMs(h: *const Http) i64 {
        return Io.Clock.awake.now(h.io).toMilliseconds();
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// A site in memory: URLs to bytes or an error; counts what was asked.
const File = struct { url: []const u8, body: GetError![]const u8 };

const Fake = struct {
    files: []const File,
    now: i64 = 0,
    gets: usize = 0,

    pub fn get(f: *Fake, gpa: std.mem.Allocator, url: []const u8, limit: usize) GetError![]u8 {
        f.gets += 1;
        for (f.files) |file| if (std.mem.eql(u8, file.url, url)) {
            const body = try file.body;
            if (body.len > limit) return error.TooLarge;
            return gpa.dupe(u8, body);
        };
        return error.NotFound;
    }

    pub fn nowMs(f: *const Fake) i64 {
        return f.now;
    }
};

const test_site = "https://docs.test/z";
const index_json =
    \\[{"path":"/","title":"z-ui","description":"Home.","group":null,"markdown":"https://docs.test/z/index.md"},
    \\ {"path":"/guide/getting-started","title":"Getting started","description":"Build it.","group":"Start","markdown":"https://docs.test/z/guide/getting-started.md"},
    \\ {"path":"/design/features","title":"Features","description":"What is built.","group":"Plan","markdown":"https://docs.test/z/design/features.md"},
    \\ {"path":"/evil","title":"Evil","description":"x","group":null,"markdown":"https://evil.test/steal.md"}]
;
const features_md =
    \\# Features
    \\
    \\Intro.
    \\
    \\| Milestone | Closed | Open |
    \\|---|---|---|
    \\| v1 | 3 | 4 |
    \\
    \\## Platform
    \\
    \\| Feature | Status | What | Links |
    \\|---|---|---|---|
    \\| Wayland | <span class="status done">Done</span> | Windows on Wayland. | [#1](x) |
    \\| Touch | <span class="status not-planned">Not planned yet</span> | Fingers. | |
    \\
    \\## Widgets
    \\
    \\| Feature | Status | What | Links |
    \\|---|---|---|---|
    \\| Buttons | <span class="status done">Done</span> | Click them \| or not. | |
    \\
;
const files = [_]File{
    .{ .url = test_site ++ "/pages.json", .body = index_json },
    .{ .url = test_site ++ "/index.md", .body = "# z-ui\n\nHome.\n\nA lean desktop UI framework.\n" },
    .{ .url = test_site ++ "/guide/getting-started.md", .body = "# Getting started\n\nBuild it.\n\nRun zig build hello.\nThe window shows a button.\nA button counts clicks.\n" },
    .{ .url = test_site ++ "/design/features.md", .body = features_md },
    .{ .url = "https://evil.test/steal.md", .body = "secret" },
};
const test_examples = [_]Example{.{ .name = "hello", .source = "const zui = @import(\"zui\");\n" }};

/// Calls `name` with `args` (JSON) and returns the result's text and
/// whether it's an error.
fn call(d: anytype, arena: std.mem.Allocator, name: []const u8, args: []const u8) !struct { text: []const u8, err: bool } {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    const json = try d.callTool(arena, name, v);
    const r = try std.json.parseFromSliceLeaky(struct { content: []const struct { type: []const u8, text: []const u8 }, isError: bool }, arena, json, .{});
    return .{ .text = r.content[0].text, .err = r.isError };
}

test "list_pages lists pages.json's pages, leaving out one whose markdown isn't under the site" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    const r = try call(&d, arena.allocator(), "list_pages", "{}");
    try testing.expect(!r.err);
    const got = try std.json.parseFromSliceLeaky([]const struct { path: []const u8, title: []const u8, group: ?[]const u8, description: []const u8 }, arena.allocator(), r.text, .{});
    try testing.expectEqual(3, got.len);
    try testing.expectEqualStrings("/guide/getting-started", got[1].path);
    try testing.expectEqualStrings("Start", got[1].group.?);
    try testing.expectEqualStrings("Build it.", got[1].description);
    try testing.expectEqual(null, got[0].group);
}

test "read_page reads a listed page's markdown, its path as given or loosely written; others are refused unread" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    for ([_][]const u8{ "/guide/getting-started", "guide/getting-started", "/guide/getting-started/", "/guide/getting-started.md" }) |path| {
        const r = try call(&d, arena.allocator(), "read_page", try std.fmt.allocPrint(arena.allocator(), "{{\"path\":\"{s}\"}}", .{path}));
        try testing.expect(!r.err);
        try testing.expect(std.mem.startsWith(u8, r.text, "# Getting started\n"));
    }
    try testing.expect(!(try call(&d, arena.allocator(), "read_page", "{\"path\":\"/\"}")).err);
    // Not listed, listed with a markdown URL elsewhere, no path: refused, nothing fetched.
    const gets = fake.gets;
    for ([_][]const u8{ "{\"path\":\"/secret\"}", "{\"path\":\"/evil\"}", "{\"path\":\"https://evil.test/steal.md\"}", "{}", "{\"path\":3}" }) |args| {
        const r = try call(&d, arena.allocator(), "read_page", args);
        try testing.expect(r.err);
    }
    try testing.expectEqual(gets, fake.gets);
}

test "what was read is kept for a quarter of an hour, then read again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    _ = try call(&d, arena.allocator(), "read_page", "{\"path\":\"/\"}");
    try testing.expectEqual(2, fake.gets); // pages.json, the page
    fake.now = ttl_ms - 1;
    _ = try call(&d, arena.allocator(), "read_page", "{\"path\":\"/\"}");
    _ = try call(&d, arena.allocator(), "list_pages", "{}");
    try testing.expectEqual(2, fake.gets);
    fake.now = ttl_ms;
    _ = try call(&d, arena.allocator(), "read_page", "{\"path\":\"/\"}");
    try testing.expectEqual(4, fake.gets);
}

test "a search's query is bounded, and its scan of page text within a work budget: past it, titles alone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    const long = try arena.allocator().alloc(u8, max_query + 1);
    @memset(long, 'a');
    try testing.expect((try call(&d, arena.allocator(), "search_docs", try std.fmt.allocPrint(arena.allocator(), "{{\"query\":\"{s}\"}}", .{long}))).err);
    try testing.expect((try call(&d, arena.allocator(), "search_docs", "{\"query\":\"a b c d e f g h i\"}")).err);
    // No work left: nothing is read, only titles match.
    d.search_work = 0;
    const Hit = struct { path: []const u8, lines: []const []const u8 };
    const got = try std.json.parseFromSliceLeaky([]const Hit, arena.allocator(), (try call(&d, arena.allocator(), "search_docs", "{\"query\":\"button\"}")).text, .{ .ignore_unknown_fields = true });
    for (got) |h| try testing.expectEqual(0, h.lines.len);
}

test "a page past the cache's budget is read for its call alone, not kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    d.budget = 1;
    const first = try call(&d, arena.allocator(), "read_page", "{\"path\":\"/\"}");
    const again = try call(&d, arena.allocator(), "read_page", "{\"path\":\"/\"}");
    try testing.expectEqualStrings(first.text, again.text);
    try testing.expectEqual(3, fake.gets); // pages.json, the page twice
    try testing.expectEqual(0, d.cached);
}

test "search_docs ranks pages by title and the query's words, with the lines matched" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    const Hit = struct { path: []const u8, title: []const u8, lines: []const []const u8 };
    const r = try call(&d, arena.allocator(), "search_docs", "{\"query\":\"button\"}");
    try testing.expect(!r.err);
    const got = try std.json.parseFromSliceLeaky([]const Hit, arena.allocator(), r.text, .{ .ignore_unknown_fields = true });
    try testing.expect(got.len >= 2);
    try testing.expectEqualStrings("/guide/getting-started", got[0].path); // twice, against once
    try testing.expectEqualStrings("The window shows a button.", got[0].lines[0]);
    try testing.expectEqual(2, got[0].lines.len);
    // A title match ranks first; limit cuts.
    const t = try std.json.parseFromSliceLeaky([]const Hit, arena.allocator(), (try call(&d, arena.allocator(), "search_docs", "{\"query\":\"features\",\"limit\":1}")).text, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(1, t.len);
    try testing.expectEqualStrings("/design/features", t[0].path);
    // Nothing found: an empty list; no query: an error.
    try testing.expectEqualStrings("[]", (try call(&d, arena.allocator(), "search_docs", "{\"query\":\"qqqzzz\"}")).text);
    try testing.expect((try call(&d, arena.allocator(), "search_docs", "{}")).err);
    try testing.expect((try call(&d, arena.allocator(), "search_docs", "{\"query\":\"  \"}")).err);
}

test "features gives the Features page's rows by area, the status as words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    const Row = struct { area: []const u8, feature: []const u8, status: []const u8, what: []const u8 };
    const all = try std.json.parseFromSliceLeaky([]const Row, arena.allocator(), (try call(&d, arena.allocator(), "features", "{}")).text, .{});
    try testing.expectEqual(3, all.len);
    try testing.expectEqualStrings("Platform", all[0].area);
    try testing.expectEqualStrings("Wayland", all[0].feature);
    try testing.expectEqualStrings("Done", all[0].status);
    try testing.expectEqualStrings("Not planned yet", all[1].status);
    try testing.expectEqualStrings("Click them | or not.", all[2].what);
    const w = try std.json.parseFromSliceLeaky([]const Row, arena.allocator(), (try call(&d, arena.allocator(), "features", "{\"area\":\"widgets\"}")).text, .{});
    try testing.expectEqual(1, w.len);
    try testing.expect((try call(&d, arena.allocator(), "features", "{\"area\":\"nowhere\"}")).err);
}

test "example gives an embedded example's source; an unknown one names those there are" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    try testing.expectEqualStrings(test_examples[0].source, (try call(&d, arena.allocator(), "example", "{\"name\":\"hello\"}")).text);
    const r = try call(&d, arena.allocator(), "example", "{\"name\":\"../../etc/passwd\"}");
    try testing.expect(r.err);
    try testing.expect(std.mem.indexOf(u8, r.text, "hello") != null);
    try testing.expectEqual(0, fake.gets);
}

test "a site down, a page too large, malformed pages.json, or too many pages: error results" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Case = struct { files: []const File, tool: []const u8, args: []const u8 };
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena.allocator(), "[");
    for (0..max_pages + 1) |i| try many.print(arena.allocator(), "{s}{{\"path\":\"/p{d}\",\"title\":\"t\",\"markdown\":\"" ++ test_site ++ "/p{d}.md\"}}", .{ if (i > 0) "," else "", i, i });
    try many.appendSlice(arena.allocator(), "]");
    const big = try arena.allocator().alloc(u8, max_page + 1);
    @memset(big, 'a');
    const cases = [_]Case{
        .{ .files = &.{.{ .url = test_site ++ "/pages.json", .body = error.Unreachable }}, .tool = "list_pages", .args = "{}" },
        .{ .files = &.{.{ .url = test_site ++ "/pages.json", .body = "{\"not\":\"a list\"}" }}, .tool = "list_pages", .args = "{}" },
        .{ .files = &.{.{ .url = test_site ++ "/pages.json", .body = "[{\"path\":" }}, .tool = "list_pages", .args = "{}" },
        .{ .files = &.{.{ .url = test_site ++ "/pages.json", .body = many.items }}, .tool = "list_pages", .args = "{}" },
        .{ .files = &.{ .{ .url = test_site ++ "/pages.json", .body = index_json }, .{ .url = test_site ++ "/index.md", .body = big } }, .tool = "read_page", .args = "{\"path\":\"/\"}" },
        .{ .files = &.{.{ .url = test_site ++ "/pages.json", .body = index_json }}, .tool = "read_page", .args = "{\"path\":\"/\"}" }, // listed, not there
        .{ .files = &.{.{ .url = test_site ++ "/pages.json", .body = index_json }}, .tool = "features", .args = "{}" },
    };
    for (cases) |c| {
        var fake: Fake = .{ .files = c.files };
        var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
        defer d.deinit();
        const r = try call(&d, arena.allocator(), c.tool, c.args);
        try testing.expect(r.err);
    }
}

test "a search reads the pages it can, past one that's gone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var some = files;
    some[1].body = error.NotFound;
    var fake: Fake = .{ .files = &some };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    const r = try call(&d, arena.allocator(), "search_docs", "{\"query\":\"button\"}");
    try testing.expect(!r.err);
    try testing.expect(std.mem.indexOf(u8, r.text, "/guide/getting-started") != null);
}

test "a page that isn't UTF-8 is an error to read and left out of a search, which goes on" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var some = files;
    some[1].body = "# z-ui\n\xff\xfe button\n";
    var fake: Fake = .{ .files = &some };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    // Said of the page, not of pages.json, which read.
    const bad = try call(&d, arena.allocator(), "read_page", "{\"path\":\"/\"}");
    try testing.expect(bad.err);
    try testing.expect(std.mem.indexOf(u8, bad.text, "pages.json") == null);
    try testing.expect(std.mem.indexOf(u8, bad.text, "UTF-8") != null);
    const r = try call(&d, arena.allocator(), "search_docs", "{\"query\":\"button\"}");
    try testing.expect(!r.err);
    try testing.expect(std.mem.indexOf(u8, r.text, "/guide/getting-started") != null);
}

test "a search reads no more pages once one didn't fit the cache's budget" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    d.budget = 1;
    _ = try call(&d, arena.allocator(), "search_docs", "{\"query\":\"button\"}");
    try testing.expectEqual(2, fake.gets); // pages.json, one page
}

test "a search stops reading pages once the site is unreachable, so one slow site holds up one read, not all" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var some = files;
    some[1].body = error.Unreachable;
    var fake: Fake = .{ .files = &some };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    const r = try call(&d, arena.allocator(), "search_docs", "{\"query\":\"getting\"}");
    try testing.expect(!r.err);
    try testing.expectEqual(2, fake.gets); // pages.json, the first page
    // By title alone.
    try testing.expect(std.mem.indexOf(u8, r.text, "/guide/getting-started") != null);
}

test "out of memory anywhere in a call fails it cleanly" {
    const run = struct {
        fn f(gpa: std.mem.Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var fake: Fake = .{ .files = &files };
            var d = Docs(*Fake).init(gpa, &fake, test_site, &test_examples);
            defer d.deinit();
            const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"query\":\"button\"}", .{});
            _ = try d.callTool(arena.allocator(), "search_docs", v);
            _ = try d.callTool(arena.allocator(), "features", null);
        }
    }.f;
    // Each allocation failed in turn: an OOM error, or (an arena grown in
    // place, so fewer allocations: checkAllAllocationFailures calls that
    // nondeterministic) a clean result; never another error, never a leak.
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = i });
        if (run(fa.allocator())) |_| {
            if (!fa.has_induced_failure) break;
            return error.SwallowedOutOfMemoryError;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(i > 5);
}

test "MCP: initialize names zui-docs-mcp, tools/list gives the five tools, tools/call runs one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: Fake = .{ .files = &files };
    var d = Docs(*Fake).init(testing.allocator, &fake, test_site, &test_examples);
    defer d.deinit();
    const init_reply = (try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}", &d)).?;
    try testing.expect(std.mem.indexOf(u8, init_reply, "\"name\":\"zui-docs-mcp\"") != null);
    try testing.expect(std.mem.indexOf(u8, init_reply, "\"protocolVersion\":\"2025-06-18\"") != null);
    try testing.expectEqual(null, try handle(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", &d));
    const list = try std.json.parseFromSliceLeaky(struct { result: struct { tools: []const struct { name: []const u8 } } }, a, (try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}", &d)).?, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(5, list.result.tools.len);
    const got = (try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"tools/call\",\"params\":{\"name\":\"example\",\"arguments\":{\"name\":\"hello\"}}}", &d)).?;
    try testing.expect(std.mem.startsWith(u8, got, "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"content\":[{\"type\":\"text\""));
    try testing.expect(std.mem.indexOf(u8, (try handle(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"screenshot\"}}", &d)).?, "unknown tool") != null);
}

test "over HTTP: a page's body, a 404 not found, one past its limit too large, a site down unreachable" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const io = testing.io;
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = io;
    var h: Http = .{ .net = &net, .io = io };
    var server: TestServer = try .start(io);
    var buf: [64]u8 = undefined;
    const Case = struct { answer: []const u8, limit: usize, want: GetError![]const u8 };
    const cases = [_]Case{
        .{ .answer = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", .limit = 16, .want = "hello" },
        .{ .answer = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n", .limit = 16, .want = error.NotFound },
        .{ .answer = "HTTP/1.1 500 Oops\r\nContent-Length: 0\r\n\r\n", .limit = 16, .want = error.Unreachable },
        .{ .answer = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", .limit = 4, .want = error.TooLarge },
    };
    for (cases) |c| {
        var got = try io.concurrent(Http.get, .{ &h, testing.allocator, server.url(&buf, "/p.md"), c.limit });
        const conn = try server.accept();
        _ = try conn.readRequest();
        try conn.send(c.answer);
        TestServer.done(conn);
        if (got.await(io)) |body| {
            defer testing.allocator.free(body);
            try testing.expectEqualStrings(try c.want, body);
        } else |err| try testing.expectError(err, c.want);
    }
    const url = server.url(&buf, "/p.md");
    server.stop(); // nobody listens there now
    try testing.expectError(error.Unreachable, h.get(testing.allocator, url, 16));
}

test "over HTTP: a redirect isn't followed, not even to the site, so no page comes from elsewhere" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const TestServer = @import("../net/test_server.zig");
    const io = testing.io;
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = io;
    var h: Http = .{ .net = &net, .io = io };
    var site: TestServer = try .start(io);
    defer site.stop();
    var private: TestServer = try .start(io);
    defer private.stop();
    const serve = struct {
        fn f(s: *TestServer) !void {
            const conn = try s.accept();
            _ = try conn.readRequest();
            try conn.send("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecret");
            TestServer.done(conn);
        }
    }.f;
    var served = try io.concurrent(serve, .{&private});
    var buf: [64]u8 = undefined;
    var to_buf: [64]u8 = undefined;
    var got = try io.concurrent(Http.get, .{ &h, testing.allocator, site.url(&buf, "/p.md"), 16 });
    const conn = try site.accept();
    _ = try conn.readRequest();
    var answer: [256]u8 = undefined;
    try conn.send(try std.fmt.bufPrint(&answer, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{private.url(&to_buf, "/private")}));
    TestServer.done(conn);
    const result = got.await(io);
    defer if (result) |body| testing.allocator.free(body) else |_| {};
    // The private server still waits: release it.
    if (result) |_| {} else |_| testing.allocator.free(try h.get(testing.allocator, private.url(&to_buf, "/private"), 16));
    try served.await(io);
    try testing.expectError(error.Unreachable, result);
}

test "live: the published docs list their pages and read one (ZUI_DOCS_LIVE=1)" {
    if (testing.environ.getPosix("ZUI_DOCS_LIVE") == null) return error.SkipZigTest;
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = testing.io;
    var h: Http = .{ .net = &net, .io = testing.io };
    var d = Docs(*Http).init(testing.allocator, &h, default_site, &.{});
    defer d.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pages = try call(&d, arena.allocator(), "list_pages", "{}");
    try testing.expect(!pages.err);
    const page = try call(&d, arena.allocator(), "read_page", "{\"path\":\"/guide/getting-started\"}");
    try testing.expect(!page.err);
    try testing.expect(std.mem.startsWith(u8, page.text, "# Getting started\n"));
    std.debug.print("\ndocs live: {d} bytes of pages, getting started {d} bytes\n", .{ pages.text.len, page.text.len });
}
