// SPDX-License-Identifier: MIT

//! #1058: the desktop's services on Windows, as `Ui` takes them from the portals on Linux (`portal/Desktop.zig`):
//! file dialogs (`chooseFile`: `IFileOpenDialog`, `IFileSaveDialog`, a folder picker) and opening links, files and
//! folders with the default app (`openUri`, `openFile`: `ShellExecuteW`; `openDirectory`: Explorer with the item
//! selected, `SHOpenFolderAndSelectItems`). Each runs on a thread of its own, its COM apartment single-threaded, so
//! the frame loop never waits on a modal dialog; its answer is queued under a spin lock and the loop woken
//! (`Waker`), then `poll` moves it into `chosen` or `opened` for the next frame, as the portals' answers. A dialog is
//! owned by the window the frame asking for it was built for (`setParentHwnd`).
//!
//! What a thread needs outlives the `Desktop` (`Shared`, counted): an app closing with a dialog open doesn't wait
//! for it, and the thread's answer goes nowhere.
//!
//! Spec: https://learn.microsoft.com/en-us/windows/win32/shell/common-file-dialog,
//! https://learn.microsoft.com/en-us/windows/win32/api/shellapi/nf-shellapi-shellexecutew,
//! https://learn.microsoft.com/en-us/windows/win32/api/shlobj_core/nf-shlobj_core-shopenfolderandselectitems
//!
//! ponytail: MIME-only filters left out (Windows filters by pattern); no printing or
//! colour picking here yet (#1063: `NoPortal`); the keyring, keeping awake and global shortcuts are
//! `services.zig`'s (#1062), the tray and balloons `tray.zig`'s (#1061); a dialog's thread is never joined.

const std = @import("std");
const Waker = @import("../../core/wake.zig");
const file_chooser = @import("../portal/file_chooser.zig");
const open_uri = @import("../portal/open_uri.zig");
const notification = @import("../portal/notification.zig");
const secrets = @import("../portal/secrets.zig");
const print_portal = @import("../portal/print.zig");
const application = @import("../portal/application.zig");
const settings = @import("../portal/settings.zig");
const screenshot = @import("../portal/screenshot.zig");
const tray_ = @import("../../core/tray.zig");
const dialog = @import("dialog.zig");
const instance = @import("instance.zig");
const services = @import("services.zig");
const tray_win = @import("tray.zig");
const print_win = @import("print.zig");
const Inhibit = @import("../portal/inhibit.zig").Inhibit;

const log = std.log.scoped(.win32);

const Desktop = @This();

gpa: std.mem.Allocator,
shared: *Shared,
next_id: u32 = 1,
opened: std.ArrayList(open_uri.Opened) = .empty,
chosen: std.ArrayList(file_chooser.Chosen) = .empty,
// What the portals' Desktop also has, empty here (#1061, #1062, #1063).
actions: std.ArrayList(notification.Action) = .empty,
activations: std.ArrayList(application.Activation) = .empty,
activated: usize = 0,
/// #1060: what `activations` hold, until `clearActivations`.
activation_arena: std.heap.ArenaAllocator.State = .{},
/// #1060: the first launch's server (`claim`).
server: ?*instance.Server = null,
picked: std.ArrayList(screenshot.Picked) = .empty,
pick_color_news: bool = false,
prepared: std.ArrayList(print_portal.Prepared) = .empty,
printed: std.ArrayList(print_portal.Printed) = .empty,
/// #1062: system-wide shortcuts, as hotkeys on the frame's thread.
shortcuts: services.Hotkeys,
/// #1062: what the frame's thread last told Windows it holds off (`keepAwake`).
awake: u32 = 0,
/// #1061: the tray icon and balloons.
tray: tray_win.Tray,
/// #1062: Credential Manager.
keyring: services.Keyring,
/// #1063: the printers and settings the print dialog chose, by its id (`Prepared.token`), the newest last.
printers: std.ArrayList(Printer) = .empty,
/// #1063: what `prepared`'s settings name, until `clearPrints`.
print_arena: std.heap.ArenaAllocator.State = .{},

/// The printers kept for `printPdf` (#1063): older ones are let go.
const max_printers = 8;
const Printer = struct { token: u32, chosen: print_win.Chosen };

/// An answer a thread finished, waiting for `poll`. Its paths are `Shared.gpa`'s.
const Done = union(enum) {
    opened: open_uri.Opened,
    chosen: file_chooser.Chosen,
    /// #1063: the print dialog's answer.
    prepared: struct { id: u32, asked: print_win.Asked },
    printed: print_portal.Printed,
};

