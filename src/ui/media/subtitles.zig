// SPDX-License-Identifier: MIT

//! #995: subtitles and captions (`zui.media.subtitles`): WebVTT files (W3C WebVTT, its parser algorithm §6.1–§6.4:
//! the signature, blocks, cue timings and settings, regions, cue text's tags and character references), SubRip
//! (`.srt`, as players read it), and Matroska's text tracks (S_TEXT/UTF8, S_TEXT/WEBVTT, D_WEBVTT/SUBTITLES: each
//! packet a cue). A `Track` holds the cues as the file lists them; `active` gives those showing at a time in the text
//! track cue order (start, then later end first, then the file's order); `runs` turns a cue's text into styled runs.
//!
//! Untrusted input: the text decoded as UTF-8 (bad bytes U+FFFD), NUL U+FFFD, CR and CRLF LF; at most
//! `Limits.max_cues` cues (past them `TooLarge`), a cue's text cut at `max_text` bytes on a character, `max_regions`
//! regions, tags nested `max_depth` deep (deeper ones read as text's), times past what an i64 of ns holds a timing
//! that fails. Cues out of order or overlapping are kept as they are (the parser doesn't sort; `active` orders them).
//!
//! ponytail: STYLE blocks (CSS) and cue classes read past, not applied; a cue's timestamp tags (karaoke) dropped;
//! the character references are HTML's common ones and numeric ones, not its whole named table; SRT's `<font>` and
//! `{\...}` tags dropped.
//!
//! Spec: https://www.w3.org/TR/webvtt1/

const std = @import("std");

/// The parsers' errors: not a subtitle file, past the limits, out of memory.
pub const Error = error{ Malformed, TooLarge, OutOfMemory };

/// What a track may hold before it is cut or refused.
pub const Limits = struct {
    /// A file's bytes, or the text a track's packets give together (`fromPackets`).
    max_bytes: usize = 8 << 20,
    max_cues: usize = 1 << 16,
    /// A cue's text, bytes.
    max_text: usize = 1 << 14,
    max_regions: usize = 64,
    /// Tags open at once in a cue's text.
    max_depth: usize = 32,
};

/// A cue's writing direction (WebVTT's `vertical`).
pub const Direction = enum { horizontal, rl, lr };
/// Which part of a cue's box its line setting places.
pub const LineAlign = enum { start, center, end };
/// Which part of a cue's box its position places.
pub const PositionAlign = enum { auto, line_left, center, line_right };
/// A cue's lines' alignment in its box.
pub const TextAlign = enum { start, center, end, left, right };

/// A cue: its times, text (tags kept) and settings.
pub const Cue = struct {
    id: []const u8 = "",
    start_ns: i64,
    end_ns: i64,
    /// Its text as written (WebVTT cue text; `runs` reads it).
    text: []const u8 = "",
    direction: Direction = .horizontal,
    /// Null: auto (stacked from the bottom). With `snap`, a line number (negative from the bottom); else a
    /// percentage of the video's height.
    line: ?f64 = null,
    snap: bool = true,
    line_align: LineAlign = .start,
    /// Null: auto (by the text's alignment). A percentage of the video's width.
    position: ?f64 = null,
    position_align: PositionAlign = .auto,
    /// A percentage of the video's width.
    size: f64 = 100,
    text_align: TextAlign = .center,
    /// An index into `Track.regions`.
    region: ?usize = null,

    /// Its position as rendering computes it (§3.3): the given one, else by its alignment.
    pub fn computedPosition(c: Cue) f64 {
        if (c.position) |p| return p;
        return switch (c.text_align) {
            .left => 0,
            .right => 100,
            else => 50,
        };
    }

    /// Its position alignment as rendering computes it (§3.3), for left-to-right text.
    pub fn computedPositionAlign(c: Cue) PositionAlign {
        if (c.position_align != .auto) return c.position_align;
        return switch (c.text_align) {
            .left, .start => .line_left,
            .right, .end => .line_right,
            .center => .center,
        };
    }
};

/// A WebVTT region: its id, size and anchors.
pub const Region = struct {
    id: []const u8 = "",
    width: f64 = 100,
    lines: u32 = 3,
    anchor: [2]f64 = .{ 0, 100 },
    viewport_anchor: [2]f64 = .{ 0, 100 },
    scroll_up: bool = false,
};

/// A track's cues in file order and its regions, in its arena.
pub const Track = struct {
    arena: std.heap.ArenaAllocator,
    cues: []Cue,
    regions: []Region,

    /// Frees the arena.
    pub fn deinit(t: *Track) void {
        t.arena.deinit();
    }

    /// The cues showing at `t_ns` (start ≤ t < end), as indexes into `cues`, in the text track cue order (start,
    /// then the later end first, then the file's order), as many as `out` holds.
    pub fn active(t: *const Track, t_ns: i64, out: []usize) []usize {
        // Review of #1083: the first `out.len` of the whole order, each showing cue put in its place (dropped past
        // the end), so fewer slots get the start of what more would.
        var n: usize = 0;
        for (t.cues, 0..) |c, i| {
            if (!(c.start_ns <= t_ns and t_ns < c.end_ns) or out.len == 0) continue;
            var at = n;
            while (at > 0 and before(t.cues, i, out[at - 1])) at -= 1;
            if (at == out.len) continue;
            const last = @min(n, out.len - 1);
            var k = last;
            while (k > at) : (k -= 1) out[k] = out[k - 1];
            out[at] = i;
            n = @min(n + 1, out.len);
        }
        return out[0..n];
    }

    /// The first time after `t_ns` a cue starts or ends: when what `active` gives may change; null none.
    /// ponytail: a walk of every cue each call, an index by start when tracks grow past thousands.
    pub fn nextChange(t: *const Track, t_ns: i64) ?i64 {
        var best: ?i64 = null;
        for (t.cues) |c| for ([2]i64{ c.start_ns, c.end_ns }) |x| {
            if (x > t_ns and (best == null or x < best.?)) best = x;
        };
        return best;
    }

    /// The text track cue order: start, then the later end first, then the file's order.
    fn before(cues: []const Cue, a: usize, b: usize) bool {
        if (cues[a].start_ns != cues[b].start_ns) return cues[a].start_ns < cues[b].start_ns;
        if (cues[a].end_ns != cues[b].end_ns) return cues[a].end_ns > cues[b].end_ns;
        return a < b;
    }
};

/// What `sniff` found.
pub const Format = enum { webvtt, srt };

/// What `bytes` are: WebVTT by its signature (past a BOM), SubRip by a timing line in its first block.
pub fn sniff(bytes: []const u8) ?Format {
    const b = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes;
    if (std.mem.startsWith(u8, b, "WEBVTT") and (b.len == 6 or b[6] == ' ' or b[6] == '\t' or b[6] == '\n' or b[6] == '\r')) return .webvtt;
    // Lines end as `clean` ends them: LF, CR LF or CR alone (review of #1083).
    var lines = std.mem.tokenizeAny(u8, b[0..@min(b.len, 512)], "\r\n");
    var k: usize = 0;
    while (lines.next()) |line| : (k += 1) {
        if (k > 3) break;
        if (srtTimes(line) != null) return .srt;
    }
    return null;
}

/// Reads a file in either format.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!Track {
    return switch (sniff(bytes) orelse return error.Malformed) {
        .webvtt => parseVtt(gpa, bytes, limits),
        .srt => parseSrt(gpa, bytes, limits),
    };
}

/// The text decoded and cleaned as the parser's preprocessing says: a BOM dropped, bad UTF-8 and NUL U+FFFD,
/// CRLF and CR LF.
fn clean(a: std.mem.Allocator, bytes: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, bytes.len);
    var i: usize = if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) 3 else 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c == '\r') {
            try out.append(a, '\n');
            i += if (i + 1 < bytes.len and bytes[i + 1] == '\n') 2 else 1;
            continue;
        }
        if (c == 0) {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        }
        if (c < 0x80) {
            try out.append(a, c);
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
        if (len == 0 or i + len > bytes.len or !std.unicode.utf8ValidateSlice(bytes[i..][0..len])) {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        }
        try out.appendSlice(a, bytes[i..][0..len]);
        i += len;
    }
    return out.items;
}

