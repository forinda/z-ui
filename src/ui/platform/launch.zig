// SPDX-License-Identifier: MIT

//! Launch tokens for other processes (#1040): what an app hands a
//! process it starts so the window that process opens comes to the
//! front, as a launcher's own token does for the app. The launcher's
//! `XDG_ACTIVATION_TOKEN` is used once, by the app's first window; a
//! second process (swala's New Window) needs one of its own.
//!
//! On Wayland, xdg-activation-v1's `get_activation_token` with the
//! latest input's serial, the surface that had it and the app id; the
//! child finds it in `XDG_ACTIVATION_TOKEN`. On X11, a startup id
//! (`<app>_TIME<time>`) announced with `_NET_STARTUP_INFO`'s `new:`
//! message; the child finds it in `DESKTOP_STARTUP_ID`. Portable: the
//! token, its kind and the queue of answers a backend keeps.
//!
//! Spec: https://wayland.app/protocols/xdg-activation-v1,
//! https://specifications.freedesktop.org/startup-notification-spec/

const std = @import("std");

/// The longest token kept; longer ones (a compositor's own) are dropped.
pub const max_token = 255;
/// The most tokens asked for and not yet taken.
pub const max_pending = 8;

/// Which environment variable a child reads it from.
pub const Kind = enum {
    xdg_activation,
    startup_id,

    /// "XDG_ACTIVATION_TOKEN" or "DESKTOP_STARTUP_ID".
    pub fn env(k: Kind) []const u8 {
        return switch (k) {
            .xdg_activation => "XDG_ACTIVATION_TOKEN",
            .startup_id => "DESKTOP_STARTUP_ID",
        };
    }
};

/// A token answered for request `request` (`Frame.launchToken`'s id).
pub const Token = struct {
    request: u32,
    kind: Kind = .xdg_activation,
    buf: [max_token]u8 = undefined,
    len: u8 = 0,

    /// Copies `value`; null when it is empty, longer than `max_token` or
    /// not printable ASCII (an environment value and a D-Bus string).
    pub fn of(request: u32, kind: Kind, value: []const u8) ?Token {
        if (value.len == 0 or value.len > max_token) return null;
        for (value) |c| if (c < 0x21 or c > 0x7e) return null;
        var t: Token = .{ .request = request, .kind = kind, .len = @intCast(value.len) };
        @memcpy(t.buf[0..value.len], value);
        return t;
    }

    pub fn text(t: *const Token) []const u8 {
        return t.buf[0..t.len];
    }
};

/// What a backend answers: a token, or none (refused, no protocol).
pub const Answer = struct {
    request: u32,
    token: ?Token,
};

/// Answers waiting for a frame, oldest first, at most `max_pending`
/// (more asked than that are answered none at once).
pub const Answers = struct {
    items: [max_pending]Answer = undefined,
    len: usize = 0,

    /// Adds `a`; false when full.
    pub fn push(q: *Answers, a: Answer) bool {
        if (q.len == max_pending) return false;
        q.items[q.len] = a;
        q.len += 1;
        return true;
    }

    /// Takes the oldest.
    pub fn pop(q: *Answers) ?Answer {
        if (q.len == 0) return null;
        const a = q.items[0];
        std.mem.copyForwards(Answer, q.items[0 .. q.len - 1], q.items[1..q.len]);
        q.len -= 1;
        return a;
    }
};

const testing = std.testing;

test "#1040: a token is kept only printable, not empty, not too long; answers come out in order" {
    try testing.expectEqualStrings("abc-1", Token.of(1, .xdg_activation, "abc-1").?.text());
    try testing.expectEqual(null, Token.of(1, .xdg_activation, ""));
    try testing.expectEqual(null, Token.of(1, .xdg_activation, "a b"));
    try testing.expectEqual(null, Token.of(1, .xdg_activation, "a\nb"));
    var long: [max_token + 1]u8 = undefined;
    @memset(&long, 'x');
    try testing.expectEqual(null, Token.of(1, .xdg_activation, &long));
    try testing.expectEqualStrings("DESKTOP_STARTUP_ID", Kind.startup_id.env());
    var q: Answers = .{};
    for (0..max_pending) |k| try testing.expect(q.push(.{ .request = @intCast(k), .token = null }));
    try testing.expect(!q.push(.{ .request = 99, .token = null }));
    try testing.expectEqual(0, q.pop().?.request);
    try testing.expectEqual(1, q.pop().?.request);
}