/// What the threads and the `Desktop` share: counted, freed by the last to let go.
const Shared = struct {
    gpa: std.mem.Allocator,
    lock: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(1),
    /// The `Desktop` let go: answers dropped, nobody woken.
    closed: bool = false,
    waker: *Waker,
    done: std.ArrayList(Done) = .empty,
    /// Jobs under way, each with room kept in `done` for its answer (`reserve`).
    pending: usize = 0,
    /// The window dialogs are owned by.
    parent: std.atomic.Value(usize) = .init(0),

    fn hold(s: *Shared) void {
        var spins: u32 = 0;
        while (s.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            spins += 1;
            if (spins % 128 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }
    fn release(s: *Shared) void {
        s.lock.store(false, .release);
    }

    /// Queues an answer and wakes the loop; dropped (its paths freed) once the `Desktop` is gone.
    /// Room for one more job's answer, kept before the job is accepted (review: an answer never lost for memory,
    /// so a widget waiting on its id hears it).
    fn reserve(s: *Shared) error{OutOfMemory}!void {
        s.hold();
        defer s.release();
        try s.done.ensureTotalCapacity(s.gpa, s.done.items.len + s.pending + 1);
        s.pending += 1;
    }

    /// Queues a reserved answer and wakes the loop; dropped (its paths freed) once the `Desktop` is gone.
    fn finish(s: *Shared, d: Done) void {
        s.hold();
        s.pending -= 1;
        const kept = !s.closed;
        if (kept) {
            s.done.appendAssumeCapacity(d);
            s.waker.wake();
        }
        s.release();
        if (!kept) freeDone(s.gpa, d);
    }

    fn unref(s: *Shared) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        for (s.done.items) |d| freeDone(s.gpa, d);
        s.done.deinit(s.gpa);
        const gpa = s.gpa;
        gpa.destroy(s);
    }
};

fn freeDone(gpa: std.mem.Allocator, d: Done) void {
    switch (d) {
        .chosen => |c| freePaths(gpa, c.paths),
        .prepared => |p| if (p.asked == .chosen) {
            var c = p.asked.chosen;
            c.deinit(gpa);
        },
        else => {},
    }
}

fn freePaths(gpa: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| gpa.free(p);
    gpa.free(paths);
}

/// Windows' desktop services for `Ui`, its loop woken by `waker` as answers come. `gpa` holds the `Desktop`'s own
/// lists; the threads' work is on `std.heap.smp_allocator` (review: a dialog can outlive the `Desktop`, and with it
/// the app's allocator).
pub fn open(gpa: std.mem.Allocator, waker: *Waker) error{OutOfMemory}!Desktop {
    return openWith(gpa, std.heap.smp_allocator, waker);
}

/// `open` with the threads' allocator given (thread-safe, outliving every job): tests'.
pub fn openWith(gpa: std.mem.Allocator, shared_gpa: std.mem.Allocator, waker: *Waker) error{OutOfMemory}!Desktop {
    const s = try shared_gpa.create(Shared);
    s.* = .{ .gpa = shared_gpa, .waker = waker };
    return .{ .gpa = gpa, .shared = s, .shortcuts = .{ .gpa = gpa }, .keyring = .{ .gpa = gpa }, .tray = .{ .gpa = gpa } };
}

/// Lets go of everything: the server stopped, answers not taken freed; dialogs still open answer nobody.
pub fn deinit(d: *Desktop) void {
    if (d.server) |s| s.stop();
    d.keyring.deinit();
    d.tray.deinit();
    for (d.printers.items) |*p| p.chosen.deinit(d.shared.gpa);
    d.printers.deinit(d.gpa);
    d.clearPrints();
    d.prepared.deinit(d.gpa);
    d.printed.deinit(d.gpa);
    d.print_arena.promote(d.gpa).deinit();
    d.actions.deinit(d.gpa);
    d.shortcuts.deinit();
    services.keepAwake(&d.awake, .{}); // let go
    d.clearActivations();
    d.activations.deinit(d.gpa);
    d.activation_arena.promote(d.gpa).deinit();
    // Review: the answers freed while `Shared` (whose allocator they name) is still ours.
    d.clearChosen();
    d.chosen.deinit(d.gpa);
    d.opened.deinit(d.gpa);
    d.shared.hold();
    d.shared.closed = true;
    d.shared.release();
    d.shared.unref();
    d.* = undefined;
}

/// The window the next dialogs are owned by (its `HWND`; 0 none).
pub fn setParentHwnd(d: *Desktop, hwnd: usize) void {
    d.shared.parent.store(hwnd, .release);
}

/// Moves the threads' answers into `chosen` and `opened` (a frame hears them). Returns whether the desktop's
/// settings changed: never here, Windows' come from the window (`systemSettings`).
pub fn poll(d: *Desktop, _: *settings.System) error{OutOfMemory}!bool {
    const s = d.shared;
    s.hold();
    defer s.release();
    try d.chosen.ensureUnusedCapacity(d.gpa, s.done.items.len);
    try d.opened.ensureUnusedCapacity(d.gpa, s.done.items.len);
    try d.prepared.ensureUnusedCapacity(d.gpa, s.done.items.len);
    try d.printed.ensureUnusedCapacity(d.gpa, s.done.items.len);
    try d.printers.ensureUnusedCapacity(d.gpa, s.done.items.len);
    var print_mem = d.print_arena.promote(d.gpa);
    defer d.print_arena = print_mem.state;
    for (s.done.items) |x| switch (x) {
        .chosen => |c| d.chosen.appendAssumeCapacity(c),
        .opened => |o| d.opened.appendAssumeCapacity(o),
        .printed => |p| d.printed.appendAssumeCapacity(p),
        .prepared => |p| d.prepared.appendAssumeCapacity(d.keepPrinter(print_mem.allocator(), p.id, p.asked)),
    };
    s.done.clearRetainingCapacity();
    _ = try d.shortcuts.take();
    try d.tray.pull(&d.actions, d.gpa);
    if (d.server) |srv| {
        const got = try srv.take(d.gpa);
        defer {
            for (got) |*q| q.arena.deinit();
            d.gpa.free(got);
        }
        var arena = d.activation_arena.promote(d.gpa);
        defer d.activation_arena = arena.state;
        try d.activations.ensureUnusedCapacity(d.gpa, got.len);
        for (got) |q| d.activations.appendAssumeCapacity(try q.activation.dupe(arena.allocator()));
    }
    return false;
}

/// #1060: this launch takes the app id, or hands `args` to the launch that has it (`instance.claim`).
pub fn claim(d: *Desktop, app_id: []const u8, args: []const []const u8, schemes: []const []const u8) error{OutOfMemory}!application.Instance {
    if (d.server != null) return .first;
    switch (try instance.claim(d.gpa, d.shared.waker, app_id, args, schemes)) {
        .first => |srv| {
            d.server = srv;
            return .first;
        },
        .handed_off => return .handed_off,
    }
}

/// Answers `Ui` has taken: their paths freed.
pub fn clearChosen(d: *Desktop) void {
    for (d.chosen.items) |c| freePaths(d.shared.gpa, c.paths);
    d.chosen.clearRetainingCapacity();
}

fn id(d: *Desktop) u32 {
    defer d.next_id +%= 1;
    if (d.next_id == 0) d.next_id = 1;
    return d.next_id;
}

/// A job on a thread of its own: `run(job)` then the job freed. Not started: its answer `failed` at once. Out of
/// memory for its answer's room: the job freed, an error.
fn spawn(d: *Desktop, job: *Job) error{OutOfMemory}!void {
    d.shared.reserve() catch |e| {
        // Review: the job alone; its spec or target is the caller's to free (its `errdefer`).
        d.shared.gpa.destroy(job);
        return e;
    };
    job.parent = d.shared.parent.load(.acquire); // review: the window the frame that asked is for
    _ = d.shared.refs.fetchAdd(1, .acq_rel);
    const t = std.Thread.spawn(.{}, Job.run, .{job}) catch |err| {
        log.info("no thread for a dialog or open: {t}", .{err});
        job.fail();
        return;
    };
    t.detach();
}

/// Shows a file dialog; its answer in a later `chosen` by the id returned.
pub fn chooseFile(d: *Desktop, mode: file_chooser.Mode, opts: file_chooser.Options) file_chooser.Error!u32 {
    var spec = try dialog.build(d.shared.gpa, mode, opts);
    errdefer spec.deinit(d.shared.gpa);
    const job = try d.shared.gpa.create(Job);
    const n = d.id();
    job.* = .{ .shared = d.shared, .id = n, .what = .{ .choose = .{ .spec = spec, .multiple = opts.multiple and mode != .save } } };
    try d.spawn(job);
    return n;
}

/// Opens a link with the default app (`open_uri.check`'s: http, https, mailto, file).
pub fn openUri(d: *Desktop, uri: []const u8) open_uri.Error!u32 {
    const kind = try open_uri.check(uri);
    var buf: [4096]u8 = undefined;
    // Review: a link names a local drive's file only (never a share: SMB sends the user's credentials).
    if (kind == .file) return d.startOpen(.file, dialog.localPathOf(uri, &buf) orelse return error.CantOpenFile);
    return d.startOpen(.uri, uri);
}

/// Opens a file with its default app.
pub fn openFile(d: *Desktop, path: []const u8) open_uri.Error!u32 {
    if (!dialog.isAbsolute(path)) return error.CantOpenFile;
    return d.startOpen(.file, path);
}

/// Shows `path` selected in its folder, in Explorer.
pub fn openDirectory(d: *Desktop, path: []const u8) open_uri.Error!u32 {
    if (!dialog.isAbsolute(path)) return error.CantOpenFile;
    return d.startOpen(.select, path);
}

fn startOpen(d: *Desktop, how: Job.How, target: []const u8) open_uri.Error!u32 {
    // A link by URI rules (no spaces); a path may have spaces, never control characters or bad text.
    if (how == .uri and !open_uri.cleanText(target)) return error.UnsafeUri;
    if (how != .uri and !cleanPath(target)) return error.CantOpenFile;
    const w = std.unicode.utf8ToUtf16LeAllocZ(d.shared.gpa, target) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnsafeUri,
    };
    errdefer d.shared.gpa.free(w);
    const job = try d.shared.gpa.create(Job);
    const n = d.id();
    job.* = .{ .shared = d.shared, .id = n, .what = .{ .open = .{ .how = how, .target = w } } };
    try d.spawn(job);
    return n;
}

