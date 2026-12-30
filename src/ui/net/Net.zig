// SPDX-License-Identifier: MIT

//! HTTP requests from frames (`Frame.fetch`): each runs off the frame
//! thread, and its answer comes in a later frame's `Frame.fetched`, as a
//! portal's answer comes in `Frame.opened`.
//!
//! Over Zig's `std.http.Client` (HTTP/1.1, TLS 1.2/1.3 with the system's
//! certificates), with what a desktop app needs around it:
//!
//! - Every request is two tasks on the `Io` `run` was given: the work
//!   (connect, send, read) and a watchdog, which waits until the work
//!   ends or must end and then cancels its task: `Io` cancelation
//!   interrupts a blocked connect or read. The frame thread only says
//!   so (`cancel`, `poll`), never waits.
//! - Timeouts on by default (`Timeouts`, httpx's), counted on the frame
//!   clock by `poll`, which `Ui.run` calls each turn: connecting, quiet
//!   between bytes, the whole request. std's client has none.
//! - Limits on by default (`Limits`): the response head, the body as
//!   decompressed (a gzip bomb stops at the limit), redirects.
//! - An HTTP status is an answer, not an error (WHATWG fetch): a 404 is
//!   a `Response`. Errors are what kept an answer from coming
//!   (`Error`: network, TLS, timeout, too large, cancelled, redirects,
//!   a response that isn't HTTP).
//! - Redirects followed here, not by std: `Authorization`, `Cookie` and
//!   `Proxy-Authorization` are dropped once one goes to another origin
//!   (scheme, host, port), as fetch drops `Authorization`.
//! - One way to cancel: the id `fetch` returned (`cancel`). A cancelled
//!   request is answered `error.Cancelled`, body and all.
//!
//! Streamed bodies (`Request.stream`) come as they arrive: their bytes
//! in frames' `Chunk`s (`takeChunks`), the head first, at most
//! `Stream.frame_bytes` a frame; reading pauses while
//! `Stream.unread_bytes` wait to be taken, so a fast server never
//! fills memory; the answer comes after the last chunk.
//!
//! Downloads (`Frame.download`) are requests whose body goes to a file:
//! written to `path.part`, synced, checked against a SHA-256 when given
//! and renamed to `path`; progress read by the frame (`progress`); a
//! resumable one keeps its `.part` and asks for the rest next time
//! (`Range` with `If-Range`, a strong validator only, sent only to the
//! URL the part came from after redirects: only a 206 for exactly that
//! range, to the file's end, is appended, anything else starts over).
//!
//! Every app request's progress (`progress`, `Frame.transfers`): the
//! body's bytes received (decompressed, as the app gets them) of its
//! `Content-Length` when the body isn't compressed or chunked, and the
//! request body's bytes sent of its length; atomics the work stores and
//! the frame reads, nothing allocated as bytes come. Frames are asked
//! every `progress_ms` while they move (`progressed`); once a look saw
//! none move, the next change wakes the loop (`Job.moved`).
//!
//! Headers and URLs are never logged: they carry tokens.
//!
//! Spec: https://www.rfc-editor.org/rfc/rfc9110 (HTTP semantics; §14,
//! range requests; §13.1.5, If-Range),
//! https://fetch.spec.whatwg.org/#http-redirect-fetch (redirects).
// ponytail: a stream's unread bytes are one buffer, shifted down on
// each take (at most `unread_bytes` moved a frame). A ring buffer if
// big buffers show in frame times.
// ponytail: progress counts the decompressed body, so a compressed
// one has no total. Wire bytes against its Content-Length if apps want
// a bar for gzip bodies.
// ponytail: `sent` is what the system took (after each flush), not
// what the server acknowledged: up to the socket's buffer ahead. Read
// TCP_INFO's unacked bytes if a bar must be exact.
// ponytail: the app's `Ui.gpa` is used from worker threads: it must be
// thread-safe (std's DebugAllocator and smp_allocator are). A locked
// allocator of our own if an app's isn't.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const Waker = @import("../core/wake.zig");
const PlainDate = @import("../time/calendar.zig").PlainDate;
const log = std.log.scoped(.net);

const Net = @This();

/// Sign-in for native apps (`Frame.signIn`): PKCE, loopback and scheme
/// redirects, the device grant.
pub const SignIn = @import("SignIn.zig");
/// The OAuth pieces with no I/O (PKCE, URLs, callbacks, endpoints'
/// JSON) that `SignIn` is made of.
pub const oauth = @import("oauth.zig");
/// Server-Sent Events' wire format (`listen`).
pub const sse = @import("sse.zig");
pub const sockets = @import("sockets.zig");
pub const websocket = @import("websocket.zig");
/// HTTP/2's header compression (RFC 7541), without I/O.
pub const hpack = @import("hpack.zig");
/// HTTP/2's client connection (RFC 9113), without I/O; not used by
/// `fetch` yet.
pub const h2 = @import("h2.zig");

/// Thread-safe: requests allocate from their tasks.
gpa: std.mem.Allocator,
/// Where requests run: `Ui.run` sets it to its `io` when null. Requests
/// need concurrency (`Io.Threaded`).
io: ?Io = null,
/// Nudged when an answer is ready (`Ui.run` sets it; #835: the loop
/// wakes and builds only the window that hears it, `answered`).
waker: ?*Waker = null,
/// Created with the first request; its connections are kept for the
/// next ones to the same host.
client: ?http.Client = null,
/// What `Request.public_only` lets a connection be made to: `isPublic`
/// (tests swap it).
allowed: *const fn (std.Io.net.IpAddress) bool = isPublic,
/// Guards `jobs` and `done`.
mutex: Io.Mutex = .init,
/// Held by the request reading the system's certificates.
ca_mutex: Io.Mutex = .init,
/// Requests in flight, then answered and not yet heard.
jobs: std.ArrayList(*Job) = .empty,
done: std.ArrayList(*Job) = .empty,
/// Event streams (`listen`): the frame thread's alone.
sources: std.ArrayList(*Source) = .empty,
/// Requests waiting to be tried again (`Request.retry`): no task runs
/// for them; `poll` starts one when their wait is over.
waiting: std.ArrayList(*Job) = .empty,
/// Every request's watchdog task, and every socket's.
group: Io.Group = .init,
/// WebSockets (`sockets.zig`, `Frame.socket`).
web_sockets: std.ArrayList(*sockets.Socket) = .empty,
next_id: u32 = 1,
/// When `progressed` last said so, on the frame clock.
reported_ms: i64 = std.math.minInt(i32),
/// `progressed` last saw something move: `poll` looks again in
/// `progress_ms`. The frame thread's.
moving: bool = false,
/// `progressed` last saw nothing move (or nothing has yet): the work
/// wakes the loop at the next change (`Job.moved`), so a quiet request
/// asks nothing of it.
quiet: std.atomic.Value(bool) = .init(true),
/// Tests' look at a download about to be synced and put in place.
test_before_commit: if (builtin.is_test) ?*const fn (*Net, u32) void else void = if (builtin.is_test) null else {},

/// At most this many requests at once (in flight or unheard).
pub const max_requests = 64;

/// How long a request may take, in ms on the frame clock
/// (`Frame.time_ms`). Each on by default (httpx's 5 s); null turns one
/// off.
pub const Timeouts = struct {
    /// Looking the name up, connecting, the TLS handshake, sending; again
    /// for each redirect.
    connect_ms: ?u32 = 5_000,
    /// Waiting for the next bytes once sent: the head, then each part of
    /// the body. Progress is seen when `poll` runs, so a request may sit
    /// quiet a little longer than this (up to two polls apart); a head
    /// is one wait, however slowly it comes.
    idle_ms: ?u32 = 5_000,
    /// The whole request, from `fetch` to its body's last byte.
    total_ms: ?u32 = 300_000,
};

/// How much a response may be. Past any: `error.TooLarge`, or
/// `error.TooManyRedirects`.
pub const Limits = struct {
    /// The status line and headers, in bytes (at most `max_head_bytes`).
    head_bytes: u32 = 16 * 1024,
    /// The body as decompressed, in bytes.
    body_bytes: u64 = 16 * 1024 * 1024,
    /// Redirects followed before `TooManyRedirects`; 0 follows none (a
    /// redirect is then the answer).
    redirects: u8 = 5,
};

/// The most a head may be (`Limits.head_bytes`): the client's read
/// buffer per connection.
pub const max_head_bytes = 64 * 1024;
/// The longest URL `fetch` takes, in bytes.
pub const max_url = 8 * 1024;
/// The most headers a request may send.
pub const max_headers = 64;

/// An HTTP header, borrowed.
pub const Header = http.Header;
/// An HTTP method.
pub const Method = http.Method;

/// What to ask (`Frame.fetch`). Borrowed: `fetch` copies it.
pub const Request = struct {
    /// An absolute `http` or `https` URL.
    url: []const u8,
    method: Method = .GET,
    /// Sent as given (at most `max_headers`), `Authorization` included;
    /// it, `Cookie` and `Proxy-Authorization` are dropped once a
    /// redirect goes to another origin. `User-Agent`, `Accept-Encoding`
    /// and `Content-Type` replace std's (`zig/<version> (std.http)`,
    /// `gzip, deflate`); `Host`, `Connection`,
    /// `Content-Length` and `Transfer-Encoding` are zui's to send
    /// (`InvalidHeader`).
    headers: []const Header = &.{},
    /// The body to send, with its length. Methods that take none
    /// (`GET`, `HEAD`) refuse one (`InvalidRequest`).
    body: ?[]const u8 = null,
    timeouts: Timeouts = .{},
    limits: Limits = .{},
    /// Read the body as it comes (`Stream`): its bytes in frames'
    /// `Chunk`s (`takeChunks`, `Frame.chunks`), the answer after the
    /// last of them with an empty body. Null: the body whole, in the
    /// answer. An endless stream (events, a feed) wants
    /// `.limits.body_bytes` and `.timeouts.total_ms` off: `maxInt(u64)`
    /// and null; `idle_ms` still ends one gone quiet.
    stream: ?Stream = null,
    /// Try again after a failure that may pass (`Retry`); null: once.
    retry: ?Retry = null,
    /// Refuse to talk to anything but the internet at large (#1015),
    /// `isPublic`: each hop's host, redirects too, is looked up and
    /// refused before connecting when any address it gives isn't
    /// (loopback, private, link-local and the like: `RefusedAddress`),
    /// and its connection checked again once made, by the address the
    /// system connected it to, before a byte of the request goes: a name
    /// that answers otherwise the second time (DNS rebinding) gains
    /// nothing. Over https the TLS handshake comes before that check, so
    /// a rebound name whose server can't show a certificate for the host
    /// fails as `Tls`, not `RefusedAddress`; either way not a byte of the
    /// request is sent. For an app fetching URLs from untrusted input.
    /// `Net` uses no proxy, so the address is always the server's. On
    /// Windows, for now, every such request is refused.
    // ponytail: a rebound name is refused once connected, so over https
    // its server still saw the TLS ClientHello (no request, header or
    // credential); a connect of our own to the address looked up if
    // that matters.
    public_only: bool = false,
};

/// When a request is tried again (`Request.retry`): a connection that
/// couldn't be made or broke before an answer, a 408, a 429 or a 5xx.
/// Only methods that may be sent twice (GET, HEAD, PUT, DELETE,
/// OPTIONS), or any with an `Idempotency-Key` header; never a stream.
/// The wait doubles from `base_ms` to `max_ms`, each jittered to
/// between half and all of it; a `Retry-After` (seconds, or a date
/// against the answer's `Date`) is waited instead, held to `max_ms`.
/// On the frame clock (`poll`); the last try's answer is the answer.
pub const Retry = struct {
    /// Tries after the first.
    attempts: u8 = 3,
    base_ms: u32 = 500,
    max_ms: u32 = 30_000,
};

/// How a streamed body (`Request.stream`) is handed to frames.
pub const Stream = struct {
    /// Bytes read and not yet taken by a frame, past which reading
    /// pauses (backpressure: the server waits, TCP's window fills);
    /// a frame taking them lets it go on. Paused is never idle: the
    /// idle timeout waits too. Kept from `fetch` on, so at least 1 and
    /// at most `max_unread_bytes`.
    unread_bytes: u32 = 256 * 1024,
    /// The most bytes of this stream one frame's chunk holds; the rest
    /// in the next frames. At least 1.
    frame_bytes: u32 = 64 * 1024,
};

/// The most `Stream.unread_bytes` may be.
pub const max_unread_bytes = 16 * 1024 * 1024;

/// Bytes of a streamed body (`Request.stream`), in the frame's arena
/// (`Frame.chunks`): oldest first, each stream's in order.
pub const Chunk = struct {
    /// What `fetch` returned.
    id: u32,
    /// The stream's first chunk only: its status, headers and URL as
    /// they came, before any byte of the body (`body` empty).
    head: ?Response = null,
    /// The body's next bytes, decompressed; empty in a head alone.
    data: []const u8 = "",
};

/// An answer: any HTTP status, 404 and 500 included (`ok` for 2xx).
/// In the frame's arena.
pub const Response = struct {
    /// The HTTP status code (`std.http.Status` has names for them).
    status: u16,
    /// As received, in order; names as the server wrote them.
    headers: []const Header,
    /// Decompressed (gzip, deflate).
    body: []const u8,
    /// The URL that answered, after redirects.
    url: []const u8,

    /// Whether the status is a success (200–299).
    pub fn ok(r: Response) bool {
        return r.status >= 200 and r.status < 300;
    }

    /// The first header named `name` (case aside), or null.
    pub fn header(r: Response, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

/// Why no answer came.
pub const Error = error{
    /// The name wasn't found, the connection was refused, reset or cut
    /// short.
    Network,
    /// The TLS handshake failed: a certificate that isn't trusted or
    /// doesn't name the host, or no common protocol.
    Tls,
    /// A deadline in `Timeouts` passed.
    Timeout,
    /// The head or body passed `Limits`.
    TooLarge,
    /// The app cancelled it (`cancel`).
    Cancelled,
    /// `Request.public_only`: the server's address isn't public.
    RefusedAddress,
    /// More redirects than `Limits.redirects`.
    TooManyRedirects,
    /// The server's answer isn't HTTP as zui reads it: a malformed head,
    /// a redirect to nowhere, an encoding it can't decompress (zstd).
    BadResponse,
    /// A download's file couldn't be created, written, synced or put in
    /// place: no such folder, no permission, the disk full.
    File,
    /// A download's SHA-256 isn't `Download.sha256`: nothing put in place.
    Checksum,
    OutOfMemory,
};

/// A request answered (`Frame.fetched`).
pub const Fetched = struct {
    /// What `fetch` returned.
    id: u32,
    result: Error!Response,
};

/// Why `fetch` refused a request (nothing sent).
pub const FetchError = error{
    OutOfMemory,
    /// Not an absolute `http` or `https` URL.
    InvalidUrl,
    /// A header name that isn't a token, a value with CR, LF or NUL, or
    /// one zui sends itself.
    InvalidHeader,
    /// A body with a method that takes none; a `Stream` whose sizes are
    /// 0, or `unread_bytes` past `max_unread_bytes`.
    InvalidRequest,
    /// `max_requests` already in flight or unheard.
    TooManyRequests,
    /// No `Io` to run requests on (`Ui.run` sets one), or one without
    /// concurrency.
    NoIo,
    /// A download's path: empty, a NUL in it, ending in `/`, or longer
    /// than `max_path`.
    InvalidPath,
    /// A download in flight writes this path: its own (`./f` and `f`
    /// are one) or its `.part`.
    PathInUse,
};

/// What `download` asks besides its URL and path. Copied.
pub const Download = struct {
    /// Sent as `Request.headers`; `Range`, `If-Range` and
    /// `Accept-Encoding` are zui's here (`InvalidHeader`).
    headers: []const Header = &.{},
    /// The whole file's SHA-256: another is `error.Checksum`, the file
    /// not put in place and its `.part` deleted.
    sha256: ?[32]u8 = null,
    /// Keep `path.part` when it fails or is cancelled (cancel pauses it),
    /// and ask for the rest next time: only with a strong validator (an
    /// ETag, or a Last-Modified a minute older than the response's
    /// `Date`) and of the same URL after redirects, else from the start.
    resumable: bool = false,
    /// No total by default: a big file takes its time; quiet still ends it.
    timeouts: Timeouts = .{ .total_ms = null },
    /// `body_bytes` bounds the file, a resumed part included.
    limits: Limits = .{ .body_bytes = 4 << 30 },
};

/// A download answered with a status. `ok`: the file is at its path;
/// any other: nothing written to it (a resumable `.part` kept as it was).
pub const Saved = struct {
    status: u16,
    /// Bytes in the file, a resumed part included.
    size: u64,
    /// Of the whole file.
    sha256: [32]u8,
    /// Bytes kept from an earlier `.part`; 0 when started over.
    resumed: u64,
    /// After redirects, in the frame's arena.
    url: []const u8,

    /// Whether the file is in place: a 2xx with a body (not 204 or 205).
    pub fn ok(s: Saved) bool {
        return s.status >= 200 and s.status < 300 and s.status != 204 and s.status != 205;
    }
};

/// A download answered (`Frame.downloaded`).
pub const Downloaded = struct {
    /// What `download` returned.
    id: u32,
    result: Error!Saved,
};

/// A request in flight (`Frame.transfers`; downloads also in
/// `Frame.downloading`): what came and what went so far.
pub const Progress = struct {
    /// What `fetch` or `download` returned.
    id: u32,
    /// Bytes of the body received so far, as the app gets them:
    /// decompressed, a download's resumed part included (a resumed
    /// download's first frame starts partway). 0 again on each redirect
    /// and while a request waits to be tried again.
    received: u64,
    /// The whole body's size, when the server said: its `Content-Length`,
    /// unless the body is compressed (then null: what it decompresses to
    /// isn't said) or chunked; a download's whole file.
    total: ?u64,
    /// Bytes of the request's body handed to the system so far.
    sent: u64 = 0,
    /// The request body's length; null for a request without one (a GET,
    /// a download, the GET after a 303).
    send_total: ?u64 = null,
    /// A download's (`download`), not a fetch's.
    download: bool = false,

    /// `sent` of `send_total`, for an upload's `widgets.progress`; 1 for
    /// an empty body, null for a request without one.
    pub fn sentFraction(p: Progress) ?f32 {
        const t = p.send_total orelse return null;
        if (t == 0) return 1;
        return @floatCast(@as(f64, @floatFromInt(@min(p.sent, t))) / @as(f64, @floatFromInt(t)));
    }

    /// `received` of `total`, for `widgets.progress`; 1 for an empty
    /// file. Null when the total isn't known: an indeterminate bar
    /// (`progress(null)`). Either way, show `received` in a label beside
    /// the bar and give the bar the same words as its `value_text`
    /// ("3.2 MB of 10 MB", "3.2 MB received"), rounded so they change
    /// rarely: the label is for the eye, `value_text` puts them on the
    /// bar for a screen reader. Never in the bar's `label`, which names
    /// the download.
    pub fn fraction(p: Progress) ?f32 {
        const t = p.total orelse return null;
        if (t == 0) return 1;
        return @floatCast(@as(f64, @floatFromInt(@min(p.received, t))) / @as(f64, @floatFromInt(t)));
    }
};

/// How often a frame is asked while requests move (`poll`): only when
/// bytes came or went or a total came, to every window; nothing
/// animates, so reduced motion changes nothing.
pub const progress_ms = 100;
/// The longest download path.
pub const max_path = 4096 - ".part".len - 1;
/// The longest ETag or Last-Modified kept to resume with.
pub const max_validator = 512;
/// The extended attribute a resumable `.part` keeps its validator in:
/// the URL asked's tag (`urlTag`), a space, the tag of the URL it came
/// from after redirects, a space, the validator.
const xattr_name = "user.zui.resume";
const xattr_head = 2 * 33;

/// A download's side of a job.
const Save = struct {
    path: []const u8,
    part: []const u8,
    /// `path` with `.` and `..` folded away (`./f` is `f`): what
    /// `PathInUse` compares. Its own allocation.
    key: []u8 = &.{},
    resumable: bool,
    expected: ?[32]u8,
    /// The commit point, shared with `cancel`: the work moves it from
    /// `open` to `placing` just before it syncs and renames the part;
    /// a cancel that got there first (`cancelled`) leaves the
    /// destination as it was, one after it changes nothing.
    commit: std.atomic.Value(Commit) = .init(.open),
    /// The work's: the part is at `path` now.
    renamed: bool = false,
    /// The work's: the open `.part`, where it resumes from and with
    /// what, a 416 heard, the result.
    file: ?Io.File = null,
    from: u64 = 0,
    validator: [max_validator]u8 = undefined,
    validator_len: usize = 0,
    /// The tag of the URL the part came from: only a hop to it is asked
    /// the range.
    target: [32]u8 = undefined,
    restart: bool = false,
    size: u64 = 0,
    sha256: [32]u8 = @splat(0),
    resumed: u64 = 0,

    const Commit = enum(u8) { open, placing, cancelled };
};

/// A header's name and value as byte ranges of a job's `resp_text`.
const HeaderAt = struct { name: [2]usize, value: [2]usize };

/// The request state shared by the frame thread (`fetch`, `poll`,
/// `cancel`, `take`), the work and its watchdog.
const Job = struct {
    net: *Net,
    id: u32,
    /// The request's strings, one allocation, sliced below.
    owned: []u8,
    url: []const u8,
    method: Method,
    headers: []Header,
    body: ?[]u8,
    timeouts: Timeouts,
    limits: Limits,
    /// Set when the work ended, or to end it: a cancel, a deadline,
    /// `deinit`.
    stop: Io.Event = .unset,
    /// The app cancelled (`cancel`): answered `Cancelled` whatever came.
    cancelled: std.atomic.Value(bool) = .init(false),
    /// `poll` ended it on a deadline: answered `Timeout` unless it was
    /// already done.
    timed_out: std.atomic.Value(bool) = .init(false),
    /// Connected (and sent): the idle timeout applies, not connect's.
    connected: std.atomic.Value(bool) = .init(false),
    /// Moves on with every step and every part of the body: `poll` sees
    /// bytes coming.
    progress: std.atomic.Value(u64) = .init(0),
    /// `poll`'s, on the frame clock: when it started, the progress last
    /// seen and since when.
    started_ms: i64,
    seen: u64 = 0,
    /// `connected` as `poll` last saw it: a change restarts the budget.
    seen_connected: bool = false,
    since_ms: i64,
    /// Written by the work, read by the frame (`progress`): the body's
    /// bytes received and its total, the request body's bytes sent and
    /// its length; `unknown` for a total not said.
    received: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(unknown),
    sent: std.atomic.Value(u64) = .init(0),
    send_total: std.atomic.Value(u64) = .init(unknown),
    /// The counts as `progressed` last saw them.
    reported: u64 = 0,
    reported_total: u64 = unknown,
    reported_sent: u64 = 0,
    reported_send_total: u64 = unknown,
    /// What came, written by the work before it sets `stop`.
    outcome: Error!void = {},
    status: u16 = 0,
    resp_headers: std.ArrayList(HeaderAt) = .empty,
    resp_text: std.ArrayList(u8) = .empty,
    resp_body: std.ArrayList(u8) = .empty,
    final_url: std.ArrayList(u8) = .empty,
    /// A download's (`download`); null for `fetch`.
    save: ?Save = null,
    /// zui's own (`fetchOwn`): answered only through `takeOwn`.
    own: bool = false,
    /// Nobody will take its answer (`discardOwn`): destroyed as it ends,
    /// never put in `done`. Under `net.mutex`.
    discard: bool = false,
    /// A streamed body's (`Request.stream`); null for a whole one.
    stream: ?Stream = null,
    /// `Request.retry`; `tries` made after the first. In `waiting`: the
    /// wait a `Retry-After` asked (`hint_ms`), and when it ends
    /// (`due_ms`, set by `poll`).
    retry: ?Retry = null,
    tries: u8 = 0,
    /// `Request.public_only`.
    public_only: bool = false,
    hint_ms: ?u32 = null,
    due_ms: ?i64 = null,
    /// A stream's bytes read and not yet taken: `unread` of them at the
    /// start of `pending` (`Stream.unread_bytes` long, made by `fetch`).
    /// Under `net.mutex`.
    pending: []u8 = &.{},
    unread: usize = 0,
    /// The head is in `resp_*` and `final_url` (`head_ready`), and
    /// handed to a frame (`head_sent`). Under `net.mutex`.
    head_ready: bool = false,
    head_sent: bool = false,
    /// Set when a frame takes bytes: a paused stream reads on.
    room: Io.Event = .unset,
    /// Waiting for `room`: never idle.
    paused: std.atomic.Value(bool) = .init(false),

    fn destroy(job: *Job) void {
        const gpa = job.net.gpa;
        // zui's own (a sign-in's) carry device codes and tokens.
        if (job.own) {
            std.crypto.secureZero(u8, job.owned);
            std.crypto.secureZero(u8, job.resp_body.items);
        }
        gpa.free(job.owned);
        gpa.free(job.headers);
        if (job.save) |sv| gpa.free(sv.key);
        job.resp_headers.deinit(gpa);
        job.resp_text.deinit(gpa);
        job.resp_body.deinit(gpa);
        job.final_url.deinit(gpa);
        gpa.free(job.pending);
        gpa.destroy(job);
    }

    fn step(job: *Job) void {
        _ = job.progress.fetchAdd(1, .release);
    }

    /// After a count changed: the first change since `progressed` saw
    /// none wakes the loop to look.
    fn moved(job: *Job) void {
        if (job.own) return;
        if (job.net.quiet.swap(false, .acq_rel)) if (job.net.waker) |w| w.nudge();
    }

    const unknown = std.math.maxInt(u64);

    /// Nothing received or sent yet: a new hop, a try parked.
    fn resetCounts(job: *Job) void {
        job.received.store(0, .release);
        job.total.store(unknown, .release);
        job.sent.store(0, .release);
        job.send_total.store(unknown, .release);
    }
};

pub fn init(gpa: std.mem.Allocator) Net {
    return .{ .gpa = gpa };
}

/// Ends the requests in flight, waits for their tasks and frees
/// everything, answers not heard included.
pub fn deinit(net: *Net) void {
    net.release();
    sockets.deinit(net);
    for (net.sources.items) |src| src.destroy(net.gpa);
    net.sources.deinit(net.gpa);
    for (net.jobs.items) |j| j.destroy();
    for (net.done.items) |j| j.destroy();
    for (net.waiting.items) |j| j.destroy();
    net.waiting.deinit(net.gpa);
    net.jobs.deinit(net.gpa);
    net.done.deinit(net.gpa);
    net.* = undefined;
}

/// Ends the requests in flight (answered `Cancelled`), waits for their
/// tasks and lets go of `io` and the client made on it: `Ui.run` does
/// when it returns, if it gave `io`, before that `Io` can go. Answers
/// wait for the next `io`.
pub fn release(net: *Net) void {
    const io = net.io orelse return;
    {
        net.mutex.lockUncancelable(io);
        defer net.mutex.unlock(io);
        for (net.jobs.items) |j| {
            j.cancelled.store(true, .release);
            j.stop.set(io);
        }
        for (net.waiting.items) |j| {
            j.outcome = error.Cancelled;
            net.done.appendAssumeCapacity(j); // room made by fetch
        }
        net.waiting.clearRetainingCapacity();
    }
    sockets.release(net);
    net.group.await(io) catch {};
    if (net.client) |*c| c.deinit();
    net.client = null;
    net.io = null;
}

/// Starts `request` at `now_ms` (the frame clock, which `poll`'s
/// deadlines count on): returns its id at once; the answer comes from
/// `take`. Copies what it needs of `request`.
pub fn fetch(net: *Net, request: Request, now_ms: i64) FetchError!u32 {
    try check(request, false);
    return net.start(request, null, false, now_ms);
}

/// As `fetch`, for zui's own requests (a sign-in's, `SignIn.zig`):
/// answered only through `takeOwn`, never in `take`, so the app's
/// `Frame.fetched` never shows them (they carry codes and tokens).
pub fn fetchOwn(net: *Net, request: Request, now_ms: i64) FetchError!u32 {
    try check(request, false);
    return net.start(request, null, true, now_ms);
}

/// Own request `id`'s answer (`fetchOwn`) when it came, into `arena`,
/// and forgets it; null while in flight or for an id it doesn't know.
/// On out of memory it stays.
pub fn takeOwn(net: *Net, id: u32, arena: std.mem.Allocator) error{OutOfMemory}!?Fetched {
    const io = net.io orelse return null;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.done.items, 0..) |j, i| if (j.own and j.id == id) {
        if (hasAnyChunk(j)) return null; // its bytes first
        var out: Fetched = undefined;
        try answerOf(arena, j, &out);
        _ = net.done.orderedRemove(i);
        j.destroy();
        return out;
    };
    return null;
}

/// Drops own request `id`'s answer (`fetchOwn`) without copying it:
/// nothing to fail. True once nothing of it is left (answered and
/// dropped, or unknown); false while it is in flight.
pub fn dropOwn(net: *Net, id: u32) bool {
    const io = net.io orelse return true;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    return net.dropOwnLocked(id);
}

/// Ends own request `id` (`fetchOwn`) for good: an answer that came, or
/// one waiting to be tried again, dropped now; one in flight stopped and
/// destroyed as its task ends, never answered. Nothing of it is left to
/// count against `max_requests`.
pub fn discardOwn(net: *Net, id: u32) void {
    // Released (no Io): no task runs, what's left is in `done`.
    const io = net.io orelse {
        _ = net.dropOwnLocked(id);
        return;
    };
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.jobs.items) |j| if (j.own and j.id == id) {
        j.discard = true;
        j.cancelled.store(true, .release);
        j.stop.set(io);
        return;
    };
    _ = net.dropOwnLocked(id);
}

