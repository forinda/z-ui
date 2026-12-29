//! The PulseAudio native protocol's wire format, client side (#1073), portable: the frame header, the tagstruct
//! (typed, big-endian values), and the few requests and answers playback needs. pipewire-pulse serves it on PipeWire
//! desktops, PulseAudio itself on older ones.
//!
//! The protocol is documented by PulseAudio's source: src/pulsecore/pstream.c (frames), tagstruct.c (values),
//! native-common.h (commands), src/pulse/stream.c and context.c (what a client sends), protocol-native.c (what the
//! server answers). https://github.com/pulseaudio/pulseaudio/tree/master/src
//!
//! A frame is a 20-byte header (length, channel, a 64-bit offset, flags) and its payload: a packet (channel
//! 0xFFFFFFFF, a tagstruct starting with a command and a tag) or audio for a stream (its channel). Everything the
//! server sends is untrusted: lengths are checked against `max_packet`, every value read checks its tag and its bytes,
//! and a malformed one is `error.Malformed`, never a read past the end.
const std = @import("std");

/// The protocol version zui speaks: PulseAudio 15's and pipewire-pulse's (both answer 35).
pub const version = 35;
/// The oldest server version accepted: 13 gives proplists for the client and streams, and `STARTED`.
pub const min_version = 13;
/// The cookie a client proves itself with.
pub const cookie_len = 256;
/// A frame's header.
pub const header_len = 20;
/// The channel of a packet frame (a command); a stream's audio goes on its own channel.
pub const packet_channel = 0xffff_ffff;
/// The largest packet read from the server: the playback answers are a few hundred bytes. PulseAudio's own limit is
/// 16 MiB; zui's is lower, as it never asks for lists.
pub const max_packet = 64 * 1024;
/// The largest audio frame sent: PulseAudio splits writes at its block size (64 KiB) the same way.
pub const max_audio_frame = 64 * 1024;
/// The tag of a message the server sends of its own accord (`REQUEST`, `UNDERFLOW`...).
pub const no_tag = 0xffff_ffff;
/// "None" for an index: no sink named, the server's default.
pub const invalid_index = 0xffff_ffff;
/// "The server's default" for a buffer attribute.
pub const default_attr = 0xffff_ffff;
/// At most this many channels (PA_CHANNELS_MAX).
pub const max_channels = 32;
/// A volume of 100% (PA_VOLUME_NORM).
pub const volume_norm = 0x10000;
/// The largest volume sent: 150% (pavucontrol's own range); the server takes up to PA_VOLUME_MAX.
pub const volume_max = volume_norm * 3 / 2;
/// At most this many entries read from a proplist; at most this long a string.
pub const max_props = 64;
pub const max_string = 4096;

pub const Error = error{Malformed};

/// The commands zui sends or reads (native-common.h's enum, in order from 0).
pub const Command = enum(u32) {
    @"error" = 0,
    timeout = 1,
    reply = 2,
    create_playback_stream = 3,
    delete_playback_stream = 4,
    auth = 8,
    set_client_name = 9,
    drain_playback_stream = 12,
    set_sink_input_volume = 37,
    cork_playback_stream = 41,
    flush_playback_stream = 42,
    request = 61,
    overflow = 62,
    underflow = 63,
    playback_stream_killed = 64,
    playback_stream_suspended = 76,
    playback_stream_moved = 78,
    started = 86,
    playback_stream_event = 92,
    playback_buffer_attr_changed = 94,
    _,
};

/// The server's error codes zui tells apart (def.h's PA_ERR_*).
pub const err_access = 1;
pub const err_authkey = 9;
pub const err_version = 17;

/// A sample format (sample.h's pa_sample_format_t).
pub const Format = enum(u8) {
    u8 = 0,
    s16le = 3,
    f32le = 5,
    s32le = 7,

    /// Bytes a sample.
    pub fn size(f: Format) u32 {
        return switch (f) {
            .u8 => 1,
            .s16le => 2,
            .f32le, .s32le => 4,
        };
    }
};

/// What a stream plays: format, rate and channels (pa_sample_spec).
pub const Spec = struct {
    format: Format,
    rate: u32,
    channels: u8,

    /// Bytes a frame (a sample of every channel).
    pub fn frameSize(s: Spec) u32 {
        return s.format.size() * s.channels;
    }
};

