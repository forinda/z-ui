// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! What an app keeps the session from doing while it works
//! (`Frame.keepAwake`): blanking the screen, sleeping, logging out,
//! switching users. Its bits are the Inhibit portal's flags; the calls
//! are in `portal/Desktop.zig`. This part builds everywhere.
//!
//! Spec: https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Inhibit.html

const std = @import("std");

/// What to hold off, as the Inhibit portal's `flags` (`bits`): logout 1,
/// user switch 2, suspend 4, idle 8. None at all is nothing held.
pub const Inhibit = packed struct(u4) {
    /// Logging out (the session asks first, or waits).
    logout: bool = false,
    /// Switching to another user.
    user_switch: bool = false,
    /// Suspending: the computer stays on (a build, a download).
    sleep: bool = false,
    /// Going idle: the screen stays on and unlocked (a video, a
    /// presentation).
    idle: bool = false,

    /// The portal's `flags`.
    pub fn bits(i: Inhibit) u32 {
        return @as(u4, @bitCast(i));
    }

    /// Both held together.
    pub fn with(a: Inhibit, b: Inhibit) Inhibit {
        return @bitCast(@as(u4, @bitCast(a)) | @as(u4, @bitCast(b)));
    }

    /// Nothing held.
    pub fn none(i: Inhibit) bool {
        return i.bits() == 0;
    }
};

test "the bits are the portal's flags" {
    try std.testing.expectEqual(1, (Inhibit{ .logout = true }).bits());
    try std.testing.expectEqual(2, (Inhibit{ .user_switch = true }).bits());
    try std.testing.expectEqual(4, (Inhibit{ .sleep = true }).bits());
    try std.testing.expectEqual(8, (Inhibit{ .idle = true }).bits());
    try std.testing.expectEqual(12, (Inhibit{ .idle = true }).with(.{ .sleep = true }).bits());
    try std.testing.expect((Inhibit{}).none());
}