/// `s` cut to at most `max` bytes on a character's start.
/// `cut`, and a reference or tag `max` would split ("&am", "<b") left out whole (review of #1083: the limit holds
/// the text as stored, after escaping and cleaning).
fn cutText(s: []const u8, max: usize) []const u8 {
    return cropText(s, max, false);
}

/// `cutText` of text that may itself have been cut before (`cropped`): its end checked even when it fits.
fn cropText(s: []const u8, max: usize, cropped: bool) []const u8 {
    const c = cut(s, max);
    if (c.len == s.len and !cropped) return c;
    const tail = c[c.len -| 8..];
    if (std.mem.lastIndexOfAny(u8, tail, "&<")) |k| {
        const rest = tail[k..];
        if (std.mem.indexOfAny(u8, rest, ";>") == null) return c[0 .. c.len - rest.len];
    }
    return c;
}

fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

fn isWhite(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0C or c == '\r';
}

const Parser = struct {
    a: std.mem.Allocator,
    s: []const u8,
    at: usize = 0,
    limits: Limits,
    seen_cue: bool = false,
    cues: std.ArrayList(Cue) = .empty,
    regions: std.ArrayList(Region) = .empty,

    const Block = union(enum) { none, cue: Cue, region: Region };

    fn skipLines(p: *Parser) void {
        while (p.at < p.s.len and p.s[p.at] == '\n') p.at += 1;
    }

    /// Collect a WebVTT block (§6.1).
    fn block(p: *Parser, in_header: bool) Error!Block {
        var line_count: usize = 0;
        var prev = p.at;
        var buf: std.ArrayList(u8) = .empty;
        var seen_arrow = false;
        var cue: ?Cue = null;
        var region: ?Region = null;
        var style = false;
        while (true) {
            const start = p.at;
            while (p.at < p.s.len and p.s[p.at] != '\n') p.at += 1;
            const line = p.s[start..p.at];
            line_count += 1;
            const eof = p.at >= p.s.len;
            if (!eof) p.at += 1;
            if (std.mem.indexOf(u8, line, "-->") != null) {
                if (!in_header and (line_count == 1 or (line_count == 2 and !seen_arrow))) {
                    seen_arrow = true;
                    prev = p.at;
                    var c: Cue = .{ .id = try p.a.dupe(u8, buf.items), .start_ns = 0, .end_ns = 0 };
                    if (p.timings(line, &c)) {
                        cue = c;
                        buf.clearRetainingCapacity();
                        p.seen_cue = true;
                    } else cue = null;
                } else {
                    p.at = prev;
                    break;
                }
            } else if (line.len == 0) {
                break;
            } else {
                if (!in_header and line_count == 2 and !p.seen_cue) {
                    if (keyword(buf.items, "STYLE")) {
                        style = true;
                        buf.clearRetainingCapacity();
                    } else if (keyword(buf.items, "REGION")) {
                        region = .{};
                        buf.clearRetainingCapacity();
                    }
                }
                if (buf.items.len > 0) try buf.append(p.a, '\n');
                // A cue's text held to its bound as it's gathered.
                if (buf.items.len < p.limits.max_text + 4) try buf.appendSlice(p.a, line[0..@min(line.len, p.limits.max_text + 4)]);
                prev = p.at;
            }
            if (eof) break;
        }
        if (cue) |c0| {
            var c = c0;
            c.text = cut(buf.items, p.limits.max_text);
            return .{ .cue = c };
        }
        if (style) return .none; // ponytail: CSS not applied
        if (region) |r0| {
            if (p.regions.items.len >= p.limits.max_regions) return .none; // past the bound: not read
            var r = r0;
            try p.regionSettings(buf.items, &r);
            return .{ .region = r };
        }
        return .none;
    }

    fn keyword(buf: []const u8, word: []const u8) bool {
        if (!std.mem.startsWith(u8, buf, word)) return false;
        for (buf[word.len..]) |c| if (!isWhite(c)) return false;
        return true;
    }

    /// Collect WebVTT cue timings and settings (§6.3); false when they don't read.
    fn timings(p: *Parser, line: []const u8, c: *Cue) bool {
        var i: usize = 0;
        while (i < line.len and isWhite(line[i])) i += 1;
        c.start_ns = timestamp(line, &i) orelse return false;
        while (i < line.len and isWhite(line[i])) i += 1;
        if (!std.mem.startsWith(u8, line[i..], "-->")) return false;
        i += 3;
        while (i < line.len and isWhite(line[i])) i += 1;
        c.end_ns = timestamp(line, &i) orelse return false;
        p.settings(line[i..], c);
        return true;
    }

    fn settings(p: *Parser, text: []const u8, c: *Cue) void {
        var it = std.mem.tokenizeAny(u8, text, " \t\n\x0C\r");
        while (it.next()) |tok| {
            const colon = std.mem.indexOfScalar(u8, tok, ':') orelse continue;
            if (colon == 0 or colon == tok.len - 1) continue;
            const name = tok[0..colon];
            const value = tok[colon + 1 ..];
            if (std.mem.eql(u8, name, "region")) {
                c.region = null;
                var k = p.regions.items.len;
                while (k > 0) {
                    k -= 1;
                    if (std.mem.eql(u8, p.regions.items[k].id, value)) {
                        c.region = k;
                        break;
                    }
                }
            } else if (std.mem.eql(u8, name, "vertical")) {
                if (std.mem.eql(u8, value, "rl")) c.direction = .rl else if (std.mem.eql(u8, value, "lr")) c.direction = .lr;
                if (c.direction != .horizontal) c.region = null;
            } else if (std.mem.eql(u8, name, "line")) {
                const comma = std.mem.indexOfScalar(u8, value, ',');
                const pos = value[0 .. comma orelse value.len];
                var line_align = c.line_align; // review of #1083: kept unless this one says
                if (comma) |k| line_align = std.meta.stringToEnum(LineAlign, value[k + 1 ..]) orelse continue;
                if (std.mem.indexOfAny(u8, pos, "0123456789") == null) continue;
                var n: f64 = undefined;
                const percent = std.mem.endsWith(u8, pos, "%");
                if (percent) {
                    n = percentage(pos) orelse continue;
                } else n = lineNumber(pos) orelse continue;
                c.line = n;
                c.snap = !percent;
                c.line_align = line_align;
                c.region = null;
            } else if (std.mem.eql(u8, name, "position")) {
                const comma = std.mem.indexOfScalar(u8, value, ',');
                const n = percentage(value[0 .. comma orelse value.len]) orelse continue;
                var al = c.position_align;
                if (comma) |k| {
                    const v = value[k + 1 ..];
                    al = if (std.mem.eql(u8, v, "line-left")) .line_left else if (std.mem.eql(u8, v, "center")) .center else if (std.mem.eql(u8, v, "line-right")) .line_right else continue;
                }
                c.position = n;
                c.position_align = al;
            } else if (std.mem.eql(u8, name, "size")) {
                c.size = percentage(value) orelse continue;
                if (c.size != 100) c.region = null;
            } else if (std.mem.eql(u8, name, "align")) {
                if (std.meta.stringToEnum(TextAlign, value)) |a| c.text_align = a;
            }
        }
    }

    /// Collect WebVTT region settings (§6.2). Its body's lines split like its words.
    fn regionSettings(p: *Parser, text: []const u8, r: *Region) Error!void {
        var it = std.mem.tokenizeAny(u8, text, " \t\n\x0C\r");
        while (it.next()) |tok| {
            const colon = std.mem.indexOfScalar(u8, tok, ':') orelse continue;
            if (colon == 0 or colon == tok.len - 1) continue;
            const name = tok[0..colon];
            const value = tok[colon + 1 ..];
            if (std.mem.eql(u8, name, "id")) {
                r.id = try p.a.dupe(u8, cut(value, 256));
            } else if (std.mem.eql(u8, name, "width")) {
                if (percentage(value)) |w| r.width = w;
            } else if (std.mem.eql(u8, name, "lines")) {
                const all_digits = for (value) |ch| {
                    if (!std.ascii.isDigit(ch)) break false;
                } else true;
                if (all_digits) r.lines = std.fmt.parseInt(u32, value, 10) catch std.math.maxInt(u32);
            } else if (std.mem.eql(u8, name, "regionanchor") or std.mem.eql(u8, name, "viewportanchor")) {
                const comma = std.mem.indexOfScalar(u8, value, ',') orelse continue;
                const x = percentage(value[0..comma]) orelse continue;
                const y = percentage(value[comma + 1 ..]) orelse continue;
                if (name[0] == 'r') r.anchor = .{ x, y } else r.viewport_anchor = .{ x, y };
            } else if (std.mem.eql(u8, name, "scroll")) {
                if (std.mem.eql(u8, value, "up")) r.scroll_up = true;
            }
        }
    }
};