/// A path's text: UTF-8 without control characters.
fn cleanPath(p: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(p)) return false;
    for (p) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Forgets the activations `Ui` has taken (their strings with them).
pub fn clearActivations(d: *Desktop) void {
    d.activations.clearRetainingCapacity();
    d.activated = 0;
    var arena = d.activation_arena.promote(d.gpa);
    _ = arena.reset(.retain_capacity);
    d.activation_arena = arena.state;
}
/// No color picks on Windows yet: nothing to clear.
pub fn clearPicked(_: *Desktop) void {}
/// #1063: `prepared` and `printed` heard: let go of their strings.
pub fn clearPrints(d: *Desktop) void {
    d.prepared.clearRetainingCapacity();
    d.printed.clearRetainingCapacity();
    var arena = d.print_arena.promote(d.gpa);
    _ = arena.reset(.retain_capacity);
    d.print_arena = arena.state;
}

/// The dialog's answer as `Frame.print_setups` says it; a printer chosen kept under its id for `printPdf`
/// (the oldest let go past `max_printers`). Its settings: "printer" and "n-copies", GTK's keys.
fn keepPrinter(d: *Desktop, arena: std.mem.Allocator, n: u32, asked: print_win.Asked) print_portal.Prepared {
    switch (asked) {
        .cancelled => return .{ .id = n, .result = .cancelled },
        .failed => return .{ .id = n, .result = .failed },
        .chosen => |c| {
            var copies: [8]u8 = undefined;
            var settings_: []print_portal.Setting = &.{};
            if (arena.alloc(print_portal.Setting, 2)) |kept| {
                kept[0] = .{ .key = "printer", .value = arena.dupe(u8, c.name) catch "" };
                kept[1] = .{ .key = "n-copies", .value = arena.dupe(u8, std.fmt.bufPrint(&copies, "{d}", .{c.copies}) catch "1") catch "1" };
                settings_ = kept;
            } else |_| {}
            if (d.printers.items.len == max_printers) {
                var old = d.printers.orderedRemove(0);
                old.chosen.deinit(d.shared.gpa);
            }
            d.printers.appendAssumeCapacity(.{ .token = n, .chosen = c });
            return .{ .id = n, .result = .prepared, .token = n, .settings = settings_, .page_setup = c.setup };
        },
    }
}
/// Never: no bus to write to.
pub fn wantsWrite(_: *const Desktop) bool {
    return false;
}
/// Hotkeys come as messages: nothing to wait for.
pub fn shortcutsWaitMs(_: *const Desktop) ?i32 {
    return null;
}
/// #1061: a balloon on the tray icon (`tray.zig`); a click on it the notification's `default_action`.
pub fn notify(d: *Desktop, n: notification.Notification) notification.Error!void {
    return d.tray.notify(n);
}
/// #1061: the balloon of `id` taken away, if it shows.
pub fn withdraw(d: *Desktop, which: []const u8) notification.Error!void {
    d.tray.withdraw(which);
}

