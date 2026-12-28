// SPDX-License-Identifier: MIT

//! `zui.debug`: tools for looking into a running app (the debug tools
//! epic, #942): the debug server (`Server`, also `zui.DebugServer`), the
//! log ring it streams (`log`), the events it streams (`events`, #943),
//! the running apps' sockets (`discover`, #944) and the values its
//! console reads and sets (`Values`, #946: `Ui.values`).
//!
//! An app's log lines reach debug clients through zui's log function:
//!
//!     pub const std_options: std.Options = .{ .logFn = zui.debug.logFn };
//!
//! or, with a `logFn` of its own, by calling `zui.debug.record` from it.

/// The log ring (`log.ring`), its limits and records.
pub const log = @import("log.zig");
/// What the app hears and does, as the debug server's `events` streams
/// it (#943): kinds and notes.
pub const events = @import("events.zig");
/// The debug server: JSON-RPC over a Unix socket (`Ui.debug`).
pub const Server = @import("Server.zig");
/// Running apps found by their debug sockets (#944): `list`.
pub const discover = @import("discover.zig");
/// Values an app shows the debug console by name (#946): `Ui.values`.
pub const Values = @import("Values.zig");
pub const Methods = @import("Methods.zig");
/// A `std.Options.logFn`: each line kept for debug clients, then
/// written as std's default does.
pub const logFn = log.logFn;
/// Keeps a line for debug clients, from an app's own `logFn`.
pub const record = log.record;
