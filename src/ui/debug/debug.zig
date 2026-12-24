// SPDX-License-Identifier: MIT

//! `zui.debug`: tools for looking into a running app (the debug tools
//! epic, #942): the debug server (`Server`, also `zui.DebugServer`) and
//! the log ring it streams (`log`).
//!
//! An app's log lines reach debug clients through zui's log function:
//!
//!     pub const std_options: std.Options = .{ .logFn = zui.debug.logFn };
//!
//! or, with a `logFn` of its own, by calling `zui.debug.record` from it.

/// The log ring (`log.ring`), its limits and records.
pub const log = @import("log.zig");
/// The debug server: JSON-RPC over a Unix socket (`Ui.debug`).
pub const Server = @import("Server.zig");
/// A `std.Options.logFn`: each line kept for debug clients, then
/// written as std's default does.
pub const logFn = log.logFn;
/// Keeps a line for debug clients, from an app's own `logFn`.
pub const record = log.record;