/// #1061: the tray icon `item` (null: none), on the frame's thread.
pub fn setTray(d: *Desktop, item: ?@import("../portal/tray.zig").Item) error{OutOfMemory}!void {
    try d.tray.set(item);
}
/// #1062: a secret kept in Credential Manager (`services.Keyring`), answered in the next frame's `secrets`.
pub fn storeSecret(d: *Desktop, key: secrets.Key, secret: []const u8, label: []const u8) secrets.StartError!u32 {
    return d.keyringOp(.store, key, label, secret);
}
/// #1062: a secret looked up in Credential Manager.
pub fn lookUpSecret(d: *Desktop, key: secrets.Key) secrets.StartError!u32 {
    return d.keyringOp(.look_up, key, "", "");
}
/// #1062: a secret deleted from Credential Manager.
pub fn deleteSecret(d: *Desktop, key: secrets.Key) secrets.StartError!u32 {
    return d.keyringOp(.delete, key, "", "");
}

fn keyringOp(d: *Desktop, op: secrets.Op, key: secrets.Key, label: []const u8, bytes: []const u8) secrets.StartError!u32 {
    const n = d.next_id;
    try d.keyring.run(n, op, key, label, bytes);
    d.next_id += 1;
    return n;
}

/// #1062: what the app's frames hold off, through `SetThreadExecutionState` on this (the frame's) thread.
pub fn inhibit(d: *Desktop, what: Inhibit, _: []const u8) error{OutOfMemory}!void {
    services.keepAwake(&d.awake, what);
}

/// #1062: the shortcuts bound system wide (`RegisterHotKey`).
pub fn setShortcuts(d: *Desktop, list: []const services.Shortcut) error{OutOfMemory}!void {
    try d.shortcuts.set(list);
}
/// No eyedropper on Windows yet: `NoPortal`.
pub fn pickColor(_: *Desktop) error{ OutOfMemory, NoPortal }!u32 {
    return error.NoPortal;
}
/// No eyedropper on Windows yet: false.
pub fn canPickColor(_: *Desktop) error{OutOfMemory}!bool {
    return false;
}
/// #1063: Windows' print dialog, owned by the frame's window; its answer in a later `prepared` by the id
/// returned, which is also its token for `printPdf`. The options' title and label aren't Windows' to show.
pub fn preparePrint(d: *Desktop, _: print_portal.Options) print_portal.Error!u32 {
    const job = try d.shared.gpa.create(Job);
    const n = d.id();
    job.* = .{ .shared = d.shared, .id = n, .what = .ask };
    try d.spawn(job);
    return n;
}