fn dropOwnLocked(net: *Net, id: u32) bool {
    for (net.done.items, 0..) |j, i| if (j.own and j.id == id) {
        _ = net.done.orderedRemove(i);
        j.destroy();
        return true;
    };
    // One waiting to be tried again has no task: gone now, never sent again.
    for (net.waiting.items, 0..) |j, i| if (j.own and j.id == id) {
        _ = net.waiting.swapRemove(i);
        j.destroy();
        return true;
    };
    for (net.jobs.items) |j| if (j.id == id) return false;
    return true;
}

/// A download's path as `PathInUse` compares it: a relative path
/// resolved against the working directory, so `f`, `./f` and `/work/f`
/// (in /work) are one; without a working directory, folded as written.
fn pathKey(gpa: std.mem.Allocator, io: Io, path: []const u8) error{OutOfMemory}![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(gpa, &.{path});
    const cwd = std.process.currentPathAlloc(io, gpa) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return std.fs.path.resolve(gpa, &.{path}),
    };
    defer gpa.free(cwd);
    return std.fs.path.resolve(gpa, &.{ cwd, path });
}

/// Starts downloading `url` to `path` (relative to the working
/// directory, or absolute) at `now_ms`: the body is written to
/// `path.part`, synced, checked and renamed to `path`, replacing what
/// was there. Returns its id at once; the answer comes from
/// `takeDownloads`, its progress from `progress`. `cancel` ends it.
pub fn download(net: *Net, url: []const u8, path: []const u8, opts: Download, now_ms: i64) FetchError!u32 {
    if (path.len == 0 or path.len > max_path or path[path.len - 1] == '/' or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const request: Request = .{ .url = url, .headers = opts.headers, .timeouts = opts.timeouts, .limits = opts.limits };
    try check(request, true);
    return net.start(request, .{ .path = path, .part = path, .resumable = opts.resumable, .expected = opts.sha256 }, false, now_ms);
}

fn start(net: *Net, request: Request, save: ?Save, own: bool, now_ms: i64) FetchError!u32 {
    const io = net.io orelse return error.NoIo;
    if (builtin.single_threaded) return error.NoIo;
    const gpa = net.gpa;
    var size: usize = request.url.len + (if (request.body) |b| b.len else 0);
    for (request.headers) |h| size += h.name.len + h.value.len;
    if (save) |sv| size += 2 * sv.path.len + ".part".len;
    const owned = try gpa.alloc(u8, size);
    errdefer gpa.free(owned);
    const headers = try gpa.alloc(Header, request.headers.len);
    errdefer gpa.free(headers);
    var at: usize = 0;
    const url = copyInto(owned, &at, request.url);
    for (headers, request.headers) |*to, from| to.* = .{ .name = copyInto(owned, &at, from.name), .value = copyInto(owned, &at, from.value) };
    const body: ?[]u8 = if (request.body) |b| copyInto(owned, &at, b) else null;
    var own_save = save;
    if (own_save) |*sv| {
        sv.path = copyInto(owned, &at, sv.path);
        const part = copyInto(owned, &at, sv.path);
        sv.part = owned[at - part.len .. at + ".part".len];
        _ = copyInto(owned, &at, ".part");
    }
    if (own_save) |*sv| sv.key = try pathKey(gpa, io, sv.path);
    errdefer if (own_save) |sv| gpa.free(sv.key);
    // A stream's room to read into: the work never allocates for it.
    const pending: []u8 = if (request.stream) |st| try gpa.alloc(u8, st.unread_bytes) else &.{};
    errdefer gpa.free(pending);
    const job = try gpa.create(Job);
    errdefer gpa.destroy(job);
    job.* = .{
        .net = net,
        .id = net.next_id,
        .owned = owned,
        .url = url,
        .method = request.method,
        .headers = headers,
        .body = body,
        .timeouts = request.timeouts,
        .limits = request.limits,
        .started_ms = now_ms,
        .since_ms = now_ms,
        .save = own_save,
        .own = own,
        .stream = request.stream,
        .pending = pending,
        .retry = request.retry,
        .public_only = request.public_only,
    };
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    if (net.jobs.items.len + net.waiting.items.len + net.done.items.len >= max_requests) return error.TooManyRequests;
    if (own_save) |sv| for (net.jobs.items) |j| if (j.save) |other| {
        if (clashes(sv.key, other.key) or clashes(other.key, sv.key)) return error.PathInUse;
    };
    // Room for its answer now: a task never allocates to hand it over.
    try net.jobs.ensureUnusedCapacity(gpa, 1);
    const all = net.jobs.items.len + net.waiting.items.len + net.done.items.len + 1;
    try net.done.ensureTotalCapacity(gpa, all);
    // And to wait, if it may be tried again: the task never allocates.
    if (request.retry != null) try net.waiting.ensureTotalCapacity(gpa, all);
    if (net.client == null) net.client = .{ .allocator = gpa, .io = io, .read_buffer_size = max_head_bytes };
    net.group.concurrent(io, watch, .{job}) catch return error.NoIo;
    net.jobs.appendAssumeCapacity(job);
    net.next_id +%= 1;
    if (net.next_id == 0) net.next_id = 1;
    return job.id;
}

/// What `listen` asks. Borrowed: `listen` copies it.
pub const Listen = struct {
    /// An absolute `http` or `https` URL serving `text/event-stream`.
    url: []const u8,
    /// Sent with every connection, as `Request.headers` (at most
    /// `max_listen_headers`); `Accept`,
    /// `Cache-Control` and `Last-Event-ID` are zui's (`InvalidHeader`).
    headers: []const Header = &.{},
    /// Per connection: no total, an idle stream (no byte, not even a
    /// comment, for a minute) taken as lost.
    timeouts: Timeouts = .{ .idle_ms = 60_000, .total_ms = null },
    /// The response head's most bytes (at most `max_head_bytes`).
    head_bytes: u32 = 16 * 1024,
    /// An event's most bytes (`sse.Parser.max_event`): past it the event
    /// is dropped and the stream reads on.
    max_event: usize = sse.default_max_event,
    /// The reconnection time until the server's `retry` field sets it
    /// (held to `min_retry_ms`..`max_backoff_ms`); connections that fail
    /// or close before an event back off from it, doubling to
    /// `max_backoff_ms`; an event starts the backoff over.
    retry_ms: u32 = 3_000,
    /// How each connection's bytes are read (backpressure).
    stream: Stream = .{},
};

/// A listen's most headers: room for zui's `Accept`, `Cache-Control`
/// and `Last-Event-ID` within `max_headers`.
pub const max_listen_headers = max_headers - 3;

/// The longest a listen waits before trying again.
pub const max_backoff_ms = 60_000;

/// The shortest reconnection time a server's `retry` sets.
pub const min_retry_ms = 500;

/// What happened to a listen (`takeEvents`, `Frame.server_events`), in
/// the frame's arena.
pub const ServerEvent = struct {
    /// What `listen` returned.
    id: u32,
    kind: Kind,
    pub const Kind = union(enum) {
        /// Connected: a 200 of `text/event-stream`.
        open,
        /// An event the server sent.
        message: sse.Message,
        /// The connection ended or couldn't be made (`err`, null when
        /// the server closed it); tried again in `in_ms`, with the last
        /// event ID.
        reconnecting: struct { err: ?Error, in_ms: u32 },
        /// Ended for good: a status other than 200 (204 is the server's
        /// "stop"), or a 200 that isn't an event stream (`BadResponse`).
        /// The listen is gone.
        closed: struct { status: u16 = 0, err: ?Error = null },
    };
};

/// A listen (`listen`): the frame thread's alone, its connection an own
/// streamed request (`fetchOwn`).
const Source = struct {
    id: u32,
    /// `url` and the headers' text, in one block.
    owned: []u8,
    headers: []Header,
    opts: Listen,
    parser: sse.Parser,
    /// The reconnection time (`retry_ms`, the server's `retry`).
    retry_ms: u32,
    /// The next wait after a failure: `retry_ms`, doubling.
    delay_ms: u32,
    state: union(enum) {
        /// The own request reading the stream; `open` once its head was.
        /// `heard` once an event came on it.
        connected: struct { job: u32, open: bool = false, heard: bool = false },
        /// Connecting again at this time (the frame clock).
        waiting: i64,
        /// Ended (`unlisten`, `closed`): its request's answer dropped once
        /// it comes, then the source goes.
        closing: u32,
    },

    fn destroy(s: *Source, gpa: std.mem.Allocator) void {
        s.parser.deinit(gpa);
        gpa.free(s.owned);
        gpa.free(s.headers);
        gpa.destroy(s);
    }
};

/// Listens to Server-Sent Events at `opts.url` from `now_ms` (the frame
/// clock): its events come from `takeEvents`, connections lost are made
/// again (`Last-Event-ID` sent), until it closes or `unlisten` ends it.
/// Refused as `fetch` refuses, at most `max_requests` at once.
// ponytail: reconnects by the reconnection time and backoff alone; no
// jitter, no network-change hints.
pub fn listen(net: *Net, opts: Listen, now_ms: i64) FetchError!u32 {
    // Room beside zui's three in each connection's request.
    if (opts.headers.len > max_listen_headers) return error.InvalidHeader;
    for (opts.headers) |h| for ([_][]const u8{ "accept", "cache-control", "last-event-id" }) |own|
        if (std.ascii.eqlIgnoreCase(h.name, own)) return error.InvalidHeader;
    try check(.{ .url = opts.url, .headers = opts.headers, .stream = opts.stream }, false);
    if (opts.head_bytes > max_head_bytes) return error.InvalidRequest;
    if (net.sources.items.len >= max_requests) return error.TooManyRequests;
    const gpa = net.gpa;
    var size: usize = opts.url.len;
    for (opts.headers) |h| size += h.name.len + h.value.len;
    const owned = try gpa.alloc(u8, size);
    errdefer gpa.free(owned);
    const headers = try gpa.alloc(Header, opts.headers.len);
    errdefer gpa.free(headers);
    var at: usize = 0;
    const url = copyInto(owned, &at, opts.url);
    for (headers, opts.headers) |*to, from| to.* = .{ .name = copyInto(owned, &at, from.name), .value = copyInto(owned, &at, from.value) };
    const s = try gpa.create(Source);
    errdefer gpa.destroy(s);
    var copy = opts;
    copy.url = url;
    copy.headers = headers;
    const retry = std.math.clamp(opts.retry_ms, 1, max_backoff_ms);
    s.* = .{ .id = 0, .owned = owned, .headers = headers, .opts = copy, .parser = .{ .max_event = @max(opts.max_event, 1) }, .retry_ms = retry, .delay_ms = retry, .state = .{ .waiting = now_ms } };
    try net.sources.ensureUnusedCapacity(gpa, 1);
    const job = try net.connect(s, now_ms);
    s.id = job; // its first request's id: unique among requests
    s.state = .{ .connected = .{ .job = job } };
    net.sources.appendAssumeCapacity(s);
    return s.id;
}

/// A source's connection: an own streamed GET, its last event ID sent.
fn connect(net: *Net, s: *Source, now_ms: i64) FetchError!u32 {
    var headers: [max_headers + 3]Header = undefined;
    const user = s.headers; // at most `max_listen_headers`
    @memcpy(headers[0..user.len], user);
    var n = user.len;
    headers[n] = .{ .name = "Accept", .value = "text/event-stream" };
    headers[n + 1] = .{ .name = "Cache-Control", .value = "no-store" };
    n += 2;
    if (s.parser.reconnect_id.items.len > 0) {
        headers[n] = .{ .name = "Last-Event-ID", .value = s.parser.reconnect_id.items };
        n += 1;
    }
    return net.fetchOwn(.{
        .url = s.opts.url,
        .headers = headers[0..n],
        .timeouts = .{ .connect_ms = s.opts.timeouts.connect_ms, .idle_ms = s.opts.timeouts.idle_ms, .total_ms = s.opts.timeouts.total_ms },
        .limits = .{ .head_bytes = s.opts.head_bytes, .body_bytes = std.math.maxInt(u64) },
        .stream = s.opts.stream,
    }, now_ms);
}

/// Ends listen `id`: no more of its events, nothing reconnects.
pub fn unlisten(net: *Net, id: u32) void {
    for (net.sources.items) |s| if (s.id == id) switch (s.state) {
        .connected => |c| {
            net.cancel(c.job);
            s.state = .{ .closing = c.job };
        },
        .waiting => s.state = .{ .closing = 0 },
        .closing => {},
    };
    net.sweepSources();
}

/// Sources whose request is gone, removed. The frame thread's.
fn sweepSources(net: *Net) void {
    var keep: usize = 0;
    for (net.sources.items) |s| {
        if (s.state == .closing and (s.state.closing == 0 or net.dropOwn(s.state.closing))) {
            s.destroy(net.gpa);
        } else {
            net.sources.items[keep] = s;
            keep += 1;
        }
    }
    net.sources.shrinkRetainingCapacity(keep);
}

/// Whether a head is an event stream's: 200, `text/event-stream`.
fn isEventStream(r: Response) bool {
    if (r.status != 200) return false;
    const ct = r.header("content-type") orelse return false;
    const mime = std.mem.trim(u8, ct[0 .. std.mem.indexOfScalar(u8, ct, ';') orelse ct.len], " \t");
    return std.ascii.eqlIgnoreCase(mime, "text/event-stream");
}

/// The listens' events since the last call at `now_ms` (the frame
/// clock), in `arena`, oldest first per listen. Reconnects are made by
/// `poll` when due. On out of memory the events not yet copied wait.
pub fn takeEvents(net: *Net, arena: std.mem.Allocator, now_ms: i64) error{OutOfMemory}![]const ServerEvent {
    var out: std.ArrayList(ServerEvent) = .empty;
    var msgs: std.ArrayList(sse.Message) = .empty;
    for (net.sources.items) |s| {
        const c = switch (s.state) {
            .connected => |*c| c,
            else => continue,
        };
        // One chunk a call (at most `Stream.frame_bytes`): the rest for
        // the next frames (`answered` says they're there).
        if (try net.peekOwnChunk(c.job, arena)) |chunk| {
            // Room for all that can come of it before any is taken: each
            // event ends a line, and the head's open or closed.
            var lines: usize = 0;
            for (chunk.data) |b| lines += @intFromBool(b == '\n' or b == '\r');
            try out.ensureUnusedCapacity(arena, lines + 1);
            msgs.clearRetainingCapacity();
            try msgs.ensureTotalCapacity(arena, lines);
            // And for their text: what they're made of (this chunk and
            // what the parser holds, a line begun in an earlier chunk too),
            // at worst three bytes a byte (U+FFFD), and the type "message"
            // each. Once taken, nothing can fail.
            const held = s.parser.data.items.len + s.parser.event.items.len + s.parser.last_id.items.len + s.parser.line.items.len;
            const room = try arena.alloc(u8, 3 * (chunk.data.len + held) + 21 * lines);
            var fixed: std.heap.FixedBufferAllocator = .init(room);
            net.commitOwnChunk(c.job, chunk.data.len);
            if (chunk.head) |h| {
                if (!isEventStream(h)) {
                    out.appendAssumeCapacity(.{ .id = s.id, .kind = .{ .closed = .{ .status = h.status, .err = if (h.status == 200) error.BadResponse else null } } });
                    net.cancel(c.job);
                    s.state = .{ .closing = c.job };
                    continue;
                }
                c.open = true;
                s.parser.restart();
                out.appendAssumeCapacity(.{ .id = s.id, .kind = .open });
            }
            // Out of memory for an event's text drops it, never more.
            s.parser.feed(net.gpa, chunk.data, fixed.allocator(), &msgs) catch {};
            for (msgs.items) |m| out.appendAssumeCapacity(.{ .id = s.id, .kind = .{ .message = m } });
            if (s.parser.retry_ms) |r| {
                s.retry_ms = std.math.clamp(r, min_retry_ms, max_backoff_ms);
                s.parser.retry_ms = null;
            }
            // An event came: the backoff starts over.
            if (msgs.items.len > 0) {
                c.heard = true;
                s.delay_ms = s.retry_ms;
            }
            continue;
        }
        if (s.state != .connected) continue;
        const got = try net.takeOwn(c.job, arena) orelse continue;
        // The connection ended: closed cleanly by the server after an
        // event (the reconnection time), else failed or closed with
        // nothing said (backing off).
        const failed: ?Error = if (got.result) |_| (if (c.open) null else error.BadResponse) else |e| e;
        const backs_off = failed != null or !c.heard;
        const in_ms = if (backs_off) s.delay_ms else s.retry_ms;
        if (backs_off) s.delay_ms = @min(s.delay_ms *| 2, max_backoff_ms);
        s.state = .{ .waiting = now_ms + in_ms };
        try out.append(arena, .{ .id = s.id, .kind = .{ .reconnecting = .{ .err = failed, .in_ms = in_ms } } });
    }
    net.sweepSources();
    return out.items;
}

/// Starts the listens whose wait is over at `now_ms`; when the next is.
fn pollSources(net: *Net, now_ms: i64) ?i64 {
    net.sweepSources();
    var next: ?i64 = null;
    for (net.sources.items) |s| if (s.state == .waiting) {
        const at = s.state.waiting;
        if (at > now_ms) {
            next = @min(next orelse at, at);
            continue;
        }
        if (net.connect(s, now_ms)) |job| {
            s.state = .{ .connected = .{ .job = job } };
        } else |e| {
            // Not started (no room, no Io): tried again after a backoff.
            log.info("event stream: not connected ({t})", .{e});
            s.state = .{ .waiting = now_ms + s.delay_ms };
            s.delay_ms = @min(s.delay_ms *| 2, max_backoff_ms);
            next = @min(next orelse s.state.waiting, s.state.waiting);
        }
    };
    return next;
}

/// Ends request or download `id`: it is answered `error.Cancelled`,
/// whatever came (an answer not taken yet included), except a download
/// already being put in place (synced, then renamed): that one goes on
/// and is answered as it ends. An id already taken, or never given,
/// does nothing.
pub fn cancel(net: *Net, id: u32) void {
    const io = net.io orelse return;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.jobs.items) |j| if (j.id == id) {
        if (!cancels(j)) return;
        j.cancelled.store(true, .release);
        j.stop.set(io);
        return;
    };
    for (net.done.items) |j| if (j.id == id) {
        if (cancels(j)) j.cancelled.store(true, .release);
        return;
    };
    for (net.waiting.items, 0..) |j, i| if (j.id == id) {
        _ = net.waiting.swapRemove(i);
        j.outcome = error.Cancelled;
        net.done.appendAssumeCapacity(j); // room made by fetch
        // No task left to wake the loop for its answer.
        if (net.waker) |w| w.nudge();
        return;
    };
}

/// Whether a download to `a` would write a file another to `b` uses:
/// the same path, or `a` is `b`'s part.
fn clashes(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b) or (a.len == b.len + ".part".len and std.mem.startsWith(u8, a, b) and std.mem.endsWith(u8, a, ".part"));
}

/// Whether a cancel still counts: a download past its commit point is
/// put in place whatever comes.
fn cancels(j: *Job) bool {
    const sv = if (j.save) |*sv| sv else return true;
    return sv.commit.cmpxchgStrong(.open, .cancelled, .acq_rel, .acquire) != .placing;
}

/// Checks the requests in flight against their timeouts at `now_ms`
/// (the frame clock) and ends those past one: answered `Timeout`, unless
/// the work finished before it could be stopped (its answer kept).
/// Returns when the next deadline is, if any: call again then. While
/// the app's requests move, that is at most `progress_ms` away
/// (`progressed`); quiet, their next change wakes the loop instead.
pub fn poll(net: *Net, now_ms: i64) ?i64 {
    var next: ?i64 = null;
    for ([_]?i64{ net.pollSources(now_ms), net.pollJobs(now_ms), sockets.poll(net, now_ms) }) |d| {
        if (d) |at| next = if (next) |n| @min(n, at) else at;
    }
    return next;
}

fn pollJobs(net: *Net, now_ms: i64) ?i64 {
    const io = net.io orelse return null;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    var next: ?i64 = null;
    // Those waiting to be tried again: their time set, else started.
    var w: usize = 0;
    while (w < net.waiting.items.len) {
        const j = net.waiting.items[w];
        const retry_at = j.due_ms orelse blk: {
            const at = now_ms + (j.hint_ms orelse backoff(j));
            j.due_ms = at;
            break :blk at;
        };
        // The whole request's time runs across its tries.
        const end: ?i64 = if (j.timeouts.total_ms) |t| j.started_ms + t else null;
        const due = @min(retry_at, end orelse retry_at);
        if (now_ms < due) {
            next = @min(next orelse due, due);
            w += 1;
            continue;
        }
        if (end != null and now_ms >= end.?) {
            _ = net.waiting.swapRemove(w);
            j.outcome = error.Timeout;
            net.done.appendAssumeCapacity(j); // room made by fetch
            // No task left to wake the loop for its answer.
            if (net.waker) |wk| wk.nudge();
            continue;
        }
        net.jobs.ensureUnusedCapacity(net.gpa, 1) catch {
            next = @min(next orelse now_ms + progress_ms, now_ms + progress_ms); // room later
            w += 1;
            continue;
        };
        _ = net.waiting.swapRemove(w);
        net.restart(j, now_ms);
    }
    for (net.jobs.items) |j| {
        if (!j.own and net.moving) {
            // The next look for progress while it moves: never now, or a
            // stall spins. Quiet, the work wakes the loop (`Job.moved`).
            const at = net.reported_ms + progress_ms;
            next = @min(next orelse std.math.maxInt(i64), if (at > now_ms) at else now_ms + progress_ms);
        }
        if (j.stop.isSet()) continue;
        // Read together: the phase and progress seen, either changed
        // restarting the budget here, so connecting's time never counts
        // against the idle timeout.
        const p = j.progress.load(.acquire);
        const c = j.connected.load(.acquire);
        if (p != j.seen or c != j.seen_connected) {
            j.seen = p;
            j.seen_connected = c;
            j.since_ms = now_ms;
        }
        // Waiting for a frame to take its bytes isn't the server's quiet.
        if (j.paused.load(.acquire)) j.since_ms = now_ms;
        const due = deadlineOf(j) orelse continue;
        if (now_ms >= due) {
            j.timed_out.store(true, .release);
            j.stop.set(io);
            continue;
        }
        next = if (next) |n| @min(n, due) else due;
    }
    return next;
}

fn deadlineOf(j: *const Job) ?i64 {
    var due: ?i64 = if (j.timeouts.total_ms) |t| j.started_ms + t else null;
    const quiet = if (j.seen_connected) j.timeouts.idle_ms else j.timeouts.connect_ms;
    if (quiet) |t| due = @min(due orelse std.math.maxInt(i64), j.since_ms + t);
    return due;
}

/// Whether an app's request moved (bytes came or went, or its total
/// came) since this last said so, at most every `progress_ms` on the
/// frame clock: a frame to show it. zui's own requests never.
pub fn progressed(net: *Net, now_ms: i64) bool {
    const io = net.io orelse return false;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    if (now_ms < net.reported_ms + progress_ms) return false;
    // Quiet first, then the counts: a change stored after this look
    // wakes the loop (`Job.moved`), one before it is seen here.
    net.quiet.store(true, .release);
    var moved = false;
    for ([_][]const *Job{ net.jobs.items, net.waiting.items }) |list| for (list) |j| if (!j.own) {
        const r = j.received.load(.acquire);
        const t = j.total.load(.acquire);
        const s = j.sent.load(.acquire);
        const st = j.send_total.load(.acquire);
        if (r != j.reported or t != j.reported_total or s != j.reported_sent or st != j.reported_send_total) moved = true;
        j.reported = r;
        j.reported_total = t;
        j.reported_sent = s;
        j.reported_send_total = st;
    };
    net.moving = moved;
    if (moved) {
        net.reported_ms = now_ms;
        net.quiet.store(false, .release); // `poll` looks again soon
    }
    return moved;
}

/// The app's requests in flight (`fetch`, `download`; those waiting to
/// be tried again at nothing), into `arena`; zui's own never. Read
/// without waiting on the work: each counter as it stands.
pub fn progress(net: *Net, arena: std.mem.Allocator) error{OutOfMemory}![]const Progress {
    const io = net.io orelse return &.{};
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    var out: std.ArrayList(Progress) = .empty;
    for ([_][]const *Job{ net.jobs.items, net.waiting.items }) |list| for (list) |j| if (!j.own) {
        const total = j.total.load(.acquire);
        const send_total = j.send_total.load(.acquire);
        try out.append(arena, .{
            .id = j.id,
            .received = j.received.load(.acquire),
            .total = if (total == Job.unknown) null else total,
            .sent = j.sent.load(.acquire),
            .send_total = if (send_total == Job.unknown) null else send_total,
            .download = j.save != null,
        });
    };
    return out.items;
}

/// Waits in real time until the requests already ending (a deadline
/// `poll` passed, a cancel, an answer in) are handed over to `take`.
/// For a stepped clock (a headless window), which would otherwise run
/// past its end before the worker hands over what the clock decided.
// ponytail: with libc linked, a name lookup can hold this up (see
// `watch`); headless tests don't resolve names.
pub fn settle(net: *Net) void {
    const io = net.io orelse return;
    while (net.ending()) io.sleep(.fromMilliseconds(1), .awake) catch return;
}

