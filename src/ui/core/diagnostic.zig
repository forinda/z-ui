// SPDX-License-Identifier: MIT

//! `zui.Diagnostic` (#1140): one record for everything zui tells an app
//! author is wrong, the same for people and tools: a stable code
//! (`ZUI-1003`), a level and impact, what happened, where (a node's
//! name, a window, a source place), why it matters (the rule, a WCAG
//! criterion), the fix, and a page on the website about it
//! (`help`). Rendered as a log line (`format`), JSON (`writeJson`, the
//! debug server's and zui-mcp's) and SARIF 2.1.0 (`writeSarif`, for code
//! scanning). Codes never change meaning; new ones are added.
//!
//! The accessibility audit's findings (`audit.Finding.diagnostic`) and
//! the Debug checks (`Frame.devWarn`) are diagnostics; `Ui` keeps the
//! last `Recent.max` it raised (`Ui.diagnostics`), the debug server's
//! `diagnostics` method serves them.
//!
//! Compile-time messages follow the same shape in words: what, where,
//! why, the declaration to add.

const std = @import("std");

pub const Level = enum { err, warning, note };

/// How much it gets in a user's way (axe's impact levels).
pub const Impact = enum { minor, moderate, serious, critical };

/// Every code zui raises, by number: 1xxx accessibility, 2xxx styles
/// and themes, 3xxx development checks, 4xxx performance (#1145).
pub const Code = enum(u16) {
    /// An interactive node with no name (audit `name`).
    unnamed = 1001,
    /// A target under 24 × 24 px (audit `target_size`).
    small_target = 1002,
    /// Text under its contrast minimum (audit `contrast`).
    low_contrast = 1003,
    /// Tab order against the reading order (audit `focus_order`).
    focus_order = 1004,
    /// A Tab stop hidden or covered (audit `hidden_focus`).
    hidden_focus = 1005,
    /// A relation naming no node (audit `relation`).
    broken_relation = 1006,
    /// A heading with no words (audit `heading`).
    empty_heading = 1007,
    /// A style named that the app's set lacks (`Frame.style`).
    unknown_style = 2001,
    /// A theme's or style's colors under a contrast minimum.
    theme_contrast = 2002,
    /// A path's segments on the stack (`Frame.draw`).
    stack_borrow = 3001,
    /// Two nodes of one id.
    duplicate_id = 3002,
    /// A builder widget laid out with no room.
    no_room = 3003,
    /// Frames past their budget (`perf_audit`).
    slow_frame = 4001,
    /// Frames built for nothing new.
    idle_rebuild = 4002,
    /// Text shaped again nearly every frame.
    reshaped_text = 4003,
    /// An image shrunk again nearly every frame.
    reshrunk_image = 4004,
    /// A filter or backdrop rendering on one thread, slowly.
    one_thread = 4005,
    _,

    /// What it's about, the rule broken, and the fix in general; its
    /// level, impact and WCAG criterion.
    pub const Info = struct {
        summary: []const u8,
        why: []const u8,
        fix: []const u8,
        level: Level = .warning,
        impact: Impact = .moderate,
        criterion: []const u8 = "",
    };

    pub fn info(c: Code) Info {
        return switch (c) {
            .unnamed => .{ .summary = "An interactive widget has no name", .why = "A screen reader says only its role (\"button\"): nobody can tell what it does.", .fix = "Give it a label, or `labelled_by` a node that names it.", .level = .err, .impact = .critical, .criterion = "4.1.2" },
            .small_target => .{ .summary = "A target is smaller than 24 × 24 px", .why = "Small targets are missed by anyone with a tremor, a touchpad or a touchscreen.", .fix = "Make it at least 24 × 24 logical px (`common.min_target`), or leave room around it.", .impact = .serious, .criterion = "2.5.8" },
            .low_contrast => .{ .summary = "Text is under its contrast minimum", .why = "Low-contrast text is hard or impossible to read in sunlight, on dim screens, or with low vision.", .fix = "Use the theme's text roles (`text`, `text_muted`) on its surfaces, or raise the color's contrast to 4.5:1 (3:1 for large text).", .level = .err, .impact = .serious, .criterion = "1.4.3" },
            .focus_order => .{ .summary = "Tab goes against the reading order", .why = "A keyboard user jumps back and forth and loses their place.", .fix = "Build widgets in the order they're read, top to bottom, start to end.", .criterion = "2.4.3" },
            .hidden_focus => .{ .summary = "A Tab stop is hidden or covered", .why = "The keyboard's focus lands where nobody can see it.", .fix = "Don't leave out-of-view widgets as Tab stops; scroll the focused one into view, or make what covers it a modal.", .impact = .serious, .criterion = "2.4.11" },
            .broken_relation => .{ .summary = "A relation names no node", .why = "A screen reader follows `labelled_by`, `described_by` or `controls` to nothing.", .fix = "Name a node built in the same frame (its id), or drop the relation.", .criterion = "4.1.2" },
            .empty_heading => .{ .summary = "A heading has no words", .why = "Screen reader users move by headings; an empty one is a dead end.", .fix = "Give the heading text, or make it a plain label.", .criterion = "2.4.6" },
            .unknown_style => .{ .summary = "No style of that name", .why = "The widget draws unstyled, with nothing said where.", .fix = "Add the style to the styles file, or correct the name.", .impact = .minor },
            .theme_contrast => .{ .summary = "A theme's colors fall under a contrast minimum", .why = "Every widget drawn with those roles is hard to read.", .fix = "Raise the pair's contrast, or list it in the theme's `exempt` when it's meant.", .impact = .serious, .criterion = "1.4.3" },
            .stack_borrow => .{ .summary = "A draw command borrows the stack", .why = "The draw list is read when the frame is rendered, after the function that drew it returned: it reads garbage.", .fix = "Copy what it borrows into the frame's arena: `f.arena.dupe(...)`.", .level = .err, .impact = .critical },
            .duplicate_id => .{ .summary = "Two widgets share one id", .why = "They share their state and focus, and screen readers see one object twice.", .fix = "Give each a key of its own (`.key = i`, the builder's `.set(.key, i)`).", .level = .err, .impact = .serious },
            .no_room => .{ .summary = "A widget is laid out with no room", .why = "It's drawn nowhere and takes no click, with nothing said why.", .fix = "Give it a size (`.width = .grow`, `.fixed(n)`), or its row room to share.", .impact = .serious },
            .slow_frame => .{ .summary = "Frames take longer than their budget", .why = "The app stutters: input answers late, motion jumps.", .fix = "Look at the slow phase: build (fewer widgets: virtual lists, `beginRetained`), layout, render (smaller damage, fewer filters), present. `zui profile` shows where.", .impact = .serious },
            .idle_rebuild => .{ .summary = "Frames are built for nothing new", .why = "The whole UI is built, laid out and diffed again with no change: power and battery spent for nothing.", .fix = "Ask for frames only when something moves: `redrawIn` while animating, `zui.State` for values other threads set; look at what wakes the loop.", .impact = .moderate },
            .reshaped_text => .{ .summary = "Text is shaped again nearly every frame", .why = "Shaping is the build's costliest text step; it's cached only while text stays the same.", .fix = "Keep text that changes (a clock, a counter) short and apart from the rest; don't format fresh text for unchanging labels.", .impact = .moderate },
            .reshrunk_image => .{ .summary = "An image is shrunk again nearly every frame", .why = "A picture drawn past 2x smaller is averaged once and kept, unless its pixels or size change each frame.", .fix = "Draw it at a steady size, or keep a thumbnail (`media.thumbnail`) at the size shown.", .impact = .moderate },
            .one_thread => .{ .summary = "A filter or backdrop renders the frame on one thread", .why = "Blurs and backdrops read around themselves, so the frame isn't split across cores.", .fix = "Keep filtered and frosted areas small, or off screens that animate.", .impact = .minor, .level = .note },
            _ => .{ .summary = "Unknown", .why = "", .fix = "" },
        };
    }

    /// `ZUI-1001`.
    pub fn format(c: Code, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("ZUI-{d}", .{@backingInt(c)});
    }
};