/// A WebVTT percentage (digits, optionally `.` and digits, then `%`) from 0 to 100.
fn percentage(s: []const u8) ?f64 {
    if (s.len < 2 or s[s.len - 1] != '%') return null;
    const n = s[0 .. s.len - 1];
    const dot = std.mem.indexOfScalar(u8, n, '.');
    const int = n[0 .. dot orelse n.len];
    if (int.len == 0) return null;
    for (int) |c| if (!std.ascii.isDigit(c)) return null;
    if (dot) |k| {
        const frac = n[k + 1 ..];
        if (frac.len == 0) return null;
        for (frac) |c| if (!std.ascii.isDigit(c)) return null;
    }
    const v = std.fmt.parseFloat(f64, n) catch return null;
    return if (v >= 0 and v <= 100) v else null;
}

/// A `line` setting's number: a `-` only first, at most one `.` with digits on both sides.
fn lineNumber(s: []const u8) ?f64 {
    var dots: usize = 0;
    for (s, 0..) |c, i| {
        if (c == '-') {
            if (i != 0) return null;
        } else if (c == '.') {
            dots += 1;
            if (dots > 1 or i == 0 or i == s.len - 1 or !std.ascii.isDigit(s[i - 1]) or !std.ascii.isDigit(s[i + 1])) return null;
        } else if (!std.ascii.isDigit(c)) return null;
    }
    const v = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

/// Hours at most: what an i64 of nanoseconds holds, with room.
const max_hours = 2_000_000;

/// Collect a WebVTT timestamp (§6.3) at `i.*`, moving past it; ns.
fn timestamp(s: []const u8, i: *usize) ?i64 {
    var k = i.*;
    const d1 = digits(s, &k) orelse return null;
    // The spec's "or more than 59" as minutes fails their check below the same way.
    const hours_first = d1.len != 2;
    if (k >= s.len or s[k] != ':') return null;
    k += 1;
    const d2 = digits(s, &k) orelse return null;
    if (d2.len != 2) return null;
    var h: u64 = 0;
    var m: u64 = 0;
    var sec: u64 = 0;
    if (hours_first or (k < s.len and s[k] == ':')) {
        if (k >= s.len or s[k] != ':') return null;
        k += 1;
        const d3 = digits(s, &k) orelse return null;
        if (d3.len != 2) return null;
        h = d1.value;
        m = d2.value;
        sec = d3.value;
    } else {
        m = d1.value;
        sec = d2.value;
    }
    if (k >= s.len or s[k] != '.') return null;
    k += 1;
    const ms = digits(s, &k) orelse return null;
    if (ms.len != 3 or m > 59 or sec > 59 or h > max_hours) return null;
    i.* = k;
    return @intCast(((h * 3600 + m * 60 + sec) * 1000 + ms.value) * std.time.ns_per_ms);
}

/// A run of ASCII digits: its value (saturating) and length.
fn digits(s: []const u8, k: *usize) ?struct { value: u64, len: usize } {
    const start = k.*;
    var v: u64 = 0;
    while (k.* < s.len and std.ascii.isDigit(s[k.*])) : (k.* += 1) v = v *| 10 +| (s[k.*] - '0');
    if (k.* == start) return null;
    return .{ .value = v, .len = k.* - start };
}

/// Reads a WebVTT file (§6.1).
pub fn parseVtt(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!Track {
    if (bytes.len > limits.max_bytes) return error.TooLarge;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const s = try clean(a, bytes);
    if (!std.mem.startsWith(u8, s, "WEBVTT")) return error.Malformed;
    if (s.len > 6 and s[6] != ' ' and s[6] != '\t' and s[6] != '\n') return error.Malformed;
    var p: Parser = .{ .a = a, .s = s, .at = 6, .limits = limits };
    while (p.at < s.len and s[p.at] != '\n') p.at += 1;
    if (p.at < s.len) {
        p.at += 1;
        if (p.at < s.len and s[p.at] != '\n') _ = try p.block(true);
        p.skipLines();
        while (p.at < s.len) {
            switch (try p.block(false)) {
                .none => {},
                .cue => |c| {
                    if (p.cues.items.len >= limits.max_cues) return error.TooLarge;
                    try p.cues.append(a, c);
                },
                .region => |r| try p.regions.append(a, r),
            }
            p.skipLines();
        }
    }
    return .{ .arena = arena, .cues = p.cues.items, .regions = p.regions.items };
}

/// A SubRip timing line's start and end, ns: `H:MM:SS,mmm --> H:MM:SS,mmm` (`.` too, the milliseconds 1 to 3
/// digits, as players take them), anything after it (positions) passed over.
fn srtTimes(line: []const u8) ?[2]i64 {
    const arrow = std.mem.indexOf(u8, line, "-->") orelse return null;
    const a = srtTime(std.mem.trim(u8, line[0..arrow], " \t")) orelse return null;
    var rest = std.mem.trimStart(u8, line[arrow + 3 ..], " \t");
    if (std.mem.indexOfAny(u8, rest, " \t")) |k| rest = rest[0..k];
    const b = srtTime(rest) orelse return null;
    return .{ a, b };
}

fn srtTime(s: []const u8) ?i64 {
    var k: usize = 0;
    const h = digits(s, &k) orelse return null;
    if (k >= s.len or s[k] != ':') return null;
    k += 1;
    const m = digits(s, &k) orelse return null;
    if (k >= s.len or s[k] != ':') return null;
    k += 1;
    const sec = digits(s, &k) orelse return null;
    if (k >= s.len or (s[k] != ',' and s[k] != '.')) return null;
    k += 1;
    const ms = digits(s, &k) orelse return null;
    if (k != s.len or ms.len > 3 or m.value > 59 or sec.value > 59 or h.value > max_hours) return null;
    const msv = ms.value * std.math.pow(u64, 10, 3 - ms.len);
    return @intCast(((h.value * 3600 + m.value * 60 + sec.value) * 1000 + msv) * std.time.ns_per_ms);
}

/// SubRip text as WebVTT cue text: `<b>`, `<i>`, `<u>` in any case kept (lowercased), `<font ...>` and other tags
/// and `{\...}` overrides dropped, a `<` or `&` that isn't one written as a reference.
fn srtText(a: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Review of #1083: where the next `>` and `}` are, looked for again only once passed (none: `s.len`), so
    // text of many unclosed `<` stays linear.
    var gt: ?usize = null;
    var brace: ?usize = null;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '{' and i + 1 < s.len and s[i + 1] == '\\') {
            if (brace == null or brace.? < i) brace = std.mem.indexOfScalarPos(u8, s, i, '}') orelse s.len;
            if (brace.? < s.len) {
                i = brace.? + 1;
                continue;
            }
        }
        if (c == '<') {
            if (gt == null or gt.? < i) gt = std.mem.indexOfScalarPos(u8, s, i, '>') orelse s.len;
            if (if (gt.? < s.len) gt.? else null) |e| {
                const inner = s[i + 1 .. e];
                const close = inner.len > 0 and inner[0] == '/';
                const name = if (close) inner[1..] else inner;
                if (name.len == 1 and std.mem.indexOfScalar(u8, "biuBIU", name[0]) != null) {
                    try out.append(a, '<');
                    if (close) try out.append(a, '/');
                    try out.append(a, std.ascii.toLower(name[0]));
                    try out.append(a, '>');
                    i = e + 1;
                    continue;
                }
                if (name.len > 0 and std.ascii.isAlphabetic(name[0])) { // another tag: dropped
                    i = e + 1;
                    continue;
                }
            }
            try out.appendSlice(a, "&lt;");
            i += 1;
            continue;
        }
        if (c == '&') {
            try out.appendSlice(a, "&amp;");
            i += 1;
            continue;
        }
        try out.append(a, c);
        i += 1;
    }
    return out.items;
}