/// A frame's header (pstream.c's descriptor).
pub const Header = struct {
    length: u32,
    channel: u32,
    offset: u64 = 0,
    flags: u32 = 0,

    pub fn encode(h: Header) [header_len]u8 {
        var b: [header_len]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], h.length, .big);
        std.mem.writeInt(u32, b[4..8], h.channel, .big);
        std.mem.writeInt(u64, b[8..16], h.offset, .big);
        std.mem.writeInt(u32, b[16..20], h.flags, .big);
        return b;
    }

    /// A header the server sent: only packets are read (zui records nothing), at most `max_packet` long, none empty,
    /// no flags (shared memory is never offered).
    pub fn parse(b: *const [header_len]u8) Error!Header {
        const h: Header = .{
            .length = std.mem.readInt(u32, b[0..4], .big),
            .channel = std.mem.readInt(u32, b[4..8], .big),
            .offset = std.mem.readInt(u64, b[8..16], .big),
            .flags = std.mem.readInt(u32, b[16..20], .big),
        };
        if (h.length == 0 or h.length > max_packet or h.channel != packet_channel or h.flags != 0) return error.Malformed;
        return h;
    }
};

/// A tagstruct written into a caller's buffer (no allocation): `error.NoSpaceLeft` past its end.
pub const Writer = struct {
    buf: []u8,
    len: usize = 0,

    pub const WriteError = error{NoSpaceLeft};

    fn bytes(w: *Writer, b: []const u8) WriteError!void {
        if (b.len > w.buf.len - w.len) return error.NoSpaceLeft;
        @memcpy(w.buf[w.len..][0..b.len], b);
        w.len += b.len;
    }
    fn raw32(w: *Writer, v: u32) WriteError!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .big);
        try w.bytes(&b);
    }
    pub fn putU32(w: *Writer, v: u32) WriteError!void {
        try w.bytes("L");
        try w.raw32(v);
    }
    pub fn putU8(w: *Writer, v: u8) WriteError!void {
        try w.bytes(&.{ 'B', v });
    }
    pub fn putBool(w: *Writer, v: bool) WriteError!void {
        try w.bytes(if (v) "1" else "0");
    }
    /// A string ('t', its bytes and a NUL), or none ('N'). A string holding a NUL is cut there.
    pub fn putString(w: *Writer, s: ?[]const u8) WriteError!void {
        const t = s orelse return w.bytes("N");
        const cut = t[0 .. std.mem.indexOfScalar(u8, t, 0) orelse t.len];
        try w.bytes("t");
        try w.bytes(cut);
        try w.bytes(&.{0});
    }
    pub fn putArbitrary(w: *Writer, b: []const u8) WriteError!void {
        try w.bytes("x");
        try w.raw32(@intCast(b.len));
        try w.bytes(b);
    }
    pub fn putSpec(w: *Writer, s: Spec) WriteError!void {
        try w.bytes(&.{ 'a', @backingInt(s.format), s.channels });
        try w.raw32(s.rate);
    }
    /// The channel map for `channels`: mono, or front left and right; more are numbered on from there (aux).
    pub fn putMap(w: *Writer, channels: u8) WriteError!void {
        try w.bytes(&.{ 'm', channels });
        for (0..channels) |i| try w.bytes(&.{mapPosition(channels, i)});
    }
    /// The same volume on every channel.
    pub fn putVolume(w: *Writer, channels: u8, volume: u32) WriteError!void {
        try w.bytes(&.{ 'v', channels });
        for (0..channels) |_| try w.raw32(volume);
    }
    /// A proplist of `key, value` pairs, each value written with its NUL (as `pa_proplist_sets` keeps strings).
    pub fn putProps(w: *Writer, props: []const [2][]const u8) WriteError!void {
        try w.bytes("P");
        for (props) |p| {
            try w.putString(p[0]);
            const v = p[1][0 .. std.mem.indexOfScalar(u8, p[1], 0) orelse p[1].len];
            try w.putU32(@intCast(v.len + 1));
            try w.bytes("x");
            try w.raw32(@intCast(v.len + 1));
            try w.bytes(v);
            try w.bytes(&.{0});
        }
        try w.bytes("N");
    }

    /// Bytes as they are: values this writer has no method for (a test server's answers).
    pub fn putRaw(w: *Writer, b: []const u8) WriteError!void {
        try w.bytes(b);
    }

    pub fn slice(w: *const Writer) []const u8 {
        return w.buf[0..w.len];
    }
};