/// The website's page about each code.
pub const help_base = "https://zui.forinda.org/errors/";

/// Where it is: any of these, as known.
pub const Where = struct {
    /// The node's name (a button's label), or a path of them.
    node: []const u8 = "",
    window: u32 = 0,
    bounds: ?struct { x: f32, y: f32, w: f32, h: f32 } = null,
    /// A source place (file:line), for Debug checks raised by code.
    source: []const u8 = "",
};

pub const Diagnostic = struct {
    code: Code,
    /// What happened here, in words ("24 × 16 px, under 24 × 24"); the
    /// code's summary when empty.
    message: []const u8 = "",
    where: Where = .{},

    pub fn info(d: Diagnostic) Code.Info {
        return d.code.info();
    }

    /// One line: `ZUI-1002 warning: ... at "Save": ... Fix: ... (help)`.
    pub fn format(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const i = d.info();
        try w.print("{f} {s}: {s}", .{ d.code, levelName(i.level), i.summary });
        if (d.message.len > 0) try w.print(" ({s})", .{d.message});
        if (d.where.node.len > 0) try w.print(" at \"{s}\"", .{d.where.node});
        if (d.where.source.len > 0) try w.print(" at {s}", .{d.where.source});
        try w.print(". {s} Fix: {s}", .{ i.why, i.fix });
        if (i.criterion.len > 0) try w.print(" (WCAG {s})", .{i.criterion});
        try w.print(" {s}{f}", .{ help_base, d.code });
    }

    /// As one JSON object.
    pub fn writeJson(d: Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const i = d.info();
        var buf: [16]u8 = undefined;
        const code = std.fmt.bufPrint(&buf, "{f}", .{d.code}) catch unreachable;
        var help: [64]u8 = undefined;
        const url = std.fmt.bufPrint(&help, "{s}{s}", .{ help_base, code }) catch unreachable;
        try std.json.Stringify.value(.{
            .code = code,
            .level = levelName(i.level),
            .impact = @tagName(i.impact),
            .summary = i.summary,
            .message = d.message,
            .node = d.where.node,
            .window = d.where.window,
            .source = d.where.source,
            .why = i.why,
            .fix = i.fix,
            .criterion = i.criterion,
            .help = url,
        }, .{}, w);
    }
};