/// Reads a SubRip file: blocks apart by blank lines (spaces alone count), each an optional number, a timing line,
/// then its text; a block without a timing line in its first two lines passed over.
pub fn parseSrt(gpa: std.mem.Allocator, bytes: []const u8, limits: Limits) Error!Track {
    if (bytes.len > limits.max_bytes) return error.TooLarge;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const s = try clean(a, bytes);
    var cues: std.ArrayList(Cue) = .empty;
    var lines = std.mem.splitScalar(u8, s, '\n');
    var cur: ?Cue = null;
    var text: std.ArrayList(u8) = .empty;
    var index_line: ?[]const u8 = null;
    var rejected = false;
    while (true) {
        const raw = lines.next();
        const line = raw orelse "";
        const blank = std.mem.trim(u8, line, " \t").len == 0;
        if (raw == null or blank) {
            if (cur) |c0| {
                if (cues.items.len >= limits.max_cues) return error.TooLarge;
                var c = c0;
                c.text = cutText(try srtText(a, cut(text.items, limits.max_text)), limits.max_text);
                try cues.append(a, c);
            }
            cur = null;
            index_line = null;
            rejected = false;
            text.clearRetainingCapacity();
            if (raw == null) break;
            continue;
        }
        if (rejected) continue; // review of #1083: to the next blank line
        if (cur == null) {
            if (srtTimes(line)) |tm| {
                cur = .{ .id = try a.dupe(u8, cut(index_line orelse "", 256)), .start_ns = tm[0], .end_ns = tm[1] };
            } else if (index_line == null) {
                index_line = std.mem.trim(u8, line, " \t");
            } else rejected = true; // not a cue: the rest of the block passed over
            continue;
        }
        if (text.items.len > 0) try text.append(a, '\n');
        if (text.items.len < limits.max_text + 4) try text.appendSlice(a, line[0..@min(line.len, limits.max_text + 4)]);
    }
    return .{ .arena = arena, .cues = cues.items, .regions = &.{} };
}

/// A text track's packet: when it shows and for how long (null: until the next one), and its text.
pub const Packet = struct { pts_ns: i64, duration_ns: ?i64, data: []const u8 };

/// How a Matroska text track's packets are written: S_TEXT/UTF8 is SubRip's text; D_WEBVTT/SUBTITLES (WebM's,
/// and what ffmpeg writes in either) a cue's identifier line, its settings line, then its text; S_TEXT/WEBVTT
/// (Matroska's) the cue's text alone, its identifier and settings in BlockAdditions (read past: ponytail).
pub const PacketText = enum { srt, webvtt, webvtt_text };

/// A track of cues from a Matroska text track's packets, one cue each (settings in a BlockAddition read past:
/// ponytail). One with no duration lasts until the next starts (the last, `default_last_ns`).
pub fn fromPackets(gpa: std.mem.Allocator, packets: []const Packet, kind: PacketText, limits: Limits) Error!Track {
    if (packets.len > limits.max_cues) return error.TooLarge;
    // Review of #1083: the text copied, each packet's as cropped below, held to `max_bytes` as a file's is.
    var total: usize = 0;
    for (packets) |pk| total +|= @min(pk.data.len, limits.max_text +| 1024);
    if (total > limits.max_bytes) return error.TooLarge;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const cues = try a.alloc(Cue, packets.len);
    for (packets, cues, 0..) |pk, *c, i| {
        // Review of #1083: cropped with room past `max_text`, so `cropText` sees a reference the limit splits whole.
        const room = limits.max_text +| 1024;
        const raw = try clean(a, cut(pk.data, room));
        const cropped = pk.data.len > room;
        const end = if (pk.duration_ns) |d| pk.pts_ns +| @max(d, 0) else if (i + 1 < packets.len) packets[i + 1].pts_ns else pk.pts_ns +| default_last_ns;
        c.* = .{ .start_ns = pk.pts_ns, .end_ns = end };
        switch (kind) {
            .srt => c.text = cropText(try srtText(a, raw), limits.max_text, cropped),
            .webvtt_text => c.text = cropText(raw, limits.max_text, cropped),
            .webvtt => {
                var lines = std.mem.splitScalar(u8, raw, '\n');
                const id = lines.next().?;
                const settings = lines.next() orelse "";
                c.id = id;
                c.text = cropText(lines.rest(), limits.max_text, cropped);
                var p: Parser = .{ .a = a, .s = "", .limits = limits };
                p.settings(settings, c);
            },
        }
    }
    return .{ .arena = arena, .cues = cues, .regions = &.{} };
}

/// The last cue of a text track with no durations: shown this long.
pub const default_last_ns: i64 = 5 * std.time.ns_per_s;

/// A side file's language when `name` is one for the video `video` (its file name or path): `<stem>.vtt`,
/// `<stem>.srt` (language ""), `<stem>.<lang>.vtt`, `<stem>.<lang>.srt`; the extension in any case. Null otherwise.
pub fn sideFile(video: []const u8, name: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(video);
    const stem = base[0 .. std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len];
    const file = std.fs.path.basename(name);
    if (stem.len == 0 or !std.mem.startsWith(u8, file, stem) or file.len <= stem.len or file[stem.len] != '.') return null;
    const rest = file[stem.len + 1 ..];
    const dot = std.mem.lastIndexOfScalar(u8, rest, '.');
    const ext = rest[if (dot) |k| k + 1 else 0..];
    if (!std.ascii.eqlIgnoreCase(ext, "vtt") and !std.ascii.eqlIgnoreCase(ext, "srt")) return null;
    const lang = if (dot) |k| rest[0..k] else "";
    if (lang.len > 35 or std.mem.indexOfScalar(u8, lang, '.') != null) return null;
    return lang;
}

/// A run of a cue's text, styled by the tags around it.
pub const Run = struct {
    text: []const u8,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    /// Ruby text (an `rt`): shown over its base.
    ruby_text: bool = false,
    /// The innermost voice (`<v Name>`), "" none.
    voice: []const u8 = "",
    /// The innermost language (`<lang en>`), "" none.
    lang: []const u8 = "",
};

const Kind = enum { c, i, b, u, ruby, rt, v, lang };

const Open = struct { kind: Kind, annotation: []const u8 = "" };