/// A stream's `i`th channel position: mono 0, front left 1, front right 2, then aux0 (12) on (channelmap.h).
pub fn mapPosition(channels: u8, i: usize) u8 {
    if (channels == 1) return 0;
    if (i < 2) return @intCast(1 + i);
    return @intCast(12 + (i - 2));
}

/// A tagstruct the server sent, read value by value, each checked.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.pos) return error.Malformed;
        defer r.pos += n;
        return r.bytes[r.pos..][0..n];
    }
    fn tag(r: *Reader, t: u8) Error!void {
        if ((try r.take(1))[0] != t) return error.Malformed;
    }
    fn raw32(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.take(4))[0..4], .big);
    }
    pub fn u32_(r: *Reader) Error!u32 {
        try r.tag('L');
        return r.raw32();
    }
    pub fn u8_(r: *Reader) Error!u8 {
        try r.tag('B');
        return (try r.take(1))[0];
    }
    pub fn boolean(r: *Reader) Error!bool {
        return switch ((try r.take(1))[0]) {
            '1' => true,
            '0' => false,
            else => error.Malformed,
        };
    }
    pub fn usec(r: *Reader) Error!u64 {
        try r.tag('U');
        return std.mem.readInt(u64, (try r.take(8))[0..8], .big);
    }
    pub fn s64(r: *Reader) Error!i64 {
        try r.tag('r');
        return std.mem.readInt(i64, (try r.take(8))[0..8], .big);
    }
    /// A string (its bytes, without the NUL, at most `max_string`), or null for none.
    pub fn string(r: *Reader) Error!?[]const u8 {
        switch ((try r.take(1))[0]) {
            'N' => return null,
            't' => {},
            else => return error.Malformed,
        }
        const rest = r.bytes[r.pos..];
        const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, max_string + 1)], 0) orelse return error.Malformed;
        r.pos += end + 1;
        return rest[0..end];
    }
    pub fn arbitrary(r: *Reader) Error![]const u8 {
        try r.tag('x');
        return r.take(try r.raw32());
    }
    pub fn spec(r: *Reader) Error!Spec {
        try r.tag('a');
        const b = try r.take(2);
        const rate = try r.raw32();
        const format = std.enums.fromInt(Format, b[0]) orelse return error.Malformed;
        if (b[1] == 0 or b[1] > max_channels or rate == 0) return error.Malformed;
        return .{ .format = format, .channels = b[1], .rate = rate };
    }
    /// A channel map, its positions passed over: how many channels.
    pub fn map(r: *Reader) Error!u8 {
        try r.tag('m');
        const n = (try r.take(1))[0];
        if (n > max_channels) return error.Malformed;
        _ = try r.take(n);
        return n;
    }
    /// A proplist passed over (at most `max_props` entries).
    pub fn skipProps(r: *Reader) Error!void {
        try r.tag('P');
        for (0..max_props + 1) |_| {
            if ((try r.string()) == null) return;
            const len = try r.u32_();
            if ((try r.arbitrary()).len != len) return error.Malformed;
        }
        return error.Malformed;
    }
    /// A format info ('f': an encoding and a proplist) passed over.
    pub fn skipFormat(r: *Reader) Error!void {
        try r.tag('f');
        _ = try r.u8_();
        try r.skipProps();
    }
    pub fn done(r: *const Reader) bool {
        return r.pos == r.bytes.len;
    }
};

/// A packet's start: its command and tag.
pub fn begin(w: *Writer, command: Command, tag_: u32) Writer.WriteError!void {
    try w.putU32(@backingInt(command));
    try w.putU32(tag_);
}

/// `AUTH`: our version, no shared memory, and the cookie.
pub fn auth(w: *Writer, tag_: u32, cookie: *const [cookie_len]u8) Writer.WriteError!void {
    try begin(w, .auth, tag_);
    try w.putU32(version);
    try w.putArbitrary(cookie);
}

/// `SET_CLIENT_NAME`: the app's name and id as the client's proplist.
pub fn setClientName(w: *Writer, tag_: u32, name: []const u8, app_id: []const u8) Writer.WriteError!void {
    try begin(w, .set_client_name, tag_);
    if (app_id.len > 0)
        try w.putProps(&.{ .{ "application.name", name }, .{ "application.id", app_id } })
    else
        try w.putProps(&.{.{ "application.name", name }});
}