fn ending(net: *Net) bool {
    const io = net.io.?;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.jobs.items) |j| if (j.stop.isSet()) return true;
    // Sockets stopped (a deadline, a close while connecting) and not yet
    // ended: their `closed` is on its way. Open ones aren't waited for.
    for (net.web_sockets.items) |sk| if (sk.stop.isSet() and sk.state != .ended) return true;
    return false;
}

/// Whether answers wait to be taken (`take`, `takeDownloads`,
/// `takeEvents`; not zui's other own requests).
pub fn answered(net: *Net) bool {
    const io = net.io orelse return false;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    for (net.done.items) |j| if (!j.own) return true;
    for (net.jobs.items) |j| if (hasChunk(j)) return true;
    if (sockets.answeredLocked(net)) return true;
    // A listen's bytes or its connection's end (`takeEvents`).
    for (net.sources.items) |src| if (src.state == .connected) {
        const id = src.state.connected.job;
        for (net.done.items) |j| if (j.id == id) return true;
        for (net.jobs.items) |j| if (j.id == id and hasAnyChunk(j)) return true;
    };
    return false;
}

/// Whether a stream has bytes or its head for `takeChunks`: its answer
/// waits for them. Under the lock.
fn hasChunk(j: *const Job) bool {
    return hasAnyChunk(j) and !j.own;
}

/// `hasChunk` for any stream, zui's own too.
fn hasAnyChunk(j: *const Job) bool {
    return j.stream != null and !j.cancelled.load(.acquire) and ((j.head_ready and !j.head_sent) or j.unread > 0);
}

/// Whether requests are in flight.
pub fn busy(net: *Net) bool {
    const io = net.io orelse return false;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    if (net.jobs.items.len > 0 or net.waiting.items.len > 0) return true;
    for (net.web_sockets.items) |sk| if (sk.state != .ended) return true;
    return false;
}

/// The answers since the last call, oldest first, copied into `arena`
/// (bodies, headers, URLs); each taken once. On out of memory none is
/// taken: they wait for the next call.
// ponytail: bodies copied into the arena under the lock, held twice
// for a moment (64 × `body_bytes` at worst). Hand the buffers over,
// freed the frame after, if big answers show in frame times.
pub fn take(net: *Net, arena: std.mem.Allocator) error{OutOfMemory}![]const Fetched {
    const io = net.io orelse return &.{};
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    var n: usize = 0;
    for (net.done.items) |j| n += @intFromBool(j.save == null and !j.own and !hasChunk(j));
    const out = try arena.alloc(Fetched, n);
    var i: usize = 0;
    for (net.done.items) |j| if (j.save == null and !j.own and !hasChunk(j)) {
        try answerOf(arena, j, &out[i]);
        i += 1;
    };
    net.dropDone(false);
    return out;
}

/// Streamed bodies' bytes since the last call (`Request.stream`),
/// oldest first, each stream's at most `Stream.frame_bytes`, copied
/// into `arena`; each byte taken once. Taking them lets a paused
/// stream read on. A stream's answer (`take`) waits until its last
/// chunk is taken: call this first. On out of memory none is taken.
pub fn takeChunks(net: *Net, arena: std.mem.Allocator) error{OutOfMemory}![]const Chunk {
    const io = net.io orelse return &.{};
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    const lists = [_][]const *Job{ net.done.items, net.jobs.items };
    var n: usize = 0;
    for (lists) |list| for (list) |j| {
        n += @intFromBool(hasChunk(j));
    };
    if (n == 0) return &.{};
    const out = try arena.alloc(Chunk, n);
    var i: usize = 0;
    for (lists) |list| for (list) |j| if (hasChunk(j)) {
        const head: ?Response = if (j.head_sent) null else try responseOf(arena, j, "");
        out[i] = .{ .id = j.id, .head = head, .data = try arena.dupe(u8, j.pending[0..chunkLen(j)]) };
        i += 1;
    };
    // All copied: now taken.
    for (lists) |list| for (list) |j| if (hasChunk(j)) {
        const len = chunkLen(j);
        std.mem.copyForwards(u8, j.pending[0 .. j.unread - len], j.pending[len..j.unread]);
        j.unread -= len;
        j.head_sent = true;
        j.room.set(io);
    };
    // A finished stream has no task left to wake the loop: its next
    // chunk or its answer, the next turn's.
    for (net.done.items) |j| if (j.stream != null and j.head_sent) {
        if (net.waker) |w| w.nudge();
        break;
    };
    return out;
}

/// Own stream `id`'s next bytes (`fetchOwn` with a stream), copied into
/// `arena`, and its head the first time; null when nothing waits.
/// Not taken until `commitOwnChunk`: what comes of it may still fail.
fn peekOwnChunk(net: *Net, id: u32, arena: std.mem.Allocator) error{OutOfMemory}!?Chunk {
    const io = net.io orelse return null;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    const lists = [_][]const *Job{ net.done.items, net.jobs.items };
    for (lists) |list| for (list) |j| if (j.own and j.id == id and hasAnyChunk(j)) {
        const head: ?Response = if (j.head_sent) null else try responseOf(arena, j, "");
        // Only the frame's thread takes bytes: these stay first until then.
        return .{ .id = j.id, .head = head, .data = try arena.dupe(u8, j.pending[0..chunkLen(j)]) };
    };
    return null;
}

/// Takes what `peekOwnChunk` gave of own stream `id`: `len` bytes and its head.
fn commitOwnChunk(net: *Net, id: u32, len: usize) void {
    const io = net.io orelse return;
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    const lists = [_][]const *Job{ net.done.items, net.jobs.items };
    for (lists) |list| for (list) |j| if (j.own and j.id == id) {
        std.mem.copyForwards(u8, j.pending[0 .. j.unread - len], j.pending[len..j.unread]);
        j.unread -= len;
        j.head_sent = true;
        j.room.set(io);
        return;
    };
}

/// How much of a stream's unread bytes a frame takes.
fn chunkLen(j: *const Job) usize {
    return @min(j.unread, j.stream.?.frame_bytes);
}

/// The downloads answered since the last call, oldest first, into
/// `arena`; each taken once. On out of memory none is taken.
pub fn takeDownloads(net: *Net, arena: std.mem.Allocator) error{OutOfMemory}![]const Downloaded {
    const io = net.io orelse return &.{};
    net.mutex.lockUncancelable(io);
    defer net.mutex.unlock(io);
    var n: usize = 0;
    for (net.done.items) |j| n += @intFromBool(j.save != null);
    const out = try arena.alloc(Downloaded, n);
    var i: usize = 0;
    for (net.done.items) |j| if (j.save) |*sv| {
        out[i] = .{ .id = j.id, .result = if (j.cancelled.load(.acquire)) error.Cancelled else if (j.outcome) |_| .{
            .status = j.status,
            .size = sv.size,
            .sha256 = sv.sha256,
            .resumed = sv.resumed,
            .url = try arena.dupe(u8, j.final_url.items),
        } else |err| err };
        i += 1;
    };
    net.dropDone(true);
    return out;
}

/// Frees the answers taken: downloads' or requests' (not zui's own,
/// `takeOwn`'s). Under the lock.
fn dropDone(net: *Net, downloads: bool) void {
    var keep: usize = 0;
    for (net.done.items) |j| {
        if ((j.save != null) == downloads and !j.own and !hasChunk(j)) {
            j.destroy();
        } else {
            net.done.items[keep] = j;
            keep += 1;
        }
    }
    net.done.shrinkRetainingCapacity(keep);
}

fn answerOf(arena: std.mem.Allocator, j: *const Job, to: *Fetched) error{OutOfMemory}!void {
    to.id = j.id;
    if (j.cancelled.load(.acquire)) {
        to.result = error.Cancelled;
        return;
    }
    j.outcome catch |err| {
        to.result = err;
        return;
    };
    to.result = try responseOf(arena, j, j.resp_body.items);
}

/// The job's status, headers and URL with `body`, copied into `arena`.
fn responseOf(arena: std.mem.Allocator, j: *const Job, body: []const u8) error{OutOfMemory}!Response {
    const headers = try arena.alloc(Header, j.resp_headers.items.len);
    const text = try arena.dupe(u8, j.resp_text.items);
    for (headers, j.resp_headers.items) |*h, at| h.* = .{ .name = text[at.name[0]..at.name[1]], .value = text[at.value[0]..at.value[1]] };
    return .{
        .status = j.status,
        .headers = headers,
        .body = try arena.dupe(u8, body),
        .url = try arena.dupe(u8, j.final_url.items),
    };
}

fn copyInto(buf: []u8, at: *usize, s: []const u8) []u8 {
    @memcpy(buf[at.*..][0..s.len], s);
    defer at.* += s.len;
    return buf[at.*..][0..s.len];
}

fn check(request: Request, download_: bool) FetchError!void {
    if (request.url.len > max_url) return error.InvalidUrl;
    if (std.mem.indexOfAny(u8, request.url, "\r\n\x00 \t") != null) return error.InvalidUrl;
    const uri = std.Uri.parse(request.url) catch return error.InvalidUrl;
    if (!isWeb(uri.scheme) or uri.host == null or uri.host.?.isEmpty()) return error.InvalidUrl;
    if (request.headers.len > max_headers) return error.InvalidHeader;
    for (request.headers) |h| {
        if (h.name.len == 0) return error.InvalidHeader;
        for (h.name) |c| if (!isTokenChar(c)) return error.InvalidHeader;
        if (std.mem.indexOfAny(u8, h.value, "\r\n\x00") != null) return error.InvalidHeader;
        for ([_][]const u8{ "content-length", "transfer-encoding", "host", "connection" }) |own|
            if (std.ascii.eqlIgnoreCase(h.name, own)) return error.InvalidHeader;
        if (download_) for ([_][]const u8{ "range", "if-range", "accept-encoding" }) |own|
            if (std.ascii.eqlIgnoreCase(h.name, own)) return error.InvalidHeader;
    }
    if (request.body != null and !request.method.requestHasBody()) return error.InvalidRequest;
    if (request.stream) |st| if (st.unread_bytes == 0 or st.frame_bytes == 0 or st.unread_bytes > max_unread_bytes) return error.InvalidRequest;
    if (request.retry != null) {
        // A stream's bytes are the app's as they come: none twice.
        if (request.stream != null) return error.InvalidRequest;
        const keyed = for (request.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "idempotency-key")) break true;
        } else false;
        if (!keyed and !idempotent(request.method)) return error.InvalidRequest;
    }
}

/// Methods that may be sent twice (RFC 9110 §9.2.2), CONNECT and TRACE aside.
fn idempotent(m: Method) bool {
    return switch (m) {
        .GET, .HEAD, .PUT, .DELETE, .OPTIONS => true,
        else => false,
    };
}

fn isWeb(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "https");
}

/// RFC 9110 §5.6.2's tchar.
pub fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

/// The watchdog: starts the work, waits until it ends or must end (a
/// cancel, a deadline, `deinit`), ends it, and hands the answer over.
/// Never on the frame thread: with libc linked, a name lookup can't be
/// interrupted, and ending it waits for that.
// ponytail: with libc linked (getaddrinfo), a cancelled or timed-out
// request is answered only when its name lookup returns, and `deinit`
// waits for it. Lift when std resolves with getaddrinfo_a/gai_cancel.
fn watch(job: *Job) void {
    const net = job.net;
    const io = net.io.?;
    var work = io.concurrent(perform, .{job}) catch {
        log.info("request {d}: no thread to run it on", .{job.id});
        job.outcome = error.Network;
        net.finish(job);
        return;
    };
    job.stop.waitUncancelable(io);
    work.cancel(io); // done: nothing; else interrupted where it blocks
    if (job.timed_out.load(.acquire)) job.outcome catch {
        job.outcome = error.Timeout; // cut short: its own error is how the cut looked
    };
    if (job.cancelled.load(.acquire)) job.outcome = error.Cancelled; // never once placing (`cancels`)
    net.finish(job);
}

fn finish(net: *Net, job: *Job) void {
    const io = net.io.?;
    var id: u32 = undefined;
    var outcome: Error!void = undefined;
    {
        net.mutex.lockUncancelable(io);
        defer net.mutex.unlock(io);
        const i = std.mem.indexOfScalar(*Job, net.jobs.items, job).?; // put there by fetch
        _ = net.jobs.orderedRemove(i);
        if (job.discard) {
            job.destroy(); // nobody takes it (`discardOwn`)
            return;
        }
        if (retries(job)) {
            job.resetCounts(); // listed at nothing while it waits
            job.hint_ms = retryAfter(job);
            job.due_ms = null;
            net.waiting.appendAssumeCapacity(job); // room made by fetch
            log.info("request {d}: tried again ({d} of {d})", .{ job.id, job.tries + 1, job.retry.?.attempts });
            if (net.waker) |w| w.nudge(); // `poll` sets its time
            return;
        }
        // Logged from copies: once in `done`, `take` may free it.
        id = job.id;
        outcome = job.outcome;
        net.done.appendAssumeCapacity(job); // room made by fetch
    }
    // Its id and error only: URLs and headers carry tokens.
    if (outcome) |_| {} else |err| log.info("request {d} failed: {t}", .{ id, err });
    if (net.waker) |w| w.nudge();
}

/// Whether `job`, just ended, is tried again (`Request.retry`).
fn retries(job: *const Job) bool {
    const r = job.retry orelse return false;
    if (job.tries >= r.attempts or job.cancelled.load(.acquire)) return false;
    if (job.outcome) |_| {
        return job.status == 408 or job.status == 429 or (job.status >= 500 and job.status <= 599);
    } else |err| return switch (err) {
        error.Network => true,
        // Connecting took too long: no byte of it was answered.
        error.Timeout => !job.connected.load(.acquire),
        else => false,
    };
}

/// A `Retry-After` answer's wait in ms (RFC 9110 §10.2.3): seconds, or
/// a date less the answer's `Date`; held to `max_ms`. Null for none, or
/// one that doesn't read.
fn retryAfter(job: *const Job) ?u32 {
    const max = job.retry.?.max_ms;
    var after: ?[]const u8 = null;
    var date: ?[]const u8 = null;
    for (job.resp_headers.items) |h| {
        const name = job.resp_text.items[h.name[0]..h.name[1]];
        const value = std.mem.trim(u8, job.resp_text.items[h.value[0]..h.value[1]], " \t");
        if (std.ascii.eqlIgnoreCase(name, "retry-after")) after = value;
        if (std.ascii.eqlIgnoreCase(name, "date")) date = value;
    }
    const a = after orelse return null;
    if (decimal(a)) |secs| return @intCast(@min(secs *| 1000, max));
    const at = httpDate(a) orelse return null;
    const now = httpDate(date orelse return null) orelse return null;
    if (at <= now) return 0;
    return @intCast(@min(@as(u64, @intCast(at - now)) *| 1000, max));
}

/// The wait before try `job.tries + 1`: doubling from `base_ms`, held
/// to `max_ms`, then jittered to between half and all of it.
fn backoff(job: *const Job) u32 {
    const r = job.retry.?;
    const shift: u6 = @intCast(@min(job.tries, 31));
    const full: u32 = @intCast(@min(@as(u64, r.base_ms) << shift, r.max_ms));
    // ponytail: jitter from the job's id and try, not a random source:
    // enough to spread an app's requests apart, the same for every run.
    var x: u64 = (@as(u64, job.id) << 8 | job.tries) +% 0x9e3779b97f4a7c15;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    x ^= x >> 31;
    const half = full / 2;
    return half + @as(u32, @intCast(x % (@as(u64, full - half) + 1)));
}

/// `job`, out of `waiting`, sent again at `now_ms`. Under the lock.
fn restart(net: *Net, job: *Job, now_ms: i64) void {
    const io = net.io.?;
    job.tries += 1;
    job.hint_ms = null;
    job.due_ms = null;
    job.stop = .unset;
    job.timed_out.store(false, .release);
    job.connected.store(false, .release);
    job.progress.store(0, .release);
    job.seen = 0;
    job.seen_connected = false;
    // `started_ms` kept: the total runs from `fetch`.
    job.since_ms = now_ms;
    job.outcome = {};
    job.status = 0;
    job.resp_headers.clearRetainingCapacity();
    job.resp_text.clearRetainingCapacity();
    job.resp_body.clearRetainingCapacity();
    job.final_url.clearRetainingCapacity();
    net.jobs.appendAssumeCapacity(job); // room made by `poll`
    net.group.concurrent(io, watch, .{job}) catch {
        _ = net.jobs.pop();
        job.outcome = error.Network;
        net.done.appendAssumeCapacity(job); // room made by fetch
        if (net.waker) |w| w.nudge();
    };
}

/// The work: the request and its redirects, the answer into `job`.
fn perform(job: *Job) void {
    job.outcome = if (job.save) |*sv| saveFile(job, sv) else exchange(job, &.{});
    job.stop.set(job.net.io.?);
}

/// A download's work: the `.part` opened (its resume read), the
/// exchange, a 416 asked once more without a range, then the part
/// closed and, unless it is to resume, deleted.
fn saveFile(job: *Job, sv: *Save) Error!void {
    const io = job.net.io.?;
    const cwd = Io.Dir.cwd();
    // ponytail: `.part` is opened following a symlink, and `PathInUse`
    // compares paths, not files (`f`, `./f` and its absolute path are
    // one, but a link to it differs): fine in the user's own folders.
    // No-follow opens and real paths if downloads go to folders others
    // write to.
    sv.file = cwd.createFile(io, sv.part, .{ .read = true, .truncate = false }) catch |err| {
        log.info("download {d}: no file: {t}", .{ job.id, err });
        return error.File;
    };
    defer {
        // Cancel or not, the part is closed and, unless kept, deleted.
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        sv.file.?.close(io);
        sv.file = null;
        const keep = sv.resumable and if (job.outcome) |_| true else |err| err != error.Checksum;
        if (!keep and !sv.renamed) cwd.deleteFile(io, sv.part) catch {};
    }
    if (sv.resumable) readResume(job, sv);
    var range_buf: [32]u8 = undefined;
    for (0..2) |_| {
        var added: [2]Header = undefined;
        var n: usize = 0;
        if (sv.from > 0) {
            added[0] = .{ .name = "Range", .value = std.fmt.bufPrint(&range_buf, "bytes={d}-", .{sv.from}) catch unreachable };
            added[1] = .{ .name = "If-Range", .value = sv.validator[0..sv.validator_len] };
            n = 2;
        }
        sv.restart = false;
        job.status = 0;
        job.final_url.clearRetainingCapacity();
        job.resp_text.clearRetainingCapacity();
        job.resp_headers.clearRetainingCapacity();
        const result = exchange(job, added[0..n]);
        job.outcome = result; // what the cleanup above goes by
        if (!sv.restart) return result;
        sv.from = 0; // a 416: the part as good as gone
    }
    return error.BadResponse; // a 416 to a request without a range
}

/// Where a resumable `.part` picks up: its size, when its extended
/// attribute names this URL and a validator to send. Anything else (no
/// attribute, another URL's, one that isn't ours) starts over.
// ponytail: the validator lives in a Linux user xattr; other systems and
// filesystems without user xattrs start over. A sidecar file (or NTFS
// streams, macOS xattrs) when downloads resume elsewhere.
fn readResume(job: *Job, sv: *Save) void {
    if (builtin.os.tag != .linux) return;
    const io = job.net.io.?;
    const size = sv.file.?.length(io) catch return;
    if (size == 0) return;
    var buf: [xattr_head + max_validator]u8 = undefined;
    const rc = std.os.linux.fgetxattr(sv.file.?.handle, xattr_name, &buf, buf.len);
    if (std.os.linux.errno(rc) != .SUCCESS) return;
    const got = buf[0..rc];
    if (got.len <= xattr_head or got[32] != ' ' or got[65] != ' ') return;
    var hash: [32]u8 = undefined;
    if (!std.mem.eql(u8, got[0..32], &urlTag(job.url, &hash))) return;
    for (got[33..65]) |c| if (std.fmt.charToDigit(c, 16) catch null == null) return;
    const v = got[xattr_head..];
    if (!validValidator(v)) return;
    @memcpy(sv.validator[0..v.len], v);
    sv.validator_len = v.len;
    sv.target = got[33..65].*;
    sv.from = size;
}

/// The first 16 bytes of `url`'s SHA-256, in hex: which URL a part is
/// of, the URL itself (and its tokens) never written down.
fn urlTag(url: []const u8, hash: *[32]u8) [32]u8 {
    std.crypto.hash.sha2.Sha256.hash(url, hash, .{});
    return std.fmt.bytesToHex(hash[0..16].*, .lower);
}

/// A validator to send back in `If-Range`: a strong ETag or a date, as
/// a header value (printable, no leading space), at most `max_validator`.
fn validValidator(v: []const u8) bool {
    if (v.len == 0 or v.len > max_validator or v[0] == ' ') return false;
    if (std.mem.startsWith(u8, v, "W/")) return false; // weak: never for If-Range (RFC 9110 §13.1.5)
    for (v) |c| if (c < ' ' or c > '~') return false;
    return true;
}

/// A strong entity-tag as RFC 9110 §8.8.3 writes one: `"..."`, quoted,
/// no `W/`, etagc inside (no `"`, controls or space; obs-text refused
/// too, as `validValidator` takes ASCII only). Anything else, an
/// unquoted date among them, is no ETag to resume with.
fn strongEtag(v: []const u8) bool {
    if (v.len < 2 or v[0] != '"' or v[v.len - 1] != '"' or !validValidator(v)) return false;
    for (v[1 .. v.len - 1]) |c| if (c == '"' or c == ' ') return false;
    return true;
}

/// Writes (or removes) the `.part`'s validator for the response being
/// saved, with the URL it came from (`job.final_url`): its strong ETag,
/// else its Last-Modified when that is strong too (RFC 9110 §8.8.2.2:
/// `Date` a minute or more after it). Nothing else goes in `If-Range`
/// (§13.1.5): without either, the next download starts over.
fn writeResume(job: *Job, sv: *Save, head: http.Client.Response.Head) void {
    if (builtin.os.tag != .linux) return;
    const fd = sv.file.?.handle;
    var etag: ?[]const u8 = null;
    var modified: ?[]const u8 = null;
    var date: ?[]const u8 = null;
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "etag")) etag = h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "last-modified")) modified = h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "date")) date = h.value;
    }
    const strong_date = if (modified) |m| if (date) |d| strongDate(m, d) else false else false;
    const v = if (etag != null and strongEtag(etag.?)) etag.? else if (etag == null and strong_date and validValidator(modified.?)) modified.? else {
        _ = std.os.linux.fremovexattr(fd, xattr_name);
        return;
    };
    var buf: [xattr_head + max_validator]u8 = undefined;
    var hash: [32]u8 = undefined;
    buf[0..32].* = urlTag(job.url, &hash);
    buf[32] = ' ';
    buf[33..65].* = urlTag(job.final_url.items, &hash);
    buf[65] = ' ';
    @memcpy(buf[xattr_head..][0..v.len], v);
    const rc = std.os.linux.fsetxattr(fd, xattr_name, &buf, xattr_head + v.len, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) {
        _ = std.os.linux.fremovexattr(fd, xattr_name); // not the last file's validator
        log.info("download {d}: can't keep what resumes it: {t}", .{ job.id, std.os.linux.errno(rc) });
    }
}

/// Whether `Last-Modified: modified` is a strong validator, as RFC 9110
/// §8.8.2.2 lets a client take it: `Date: date` at least 60 s later.
/// Both IMF-fixdate; the obsolete forms (and anything else) aren't.
fn strongDate(modified: []const u8, date: []const u8) bool {
    const m = httpDate(modified) orelse return false;
    const d = httpDate(date) orelse return false;
    return d - m >= 60;
}

/// An IMF-fixdate (RFC 9110 §5.6.7), `Sun, 06 Nov 1994 08:49:37 GMT`,
/// as seconds since 1970; null when it isn't one.
fn httpDate(text: []const u8) ?i64 {
    if (text.len != 29 or !std.mem.eql(u8, text[3..5], ", ") or text[7] != ' ' or text[11] != ' ' or text[16] != ' ' or
        text[19] != ':' or text[22] != ':' or !std.mem.eql(u8, text[25..], " GMT")) return null;
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const month = for (0..12) |i| {
        if (std.mem.eql(u8, text[8..11], months[3 * i ..][0..3])) break i + 1;
    } else return null;
    const day = decimal(text[5..7]) orelse return null;
    const year = decimal(text[12..16]) orelse return null;
    const h = decimal(text[17..19]) orelse return null;
    const min = decimal(text[20..22]) orelse return null;
    const sec = decimal(text[23..25]) orelse return null;
    if (h > 23 or min > 59 or sec > 60) return null;
    const date = PlainDate.from(@intCast(year), @intCast(month), @intCast(day), .reject) catch return null;
    return @as(i64, date.epochDays()) * 86400 + @as(i64, @intCast(h * 3600 + min * 60 + sec));
}

/// A 206's `Content-Range: bytes first-last/complete` (RFC 9110
/// §14.4), `complete` null for `*`; null when it isn't one.
fn contentRange(value: []const u8) ?struct { first: u64, last: u64, complete: ?u64 } {
    // Range units are case-insensitive (RFC 9110 §14.1).
    const rest = if (value.len >= 6 and std.ascii.eqlIgnoreCase(value[0..6], "bytes ")) value[6..] else return null;
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash < dash) return null;
    const first = decimal(rest[0..dash]) orelse return null;
    const last = decimal(rest[dash + 1 .. slash]) orelse return null;
    const complete: ?u64 = if (std.mem.eql(u8, rest[slash + 1 ..], "*")) null else decimal(rest[slash + 1 ..]) orelse return null;
    if (last < first) return null;
    if (complete) |c| if (c <= last) return null;
    return .{ .first = first, .last = last, .complete = complete };
}