/// A cue's text as runs (§6.4's cue text parsing rules): tags `c`, `i`, `b`, `u`, `ruby`, `rt` (only inside a
/// `ruby`), `v`, `lang`; an end tag closes only the tag open last when it names its kind, else it's passed over;
/// unknown tags and timestamp tags dropped, their text kept; character references decoded.
pub fn runs(a: std.mem.Allocator, text: []const u8, limits: Limits) Error![]Run {
    var out: std.ArrayList(Run) = .empty;
    var stack: std.ArrayList(Open) = .empty;
    var ignored: usize = 0; // tags past `max_depth` opened and not closed
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i <= text.len) {
        if (i == text.len or (text[i] == '<' and buf.items.len > 0)) {
            if (buf.items.len > 0) {
                var r: Run = .{ .text = try a.dupe(u8, buf.items) };
                for (stack.items) |o| switch (o.kind) {
                    .b => r.bold = true,
                    .i => r.italic = true,
                    .u => r.underline = true,
                    .rt => r.ruby_text = true,
                    .v => r.voice = o.annotation,
                    .lang => r.lang = o.annotation,
                    else => {},
                };
                try out.append(a, r);
                buf.clearRetainingCapacity();
            }
            if (i == text.len) break;
            continue;
        }
        const ch = text[i];
        if (ch == '&') {
            i += 1;
            if (reference(text, &i, null)) |cp| try appendCp(a, &buf, cp) else try buf.append(a, '&');
            continue;
        }
        if (ch != '<') {
            try buf.append(a, ch);
            i += 1;
            continue;
        }
        // A tag.
        i += 1;
        if (i < text.len and text[i] == '/') {
            const end = std.mem.indexOfScalarPos(u8, text, i, '>') orelse text.len;
            const name = text[i + 1 .. end];
            i = @min(end + 1, text.len);
            // Review of #1083: a tag ignored past the depth closes before any kept one does.
            if (ignored > 0) {
                ignored -= 1;
                continue;
            }
            if (stack.items.len == 0) continue;
            const top = stack.items[stack.items.len - 1].kind;
            const k = std.meta.stringToEnum(Kind, name) orelse continue;
            if (k == top) {
                _ = stack.pop();
            } else if (k == .ruby and top == .rt and stack.items.len >= 2 and stack.items[stack.items.len - 2].kind == .ruby) {
                _ = stack.pop();
                _ = stack.pop();
            }
            continue;
        }
        if (i < text.len and std.ascii.isDigit(text[i])) { // a timestamp tag: dropped
            i = @min((std.mem.indexOfScalarPos(u8, text, i, '>') orelse text.len) + 1, text.len);
            continue;
        }
        // Its name, then classes, then an annotation.
        const name_start = i;
        while (i < text.len and !isWhite(text[i]) and text[i] != '.' and text[i] != '>') i += 1;
        const name = text[name_start..i];
        while (i < text.len and text[i] == '.') { // classes: read past (ponytail: no CSS)
            i += 1;
            while (i < text.len and !isWhite(text[i]) and text[i] != '.' and text[i] != '>') i += 1;
        }
        var ann: std.ArrayList(u8) = .empty;
        if (i < text.len and isWhite(text[i])) {
            while (i < text.len and text[i] != '>') {
                if (text[i] == '&') {
                    i += 1;
                    if (reference(text, &i, '>')) |cp| try appendCp(a, &ann, cp) else try ann.append(a, '&');
                    continue;
                }
                try ann.append(a, text[i]);
                i += 1;
            }
        }
        if (i < text.len) i += 1; // `>`
        const k = std.meta.stringToEnum(Kind, name) orelse continue;
        if (k == .rt and (stack.items.len == 0 or stack.items[stack.items.len - 1].kind != .ruby)) continue;
        if (stack.items.len >= limits.max_depth) {
            ignored += 1;
            continue;
        }
        try stack.append(a, .{ .kind = k, .annotation = if (k == .v or k == .lang) try collapse(a, ann.items) else "" });
    }
    return out.items;
}

/// Whitespace trimmed and runs of it one space.
fn collapse(a: std.mem.Allocator, s: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, " \t\n\x0C\r");
    while (it.next()) |w| {
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, w);
    }
    return out.items;
}

fn appendCp(a: std.mem.Allocator, buf: *std.ArrayList(u8), cp: u21) Error!void {
    var b: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &b) catch std.unicode.utf8Encode(0xFFFD, &b) catch unreachable;
    try buf.appendSlice(a, b[0..n]);
}

/// The named references read (ponytail: HTML's whole table is 2,231 names).
const named = [_]struct { []const u8, u21 }{
    .{ "amp", '&' },      .{ "lt", '<' },        .{ "gt", '>' },       .{ "quot", '"' },     .{ "apos", '\'' },
    .{ "nbsp", 0xA0 },    .{ "lrm", 0x200E },    .{ "rlm", 0x200F },   .{ "copy", 0xA9 },    .{ "reg", 0xAE },
    .{ "trade", 0x2122 }, .{ "hellip", 0x2026 }, .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "lsquo", 0x2018 },
    .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201C },  .{ "rdquo", 0x201D }, .{ "laquo", 0xAB },   .{ "raquo", 0xBB },
    .{ "eacute", 0xE9 },  .{ "egrave", 0xE8 },   .{ "agrave", 0xE0 },  .{ "ccedil", 0xE7 },  .{ "ouml", 0xF6 },
    .{ "uuml", 0xFC },    .{ "auml", 0xE4 },     .{ "szlig", 0xDF },   .{ "ntilde", 0xF1 },  .{ "deg", 0xB0 },
    .{ "shy", 0xAD },     .{ "zwj", 0x200D },    .{ "zwnj", 0x200C },
};

/// A character reference after `&` at `i.*` (HTML's rules as cue text reads them: `&#123;`, `&#x1F;`, a name, each
/// ending in `;`), moving past it; null leaves `i.*` (the `&` is text).
fn reference(s: []const u8, i: *usize, extra: ?u8) ?u21 {
    const k = i.*;
    if (k >= s.len or (extra != null and s[k] == extra.?)) return null;
    if (s[k] == '#') {
        var j = k + 1;
        const hex = j < s.len and (s[j] == 'x' or s[j] == 'X');
        if (hex) j += 1;
        const start = j;
        var v: u32 = 0;
        while (j < s.len and (if (hex) std.ascii.isHex(s[j]) else std.ascii.isDigit(s[j]))) : (j += 1) {
            v = v *| (if (hex) @as(u32, 16) else 10) +| (std.fmt.charToDigit(s[j], if (hex) 16 else 10) catch 0);
        }
        if (j == start) return null;
        if (j < s.len and s[j] == ';') j += 1;
        i.* = j;
        if (v == 0 or v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) return 0xFFFD;
        return @intCast(v);
    }
    // Review of #1083: looked for only as far as a name may go, so text of `&`s stays linear.
    const semi = std.mem.indexOfScalar(u8, s[k..@min(s.len, k + 9)], ';') orelse return null;
    for (named) |e| if (std.mem.eql(u8, s[k..][0..semi], e[0])) {
        i.* = k + semi + 1;
        return e[1];
    };
    return null;
}

const testing = std.testing;
const ms_ns = std.time.ns_per_ms;