/// A playback stream's request: what it plays, how much the server buffers, and how loud.
pub const Playback = struct {
    spec: Spec,
    /// The stream's name for the desktop's volume mixer.
    name: []const u8,
    /// Bytes the server keeps queued (the latency): `default_attr` its own.
    target: u32 = default_attr,
    /// Starts paused: no data asked until uncorked.
    corked: bool = false,
    volume: u32 = volume_norm,
};

/// `CREATE_PLAYBACK_STREAM`, as libpulse writes it at version 35 (stream.c `create_stream`).
pub fn createPlayback(w: *Writer, tag_: u32, p: Playback) Writer.WriteError!void {
    try begin(w, .create_playback_stream, tag_);
    try w.putSpec(p.spec);
    try w.putMap(p.spec.channels);
    try w.putU32(invalid_index); // the default sink
    try w.putString(null);
    try w.putU32(default_attr); // maxlength
    try w.putBool(p.corked);
    try w.putU32(p.target); // tlength
    try w.putU32(default_attr); // prebuf
    try w.putU32(default_attr); // minreq
    try w.putU32(0); // sync id
    try w.putVolume(p.spec.channels, @min(p.volume, volume_max));
    // v12: no remap, no remix, fix format, fix rate, fix channels, don't move, variable rate.
    for (0..7) |_| try w.putBool(false);
    // v13: muted, adjust latency, its proplist.
    try w.putBool(false);
    try w.putBool(true);
    try w.putProps(&.{.{ "media.name", p.name }});
    // v14: volume set, early requests; v15: muted set, don't inhibit auto suspend, fail on suspend;
    // v17: relative volume; v18: passthrough.
    try w.putBool(true);
    try w.putBool(false);
    try w.putBool(false);
    try w.putBool(false);
    try w.putBool(false);
    try w.putBool(false);
    try w.putBool(false);
    // v21: no formats offered (the sample spec says it).
    try w.putU8(0);
}

/// `CORK_PLAYBACK_STREAM`, `DRAIN_`, `FLUSH_` and `DELETE_`: the stream's channel (and for cork, paused or not).
pub fn cork(w: *Writer, tag_: u32, channel: u32, paused: bool) Writer.WriteError!void {
    try begin(w, .cork_playback_stream, tag_);
    try w.putU32(channel);
    try w.putBool(paused);
}
pub fn onChannel(w: *Writer, command: Command, tag_: u32, channel: u32) Writer.WriteError!void {
    try begin(w, command, tag_);
    try w.putU32(channel);
}

/// `SET_SINK_INPUT_VOLUME`: the stream's sink input (the create answer's second index) and its volume.
pub fn setVolume(w: *Writer, tag_: u32, sink_input: u32, channels: u8, volume: u32) Writer.WriteError!void {
    try begin(w, .set_sink_input_volume, tag_);
    try w.putU32(sink_input);
    try w.putVolume(channels, @min(volume, volume_max));
}

/// What a packet from the server says: an answer to a request (by tag) or a stream's news.
pub const Message = union(enum) {
    /// A request's answer; its fields in `rest`.
    reply: struct { tag: u32, rest: Reader },
    /// A request refused: its PA_ERR_* code.
    failed: struct { tag: u32, code: u32 },
    /// The stream on `channel` may be sent `bytes` more.
    request: struct { channel: u32, bytes: u32 },
    underflow: u32,
    overflow: u32,
    started: u32,
    killed: u32,
    suspended: struct { channel: u32, on: bool },
    /// Anything else (a move, an event, new buffer sizes...): ignored.
    other,
};

/// Reads a packet's payload.
pub fn message(payload: []const u8) Error!Message {
    var r: Reader = .{ .bytes = payload };
    const command: Command = @fromBackingInt(@intCast(try r.u32_()));
    const tag_ = try r.u32_();
    switch (command) {
        .reply => return .{ .reply = .{ .tag = tag_, .rest = r } },
        .@"error" => {
            const code = try r.u32_();
            return .{ .failed = .{ .tag = tag_, .code = code } };
        },
        .request => {
            const channel = try r.u32_();
            return .{ .request = .{ .channel = channel, .bytes = try r.u32_() } };
        },
        .underflow => return .{ .underflow = try r.u32_() },
        .overflow => return .{ .overflow = try r.u32_() },
        .started => return .{ .started = try r.u32_() },
        .playback_stream_killed => return .{ .killed = try r.u32_() },
        .playback_stream_suspended => {
            const channel = try r.u32_();
            return .{ .suspended = .{ .channel = channel, .on = try r.boolean() } };
        },
        else => return .other,
    }
}