/// 1*DIGIT as a u64; null past it.
fn decimal(text: []const u8) ?u64 {
    if (text.len == 0 or text.len > 19) return null;
    for (text) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// Saves a download's answer to its `.part`: a 206 appended where the
/// part ends (only the range asked for), any other 2xx from the start;
/// then synced, checked and put in place. Other statuses write nothing.
fn writeFile(job: *Job, sv: *Save, req: *http.Client.Request, head: http.Client.Response.Head, status: u16) Error!void {
    const io = job.net.io.?;
    const file = sv.file.?;
    if (status == 416 and sv.from > 0) {
        sv.restart = true;
        return closeUnread(req);
    }
    // A 204 or 205 has no body, whatever its head says (RFC 9112 §6.3):
    // nothing to save.
    if (status < 200 or status >= 300 or status == 204 or status == 205) return closeUnread(req);
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    var base: u64 = 0;
    var expect_len: ?u64 = null;
    var total: ?u64 = null;
    if (status == 206) {
        // Only the rest of this part, of this file.
        if (sv.from == 0) return error.BadResponse;
        errdefer forgetResume(sv); // the same Range would fail the same way
        const value = headerValue(head, "content-range") orelse return error.BadResponse;
        const r = contentRange(value) orelse return error.BadResponse;
        if (r.first != sv.from) return error.BadResponse;
        // It must say it reaches the file's end: `*` (length unknown)
        // doesn't, and a part that ends early would be taken whole.
        if (r.complete != r.last + 1) return error.BadResponse;
        expect_len = r.last - r.first + 1;
        if (head.content_length) |n| if (n != expect_len.?) return error.BadResponse;
        base = sv.from;
        total = r.last + 1;
        if (total.? > job.limits.body_bytes) return error.TooLarge;
        // The part's bytes into the hash: the checksum is the whole file's.
        var buf: [64 * 1024]u8 = undefined;
        var at: u64 = 0;
        while (at < base) {
            const want: usize = @intCast(@min(buf.len, base - at));
            const n = file.readPositionalAll(io, buf[0..want], at) catch return error.File;
            if (n != want) return error.File;
            hasher.update(buf[0..n]);
            at += n;
            job.step();
        }
        sv.resumed = base;
    } else {
        total = head.content_length;
        if (total) |t| if (t > job.limits.body_bytes) return error.TooLarge;
        file.setLength(io, 0) catch return error.File;
        if (sv.resumable) writeResume(job, sv, head);
    }
    job.total.store(total orelse Job.unknown, .release);
    job.received.store(base, .release);
    job.moved();
    var file_buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(io, &file_buf);
    fw.pos = base;
    var hash_buf: [256]u8 = undefined;
    var hashed: Io.Writer.Hashed(std.crypto.hash.sha2.Sha256) = .initHasher(&fw.interface, hasher, &hash_buf);
    const room = job.limits.body_bytes -| base;
    const n = readBody(job, req, head, &hashed.writer, base, @min(room, expect_len orelse room), false) catch |err| {
        // What came is kept, a range's too: cut short or cancelled, a
        // resumable part picks up after it, with the same validator. A
        // range longer than it said: the part as it was, and the next
        // time from the start (the same Range would fail the same way).
        hashed.writer.flush() catch {};
        fw.interface.flush() catch {};
        if (expect_len) |l| if (err == error.TooLarge and l < room) {
            forgetResume(sv);
            file.setLength(io, base) catch {};
            return error.BadResponse;
        };
        return if (err == error.WriteFailed) fileError(job, &fw) else @errorCast(err);
    };
    hashed.writer.flush() catch return fileError(job, &fw);
    fw.interface.flush() catch return fileError(job, &fw);
    if (expect_len) |l| if (n != l) {
        forgetResume(sv);
        file.setLength(io, base) catch {};
        return error.BadResponse;
    };
    // In place, cancel or not: synced first, so a crash leaves the old
    // file or the new, never half of one.
    // ponytail: the folder isn't synced after the rename (as Settings):
    // a crash just after may bring back the old file. Sync it if apps
    // count on the rename surviving.
    if (builtin.is_test) if (job.net.test_before_commit) |look| look(job.net, job.id);
    // The commit point: a cancel before it leaves the destination alone.
    if (sv.commit.cmpxchgStrong(.open, .placing, .acq_rel, .acquire) != null) return error.Cancelled;
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    file.sync(io) catch return error.File;
    sv.size = base + n;
    sv.sha256 = hashed.hasher.finalResult();
    if (sv.expected) |e| if (!std.mem.eql(u8, &e, &sv.sha256)) return error.Checksum;
    Io.Dir.cwd().rename(sv.part, Io.Dir.cwd(), sv.path, io) catch |err| {
        log.info("download {d}: can't put the file in place: {t}", .{ job.id, err });
        return error.File;
    };
    sv.renamed = true;
}

/// The part no longer resumes: the next download asks for all of it.
fn forgetResume(sv: *Save) void {
    if (builtin.os.tag == .linux) _ = std.os.linux.fremovexattr(sv.file.?.handle, xattr_name);
}

fn fileError(job: *Job, fw: *Io.File.Writer) Error {
    log.info("download {d}: can't write: {t}", .{ job.id, fw.err orelse error.Unexpected });
    return error.File;
}

/// An answer whose body isn't read: the connection closes.
fn closeUnread(req: *http.Client.Request) void {
    if (req.connection) |c| c.closing = true;
    req.reader.state = .ready;
}

fn headerValue(head: http.Client.Response.Head, name: []const u8) ?[]const u8 {
    var it = head.iterateHeaders();
    while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

/// Whether `a` is an address on the internet at large (#1015), by
/// IANA's special-purpose registries: IPv4 but loopback, unspecified,
/// private, link-local, shared (CGNAT), the IETF's and documentation
/// blocks, benchmarking, 6to4 relays, multicast, reserved and broadcast;
/// IPv6 only global unicast (2000::/3) but Teredo and the IETF's block
/// (2001::/23) and documentation (2001:db8::/32, 3fff::/20), and forms
/// carrying an IPv4 address (mapped, compatible, NAT64's 64:ff9b::/96,
/// 6to4's 2002::/16) by that address.
pub fn isPublic(a: std.Io.net.IpAddress) bool {
    return switch (a) {
        .ip4 => |v| public4(v.bytes),
        .ip6 => |v| public6(v.bytes),
    };
}

fn public4(b: [4]u8) bool {
    return !(b[0] == 0 or // "this network", 0.0.0.0
        b[0] == 10 or
        b[0] == 127 or
        (b[0] == 100 and b[1] & 0xc0 == 64) or // 100.64/10
        (b[0] == 169 and b[1] == 254) or
        (b[0] == 172 and b[1] & 0xf0 == 16) or // 172.16/12
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 192 and b[1] == 0 and (b[2] == 0 or b[2] == 2)) or // IETF, documentation
        (b[0] == 192 and b[1] == 88 and b[2] == 99) or // 6to4 relays
        (b[0] == 198 and b[1] & 0xfe == 18) or // benchmarking 198.18/15
        (b[0] == 198 and b[1] == 51 and b[2] == 100) or
        (b[0] == 203 and b[1] == 0 and b[2] == 113) or
        b[0] >= 224); // multicast 224/4, reserved 240/4, broadcast
}

fn public6(b: [16]u8) bool {
    const zero10 = std.mem.allEqual(u8, b[0..10], 0);
    // IPv4-mapped (::ffff:a.b.c.d) and compatible (::a.b.c.d, :: and ::1
    // among them), and NAT64's well-known prefix: the IPv4 address decides.
    if (zero10 and ((b[10] == 0xff and b[11] == 0xff) or (b[10] == 0 and b[11] == 0))) return public4(b[12..16].*);
    if (std.mem.eql(u8, b[0..12], &.{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 })) return public4(b[12..16].*);
    if (b[0] & 0xe0 != 0x20) return false; // global unicast 2000::/3 only
    if (b[0] == 0x20 and b[1] == 0x02) return public4(b[2..6].*); // 6to4
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] < 2) return false; // 2001::/23, Teredo in it
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0d and b[3] == 0xb8) return false;
    return !(b[0] == 0x3f and b[1] == 0xff and b[2] & 0xf0 == 0); // 3fff::/20
}

/// Refuses `uri`'s host (`Request.public_only`) when it is, or a lookup
/// of it gives, an address `net.allowed` refuses: before connecting, so
/// such a server never hears from us. A name may answer otherwise the
/// second time (DNS rebinding): on Linux the connection's own address is
/// checked again once made (`peerOf`); on Windows, where std's sockets
/// are AFD handles Winsock's getpeername can't read, the connection is
/// made to the address returned here (`pinned`), the first looked up.
fn vetHost(net: *Net, uri: std.Uri) Error!std.Io.net.IpAddress {
    const io = net.io.?;
    const HostName = std.Io.net.HostName;
    var buf: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &buf) catch return error.BadResponse;
    const port = uri.port orelse @as(u16, if (isHttps(uri)) 443 else 80);
    // lookup never blocks on a queue of 16 or more.
    var results: [32]HostName.LookupResult = undefined;
    var queue: Io.Queue(HostName.LookupResult) = .init(&results);
    host.lookup(io, &queue, .{ .port = port }) catch |err| switch (err) {
        error.Canceled => return error.Cancelled,
        else => return error.Network,
    };
    var first: ?std.Io.net.IpAddress = null;
    while (queue.getOne(io)) |found| switch (found) {
        .address => |a| {
            if (!net.allowed(a)) return error.RefusedAddress;
            if (first == null) first = a;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Cancelled,
        error.Closed => {},
    }
    return first orelse error.Network;
}

/// A connection to `addr`, the address `vetHost` checked, for `uri`: TLS
/// names `uri`'s host (SNI, the certificate), the connection the address
/// alone. The system's certificates are read first, as `request` would,
/// since its connection is made here, before it. Windows' `public_only`.
// ponytail: the first address looked up, not raced (happy eyeballs) as
// std's own connect does; race the vetted ones if a host's first is down.
fn pinned(client: *http.Client, io: Io, uri: std.Uri, addr: std.Io.net.IpAddress) Error!*http.Client.Connection {
    const HostName = std.Io.net.HostName;
    var name_buf: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &name_buf) catch return error.BadResponse;
    // The address as a literal: std's lookup reads one without DNS. Not a
    // valid host name for IPv6 (its colons), so made as is.
    var lit_buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&lit_buf);
    switch (addr) {
        .ip4 => |a| w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }) catch unreachable,
        .ip6 => |a| for (0..8) |i| w.print("{s}{x}", .{ if (i == 0) "" else ":", std.mem.readInt(u16, a.bytes[i * 2 ..][0..2], .big) }) catch unreachable,
    }
    const https = isHttps(uri);
    if (https and !caLoaded(client, io)) {
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(client.allocator);
        const now = Io.Clock.real.now(io);
        bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
            error.Canceled => return error.Cancelled,
            else => return error.Tls,
        };
        client.ca_bundle_lock.lock(io) catch return error.Cancelled;
        defer client.ca_bundle_lock.unlock(io);
        client.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
    }
    const port = uri.port orelse @as(u16, if (https) 443 else 80);
    return client.connectTcpOptions(.{
        .host = .{ .bytes = w.buffered() },
        .port = port,
        .protocol = if (https) .tls else .plain,
        .proxied_host = host,
        .proxied_port = port,
    }) catch |err| switch (err) {
        error.Canceled => error.Cancelled,
        error.OutOfMemory => error.OutOfMemory,
        error.TlsInitializationFailed => error.Tls,
        else => error.Network,
    };
}

/// The address `conn`'s socket is connected to, as the system says;
/// null when it can't say.
fn peerOf(conn: *http.Client.Connection) ?std.Io.net.IpAddress {
    const Threaded = std.Io.Threaded;
    var storage: Threaded.PosixAddress = undefined;
    var len: std.posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    std.posix.getpeername(conn.stream_reader.stream.socket.handle, &storage.any, &len) catch return null;
    return Threaded.addressFromPosix(&storage);
}

/// The request and its redirects; `added` headers sent on each hop.
fn exchange(job: *Job, added: []const Header) Error!void {
    const net = job.net;
    const gpa = net.gpa;
    const client = &net.client.?; // made by fetch
    var url: std.ArrayList(u8) = .empty;
    defer url.deinit(gpa);
    try url.appendSlice(gpa, job.url);
    var method = job.method;
    var body = job.body;
    // Credentials go only while every hop stayed on the first origin.
    var private = true;
    // The body's headers go with the body (fetch's redirect step 11).
    var body_headers = true;
    var hops: u8 = 0;
    var extra: std.ArrayList(Header) = .empty;
    defer extra.deinit(gpa);
    while (true) {
        // The scheme is case-insensitive (RFC 3986 §3.1); std's client
        // knows it only lowercased.
        if (std.mem.indexOfScalar(u8, url.items, ':')) |colon| _ = std.ascii.lowerString(url.items[0..colon], url.items[0..colon]);
        const uri = std.Uri.parse(url.items) catch return error.BadResponse;
        var own: http.Client.Request.Headers = .{ .authorization = .omit };
        extra.clearRetainingCapacity();
        for (job.headers) |h| {
            if (!private and isPrivate(h.name)) continue;
            if (!body_headers and isBodyHeader(h.name)) continue;
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                own.user_agent = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) {
                own.accept_encoding = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                own.content_type = .{ .override = h.value };
            } else try extra.append(gpa, h);
        }
        // A resume's range goes only to the URL its part came from:
        // another target, though its validator matched, is another file.
        if (job.save) |*sv| {
            var hash: [32]u8 = undefined;
            if (std.mem.eql(u8, &sv.target, &urlTag(url.items, &hash))) try extra.appendSlice(gpa, added);
        } else try extra.appendSlice(gpa, added);
        // A download is saved as sent: what a server compresses anyway
        // stays compressed, as curl saves it.
        if (job.save != null) own.accept_encoding = .{ .override = "identity" };
        job.connected.store(false, .release);
        // Each hop's counts its own: a redirect's body isn't the answer's.
        job.resetCounts();
        if (method.requestHasBody()) job.send_total.store(if (body) |b| b.len else 0, .release);
        job.moved();
        job.step();
        // The first HTTPS request reads the system's certificates. Two
        // at once would each read them and swap them in under the
        // other's handshake (std's Client frees the old set): the first
        // goes alone.
        const vetted: ?std.Io.net.IpAddress = if (job.public_only) try vetHost(net, uri) else null;
        const lone = isHttps(uri) and !caLoaded(client, net.io.?);
        if (lone) net.ca_mutex.lock(net.io.?) catch return error.Network;
        const conn: ?*http.Client.Connection = if (builtin.os.tag == .windows and vetted != null)
            pinned(client, net.io.?, uri, vetted.?) catch |err| {
                if (lone) net.ca_mutex.unlock(net.io.?);
                return err;
            }
        else
            null;
        var req = client.request(method, uri, .{
            .connection = conn,
            .redirect_behavior = .unhandled,
            // ponytail: a connection per request, closed after it: no
            // stale pooled connection to fail on, no framing left over
            // for the next. Keep-alive with one retry on a reused
            // connection (RFC 9112 §9.3.1) if apps fetch in bursts.
            .keep_alive = false,
            .headers = own,
            .extra_headers = extra.items,
        }) catch |err| {
            if (conn) |c| {
                c.closing = true;
                client.connection_pool.release(c, net.io.?);
            }
            if (lone) net.ca_mutex.unlock(net.io.?);
            return connectError(err);
        };
        if (lone) net.ca_mutex.unlock(net.io.?);
        defer req.deinit();
        // Anything cut short: the connection closes rather than reading
        // on to reuse it (`deinit` would drain the body, unbounded).
        errdefer if (req.connection) |c| {
            c.closing = true;
        };
        if (job.public_only and builtin.os.tag != .windows) {
            const peer = peerOf(req.connection.?) orelse return error.RefusedAddress;
            if (!net.allowed(peer)) return error.RefusedAddress;
        }
        req.reader.max_head_len = @min(job.limits.head_bytes, max_head_bytes);
        if (method.requestHasBody()) {
            // Sent in pieces, each progress: a slow upload isn't idle.
            const b = body orelse &.{};
            req.transfer_encoding = .{ .content_length = b.len };
            var bw = req.sendBodyUnflushed(&.{}) catch return error.Network;
            req.connection.?.flush() catch return error.Network;
            job.connected.store(true, .release);
            job.step();
            var at: usize = 0;
            while (at < b.len) {
                const n = @min(b.len - at, 16 * 1024);
                bw.writer.writeAll(b[at..][0..n]) catch return error.Network;
                bw.flush() catch return error.Network;
                // Through TLS's buffer too: `sent` is what the system took.
                req.connection.?.flush() catch return error.Network;
                at += n;
                job.sent.store(at, .release);
                job.moved();
                job.step();
            }
            bw.end() catch return error.Network;
            req.connection.?.flush() catch return error.Network;
        } else {
            req.sendBodiless() catch return error.Network;
            job.connected.store(true, .release);
        }
        job.step();
        const head = try receiveHead(&req);
        job.step();
        job.status = head.status;

        if (isRedirect(head.status) and job.limits.redirects > 0) if (head.parsed.location) |location| {
            if (hops == job.limits.redirects) return error.TooManyRedirects;
            hops += 1;
            var aux: [max_url]u8 = undefined;
            if (location.len > aux.len) return error.BadResponse;
            // Written into the next request line as it is: no controls
            // or spaces (std's parser leaves a bare LF in a value).
            for (location) |c| if (c <= ' ' or c == 0x7f) return error.BadResponse;
            @memcpy(aux[0..location.len], location);
            var rest: []u8 = &aux;
            const next = uri.resolveInPlace(location.len, &rest) catch return error.BadResponse;
            if (!isWeb(next.scheme) or next.host == null) return error.BadResponse;
            var next_url: Io.Writer.Allocating = .init(gpa);
            defer next_url.deinit();
            next.writeToStream(&next_url.writer, .{ .scheme = true, .authority = true, .port = true, .path = true, .query = true }) catch return error.OutOfMemory;
            if (!sameOrigin(uri, next)) private = false;
            url.clearRetainingCapacity();
            try url.appendSlice(gpa, next_url.written());
            // 303 asks for a GET; so do 301 and 302 after a POST, as
            // browsers do. 307 and 308 send the same again.
            if ((head.status == 303 and method != .HEAD) or ((head.status == 301 or head.status == 302) and method == .POST)) {
                method = .GET;
                body = null;
                body_headers = false;
            }
            if (req.connection) |c| c.closing = true; // its body unread
            continue;
        };

        // The answer: its headers before its body (reading invalidates
        // them).
        var it = head.parsed.iterateHeaders();
        while (it.next()) |h| {
            const n0 = job.resp_text.items.len;
            try job.resp_text.appendSlice(gpa, h.name);
            const v0 = job.resp_text.items.len;
            try job.resp_text.appendSlice(gpa, h.value);
            try job.resp_headers.append(gpa, .{ .name = .{ n0, v0 }, .value = .{ v0, job.resp_text.items.len } });
        }
        try job.final_url.appendSlice(gpa, url.items);
        if (job.save) |*sv| return writeFile(job, sv, &req, head.parsed, head.status);
        if (job.stream != null) {
            // The head goes to a frame now, before the body's bytes.
            net.mutex.lockUncancelable(net.io.?);
            job.head_ready = true;
            net.mutex.unlock(net.io.?);
            if (net.waker) |w| w.nudge();
        }
        if (method == .HEAD or head.status < 200 or head.status == 204 or head.status == 304) {
            req.reader.state = .ready; // no body: nothing to drain
            return;
        }
        if (job.stream != null) {
            var pipe_buf: [4096]u8 = undefined;
            var pipe: Pipe = .init(job, &pipe_buf);
            _ = readBody(job, &req, head.parsed, &pipe.writer, 0, job.limits.body_bytes, true) catch |err| switch (err) {
                error.WriteFailed => return error.Cancelled, // interrupted while paused
                else => |e| return e,
            };
            return;
        }
        var out: Io.Writer.Allocating = .fromArrayList(gpa, &job.resp_body);
        defer job.resp_body = out.toArrayList();
        _ = readBody(job, &req, head.parsed, &out.writer, 0, job.limits.body_bytes, true) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        return;
    }
}

const Head = struct {
    status: u16,
    parsed: http.Client.Response.Head,
};

/// Reads the response head: its status line checked before std's parser
/// sees it (std's `parseInt3` takes any three bytes), informational
/// heads (100 Continue) passed over.
fn receiveHead(req: *http.Client.Request) Error!Head {
    var informational: u8 = 0;
    while (true) {
        const bytes = req.reader.receiveHead() catch |err| return switch (err) {
            error.HttpHeadersOversize => error.TooLarge,
            error.HttpRequestTruncated, error.HttpConnectionClosing => error.Network,
            error.ReadFailed => readError(req),
        };
        // std checks the limit only before reading more: a head that
        // came in one read may pass it.
        if (bytes.len > req.reader.max_head_len) return error.TooLarge;
        const status, const parsed = try parseHead(bytes);
        if (status < 200) {
            informational += 1;
            if (informational > 4) return error.BadResponse;
            req.reader.state = .ready;
            continue;
        }
        const c = req.connection.?; // set while the request lives
        c.closing = !parsed.keep_alive or !req.keep_alive;
        req.response_transfer_encoding = parsed.transfer_encoding;
        req.response_content_length = parsed.content_length;
        return .{ .status = status, .parsed = parsed };
    }
}

/// A response head: its status checked first, then std's parse.
fn parseHead(bytes: []const u8) Error!struct { u16, http.Client.Response.Head } {
    const status = statusOf(bytes) orelse return error.BadResponse;
    return .{ status, http.Client.Response.Head.parse(bytes) catch return error.BadResponse };
}

/// The status of a head's line `HTTP/1.x NNN`, or null when it isn't
/// one (RFC 9112 §4).
fn statusOf(head: []const u8) ?u16 {
    if (head.len < 12) return null;
    if (!std.mem.eql(u8, head[0..7], "HTTP/1.") or (head[7] != '0' and head[7] != '1') or head[8] != ' ') return null;
    var status: u16 = 0;
    for (head[9..12]) |c| {
        if (!std.ascii.isDigit(c)) return null;
        status = status * 10 + (c - '0');
    }
    if (status < 100 or status > 599) return null;
    if (head.len > 12 and head[12] != ' ' and head[12] != '\r') return null;
    return status;
}

/// Reads a body of at most `limit` bytes into `sink`, `base` bytes
/// before it counted in a download's progress; returns its length. `decode`:
/// decompressed by its Content-Encoding, `sink` then an
/// `Io.Writer.Allocating`'s (its check is over the whole body).
fn readBody(job: *Job, req: *http.Client.Request, head: http.Client.Response.Head, sink: *Io.Writer, base: u64, limit: u64, decode: bool) (Error || error{WriteFailed})!u64 {
    const gpa = job.net.gpa;
    const encoding: http.ContentEncoding = if (decode) head.content_encoding else .identity;
    switch (encoding) {
        .identity, .gzip, .deflate => {},
        .zstd, .compress => return error.BadResponse, // not offered
    }
    if (encoding == .identity) if (head.content_length) |n| if (n > limit) return error.TooLarge;
    // A total said, and as the app gets it: not of a compressed body
    // (what it decompresses to isn't said), nor of chunks. A download's
    // is the file's (`writeFile`).
    if (job.save == null and encoding == .identity and head.transfer_encoding != .chunked) {
        if (head.content_length) |n| {
            job.total.store(n, .release);
            job.moved();
        }
    }
    const window: []u8 = if (encoding == .identity) &.{} else try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    // Done with std's framing: its chunk parser takes sizes that
    // overflow it and letters past `f` as digits.
    req.reader.state = .ready;
    var transfer_buf: [64]u8 = undefined;
    var transfer: Transfer = .init(req.reader.in, &transfer_buf, if (head.transfer_encoding == .chunked)
        .chunk_size
    else if (head.content_length) |n| .{ .length = n } else .until_close);
    var decompress: http.Decompress = undefined;
    const reader = decompress.init(&transfer.interface, window, encoding);
    const pipe: ?*Pipe = if (sink.vtable == &Pipe.vtable) @alignCast(@fieldParentPtr("writer", sink)) else null;
    var written: u64 = 0;
    var ended = false;
    const failed = struct {
        fn of(t: *const Transfer, d: *const http.Decompress, r: *http.Client.Request) Error {
            if (t.err) |e| return e;
            if (d.* == .flate) if (d.flate.err != null) return error.BadResponse;
            return readError(r);
        }
    }.of;
    while (written < limit) {
        const before = written;
        written += reader.stream(sink, .limited64(limit - written)) catch |err| switch (err) {
            error.EndOfStream => {
                ended = true;
                break;
            },
            error.WriteFailed => return error.WriteFailed,
            error.ReadFailed => return failed(&transfer, &decompress, req),
        };
        // A stream's bytes go on as they come, not when a buffer fills.
        if (pipe != null) try sink.flush();
        // Ended (a cancel, a deadline): stop here, whatever the reader does.
        if (job.stop.isSet()) return error.Cancelled;
        if (written == before) continue; // nothing read: no progress to show
        job.step();
        job.received.store(base + written, .release);
        job.moved();
    }
    if (!ended) {
        // At the limit: a byte more is too large, and never reaches `sink`.
        var more: [1]u8 = undefined;
        if ((reader.readSliceShort(&more) catch return failed(&transfer, &decompress, req)) > 0) return error.TooLarge;
    }
    if (encoding == .identity) return written;
    // The compressed stream ended: so must its transfer (a chunked
    // body's last chunk read), with nothing after it, and its check
    // must match (std reads it, doesn't compare it).
    if (transfer.interface.bufferedLen() > 0) return error.BadResponse;
    var extra: [1]u8 = undefined;
    const n = transfer.interface.readSliceShort(&extra) catch return failed(&transfer, &decompress, req);
    if (n > 0) return error.BadResponse;
    // A stream's checks summed as it passed; a whole body's at once.
    const crc, const adler, const count = if (pipe) |p| .{ p.crc.final(), p.adler.adler, p.count } else sums: {
        const out: *Io.Writer.Allocating = @fieldParentPtr("writer", sink);
        const body = out.written();
        break :sums .{ std.hash.Crc32.hash(body), std.hash.Adler32.hash(body), body.len };
    };
    switch (decompress.flate.container_metadata) {
        .gzip => |g| if (g.crc != crc or g.count != @as(u32, @truncate(count))) return error.BadResponse,
        .zlib => |z| if (z.adler != adler) return error.BadResponse,
        .raw => {},
    }
    return written;
}

/// A streamed body's sink (`Request.stream`): what `readBody` writes
/// goes to its job's `pending` for frames to take, waiting while it is
/// full (backpressure), the gzip and zlib checks summed on the way.
const Pipe = struct {
    job: *Job,
    writer: Io.Writer,
    crc: std.hash.Crc32 = .init(),
    adler: std.hash.Adler32 = .{},
    count: u64 = 0,

    const vtable: Io.Writer.VTable = .{ .drain = drain };

    fn init(job: *Job, buffer: []u8) Pipe {
        return .{ .job = job, .writer = .{ .vtable = &vtable, .buffer = buffer } };
    }

    /// Pushes what is buffered, then all of `data` (its last slice
    /// `splat` times): returns `data`'s bytes, so a write bigger than
    /// the buffer is taken whole, never asked again.
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const p: *Pipe = @alignCast(@fieldParentPtr("writer", w));
        p.push(w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            p.push(d) catch return error.WriteFailed;
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            p.push(last) catch return error.WriteFailed;
            n += last.len;
        }
        return n;
    }

    /// Into `pending` as room allows, waiting (cancelably) for a frame
    /// to take some when there is none.
    fn push(p: *Pipe, bytes: []const u8) Io.Cancelable!void {
        const job = p.job;
        const net = job.net;
        const io = net.io.?;
        var rest = bytes;
        while (rest.len > 0) {
            net.mutex.lockUncancelable(io);
            const room = job.pending.len - job.unread;
            if (room == 0) {
                // Reset under the lock a taker sets it under: never missed.
                job.room.reset();
                job.paused.store(true, .release);
                net.mutex.unlock(io);
                try job.room.wait(io);
                job.paused.store(false, .release);
                continue;
            }
            const n = @min(room, rest.len);
            @memcpy(job.pending[job.unread..][0..n], rest[0..n]);
            const first = job.unread == 0;
            job.unread += n;
            net.mutex.unlock(io);
            p.crc.update(rest[0..n]);
            p.adler.update(rest[0..n]);
            p.count += n;
            job.received.store(p.count, .release); // read, though not yet taken
            job.moved();
            rest = rest[n..];
            job.step();
            if (first) if (net.waker) |w| w.nudge();
        }
    }
};