/// #1063: zui's PDF printed on the printer the dialog with id `token` chose, else (null, or one let go) after
/// asking with the dialog first; how it went in a later `printed` by the id returned.
pub fn printPdf(d: *Desktop, title: []const u8, token: ?u32, _: bool, pdf: []const u8) print_portal.Error!u32 {
    const gpa = d.shared.gpa;
    var chosen: ?print_win.Chosen = null;
    if (token) |t| for (d.printers.items) |p| if (p.token == t) {
        chosen = try p.chosen.dupe(gpa);
        break;
    };
    errdefer if (chosen) |*c| c.deinit(gpa);
    const bytes = try gpa.dupe(u8, pdf);
    errdefer gpa.free(bytes);
    const name = try gpa.dupe(u8, title);
    errdefer gpa.free(name);
    const job = try gpa.create(Job);
    const n = d.id();
    job.* = .{ .shared = d.shared, .id = n, .what = .{ .print = .{ .chosen = chosen, .title = name, .pdf = bytes } } };
    try d.spawn(job);
    return n;
}

/// #1063: always: printing needs no bus here.
pub fn canPrint(_: *const Desktop) bool {
    return true;
}

/// One dialog or open, on its thread.
const Job = struct {
    shared: *Shared,
    id: u32,
    /// The window it's owned by, as it was when asked.
    parent: usize = 0,
    what: union(enum) {
        choose: struct { spec: dialog.Spec, multiple: bool },
        open: struct { how: How, target: [:0]u16 },
        /// #1063: the print dialog.
        ask,
        /// #1063: a PDF printed, on a printer chosen or after asking.
        print: struct { chosen: ?print_win.Chosen, title: []u8, pdf: []u8 },
    },

    /// A link (`http:`, `mailto:`) opened by its handler; a file opened with its app, unless its type is
    /// dangerous; a file shown in its folder.
    const How = enum { uri, file, select };

    fn run(job: *Job) void {
        const s = job.shared;
        defer s.unref();
        defer job.free();
        const init_hr = com.CoInitializeEx(null, com.COINIT_APARTMENTTHREADED | com.COINIT_DISABLE_OLE1DDE);
        defer if (init_hr >= 0) com.CoUninitialize();
        switch (job.what) {
            .choose => |c| s.finish(.{ .chosen = choose(s.gpa, job.id, &c.spec, c.multiple, job.parent) }),
            .open => |o| s.finish(.{ .opened = .{ .id = job.id, .result = if (openNow(o.how, o.target, job.parent)) .opened else .failed } }),
            .ask => s.finish(.{ .prepared = .{ .id = job.id, .asked = print_win.ask(s.gpa, job.parent) } }),
            .print => |*p| s.finish(.{ .printed = .{ .id = job.id, .result = printJob(s.gpa, p, job.parent) } }),
        }
    }

    /// Not started: answered `failed` now.
    fn fail(job: *Job) void {
        const s = job.shared;
        switch (job.what) {
            .choose => s.finish(.{ .chosen = .{ .id = job.id, .result = .failed } }),
            .open => s.finish(.{ .opened = .{ .id = job.id, .result = .failed } }),
            .ask => s.finish(.{ .prepared = .{ .id = job.id, .asked = .failed } }),
            .print => s.finish(.{ .printed = .{ .id = job.id, .result = .failed } }),
        }
        job.free();
        s.unref();
    }

    fn free(job: *Job) void {
        const gpa = job.shared.gpa;
        switch (job.what) {
            .choose => |*c| c.spec.deinit(gpa),
            .open => |o| gpa.free(o.target),
            .ask => {},
            .print => |*p| {
                if (p.chosen) |*c| c.deinit(gpa);
                gpa.free(p.title);
                gpa.free(p.pdf);
            },
        }
        gpa.destroy(job);
    }
};

/// #1063: a print job: the printer it names, else the dialog's choice, then the pages.
fn printJob(gpa: std.mem.Allocator, p: anytype, parent: usize) @FieldType(print_portal.Printed, "result") {
    if (p.chosen) |*c| return switch (print_win.printOn(gpa, c, p.title, p.pdf)) {
        .printed => .printed,
        .cancelled => .cancelled,
        .failed => .failed,
    };
    switch (print_win.ask(gpa, parent)) {
        .cancelled => return .cancelled,
        .failed => return .failed,
        .chosen => |c_| {
            var c = c_;
            defer c.deinit(gpa);
            return switch (print_win.printOn(gpa, &c, p.title, p.pdf)) {
                .printed => .printed,
                .cancelled => .cancelled,
                .failed => .failed,
            };
        },
    }
}