/// The `AUTH` answer: the server's version (its shared-memory bits dropped), at least `min_version`.
pub fn authReply(rest: Reader) Error!u32 {
    var r = rest;
    const v = (try r.u32_()) & 0xffff;
    if (!r.done() or v < min_version) return error.Malformed;
    return @min(v, version);
}

/// The `CREATE_PLAYBACK_STREAM` answer.
pub const Created = struct {
    /// The stream's channel: its audio frames and later requests.
    channel: u32,
    /// Its sink input: what its volume is set on.
    sink_input: u32,
    /// Bytes it may be sent at once.
    missing: u32,
    /// Bytes the server keeps queued.
    target: u32,
    spec: Spec,
};

/// Reads the create answer at version `v` (13 or later), checked to play what was asked.
pub fn createdReply(rest: Reader, v: u32, asked: Spec) Error!Created {
    var r = rest;
    const channel = try r.u32_();
    const sink_input = try r.u32_();
    const missing = try r.u32_();
    _ = try r.u32_(); // maxlength
    const target = try r.u32_();
    _ = try r.u32_(); // prebuf
    _ = try r.u32_(); // minreq
    const spec = try r.spec();
    if (try r.map() != spec.channels) return error.Malformed;
    _ = try r.u32_(); // sink
    _ = try r.string(); // sink name
    _ = try r.boolean(); // suspended
    _ = try r.usec(); // latency
    if (v >= 21) try r.skipFormat();
    if (!r.done() or !std.meta.eql(spec, asked)) return error.Malformed;
    return .{ .channel = channel, .sink_input = sink_input, .missing = missing, .target = target, .spec = spec };
}

const testing = std.testing;

/// The create answer pipewire-pulse 1.6.2 gave (a stereo 48 kHz S16 stream; .scratch/pulse/protocol.md).
const pipewire_created = "4c000000024c000000034c000000004c000001f34c0005dc004c004000004c0005dc004c0005cd044c00000f00" ++
    "6103020000bb806d0201024c0000004174616c73615f6f75747075742e7063692d303030305f30645f30302e362e616e616c6f672d" ++
    "73746572656f0030550000000000029aaa664201504e";
const stereo: Spec = .{ .format = .s16le, .rate = 48000, .channels = 2 };

fn unhex(comptime h: []const u8) [h.len / 2]u8 {
    var out: [h.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, h) catch unreachable;
    return out;
}

test "#1073: pipewire-pulse's create answer reads as the stream it made" {
    const bytes = unhex(pipewire_created);
    const m = try message(&bytes);
    try testing.expectEqual(@as(u32, 3), m.reply.tag);
    const c = try createdReply(m.reply.rest, 35, stereo);
    try testing.expectEqual(@as(u32, 0), c.channel);
    try testing.expectEqual(@as(u32, 0x1f3), c.sink_input);
    try testing.expectEqual(@as(u32, 384000), c.missing);
    try testing.expectEqual(@as(u32, 384000), c.target);
    // Another spec than asked: refused.
    try testing.expectError(error.Malformed, createdReply(m.reply.rest, 35, .{ .format = .f32le, .rate = 48000, .channels = 2 }));
}

test "#1073: every prefix and byte flip of a real answer is an error or a reading, never a read past it" {
    const bytes = unhex(pipewire_created);
    for (0..bytes.len) |n| {
        const m = message(bytes[0..n]) catch continue;
        if (m == .reply) try testing.expectError(error.Malformed, createdReply(m.reply.rest, 35, stereo));
    }
    for (0..bytes.len) |i| for ([_]u8{ 0x00, 0xff, 0x01, 0x80 }) |x| {
        var b = bytes;
        b[i] ^= x;
        const m = message(&b) catch continue;
        if (m == .reply) _ = createdReply(m.reply.rest, 35, stereo) catch {};
    };
}