/// A response body's framing (RFC 9112 §6.3, §7.1): a length, chunks,
/// or until the connection closes; read as an `Io.Reader` of the body's
/// bytes. Chunk sizes are 1 to 16 hex digits, every chunk ends in CRLF,
/// extensions and trailers are bounded.
const Transfer = struct {
    in: *Io.Reader,
    interface: Io.Reader,
    mode: Mode,
    /// Why a read failed, when the framing said so (else the
    /// connection's: `readError`).
    err: ?Error = null,
    trailers: usize = 0,

    const Mode = union(enum) { length: u64, chunk_size, chunk_data: u64, chunk_end, trailers, until_close, done };
    /// The longest chunk-size line, extensions included, and all
    /// trailers together.
    const max_line = 1024;
    const max_trailers = 16 * 1024;

    fn init(in: *Io.Reader, buffer: []u8, mode: Mode) Transfer {
        return .{ .in = in, .mode = mode, .interface = .{
            .vtable = &.{ .stream = stream },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        } };
    }

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const t: *Transfer = @alignCast(@fieldParentPtr("interface", r));
        while (true) switch (t.mode) {
            .done => return error.EndOfStream,
            .until_close => return t.in.stream(w, limit) catch |err| switch (err) {
                error.EndOfStream => {
                    t.mode = .done;
                    return error.EndOfStream;
                },
                else => |e| return e,
            },
            .length => |left| {
                if (left == 0) {
                    t.mode = .done;
                    continue;
                }
                const n = t.in.stream(w, limit.min(.limited64(left))) catch |err| return t.cut(err);
                t.mode = .{ .length = left - n };
                return n;
            },
            .chunk_data => |left| {
                const n = t.in.stream(w, limit.min(.limited64(left))) catch |err| return t.cut(err);
                t.mode = if (n == left) .chunk_end else .{ .chunk_data = left - n };
                return n;
            },
            .chunk_size => t.mode = try t.size(),
            .chunk_end => {
                try t.crlf();
                t.mode = .chunk_size;
            },
            .trailers => {
                // Lines up to an empty one: read, not kept.
                var line: usize = 0;
                while (true) {
                    const c = t.in.takeByte() catch |err| return t.cut(err);
                    t.trailers += 1;
                    if (t.trailers > max_trailers) return t.bad(error.TooLarge);
                    if (c == '\r') {
                        if ((t.in.takeByte() catch |err| return t.cut(err)) != '\n') return t.bad(error.BadResponse);
                        t.trailers += 1;
                        if (t.trailers > max_trailers) return t.bad(error.TooLarge);
                        if (line == 0) break;
                        line = 0;
                    } else line += 1;
                }
                t.mode = .done;
            },
        };
    }

    /// A chunk-size line: the next mode.
    fn size(t: *Transfer) Io.Reader.StreamError!Mode {
        var n: u64 = 0;
        var digits: usize = 0;
        var c = t.in.takeByte() catch |err| return t.cut(err);
        while (std.fmt.charToDigit(c, 16)) |d| {
            digits += 1;
            if (digits > 16) return t.bad(error.BadResponse);
            n = n * 16 + d;
            c = t.in.takeByte() catch |err| return t.cut(err);
        } else |_| {}
        if (digits == 0) return t.bad(error.BadResponse);
        // Extensions, skipped: `;` then anything printable to the line's end.
        var line = digits;
        while (c != '\r') {
            if (line == digits and c != ';' and c != ' ' and c != '\t') return t.bad(error.BadResponse);
            if (c < 0x20 and c != '\t') return t.bad(error.BadResponse);
            line += 1;
            if (line > max_line) return t.bad(error.BadResponse);
            c = t.in.takeByte() catch |err| return t.cut(err);
        }
        if ((t.in.takeByte() catch |err| return t.cut(err)) != '\n') return t.bad(error.BadResponse);
        return if (n == 0) .trailers else .{ .chunk_data = n };
    }

    fn crlf(t: *Transfer) Io.Reader.StreamError!void {
        const a = t.in.takeByte() catch |err| return t.cut(err);
        const b = t.in.takeByte() catch |err| return t.cut(err);
        if (a != '\r' or b != '\n') return t.bad(error.BadResponse);
    }

    /// The connection ended (or failed) inside the body.
    fn cut(t: *Transfer, err: anyerror) Io.Reader.StreamError {
        switch (err) {
            error.EndOfStream => t.err = error.Network,
            error.WriteFailed => return error.WriteFailed,
            else => {}, // ReadFailed: the connection's, `readError`
        }
        return error.ReadFailed;
    }

    fn bad(t: *Transfer, err: Error) Io.Reader.StreamError {
        t.err = err;
        return error.ReadFailed;
    }
};

/// What a failed read was: the TLS layer's or the connection's.
fn readError(req: *http.Client.Request) Error {
    const c = req.connection orelse return error.Network;
    // Over TLS, a read that failed with the socket fine failed in TLS.
    if (c.protocol == .tls and c.stream_reader.err == null) return error.Tls;
    return error.Network;
}

/// A connection's failure as `Error` (sockets.zig's too).
pub fn connectError(err: http.Client.RequestError) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => error.Tls,
        error.UnsupportedUriScheme, error.UriMissingHost, error.InvalidHostName => error.BadResponse,
        else => error.Network,
    };
}

pub fn isHttps(uri: std.Uri) bool {
    return std.ascii.eqlIgnoreCase(uri.scheme, "https");
}

/// Whether the client has read the system's certificates.
pub fn caLoaded(client: *http.Client, io: Io) bool {
    if (http.Client.disable_tls) return true;
    client.ca_bundle_lock.lockSharedUncancelable(io);
    defer client.ca_bundle_lock.unlockShared(io);
    return client.now != null;
}

/// Headers about a request's body, left out once a redirect drops it:
/// fetch's four and every other `Content-*` (Disposition, Range...).
fn isBodyHeader(name: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, "content-");
}

fn isRedirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

/// Headers that carry credentials (RFC 9110 §11.6.2, §11.7.1; RFC 6265
/// §5.4).
fn isPrivate(name: []const u8) bool {
    for ([_][]const u8{ "authorization", "cookie", "proxy-authorization" }) |p| if (std.ascii.eqlIgnoreCase(name, p)) return true;
    return false;
}

/// Whether two URLs are one origin: scheme, host and port (RFC 6454 §4).
fn sameOrigin(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    var ha: [Io.net.HostName.max_len]u8 = undefined;
    var hb: [Io.net.HostName.max_len]u8 = undefined;
    const host_a = (a.host orelse return false).toRaw(&ha) catch return false;
    const host_b = (b.host orelse return false).toRaw(&hb) catch return false;
    if (!std.ascii.eqlIgnoreCase(host_a, host_b)) return false;
    return portOf(a) == portOf(b);
}

fn portOf(u: std.Uri) u16 {
    return u.port orelse if (std.ascii.eqlIgnoreCase(u.scheme, "https")) 443 else 80;
}

const testing = std.testing;
const TestServer = @import("test_server.zig");

/// Waits (real time, at most 5 s) until request answers are ready, and
/// takes them.
fn waitAnswers(net: *Net, arena: std.mem.Allocator, n: usize) ![]const Fetched {
    return waitAnswersFor(net, arena, n, 5000);
}

fn waitAnswersFor(net: *Net, arena: std.mem.Allocator, n: usize, ms: usize) ![]const Fetched {
    const io = net.io.?;
    var waited: usize = 0;
    while (true) : (waited += 1) {
        {
            net.mutex.lockUncancelable(io);
            defer net.mutex.unlock(io);
            if (net.done.items.len >= n) break;
        }
        if (waited > ms) return error.TestTimedOut;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return net.take(arena);
}

const TestCase = struct {
    net: Net,
    server: TestServer,
    arena: std.heap.ArenaAllocator,

    fn init() !TestCase {
        var t: TestCase = .{ .net = .init(testing.allocator), .server = try .start(testing.io), .arena = .init(testing.allocator) };
        t.net.io = testing.io;
        return t;
    }

    fn deinit(t: *TestCase) void {
        t.net.deinit();
        t.server.stop();
        t.arena.deinit();
    }

    fn url(t: *const TestCase, buf: []u8, path: []const u8) []const u8 {
        return t.server.url(buf, path);
    }

    /// Accepts one connection, reads the request and answers `bytes`;
    /// returns the request head (in the arena).
    fn answer(t: *TestCase, bytes: []const u8) ![]const u8 {
        const c = try t.server.accept();
        defer TestServer.done(c);
        const head = try t.arena.allocator().dupe(u8, try c.readRequest());
        try c.send(bytes);
        return head;
    }

    fn one(t: *TestCase) !Fetched {
        const got = try waitAnswers(&t.net, t.arena.allocator(), 1);
        try testing.expectEqual(1, got.len);
        return got[0];
    }
};

test "a 200's status, headers and body come back with its id" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/hello"), .headers = &.{.{ .name = "X-Test", .value = "1" }} }, 0);
    const head = try t.answer("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello");
    try testing.expect(std.mem.startsWith(u8, head, "GET /hello HTTP/1.1\r\n"));
    try testing.expectEqualStrings("1", TestServer.headerOf(head, "x-test").?);
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    const r = try got.result;
    try testing.expectEqual(200, r.status);
    try testing.expect(r.ok());
    try testing.expectEqualStrings("text/plain", r.header("content-type").?);
    try testing.expectEqualStrings("hello", r.body);
    try testing.expectEqualStrings(t.url(&buf, "/hello"), r.url);
}

/// Waits (real time, at most 5 s) until `n` requests wait to be tried
/// again.
fn waitRetrying(net: *Net, n: usize) !void {
    for (0..5000) |_| {
        {
            net.mutex.lockUncancelable(net.io.?);
            defer net.mutex.unlock(net.io.?);
            if (net.waiting.items.len == n) return;
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

test "#805: a 503 and a 500 tried again after a jittered, doubling wait; the 200 is the answer" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{ .attempts = 3, .base_ms = 1000 } }, 0);
    var now: i64 = 0;
    for ([_][]const u8{ "503 Busy", "500 Oops" }, [_]i64{ 1000, 2000 }) |status, wait| {
        _ = try t.answer(try std.fmt.allocPrint(t.arena.allocator(), "HTTP/1.1 {s}\r\nContent-Length: 0\r\n\r\n", .{status}));
        try waitRetrying(&t.net, 1);
        const due = t.net.poll(now).?;
        // Between half and all of the wait (jitter), the same when asked again.
        try testing.expect(due >= now + @divExact(wait, 2) and due <= now + wait);
        try testing.expectEqual(due, t.net.poll(now + 1).?);
        try testing.expectEqual(0, (try t.net.take(t.arena.allocator())).len); // no answer meanwhile
        try testing.expect(t.net.busy());
        now = due;
        _ = t.net.poll(now);
    }
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    try testing.expectEqualStrings("ok", (try got.result).body);
}

test "#805: tries run out: the last answer is the answer; a 404 or a POST's 503 isn't tried again" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{ .attempts = 1, .base_ms = 10 } }, 0);
    _ = try t.answer("HTTP/1.1 502 Bad\r\nContent-Length: 0\r\n\r\n");
    try waitRetrying(&t.net, 1);
    _ = t.net.poll(0); // its time set
    _ = t.net.poll(1000);
    _ = try t.answer("HTTP/1.1 504 Late\r\nContent-Length: 0\r\n\r\n");
    try testing.expectEqual(504, (try (try t.one()).result).status);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{} }, 0);
    _ = try t.answer("HTTP/1.1 404 No\r\nContent-Length: 0\r\n\r\n");
    try testing.expectEqual(404, (try (try t.one()).result).status);
    // A POST with an Idempotency-Key may be tried again; without, refused.
    try testing.expectError(error.InvalidRequest, t.net.fetch(.{ .url = t.url(&buf, "/"), .method = .POST, .body = "x", .retry = .{} }, 0));
    try testing.expectError(error.InvalidRequest, t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{}, .stream = .{} }, 0));
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .method = .POST, .body = "x", .headers = &.{.{ .name = "Idempotency-Key", .value = "k1" }}, .retry = .{ .attempts = 1, .base_ms = 10 } }, 0);
    _ = try t.answer("HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n");
    try waitRetrying(&t.net, 1);
    _ = t.net.poll(0); // its time set
    _ = t.net.poll(1000);
    const head = try t.answer("HTTP/1.1 201 Made\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.endsWith(u8, head, "x") or std.mem.indexOf(u8, head, "POST") != null);
    try testing.expectEqual(201, (try (try t.one()).result).status);
}

test "#805: Retry-After as seconds or a date (against the answer's Date), held to max_ms" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "Retry-After: 2\r\n",
        "Retry-After: 600\r\n",
        "Date: Sun, 06 Nov 1994 08:49:37 GMT\r\nRetry-After: Sun, 06 Nov 1994 08:49:40 GMT\r\n",
        "Retry-After: soon\r\n", // not one: the backoff, 100 at most
    }, [_]?i64{ 2000, 5000, 3000, null }) |header, want| {
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{ .attempts = 1, .base_ms = 100, .max_ms = 5000 } }, 0);
        _ = try t.answer(try std.fmt.allocPrint(t.arena.allocator(), "HTTP/1.1 429 Slow\r\n{s}Content-Length: 0\r\n\r\n", .{header}));
        try waitRetrying(&t.net, 1);
        const due = t.net.poll(0).?;
        if (want) |w| try testing.expectEqual(w, due) else try testing.expect(due <= 100);
        _ = t.net.poll(due);
        _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        _ = try t.one();
    }
}

test "#805: a refused connection is tried again; a cancel while waiting answers Cancelled, nothing sent" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    const other: TestServer = try .start(testing.io);
    t.server.stop();
    t.server = other;
    const id = try t.net.fetch(.{ .url = url, .retry = .{ .attempts = 5, .base_ms = 10 } }, 0);
    try waitRetrying(&t.net, 1);
    _ = t.net.poll(0); // its time set
    _ = t.net.poll(1000);
    try waitRetrying(&t.net, 0); // sent again
    try waitRetrying(&t.net, 1); // refused again
    t.net.cancel(id);
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    try testing.expectError(error.Cancelled, got.result);
    try testing.expect(!t.net.busy());
    try testing.expectEqual(null, t.net.poll(1_000_000));
}

test "#835 review: dropOwn of an own request waiting to be tried again drops it: never sent again, nothing left" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    const other: TestServer = try .start(testing.io);
    t.server.stop();
    t.server = other;
    const id = try t.net.fetchOwn(.{ .url = url, .retry = .{ .attempts = 5, .base_ms = 10 } }, 0);
    try waitRetrying(&t.net, 1);
    try testing.expect(t.net.dropOwn(id));
    try testing.expectEqual(0, t.net.waiting.items.len);
    try testing.expectEqual(0, t.net.done.items.len);
    try testing.expect(!t.net.busy());
    try testing.expectEqual(null, t.net.poll(1_000_000));
}

test "#920 review: a cancel while waiting to try again wakes the loop for its answer" {
    var t: TestCase = try .init();
    defer t.deinit();
    var waker: Waker = .init();
    defer waker.deinit();
    t.net.waker = &waker;
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    const other: TestServer = try .start(testing.io);
    t.server.stop();
    t.server = other;
    const id = try t.net.fetch(.{ .url = url, .retry = .{ .attempts = 5, .base_ms = 10 } }, 0);
    try waitRetrying(&t.net, 1);
    _ = waker.take(); // the refusal's
    t.net.cancel(id);
    try testing.expect(woken(&waker));
    try testing.expectError(error.Cancelled, (try t.one()).result);
}

test "#920 review: the whole request's time runs across its tries: a wait past it answers Timeout" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    const other: TestServer = try .start(testing.io);
    t.server.stop();
    t.server = other;
    const id = try t.net.fetch(.{ .url = url, .retry = .{ .attempts = 5, .base_ms = 1000 }, .timeouts = .{ .total_ms = 100 } }, 0);
    try waitRetrying(&t.net, 1);
    try testing.expectEqual(100, t.net.poll(0).?); // the total's end, before the retry's
    _ = t.net.poll(100);
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    try testing.expectError(error.Timeout, got.result);
}

test "#920 review: a wait to try again timing out in poll wakes the loop for its answer" {
    var t: TestCase = try .init();
    defer t.deinit();
    var waker: Waker = .init();
    defer waker.deinit();
    t.net.waker = &waker;
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    const other: TestServer = try .start(testing.io);
    t.server.stop();
    t.server = other;
    _ = try t.net.fetch(.{ .url = url, .retry = .{ .attempts = 5, .base_ms = 1000 }, .timeouts = .{ .total_ms = 100 } }, 0);
    try waitRetrying(&t.net, 1);
    _ = waker.take(); // the refusal's
    _ = t.net.poll(100);
    try testing.expect(woken(&waker));
    try testing.expectError(error.Timeout, (try t.one()).result);
}

test "#805: a request waiting to be tried again is cancelled by release, and freed by deinit" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{ .base_ms = 10 } }, 0);
    _ = try t.answer("HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n");
    try waitRetrying(&t.net, 1);
    t.net.release();
    t.net.io = testing.io;
    try testing.expectError(error.Cancelled, (try t.one()).result);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{ .base_ms = 10 } }, 0);
    _ = try t.answer("HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n");
    try waitRetrying(&t.net, 1); // left for deinit
}

test "review of #997: discardOwn after release (no Io) drops the own answer release left" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetchOwn(.{ .url = t.url(&buf, "/"), .retry = .{ .base_ms = 10 } }, 0);
    _ = try t.answer("HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n");
    try waitRetrying(&t.net, 1);
    t.net.release();
    try testing.expectEqual(1, t.net.done.items.len);
    t.net.discardOwn(id);
    try testing.expectEqual(0, t.net.done.items.len);
    t.net.io = testing.io;
}

test "a 404 is an answer, not an error" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/nope") }, 0);
    _ = try t.answer("HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\n\r\ngone");
    const r = try (try t.one()).result;
    try testing.expectEqual(404, r.status);
    try testing.expect(!r.ok());
    try testing.expectEqualStrings("gone", r.body);
}

test "a chunked body is put together" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n4\r\ndefg\r\n0\r\n\r\n");
    try testing.expectEqualStrings("abcdefg", (try (try t.one()).result).body);
}

/// `data` gzipped (stored blocks: what a server may send).
fn gzipStored(out: []u8, data: []const u8) []const u8 {
    var w: Io.Writer = .fixed(out);
    w.writeAll(&.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff }) catch unreachable;
    var rest = data;
    while (true) {
        const n = @min(rest.len, 0xffff);
        const last = n == rest.len;
        w.writeByte(@intFromBool(last)) catch unreachable;
        w.writeInt(u16, @intCast(n), .little) catch unreachable;
        w.writeInt(u16, ~@as(u16, @intCast(n)), .little) catch unreachable;
        w.writeAll(rest[0..n]) catch unreachable;
        rest = rest[n..];
        if (last) break;
    }
    w.writeInt(u32, std.hash.Crc32.hash(data), .little) catch unreachable;
    w.writeInt(u32, @truncate(data.len), .little) catch unreachable;
    return w.buffered();
}

test "a gzip body is decompressed" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const body = gzipStored(&gz, "squeezed text");
    var resp: [256]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const head = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    try testing.expect(TestServer.headerOf(head, "accept-encoding") != null);
    try testing.expectEqualStrings("squeezed text", (try (try t.one()).result).body);
}

test "a gzip body in chunks is decompressed, its last chunk read" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const body = gzipStored(&gz, "squeezed text");
    var resp: [256]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ body.len, body }));
    try testing.expectEqualStrings("squeezed text", (try (try t.one()).result).body);
}

test "a gzip bomb stops at the body limit" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    // 1 MiB of zeros in a fixed-Huffman deflate of a few hundred bytes:
    // a literal 0 then length-258 matches at distance 1.
    var gz: std.ArrayList(u8) = .empty;
    defer gz.deinit(testing.allocator);
    try gz.appendSlice(testing.allocator, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff });
    try appendZerosDeflate(&gz, 1 << 20);
    try gz.appendSlice(testing.allocator, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }); // CRC and size: never reached
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = 64 * 1024 } }, 0);
    var head: [128]u8 = undefined;
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send(try std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{gz.items.len}));
    c.send(gz.items) catch {}; // the client may hang up first
    try testing.expectError(error.TooLarge, (try t.one()).result);
}

/// A fixed-Huffman deflate block of `n` zero bytes (n ≥ 1).
fn appendZerosDeflate(out: *std.ArrayList(u8), n: usize) !void {
    var bits: u64 = 0;
    var nbits: u6 = 0;
    const Put = struct {
        fn put(o: *std.ArrayList(u8), b: *u64, nb: *u6, value: u64, count: u6) !void {
            b.* |= value << nb.*;
            nb.* += count;
            while (nb.* >= 8) {
                try o.append(testing.allocator, @truncate(b.*));
                b.* >>= 8;
                nb.* -= 8;
            }
        }
        /// Huffman codes go most significant bit first.
        fn code(o: *std.ArrayList(u8), b: *u64, nb: *u6, value: u64, count: u6) !void {
            var rev: u64 = 0;
            for (0..count) |i| rev |= ((value >> @intCast(i)) & 1) << @intCast(count - 1 - i);
            try put(o, b, nb, rev, count);
        }
    };
    try Put.put(out, &bits, &nbits, 1, 1); // final
    try Put.put(out, &bits, &nbits, 1, 2); // fixed Huffman
    try Put.code(out, &bits, &nbits, 0x30, 8); // literal 0
    var left = n - 1;
    while (left >= 258) : (left -= 258) {
        try Put.code(out, &bits, &nbits, 0b11000101, 8); // length 258: code 285
        try Put.code(out, &bits, &nbits, 0, 5); // distance 1
    }
    while (left > 0) : (left -= 1) try Put.code(out, &bits, &nbits, 0x30, 8);
    try Put.code(out, &bits, &nbits, 0, 7); // end of block: 256
    if (nbits > 0) try Put.put(out, &bits, &nbits, 0, 8 - nbits);
}

test "a body past the limit is too large, said by its length or as it comes" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = 4 } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    try testing.expectError(error.TooLarge, (try t.one()).result);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = 4 } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n");
    try testing.expectError(error.TooLarge, (try t.one()).result);
}

test "a head past the limit is too large" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .head_bytes = 64 } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nX-Long: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\nContent-Length: 0\r\n\r\n");
    try testing.expectError(error.TooLarge, (try t.one()).result);
}

test "a malformed head is a bad response" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "HTTP/1.1 OK\r\n\r\n",
        "SSH-2.0-OpenSSH_9.6\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Encoding: br\r\nContent-Length: 0\r\n\r\n",
    }) |bytes| {
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(bytes);
        try testing.expectError(error.BadResponse, (try t.one()).result);
    }
}

test "a cut-short body is a network error" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhal");
    try testing.expectError(error.Network, (try t.one()).result);
}

test "nothing listening is a network error" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    // Another listener first (a port of its own), then the first closed:
    // `t.deinit` stops only the one left.
    const other: TestServer = try .start(testing.io);
    t.server.stop();
    t.server = other;
    _ = try t.net.fetch(.{ .url = url }, 0);
    try testing.expectError(error.Network, (try t.one()).result);
}

/// The first request's deadline as `poll` last set it (`poll` itself
/// returns the next look for progress first while an app's request runs).
fn firstDeadline(net: *Net) ?i64 {
    net.mutex.lockUncancelable(testing.io);
    defer net.mutex.unlock(testing.io);
    return deadlineOf(net.jobs.items[0]);
}

/// Waits (real time) until request `i`'s progress stays put for 20 ms:
/// the work is blocked, waiting for the server.
/// Test-only: waits in real time until the first job's progress has
/// stood still a while, so a poll on a stepped clock sees it as final.
/// Test-only: whether the loop was woken (#835: a nudge, the waker's fd
/// readable; the flag without one), all of it taken.
fn woken(w: *Waker) bool {
    if (w.fd < 0) {
        // Each flag swapped once: a nudge landing between them isn't lost.
        const nudged = w.nudged.swap(false, .acq_rel);
        return w.requested.swap(false, .acq_rel) or nudged;
    }
    var p = [_]std.os.linux.pollfd{.{ .fd = w.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
    const r = std.os.linux.poll(&p, 1, 0) == 1;
    return w.take() or r;
}

pub fn waitQuiet(net: *Net) !void {
    var last: u64 = std.math.maxInt(u64);
    var still: usize = 0;
    for (0..5000) |_| {
        const p = p: {
            net.mutex.lockUncancelable(testing.io);
            defer net.mutex.unlock(testing.io);
            break :p net.jobs.items[0].progress.load(.acquire);
        };
        still = if (p == last) still + 1 else 0;
        last = p;
        if (still >= 20) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

test "a server that answers nothing times out on the frame clock" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .timeouts = .{ .idle_ms = 1000, .total_ms = null } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try waitQuiet(&t.net);
    _ = t.net.poll(5000);
    try testing.expectEqual(6000, firstDeadline(&t.net)); // what it did since is seen at 5000
    _ = t.net.poll(5999);
    try testing.expectEqual(6000, firstDeadline(&t.net));
    try testing.expect(!t.net.answered());
    _ = t.net.poll(6000);
    try testing.expectError(error.Timeout, (try t.one()).result);
}

test "a server that keeps sending, slowly, passes the total timeout" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .timeouts = .{ .idle_ms = 100, .total_ms = 250 } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n");
    // A byte every 50 ms of the frame clock: never idle, never done.
    var now: i64 = 0;
    while (!t.net.answered()) : (now += 50) {
        try testing.expect(now <= 250);
        c.send("x") catch {};
        try waitQuiet(&t.net);
        _ = t.net.poll(now);
        if (now == 250) break;
    }
    try testing.expectError(error.Timeout, (try t.one()).result);
}

test "deadlines: connecting, then quiet between bytes, and the whole; each off with null" {
    var net: Net = .init(testing.allocator);
    var job: Job = .{ .net = &net, .id = 1, .owned = &.{}, .url = "", .method = .GET, .headers = &.{}, .body = null, .timeouts = .{ .connect_ms = 300, .idle_ms = 1000, .total_ms = 5000 }, .limits = .{}, .started_ms = 100, .since_ms = 100 };
    try testing.expectEqual(400, deadlineOf(&job));
    job.seen_connected = true; // as `poll` saw it
    try testing.expectEqual(1100, deadlineOf(&job));
    job.since_ms = 4500; // bytes came late on
    try testing.expectEqual(5100, deadlineOf(&job));
    job.timeouts.total_ms = null;
    try testing.expectEqual(5500, deadlineOf(&job));
    job.timeouts.idle_ms = null;
    try testing.expectEqual(null, deadlineOf(&job));
}

test "a redirect is followed, and one to another origin drops credentials" {
    var t: TestCase = try .init();
    defer t.deinit();
    var other: TestServer = try .start(testing.io);
    defer other.stop();
    var buf: [64]u8 = undefined;
    var obuf: [64]u8 = undefined;
    const creds: []const Header = &.{
        .{ .name = "Authorization", .value = "Bearer secret" },
        .{ .name = "Cookie", .value = "session=1" },
        .{ .name = "X-Kept", .value = "yes" },
    };
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/a"), .headers = creds }, 0);
    var resp: [256]u8 = undefined;
    // Same origin first: kept.
    _ = try t.answer("HTTP/1.1 302 Found\r\nLocation: /b\r\nContent-Length: 0\r\n\r\n");
    const same = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 301 Moved\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{other.url(&obuf, "/c")}));
    try testing.expect(std.mem.startsWith(u8, same, "GET /b "));
    try testing.expectEqualStrings("Bearer secret", TestServer.headerOf(same, "authorization").?);
    // Then another port: another origin.
    const c = try other.accept();
    defer TestServer.done(c);
    const moved = try c.readRequest();
    try testing.expect(std.mem.startsWith(u8, moved, "GET /c "));
    try testing.expect(TestServer.headerOf(moved, "authorization") == null);
    try testing.expect(TestServer.headerOf(moved, "cookie") == null);
    try testing.expectEqualStrings("yes", TestServer.headerOf(moved, "x-kept").?);
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const r = try (try t.one()).result;
    try testing.expectEqualStrings("ok", r.body);
    try testing.expectEqualStrings(other.url(&obuf, "/c"), r.url);
}