/// Test-only: `s` `n` times.
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |k| @memcpy(out[k * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

test "#995: WebVTT: cues, identifiers, settings, regions, notes and styles; what the parser algorithm keeps" {
    const file =
        "\xEF\xBB\xBFWEBVTT - a title\r\nKind: captions\r\n\r\n" ++
        "REGION\nid:fred width:40% lines:3\nregionanchor:0%,100% viewportanchor:10%,90% scroll:up\n\n" ++
        "STYLE\n::cue { color: red }\n\n" ++
        "NOTE a comment\n--- no arrow here\n\n" ++
        "1\n00:01.000 --> 00:04.000 region:fred align:left\nHello <b>there</b>\n\n" ++
        "01:00:00.500-->01:00:01.000 line:-1 position:30%,line-left size:50% vertical:rl\ntwo\nlines\n\n" ++
        "00:05.000 --> 00:06.000 line:20%,end align:middle bogus line:x\nthree\n" ++
        "00:07.000 --> 00:08.000\nno blank line before\n\n" ++
        "STYLE\nafter a cue: not a style\n\n" ++
        "REGION\nid:late\n\n" ++
        "bad\n00:09.00 --> 00:10.000\ndropped\n";
    var t = try parseVtt(testing.allocator, file, .{});
    defer t.deinit();
    try testing.expectEqual(1, t.regions.len); // the one after a cue isn't one
    const r = t.regions[0];
    try testing.expectEqualStrings("fred", r.id);
    try testing.expectEqual(@as(f64, 40), r.width);
    try testing.expectEqual(@as(u32, 3), r.lines);
    try testing.expectEqual([2]f64{ 10, 90 }, r.viewport_anchor);
    try testing.expect(r.scroll_up);
    try testing.expectEqual(4, t.cues.len);
    const c0 = t.cues[0];
    try testing.expectEqualStrings("1", c0.id);
    try testing.expectEqual(1000 * ms_ns, c0.start_ns);
    try testing.expectEqual(4000 * ms_ns, c0.end_ns);
    try testing.expectEqual(@as(?usize, 0), c0.region);
    try testing.expectEqual(TextAlign.left, c0.text_align);
    try testing.expectEqualStrings("Hello <b>there</b>", c0.text);
    const c1 = t.cues[1];
    try testing.expectEqual(3600_500 * ms_ns, c1.start_ns);
    try testing.expectEqual(@as(?f64, -1), c1.line);
    try testing.expect(c1.snap);
    try testing.expectEqual(@as(?f64, 30), c1.position);
    try testing.expectEqual(PositionAlign.line_left, c1.position_align);
    try testing.expectEqual(@as(f64, 50), c1.size);
    try testing.expectEqual(Direction.rl, c1.direction);
    try testing.expectEqualStrings("two\nlines", c1.text);
    const c2 = t.cues[2];
    try testing.expectEqual(@as(?f64, 20), c2.line);
    try testing.expect(!c2.snap);
    try testing.expectEqual(LineAlign.end, c2.line_align);
    try testing.expectEqual(TextAlign.center, c2.text_align); // "middle" isn't one
    try testing.expectEqualStrings("three", c2.text);
    // A timing line on the block's third line starts a cue of its own.
    try testing.expectEqualStrings("no blank line before", t.cues[3].text);
    try testing.expectEqual(7000 * ms_ns, t.cues[3].start_ns);
}

test "#995: a region's lines only all digits; regions past the bound not read" {
    var t = try parseVtt(testing.allocator, "WEBVTT\n\nREGION\nid:a lines:3a\n\nREGION\nid:b lines:7\n\nREGION\nid:c\n\n", .{ .max_regions = 2 });
    defer t.deinit();
    try testing.expectEqual(2, t.regions.len);
    try testing.expectEqual(@as(u32, 3), t.regions[0].lines); // "3a" isn't a number: the default
    try testing.expectEqual(@as(u32, 7), t.regions[1].lines);
}

test "#995: a second timing line ends the block and starts the next; a region's scroll only \"up\"" {
    var t = try parseVtt(testing.allocator, "WEBVTT\n\nREGION\nid:a scroll:down\n\n00:00.000 --> 00:01.000\n00:02.000 --> 00:03.000\ntext\n", .{});
    defer t.deinit();
    try testing.expect(!t.regions[0].scroll_up);
    try testing.expectEqual(2, t.cues.len);
    try testing.expectEqualStrings("", t.cues[0].text);
    try testing.expectEqual(2000 * ms_ns, t.cues[1].start_ns);
    try testing.expectEqualStrings("text", t.cues[1].text);
}

test "#995: WebVTT timestamps as the spec collects them" {
    const cases = .{
        .{ "01:00.000", @as(?i64, 60_000) }, .{ "00:00:01.500", @as(?i64, 1_500) }, .{ "123:00:00.000", @as(?i64, 123 * 3600_000) },
        .{ "1:00.000", null },               .{ "00:60.000", null },                .{ "00:00.0000", null },
        .{ "00:00.00", null },               .{ "99:00.000", null },                .{ "00:00:00", null },
    };
    inline for (cases) |c| {
        var i: usize = 0;
        const got = timestamp(c[0], &i);
        if (c[1]) |want| {
            try testing.expectEqual(want * ms_ns, got.?);
            try testing.expectEqual(c[0].len, i);
        } else {
            // "00:00.0000" reads its 4 digits greedily and fails; "99:00.000" is hours with no third field.
            try testing.expectEqual(@as(?i64, null), got);
        }
    }
    // Hours past what ns hold fail.
    var i: usize = 0;
    try testing.expectEqual(@as(?i64, null), timestamp("99999999999999999999:00:00.000", &i));
}

test "#995: settings' values as the spec checks them; a region dropped by a later line, size or vertical" {
    try testing.expectEqual(@as(?f64, 12.5), percentage("12.5%"));
    try testing.expectEqual(@as(?f64, null), percentage("101%"));
    try testing.expectEqual(@as(?f64, null), percentage(".5%"));
    try testing.expectEqual(@as(?f64, null), percentage("5.%"));
    try testing.expectEqual(@as(?f64, null), percentage("-5%"));
    try testing.expectEqual(@as(?f64, -3.5), lineNumber("-3.5"));
    try testing.expectEqual(@as(?f64, null), lineNumber("3-"));
    try testing.expectEqual(@as(?f64, null), lineNumber("1.2.3"));
    try testing.expectEqual(@as(?f64, null), lineNumber(".5"));
    const file = "WEBVTT\n\nREGION\nid:r\n\n" ++
        "00:00.000 --> 00:01.000 region:r line:2\na\n\n" ++
        "00:00.000 --> 00:01.000 region:r size:50%\nb\n\n" ++
        "00:00.000 --> 00:01.000 region:r vertical:lr\nc\n\n" ++
        "00:00.000 --> 00:01.000 region:r region:nope\nd\n\n" ++
        "00:00.000 --> 00:01.000 region:r position:50%,middle line:5,bad\ne\n";
    var t = try parseVtt(testing.allocator, file, .{});
    defer t.deinit();
    for (t.cues[0..4]) |c| try testing.expectEqual(@as(?usize, null), c.region);
    try testing.expectEqual(@as(?usize, 0), t.cues[4].region);
    try testing.expectEqual(@as(?f64, null), t.cues[4].position);
    try testing.expectEqual(@as(?f64, null), t.cues[4].line);
}

test "#995: the signature: what follows WEBVTT; no cues; a header block" {
    for ([_][]const u8{ "WEBVTT", "WEBVTT\n", "WEBVTT\tx", "WEBVTT\n\n", "WEBVTT\nheader: x\n\n" }) |f| {
        var t = try parseVtt(testing.allocator, f, .{});
        t.deinit();
    }
    for ([_][]const u8{ "WEBVT", "WEBVTTX", "webvtt", "", "\xEF\xBB\xBFWEBVTTx" }) |f| {
        try testing.expectError(error.Malformed, parseVtt(testing.allocator, f, .{}));
    }
    // A line with an arrow ends the header block: it's the first cue's.
    var t = try parseVtt(testing.allocator, "WEBVTT\n00:00.000 --> 00:01.000\nfirst\n\n00:01.000 --> 00:02.000\ncue\n", .{});
    defer t.deinit();
    try testing.expectEqual(2, t.cues.len);
    try testing.expectEqualStrings("first", t.cues[0].text);
}

test "#995: cue text as runs: tags, voices, ruby, unmatched end tags, references, depth" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rs = try runs(a, "<v.loud  Esme  Weatherwax>Hi <i>a <b>b</i> c</b></v> &amp;&lt;&#x41;&#66;&bogus; <B>x</B><ruby>漢<rt>kan</rt></ruby><00:01.000>t", .{});
    const want = [_]struct { []const u8, bool, bool, []const u8 }{
        .{ "Hi ", false, false, "Esme Weatherwax" },
        .{ "a ", false, true, "Esme Weatherwax" },
        // `</i>` doesn't close a `b` open inside it: passed over; `</b>` closes the `b`.
        .{ "b", true, true, "Esme Weatherwax" },
        .{ " c", true, true, "Esme Weatherwax" },
        // `</b>` closed the `b`; `</v>` behind the open `i` is passed over: the voice goes on.
        .{ " &<AB&bogus; ", false, true, "Esme Weatherwax" },
        // `<B>` is no tag (names match exactly): its text kept.
        .{ "x", false, true, "Esme Weatherwax" },
    };
    for (want, rs[0..want.len]) |w, r| {
        try testing.expectEqualStrings(w[0], r.text);
        try testing.expectEqual(w[1], r.bold);
        try testing.expectEqual(w[2], r.italic);
        try testing.expectEqualStrings(w[3], r.voice);
    }
    try testing.expectEqualStrings("漢", rs[6].text);
    try testing.expectEqualStrings("kan", rs[7].text);
    try testing.expect(rs[7].ruby_text);
    try testing.expectEqualStrings("t", rs[8].text);
    // An `rt` outside a `ruby` is no tag; depth past the bound reads as text.
    const deep = try runs(a, "<rt>x</rt>" ++ comptime repeat("<b>", 40) ++ "y", .{ .max_depth = 4 });
    try testing.expectEqualStrings("x", deep[0].text);
    try testing.expect(!deep[0].ruby_text);
    try testing.expectEqualStrings("y", deep[1].text);
    try testing.expect(deep[1].bold);
}

test "#995: SubRip: numbers, timings with comma or dot, tags kept or dropped, a stray <, CRLF, blocks without timings" {
    const file = "1\r\n00:00:01,000 --> 00:00:02,500 X1:10 X2:20\r\n<I>Hello</I> <font color=\"red\">red</font> {\\an8}a < b & c\r\n\r\n" ++
        "nonsense\njunk\n\n" ++
        "00:00:03.5 --> 00:00:04.000\nno number\n  \n" ++
        "3\n00:00:05,000 --> 00:00:06,000\n";
    var t = try parseSrt(testing.allocator, file, .{});
    defer t.deinit();
    try testing.expectEqual(3, t.cues.len);
    try testing.expectEqualStrings("1", t.cues[0].id);
    try testing.expectEqual(1000 * ms_ns, t.cues[0].start_ns);
    try testing.expectEqual(2500 * ms_ns, t.cues[0].end_ns);
    try testing.expectEqualStrings("<i>Hello</i> red a &lt; b &amp; c", t.cues[0].text);
    try testing.expectEqual(3500 * ms_ns, t.cues[1].start_ns);
    try testing.expectEqualStrings("no number", t.cues[1].text);
    try testing.expectEqualStrings("", t.cues[2].text);
    try testing.expectEqual(Format.srt, sniff(file).?);
    try testing.expectEqual(Format.webvtt, sniff("\xEF\xBB\xBFWEBVTT\n").?);
    try testing.expectEqual(@as(?Format, null), sniff("hello"));
    // Junk after a time: not a timing line.
    try testing.expectEqual(@as(?[2]i64, null), srtTimes("00:00:01,000x --> 00:00:02,000"));
    try testing.expectEqual(@as(?[2]i64, null), srtTimes("00:00:01,000 --> 00:00:02,000x"));
}

test "#995: the cues showing at a time, in the text track cue order; out of order and overlapping kept" {
    const file = "WEBVTT\n\n" ++
        "00:02.000 --> 00:05.000\nlate\n\n" ++
        "00:01.000 --> 00:03.000\nearly short\n\n" ++
        "00:01.000 --> 00:06.000\nearly long\n\n" ++
        "00:03.000 --> 00:02.000\nends before it starts\n";
    var t = try parseVtt(testing.allocator, file, .{});
    defer t.deinit();
    var buf: [8]usize = undefined;
    const at = t.active(2500 * ms_ns, &buf);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, at);
    try testing.expectEqual(0, t.active(3000 * ms_ns, buf[0..0]).len);
    try testing.expectEqualSlices(usize, &.{ 2, 0 }, t.active(3000 * ms_ns, &buf));
    try testing.expectEqual(0, t.active(10_000 * ms_ns, &buf).len);
}