/// Shows the dialog `spec` says, owned by `parent`; its answer.
fn choose(gpa: std.mem.Allocator, n: u32, spec: *const dialog.Spec, multiple: bool, parent: usize) file_chooser.Chosen {
    const failed: file_chooser.Chosen = .{ .id = n, .result = .failed };
    const save = spec.mode == .save;
    var raw: ?*anyopaque = null;
    if (com.CoCreateInstance(if (save) &com.CLSID_FileSaveDialog else &com.CLSID_FileOpenDialog, null, com.CLSCTX_INPROC_SERVER, if (save) &com.IID_IFileSaveDialog else &com.IID_IFileOpenDialog, &raw) < 0) {
        log.info("no file dialog: CoCreateInstance failed", .{});
        return failed;
    }
    const fd: *com.IFileDialog = @ptrCast(@alignCast(raw.?));
    defer _ = fd.vt.Release(fd);
    var options: u32 = 0;
    _ = fd.vt.GetOptions(fd, &options);
    _ = fd.vt.SetOptions(fd, options | spec.flags);
    if (spec.title) |t| _ = fd.vt.SetTitle(fd, t.ptr);
    if (spec.accept) |t| _ = fd.vt.SetOkButtonLabel(fd, t.ptr);
    if (spec.name) |t| _ = fd.vt.SetFileName(fd, t.ptr);
    if (spec.filters.len > 0) {
        var specs: [dialog.max_filters]com.COMDLG_FILTERSPEC = undefined;
        for (spec.filters, 0..) |f, i| specs[i] = .{ .pszName = f.name.ptr, .pszSpec = f.spec.ptr };
        _ = fd.vt.SetFileTypes(fd, @intCast(spec.filters.len), &specs);
    }
    if (spec.folder) |f| {
        var item: ?*anyopaque = null;
        if (com.SHCreateItemFromParsingName(f.ptr, null, &com.IID_IShellItem, &item) >= 0) {
            const si: *com.IShellItem = @ptrCast(@alignCast(item.?));
            _ = fd.vt.SetFolder(fd, si);
            _ = si.vt.Release(si);
        }
    }
    const shown = fd.vt.Show(fd, if (parent == 0) null else @ptrFromInt(parent));
    if (shown == com.HRESULT_CANCELLED) return .{ .id = n, .result = .cancelled };
    if (shown < 0) return failed;
    if (multiple) {
        const open_fd: *com.IFileOpenDialog = @ptrCast(fd);
        var arr: ?*com.IShellItemArray = null;
        if (open_fd.vt.GetResults(open_fd, &arr) < 0 or arr == null) return failed;
        defer _ = arr.?.vt.Release(arr.?);
        var count: u32 = 0;
        if (arr.?.vt.GetCount(arr.?, &count) < 0 or count == 0) return failed;
        const take = @min(count, file_chooser.max_paths);
        const paths = gpa.alloc([]const u8, take) catch return failed;
        var got: usize = 0;
        for (0..take) |i| {
            var item: ?*com.IShellItem = null;
            if (arr.?.vt.GetItemAt(arr.?, @intCast(i), &item) < 0 or item == null) continue;
            defer _ = item.?.vt.Release(item.?);
            paths[got] = pathOf(gpa, item.?) orelse continue;
            got += 1;
        }
        if (got == 0) {
            gpa.free(paths);
            return failed;
        }
        // Review: a shrink that fails frees the whole block (its true length), as a failed answer.
        const fit = gpa.realloc(paths, got) catch {
            for (paths[0..got]) |p| gpa.free(p);
            gpa.free(paths);
            return failed;
        };
        return .{ .id = n, .result = .chosen, .paths = fit };
    }
    var item: ?*com.IShellItem = null;
    if (fd.vt.GetResult(fd, &item) < 0 or item == null) return failed;
    defer _ = item.?.vt.Release(item.?);
    const path = pathOf(gpa, item.?) orelse return failed;
    const paths = gpa.alloc([]const u8, 1) catch {
        gpa.free(path);
        return failed;
    };
    paths[0] = path;
    return .{ .id = n, .result = .chosen, .paths = paths };
}

/// An item's file system path as UTF-8 in `gpa`, or null (not a file on disk, no memory).
fn pathOf(gpa: std.mem.Allocator, item: *com.IShellItem) ?[]u8 {
    var w: ?[*:0]u16 = null;
    if (item.vt.GetDisplayName(item, com.SIGDN_FILESYSPATH, &w) < 0 or w == null) return null;
    defer com.CoTaskMemFree(w);
    return std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(w.?)) catch null;
}

/// Opens `target` (a link or path) with its default app, or shows it selected in Explorer.
fn openNow(how: Job.How, target: [:0]u16, parent: usize) bool {
    const hwnd: ?*anyopaque = if (parent == 0) null else @ptrFromInt(parent);
    const verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    switch (how) {
        .uri => return @intFromPtr(com.ShellExecuteW(hwnd, verb, target.ptr, null, null, com.SW_SHOWNORMAL)) > 32,
        .file, .select => {
            // Review: the path Windows will open (`a.exe.` is `a.exe`, `/` is `\\`), worked out once: what's
            // checked is what's opened.
            var full: [32768:0]u16 = undefined;
            const n = com.GetFullPathNameW(target.ptr, full.len, &full, null);
            if (n == 0 or n >= full.len) return false;
            full[n] = 0;
            // Review: 8.3 short names (`EVIL~1.APP`) expanded, so the extension checked is the file's own; a path
            // that doesn't expand (gone, unreadable) isn't opened.
            var long: [32768:0]u16 = undefined;
            const m = com.GetLongPathNameW(&full, &long, long.len);
            if (m == 0 or m >= long.len) return false;
            long[m] = 0;
            const path = long[0..m :0];
            // An alternate data stream (`a.txt:x`) is never opened or shown.
            if (std.mem.indexOfScalarPos(u16, path, 2, ':') != null) return false;
            // Review: what Windows calls dangerous to open (programs, scripts, shortcuts) isn't run: shown in its
            // folder instead, as a link to one should be.
            if (how == .file and !dangerous(path)) return @intFromPtr(com.ShellExecuteW(hwnd, verb, path.ptr, null, null, com.SW_SHOWNORMAL)) > 32;
            const pidl = com.ILCreateFromPathW(path.ptr) orelse return false;
            defer com.ILFree(pidl);
            return com.SHOpenFolderAndSelectItems(pidl, 0, null, 0) >= 0;
        },
    }
}