test "#1015: public addresses: loopback, private, link-local, CGNAT, unspecified, multicast and their mapped forms are not" {
    const no = [_][]const u8{
        "127.0.0.1",      "127.255.0.9",     "10.1.2.3",           "172.16.0.1",       "172.31.255.255",
        "192.168.1.1",    "169.254.169.254", "100.64.0.1",         "100.127.255.255",  "0.0.0.0",
        "224.0.0.1",      "255.255.255.255", "::1",                "::",               "fc00::1",
        "fdff::1",        "fe80::1",         "ff02::1",            "::ffff:127.0.0.1", "::ffff:10.0.0.1",
        "::7f00:1",       "64:ff9b::a00:1",  "64:ff9b::7f00:1",    "192.0.0.8",        "192.0.2.1",
        "198.18.0.1",     "198.19.255.255",  "198.51.100.1",       "203.0.113.9",      "192.88.99.1",
        "2002:7f00:1::1", "2001::1",         "2001:1ff::1",        "2001:db8::1",      "3fff::1",
        "100::1",         "4000::1",         "::ffff:192.168.0.1",
    };
    for (no) |text| {
        const a = try std.Io.net.IpAddress.parse(text, 80);
        if (isPublic(a)) {
            std.debug.print("{s} taken as public\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
    const yes = [_][]const u8{ "8.8.8.8", "172.15.255.255", "172.32.0.1", "100.63.255.255", "100.128.0.1", "1.1.1.1", "2001:4860::8888", "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1", "2001:200::1", "2a00:1450::1", "198.17.255.255", "198.20.0.1", "192.0.1.1" };
    for (yes) |text| {
        const a = try std.Io.net.IpAddress.parse(text, 443);
        if (!isPublic(a)) {
            std.debug.print("{s} refused\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}

test "#1015: public_only refuses a loopback literal and a name that resolves to loopback, before connecting; off, they go" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .public_only = true }, 0);
    try testing.expectError(error.RefusedAddress, (try t.one()).result);
    const named = try std.fmt.bufPrint(&buf, "http://localhost:{d}/", .{t.server.port()});
    _ = try t.net.fetch(.{ .url = named, .public_only = true }, 0);
    try testing.expectError(error.RefusedAddress, (try t.one()).result);
    // Neither connected: the next connection the server takes is this
    // one, with its request.
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectEqualStrings("ok", (try (try t.one()).result).body);
}

var test_rebind_calls: usize = 0;

/// A name that looks public when looked up, then connects to loopback.
fn testRebound(a: std.Io.net.IpAddress) bool {
    _ = a;
    test_rebind_calls += 1;
    return test_rebind_calls == 1;
}

test "#1015: a name that looked public and connected elsewhere (rebinding) is refused once connected, before a byte of the request" {
    // Windows connects to the vetted address (`pinned`): no peer to read again.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t: TestCase = try .init();
    defer t.deinit();
    test_rebind_calls = 0;
    t.net.allowed = testRebound;
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .public_only = true }, 0);
    try testing.expectError(error.RefusedAddress, (try t.one()).result);
    try testing.expectEqual(2, test_rebind_calls);
    // It connected, sent nothing and closed.
    const c = try t.server.accept();
    defer TestServer.done(c);
    try testing.expectError(error.EndOfStream, c.readRequest());
}

var test_public_port: u16 = 0;

fn testAllowed(a: std.Io.net.IpAddress) bool {
    return a.getPort() == test_public_port or isPublic(a);
}

test "#1015: public_only checks every redirect: an allowed origin leading to loopback is refused" {
    var t: TestCase = try .init();
    defer t.deinit();
    var other: TestServer = try .start(testing.io);
    defer other.stop();
    test_public_port = t.server.port();
    defer test_public_port = 0;
    t.net.allowed = testAllowed;
    var buf: [64]u8 = undefined;
    var obuf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/a"), .public_only = true, .retry = .{} }, 0);
    var resp: [256]u8 = undefined;
    const first = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{other.url(&obuf, "/b")}));
    try testing.expect(std.mem.startsWith(u8, first, "GET /a "));
    // Refused, and not tried again.
    try testing.expectError(error.RefusedAddress, (try t.one()).result);
    try testing.expectEqual(0, t.net.waiting.items.len);
}

test "#1065: public_only lets an allowed server answer, on Windows too: connected to the address vetted" {
    var t: TestCase = try .init();
    defer t.deinit();
    test_public_port = t.server.port();
    defer test_public_port = 0;
    t.net.allowed = testAllowed;
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/ok"), .public_only = true }, 0);
    const got = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi");
    try testing.expect(std.mem.startsWith(u8, got, "GET /ok "));
    // The Host header names the URL's host, not the literal connected to.
    try testing.expect(std.mem.indexOf(u8, got, "host: 127.0.0.1:") != null);
    const r = try (try t.one()).result;
    try testing.expectEqualStrings("hi", r.body);
}

test "a redirect loop stops at the limit" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/loop"), .limits = .{ .redirects = 2 } }, 0);
    for (0..3) |_| _ = try t.answer("HTTP/1.1 302 Found\r\nLocation: /loop\r\nContent-Length: 0\r\n\r\n");
    try testing.expectError(error.TooManyRedirects, (try t.one()).result);
}

test "a 303 after a POST is a GET without the body; a 307 keeps both" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/form"), .method = .POST, .body = "a=1", .headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }} }, 0);
    const post = try t.answer("HTTP/1.1 307 Temporary Redirect\r\nLocation: /again\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, post, "POST /form "));
    try testing.expectEqualStrings("application/x-www-form-urlencoded", TestServer.headerOf(post, "content-type").?);
    const again = try t.answer("HTTP/1.1 303 See Other\r\nLocation: /done\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, again, "POST /again "));
    try testing.expectEqualStrings("3", TestServer.headerOf(again, "content-length").?);
    const get = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, get, "GET /done "));
    try testing.expect(TestServer.headerOf(get, "content-length") == null);
    try testing.expectEqual(200, (try (try t.one()).result).status);
}

test "a request cancelled mid-body is answered cancelled; so is one answered and not heard" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\npart");
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    t.net.cancel(id);
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    try testing.expectError(error.Cancelled, got.result);

    const id2 = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    while (!t.net.answered()) try testing.io.sleep(.fromMilliseconds(1), .awake);
    t.net.cancel(id2);
    t.net.cancel(12345); // never given: nothing
    try testing.expectError(error.Cancelled, (try t.one()).result);
}

test "requests that can't be sent are refused at once" {
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    try testing.expectError(error.NoIo, net.fetch(.{ .url = "http://example.org/" }, 0));
    net.io = testing.io;
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "ftp://example.org/" }, 0));
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "/relative" }, 0));
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "http:///nohost" }, 0));
    try testing.expectError(error.InvalidUrl, net.fetch(.{ .url = "http://example.org/a b" }, 0));
    try testing.expectError(error.InvalidHeader, net.fetch(.{ .url = "http://example.org/", .headers = &.{.{ .name = "X", .value = "a\r\nInjected: 1" }} }, 0));
    try testing.expectError(error.InvalidHeader, net.fetch(.{ .url = "http://example.org/", .headers = &.{.{ .name = "Bad Name", .value = "1" }} }, 0));
    try testing.expectError(error.InvalidHeader, net.fetch(.{ .url = "http://example.org/", .headers = &.{.{ .name = "Content-Length", .value = "1" }} }, 0));
    try testing.expectError(error.InvalidRequest, net.fetch(.{ .url = "http://example.org/", .body = "x" }, 0));
}

test "heads: every prefix and every byte flipped reads or is refused, never a panic" {
    const good = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nLocation: /x\r\nTransfer-Encoding: chunked\r\n\r\n";
    _ = try parseHead("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n");
    for ([_][]const u8{ "HTTP/1.1 9z9 OK\r\n\r\n", "HTTP/1.1 \xff\xff\xff OK\r\n\r\n", "HTTP/2 200 OK\r\n\r\n", "HTTP/1.1 099 Low\r\n\r\n", "HTTP/1.1 2000 OK\r\n\r\n", "HTTP/1.1 600 X\r\n\r\n" }) |bad|
        try testing.expectError(error.BadResponse, parseHead(bad));
    for (0..good.len) |n| _ = parseHead(good[0..n]) catch {};
    var flipped: [good.len]u8 = undefined;
    for (0..good.len) |i| for (0..256) |b| {
        flipped = good.*;
        flipped[i] = @intCast(b);
        _ = parseHead(&flipped) catch {};
    };
}

test "an origin is scheme, host and port: a subdomain, a port, https are others" {
    const u = struct {
        fn of(s: []const u8) std.Uri {
            return std.Uri.parse(s) catch unreachable;
        }
    }.of;
    try testing.expect(sameOrigin(u("http://Example.org/a"), u("http://example.org:80/b?c")));
    try testing.expect(!sameOrigin(u("http://example.org/"), u("http://a.example.org/")));
    try testing.expect(!sameOrigin(u("http://example.org/"), u("http://example.org:8080/")));
    try testing.expect(!sameOrigin(u("https://example.org/"), u("http://example.org/")));
}

test "a chunked body cut short is a network error; a chunk that isn't one is a bad response" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nab");
    try testing.expectError(error.Network, (try t.one()).result);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcXY0\r\n\r\n");
    try testing.expectError(error.BadResponse, (try t.one()).result);
}

test "a gzip body cut short is an error, not a short body" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const body = gzipStored(&gz, "squeezed text");
    var resp: [256]u8 = undefined;
    for ([_]usize{ 5, 15, body.len - 4 }) |cut| {
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n{s}", .{body[0..cut]}));
        try testing.expect(std.meta.isError((try t.one()).result));
    }
}

test "two requests at once are each answered once" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const a = try t.net.fetch(.{ .url = t.url(&buf, "/a") }, 0);
    const b = try t.net.fetch(.{ .url = t.url(&buf, "/b") }, 0);
    try testing.expect(a != b);
    for (0..2) |_| {
        const c = try t.server.accept();
        defer TestServer.done(c);
        const head = try c.readRequest();
        try c.send(if (std.mem.startsWith(u8, head, "GET /a ")) "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na" else "HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nb");
    }
    const got = try waitAnswers(&t.net, t.arena.allocator(), 2);
    try testing.expectEqual(2, got.len);
    for (got) |g| try testing.expectEqualStrings(if (g.id == a) "a" else "b", (try g.result).body);
    try testing.expectEqual(0, (try t.net.take(t.arena.allocator())).len);
}

test "answers taken without memory stay for the next take" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello");
    while (!t.net.answered()) try testing.io.sleep(.fromMilliseconds(1), .awake);
    var failing: std.testing.FailingAllocator = .init(t.arena.allocator(), .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, t.net.take(failing.allocator()));
    try testing.expectEqualStrings("hello", (try (try t.one()).result).body);
}

test "live: a GET over TLS with the system's certificates, and one the store refuses (ZUI_NET_LIVE=1)" {
    // #1065: on Windows too, the system's store read by std's bundle.
    if (!(testing.environ.contains(testing.allocator, "ZUI_NET_LIVE") catch false)) return error.SkipZigTest;
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const good = try net.fetch(.{ .url = "https://example.com/" }, 0);
    const expired = try net.fetch(.{ .url = "https://expired.badssl.com/" }, 0);
    const got = try waitAnswersFor(&net, arena.allocator(), 2, 60_000);
    for (got) |g| {
        if (g.result) |r| {
            std.debug.print("\nnet live {d}: {d} {s}, {d} bytes\n", .{ g.id, r.status, r.url, r.body.len });
        } else |err| std.debug.print("\nnet live {d}: {t}\n", .{ g.id, err });
    }
    // In the order they finished: matched by id.
    for (got) |g| {
        if (g.id == good) try testing.expectEqual(200, (try g.result).status);
        if (g.id == expired) try testing.expectError(error.Tls, g.result);
    }
    try testing.expect(got[0].id != got[1].id);
}

test "live: #1065: public_only over TLS, the certificates read first and the host named to the server (ZUI_NET_LIVE=1)" {
    if (!(testing.environ.contains(testing.allocator, "ZUI_NET_LIVE") catch false)) return error.SkipZigTest;
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try net.fetch(.{ .url = "https://example.com/", .public_only = true }, 0);
    const got = try waitAnswersFor(&net, arena.allocator(), 1, 60_000);
    if (got[0].result) |r| {
        std.debug.print("\nnet live public_only: {d} {s}, {d} bytes\n", .{ r.status, r.url, r.body.len });
    } else |err| std.debug.print("\nnet live public_only: {t}\n", .{err});
    try testing.expectEqual(200, (try got[0].result).status);
}

test "review: chunk sizes a server makes up are refused, never a panic" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "ffffffffffffffff\r\nab",
        "1fffffffffffffffe\r\nab\r\n0\r\n\r\n",
        "zz\r\nab\r\n0\r\n\r\n",
        "\r\nab\r\n0\r\n\r\n",
        "2\nab\r\n0\r\n\r\n",
    }) |chunks| {
        var resp: [256]u8 = undefined;
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{s}", .{chunks}));
        try testing.expect(std.meta.isError((try t.one()).result));
    }
}

test "review: a Location with a line break or a space is a bad response, not a request line" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "/a\nX-Injected: 1", "/a b", "/a\x00b" }) |location| {
        var resp: [256]u8 = undefined;
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{location}));
        try testing.expectError(error.BadResponse, (try t.one()).result);
    }
}

test "review: a GET after a 303 leaves the body's headers behind" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/form"), .method = .POST, .body = "a=1", .headers = &.{
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "Content-Language", .value = "en" },
        .{ .name = "Content-Disposition", .value = "form-data" },
    } }, 0);
    _ = try t.answer("HTTP/1.1 303 See Other\r\nLocation: /done\r\nContent-Length: 0\r\n\r\n");
    const get = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(TestServer.headerOf(get, "content-type") == null);
    try testing.expect(TestServer.headerOf(get, "content-language") == null);
    try testing.expect(TestServer.headerOf(get, "content-disposition") == null);
    _ = try t.one();
}

test "review: sending a body counts as progress under the idle timeout, not connecting" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const big = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/up"), .method = .PUT, .body = big, .timeouts = .{ .connect_ms = 100, .idle_ms = 10_000, .total_ms = null } }, 0);
    const c = try t.server.accept(); // the head, not the body: the sender stalls
    defer TestServer.done(c);
    try waitQuiet(&t.net);
    _ = t.net.poll(0);
    try testing.expectEqual(10_000, firstDeadline(&t.net));
}

test "review: a gzip body whose check doesn't match, or with bytes after it, is a bad response" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const good = gzipStored(&gz, "squeezed text");
    var bad: [128]u8 = undefined;
    @memcpy(bad[0..good.len], good);
    bad[good.len - 5] ^= 1; // the CRC
    var extra: [140]u8 = undefined;
    @memcpy(extra[0..good.len], good);
    @memcpy(extra[good.len..][0..4], "junk");
    for ([_][]const u8{ bad[0..good.len], extra[0 .. good.len + 4] }) |body| {
        var resp: [256]u8 = undefined;
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
        try testing.expectError(error.BadResponse, (try t.one()).result);
    }
}

test "review: no body after HEAD, 204 or 304, and a 100 Continue is passed over" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .method = .HEAD }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n");
    const head = try (try t.one()).result;
    try testing.expectEqual(0, head.body.len);
    try testing.expectEqualStrings("1000", head.header("content-length").?);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 204 No Content\r\n\r\n");
    try testing.expectEqual(204, (try (try t.one()).result).status);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    _ = try t.answer("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectEqualStrings("ok", (try (try t.one()).result).body);
}

test "review: no limit on the body is no limit, not an overflow" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = std.math.maxInt(u64) } }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectEqualStrings("ok", (try (try t.one()).result).body);
}

test "review: ending the requests while one waits on a silent server returns, leaking nothing" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    errdefer TestServer.done(c);
    _ = try c.readRequest();
    try waitQuiet(&t.net);
    // Ended with the server still silent and connected: only then closed.
    t.net.deinit();
    t.net = .init(testing.allocator);
    TestServer.done(c);
}

test "review: an uppercase scheme is the same scheme (RFC 3986 §3.1)" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var upper: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    @memcpy(upper[0..url.len], url);
    @memcpy(upper[0..4], "HTTP");
    _ = try t.net.fetch(.{ .url = upper[0..url.len] }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    const r = try (try t.one()).result;
    try testing.expectEqualStrings("ok", r.body);
    try testing.expect(std.mem.startsWith(u8, r.url, "http://"));
}

test "review: trailers count every byte of their line ends, up to the limit and no further" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const head = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\n";
    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(testing.allocator);
    // One trailer line and the empty line: 3 + k + 2 + 2 bytes.
    for ([_]usize{ Transfer.max_trailers - 7, Transfer.max_trailers - 6 }, [_]bool{ true, false }) |k, fits| {
        resp.clearRetainingCapacity();
        try resp.appendSlice(testing.allocator, head);
        try resp.appendSlice(testing.allocator, "X: ");
        try resp.appendNTimes(testing.allocator, 'a', k);
        try resp.appendSlice(testing.allocator, "\r\n\r\n");
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(resp.items);
        const got = (try t.one()).result;
        if (fits) {
            try testing.expectEqualStrings("a", (try got).body);
        } else try testing.expectError(error.TooLarge, got);
    }
}

test "review: connecting, then sending, restarts the quiet budget at the poll that sees it" {
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = testing.io;
    var job: Job = .{
        .net = &net,
        .id = 1,
        .owned = &.{},
        .url = "",
        .method = .GET,
        .headers = &.{},
        .body = null,
        .timeouts = .{ .connect_ms = 5000, .idle_ms = 100, .total_ms = null },
        .limits = .{},
        .started_ms = 0,
        .since_ms = 0,
        .own = true, // no look for progress: poll says the deadline
    };
    try net.jobs.append(testing.allocator, &job);
    defer net.jobs.clearRetainingCapacity();
    // Progress seen while connecting; the worker then connected, with no
    // step since (its next one not yet made).
    job.progress.store(1, .release);
    try testing.expectEqual(5000, net.poll(0));
    job.connected.store(true, .release);
    try testing.expectEqual(300, net.poll(200)); // idle from 200, not from 0
    try testing.expect(!job.stop.isSet());
}

test "review: an answer releases a wait blocked on the loop's waker" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t: TestCase = try .init();
    defer t.deinit();
    var waker: Waker = .init(); // with its eventfd, as the loop waits on it
    defer waker.deinit();
    try testing.expect(waker.fd >= 0);
    t.net.waker = &waker;
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    _ = waker.take(); // its start's, a first change to show (#913)
    try testing.expect(!woken(&waker)); // nothing yet: the wait below blocks
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    // A wait on the fd alone, as `Ui.run`'s: only the answer's wake can
    // end it (5 s is the test failing).
    var p = [_]std.os.linux.pollfd{.{ .fd = waker.fd, .events = std.os.linux.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, std.os.linux.poll(&p, 1, 5000));
    try testing.expect(!waker.take()); // a nudge (#835): the loop looks, no frame asked
    _ = try (try t.one()).result;
}

test "review: release ends the requests and lets go of the Io and the client" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try waitQuiet(&t.net);
    t.net.release();
    try testing.expect(t.net.io == null);
    try testing.expect(t.net.client == null);
    try testing.expectError(error.NoIo, t.net.fetch(.{ .url = t.url(&buf, "/") }, 0));
    // Answered cancelled, heard once an Io is back.
    t.net.io = testing.io;
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    try testing.expectError(error.Cancelled, got.result);
}

// Downloads (#517).

/// Test-only: an allocator failing (`failing`) only on `thread`, the
/// test's own: a request's start fails, its work never does.
const ThreadFailing = struct {
    thread: std.Thread.Id,
    failing: std.testing.FailingAllocator,

    fn allocator(st: *@This()) std.mem.Allocator {
        return .{ .ptr = st, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const st: *@This() = @ptrCast(@alignCast(ctx));
        if (std.Thread.getCurrentId() == st.thread) return st.failing.allocator().rawAlloc(len, a, ra);
        return testing.allocator.rawAlloc(len, a, ra);
    }
    fn resize(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        return testing.allocator.rawResize(m, a, n, ra);
    }
    fn remap(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return testing.allocator.rawRemap(m, a, n, ra);
    }
    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, a, ra);
    }
};

const DownloadCase = struct {
    t: TestCase,
    tmp: testing.TmpDir,
    path_buf: [256]u8 = undefined,
    part_buf: [256]u8 = undefined,
    path: []const u8 = "",
    part: []const u8 = "",
    url_buf: [64]u8 = undefined,

    fn init(d: *DownloadCase) !void {
        d.t = try .init();
        d.tmp = testing.tmpDir(.{});
        d.path = try std.fmt.bufPrint(&d.path_buf, ".zig-cache/tmp/{s}/f", .{d.tmp.sub_path});
        d.part = try std.fmt.bufPrint(&d.part_buf, ".zig-cache/tmp/{s}/f.part", .{d.tmp.sub_path});
    }

    fn deinit(d: *DownloadCase) void {
        d.t.deinit();
        d.tmp.cleanup();
    }

    fn url(d: *DownloadCase, path: []const u8) []const u8 {
        return d.t.url(&d.url_buf, path);
    }

    fn start(d: *DownloadCase, opts: Download) !u32 {
        return d.t.net.download(d.url("/file"), d.path, opts, 0);
    }

    fn one(d: *DownloadCase) !Downloaded {
        const io = testing.io;
        var waited: usize = 0;
        while (true) : (waited += 1) {
            if (d.t.net.answered()) break;
            if (waited > 5000) return error.TestTimedOut;
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        const got = try d.t.net.takeDownloads(d.t.arena.allocator());
        try testing.expectEqual(1, got.len);
        return got[0];
    }

    fn read(d: *DownloadCase, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, d.t.arena.allocator(), .limited(1 << 20));
    }

    fn exists(d: *DownloadCase, path: []const u8) bool {
        _ = d;
        std.Io.Dir.cwd().access(testing.io, path, .{}) catch return false;
        return true;
    }
};

fn sha(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

test "download: an HTTP date read or refused, every prefix and byte flip without a panic" {
    const good = "Wed, 09 Dec 2026 10:00:00 GMT";
    try testing.expectEqual(1796810400, httpDate(good).?);
    try testing.expectEqual(784111777, httpDate("Sun, 06 Nov 1994 08:49:37 GMT").?);
    for ([_][]const u8{ "Wed, 31 Feb 2026 10:00:00 GMT", "Wed, 09 Dec 2026 24:00:00 GMT", "Wed, 09 Dez 2026 10:00:00 GMT", "Wednesday, 09-Dec-26 10:00:00 GMT", "Wed Dec  9 10:00:00 2026" }) |bad|
        try testing.expectEqual(null, httpDate(bad));
    for (0..good.len) |n| _ = httpDate(good[0..n]);
    var b: [good.len]u8 = good.*;
    for (0..b.len) |i| for (0..256) |x| {
        b[i] = @intCast(x);
        _ = httpDate(&b);
        b[i] = good[i];
    };
}

test "download: Content-Range read or refused, every prefix and byte flip without a panic" {
    const r = contentRange("bytes 4-9/10").?;
    try testing.expectEqual(4, r.first);
    try testing.expectEqual(9, r.last);
    try testing.expectEqual(10, r.complete.?);
    try testing.expectEqual(null, contentRange("bytes 4-9/*").?.complete);
    for ([_][]const u8{ "bytes 9-4/10", "bytes 4-9/9", "bytes */10", "bits 4-9/10", "bytes 4-/10", "bytes -4-9/10", "bytes 4-9/", "bytes 99999999999999999999-9/10", "bytes 4-9/10 " }) |bad|
        try testing.expectEqual(null, contentRange(bad));
    const good = "bytes 100-199/1000";
    for (0..good.len) |n| _ = contentRange(good[0..n]);
    var b: [good.len]u8 = good.*;
    for (0..b.len) |i| for (0..256) |x| {
        b[i] = @intCast(x);
        _ = contentRange(&b);
        b[i] = good[i];
    };
}

test "download: the file saved through its .part, progress by its length, identity asked" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    const id = try d.start(.{});
    const c = try d.t.server.accept();
    defer TestServer.done(c);
    const head = try c.readRequest();
    try testing.expectEqualStrings("identity", TestServer.headerOf(head, "accept-encoding").?);
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
    var got: []const Progress = &.{};
    for (0..5000) |_| {
        got = try d.t.net.progress(d.t.arena.allocator());
        if (got.len == 1 and got[0].received == 4) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(id, got[0].id);
    try testing.expectEqual(4, got[0].received);
    try testing.expectEqual(10, got[0].total.?);
    try testing.expectApproxEqAbs(0.4, got[0].fraction().?, 0.001);
    try testing.expect(got[0].download);
    try testing.expectEqual(null, got[0].send_total);
    try c.send("456789");
    const saved = try (try d.one()).result;
    try testing.expect(saved.ok());
    try testing.expectEqual(200, saved.status);
    try testing.expectEqual(10, saved.size);
    try testing.expectEqual(0, saved.resumed);
    try testing.expectEqual(sha("0123456789"), saved.sha256);
    try testing.expectEqualStrings("0123456789", try d.read(d.path));
    try testing.expect(!d.exists(d.part));
    try testing.expectEqual(0, (try d.t.net.progress(d.t.arena.allocator())).len);
}

test "download: chunked, its total unknown" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    _ = try d.start(.{});
    const c = try d.t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n");
    var got: []const Progress = &.{};
    for (0..5000) |_| {
        got = try d.t.net.progress(d.t.arena.allocator());
        if (got.len == 1 and got[0].received == 3) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(null, got[0].total);
    try testing.expectEqual(null, got[0].fraction());
    try c.send("2\r\nde\r\n0\r\n\r\n");
    _ = try (try d.one()).result;
    try testing.expectEqualStrings("abcde", try d.read(d.path));
}

test "download: a dropped connection resumed with Range and If-Range, the prefix hashed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "ETag: \"v1\"", "\"v1\"" },
        // A strong date: sent a minute or more before the response.
        .{ "Last-Modified: Wed, 09 Dec 2026 10:00:00 GMT\r\nDate: Wed, 09 Dec 2026 10:05:00 GMT", "Wed, 09 Dec 2026 10:00:00 GMT" },
    };
    for (cases) |case| {
        const validator, const sent = case;
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        var resp: [256]u8 = undefined;
        _ = try d.start(.{ .resumable = true });
        _ = try d.t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\n{s}\r\nContent-Length: 10\r\n\r\n0123", .{validator}));
        try testing.expectError(error.Network, (try d.one()).result);
        try testing.expectEqualStrings("0123", try d.read(d.part));
        try testing.expect(!d.exists(d.path));

        _ = try d.start(.{ .resumable = true, .sha256 = sha("0123456789") });
        const head = try d.t.answer("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 4-9/10\r\nContent-Length: 6\r\n\r\n456789");
        try testing.expectEqualStrings("bytes=4-", TestServer.headerOf(head, "range").?);
        try testing.expectEqualStrings(sent, TestServer.headerOf(head, "if-range").?);
        const saved = try (try d.one()).result;
        try testing.expectEqual(4, saved.resumed);
        try testing.expectEqual(10, saved.size);
        try testing.expectEqualStrings("0123456789", try d.read(d.path));
        try testing.expect(!d.exists(d.part));
    }
}

/// A resumable download cut after 4 bytes with `validator`: `.part`
/// holds "0123".
fn cutShort(d: *DownloadCase, validator: []const u8) !void {
    var resp: [256]u8 = undefined;
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\n{s}Content-Length: 10\r\n\r\n0123", .{validator}));
    try testing.expectError(error.Network, (try d.one()).result);
}