test "#995: Matroska's text packets as cues; side files' names" {
    var t = try fromPackets(testing.allocator, &.{
        .{ .pts_ns = 100 * ms_ns, .duration_ns = 400 * ms_ns, .data = "<i>Hi</i> & <b>x" },
        .{ .pts_ns = 600 * ms_ns, .duration_ns = null, .data = "next" },
        .{ .pts_ns = 900 * ms_ns, .duration_ns = null, .data = "last" },
    }, .srt, .{});
    defer t.deinit();
    try testing.expectEqual(500 * ms_ns, t.cues[0].end_ns);
    try testing.expectEqualStrings("<i>Hi</i> &amp; <b>x", t.cues[0].text);
    try testing.expectEqual(900 * ms_ns, t.cues[1].end_ns);
    try testing.expectEqual(900 * ms_ns + default_last_ns, t.cues[2].end_ns);
    var w = try fromPackets(testing.allocator, &.{.{ .pts_ns = 0, .duration_ns = 1, .data = "id1\nline:10% align:end\ntwo\nlines" }}, .webvtt, .{});
    defer w.deinit();
    try testing.expectEqualStrings("id1", w.cues[0].id);
    try testing.expectEqualStrings("two\nlines", w.cues[0].text);
    try testing.expectEqual(@as(?f64, 10), w.cues[0].line);
    try testing.expectEqual(TextAlign.end, w.cues[0].text_align);
    try testing.expectEqualStrings("", sideFile("/films/Up.mkv", "Up.srt").?);
    try testing.expectEqualStrings("en", sideFile("/films/Up.mkv", "/films/Up.en.VTT").?);
    try testing.expectEqual(@as(?[]const u8, null), sideFile("Up.mkv", "Upside.srt"));
    try testing.expectEqual(@as(?[]const u8, null), sideFile("Up.mkv", "Up.txt"));
    try testing.expectEqual(@as(?[]const u8, null), sideFile("Up.mkv", "Up.a.b.srt"));
}

test "review of #1083: SubRip with CR line endings found by sniff as parseSrt reads it" {
    var t = try parse(testing.allocator, "1\r00:00:01,000 --> 00:00:02,000\rHello\r", .{});
    defer t.deinit();
    try testing.expectEqual(1, t.cues.len);
    try testing.expectEqualStrings("Hello", t.cues[0].text);
}

test "review of #1083: a SubRip block with no timing in its first two lines is passed over to its end" {
    var t = try parseSrt(testing.allocator, "junk\njunk\n00:00:01,000 --> 00:00:02,000\nshown\n\n2\n00:00:03,000 --> 00:00:04,000\nkept\n", .{});
    defer t.deinit();
    try testing.expectEqual(1, t.cues.len);
    try testing.expectEqualStrings("kept", t.cues[0].text);
}

test "review of #1083: max_text holds the text as stored, never cutting a reference or a character" {
    var t = try parseSrt(testing.allocator, "1\n00:00:01,000 --> 00:00:02,000\n&&&&\n", .{ .max_text = 7 });
    defer t.deinit();
    try testing.expect(t.cues[0].text.len <= 7);
    try testing.expectEqualStrings("&amp;", t.cues[0].text);
    var w = try fromPackets(testing.allocator, &.{.{ .pts_ns = 0, .duration_ns = 1, .data = "\xff\xff\xffab" }}, .webvtt_text, .{ .max_text = 4 });
    defer w.deinit();
    try testing.expect(w.cues[0].text.len <= 4);
    try testing.expect(std.unicode.utf8ValidateSlice(w.cues[0].text));
}