fn levelName(l: Level) []const u8 {
    return switch (l) {
        .err => "error",
        .warning => "warning",
        .note => "note",
    };
}

/// SARIF 2.1.0: a log with one run of zui's rules and `ds` as results,
/// for code scanning (GitHub's, an IDE's).
pub fn writeSarif(w: *std.Io.Writer, ds: []const Diagnostic) std.Io.Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w };
    try s.beginObject();
    try s.objectField("$schema");
    try s.write("https://json.schemastore.org/sarif-2.1.0.json");
    try s.objectField("version");
    try s.write("2.1.0");
    try s.objectField("runs");
    try s.beginArray();
    try s.beginObject();
    try s.objectField("tool");
    try s.beginObject();
    try s.objectField("driver");
    try s.beginObject();
    try s.objectField("name");
    try s.write("zui");
    try s.objectField("informationUri");
    try s.write("https://zui.forinda.org/");
    try s.objectField("rules");
    try s.beginArray();
    inline for (@typeInfo(Code).@"enum".field_names) |n| {
        const c = @field(Code, n);
        const i = c.info();
        var buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&buf, "{f}", .{c}) catch unreachable;
        try s.beginObject();
        try s.objectField("id");
        try s.write(id);
        try s.objectField("name");
        try s.write(n);
        try s.objectField("shortDescription");
        try s.write(.{ .text = i.summary });
        try s.objectField("fullDescription");
        try s.write(.{ .text = i.why });
        try s.objectField("help");
        try s.write(.{ .text = i.fix });
        var hb: [64]u8 = undefined;
        try s.objectField("helpUri");
        try s.write(std.fmt.bufPrint(&hb, "{s}{s}", .{ help_base, id }) catch unreachable);
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
    try s.objectField("results");
    try s.beginArray();
    for (ds) |d| {
        const i = d.info();
        var buf: [16]u8 = undefined;
        try s.beginObject();
        try s.objectField("ruleId");
        try s.write(std.fmt.bufPrint(&buf, "{f}", .{d.code}) catch unreachable);
        try s.objectField("level");
        try s.write(levelName(i.level));
        try s.objectField("message");
        try s.write(.{ .text = if (d.message.len > 0) d.message else i.summary });
        if (d.where.node.len > 0 or d.where.source.len > 0) {
            try s.objectField("locations");
            try s.beginArray();
            try s.beginObject();
            if (d.where.source.len > 0) {
                // `file:line`: the file the artifact, the line its region.
                var file = d.where.source;
                var line: ?u32 = null;
                if (std.mem.lastIndexOfScalar(u8, file, ':')) |colon| if (std.fmt.parseInt(u32, file[colon + 1 ..], 10)) |n| {
                    if (n > 0 and colon > 0) {
                        line = n;
                        file = file[0..colon];
                    }
                } else |_| {};
                try s.objectField("physicalLocation");
                if (line) |n|
                    try s.write(.{ .artifactLocation = .{ .uri = file }, .region = .{ .startLine = n } })
                else
                    try s.write(.{ .artifactLocation = .{ .uri = file } });
            }
            if (d.where.node.len > 0) {
                try s.objectField("logicalLocations");
                try s.write(.{.{ .name = d.where.node, .kind = "element" }});
            }
            try s.endObject();
            try s.endArray();
        }
        try s.endObject();
    }
    try s.endArray();
    try s.endObject();
    try s.endArray();
    try s.endObject();
}