test "download: a changed file starts over, nothing spliced" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try cutShort(&d, "ETag: \"v1\"\r\n");
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nETag: \"v2\"\r\nContent-Length: 8\r\n\r\nABCDEFGH");
    const saved = try (try d.one()).result;
    try testing.expectEqual(0, saved.resumed);
    try testing.expectEqualStrings("ABCDEFGH", try d.read(d.path));
}

test "download: no Range without a validator to trust; a 206 that doesn't fit is a bad response" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // A weak ETag, none at all: started over.
    for ([_][]const u8{ "ETag: W/\"v1\"\r\n", "" }) |validator| {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        try cutShort(&d, validator);
        _ = try d.start(.{ .resumable = true });
        const head = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expectEqual(null, TestServer.headerOf(head, "range"));
        _ = try (try d.one()).result;
    }
    // Another URL's part, a value someone else wrote: started over.
    {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        try cutShort(&d, "ETag: \"v1\"\r\n");
        var other: [64]u8 = undefined;
        _ = try d.t.net.download(d.t.url(&other, "/other"), d.path, .{ .resumable = true }, 0);
        const head = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expectEqual(null, TestServer.headerOf(head, "range"));
        _ = try (try d.one()).result;
        try cutShort(&d, "ETag: \"v1\"\r\n");
        const f = try std.Io.Dir.cwd().openFile(testing.io, d.part, .{ .mode = .read_write });
        defer f.close(testing.io);
        const junk = "\x00\xff\r\n not hex";
        _ = std.os.linux.fsetxattr(f.handle, xattr_name, junk, junk.len, 0);
        _ = try d.start(.{ .resumable = true });
        const head2 = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expectEqual(null, TestServer.headerOf(head2, "range"));
        _ = try (try d.one()).result;
    }
    // A 206 from elsewhere in the file: the part kept as it was.
    {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        try cutShort(&d, "ETag: \"v1\"\r\n");
        _ = try d.start(.{ .resumable = true });
        _ = try d.t.answer("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 2-9/10\r\nContent-Length: 8\r\n\r\n23456789");
        try testing.expectError(error.BadResponse, (try d.one()).result);
        try testing.expectEqualStrings("0123", try d.read(d.part));
    }
    // A 206 to a request that asked no range.
    {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        _ = try d.start(.{});
        _ = try d.t.answer("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-1/10\r\nContent-Length: 2\r\n\r\nok");
        try testing.expectError(error.BadResponse, (try d.one()).result);
        try testing.expect(!d.exists(d.path));
    }
}

test "download: a 416 on resume asks once more without a range" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try cutShort(&d, "ETag: \"v1\"\r\n");
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */3\r\nContent-Length: 0\r\n\r\n");
    const head = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nnew");
    try testing.expectEqual(null, TestServer.headerOf(head, "range"));
    _ = try (try d.one()).result;
    try testing.expectEqualStrings("new", try d.read(d.path));
}

test "download: a checksum that doesn't match: nothing in place, the part gone even when resumable" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    _ = try d.start(.{ .resumable = true, .sha256 = sha("something else") });
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectError(error.Checksum, (try d.one()).result);
    try testing.expect(!d.exists(d.path));
    try testing.expect(!d.exists(d.part));
}

test "download: a disk that's full, a folder that isn't there: a file error, nothing left" {
    {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        var buf: [256]u8 = undefined;
        const nowhere = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/no/such/f", .{d.tmp.sub_path});
        _ = try d.t.net.download(d.url("/file"), nowhere, .{}, 0);
        try testing.expectError(error.File, (try d.one()).result);
    }
    if (builtin.os.tag != .linux) return;
    std.Io.Dir.cwd().access(testing.io, "/dev/full", .{}) catch return;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try d.tmp.dir.symLink(testing.io, "/dev/full", "f.part", .{});
    _ = try d.start(.{});
    _ = d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok") catch {}; // may hang up first
    try testing.expectError(error.File, (try d.one()).result);
    try testing.expect(!d.exists(d.path));
    try testing.expectError(error.FileNotFound, d.tmp.dir.readLink(testing.io, "f.part", &buf_link));
}
var buf_link: [64]u8 = undefined;

test "download: cancel deletes the part, keeps a resumable one, and loses to a file in place" {
    inline for (.{ false, true }) |resumable| {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        const id = try d.start(.{ .resumable = resumable });
        const c = try d.t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: 10\r\n\r\n0123");
        for (0..5000) |_| {
            const p = try d.t.net.progress(d.t.arena.allocator());
            if (p.len == 1 and p[0].received == 4) break;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        d.t.net.cancel(id);
        try testing.expectError(error.Cancelled, (try d.one()).result);
        try testing.expectEqual(resumable, d.exists(d.part));
        try testing.expect(!d.exists(d.path));
    }
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    const id = try d.start(.{});
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    for (0..5000) |_| {
        if (d.t.net.answered()) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    d.t.net.cancel(id);
    try testing.expectEqual(2, (try (try d.one()).result).size);
    try testing.expectEqualStrings("ok", try d.read(d.path));
}

test "download: a 404 is an answer and writes nothing; a resumable part stays as it was" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try cutShort(&d, "ETag: \"v1\"\r\n");
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nnot found");
    const saved = try (try d.one()).result;
    try testing.expectEqual(404, saved.status);
    try testing.expect(!saved.ok());
    try testing.expect(!d.exists(d.path));
    try testing.expectEqualStrings("0123", try d.read(d.part));
    _ = try d.start(.{});
    _ = try d.t.answer("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
    try testing.expect(!(try (try d.one()).result).ok());
    try testing.expect(!d.exists(d.part));
}

test "download: past the limit, by its length before a byte or as it comes" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    _ = try d.start(.{ .limits = .{ .body_bytes = 4 } });
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n01234");
    try testing.expectError(error.TooLarge, (try d.one()).result);
    _ = try d.start(.{ .limits = .{ .body_bytes = 4 } });
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n01234\r\n0\r\n\r\n");
    try testing.expectError(error.TooLarge, (try d.one()).result);
    try testing.expect(!d.exists(d.part));
    try testing.expect(!d.exists(d.path));
    const defaults: Download = .{};
    try testing.expectEqual(null, defaults.timeouts.total_ms);
}

test "download: refused at once: a path that isn't one, one in use, headers that are zui's" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    const long: [max_path + 1]u8 = @splat('a');
    for ([_][]const u8{ "", "a\x00b", "dir/", &long }) |p|
        try testing.expectError(error.InvalidPath, d.t.net.download(d.url("/"), p, .{}, 0));
    for ([_][]const u8{ "Range", "If-Range", "Accept-Encoding" }) |name|
        try testing.expectError(error.InvalidHeader, d.start(.{ .headers = &.{.{ .name = name, .value = "x" }} }));
    _ = try d.start(.{});
    try testing.expectError(error.PathInUse, d.start(.{}));
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    _ = try (try d.one()).result;
}

test "download: a fetch and a download answered together each go to their own list" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    var buf: [64]u8 = undefined;
    const fid = try d.t.net.fetch(.{ .url = d.t.url(&buf, "/a") }, 0);
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\na");
    const did = try d.start(.{});
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nb");
    for (0..5000) |_| {
        if (!d.t.net.busy()) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    const a = d.t.arena.allocator();
    const downloads = try d.t.net.takeDownloads(a);
    try testing.expectEqual(1, downloads.len);
    try testing.expectEqual(did, downloads[0].id);
    const fetches = try d.t.net.take(a);
    try testing.expectEqual(1, fetches.len);
    try testing.expectEqual(fid, fetches[0].id);
    try testing.expectEqual(0, (try d.t.net.takeDownloads(a)).len);
    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
    _ = try d.start(.{});
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nc");
    for (0..5000) |_| {
        if (d.t.net.answered()) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectError(error.OutOfMemory, d.t.net.takeDownloads(failing.allocator()));
    try testing.expectEqual(1, (try d.t.net.takeDownloads(a)).len);
}

test "download: out of memory starting one leaks nothing" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    // The client made first: it keeps the allocator it was made with.
    _ = try d.start(.{});
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    _ = try (try d.one()).result;
    // Failures only in what this thread allocates (the start), the
    // allocator installed until the work is done: the work never meets
    // it failing, nor outlives it.
    var starting: ThreadFailing = .{ .thread = std.Thread.getCurrentId(), .failing = undefined };
    d.t.net.gpa = starting.allocator();
    defer d.t.net.gpa = testing.allocator;
    var i: usize = 0;
    while (true) : (i += 1) {
        starting.failing = .init(testing.allocator, .{ .fail_index = i });
        if (d.start(.{})) |_| break else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    _ = try (try d.one()).result;
}

test "download: a stalled one with no deadlines asks the loop nothing, never at once" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    _ = try d.start(.{ .timeouts = .{ .connect_ms = null, .idle_ms = null, .total_ms = null } });
    const c = try d.t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try waitQuiet(&d.t.net);
    try testing.expectEqual(null, d.t.net.poll(1000));
    try testing.expect(!d.t.net.progressed(1000));
    try testing.expectEqual(null, d.t.net.poll(2000));
}

test "download: a 206 longer than its range is cut off and the part starts over next time" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try cutShort(&d, "ETag: \"v1\"\r\n");
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 4-9/10\r\nTransfer-Encoding: chunked\r\n\r\nc\r\n456789XXXXXX\r\n0\r\n\r\n");
    try testing.expectError(error.BadResponse, (try d.one()).result);
    try testing.expectEqualStrings("0123", try d.read(d.part));
    _ = try d.start(.{ .resumable = true });
    const head = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectEqual(null, TestServer.headerOf(head, "range"));
    _ = try (try d.one()).result;
}

test "download: a 206 whose unit is in capitals is read; a 204 writes nothing and doesn't wait" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try cutShort(&d, "ETag: \"v1\"\r\n");
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer("HTTP/1.1 206 Partial Content\r\nContent-Range: Bytes 4-9/10\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n456789\r\n0\r\n\r\n");
    try testing.expectEqual(10, (try (try d.one()).result).size);
    _ = try d.start(.{ .timeouts = .{ .idle_ms = null, .connect_ms = null } });
    const c = try d.t.server.accept();
    defer TestServer.done(c); // held open: a 204 has no body to wait for
    _ = try c.readRequest();
    try c.send("HTTP/1.1 204 No Content\r\n\r\n");
    const saved = try (try d.one()).result;
    try testing.expect(!saved.ok());
    try testing.expectEqualStrings("0123456789", try d.read(d.path));
}