/// Whether a full path's type is one Windows says is dangerous to open (`AssocIsDangerous`: .exe, .bat, .lnk,
/// .js...); a name with no extension, or ending in a dot or space, counts as one.
fn dangerous(path: [:0]const u16) bool {
    const dot = dialog.extensionAt(path) orelse return true;
    return com.AssocIsDangerous(path[dot..].ptr) != 0;
}

/// The COM and shell calls used, as the SDK writes them (shobjidl_core.h, shellapi.h, shlobj_core.h).
const com = struct {
    const HRESULT = i32;
    const GUID = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
    const COINIT_APARTMENTTHREADED: u32 = 0x2;
    const COINIT_DISABLE_OLE1DDE: u32 = 0x4;
    const CLSCTX_INPROC_SERVER: u32 = 0x1;
    const SIGDN_FILESYSPATH: u32 = 0x80058000;
    const SW_SHOWNORMAL: i32 = 1;
    /// HRESULT_FROM_WIN32(ERROR_CANCELLED).
    const HRESULT_CANCELLED: HRESULT = @bitCast(@as(u32, 0x800704C7));

    const CLSID_FileOpenDialog: GUID = .{ .a = 0xDC1C5A9C, .b = 0xE88A, .c = 0x4DDE, .d = .{ 0xA5, 0xA1, 0x60, 0xF8, 0x2A, 0x20, 0xAE, 0xF7 } };
    const CLSID_FileSaveDialog: GUID = .{ .a = 0xC0B4E2F3, .b = 0xBA21, .c = 0x4773, .d = .{ 0x8D, 0xBA, 0x33, 0x5E, 0xC9, 0x46, 0xEB, 0x8B } };
    const IID_IFileOpenDialog: GUID = .{ .a = 0xD57C7288, .b = 0xD4AD, .c = 0x4768, .d = .{ 0xBE, 0x02, 0x9D, 0x96, 0x95, 0x32, 0xD9, 0x60 } };
    const IID_IFileSaveDialog: GUID = .{ .a = 0x84BCCD23, .b = 0x5FDE, .c = 0x4CDB, .d = .{ 0xAE, 0xA4, 0xAF, 0x64, 0xB8, 0x3D, 0x78, 0xAB } };
    const IID_IShellItem: GUID = .{ .a = 0x43826D1E, .b = 0xE718, .c = 0x42EE, .d = .{ 0xBC, 0x55, 0xA1, 0xE2, 0x61, 0xC3, 0x7B, 0xFE } };

    const COMDLG_FILTERSPEC = extern struct { pszName: [*:0]const u16, pszSpec: [*:0]const u16 };
    const Fn = *const fn () callconv(.winapi) void; // a slot not called

    const IShellItem = extern struct {
        vt: *const extern struct {
            QueryInterface: Fn,
            AddRef: Fn,
            Release: *const fn (*IShellItem) callconv(.winapi) u32,
            BindToHandler: Fn,
            GetParent: Fn,
            GetDisplayName: *const fn (*IShellItem, u32, *?[*:0]u16) callconv(.winapi) HRESULT,
            GetAttributes: Fn,
            Compare: Fn,
        },
    };

    const IShellItemArray = extern struct {
        vt: *const extern struct {
            QueryInterface: Fn,
            AddRef: Fn,
            Release: *const fn (*IShellItemArray) callconv(.winapi) u32,
            BindToHandler: Fn,
            GetPropertyStore: Fn,
            GetPropertyDescriptionList: Fn,
            GetAttributes: Fn,
            GetCount: *const fn (*IShellItemArray, *u32) callconv(.winapi) HRESULT,
            GetItemAt: *const fn (*IShellItemArray, u32, *?*IShellItem) callconv(.winapi) HRESULT,
            EnumItems: Fn,
        },
    };

    /// IUnknown, IModalWindow, then IFileDialog's slots in order.
    fn DialogVt(comptime Self: type) type {
        return extern struct {
            QueryInterface: Fn,
            AddRef: Fn,
            Release: *const fn (*Self) callconv(.winapi) u32,
            Show: *const fn (*Self, ?*anyopaque) callconv(.winapi) HRESULT,
            SetFileTypes: *const fn (*Self, u32, [*]const COMDLG_FILTERSPEC) callconv(.winapi) HRESULT,
            SetFileTypeIndex: Fn,
            GetFileTypeIndex: Fn,
            Advise: Fn,
            Unadvise: Fn,
            SetOptions: *const fn (*Self, u32) callconv(.winapi) HRESULT,
            GetOptions: *const fn (*Self, *u32) callconv(.winapi) HRESULT,
            SetDefaultFolder: Fn,
            SetFolder: *const fn (*Self, *IShellItem) callconv(.winapi) HRESULT,
            GetFolder: Fn,
            GetCurrentSelection: Fn,
            SetFileName: *const fn (*Self, [*:0]const u16) callconv(.winapi) HRESULT,
            GetFileName: Fn,
            SetTitle: *const fn (*Self, [*:0]const u16) callconv(.winapi) HRESULT,
            SetOkButtonLabel: *const fn (*Self, [*:0]const u16) callconv(.winapi) HRESULT,
            SetFileNameLabel: Fn,
            GetResult: *const fn (*Self, *?*IShellItem) callconv(.winapi) HRESULT,
            AddPlace: Fn,
            SetDefaultExtension: Fn,
            Close: Fn,
            SetClientGuid: Fn,
            ClearClientData: Fn,
            SetFilter: Fn,
        };
    }

    const IFileDialog = extern struct { vt: *const DialogVt(IFileDialog) };

    const IFileOpenDialog = extern struct {
        vt: *const extern struct {
            base: DialogVt(IFileOpenDialog),
            GetResults: *const fn (*IFileOpenDialog, *?*IShellItemArray) callconv(.winapi) HRESULT,
            GetSelectedItems: Fn,
        },
    };

    extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) HRESULT;
    extern "ole32" fn CoUninitialize() callconv(.winapi) void;
    extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, ctx: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
    extern "ole32" fn CoTaskMemFree(p: ?*anyopaque) callconv(.winapi) void;
    extern "shell32" fn SHCreateItemFromParsingName(path: [*:0]const u16, bc: ?*anyopaque, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
    extern "shell32" fn ShellExecuteW(hwnd: ?*anyopaque, verb: [*:0]const u16, file: [*:0]const u16, params: ?[*:0]const u16, dir: ?[*:0]const u16, show: i32) callconv(.winapi) ?*anyopaque;
    extern "shell32" fn ILCreateFromPathW(path: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "shell32" fn ILFree(pidl: ?*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn GetLongPathNameW(short: [*:0]const u16, long: [*]u16, len: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, len: u32, buf: [*]u16, file: ?*?[*:0]u16) callconv(.winapi) u32;
    extern "shlwapi" fn AssocIsDangerous(assoc: [*:0]const u16) callconv(.winapi) i32;
    extern "shell32" fn SHOpenFolderAndSelectItems(pidl: *anyopaque, count: u32, items: ?*anyopaque, flags: u32) callconv(.winapi) HRESULT;
};

const testing = std.testing;

test "#1058: answers queued by threads reach chosen and opened; a closed Desktop drops late ones, freeing their paths" {
    var waker: Waker = .init();
    defer waker.deinit();
    var d = try openWith(testing.allocator, testing.allocator, &waker);
    const s = d.shared;
    _ = s.refs.fetchAdd(1, .acq_rel); // a thread still running
    for (0..3) |_| try s.reserve(); // three jobs
    const paths = try testing.allocator.alloc([]const u8, 1);
    paths[0] = try testing.allocator.dupe(u8, "C:\\a.txt");
    s.finish(.{ .chosen = .{ .id = 3, .result = .chosen, .paths = paths } });
    s.finish(.{ .opened = .{ .id = 4, .result = .failed } });
    var system: settings.System = .{};
    try testing.expect(!try d.poll(&system)); // no settings changed
    try testing.expectEqual(@as(u32, 3), d.chosen.items[0].id);
    try testing.expectEqualStrings("C:\\a.txt", d.chosen.items[0].paths[0]);
    try testing.expectEqual(open_uri.Result.failed, d.opened.items[0].result);
    d.clearChosen();
    d.opened.clearRetainingCapacity();
    _ = try d.poll(&system);
    try testing.expectEqual(@as(usize, 0), d.chosen.items.len + d.opened.items.len);
    d.deinit();
    // The thread's late answer: nowhere to go, freed; its unref frees what's shared.
    const late = try testing.allocator.alloc([]const u8, 1);
    late[0] = try testing.allocator.dupe(u8, "C:\\b.txt");
    s.finish(.{ .chosen = .{ .id = 5, .result = .chosen, .paths = late } });
    s.unref();
}

test "#1058: what's refused before a thread starts: unsafe links, relative paths, bad dialog options" {
    var waker: Waker = .init();
    defer waker.deinit();
    var d = try openWith(testing.allocator, testing.allocator, &waker);
    defer d.deinit();
    try testing.expectError(error.UnsafeUri, d.openUri("javascript:alert(1)"));
    try testing.expectError(error.UnsafeUri, d.openUri("https://a b"));
    try testing.expectError(error.CantOpenFile, d.openUri("file:////attacker/share/x"));
    try testing.expectError(error.CantOpenFile, d.openUri("file:/%5Cattacker%5Cshare%5Cx"));
    try testing.expectError(error.CantOpenFile, d.openFile("notes.txt"));
    try testing.expectError(error.CantOpenFile, d.openDirectory("/home/ada"));
    try testing.expectError(error.CantOpenFile, d.openFile("C:\\a\x01b.txt"));
    try testing.expectError(error.InvalidOptions, d.chooseFile(.open, .{ .current_folder = "Pictures" }));
}

test "#1058 review: out of memory before a job starts frees what it holds once" {
    var waker: Waker = .init();
    defer waker.deinit();
    // After the shared state (allocation 0), each of an open's three fails in turn: its target, the job, the
    // answer's room. A fourth would start a real open. `chooseFile` goes through the same `spawn`.
    for (1..4) |i| {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        var d = try openWith(testing.allocator, failing.allocator(), &waker);
        defer d.deinit();
        try testing.expectError(error.OutOfMemory, d.openFile("C:\\nowhere\\a.txt"));
    }
}