/// The last diagnostics raised, their text copied (`Ui.diagnostics`).
pub const Recent = struct {
    pub const max = 64;
    pub const max_text = 256;
    items: [max]Stored = undefined,
    len: usize = 0,
    /// Raised in all, some let go.
    total: u64 = 0,

    pub const Stored = struct {
        code: Code,
        window: u32,
        message_buf: [max_text]u8 = undefined,
        message_len: u16 = 0,
        node_buf: [max_text]u8 = undefined,
        node_len: u16 = 0,

        pub fn diagnostic(s: *const Stored) Diagnostic {
            return .{ .code = s.code, .message = s.message_buf[0..s.message_len], .where = .{ .node = s.node_buf[0..s.node_len], .window = s.window } };
        }
    };

    /// Keeps `d` (its text cut at `max_text` on a character), the oldest
    /// let go for room.
    pub fn add(r: *Recent, d: Diagnostic) void {
        if (r.len == max) {
            std.mem.copyForwards(Stored, r.items[0 .. max - 1], r.items[1..max]);
            r.len -= 1;
        }
        var st: Stored = .{ .code = d.code, .window = d.where.window };
        st.message_len = @intCast(copyCut(&st.message_buf, d.message));
        st.node_len = @intCast(copyCut(&st.node_buf, d.where.node));
        r.items[r.len] = st;
        r.len += 1;
        r.total += 1;
    }

    pub fn slice(r: *const Recent) []const Stored {
        return r.items[0..r.len];
    }
};

fn copyCut(out: []u8, text: []const u8) usize {
    var n = @min(text.len, out.len);
    while (n > 0 and n < text.len and text[n] & 0xC0 == 0x80) n -= 1;
    @memcpy(out[0..n], text[0..n]);
    return n;
}

const testing = std.testing;

test "#1140: a diagnostic as a line, JSON and SARIF; codes stable, each with a page" {
    const d: Diagnostic = .{ .code = .small_target, .message = "16 × 16 px", .where = .{ .node = "Close" } };
    var buf: [1024]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{f}", .{d});
    try testing.expect(std.mem.startsWith(u8, line, "ZUI-1002 warning: A target is smaller than 24 × 24 px (16 × 16 px) at \"Close\"."));
    try testing.expect(std.mem.endsWith(u8, line, "(WCAG 2.5.8) https://zui.forinda.org/errors/ZUI-1002"));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try d.writeJson(&out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("ZUI-1002", parsed.value.object.get("code").?.string);
    try testing.expectEqualStrings("serious", parsed.value.object.get("impact").?.string);
    var sarif: std.Io.Writer.Allocating = .init(testing.allocator);
    defer sarif.deinit();
    try writeSarif(&sarif.writer, &.{d});
    const sp = try std.json.parseFromSlice(std.json.Value, testing.allocator, sarif.written(), .{});
    defer sp.deinit();
    try testing.expectEqualStrings("2.1.0", sp.value.object.get("version").?.string);
    // The numbers are part of the API: moving one is a breaking change.
    try testing.expectEqual(1001, @backingInt(Code.unnamed));
    try testing.expectEqual(3003, @backingInt(Code.no_room));
    inline for (@typeInfo(Code).@"enum".field_names) |n| try testing.expect(@field(Code, n).info().fix.len > 0);
}

test "#1140: the recent diagnostics kept, the oldest let go, text cut on a character" {
    var r: Recent = .{};
    for (0..Recent.max + 3) |i| r.add(.{ .code = .duplicate_id, .message = if (i == 0) "first" else "later" });
    try testing.expectEqual(Recent.max, r.len);
    try testing.expectEqual(Recent.max + 3, r.total);
    try testing.expectEqualStrings("later", r.slice()[0].diagnostic().message);
    var long: [Recent.max_text + 5]u8 = @splat('a');
    long[Recent.max_text - 1] = 0xC3;
    long[Recent.max_text] = 0xA9;
    r.add(.{ .code = .no_room, .message = &long });
    try testing.expectEqual(Recent.max_text - 1, r.slice()[r.len - 1].message_len);
}