test "download: a resumed 206 of unknown length isn't taken for the file's end" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try cutShort(&d, "ETag: \"v1\"\r\n");
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 4-6/*\r\nContent-Length: 3\r\n\r\n456");
    try testing.expectError(error.BadResponse, (try d.one()).result);
    try testing.expect(!d.exists(d.path));
    try testing.expectEqualStrings("0123", try d.read(d.part));
}

test "download: Last-Modified resumes only when Date says it is a minute old" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const modified = "Last-Modified: Wed, 09 Dec 2026 10:00:00 GMT\r\n";
    const cases = [_]struct { []const u8, bool }{
        .{ modified, false },
        .{ modified ++ "Date: Wed, 09 Dec 2026 10:00:00 GMT\r\n", false },
        .{ modified ++ "Date: Wed, 09 Dec 2026 10:00:59 GMT\r\n", false },
        .{ modified ++ "Date: Wed, 09 Dec 2026 10:01:00 GMT\r\n", true },
        .{ modified ++ "Date: Wed, 09 Dec 2026 10:01:00 UTC\r\n", false },
        .{ "Last-Modified: 9 Dec 2026\r\nDate: Thu, 10 Dec 2026 10:00:00 GMT\r\n", false },
        .{ "ETag: \"v1\"\r\nDate: Wed, 09 Dec 2026 10:00:00 GMT\r\n", true },
    };
    for (cases) |case| {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        try cutShort(&d, case[0]);
        _ = try d.start(.{ .resumable = true });
        const head = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
        try testing.expectEqual(case[1], TestServer.headerOf(head, "if-range") != null);
        try testing.expectEqual(case[1], TestServer.headerOf(head, "range") != null);
        _ = try (try d.one()).result;
    }
}

test "download: a resume asks its range only of the target it was saved from" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    const moved = "HTTP/1.1 302 Found\r\nLocation: /old\r\nContent-Length: 0\r\n\r\n";
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer(moved);
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: 10\r\n\r\n0123");
    try testing.expectError(error.Network, (try d.one()).result);
    // The same target: the range goes to it, not to the hop before.
    _ = try d.start(.{ .resumable = true });
    try testing.expectEqual(null, TestServer.headerOf(try d.t.answer(moved), "range"));
    const there = try d.t.answer("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: 10\r\n\r\n0123");
    try testing.expectEqualStrings("bytes=4-", TestServer.headerOf(there, "range").?);
    try testing.expectError(error.Network, (try d.one()).result);
    // Another target, same ETag: the whole file.
    _ = try d.start(.{ .resumable = true });
    _ = try d.t.answer("HTTP/1.1 302 Found\r\nLocation: /new\r\nContent-Length: 0\r\n\r\n");
    const new = try d.t.answer("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectEqual(null, TestServer.headerOf(new, "range"));
    try testing.expectEqual(null, TestServer.headerOf(new, "if-range"));
    _ = try (try d.one()).result;
    try testing.expectEqualStrings("ok", try d.read(d.path));
}

test "download: a resumed transfer cut short or cancelled keeps what it had and resumes again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const rest = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 6-9/10\r\nContent-Length: 4\r\n\r\n6789";
    {
        var d: DownloadCase = undefined;
        try d.init();
        defer d.deinit();
        try cutShort(&d, "ETag: \"v1\"\r\n");
        _ = try d.start(.{ .resumable = true });
        _ = try d.t.answer("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 4-9/10\r\nContent-Length: 6\r\n\r\n45");
        try testing.expectError(error.Network, (try d.one()).result);
        _ = try d.start(.{ .resumable = true, .sha256 = sha("0123456789") });
        try testing.expectEqualStrings("bytes=6-", TestServer.headerOf(try d.t.answer(rest), "range").?);
        try testing.expectEqual(6, (try (try d.one()).result).resumed);
        try testing.expectEqualStrings("0123456789", try d.read(d.path));
    }
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try cutShort(&d, "ETag: \"v1\"\r\n");
    const id = try d.start(.{ .resumable = true });
    const c = try d.t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 4-9/10\r\nContent-Length: 6\r\n\r\n45");
    for (0..5000) |_| {
        const p = try d.t.net.progress(d.t.arena.allocator());
        if (p.len == 1 and p[0].received == 6) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    d.t.net.cancel(id);
    try testing.expectError(error.Cancelled, (try d.one()).result);
    _ = try d.start(.{ .resumable = true, .sha256 = sha("0123456789") });
    try testing.expectEqualStrings("bytes=6-", TestServer.headerOf(try d.t.answer(rest), "range").?);
    _ = try (try d.one()).result;
    try testing.expectEqualStrings("0123456789", try d.read(d.path));
}

test "download: a cancel before the rename leaves the destination as it was" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    try d.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "old" });
    d.t.net.test_before_commit = struct {
        fn cancel(net: *Net, id: u32) void {
            net.cancel(id); // as if pressed while the part syncs
        }
    }.cancel;
    _ = try d.start(.{});
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    try testing.expectError(error.Cancelled, (try d.one()).result);
    try testing.expectEqualStrings("old", try d.read(d.path));
    try testing.expect(!d.exists(d.part));
}

test "download: a path and its .part are both reserved, ./f the same as f" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    var buf: [300]u8 = undefined;
    _ = try d.start(.{});
    try testing.expectError(error.PathInUse, d.t.net.download(d.url("/file"), d.part, .{}, 0));
    try testing.expectError(error.PathInUse, d.t.net.download(d.url("/file"), try std.fmt.bufPrint(&buf, "./{s}", .{d.path}), .{}, 0));
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    _ = try (try d.one()).result;
    // One saving to f.part: f's part is its path.
    _ = try d.t.net.download(d.url("/file"), d.part, .{}, 0);
    try testing.expectError(error.PathInUse, d.start(.{}));
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    _ = try (try d.one()).result;
}

test "review: a relative path and the absolute path of its .part clash" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    _ = try d.start(.{});
    const cwd = try std.process.currentPathAlloc(testing.io, testing.allocator);
    defer testing.allocator.free(cwd);
    const abs = try std.fs.path.join(testing.allocator, &.{ cwd, d.part });
    defer testing.allocator.free(abs);
    try testing.expectError(error.PathInUse, d.t.net.download(d.url("/file"), abs, .{}, 0));
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    _ = try (try d.one()).result;
}

test "review: only a quoted, strong ETag is kept to resume with" {
    try testing.expect(strongEtag("\"v1\""));
    try testing.expect(strongEtag("\"\""));
    try testing.expect(!strongEtag("W/\"v1\""));
    try testing.expect(!strongEtag("v1"));
    try testing.expect(!strongEtag("Wed, 09 Dec 2026 10:00:00 GMT"));
    try testing.expect(!strongEtag("\"a\"b\""));
    try testing.expect(!strongEtag("\"a b\""));
    try testing.expect(!strongEtag("\""));
}

test "download: learning its total asks a frame before a byte came" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    _ = try d.start(.{});
    const c = try d.t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n");
    for (0..5000) |_| {
        const p = try d.t.net.progress(d.t.arena.allocator());
        if (p.len == 1 and p[0].total != null) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(d.t.net.progressed(1000));
    try testing.expect(!d.t.net.progressed(2000)); // nothing new since
}

test "download: a byte past the limit never reaches the part" {
    var d: DownloadCase = undefined;
    try d.init();
    defer d.deinit();
    _ = try d.start(.{ .resumable = true, .limits = .{ .body_bytes = 4 } });
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nETag: \"v1\"\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n01234\r\n0\r\n\r\n");
    try testing.expectError(error.TooLarge, (try d.one()).result);
    try testing.expectEqualStrings("0123", try d.read(d.part));
    // Exactly at the limit is fine.
    _ = try d.start(.{ .limits = .{ .body_bytes = 4 } });
    _ = try d.t.answer("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n0123\r\n0\r\n\r\n");
    try testing.expectEqual(4, (try (try d.one()).result).size);
}

test "own requests are answered only to takeOwn; an app's answered with them still comes in take" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const own = try t.net.fetchOwn(.{ .url = t.url(&buf, "/own"), .method = .POST, .body = "x=1" }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecret");
    const app = try t.net.fetch(.{ .url = t.url(&buf, "/app") }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    // Both answered and waiting: take gives the app's alone.
    for (0..5000) |_| {
        if (!t.net.busy()) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    const a = t.arena.allocator();
    const apps = try t.net.take(a);
    try testing.expectEqual(1, apps.len);
    try testing.expectEqual(app, apps[0].id);
    try testing.expect(!t.net.answered());
    const got = try t.net.takeOwn(own, a);
    try testing.expectEqualStrings("secret", (try got.?.result).body);
    try testing.expectEqual(null, try t.net.takeOwn(own, a)); // once
    try testing.expect(!t.net.busy());
}

/// A stream's bytes as a test takes them (`waitChunks`).
const Streamed = struct {
    head: ?Response = null,
    data: std.ArrayList(u8) = .empty,
    /// The most data one chunk held.
    widest: usize = 0,
};

/// Takes chunks (real time, at most 5 s) until the head and `want`
/// bytes came, each stream's head before its bytes.
fn waitChunks(t: *TestCase, s: *Streamed, want: usize) !void {
    const arena = t.arena.allocator();
    for (0..5000) |_| {
        for (try t.net.takeChunks(arena)) |c| {
            if (c.head) |h| {
                try testing.expect(s.head == null);
                try testing.expectEqualStrings("", h.body);
                s.head = h;
            }
            try testing.expect(s.head != null);
            try s.data.appendSlice(arena, c.data);
            s.widest = @max(s.widest, c.data.len);
        }
        if (s.head != null and s.data.items.len >= want) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

test "stream: a chunked body comes as it arrives, its head first, then the answer without a body" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{} }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-A: b\r\n\r\n3\r\nabc\r\n");
    var s: Streamed = .{};
    try waitChunks(&t, &s, 3);
    try testing.expectEqualStrings("abc", s.data.items);
    try testing.expectEqual(200, s.head.?.status);
    try testing.expectEqualStrings("b", s.head.?.header("x-a").?);
    try testing.expectEqualStrings(t.url(&buf, "/"), s.head.?.url);
    try testing.expect(!t.net.answered()); // all taken, the rest not sent
    try c.send("4\r\ndefg\r\n0\r\n\r\n");
    try waitChunks(&t, &s, 7);
    const got = try t.one();
    try testing.expectEqual(id, got.id);
    const r = try got.result;
    try testing.expectEqual(200, r.status);
    try testing.expectEqualStrings("", r.body);
    try testing.expectEqualStrings("abcdefg", s.data.items);
}

test "stream: a body to the close comes as it arrives" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{} }, 0);
    const c = try t.server.accept();
    var open_ = true;
    defer if (open_) TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\n\r\none");
    var s: Streamed = .{};
    try waitChunks(&t, &s, 3);
    try c.send("two");
    try waitChunks(&t, &s, 6);
    TestServer.done(c);
    open_ = false;
    _ = try (try t.one()).result;
    try testing.expectEqualStrings("onetwo", s.data.items);
}

/// A gzip member of two stored blocks, `a` then `b`: the bytes, and
/// where the second block starts. `crc` off by one when `bad`.
fn gzipTwo(out: []u8, a: []const u8, b: []const u8, bad: bool) struct { []const u8, usize } {
    var w: Io.Writer = .fixed(out);
    w.writeAll(&.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff }) catch unreachable;
    var second: usize = 0;
    for ([_][]const u8{ a, b }, 0..) |part, i| {
        if (i == 1) second = w.end;
        w.writeByte(@intCast(i)) catch unreachable; // the second is the last
        w.writeInt(u16, @intCast(part.len), .little) catch unreachable;
        w.writeInt(u16, ~@as(u16, @intCast(part.len)), .little) catch unreachable;
        w.writeAll(part) catch unreachable;
    }
    var crc: std.hash.Crc32 = .init();
    crc.update(a);
    crc.update(b);
    w.writeInt(u32, crc.final() +% @intFromBool(bad), .little) catch unreachable;
    w.writeInt(u32, @intCast(a.len + b.len), .little) catch unreachable;
    return .{ w.buffered(), second };
}

test "stream: gzip decompressed as it comes; its check over every chunk" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_]bool{ false, true }) |bad| {
        var gz: [128]u8 = undefined;
        const body, const second = gzipTwo(&gz, "hello ", "world", bad);
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{} }, 0);
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        var resp: [256]u8 = undefined;
        try c.send(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body[0..second] }));
        var s: Streamed = .{};
        try waitChunks(&t, &s, 6);
        try testing.expectEqualStrings("hello ", s.data.items);
        try c.send(body[second..]);
        try waitChunks(&t, &s, 11);
        try testing.expectEqualStrings("hello world", s.data.items);
        const got = (try t.one()).result;
        if (bad) try testing.expectError(error.BadResponse, got) else _ = try got;
    }
}

test "stream: a slow sender's bytes come one by one, each restarting the idle timeout" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{}, .timeouts = .{ .idle_ms = 100, .total_ms = null } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n");
    var s: Streamed = .{};
    var now: i64 = 0;
    for ("slow!", 1..) |byte, n| {
        try c.send(&.{byte});
        try waitChunks(&t, &s, n);
        if (n == 5) break; // the last: done
        try waitQuiet(&t.net);
        now += 80;
        _ = t.net.poll(now);
    }
    try testing.expectEqualStrings("slow!", s.data.items);
    _ = try (try t.one()).result;
}

/// Waits (real time, at most 5 s) until the first request's reading is
/// paused by backpressure.
fn waitPaused(net: *Net) !void {
    for (0..5000) |_| {
        {
            net.mutex.lockUncancelable(testing.io);
            defer net.mutex.unlock(testing.io);
            if (net.jobs.items[0].paused.load(.acquire)) return;
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

test "stream: reading pauses at unread_bytes, paused is never idle, and a frame takes at most frame_bytes" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{ .unread_bytes = 8, .frame_bytes = 5 }, .timeouts = .{ .idle_ms = 1000, .total_ms = null } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    const all = "abcdefghijklmnopqrst";
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n" ++ all);
    try waitPaused(&t.net);
    {
        t.net.mutex.lockUncancelable(testing.io);
        defer t.net.mutex.unlock(testing.io);
        try testing.expectEqual(8, t.net.jobs.items[0].unread);
    }
    _ = t.net.poll(5000);
    _ = t.net.poll(10_000);
    try testing.expect(!t.net.jobs.items[0].timed_out.load(.acquire));
    var s: Streamed = .{};
    try waitChunks(&t, &s, 20);
    try testing.expectEqualStrings(all, s.data.items);
    try testing.expectEqual(5, s.widest);
    _ = try (try t.one()).result;
}

test "#920 review: a finished stream with more than a frame's bytes left wakes the loop for the next frame's" {
    var t: TestCase = try .init();
    defer t.deinit();
    var waker: Waker = .init();
    defer waker.deinit();
    t.net.waker = &waker;
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{ .unread_bytes = 8, .frame_bytes = 5 } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nabcdef");
    for (0..5000) |_| {
        t.net.mutex.lockUncancelable(testing.io);
        const finished = t.net.done.items.len == 1;
        t.net.mutex.unlock(testing.io);
        if (finished) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    _ = waker.take(); // its finishing's
    try testing.expectEqual(5, (try t.net.takeChunks(t.arena.allocator()))[0].data.len);
    try testing.expect(woken(&waker));
    try testing.expectEqual(1, (try t.net.takeChunks(t.arena.allocator()))[0].data.len);
    _ = try (try t.one()).result;
}

test "stream: a cancel ends it, paused or not: no more chunks, answered cancelled" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_]u32{ 1024, 4 }) |unread| {
        const id = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{ .unread_bytes = unread } }, 0);
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nabcdefgh");
        if (unread == 4) try waitPaused(&t.net) else {
            var s: Streamed = .{};
            try waitChunks(&t, &s, 8);
        }
        t.net.cancel(id);
        const got = try t.one();
        try testing.expectEqual(id, got.id);
        try testing.expectError(error.Cancelled, got.result);
        try testing.expectEqual(0, (try t.net.takeChunks(t.arena.allocator())).len);
    }
}

test "stream: a head with no body is a chunk of its own, then the answer" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .method = .HEAD, .stream = .{} }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 50\r\n\r\n");
    var s: Streamed = .{};
    try waitChunks(&t, &s, 0);
    try testing.expectEqual(0, s.data.items.len);
    _ = try (try t.one()).result;
}

test "stream: sizes of nothing, or unread past the most, are refused" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_]Stream{ .{ .unread_bytes = 0 }, .{ .frame_bytes = 0 }, .{ .unread_bytes = max_unread_bytes + 1 } }) |st|
        try testing.expectError(error.InvalidRequest, t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = st }, 0));
}

test "stream: chunks taken without memory stay for the next take; a cut-short stream's error comes after its bytes" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{} }, 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhal");
    while (true) {
        {
            t.net.mutex.lockUncancelable(testing.io);
            defer t.net.mutex.unlock(testing.io);
            if (t.net.done.items.len == 1) break;
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    // Its bytes not taken: no answer yet.
    try testing.expectEqual(0, (try t.net.take(t.arena.allocator())).len);
    for (0..4) |i| {
        var failing: std.testing.FailingAllocator = .init(t.arena.allocator(), .{ .fail_index = i });
        _ = t.net.takeChunks(failing.allocator()) catch continue;
        return error.TestUnexpectedResult; // took them with too little memory
    }
    var s: Streamed = .{};
    try waitChunks(&t, &s, 3);
    try testing.expectEqualStrings("hal", s.data.items);
    try testing.expectError(error.Network, (try t.one()).result);
}

test "stream: out of memory starting one leaks nothing" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0); // the client, made with the allocator it keeps
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    _ = try (try t.one()).result;
    var starting: ThreadFailing = .{ .thread = std.Thread.getCurrentId(), .failing = undefined };
    t.net.gpa = starting.allocator();
    defer t.net.gpa = testing.allocator;
    var i: usize = 0;
    while (true) : (i += 1) {
        starting.failing = .init(testing.allocator, .{ .fail_index = i });
        if (t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{} }, 0)) |_| break else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(i > 0);
    _ = try t.answer("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    var s: Streamed = .{};
    try waitChunks(&t, &s, 2);
    _ = try (try t.one()).result;
}

test "stream: two at once, a stream and a whole body: each stream's bytes in order under its id" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const a = try t.net.fetch(.{ .url = t.url(&buf, "/a"), .stream = .{ .frame_bytes = 3 } }, 0);
    const b = try t.net.fetch(.{ .url = t.url(&buf, "/b"), .stream = .{ .frame_bytes = 2 } }, 0);
    const whole = try t.net.fetch(.{ .url = t.url(&buf, "/w") }, 0);
    for (0..3) |_| {
        const c = try t.server.accept();
        defer TestServer.done(c);
        const head = try c.readRequest();
        const body = if (std.mem.startsWith(u8, head, "GET /a ")) "aaaaaaa" else if (std.mem.startsWith(u8, head, "GET /b ")) "bbbbb" else "w";
        var resp: [128]u8 = undefined;
        try c.send(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    }
    const arena = t.arena.allocator();
    var got_a: std.ArrayList(u8) = .empty;
    var got_b: std.ArrayList(u8) = .empty;
    var answers: std.ArrayList(Fetched) = .empty;
    for (0..5000) |_| {
        for (try t.net.takeChunks(arena)) |c| {
            try testing.expect(c.id == a or c.id == b);
            for (answers.items) |f| try testing.expect(f.id != c.id); // never after its answer
            try (if (c.id == a) &got_a else &got_b).appendSlice(arena, c.data);
        }
        try answers.appendSlice(arena, try t.net.take(arena));
        if (answers.items.len == 3) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    try testing.expectEqualStrings("aaaaaaa", got_a.items);
    try testing.expectEqualStrings("bbbbb", got_b.items);
    for (answers.items) |f| if (f.id == whole) try testing.expectEqualStrings("w", (try f.result).body);
}

test "review: a stream's body far past the pipe's buffer, sent with its head in one write, comes whole: identity, chunked, gzip" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const gpa = testing.allocator;
    var data: [64 * 1024]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
    var gz_buf: [70 * 1024]u8 = undefined;
    const gz = gzipStored(&gz_buf, &data);
    for (0..3) |kind| {
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(gpa);
        switch (kind) {
            0 => try resp.print(gpa, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ data.len, &data }),
            1 => try resp.print(gpa, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ data.len, &data }),
            else => try resp.print(gpa, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ gz.len, gz }),
        }
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{ .unread_bytes = 16 * 1024, .frame_bytes = 5000 } }, 0);
        _ = try t.answer(resp.items);
        var s: Streamed = .{};
        try waitChunks(&t, &s, data.len);
        try testing.expectEqualSlices(u8, &data, s.data.items);
        _ = try (try t.one()).result;
    }
}

/// Takes server events (real time, at most 5 s) at `now` until `n` came.
fn waitEvents(t: *TestCase, now: i64, n: usize) ![]const ServerEvent {
    var got: std.ArrayList(ServerEvent) = .empty;
    for (0..5000) |_| {
        try got.appendSlice(t.arena.allocator(), try t.net.takeEvents(t.arena.allocator(), now));
        if (got.items.len >= n) {
            try testing.expectEqual(n, got.items.len);
            return got.items;
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

const event_stream_head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n\r\n";

test "#920 review: out of memory while a stream's bytes are taken leaves them to take again: its open and events come once" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.listen(.{ .url = t.url(&buf, "/events") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    const body = "data: hi\n\ndata: there\n\n";
    try c.send(event_stream_head ++ body);
    for (0..5000) |_| {
        t.net.mutex.lockUncancelable(testing.io);
        const in = t.net.jobs.items.len == 1 and t.net.jobs.items[0].unread >= body.len;
        t.net.mutex.unlock(testing.io);
        if (in) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    var got: std.ArrayList(ServerEvent) = .empty;
    var k: usize = 0;
    while (got.items.len < 3 and k < 100) : (k += 1) {
        var failing: std.testing.FailingAllocator = .init(t.arena.allocator(), .{ .fail_index = k });
        const events = t.net.takeEvents(failing.allocator(), 10) catch continue;
        try got.appendSlice(t.arena.allocator(), events);
    }
    try testing.expectEqual(3, got.items.len);
    try testing.expect(got.items[0].kind == .open);
    try testing.expectEqualStrings("hi", got.items[1].kind.message.data);
    try testing.expectEqualStrings("there", got.items[2].kind.message.data);
}

test "#920 review: an event whose line came in an earlier chunk has room for its text when it ends" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.listen(.{ .url = t.url(&buf, "/events") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send(event_stream_head ++ "data: " ++ @as([4096]u8, @splat('x')));
    const opened = try waitEvents(&t, 10, 1);
    try testing.expect(opened[0].kind == .open);
    for (0..20) |_| _ = try t.net.takeEvents(t.arena.allocator(), 10); // the line's bytes, held
    try c.send("\n\n");
    const got = try waitEvents(&t, 20, 1);
    try testing.expectEqual(4096, got[0].kind.message.data.len);
}

test "listen: events as they come; the server closing reconnects after its retry, sending the last ID" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.listen(.{ .url = t.url(&buf, "/events") }, 0);
    {
        const c = try t.server.accept();
        defer TestServer.done(c);
        const head = try c.readRequest();
        try testing.expectEqualStrings("text/event-stream", TestServer.headerOf(head, "accept").?);
        try testing.expect(TestServer.headerOf(head, "last-event-id") == null);
        try c.send(event_stream_head ++ "retry: 1000\nid: 4\nevent: add\ndata: hi\ndata: there\n\n");
        const got = try waitEvents(&t, 10, 2);
        try testing.expectEqual(id, got[0].id);
        try testing.expect(got[0].kind == .open);
        const m = got[1].kind.message;
        try testing.expectEqualStrings("add", m.event);
        try testing.expectEqualStrings("hi\nthere", m.data);
        try testing.expectEqualStrings("4", m.id);
    }
    const lost = try waitEvents(&t, 20, 1);
    try testing.expectEqual(null, lost[0].kind.reconnecting.err);
    try testing.expectEqual(1000, lost[0].kind.reconnecting.in_ms);
    try testing.expectEqual(1020, t.net.poll(500)); // not yet: when
    try testing.expect(!t.net.busy());
    _ = t.net.poll(1020);
    try testing.expect(t.net.busy());
    const c = try t.server.accept();
    defer TestServer.done(c);
    const head = try c.readRequest();
    try testing.expectEqualStrings("4", TestServer.headerOf(head, "last-event-id").?);
    try c.send(event_stream_head ++ "data: again\n\n");
    const again = try waitEvents(&t, 1030, 2);
    try testing.expect(again[0].kind == .open);
    try testing.expectEqualStrings("again", again[1].kind.message.data);
    try testing.expectEqualStrings("4", again[1].kind.message.id);
    try testing.expectEqualStrings("message", again[1].kind.message.event);
}

test "#920 review: a listen with more headers than a connection has room for beside zui's own is refused" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var many: [max_headers - 2]Header = undefined;
    for (&many) |*h| h.* = .{ .name = "X-A", .value = "b" };
    try testing.expectError(error.InvalidHeader, t.net.listen(.{ .url = t.url(&buf, "/"), .headers = &many }, 0));
    try testing.expectEqual(0, t.net.sources.items.len);
}

test "listen: a 204, a 500 or a 200 of another type closes it for good" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{
        "HTTP/1.1 204 No Content\r\n\r\n",
        "HTTP/1.1 500 Oops\r\nContent-Type: text/event-stream\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 13\r\n\r\ndata: nope\n\n\n",
    }, [_]u16{ 204, 500, 200 }) |resp, status| {
        _ = try t.net.listen(.{ .url = t.url(&buf, "/") }, 0);
        _ = try t.answer(resp);
        const got = try waitEvents(&t, 0, 1);
        const closed = got[0].kind.closed;
        try testing.expectEqual(status, closed.status);
        if (status == 200) try testing.expectEqual(error.BadResponse, closed.err.?);
        // Nothing comes back.
        for (0..20) |_| {
            try testing.expectEqual(0, (try t.net.takeEvents(t.arena.allocator(), 0)).len);
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        _ = t.net.poll(1_000_000);
        try testing.expect(!t.net.busy());
        try testing.expectEqual(0, t.net.sources.items.len);
    }
}

test "listen: failing to connect backs off, doubling to the most" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const url = t.url(&buf, "/");
    const other: TestServer = try .start(testing.io);
    t.server.stop();
    t.server = other;
    _ = try t.net.listen(.{ .url = url, .retry_ms = 1000 }, 0);
    var now: i64 = 0;
    for ([_]u32{ 1000, 2000, 4000, 8000, 16000, 32000, max_backoff_ms, max_backoff_ms }) |want| {
        const got = try waitEvents(&t, now, 1);
        try testing.expectEqual(error.Network, got[0].kind.reconnecting.err.?);
        try testing.expectEqual(want, got[0].kind.reconnecting.in_ms);
        now += want;
        _ = t.net.poll(now);
    }
}

test "listen: an event starts the backoff over; a stream's bytes never reach the app's chunks, taken first or not" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.listen(.{ .url = t.url(&buf, "/"), .retry_ms = 1000 }, 0);
    var now: i64 = 0;
    // Two failures (no answer): 1000, then 2000.
    for ([_]u32{ 1000, 2000 }) |want| {
        {
            const c = try t.server.accept();
            defer TestServer.done(c);
            _ = try c.readRequest();
        }
        const got = try waitEvents(&t, now, 1);
        try testing.expect(got[0].kind.reconnecting.err != null);
        try testing.expectEqual(want, got[0].kind.reconnecting.in_ms);
        now += want;
        _ = t.net.poll(now);
    }
    // Opened, an event, closed cleanly: the reconnection time.
    {
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send(event_stream_head ++ "data: x\n\n");
        for (0..200) |_| {
            try testing.expectEqual(0, (try t.net.takeChunks(t.arena.allocator())).len);
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        const got = try waitEvents(&t, now, 2);
        try testing.expect(got[0].kind == .open);
    }
    const lost = try waitEvents(&t, now, 1);
    try testing.expectEqual(null, lost[0].kind.reconnecting.err);
    now += 1000;
    _ = t.net.poll(now);
    // The next failure waits the reconnection time again, not 4000.
    {
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
    }
    const again = try waitEvents(&t, now, 1);
    try testing.expect(again[0].kind.reconnecting.err != null);
    try testing.expectEqual(1000, again[0].kind.reconnecting.in_ms);
}

test "review of #803: a frame takes a stream's bytes up to frame_bytes, the rest in later ones" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.listen(.{ .url = t.url(&buf, "/"), .stream = .{ .frame_bytes = 64 } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    const one = "data: 0123456789\n\n"; // 18 bytes
    var all: [event_stream_head.len + 20 * one.len]u8 = undefined;
    @memcpy(all[0..event_stream_head.len], event_stream_head);
    for (0..20) |i| @memcpy(all[event_stream_head.len + i * one.len ..][0..one.len], one);
    try c.send(&all);
    var messages: usize = 0;
    for (0..5000) |_| {
        var in_call: usize = 0;
        for (try t.net.takeEvents(t.arena.allocator(), 0)) |e| if (e.kind == .message) {
            in_call += 1;
        };
        // 64 bytes hold at most 4 of them (a partial one completed next).
        try testing.expect(in_call <= 4);
        messages += in_call;
        if (messages == 20) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
}

test "review of #803: the server's retry is held to 500 ms .. max_backoff_ms; a clean close with no event backs off" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.listen(.{ .url = t.url(&buf, "/"), .retry_ms = 1000 }, 0);
    var now: i64 = 0;
    // Opened and closed with no event, twice: backing off, doubling.
    for ([_]u32{ 1000, 2000 }) |want| {
        {
            const c = try t.server.accept();
            defer TestServer.done(c);
            _ = try c.readRequest();
            try c.send(event_stream_head);
            _ = try waitEvents(&t, now, 1);
        }
        const lost = try waitEvents(&t, now, 1);
        try testing.expectEqual(null, lost[0].kind.reconnecting.err);
        try testing.expectEqual(want, lost[0].kind.reconnecting.in_ms);
        now += want;
        _ = t.net.poll(now);
    }
    // An event, then a retry too short or too long: held in bounds.
    inline for (.{ "retry: 1\ndata: x\n\n", "retry: 99999999\ndata: x\n\n" }, .{ min_retry_ms, max_backoff_ms }) |body, want| {
        {
            const c = try t.server.accept();
            defer TestServer.done(c);
            _ = try c.readRequest();
            try c.send(event_stream_head ++ body);
            _ = try waitEvents(&t, now, 2);
        }
        const lost = try waitEvents(&t, now, 1);
        try testing.expectEqual(want, lost[0].kind.reconnecting.in_ms);
        now += want;
        _ = t.net.poll(now);
    }
}

test "listen: stopping ends it: no more events, nothing reconnects" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.listen(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send(event_stream_head ++ "data: one\n\n");
    _ = try waitEvents(&t, 0, 2);
    t.net.unlisten(id);
    c.send("data: two\n\n") catch {};
    for (0..50) |_| {
        try testing.expectEqual(0, (try t.net.takeEvents(t.arena.allocator(), 0)).len);
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    _ = t.net.poll(1_000_000);
    try testing.expect(!t.net.busy());
    try testing.expectEqual(0, t.net.sources.items.len);
    try testing.expect(!t.net.answered());
}

test "listen: its bytes aren't an app's chunks or answers; an event too big is dropped and the stream goes on" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.listen(.{ .url = t.url(&buf, "/"), .max_event = 8 }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send(event_stream_head ++ "data: far too big\n\ndata: ok\n\n");
    const got = try waitEvents(&t, 0, 2);
    try testing.expectEqualStrings("ok", got[1].kind.message.data);
    try testing.expectEqual(0, (try t.net.takeChunks(t.arena.allocator())).len);
    try testing.expectEqual(0, (try t.net.take(t.arena.allocator())).len);
}

test "listen: refused at once as fetch refuses" {
    var t: TestCase = try .init();
    defer t.deinit();
    try testing.expectError(error.InvalidUrl, t.net.listen(.{ .url = "ftp://x/" }, 0));
    try testing.expectError(error.InvalidHeader, t.net.listen(.{ .url = "http://x/", .headers = &.{.{ .name = "Last-Event-ID", .value = "1" }} }, 0));
    try testing.expectEqual(0, t.net.sources.items.len);
}

/// Waits (real time, at most 5 s) until one request is listed and
/// `ok(it, want)`; returns it.
fn waitEntry(t: *TestCase, comptime ok: fn (Progress, u64) bool, want: u64) !Progress {
    for (0..5000) |_| {
        const got = try t.net.progress(t.arena.allocator());
        if (got.len == 1 and ok(got[0], want)) return got[0];
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TestTimedOut;
}

fn hasReceived(p: Progress, n: u64) bool {
    return p.received == n;
}

fn hasSent(p: Progress, n: u64) bool {
    return p.sent == n;
}

test "#913: sentFraction: null without a body, 1 for an empty one, held to 1" {
    try testing.expectEqual(null, (Progress{ .id = 1, .received = 0, .total = null }).sentFraction());
    try testing.expectEqual(1, (Progress{ .id = 1, .received = 0, .total = null, .send_total = 0 }).sentFraction().?);
    try testing.expectApproxEqAbs(0.25, (Progress{ .id = 1, .received = 0, .total = null, .sent = 1, .send_total = 4 }).sentFraction().?, 0.001);
    try testing.expectEqual(1, (Progress{ .id = 1, .received = 0, .total = null, .sent = 9, .send_total = 4 }).sentFraction().?);
}

test "#913: a fetch's progress rises as its body arrives, of its Content-Length; unlisted once answered" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
    const p = try waitEntry(&t, hasReceived, 4);
    try testing.expectEqual(id, p.id);
    try testing.expectEqual(10, p.total.?);
    try testing.expectApproxEqAbs(0.4, p.fraction().?, 0.001);
    try testing.expect(!p.download);
    try testing.expectEqual(0, p.sent);
    try testing.expectEqual(null, p.send_total);
    try c.send("456789");
    try testing.expectEqualStrings("0123456789", (try (try t.one()).result).body);
    try testing.expectEqual(0, (try t.net.progress(t.arena.allocator())).len);
}

test "#913: chunked and read-to-close bodies rise with no total" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    // Chunks over a Content-Length too: the chunks frame it (RFC 9112 §6.3).
    for ([_][]const u8{ "Transfer-Encoding: chunked\r\n\r\n4\r\n0123\r\n", "Transfer-Encoding: chunked\r\nContent-Length: 50\r\n\r\n4\r\n0123\r\n", "Connection: close\r\n\r\n0123" }, [_][]const u8{ "2\r\n45\r\n0\r\n\r\n", "2\r\n45\r\n0\r\n\r\n", "45" }) |first, last| {
        _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\n");
        try c.send(first);
        const p = try waitEntry(&t, hasReceived, 4);
        try testing.expectEqual(null, p.total);
        try testing.expectEqual(null, p.fraction());
        try c.send(last);
        c.close();
        try testing.expectEqualStrings("012345", (try (try t.one()).result).body);
    }
}

test "#913: a gzip body counts its decompressed bytes, its total unknown" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    var gz: [128]u8 = undefined;
    const body, const second = gzipTwo(&gz, "hello ", "world", false);
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    var resp: [256]u8 = undefined;
    try c.send(try std.fmt.bufPrint(&resp, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body[0..second] }));
    const p = try waitEntry(&t, hasReceived, 6);
    try testing.expectEqual(null, p.total);
    try c.send(body[second..]);
    try testing.expectEqualStrings("hello world", (try (try t.one()).result).body);
}

test "#913: an upload's sent bytes rise as the server takes them, to its length" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var t: TestCase = try .init();
    defer t.deinit();
    t.server.smallReceive();
    var buf: [64]u8 = undefined;
    // Past what the client's send buffer grows to (tcp_wmem's max, 4 MiB
    // by default, rarely past 16 MiB) and the server's 1 MiB read: the
    // sender stalls part way whatever the host's tuning.
    const big = try testing.allocator.alloc(u8, 64 << 20);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/up"), .method = .PUT, .body = big }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    try testing.expectEqualStrings("67108864", TestServer.headerOf(try c.readHead(), "content-length").?);
    try c.discard(1 << 20);
    try waitQuiet(&t.net); // the sender stalls on the server's room
    const p = (try t.net.progress(t.arena.allocator()))[0];
    try testing.expectEqual(big.len, p.send_total.?);
    try testing.expect(p.sent > 0 and p.sent < big.len);
    try testing.expect(p.sentFraction().? > 0 and p.sentFraction().? < 1);
    try testing.expect(t.net.progressed(1000)); // bytes went, none came
    try c.discard(big.len - (1 << 20));
    try testing.expectEqual(1, (try waitEntry(&t, hasSent, big.len)).sentFraction().?);
    try c.send("HTTP/1.1 204 No Content\r\n\r\n");
    try testing.expectEqual(204, (try (try t.one()).result).status);
}

test "#913: each redirect's counts start over: a 307 sends the body again, a 303's GET none; a redirect's length is never the total" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/form"), .method = .POST, .body = "a=1" }, 0);
    {
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try testing.expectEqual(3, (try waitEntry(&t, hasSent, 3)).send_total.?);
        try c.send("HTTP/1.1 307 Temporary Redirect\r\nLocation: /again\r\nContent-Length: 0\r\n\r\n");
    }
    {
        const c = try t.server.accept();
        defer TestServer.done(c);
        try testing.expect(std.mem.startsWith(u8, try c.readRequest(), "POST /again "));
        try testing.expectEqual(3, (try waitEntry(&t, hasSent, 3)).send_total.?);
        try c.send("HTTP/1.1 303 See Other\r\nLocation: /done\r\nContent-Length: 50\r\n\r\n");
    }
    const c = try t.server.accept();
    defer TestServer.done(c);
    try testing.expect(std.mem.startsWith(u8, try c.readRequest(), "GET /done "));
    // Set before the request went: nothing sent, nothing of the 303's.
    const p = (try t.net.progress(t.arena.allocator()))[0];
    try testing.expectEqual(null, p.send_total);
    try testing.expectEqual(0, p.sent);
    try testing.expectEqual(null, p.total);
    try testing.expectEqual(0, p.received);
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
    try testing.expectEqual(10, (try waitEntry(&t, hasReceived, 4)).total.?);
    try c.send("456789");
    _ = try (try t.one()).result;
}

test "#913: a streamed body's received counts what it read, paused at unread_bytes" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .stream = .{ .unread_bytes = 8 } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    const all = "abcdefghijklmnopqrst";
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n" ++ all);
    try waitPaused(&t.net);
    const p = (try t.net.progress(t.arena.allocator()))[0];
    try testing.expectEqual(8, p.received);
    try testing.expectEqual(20, p.total.?);
    var s: Streamed = .{};
    try waitChunks(&t, &s, 20);
    try testing.expectEqualStrings(all, s.data.items);
    _ = try (try t.one()).result;
}

test "#913: a cancel or an idle timeout ends it: listed until it ends, then not" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    {
        const id = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\npart");
        _ = try waitEntry(&t, hasReceived, 4);
        t.net.cancel(id);
        try testing.expectError(error.Cancelled, (try t.one()).result);
        try testing.expectEqual(0, (try t.net.progress(t.arena.allocator())).len);
    }
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .timeouts = .{ .idle_ms = 1000, .total_ms = null } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n01");
    _ = try waitEntry(&t, hasReceived, 2);
    try waitQuiet(&t.net);
    _ = t.net.poll(5000);
    try testing.expectEqual(2, (try waitEntry(&t, hasReceived, 2)).received);
    _ = t.net.poll(6000);
    try testing.expectError(error.Timeout, (try t.one()).result);
    try testing.expectEqual(0, (try t.net.progress(t.arena.allocator())).len);
}

test "#913: a request waiting to be tried again is listed at nothing; the next try counts anew" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const id = try t.net.fetch(.{ .url = t.url(&buf, "/"), .retry = .{ .attempts = 2, .base_ms = 1000 } }, 0);
    _ = try t.answer("HTTP/1.1 503 Busy\r\nRetry-After: 1\r\nContent-Length: 4\r\n\r\nbusy");
    try waitRetrying(&t.net, 1);
    const p = try t.net.progress(t.arena.allocator());
    try testing.expectEqual(1, p.len);
    try testing.expectEqual(id, p[0].id);
    try testing.expectEqual(0, p[0].received);
    try testing.expectEqual(null, p[0].total);
    try testing.expectEqual(0, p[0].sent);
    _ = t.net.poll(0); // its time set
    _ = t.net.poll(1000); // sent again
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
    try testing.expectEqual(10, (try waitEntry(&t, hasReceived, 4)).total.?);
    try c.send("456789");
    _ = try (try t.one()).result;
}

test "#913: a fetch's bytes ask a frame at most every progress_ms; poll looks again only while they move, its next byte waking the loop" {
    var t: TestCase = try .init();
    defer t.deinit();
    var waker: Waker = .init();
    defer waker.deinit();
    t.net.waker = &waker;
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .timeouts = .{ .connect_ms = 5000, .idle_ms = 5000, .total_ms = null } }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
    _ = try waitEntry(&t, hasReceived, 4);
    try waitQuiet(&t.net);
    try testing.expect(t.net.progressed(1000));
    try testing.expectEqual(1000 + progress_ms, t.net.poll(1000)); // moving: a look soon
    try testing.expect(!t.net.progressed(1050)); // too soon
    try testing.expect(!t.net.progressed(2000)); // nothing new since
    // Quiet: the idle deadline alone, not a look every progress_ms.
    try testing.expectEqual(1000 + 5000, t.net.poll(2000)); // quiet since the poll at 1000
    _ = waker.take();
    try c.send("4");
    for (0..5000) |_| {
        if (woken(&waker)) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    try testing.expectEqual(5, (try t.net.progress(t.arena.allocator()))[0].received);
    try testing.expect(t.net.progressed(2100));
    try c.send("56789");
    _ = try (try t.one()).result;
}

test "#913: a request body's length said is progress" {
    var net: Net = .init(testing.allocator);
    defer net.deinit();
    net.io = testing.io;
    var job: Job = .{
        .net = &net,
        .id = 1,
        .owned = &.{},
        .url = "",
        .method = .POST,
        .headers = &.{},
        .body = null,
        .timeouts = .{ .connect_ms = null, .idle_ms = null, .total_ms = null },
        .limits = .{},
        .started_ms = 0,
        .since_ms = 0,
    };
    try net.jobs.append(testing.allocator, &job);
    defer net.jobs.clearRetainingCapacity();
    try testing.expect(!net.progressed(1000));
    job.send_total.store(10, .release);
    try testing.expect(net.progressed(2000));
}

test "#913: zui's own requests and a listen's connection are never listed nor ask frames" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    const own = try t.net.fetchOwn(.{ .url = t.url(&buf, "/own"), .method = .POST, .body = "x=1" }, 0);
    {
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
        try waitQuiet(&t.net);
        try testing.expectEqual(0, (try t.net.progress(t.arena.allocator())).len);
        try testing.expect(!t.net.progressed(1000));
        try c.send("456789");
    }
    for (0..5000) |_| {
        if (try t.net.takeOwn(own, t.arena.allocator())) |_| break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TestTimedOut;
    const l = try t.net.listen(.{ .url = t.url(&buf, "/events") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send(event_stream_head ++ "data: hi\n\n");
    _ = try waitEvents(&t, 10, 2);
    try testing.expectEqual(0, (try t.net.progress(t.arena.allocator())).len);
    try testing.expect(!t.net.progressed(2000));
    t.net.unlisten(l);
}

test "#913: a body promising more than it sends is a network error, listed at what came until it ends" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/"), .limits = .{ .body_bytes = 20 } }, 0);
    {
        const c = try t.server.accept();
        defer TestServer.done(c);
        _ = try c.readRequest();
        try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n012");
        try testing.expectEqual(10, (try waitEntry(&t, hasReceived, 3)).total.?);
    }
    try testing.expectError(error.Network, (try t.one()).result);
    try testing.expectEqual(0, (try t.net.progress(t.arena.allocator())).len);
}

test "#913: out of memory listing progress fails whole, nothing changed" {
    var t: TestCase = try .init();
    defer t.deinit();
    var buf: [64]u8 = undefined;
    _ = try t.net.fetch(.{ .url = t.url(&buf, "/") }, 0);
    const c = try t.server.accept();
    defer TestServer.done(c);
    _ = try c.readRequest();
    try c.send("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123");
    _ = try waitEntry(&t, hasReceived, 4);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn list(gpa: std.mem.Allocator, net: *Net) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const got = try net.progress(arena.allocator());
            try testing.expectEqual(4, got[0].received);
        }
    }.list, .{&t.net});
    try testing.expectEqual(4, (try waitEntry(&t, hasReceived, 4)).received);
    try c.send("456789");
    _ = try (try t.one()).result;
}