test "review of #1083: packets' text past max_bytes refused before it's copied" {
    const big: [600]u8 = @splat('a');
    const packets = [_]Packet{ .{ .pts_ns = 0, .duration_ns = 1, .data = &big }, .{ .pts_ns = 1, .duration_ns = 1, .data = &big } };
    try testing.expectError(error.TooLarge, fromPackets(testing.allocator, &packets, .srt, .{ .max_bytes = 1000 }));
    var t = try fromPackets(testing.allocator, &packets, .srt, .{ .max_bytes = 1200 });
    defer t.deinit();
    try testing.expectEqual(2, t.cues.len);
}

test "review of #1083: a packet's text cut at max_text never ends in part of a reference, either layout" {
    var w = try fromPackets(testing.allocator, &.{.{ .pts_ns = 0, .duration_ns = 1, .data = "hello &amp; world" }}, .webvtt_text, .{ .max_text = 9 });
    defer w.deinit();
    try testing.expectEqualStrings("hello ", w.cues[0].text);
    var v = try fromPackets(testing.allocator, &.{.{ .pts_ns = 0, .duration_ns = 1, .data = "\n\nhello &amp; world" }}, .webvtt, .{ .max_text = 10 });
    defer v.deinit();
    try testing.expectEqualStrings("hello ", v.cues[0].text);
}

test "review of #1083: SubRip text of many unclosed `<` and `{\\` stays linear" {
    // 64 cues of 16 KiB of them: quadratic, ~10^10 comparisons (seconds); linear, a few megabytes' work.
    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(testing.allocator);
    for (0..64) |k| {
        try file.print(testing.allocator, "{d}\n00:00:{d:0>2},000 --> 00:00:{d:0>2},500\n", .{ k + 1, k % 60, k % 60 });
        for (0..(1 << 14) - 1) |m| try file.append(testing.allocator, if (m % 2 == 0) '<' else '{');
        try file.appendSlice(testing.allocator, "\\\n\n");
    }
    const start = std.Io.Clock.awake.now(testing.io);
    var t = try parseSrt(testing.allocator, file.items, .{});
    defer t.deinit();
    const took = start.durationTo(std.Io.Clock.awake.now(testing.io)).nanoseconds;
    try testing.expectEqual(64, t.cues.len);
    try testing.expect(std.mem.startsWith(u8, t.cues[0].text, "&lt;{&lt;{"));
    try testing.expect(took < std.time.ns_per_s);
}

test "review of #1083: fewer slots than cues showing get the first in cue order" {
    var t = try parseVtt(testing.allocator, "WEBVTT\n\n00:02.000 --> 00:05.000\na\n\n00:01.000 --> 00:03.000\nb\n\n00:01.000 --> 00:06.000\nc\n", .{});
    defer t.deinit();
    var one: [1]usize = undefined;
    try testing.expectEqualSlices(usize, &.{2}, t.active(2500 * ms_ns, &one));
    var all: [3]usize = undefined;
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, t.active(2500 * ms_ns, &all));
}

test "review of #1083: a tag past the depth limit doesn't end the one it's inside; a line setting keeps its alignment" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try runs(arena.allocator(), "<b>x<b>y</b>z</b>", .{ .max_depth = 1 });
    var z = false;
    for (r) |x| if (std.mem.indexOfScalar(u8, x.text, 'z') != null) {
        z = true;
        try testing.expect(x.bold);
    };
    try testing.expect(z);
    var t = try parseVtt(testing.allocator, "WEBVTT\n\n00:00.000 --> 00:01.000 line:20%,end line:30%\nx\n", .{});
    defer t.deinit();
    try testing.expectEqual(LineAlign.end, t.cues[0].line_align);
}

test "review of #1083: Matroska's S_TEXT/WEBVTT is the cue's text alone; D_WEBVTT has its identifier and settings first" {
    var t = try fromPackets(testing.allocator, &.{.{ .pts_ns = 0, .duration_ns = 1, .data = "Hello\nthere" }}, .webvtt_text, .{});
    defer t.deinit();
    try testing.expectEqualStrings("Hello\nthere", t.cues[0].text);
    try testing.expectEqualStrings("", t.cues[0].id);
}

/// Test-only: a WebVTT file and a SubRip one with a bit of everything.
const hostile_vtt = "WEBVTT\n\nREGION\nid:r width:50%\n\nn\n00:01.000 --> 00:02.000 region:r line:10%,end position:5%,center size:80% align:end\n<v A>x <c.y>&amp;</c> <ruby>a<rt>b</rt></ruby>\n\n00:03.000-->00:04.000\nz";
const hostile_srt = "1\n00:00:01,000 --> 00:00:02,000\n<b>a</b> &\n\n2\n00:00:03,000 --> 00:00:04,000\n{\\i1}b\n";

test "#995: hostile files: bounds, bad bytes, every prefix and byte flips" {
    const gpa = testing.allocator;
    try testing.expectError(error.TooLarge, parseVtt(gpa, "WEBVTT\n\n00:00.000 --> 00:01.000\na\n\n00:00.000 --> 00:01.000\nb\n", .{ .max_cues = 1 }));
    try testing.expectError(error.TooLarge, parseSrt(gpa, "1\n00:00:00,000 --> 00:00:01,000\na\n\n2\n00:00:00,000 --> 00:00:01,000\nb\n", .{ .max_cues = 1 }));
    try testing.expectError(error.TooLarge, parseVtt(gpa, "WEBVTT\n" ++ comptime repeat("x", 64), .{ .max_bytes = 32 }));
    {
        var t = try parseVtt(gpa, "WEBVTT\n\n00:00.000 --> 00:01.000\n\x00\xff é" ++ comptime repeat("z", 100) ++ "\n", .{ .max_text = 10 });
        defer t.deinit();
        try testing.expectEqualStrings("\u{FFFD}\u{FFFD} éz", t.cues[0].text); // 10 bytes
    }
    const vtt = hostile_vtt;
    const srt = hostile_srt;
    var buf: [512]u8 = undefined;
    const Run_ = struct {
        fn once(a: std.mem.Allocator, bytes: []const u8) !void {
            var t = parse(a, bytes, .{}) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => return,
            };
            defer t.deinit();
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            for (t.cues) |c| _ = try runs(arena.allocator(), c.text, .{});
        }
    };
    for ([_][]const u8{ vtt, srt }) |f| {
        for (0..f.len) |n| {
            try Run_.once(gpa, f[0..n]);
            @memcpy(buf[0..f.len], f);
            for ([_]u8{ 0x01, 0x20, 0x80 }) |m| {
                buf[n] ^= m;
                try Run_.once(gpa, buf[0..f.len]);
                buf[n] ^= m;
            }
        }
    }
}

/// Test-only: `run` with its nth allocation failing, n from 0 until one doesn't fail, each giving out of memory
/// and leaking nothing. Every resize fails too: an arena grows its block in place in its parent when the parent
/// can, which depends on what the parent did before, so `checkAllAllocationFailures` counts differently each run.
fn everyFailure(run: fn (std.mem.Allocator, []const u8) anyerror!void, bytes: []const u8) !void {
    var n: usize = 0;
    while (true) : (n += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = n, .resize_fail_index = 0 });
        run(failing.allocator(), bytes) catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        if (!failing.has_induced_failure) return;
        return error.TestUnexpectedResult;
    }
}

test "#995: out of memory at every allocation leaves nothing behind" {
    const Once = struct {
        fn once(a: std.mem.Allocator, bytes: []const u8) !void {
            var t = try parse(a, bytes, .{});
            defer t.deinit();
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            for (t.cues) |c| _ = try runs(arena.allocator(), c.text, .{});
        }
    };
    try everyFailure(Once.once, hostile_vtt);
    try everyFailure(Once.once, hostile_srt);
    try everyFailure(struct {
        fn run(a: std.mem.Allocator, _: []const u8) !void {
            var t = try fromPackets(a, &.{ .{ .pts_ns = 0, .duration_ns = null, .data = "<i>a</i> & b" }, .{ .pts_ns = 5, .duration_ns = 3, .data = "c" } }, .srt, .{});
            t.deinit();
        }
    }.run, "");
}