test "#1073: the requests are what pipewire-pulse took: auth, the client's name, a stream" {
    var buf: [1024]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    const cookie: [cookie_len]u8 = @splat(7);
    try auth(&w, 1, &cookie);
    try testing.expectEqualSlices(u8, &unhex("4c000000084c000000014c0000002378" ++ "00000100"), w.slice()[0..20]);
    try testing.expectEqual(@as(usize, 20 + 256), w.len);
    w = .{ .buf = &buf };
    try setClientName(&w, 2, "zuiP", "");
    try testing.expectEqualSlices(u8, &unhex("4c000000094c00000002"), w.slice()[0..10]);
    try testing.expectEqualSlices(u8, "P" ++ "tapplication.name\x00" ++ "L\x00\x00\x00\x05" ++ "x\x00\x00\x00\x05zuiP\x00" ++ "N", w.slice()[10..]);
    w = .{ .buf = &buf };
    try createPlayback(&w, 3, .{ .spec = stereo, .name = "probe", .corked = true });
    const r = w.slice();
    // Its spec, map and volume as the probe sent them.
    try testing.expectEqualSlices(u8, &unhex("6103020000bb80" ++ "6d020102"), r[10..21]);
    try testing.expect(std.mem.indexOf(u8, r, &unhex("760200010000" ++ "00010000")) != null);
    try testing.expectEqual(@as(u8, 0), r[r.len - 1]); // no formats
    // Too small a buffer: an error, nothing past it.
    var small: [40]u8 = undefined;
    var ws: Writer = .{ .buf = &small };
    try testing.expectError(error.NoSpaceLeft, createPlayback(&ws, 3, .{ .spec = stereo, .name = "probe" }));
}

test "#1073: frame headers: packets only, bounded, no flags" {
    const h: Header = .{ .length = 12, .channel = packet_channel };
    try testing.expectEqual(h, try Header.parse(&h.encode()));
    for ([_]Header{
        .{ .length = 0, .channel = packet_channel },
        .{ .length = max_packet + 1, .channel = packet_channel },
        .{ .length = 12, .channel = 0 },
        .{ .length = 12, .channel = packet_channel, .flags = 0x8000_0000 },
    }) |bad| try testing.expectError(error.Malformed, Header.parse(&bad.encode()));
}

test "#1073: the server's news: requests, underflows, kills, errors" {
    var buf: [64]u8 = undefined;
    var w: Writer = .{ .buf = &buf };
    try begin(&w, .request, no_tag);
    try w.putU32(5);
    try w.putU32(4096);
    try testing.expectEqual(Message{ .request = .{ .channel = 5, .bytes = 4096 } }, try message(w.slice()));
    w = .{ .buf = &buf };
    try begin(&w, .@"error", 9);
    try w.putU32(err_authkey);
    try testing.expectEqual(Message{ .failed = .{ .tag = 9, .code = err_authkey } }, try message(w.slice()));
    w = .{ .buf = &buf };
    try begin(&w, .playback_stream_killed, no_tag);
    try w.putU32(5);
    try testing.expectEqual(Message{ .killed = 5 }, try message(w.slice()));
    w = .{ .buf = &buf };
    try begin(&w, .playback_stream_moved, no_tag);
    try testing.expectEqual(Message.other, try message(w.slice()));
    // A version too old or a reply with more after it.
    w = .{ .buf = &buf };
    try begin(&w, .reply, 1);
    try w.putU32(12);
    try testing.expectError(error.Malformed, authReply((try message(w.slice())).reply.rest));
    w = .{ .buf = &buf };
    try begin(&w, .reply, 1);
    try w.putU32(0x8000_0000 | 40);
    try testing.expectEqual(@as(u32, version), try authReply((try message(w.slice())).reply.rest));
}

test "#1073: strings, proplists and maps that lie are malformed" {
    var r: Reader = .{ .bytes = "tno end" };
    try testing.expectError(error.Malformed, r.string());
    const too_many_channels = "m\x21" ++ @as([33]u8, @splat(0));
    r = .{ .bytes = too_many_channels };
    try testing.expectError(error.Malformed, r.map());
    const entry = "ta\x00L\x00\x00\x00\x01x\x00\x00\x00\x01b";
    var many: [1 + entry.len * (max_props + 1) + 1]u8 = undefined;
    many[0] = 'P';
    for (0..max_props + 1) |i| @memcpy(many[1 + i * entry.len ..][0..entry.len], entry);
    many[many.len - 1] = 'N';
    r = .{ .bytes = &many };
    try testing.expectError(error.Malformed, r.skipProps());
    r = .{ .bytes = "Pta\x00L\x00\x00\x00\x02x\x00\x00\x00\x01bN" };
    try testing.expectError(error.Malformed, r.skipProps());
    r = .{ .bytes = "a\x03\x00\x00\x00\xbb\x80" };
    try testing.expectError(error.Malformed, r.spec());
}
