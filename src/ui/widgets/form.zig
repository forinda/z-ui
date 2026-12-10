// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Form engine: a form over a plain Zig struct of values, with rules per
//! path, checks across fields, errors from a server, touched and edited
//! state, when errors show, and submit. Errors follow zod's model: each
//! is an issue at a path (`items[2].qty`) with a message.
//!
//!     const Signup = struct {
//!         email: std.ArrayList(u8) = .empty,
//!         password: std.ArrayList(u8) = .empty,
//!         confirm: std.ArrayList(u8) = .empty,
//!         links: std.ArrayList(Link) = .empty,
//!     };
//!     const F = zui.Form(Signup);
//!     const rules = [_]F.PathRules{
//!         F.rule("email", &.{ .required, .email }),
//!         F.rule("password", &.{ .required, .minLen(8) }),
//!         F.rule("links[].url", &.{ .required, .url }),
//!     };
//!     fn confirmMatches(v: *const Signup, issues: *F.Issues) void {
//!         if (!std.mem.eql(u8, v.password.items, v.confirm.items))
//!             issues.fail("confirm", .{}, "Doesn't match the password.");
//!     }
//!     var form = try F.init(gpa, .{}, .{ .rules = &rules, .checks = &.{confirmMatches} });
//!     defer form.deinit();
//!     // each frame:
//!     const fld = try form.field(f, "email", .{}, rect, "Email", .{});
//!     _ = try zui.widgets.textInput(f, @src(), fld.control, form.gpa, fld.value, .{});
//!     try form.endField(f, fld);
//!     const row = try form.field(f, "links[].url", .{i}, rect2, "Link", .{ .key = link.id });
//!     ...
//!     if (try zui.widgets.button(f, @src(), send_rect, "Send", .{})) {
//!         if (try form.submit(f)) send(form.values); // then form.finish()
//!     }
//!
//! **Values.** `values` is the app's struct, owned by the form: `init`
//! copies the one given, `deinit` frees it. Text is `std.ArrayList(u8)`
//! (what `textInput` and `combobox` edit: give them `form.gpa`), a list
//! of texts `std.ArrayList(std.ArrayList(u8))` (what `multiSelect`
//! picks), rows are `std.ArrayList(Row)` of structs, and the rest bool,
//! integers, floats, enums and optionals of them; nested structs hold
//! more. `start` is
//! a copy of where the values began: `changed` compares the two deeply,
//! so typing and undoing it is clean again. `reset` puts the values back
//! (or sets new ones) and forgets touched, edited, shown and server
//! errors.
//!
//! **Paths** are strings checked against `T` at compile time:
//! `"customer.email"`, and `"lines[].qty"` for every row's `qty`, the
//! rows' indexes given at run time (`form.field(f, "lines[].qty", .{i},
//! ...)`, as many as the path has `[]`). A name that isn't a field,
//! `[]` after something that isn't a list, or the wrong count of
//! indexes doesn't build:
//!
//!     form.field(f, "customer.emial", .{}, ...)
//!     // error: zui.Form: no field "emial" in Customer (in "customer.emial")
//!
//! Errors' paths are #528's `[]const PathSegment`, printed `lines[2].qty`
//! by `validate.formatPath`.
//!
//! **Rules** are a table of `path -> []const Rule` given at `init`
//! (`rule`), not passed where a field is built: `submit` must check
//! fields that weren't built this frame (a collapsed section, a row
//! scrolled away, a tab not shown) and the required mark must be known
//! from the rule. A row pattern's rules check every row. A value that
//! isn't text is checked as text: a list of texts as them joined by ", "
//! (cut at 64 bytes: `required` means one picked), a number as `{d}`, a bool as "true" or
//! "" (so `required` on a bool is "must be ticked"), an enum by its tag's
//! name, null as "".
//!
//! **Checks across fields** are the app's functions over the whole
//! value, zod's `superRefine`: `fn (*const T, *Issues) void`, adding
//! issues at any path ("ends after it starts", "confirm matches"). They
//! run once a frame (first asked) and on every `errors`, `valid` and
//! `submit`.
//!
//! **Errors.** Every issue is kept (`errors`); a field shows its first.
//! Three sources, in this priority:
//! 1. external errors (`setErrors`: a server's answer), each cleared
//!    once its path's value changes (a hash of the value: a row's whole
//!    value for a path to a row, every value for the empty path; a path
//!    that leads nowhere is never cleared but by `setErrors` or
//!    `reset`);
//! 2. the rules, then the checks;
//! 3. the control's own check: a number field's text that isn't a
//!    number (its node `invalid`), said as `control_message`, while the
//!    value at its path is the one it was built with (a row removed
//!    after its fields takes it along).
//! A server's answer given to `setErrors` before `finish` is about the
//! values the submit sent (`sent`): an error at a value edited since
//! the send is dropped at once.
//! An issue at the empty path is about the whole form, and so is one at
//! a path no field shows: both count against `valid` and are listed by
//! the summary (`formErrors`).
//!
//! **When errors show** (`Options.show`): `.blur` once the field was
//! left (the default, as the GNOME HIG and Material ask: not while
//! someone types a first time), `.input` once it was edited, `.submit`
//! only after a submit. A submit shows every error. A custom widget
//! asks `errorFor(path)` and `shows(state)`.
//!
//! **Fields.** `field` puts #428's field (`widgets.beginField`) around
//! the control the app builds in `Bound.control` with `Bound.value`,
//! then `endField`. The control's id is scoped under the field's, so
//! `reset` makes it new too: its own state (a number field's text, a
//! caret) goes with the values. It gives the field the path's error, the required
//! mark when a rule requires it, and a line for the message always
//! (`fieldContent`), so an error coming doesn't move what's below.
//! Touched and edited (`FieldState`) are kept by the field's widget
//! id, as #428 keeps them: from the path and `FieldOptions.key`, the
//! row's own identity (give it, or a removed row's touched moves to the
//! next row, which takes its index), and the form's address (keep the
//! form in one place: two forms' fields at one path are two fields).
//!
//! **Submit** checks everything, shows every error, and, if any, focuses
//! the first field built with an error (this frame's fields, or the
//! last frame's when none were built yet) and gives false. Otherwise it
//! gives true and the form is `submitting` until `finish`: a second
//! submit before that (a double click, two in one frame) gives false.
//!
//! **Summary.** `formErrors` lists the errors (each path's first) in an
//! `alert`: those about the whole form or no field first, then the
//! fields' in the order they were built, each a link that focuses its
//! field. It lists every error after a submit, the external ones always.
//!
//! **Steps.** `Options.steps` splits the form into steps (a sign-up's
//! account, plan, billing), each listing its paths with `step`, read at
//! compile time like `field`'s (`"lines[].qty"` every row's, `"lines"`
//! every row whole), and a `visible` predicate to skip it. The steps are
//! a table, not found from the fields built, because zui has no page
//! tree and a step's fields aren't built until it shows; they live in
//! `Form` itself, not in a wrapper, because `errors`, `valid`, `submit`
//! and the summary all have to leave out hidden steps' paths and
//! `submit` has to move between steps.
//!
//!     const steps = [_]F.Step{
//!         F.step("account", "Account", &.{ "email", "password" }, null),
//!         F.step("plan", "Plan", &.{"plan"}, null),
//!         F.step("billing", "Billing", &.{"card"}, isPaid),
//!     };
//!     // each frame: build the fields of form.currentStep(), then
//!     if (next_clicked) _ = try form.next(f);
//!     _ = try form.nextOnEnter(f);
//!
//! `next` runs every check fresh, as `submit` does, but is stopped only
//! by errors at the current step's paths; those then show and the first
//! gets focus. `back` and `go` never check. One navigation a frame: the
//! first `next`, `back` or `go` asked is the one heard (a double click,
//! a click and Enter together). `steps` gives each visible step's place
//! for `widgets.stepIndicator`. `submit` goes to the earliest visible
//! step holding an error and focuses its first invalid field as soon as
//! it's built (this frame, or the next: the step's fields come with it).
//! Errors at paths only hidden steps hold don't count anywhere. When the
//! current step is hidden (its predicate turns false), any call moves to
//! the nearest visible one, the one before on a tie. The current step is
//! a plain index, `current`: the app keeps it between runs if it wants.
//!
//! **Async checks.** `Options.async_rules` holds checks that ask
//! elsewhere (is the username taken?), one value each (`asyncRule`):
//! the app's `Start` begins one (an `f.fetch`, say) and gives its id;
//! `answer` brings back `.ok`, `.invalid` (the field's error, a rule's)
//! or `.failed` (it couldn't run: `failed_message` is the field's error,
//! never a pass; asked again by `submit` and `next`). A check starts only once the path's own rules pass and its
//! value isn't empty, and only for an edit: when the field is left, or
//! `check_delay_ms` after the last edit while it has focus (the frame
//! clock; a frame is asked for then). The latest check wins: an answer
//! for an older one, or for a value edited since, is dropped. While one
//! is on its way (not while the delay runs), the field's `Bound.pending` says so (a spinner in its trailing
//! room) and its control's node is busy. `submit` starts what wasn't
//! checked (or failed) and gives false while any waits, true once all
//! are answered ok; `next` waits on the step's checks, moving on in
//! `answer` once they all pass (`StepProgress.busy` meanwhile; in a
//! frame with input, on the next frame, so the input reaches the step's
//! fields first), dropped by a later frame's `back` or `go`, or an edit.
//! `reset` forgets them all.
//!
//! Spec: https://zod.dev/api#refinements (`superRefine`),
//! https://zod.dev/error-formatting (issues and paths),
//! https://html.spec.whatwg.org/multipage/form-control-infrastructure.html#constraints,
//! https://developer.gnome.org/hig/patterns/feedback/
// ponytail: checks across fields run once a frame and are kept for it: a
// value changed later in the frame is checked by the next build (which
// `Ui.run` does at once after input). Run them per lookup if a frame
// built by hand needs them fresh.
// ponytail: external errors follow the path the server gave: after a row
// above is removed, one at `lines[1]` is cleared (its value changed or
// is gone), never moved with its row. Key them by row identity if
// servers answer about rows that move.
// ponytail: rules check text; a number's rules see it formatted (`{d}`).
// Typed rules (a range on an f64 without formatting) when a form needs
// them.
// ponytail: an async rule checks one value, not every row's
// (`"lines[].sku"`): a state per row, keyed by the row's key, when a form
// needs it.
// ponytail: a submit refused while a check waits isn't remembered: the
// person presses Send again once it's answered (the button busy
// meanwhile, `checking`). Submit on the answer if that's asked for.
// ponytail: at most `max_steps` steps (a bit each); a list per step
// when a form needs more.
// ponytail: no widget chosen by a value's type, no data shaped at run time
// (zod's `safeParse(unknown)`).

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const validate = @import("../core/validate.zig");
const semantics = @import("../core/semantics.zig");
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const lucide = @import("../icons/lucide.zig");
const field_mod = @import("field.zig");
const label_mod = @import("label.zig");
const icon = @import("icon.zig");
const common = @import("common.zig");
const log = std.log.scoped(.core);

const PathSegment = validate.PathSegment;
const Rule = validate.Rule;
const FieldState = field_mod.FieldState;

/// When a field's error shows.
pub const Show = enum {
    /// Once the field was left (touched), or after a submit.
    blur,
    /// Once the field's value was edited or it was left, or after a
    /// submit.
    input,
    /// Only after a submit.
    submit,
};

/// Where an error came from, highest priority first.
pub const Source = enum {
    /// `setErrors`: a server's answer.
    external,
    /// A rule in the table (`rule`).
    rule,
    /// A check across fields (`Options.checks`).
    check,
    /// The control's own: a number field's text that isn't a number.
    control,
};

/// One error: where, what to say and where it came from.
pub const Error = struct {
    /// Empty: about the whole form.
    path: []const PathSegment,
    message: []const u8,
    source: Source,
};

/// An error from outside (a server): a path and a message, both copied
/// by `setErrors`.
pub const External = struct {
    path: []const PathSegment = &.{},
    message: []const u8,
};

/// What a control's own invalid value says (a number field's text that
/// isn't a number), when nothing else does.
pub const control_message = "This value isn't valid.";

/// How a field is built through a form.
pub const FieldOptions = struct {
    /// The row's own identity (a record's id), for a field in a row:
    /// touched and edited stay with it when rows above are removed.
    /// Null: the path's indexes.
    key: ?u64 = null,
    /// Help under the control; empty for none. Borrowed until `endField`.
    hint: []const u8 = "",
    /// Puts the label beside the control, in this rect's columns
    /// (`widgets.FieldOptions.label_rect`).
    label_rect: ?Rect = null,
};

/// What a form path is checked as, at compile time.
const Kind = enum { text, list, record, scalar };

/// One segment of a path: a field's name, or every row of a list.
const Seg = union(enum) { field: []const u8, each };

/// A form over values of type `T`: a struct of text
/// (`std.ArrayList(u8)`), rows (`std.ArrayList(Row)`), nested structs,
/// bools, numbers, enums and optionals of them. Kept by the app across
/// frames; see the file's header.
pub fn Form(comptime T: type) type {
    comptime {
        if (kindOf(T) != .record) @compileError("zui.Form: values are a struct, not " ++ @typeName(T));
    }
    return struct {
        const Self = @This();

        /// What owns the values' text and rows: give it to `textInput`.
        gpa: std.mem.Allocator,
        /// The values, edited by the fields' controls and the app. Owned
        /// by the form, allocated with `gpa`.
        values: T,
        /// Where the values started (`init`, `reset`): what `changed`
        /// compares with. Owned by the form.
        start: T,
        /// Rules by path (`rule`); borrowed.
        rules: []const PathRules,
        /// Checks across fields; borrowed.
        checks: []const Check,
        /// When errors show.
        show: Show,
        /// A submit happened since the last `reset`: every error shows.
        submitted: bool = false,
        /// A submit gave true and `finish` wasn't called yet.
        submitting: bool = false,
        /// A copy of the values that submit gave true for, while
        /// `submitting`: what `setErrors` holds a server's answer to.
        sent: ?T = null,
        /// External errors (`setErrors`), in `external_arena`.
        external: std.ArrayList(Kept) = .empty,
        external_arena: std.heap.ArenaAllocator,
        /// The fields built in this frame and the last, each list in its
        /// own arena: `cur` is this frame's.
        frames: [2]Built,
        cur: u1 = 0,
        /// The frame `cur` is for (`Frame.serial`).
        serial: u64 = 0,
        /// The checks' issues this frame (in its arena); null until run.
        check_cache: ?[]const Error = null,
        /// Mixed into fields' ids: `reset` makes them new, forgetting
        /// touched and edited.
        generation: u64 = 0,
        /// The steps (`Options.steps`); borrowed. Empty: one page.
        step_list: []const Step = &.{},
        /// The step shown: an index into `step_list`. The app's to keep
        /// between runs; moved to the nearest visible step by any call
        /// once its step is hidden (`currentStep`).
        current: usize = 0,
        /// Steps left with Next (bit per step).
        left: u64 = 0,
        /// Steps a Next was refused on: their errors show (bit per step).
        refused: u64 = 0,
        /// The frame (`Frame.serial`) a step was changed in: one
        /// navigation a frame.
        nav_serial: u64 = 0,
        /// A step to focus the first invalid field of as its fields are
        /// built (`endField`), armed in frame `focus_serial`.
        focus_step: ?usize = null,
        focus_serial: u64 = 0,
        /// Async checks (`Options.async_rules`); borrowed.
        async_rules: []const AsyncRule = &.{},
        /// Given to each async rule's `start`: the app's.
        ctx: ?*anyopaque = null,
        /// Where each async rule stands, by index; owned.
        async_state: []AsyncState = &.{},
        /// A step whose Next waits on its async checks: moved on from
        /// when they're all answered ok (`answer`).
        waiting_step: ?usize = null,
        /// What had focus when that Next began waiting.
        waiting_focus: Id = .none,
        /// The waiting step's checks passed in a frame with input
        /// (`answer`): it moves on in the next frame, once that input
        /// reached its fields, unless an edit dropped the wait.
        // ponytail: it moves at that frame's first call taking the frame;
        // a `currentStep()` before it sees the old step for that frame
        // (another is asked for at once). Move it in `currentStep` too
        // if that frame shows.
        advance_due: bool = false,

        const Kept = struct { path: []const PathSegment, message: []const u8, hash: ?u64 };
        const Built = struct { arena: std.heap.ArenaAllocator, fields: std.ArrayList(BuiltField) = .empty };

        /// An app's check across fields: adds issues at any path.
        pub const Check = *const fn (values: *const T, issues: *Issues) void;

        /// Rules for every value at a path (`rule`).
        pub const PathRules = struct {
            /// The path as written (`"lines[].qty"`).
            pattern: []const u8,
            /// Borrowed.
            rules: []const Rule,
            /// Appends every value's issues (made by `rule`).
            visit: *const fn (values: *const T, arena: std.mem.Allocator, rules: []const Rule, out: *std.ArrayList(Error)) error{OutOfMemory}!void,
        };

        /// How a form starts.
        pub const Options = struct {
            rules: []const PathRules = &.{},
            checks: []const Check = &.{},
            show: Show = .blur,
            /// The steps of a multi-step form, in order (`step`); at
            /// most `max_steps`. Borrowed. Empty: one page.
            steps: []const Step = &.{},
            /// Checks that ask elsewhere (`asyncRule`); borrowed.
            async_rules: []const AsyncRule = &.{},
            /// Given to each async rule's `start`.
            ctx: ?*anyopaque = null,
        };

        /// Starts an async check of `text` (a copy is the starter's to
        /// make: it's the form's): gives the id `answer` will name it
        /// by, unique while it runs. An error is a check that can't run
        /// (`AsyncRule.failed_message`); `error.OutOfMemory` is passed
        /// on and the check tried again the next frame.
        pub const Start = *const fn (ctx: ?*anyopaque, f: *Ui.Frame, text: []const u8) anyerror!u32;

        /// A check that asks elsewhere (a server: is the name taken?)
        /// for the value at one path (`asyncRule`).
        pub const AsyncRule = struct {
            pattern: []const u8,
            path: []const PathSegment,
            start: Start,
            /// The field's error when the check can't run (`.failed`,
            /// or `start` failing).
            failed_message: []const u8,
            /// The value's text, as rules see it.
            text: *const fn (values: *const T, buf: *[64]u8) []const u8,
        };

        /// An async check of the value at `path` (one value, no `[]`),
        /// started by `start` once its rules pass: on leaving the
        /// field, `check_delay_ms` after the last edit, and on
        /// `submit` or `next`.
        pub fn asyncRule(comptime path: []const u8, start: Start, failed_message: []const u8) AsyncRule {
            const segs = comptime stepsOf(T, path);
            const V = Target(T, segs);
            comptime leafOnly(V, path);
            const p = comptime blk: {
                var out: [segs.len]PathSegment = undefined;
                for (segs, &out) |sg, *o| switch (sg) {
                    .field => |n| o.* = .{ .field = n },
                    .each => @compileError("zui.Form.asyncRule: one value, not every row's: " ++ path),
                };
                const final = out;
                break :blk final;
            };
            return .{ .pattern = path, .path = &p, .start = start, .failed_message = failed_message, .text = struct {
                fn text(values: *const T, buf: *[64]u8) []const u8 {
                    return textOf(V, ptrAt(T, segs, @constCast(values), &.{}).*, buf);
                }
            }.text };
        }

        /// What an async check found (`answer`).
        pub const AsyncAnswer = union(enum) {
            ok,
            /// What's wrong (copied, cut at `validate.max_message`).
            invalid: []const u8,
            /// It couldn't be checked (no network, a server error).
            failed,
        };

        const AsyncState = struct {
            /// The value's text when last looked at, hashed.
            seen: u64 = 0,
            /// When it last changed (`Frame.time_ms`).
            changed_ms: i64 = 0,
            /// An edit asked for a check (the field focused and
            /// edited): it starts once the edit is `check_delay_ms` old.
            armed: bool = false,
            /// The check running and the value it's about.
            flight: ?u32 = null,
            flight_hash: u64 = 0,
            /// The last answer and the value it was about.
            result: enum { none, ok, invalid, failed } = .none,
            result_hash: u64 = 0,
            message: [validate.max_message]u8 = undefined,
            message_len: usize = 0,
        };

        fn asyncHash(form: *const Self, k: usize) u64 {
            var buf: [64]u8 = undefined;
            return std.hash.Wyhash.hash(0, form.async_rules[k].text(&form.values, &buf));
        }

        /// Notes an edit of rule `k`'s value since last looked at: its
        /// time, and a Next waiting on its step goes.
        fn observe(form: *Self, k: usize, now: i64) void {
            const st = &form.async_state[k];
            const h = form.asyncHash(k);
            if (h == st.seen) return;
            st.seen = h;
            st.changed_ms = now;
            if (form.waiting_step) |w| if (form.underStep(w, form.async_rules[k].path)) {
                form.waiting_step = null;
            };
        }

        /// Whether rule `k`'s own rules (the sync ones at its path)
        /// refuse the value: no use asking elsewhere.
        fn asyncGated(form: *const Self, k: usize) bool {
            const r = form.async_rules[k];
            var buf: [64]u8 = undefined;
            const text = r.text(&form.values, &buf);
            // Nothing to ask about an empty value (`required` says
            // what's missing).
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) return true;
            for (form.rules) |pr| if (std.mem.eql(u8, pr.pattern, r.pattern)) {
                if (validate.check(text, pr.rules) != null) return true;
            };
            return false;
        }

        /// Rule `k` has an answer about the value as it is.
        fn asyncAnswered(form: *const Self, k: usize, h: u64) bool {
            const st = form.async_state[k];
            return st.result != .none and st.result_hash == h;
        }

        fn asyncPending(form: *const Self, k: usize) bool {
            const st = form.async_state[k];
            const h = form.asyncHash(k);
            if (form.asyncAnswered(k, h) or form.asyncGated(k)) return false;
            return st.flight != null and st.flight_hash == h;
        }

        /// Starts rule `k`'s check of the value as it is.
        fn asyncStart(form: *Self, f: *Ui.Frame, k: usize) error{OutOfMemory}!void {
            const st = &form.async_state[k];
            const r = form.async_rules[k];
            var buf: [64]u8 = undefined;
            const h = form.asyncHash(k);
            const id = r.start(form.ctx, f, r.text(&form.values, &buf)) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                log.info("form: the check of {s} couldn't start: {t}", .{ r.pattern, e });
                st.* = .{ .seen = st.seen, .changed_ms = st.changed_ms, .result = .failed, .result_hash = h };
                // A frame to show it (the field may be drawn already).
                f.redraw_in = @min(f.redraw_in orelse 1, 1);
                return;
            };
            st.armed = false;
            st.flight = id;
            st.flight_hash = h;
            st.result = .none;
            // A frame to show it waiting (`Bound.pending`, busy).
            f.redraw_in = @min(f.redraw_in orelse 1, 1);
        }

        /// Starts rule `k`'s check unless it's refused by its rules,
        /// answered (but for a failure: asked again) or running. True
        /// while it runs.
        fn asyncEnsure(form: *Self, f: *Ui.Frame, k: usize) error{OutOfMemory}!bool {
            form.observe(k, f.time_ms);
            const st = &form.async_state[k];
            const h = st.seen;
            if (form.asyncGated(k)) return false;
            if (form.asyncAnswered(k, h) and st.result != .failed) return false;
            if (st.flight != null and st.flight_hash == h) return true;
            try form.asyncStart(f, k);
            return st.flight != null;
        }

        /// The async rules' errors: an invalid answer at its path, one
        /// that couldn't run at its path too.
        fn asyncErrors(form: *Self, arena: std.mem.Allocator, out: *std.ArrayList(Error)) error{OutOfMemory}!void {
            for (form.async_rules, form.async_state, 0..) |r, st, k| {
                if (!form.asyncAnswered(k, form.asyncHash(k))) continue;
                switch (st.result) {
                    .invalid => try out.append(arena, .{ .path = try dupePath(arena, r.path), .message = try arena.dupe(u8, st.message[0..st.message_len]), .source = .rule }),
                    .failed => try out.append(arena, .{ .path = try dupePath(arena, r.path), .message = r.failed_message, .source = .rule }),
                    else => {},
                }
            }
        }

        /// Async check `id`'s answer. True when it counted: false for
        /// an id not running, one a later check replaced, or one about
        /// a value edited since (which is then checked in turn). A
        /// step's Next waiting on it moves on once all its checks are
        /// answered ok (in a frame with input, the next frame, unless
        /// that input edited the step: asks for it), or stays with the
        /// errors shown and the first focused.
        pub fn answer(form: *Self, f: *Ui.Frame, id: u32, ans: AsyncAnswer) error{OutOfMemory}!bool {
            form.sync(f);
            const k = for (form.async_state, 0..) |st, k| {
                if (st.flight == id) break k;
            } else return false;
            const st = &form.async_state[k];
            // Every value, not only this one's: an edit since the frame
            // began drops a waiting Next.
            for (0..form.async_rules.len) |j| form.observe(j, f.time_ms);
            st.flight = null;
            if (st.flight_hash != st.seen) {
                st.armed = true;
                return false;
            }
            st.result_hash = st.seen;
            switch (ans) {
                .ok => st.result = .ok,
                .failed => st.result = .failed,
                .invalid => |m| {
                    st.result = .invalid;
                    var n = @min(m.len, st.message.len);
                    while (n < m.len and n > 0 and m[n] & 0xC0 == 0x80) n -= 1;
                    @memcpy(st.message[0..n], m[0..n]);
                    st.message_len = n;
                },
            }
            const w = form.waiting_step orelse return true;
            if (!form.underStep(w, form.async_rules[k].path)) return true;
            if (ans == .ok) for (form.async_rules, 0..) |r, j| {
                if (form.underStep(w, r.path) and form.asyncPending(j)) return true;
            };
            if (form.current != w) {
                form.waiting_step = null;
                return true;
            }
            const errs = try form.errors(f);
            for (errs) |e| if (form.underStep(w, e.path)) {
                form.waiting_step = null;
                form.refused |= bit(w);
                // Focus goes to the field only if it's where the Next
                // left it: never pulled from where the person went.
                const now = if (f.input) |in| in.focused else Id.none;
                if (now == form.waiting_focus) form.focusStep(f, w, errs);
                return true;
            };
            form.nav_serial = f.serial; // one move a frame: a Next later in it does nothing
            if (f.events.len > 0) {
                // The frame's input may be on its way to the step's
                // fields, built after this: move on the next frame.
                form.advance_due = true;
                f.redraw_in = 0;
                return true;
            }
            form.waiting_step = null;
            form.advance(w);
            return true;
        }

        /// Whether the async check of `path` is waiting: to start (an
        /// edit's delay) or for its answer.
        pub fn pending(form: *const Self, comptime path: []const u8) bool {
            _ = comptime stepsOf(T, path);
            for (form.async_rules, 0..) |r, k| if (std.mem.eql(u8, r.pattern, path) and form.asyncPending(k)) return true;
            return false;
        }

        /// Whether any async check is waiting.
        pub fn checking(form: *const Self) bool {
            for (0..form.async_rules.len) |k| if (form.asyncPending(k)) return true;
            return false;
        }

        /// Whether a step shows for these values (a billing step only
        /// for a paid plan).
        pub const Visible = *const fn (values: *const T) bool;

        /// One step of a multi-step form (`step`).
        pub const Step = struct {
            /// What `go` and `StepProgress` name it by.
            id: []const u8,
            /// What the step indicator shows.
            title: []const u8,
            /// The paths it holds, read at compile time (`step`).
            paths: []const []const Seg,
            /// Null: always shown.
            visible: ?Visible = null,
        };

        /// Step `id` titled `title`, holding `paths` (checked against `T`
        /// at compile time as `field`'s are, `"lines[].qty"` every row's,
        /// `"lines"` every row whole), shown while `visible` says so
        /// (null: always).
        pub fn step(comptime id: []const u8, comptime title: []const u8, comptime paths: []const []const u8, visible: ?Visible) Step {
            const parsed = comptime blk: {
                var out: [paths.len][]const Seg = undefined;
                for (paths, &out) |p, *o| o.* = stepsOf(T, p);
                const final = out;
                break :blk final;
            };
            return .{ .id = id, .title = title, .paths = &parsed, .visible = visible };
        }

        /// What a check adds issues to, in the frame's arena.
        pub const Issues = struct {
            arena: std.mem.Allocator,
            list: *std.ArrayList(Error),
            /// Out of memory while adding: the form's caller gets the
            /// error (a check returns nothing).
            failed: bool = false,

            /// An issue at `path` (checked against `T` at compile time;
            /// "" for the whole form), with a row index for each `[]`;
            /// `message` is copied.
            pub fn fail(issues: *Issues, comptime path: []const u8, indexes: anytype, message: []const u8) void {
                const segs = comptime stepsOf(T, path);
                const idx = indexArray(segs, path, indexes);
                issues.put(pathOf(issues.arena, segs, &idx), message);
            }

            /// A `validate.Issue` (from `validate.check` in a check), its
            /// path and message copied.
            pub fn add(issues: *Issues, issue: validate.Issue) void {
                var buf: [validate.max_message]u8 = undefined;
                issues.put(dupePath(issues.arena, issue.path), validate.message(issue, &buf));
            }

            fn put(issues: *Issues, path: error{OutOfMemory}![]const PathSegment, message: []const u8) void {
                const p = path catch {
                    issues.failed = true;
                    return;
                };
                const m = issues.arena.dupe(u8, message) catch {
                    issues.failed = true;
                    return;
                };
                issues.list.append(issues.arena, .{ .path = p, .message = m, .source = .check }) catch {
                    issues.failed = true;
                };
            }
        };

        /// A field being built (`field`): build the control in `control`
        /// on `value`, then call `endField`.
        pub fn Bound(comptime V: type) type {
            return struct {
                /// The #428 field around the control.
                field: field_mod.Field,
                /// Where to build the control (pixels).
                control: Rect,
                /// The value at the field's path: the form's.
                value: *V,
                /// The field's path, in the frame's arena.
                path: []const PathSegment,
                /// `FieldOptions.key`: the row it is in.
                key: ?u64 = null,
                /// An async check of its value is waiting: show it
                /// (a spinner in the control's trailing room).
                pending: bool = false,
            };
        }

        /// The rules `rules` (borrowed) for every value at `path`, a
        /// path to text or a scalar, checked against `T` at compile
        /// time; rows' `[]` take every row.
        pub fn rule(comptime path: []const u8, rules: []const Rule) PathRules {
            const segs = comptime stepsOf(T, path);
            comptime leafOnly(Target(T, segs), path);
            return .{ .pattern = path, .rules = rules, .visit = struct {
                fn visit(values: *const T, arena: std.mem.Allocator, r: []const Rule, out: *std.ArrayList(Error)) error{OutOfMemory}!void {
                    var prefix: std.ArrayList(PathSegment) = .empty;
                    try visitRules(T, segs, values, arena, &prefix, r, out);
                }
            }.visit };
        }

        /// A form starting at a copy of `values` (the caller keeps its
        /// own). Free with `deinit`.
        pub fn init(gpa: std.mem.Allocator, values: T, opts: Options) error{OutOfMemory}!Self {
            std.debug.assert(opts.steps.len <= max_steps);
            const state = try gpa.alloc(AsyncState, opts.async_rules.len);
            errdefer gpa.free(state);
            var mine = try dupeValue(gpa, T, values);
            errdefer freeValue(gpa, T, &mine);
            var buf: [64]u8 = undefined;
            for (state, opts.async_rules) |*st, r| st.* = .{ .seen = std.hash.Wyhash.hash(0, r.text(&mine, &buf)) };
            return .{
                .gpa = gpa,
                .values = mine,
                .start = try dupeValue(gpa, T, values),
                .rules = opts.rules,
                .checks = opts.checks,
                .show = opts.show,
                .step_list = opts.steps,
                .async_rules = opts.async_rules,
                .ctx = opts.ctx,
                .async_state = state,
                .external_arena = .init(gpa),
                .frames = .{ .{ .arena = .init(gpa) }, .{ .arena = .init(gpa) } },
            };
        }

        pub fn deinit(form: *Self) void {
            freeValue(form.gpa, T, &form.values);
            freeValue(form.gpa, T, &form.start);
            form.dropSent();
            form.external_arena.deinit();
            for (&form.frames) |*fr| fr.arena.deinit();
            form.gpa.free(form.async_state);
        }

        fn dropSent(form: *Self) void {
            if (form.sent) |*v| freeValue(form.gpa, T, v);
            form.sent = null;
        }

        /// Whether the values differ from where they started, deeply.
        pub fn changed(form: *const Self) bool {
            return !eqlValue(T, &form.values, &form.start);
        }

        /// Puts the values back to `start`, or starts again at a copy of
        /// `new`; forgets touched, edited, submitted and external
        /// errors, and goes back to the first visible step. On out of memory nothing changes.
        pub fn reset(form: *Self, new: ?T) error{OutOfMemory}!void {
            var values = try dupeValue(form.gpa, T, new orelse form.start);
            errdefer freeValue(form.gpa, T, &values);
            if (new) |v| {
                const start = try dupeValue(form.gpa, T, v);
                freeValue(form.gpa, T, &form.start);
                form.start = start;
            }
            freeValue(form.gpa, T, &form.values);
            form.values = values;
            _ = form.external_arena.reset(.free_all);
            form.external = .empty;
            form.submitted = false;
            form.submitting = false;
            form.dropSent();
            form.generation +%= 1;
            form.current = 0;
            form.left = 0;
            form.refused = 0;
            form.focus_step = null;
            form.waiting_step = null;
            for (form.async_state, 0..) |*st, k| st.* = .{ .seen = form.asyncHash(k) };
        }

        /// Replaces the external errors with copies of `list` (paths
        /// from outside: one that leads nowhere is about the whole
        /// form). Each is cleared once its path's value changes; on out
        /// of memory the old ones stay. While `submitting` (before
        /// `finish`), they are about the values that submit sent: one
        /// at a value edited since is cleared at once, one at a value
        /// kept stays.
        pub fn setErrors(form: *Self, list: []const External) error{OutOfMemory}!void {
            const about: *const T = if (form.sent) |*v| v else &form.values;
            var arena: std.heap.ArenaAllocator = .init(form.gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            var kept: std.ArrayList(Kept) = .empty;
            try kept.ensureTotalCapacityPrecise(a, list.len);
            for (list) |e| kept.appendAssumeCapacity(.{
                .path = try dupePath(a, e.path),
                .message = try a.dupe(u8, e.message),
                .hash = hashAt(T, about, e.path),
            });
            form.external_arena.deinit();
            form.external_arena = arena;
            form.external = kept;
        }

        /// Whether an error at a field in `state` shows: after a submit,
        /// else as `show` says.
        pub fn shows(form: *const Self, state: FieldState) bool {
            return form.submitted or switch (form.show) {
                .blur => state.touched,
                .input => state.touched or state.dirty,
                .submit => false,
            };
        }

        /// Every error, by source (external, rules, checks, controls),
        /// built or not, in the frame's arena. Runs the checks again.
        /// Errors at paths only hidden steps hold are left out.
        pub fn errors(form: *Self, f: *Ui.Frame) error{OutOfMemory}![]const Error {
            form.sync(f);
            form.prune();
            const arena = f.arena;
            var out: std.ArrayList(Error) = .empty;
            for (form.external.items) |e| try out.append(arena, .{ .path = try dupePath(arena, e.path), .message = try arena.dupe(u8, e.message), .source = .external });
            for (form.rules) |r| try r.visit(&form.values, arena, r.rules, &out);
            try form.asyncErrors(arena, &out);
            form.check_cache = null;
            try out.appendSlice(arena, try form.checkIssues(f));
            // A field whose value changed or went since it was built, or
            // whose keyed row did (changed, or rows put in or taken out
            // of its list: which one stays at its index only its key
            // says), says nothing.
            for (form.fieldsBuilt()) |b| if (b.own_invalid and hashAt(T, &form.values, b.path) == b.value and
                (b.row == null or (hashAt(T, &form.values, b.path[0..rowEnd(b.path)]) == b.row and
                    lenAt(T, &form.values, b.path[0 .. rowEnd(b.path) - 1]) == b.rows)))
            {
                const said = for (out.items) |e| {
                    if (eqlPath(e.path, b.path)) break true;
                } else false;
                if (!said) try out.append(arena, .{ .path = try dupePath(arena, b.path), .message = control_message, .source = .control });
            };
            // Hidden steps' paths don't count.
            var kept: usize = 0;
            for (out.items) |e| if (!form.hiddenOnly(e.path)) {
                out.items[kept] = e;
                kept += 1;
            };
            out.items.len = kept;
            return out.items;
        }

        /// Whether there are no errors at all, built or not.
        pub fn valid(form: *Self, f: *Ui.Frame) error{OutOfMemory}!bool {
            return (try form.errors(f)).len == 0;
        }

        /// The first error at `path` with `indexes` (what its field
        /// shows), shown or not; null for none. In the frame's arena.
        pub fn errorFor(form: *Self, f: *Ui.Frame, comptime path: []const u8, indexes: anytype) error{OutOfMemory}!?[]const u8 {
            const segs = comptime stepsOf(T, path);
            const V = Target(T, segs);
            comptime leafOnly(V, path);
            const idx = indexArray(segs, path, indexes);
            form.sync(f);
            form.prune();
            return form.firstError(f, path, V, ptrAt(T, segs, &form.values, &idx), try pathOf(f.arena, segs, &idx));
        }

        /// A field for the value at `path` (a row index for each `[]`)
        /// in `rect`, labelled `label`: build its control in `control`
        /// on `value`, then `endField`. The path's error, the required
        /// mark and touched come from the form.
        pub fn field(form: *Self, f: *Ui.Frame, comptime path: []const u8, indexes: anytype, rect: Rect, label: []const u8, opts: FieldOptions) error{OutOfMemory}!Bound(Target(T, stepsOf(T, path))) {
            const segs = comptime stepsOf(T, path);
            const V = Target(T, segs);
            comptime leafOnly(V, path);
            const idx = indexArray(segs, path, indexes);
            form.sync(f);
            form.prune();
            const value = ptrAt(T, segs, &form.values, &idx);
            const p = try pathOf(f.arena, segs, &idx);
            const message = try form.firstError(f, path, V, value, p);
            var h: std.hash.Wyhash = .init(form.generation);
            h.update(path);
            if (opts.key) |k| h.update(std.mem.asBytes(&k)) else h.update(std.mem.sliceAsBytes(&idx));
            // Two forms' fields at the same path are two fields.
            h.update(std.mem.asBytes(&@intFromPtr(form)));
            var fld = try field_mod.beginField(f, @src(), rect, label, .{
                .key = h.final(),
                .hint = opts.hint,
                // Always an error (maybe empty): the message's line is
                // always there, so one coming moves nothing.
                .@"error" = message orelse "",
                .required = form.requires(path),
                .label_rect = opts.label_rect,
            });
            fld.shown_error = if (message != null and (form.shows(fld.state) or form.stepShows(p))) message else null;
            // The control's id under the field's, which `reset` makes
            // new: its own state (a number field's text) goes too.
            try f.pushId(fld.id);
            var waiting = false;
            for (form.async_rules, 0..) |r, k| if (eqlPath(r.path, p) and form.asyncPending(k)) {
                waiting = true;
            };
            return .{ .field = fld, .control = fld.control, .value = value, .path = p, .key = opts.key, .pending = waiting };
        }

        /// Ends what `field` started (`fld` is its `Bound`).
        pub fn endField(form: *Self, f: *Ui.Frame, fld: anytype) error{OutOfMemory}!void {
            f.popId();
            form.sync(f);
            const nodes = f.semantics.nodes.items;
            const at = fld.field.label_node;
            std.debug.assert(at < nodes.len); // endField without its field
            // The control's node, before the field marks it: its own
            // invalid (a number field's text) is the third source.
            const own_invalid = for (nodes[at + 1 ..]) |n| {
                if (n.parent == nodes[at].parent) break n.state.invalid;
            } else null;
            var control: Id = .none;
            if (f.input) |in| for (in.next.items[@min(fld.field.regions_from, in.next.items.len)..]) |r| if (r.sense.focus) {
                control = r.id;
                break;
            };
            try field_mod.endField(f, fld.field);
            try form.asyncField(f, fld.path, control, fld.field.state);
            // Nothing built: no field (its path still counts).
            const invalid = own_invalid orelse return;
            const fr = &form.frames[form.cur];
            const a = fr.arena.allocator();
            // With a key, the row it is in, as it is now. Fields of the
            // same row built before it saw the row before this one's
            // edits: theirs is brought up to date.
            const row_len = rowEnd(fld.path);
            const row = if (fld.key != null and row_len > 0) hashAt(T, &form.values, fld.path[0..row_len]) else null;
            const rows = if (row != null) lenAt(T, &form.values, fld.path[0 .. row_len - 1]) else null;
            if (row != null) for (fr.fields.items) |*b| {
                if (b.key == fld.key and b.row != null and eqlPath(b.path[0..rowEnd(b.path)], fld.path[0..row_len])) b.row = row;
            };
            try fr.fields.append(a, .{ .path = try dupePath(a, fld.path), .control = control, .label = try a.dupe(u8, fld.field.label), .own_invalid = invalid, .value = hashAt(T, &form.values, fld.path), .key = fld.key, .row = row, .rows = rows });
            // The first invalid field of the step a Next or submit went
            // to, now built.
            if (form.focus_step) |k| if (control != .none and form.underStep(k, fld.path) and (fld.field.shown_error != null or invalid)) {
                f.focus(control);
                form.focus_step = null;
            };
        }

        /// A field at `path` was built with `control` in `state`: its
        /// async checks start once it's left after an edit, or
        /// `check_delay_ms` after the last edit while it's focused (a
        /// frame asked for then); the control is busy while one waits.
        fn asyncField(form: *Self, f: *Ui.Frame, path: []const PathSegment, control: Id, state: FieldState) error{OutOfMemory}!void {
            for (form.async_rules, form.async_state, 0..) |r, *st, k| {
                if (!eqlPath(r.path, path)) continue;
                form.observe(k, f.time_ms);
                const h = st.seen;
                if (form.asyncGated(k) or form.asyncAnswered(k, h)) {
                    st.armed = false;
                } else if (!(st.flight != null and st.flight_hash == h) and state.dirty) {
                    const focused = control != .none and if (f.input) |in| in.focused == control else false;
                    const due = st.changed_ms +| check_delay_ms;
                    if (!focused or f.time_ms >= due) {
                        try form.asyncStart(f, k);
                    } else {
                        st.armed = true;
                        const left: u32 = @intCast(@min(due - f.time_ms, check_delay_ms));
                        f.redraw_in = @min(f.redraw_in orelse left, left);
                    }
                }
                if (form.asyncPending(k)) f.setBusy(control);
            }
        }

        /// Checks everything and shows every error. True when the values
        /// can be used: the form is then `submitting` until `finish`.
        /// False with errors (the first field built with one gets focus:
        /// this frame's fields, else the last frame's) or while a submit
        /// is under way. With steps, the earliest visible step holding an
        /// error becomes current and its first invalid field gets focus,
        /// as soon as it's built (this frame or the next).
        pub fn submit(form: *Self, f: *Ui.Frame) error{OutOfMemory}!bool {
            if (form.submitting) return false;
            form.submitted = true;
            form.sync(f);
            var waiting = false;
            for (form.async_rules, 0..) |r, k| if (!form.hiddenOnly(r.path) and try form.asyncEnsure(f, k)) {
                waiting = true;
            };
            const errs = try form.errors(f);
            if (errs.len == 0 and waiting) return false;
            if (errs.len == 0) {
                const sent = try dupeValue(form.gpa, T, form.values);
                form.dropSent();
                form.sent = sent;
                form.submitting = true;
                return true;
            }
            // To the earliest visible step holding an error.
            for (0..form.step_list.len) |k| if (form.stepShown(k)) for (errs) |e| if (form.underStep(k, e.path)) {
                form.current = k;
                form.focusStep(f, k, errs);
                return false;
            };
            if (f.input != null) for (form.fieldsBuilt()) |b| {
                if (b.control == .none) continue;
                for (errs) |e| if (eqlPath(e.path, b.path)) {
                    f.focus(b.control);
                    return false;
                };
            };
            return false;
        }

        /// The submit `submit` started is over: sent, or refused (give
        /// the answer to `setErrors` first, so it is about the values
        /// sent).
        pub fn finish(form: *Self) void {
            form.submitting = false;
            form.dropSent();
        }

        /// The current step, moved first to the nearest visible step
        /// (the one before on a tie) when its own is hidden. 0 when the
        /// form has no steps; unchanged when none is visible.
        pub fn currentStep(form: *Self) usize {
            form.settle();
            return form.current;
        }

        /// Checks the current step: runs every check, as `submit` does,
        /// but is stopped only by errors at its paths, which then show
        /// and the first of which gets focus. True when it had none: it
        /// is `done` and the next visible step is current (the last
        /// stays). One navigation a frame: a second `next`, `back` or
        /// `go` in the frame gives false and does nothing. A form
        /// without steps: false. On out of memory nothing changes.
        pub fn next(form: *Self, f: *Ui.Frame) error{OutOfMemory}!bool {
            form.sync(f);
            if (form.step_list.len == 0 or form.nav_serial == f.serial) return false;
            const k = form.currentStep();
            var waiting = false;
            for (form.async_rules, 0..) |r, j| if (form.underStep(k, r.path) and try form.asyncEnsure(f, j)) {
                waiting = true;
            };
            const errs = try form.errors(f);
            form.nav_serial = f.serial;
            for (errs) |e| if (form.underStep(k, e.path)) {
                form.refused |= bit(k);
                form.waiting_step = null;
                form.focusStep(f, k, errs);
                return false;
            };
            if (waiting) {
                form.waiting_step = k;
                form.advance_due = false;
                form.waiting_focus = if (f.input) |in| in.focused else Id.none;
                return false;
            }
            form.advance(k);
            return true;
        }

        /// Step `k` is left: done, the next visible one current.
        fn advance(form: *Self, k: usize) void {
            form.left |= bit(k);
            for (k + 1..form.step_list.len) |n| if (form.stepShown(n)) {
                form.current = n;
                break;
            };
        }

        /// The visible step before the current one, unchecked; false on
        /// the first, or after another navigation this frame.
        pub fn back(form: *Self, f: *Ui.Frame) bool {
            form.sync(f);
            if (form.step_list.len == 0 or form.nav_serial == f.serial) return false;
            form.waiting_step = null;
            var n = form.currentStep();
            while (n > 0) {
                n -= 1;
                if (!form.stepShown(n)) continue;
                form.current = n;
                form.nav_serial = f.serial;
                return true;
            }
            return false;
        }

        /// Makes visible step `id` current, unchecked; false when there
        /// is none, it's hidden, or after another navigation this frame.
        pub fn go(form: *Self, f: *Ui.Frame, id: []const u8) bool {
            form.sync(f);
            if (form.nav_serial == f.serial) return false;
            form.waiting_step = null;
            for (form.step_list, 0..) |st, n| if (std.mem.eql(u8, st.id, id)) {
                if (!form.stepShown(n)) return false;
                form.current = n;
                form.nav_serial = f.serial;
                return true;
            };
            return false;
        }

        /// Enter pressed this frame means Next on a step that isn't the
        /// last, unless it went to a multi-line text area or to
        /// something Enter presses (a button, a link, a step of the
        /// indicator). Call after the step's widgets: true when it
        /// moved on (`next`).
        pub fn nextOnEnter(form: *Self, f: *Ui.Frame) error{OutOfMemory}!bool {
            form.sync(f);
            if (form.step_list.len == 0) return false;
            const k = form.currentStep();
            const later = for (k + 1..form.step_list.len) |n| {
                if (form.stepShown(n)) break true;
            } else false;
            if (!later) return false;
            for (f.events, 0..) |e, n| {
                if (e != .key or !e.key.pressed or e.key.repeat or e.key.key != .enter) continue;
                const m = e.key.mods;
                if (m.ctrl or m.alt or m.super or m.shift) continue;
                const to = if (f.targets.len == f.events.len) f.targets[n] else if (f.input) |i| i.focused else Id.none;
                if (to != .none) if (nodeById(f, to)) |node| if (entersItself(node)) continue;
                return try form.next(f);
            }
            return false;
        }

        /// The visible steps, in order, with where each stands: in the
        /// frame's arena.
        pub fn steps(form: *Self, f: *Ui.Frame) error{OutOfMemory}![]const StepProgress {
            form.sync(f);
            const cur = form.currentStep();
            const errs = try form.errors(f);
            var out: std.ArrayList(StepProgress) = .empty;
            for (form.step_list, 0..) |st, k| {
                if (!form.stepShown(k)) continue;
                const all = form.submitted or (form.left | form.refused) & bit(k) != 0;
                var count: usize = 0;
                next: for (errs, 0..) |e, j| {
                    if (!form.underStep(k, e.path) or !(all or e.source == .external)) continue;
                    for (errs[0..j]) |prev| if ((all or prev.source == .external) and eqlPath(prev.path, e.path)) continue :next;
                    count += 1;
                }
                try out.append(f.arena, .{
                    .index = k,
                    .id = st.id,
                    .title = st.title,
                    .current = k == cur,
                    .done = form.left & bit(k) != 0 and count == 0,
                    .error_count = count,
                    .busy = form.waiting_step == k or for (form.async_rules, 0..) |r, j| {
                        if (form.underStep(k, r.path) and form.asyncPending(j)) break true;
                    } else false,
                });
            }
            return out.items;
        }

        /// The fields built this frame, or the last frame's when none
        /// were built yet: path, label, control. Valid until the frame
        /// after next.
        pub fn fieldsBuilt(form: *const Self) []const BuiltField {
            const now = form.frames[form.cur].fields.items;
            return if (now.len > 0) now else form.frames[form.cur ^ 1].fields.items;
        }

        /// The size for layout of a form field: `widgets.fieldContent`
        /// with the message's line always there.
        pub fn fieldContent(f: *Ui.Frame, label: []const u8, control: layout.Content, opts: FieldOptions) error{OutOfMemory}!layout.Content {
            return field_mod.content(f, label, control, .{ .hint = opts.hint, .label_rect = opts.label_rect, .@"error" = "" });
        }

        /// A new frame: this frame's list of fields starts empty, the
        /// last one's kept.
        fn sync(form: *Self, f: *Ui.Frame) void {
            if (f.serial == form.serial) return;
            form.serial = f.serial;
            form.cur ^= 1;
            const fr = &form.frames[form.cur];
            _ = fr.arena.reset(.retain_capacity);
            fr.fields = .empty;
            form.check_cache = null;
            // A focus waits for the frame after the one that asked.
            if (form.focus_step != null and f.serial > form.focus_serial +| 1) form.focus_step = null;
            for (0..form.async_rules.len) |k| form.observe(k, f.time_ms);
            if (form.advance_due) {
                form.advance_due = false;
                if (form.waiting_step) |w| if (form.current == w) {
                    form.waiting_step = null;
                    form.advance(w);
                    f.redraw_in = 0; // a frame built from the new step
                };
            }
            form.settle();
        }

        /// Whether step `k` shows for the values now.
        fn stepShown(form: *const Self, k: usize) bool {
            const v = form.step_list[k].visible orelse return true;
            return v(&form.values);
        }

        /// The current step hidden (or past the end): to the nearest
        /// visible one, the one before on a tie.
        fn settle(form: *Self) void {
            const n = form.step_list.len;
            if (n == 0 or (form.current < n and form.stepShown(form.current))) return;
            const from = @min(form.current, n - 1);
            form.current = from;
            for (0..n) |d| {
                if (from >= d and form.stepShown(from - d)) {
                    form.current = from - d;
                    return;
                }
                if (from + d < n and form.stepShown(from + d)) {
                    form.current = from + d;
                    return;
                }
            }
        }

        /// Whether step `k` holds `path`.
        fn underStep(form: *const Self, k: usize, path: []const PathSegment) bool {
            for (form.step_list[k].paths) |pat| if (covers(pat, path)) return true;
            return false;
        }

        /// Whether `path` is held by steps, all of them hidden.
        fn hiddenOnly(form: *const Self, path: []const PathSegment) bool {
            var held = false;
            for (0..form.step_list.len) |k| if (form.underStep(k, path)) {
                if (form.stepShown(k)) return false;
                held = true;
            };
            return held;
        }

        /// Whether errors at `path` show because of its step: it was
        /// left with Next, or a Next was refused on it.
        fn stepShows(form: *const Self, path: []const PathSegment) bool {
            for (0..form.step_list.len) |k| if ((form.left | form.refused) & bit(k) != 0 and form.underStep(k, path)) return true;
            return false;
        }

        /// Focuses step `k`'s first field built with an error in `errs`,
        /// or, when none of its fields is built yet, the first invalid
        /// one as it is (`endField`, this frame or the next).
        fn focusStep(form: *Self, f: *Ui.Frame, k: usize, errs: []const Error) void {
            if (f.input == null) return;
            // This frame's: a field not built this frame has lost focus
            // by the next.
            for (form.frames[form.cur].fields.items) |b| {
                if (b.control == .none or !form.underStep(k, b.path)) continue;
                for (errs) |e| if (eqlPath(e.path, b.path)) {
                    f.focus(b.control);
                    form.focus_step = null;
                    return;
                };
            }
            form.focus_step = k;
            form.focus_serial = f.serial;
        }

        /// Drops external errors whose path's value changed.
        fn prune(form: *Self) void {
            var k: usize = 0;
            while (k < form.external.items.len) {
                const e = form.external.items[k];
                if (e.hash) |h| if (hashAt(T, &form.values, e.path) != h) {
                    _ = form.external.orderedRemove(k);
                    continue;
                };
                k += 1;
            }
        }

        /// The checks' issues, run once a frame.
        fn checkIssues(form: *Self, f: *Ui.Frame) error{OutOfMemory}![]const Error {
            if (form.check_cache) |c| return c;
            var list: std.ArrayList(Error) = .empty;
            var issues: Issues = .{ .arena = f.arena, .list = &list };
            for (form.checks) |c| c(&form.values, &issues);
            if (issues.failed) return error.OutOfMemory;
            form.check_cache = list.items;
            return list.items;
        }

        /// The first error at `p` (`pattern`'s path), by source.
        fn firstError(form: *Self, f: *Ui.Frame, comptime pattern: []const u8, comptime V: type, value: *const V, p: []const PathSegment) error{OutOfMemory}!?[]const u8 {
            for (form.external.items) |e| if (eqlPath(e.path, p)) return try f.arena.dupe(u8, e.message);
            var buf: [64]u8 = undefined;
            for (form.rules) |r| if (std.mem.eql(u8, r.pattern, pattern)) {
                if (validate.check(textOf(V, value.*, &buf), r.rules)) |issue| return try messageText(f.arena, issue);
            };
            for (form.async_rules, form.async_state, 0..) |r, st, k| if (eqlPath(r.path, p) and form.asyncAnswered(k, form.asyncHash(k))) switch (st.result) {
                .invalid => return try f.arena.dupe(u8, st.message[0..st.message_len]),
                .failed => return r.failed_message,
                else => {},
            };
            for (try form.checkIssues(f)) |e| if (eqlPath(e.path, p)) return e.message;
            return null;
        }

        /// Whether a rule at `pattern` (a path as written: "links[].url")
        /// requires a value: the field's label gets the mark.
        pub fn requires(form: *const Self, pattern: []const u8) bool {
            for (form.rules) |r| if (std.mem.eql(u8, r.pattern, pattern)) for (r.rules) |x| if (x.kind == .required) return true;
            return false;
        }
    };
}

/// Most steps a form takes.
pub const max_steps = 64;

/// How long after the last edit an async check starts while its field
/// has focus (the frame clock's ms); leaving the field starts it at once.
pub const check_delay_ms = 300;

/// Where a visible step stands (`Form.steps`).
pub const StepProgress = struct {
    /// Its index in the form's steps (`Options.steps`), hidden ones
    /// counted.
    index: usize,
    id: []const u8,
    title: []const u8,
    /// The step shown.
    current: bool,
    /// Left with Next and free of errors now.
    done: bool,
    /// Its Next waits on async checks, or one of its checks is.
    busy: bool = false,
    /// The paths under it with an error that shows: once it was left or
    /// a Next refused on it, after a submit, and a server's always.
    error_count: usize,
};

fn bit(k: usize) u64 {
    return @as(u64, 1) << @intCast(k);
}

/// Whether `pattern` (a step's path, `[]` any row) holds `path`: it
/// leads there or to something holding it.
fn covers(pattern: []const Seg, path: []const PathSegment) bool {
    if (path.len < pattern.len) return false;
    for (pattern, path[0..pattern.len]) |s, p| switch (s) {
        .field => |n| if (p != .field or !std.mem.eql(u8, n, p.field)) return false,
        .each => if (p != .index) return false,
    };
    return true;
}

/// The node of widget `id` in this frame's tree; null when not built.
fn nodeById(f: *const Ui.Frame, id: Id) ?semantics.Node {
    for (f.semantics.nodes.items) |n| if (n.id == id) return n;
    return null;
}

/// Whether Enter on `node` is its own: a new line, or a press.
fn entersItself(node: semantics.Node) bool {
    if (node.state.multiline) return true;
    return switch (node.role) {
        .button, .toggle_button, .link, .menuitem, .combobox, .list_item, .tab, .treeitem, .document => true,
        else => false,
    };
}

/// A field a form built (`fieldsBuilt`): what the summary links to.
pub const BuiltField = struct {
    path: []const PathSegment,
    /// The control's focusable region; none when it has none (disabled).
    control: Id,
    label: []const u8,
    /// The control said its value is invalid itself.
    own_invalid: bool,
    /// A hash of the value at `path` as the field was built: its
    /// `own_invalid` holds only while the value there is the same.
    value: ?u64 = null,
    /// `FieldOptions.key`: the row it is in.
    key: ?u64 = null,
    /// With a key, a hash of its row (the list item its path last
    /// indexes) after the row's fields built so far: `own_invalid` holds
    /// only while that row is still at the path, so a row shifted into
    /// its index doesn't take it, even with the same value. Without a key
    /// the control's state stays at the index, and so does its invalid.
    row: ?u64 = null,
    /// With a key, how many rows its list held as it was built: rows
    /// put in or taken out drop `own_invalid`, since rows with the same
    /// contents are told apart only by their keys, which the form sees
    /// only as fields are built. The next build says it again.
    rows: ?usize = null,
};

/// How much of `path` leads to the row it is in (up to and with its
/// last index); 0 for a path in no row.
fn rowEnd(path: []const PathSegment) usize {
    var n = path.len;
    while (n > 0) : (n -= 1) if (path[n - 1] == .index) return n;
    return 0;
}

/// A compile error unless `V` is what a field or rule holds.
fn leafOnly(comptime V: type, comptime path: []const u8) void {
    const k = kindOf(V);
    if (k == .list and kindOf(Elem(V)) == .text) return; // a multi-select's texts
    if (k != .text and k != .scalar) @compileError("zui.Form: \"" ++ path ++ "\" is a " ++ @typeName(V) ++ ": a field and its rules hold text, a list of texts or a scalar");
}

/// How the summary is built.
pub const SummaryOptions = struct {
    /// Tells apart summaries built by the same call.
    key: u64 = 0,
};

/// One line of the summary.
const Item = struct { text: []const u8, control: Id, order: usize };

/// The form's errors listed in `rect` (pixels), as an `alert` named "3
/// problems to fix": each path's first error, those about the whole
/// form or a field not built first, then the fields' in the order they
/// were built ("Email: Enter an email address..."; a field in a list's
/// row with the row's number from 1 after its label: "Link 2: ...", a
/// row of a row's "Qty 3.2: ..."), each a link (click,
/// Enter) that focuses its field. Every error after a submit, the
/// external ones always; nothing drawn and no node when none.
/// `form` is a `*Form(T)`. Lines past `rect` are left out.
pub fn formErrors(f: *Ui.Frame, comptime src: std.builtin.SourceLocation, rect: Rect, form: anytype, opts: SummaryOptions) error{OutOfMemory}!void {
    const items = try summaryItems(f, form);
    if (items.len == 0) return;
    const id = f.id(src, opts.key);
    const c = f.theme.colors;
    const s = f.scale;
    const pad = @round(f.theme.spacing.md * s);
    const gap = @round(f.theme.spacing.sm * s);
    const row = rowHeight(f);
    const radius = f.theme.radii.md * s;
    const title = try std.fmt.allocPrint(f.arena, "{d} problem{s} to fix", .{ items.len, if (items.len == 1) "" else "s" });
    try f.add(.{ .rect = .{ .rect = rect, .color = c.surface, .radius = .all(radius) } });
    try f.add(.{ .border = .{ .rect = rect, .color = c.invalid, .width = @max(1, @round(s)), .radius = .all(radius) } });
    try f.beginNode(.{ .id = id, .role = .alert, .label = title, .bounds = rect });
    defer f.endNode();
    const x = rect.x + pad + row + gap;
    const w = @max(0, rect.x + rect.w - pad - x);
    var y = rect.y + pad;
    try icon.icon(f, .{ .x = rect.x + pad, .y = y, .w = row, .h = row }, lucide.circle_alert, .{ .size = 16, .weight = 1.5, .color = c.invalid });
    try label_mod.draw(f, .{ .x = x, .y = y, .w = w, .h = row }, title, .{ .color = c.invalid });
    y += row;
    const size = f.theme.text.body * s;
    for (items, 0..) |it, k| {
        if (y + row > rect.y + rect.h) break;
        const r: Rect = .{ .x = x, .y = y, .w = w, .h = row };
        y += row;
        if (it.control == .none) {
            try f.describe(.{ .role = .label, .label = it.text, .bounds = r });
            try label_mod.draw(f, r, it.text, .{});
            continue;
        }
        const link: Id = .of(id, @src(), k);
        const i = try f.interact(link, r, .{ .click = true, .focus = true });
        try f.describe(.{ .id = link, .role = .link, .label = it.text, .bounds = r });
        try label_mod.draw(f, r, it.text, .{ .color = c.accent });
        // Underlined: a link isn't told by its color alone.
        const tw = if (f.faces.len > 0) @min(w, measure.width(f.faces, it.text, size)) else 0;
        const ly = @round(r.y + r.h / 2 + size * 0.55);
        try f.add(.{ .line = .{ .from = .{ .x = x, .y = ly }, .to = .{ .x = x + tw, .y = ly }, .width = @max(1, @round(s)), .color = c.accent } });
        if (i.focused) try common.focusRing(f, r, f.theme.radii.sm * s);
        if (common.activated(f, link, i)) f.focus(it.control);
    }
}

/// The summary's size for layout: as tall as its lines (none: 0).
pub fn formErrorsContent(f: *Ui.Frame, form: anytype) error{OutOfMemory}!layout.Content {
    const n = (try summaryItems(f, form)).len;
    const h = if (n == 0) 0 else 2 * @round(f.theme.spacing.md * f.scale) + rowHeight(f) * @as(f32, @floatFromInt(n + 1));
    return common.fixedContent(f, 0, h);
}

fn rowHeight(f: *const Ui.Frame) f32 {
    return @round(f.theme.text.body * 1.75 * f.scale);
}

/// What the summary lists (see `formErrors`), in the frame's arena.
fn summaryItems(f: *Ui.Frame, form: anytype) error{OutOfMemory}![]const Item {
    const errs = try form.errors(f);
    const built = form.fieldsBuilt();
    var items: std.ArrayList(Item) = .empty;
    next: for (errs, 0..) |e, k| {
        const listed = struct {
            fn listed(fm: anytype, x: Error) bool {
                return fm.submitted or x.source == .external or fm.stepShows(x.path);
            }
        }.listed;
        if (!listed(form, e)) continue;
        for (errs[0..k]) |prev| if (listed(form, prev) and eqlPath(prev.path, e.path)) continue :next;
        const at = for (built, 0..) |b, j| {
            if (b.path.len > 0 and eqlPath(b.path, e.path)) break j;
        } else null;
        try items.append(f.arena, if (at) |j| .{
            .text = if (built[j].label.len > 0) try lineText(f.arena, built[j].label, e.path, e.message) else e.message,
            .control = built[j].control,
            .order = j + 1,
        } else .{ .text = e.message, .control = .none, .order = 0 });
    }
    std.sort.insertion(Item, items.items, {}, struct {
        fn less(_: void, a: Item, b: Item) bool {
            return a.order < b.order;
        }
    }.less);
    return items.items;
}

/// A summary line: "Email: message"; a field in a list's row with the
/// row's number after its label, from 1 ("Link 2: message"), rows in
/// rows each ("Qty 3.2: message", row 3, its row 2).
fn lineText(a: std.mem.Allocator, label: []const u8, path: []const PathSegment, message: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.writeAll(label) catch return error.OutOfMemory;
    var first = true;
    for (path) |seg| if (seg == .index) {
        w.print("{s}{d}", .{ if (first) " " else ".", seg.index + 1 }) catch return error.OutOfMemory;
        first = false;
    };
    w.print(": {s}", .{message}) catch return error.OutOfMemory;
    return out.written();
}

/// What `kind` a type is in a form's values.
fn kindOf(comptime S: type) Kind {
    if (S == std.ArrayList(u8)) return .text;
    return switch (@typeInfo(S)) {
        .@"struct" => if (@hasField(S, "items") and @hasField(S, "capacity") and @typeInfo(@FieldType(S, "items")) == .pointer and
            S == std.ArrayList(@typeInfo(@FieldType(S, "items")).pointer.child)) .list else .record,
        .bool, .int, .float, .@"enum" => .scalar,
        .optional => |o| if (kindOf(o.child) == .scalar) .scalar else @compileError("zui.Form: an optional holds a scalar, not " ++ @typeName(o.child)),
        else => @compileError("zui.Form: a value can't be a " ++ @typeName(S)),
    };
}

/// A list's row type.
fn Elem(comptime S: type) type {
    return @typeInfo(@FieldType(S, "items")).pointer.child;
}

const Parsed = struct { steps: []const Seg = &.{}, err: ?[]const u8 = null };

/// `path` read against `S`: its steps, or what's wrong with it. Names
/// joined by dots, `[]` after a list for every row; "" is the whole
/// value.
fn parsePath(comptime S: type, comptime path: []const u8) Parsed {
    comptime {
        var steps: []const Seg = &.{};
        if (path.len == 0) return .{};
        var cur = S;
        var i = 0;
        while (true) {
            const from = i;
            while (i < path.len and path[i] != '.' and path[i] != '[') i += 1;
            const name = path[from..i];
            if (name.len == 0) return .{ .err = "an empty name" };
            switch (kindOf(cur)) {
                .record => {},
                .list => return .{ .err = "\"" ++ path[0..from -| 1] ++ "\" is a list: write " ++ path[0..from -| 1] ++ "[] for its rows" },
                .text, .scalar => return .{ .err = "\"" ++ path[0..from -| 1] ++ "\" has no fields" },
            }
            if (!@hasField(cur, name)) return .{ .err = "no field \"" ++ name ++ "\" in " ++ @typeName(cur) };
            cur = @FieldType(cur, name);
            steps = steps ++ [_]Seg{.{ .field = name }};
            while (i < path.len and path[i] == '[') : (i += 2) {
                if (i + 1 >= path.len or path[i + 1] != ']') return .{ .err = "indexes are given at run time: write []" };
                if (kindOf(cur) != .list) return .{ .err = "\"" ++ path[0..i] ++ "\" isn't a list" };
                cur = Elem(cur);
                steps = steps ++ [_]Seg{.each};
            }
            if (i == path.len) return .{ .steps = steps };
            if (path[i] != '.') return .{ .err = "a name after []: write [].name" };
            i += 1;
        }
    }
}

/// `path`'s steps; a compile error naming what's wrong.
fn stepsOf(comptime S: type, comptime path: []const u8) []const Seg {
    const p = comptime parsePath(S, path);
    if (p.err) |e| @compileError("zui.Form: " ++ e ++ " (in \"" ++ path ++ "\")");
    return p.steps;
}

/// The type a path's steps lead to.
fn Target(comptime S: type, comptime steps: []const Seg) type {
    var cur = S;
    for (steps) |s| cur = switch (s) {
        .field => |n| @FieldType(cur, n),
        .each => Elem(cur),
    };
    return cur;
}

/// How many row indexes a path takes.
fn rowCount(comptime steps: []const Seg) usize {
    var n: usize = 0;
    for (steps) |s| n += @intFromBool(s == .each);
    return n;
}

/// `indexes` (a tuple of integers) as an array, its count checked
/// against `steps` at compile time.
fn indexArray(comptime steps: []const Seg, comptime path: []const u8, indexes: anytype) [rowCount(steps)]usize {
    const n = comptime rowCount(steps);
    if (@typeInfo(@TypeOf(indexes)).@"struct".field_names.len != n)
        @compileError(std.fmt.comptimePrint("zui.Form: \"{s}\" takes {d} row index(es)", .{ path, n }));
    var out: [n]usize = undefined;
    inline for (0..n) |k| out[k] = @intCast(indexes[k]);
    return out;
}

/// The value at `steps` with the rows `idx`, in `v`. A row index past
/// the list's end is the caller's bug (a safety panic).
fn ptrAt(comptime S: type, comptime steps: []const Seg, v: *S, idx: []const usize) *Target(S, steps) {
    if (steps.len == 0) return v;
    return switch (steps[0]) {
        .field => |n| ptrAt(@FieldType(S, n), steps[1..], &@field(v, n), idx),
        .each => ptrAt(Elem(S), steps[1..], &v.items[idx[0]], idx[1..]),
    };
}

/// The path `steps` with rows `idx`, in `arena`.
fn pathOf(arena: std.mem.Allocator, comptime steps: []const Seg, idx: []const usize) error{OutOfMemory}![]const PathSegment {
    const out = try arena.alloc(PathSegment, steps.len);
    var k: usize = 0;
    inline for (steps, 0..) |s, j| switch (s) {
        .field => |n| out[j] = .{ .field = n },
        .each => {
            out[j] = .{ .index = idx[k] };
            k += 1;
        },
    };
    return out;
}

/// Every value at `steps` in `v`, checked by `rules`: their issues
/// appended to `out`, each with its path (`prefix` and the rest).
fn visitRules(comptime S: type, comptime steps: []const Seg, v: *const S, arena: std.mem.Allocator, prefix: *std.ArrayList(PathSegment), rules: []const Rule, out: *std.ArrayList(Error)) error{OutOfMemory}!void {
    if (steps.len == 0) {
        var buf: [64]u8 = undefined;
        var found: std.ArrayList(validate.Issue) = .empty;
        const path = try arena.dupe(PathSegment, prefix.items);
        try validate.checkAll(arena, &found, path, textOf(S, v.*, &buf), rules);
        for (found.items) |issue| try out.append(arena, .{ .path = path, .message = try messageText(arena, issue), .source = .rule });
        return;
    }
    switch (steps[0]) {
        .field => |n| {
            try prefix.append(arena, .{ .field = n });
            defer prefix.items.len -= 1;
            try visitRules(@FieldType(S, n), steps[1..], &@field(v, n), arena, prefix, rules, out);
        },
        .each => for (v.items, 0..) |*row, k| {
            try prefix.append(arena, .{ .index = k });
            defer prefix.items.len -= 1;
            try visitRules(Elem(S), steps[1..], row, arena, prefix, rules, out);
        },
    }
}

fn messageText(arena: std.mem.Allocator, issue: validate.Issue) error{OutOfMemory}![]const u8 {
    var buf: [validate.max_message]u8 = undefined;
    return arena.dupe(u8, validate.message(issue, &buf));
}

/// A value as the rules read it: text as is, a number as `{d}` (`{e}`
/// past `buf`), a bool "true" or "", an enum its tag's name, null "".
fn textOf(comptime S: type, v: S, buf: *[64]u8) []const u8 {
    if (comptime kindOf(S) == .text) return v.items;
    if (comptime kindOf(S) == .list) {
        // A multi-select's texts, joined: `required` is "pick one".
        // ponytail: cut at 64 bytes, so a length rule past that sees
        // 64; a count rule (pick at most n) when asked.
        var n: usize = 0;
        for (v.items, 0..) |item, k| for ([_][]const u8{ if (k > 0) ", " else "", item.items }) |part| {
            const take = @min(part.len, buf.len - n);
            @memcpy(buf[n..][0..take], part[0..take]);
            n += take;
        };
        return buf[0..n];
    }
    return switch (@typeInfo(S)) {
        .bool => if (v) "true" else "",
        .int => std.fmt.bufPrint(buf, "{d}", .{v}) catch unreachable, // an int fits 64 bytes
        .float => std.fmt.bufPrint(buf, "{d}", .{v}) catch std.fmt.bufPrint(buf, "{e}", .{v}) catch unreachable,
        .@"enum" => @tagName(v),
        .optional => |o| if (v) |inner| textOf(o.child, inner, buf) else "",
        else => comptime unreachable, // kindOf allows nothing else
    };
}

/// A deep copy of `v` (text and rows new, from `gpa`); all or nothing.
fn dupeValue(gpa: std.mem.Allocator, comptime S: type, v: S) error{OutOfMemory}!S {
    switch (comptime kindOf(S)) {
        .scalar => return v,
        .text => {
            var out: S = .empty;
            try out.appendSlice(gpa, v.items);
            return out;
        },
        .list => {
            var out: S = .empty;
            errdefer freeValue(gpa, S, &out);
            try out.ensureTotalCapacityPrecise(gpa, v.items.len);
            for (v.items) |row| out.appendAssumeCapacity(try dupeValue(gpa, Elem(S), row));
            return out;
        },
        .record => {
            var out: S = v;
            const info = @typeInfo(S).@"struct";
            var done: usize = 0;
            errdefer inline for (info.field_names, info.field_types, 0..) |name, FT, k| if (k < done) freeValue(gpa, FT, &@field(out, name));
            inline for (info.field_names, info.field_types, 0..) |name, FT, k| {
                @field(out, name) = try dupeValue(gpa, FT, @field(v, name));
                done = k + 1;
            }
            return out;
        },
    }
}

/// Frees what `dupeValue` made; `v` is left empty.
fn freeValue(gpa: std.mem.Allocator, comptime S: type, v: *S) void {
    switch (comptime kindOf(S)) {
        .scalar => {},
        .text => v.deinit(gpa),
        .list => {
            for (v.items) |*row| freeValue(gpa, Elem(S), row);
            v.deinit(gpa);
        },
        .record => inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, FT| freeValue(gpa, FT, &@field(v, name)),
    }
}

/// Whether `a` and `b` hold the same values, deeply.
fn eqlValue(comptime S: type, a: *const S, b: *const S) bool {
    switch (comptime kindOf(S)) {
        .scalar => return std.meta.eql(a.*, b.*),
        .text => return std.mem.eql(u8, a.items, b.items),
        .list => {
            if (a.items.len != b.items.len) return false;
            for (a.items, b.items) |*x, *y| if (!eqlValue(Elem(S), x, y)) return false;
            return true;
        },
        .record => {
            inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, FT| if (!eqlValue(FT, &@field(a, name), &@field(b, name))) return false;
            return true;
        },
    }
}

/// Feeds `v`'s values, deeply, to `h`.
fn hashValue(comptime S: type, v: *const S, h: *std.hash.Wyhash) void {
    switch (comptime kindOf(S)) {
        .scalar => {
            var buf: [64]u8 = undefined;
            const t = textOf(S, v.*, &buf);
            h.update(std.mem.asBytes(&t.len));
            h.update(t);
            // null and false read "" as an empty text would: tell them
            // apart from 0.
            if (@typeInfo(S) == .optional) h.update(&.{@intFromBool(v.* == null)});
        },
        .text => {
            h.update(std.mem.asBytes(&v.items.len));
            h.update(v.items);
        },
        .list => {
            h.update(std.mem.asBytes(&v.items.len));
            for (v.items) |*row| hashValue(Elem(S), row, h);
        },
        .record => inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |name, FT| hashValue(FT, &@field(v, name), h),
    }
}

/// The hash of the value at `path` (from a server: untrusted) in `v`, or
/// null when it leads nowhere (a name that isn't a field, a row past
/// the end, an index into what isn't a list).
fn hashAt(comptime S: type, v: *const S, path: []const PathSegment) ?u64 {
    if (path.len == 0) {
        var h: std.hash.Wyhash = .init(0);
        hashValue(S, v, &h);
        return h.final();
    }
    switch (comptime kindOf(S)) {
        .record => switch (path[0]) {
            .field => |name| inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |fname, FT| {
                if (std.mem.eql(u8, fname, name)) return hashAt(FT, &@field(v, fname), path[1..]);
            },
            .index => {},
        },
        .list => switch (path[0]) {
            .index => |k| if (k < v.items.len) return hashAt(Elem(S), &v.items[k], path[1..]),
            .field => {},
        },
        .text, .scalar => {},
    }
    return null;
}

/// How many items the list at `path` holds; null when it isn't one.
fn lenAt(comptime S: type, v: *const S, path: []const PathSegment) ?usize {
    switch (comptime kindOf(S)) {
        .record => if (path.len > 0) switch (path[0]) {
            .field => |name| inline for (@typeInfo(S).@"struct".field_names, @typeInfo(S).@"struct".field_types) |fname, FT| {
                if (std.mem.eql(u8, fname, name)) return lenAt(FT, &@field(v, fname), path[1..]);
            },
            .index => {},
        },
        .list => {
            if (path.len == 0) return v.items.len;
            switch (path[0]) {
                .index => |k| if (k < v.items.len) return lenAt(Elem(S), &v.items[k], path[1..]),
                .field => {},
            }
        },
        .text, .scalar => {},
    }
    return null;
}

fn eqlPath(a: []const PathSegment, b: []const PathSegment) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| switch (x) {
        .field => |n| if (y != .field or !std.mem.eql(u8, n, y.field)) return false,
        .index => |k| if (y != .index or k != y.index) return false,
    };
    return true;
}

fn dupePath(arena: std.mem.Allocator, path: []const PathSegment) error{OutOfMemory}![]const PathSegment {
    const out = try arena.alloc(PathSegment, path.len);
    for (out, path) |*to, from| to.* = switch (from) {
        .field => |n| .{ .field = try arena.dupe(u8, n) },
        .index => from,
    };
    return out;
}

const testing = std.testing;
const t_ui = @import("test_ui.zig");
const golden = @import("../render/golden.zig");
const Theme = @import("../core/theme.zig").Theme;
const text_input = @import("text_input.zig");
const number = @import("number.zig");

const Text = std.ArrayList(u8);
const Line = struct { id: u64 = 0, name: Text = .empty, qty: f64 = 1 };
const Order = struct {
    customer: struct { name: Text = .empty, email: Text = .empty } = .{},
    lines: std.ArrayList(Line) = .empty,
    starts: i64 = 0,
    ends: i64 = 0,
    gift: bool = false,
    note: ?u32 = null,
};
const F = Form(Order);
const order_rules = [_]F.PathRules{
    F.rule("customer.name", &.{.required}),
    F.rule("customer.email", &.{ .required, .minLen(3), .email }),
    F.rule("lines[].name", &.{.required}),
    F.rule("lines[].qty", &.{.range(1, 99)}),
};

/// Ends before it starts: at `ends`. No lines: about the whole form.
fn orderChecks(v: *const Order, issues: *F.Issues) void {
    if (v.ends < v.starts) issues.fail("ends", .{}, "Ends before it starts.");
    if (v.lines.items.len == 0) issues.fail("", .{}, "Add at least one line.");
    for (v.lines.items, 0..) |a, i| for (v.lines.items[0..i]) |b| {
        if (a.name.items.len > 0 and std.mem.eql(u8, a.name.items, b.name.items)) issues.fail("lines[].name", .{i}, "Named twice.");
    };
    // A rule's issue added as is, its path given.
    if (validate.check(v.customer.name.items, &.{.maxLen(10)})) |found| {
        var issue = found;
        issue.path = &.{ .{ .field = "customer" }, .{ .field = "name" } };
        issues.add(issue);
    }
}

fn put(form: anytype, list: *Text, s: []const u8) !void {
    list.clearRetainingCapacity();
    try list.appendSlice(form.gpa, s);
}

fn addLine(form: *F, id: u64, name: []const u8, qty: f64) !void {
    var l: Line = .{ .id = id, .qty = qty };
    try l.name.appendSlice(form.gpa, name);
    errdefer l.name.deinit(form.gpa);
    try form.values.lines.append(form.gpa, l);
}

fn removeLine(form: *F, k: usize) void {
    var l = form.values.lines.orderedRemove(k);
    l.name.deinit(form.gpa);
}

/// `path` as zod prints it (`lines[1].name`), in `buf`.
fn pathText(buf: []u8, path: []const PathSegment) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    validate.formatPath(path, &w) catch return "(too long)";
    return w.buffered();
}

/// Whether `errs` has `message` at the path printed `at`, from `source`.
fn hasError(errs: []const Error, at: []const u8, message: []const u8, source: Source) bool {
    for (errs) |e| {
        var buf: [64]u8 = undefined;
        if (e.source == source and std.mem.eql(u8, pathText(&buf, e.path), at) and std.mem.eql(u8, e.message, message)) return true;
    }
    return false;
}

fn findNode(f: *const Ui.Frame, role: semantics.Role, label: []const u8) ?semantics.Node {
    for (f.semantics.nodes.items) |n| if (n.role == role and std.mem.eql(u8, n.label, label)) return n;
    return null;
}

fn countNodes(f: *const Ui.Frame, role: semantics.Role, label: []const u8) usize {
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| n += @intFromBool(node.role == role and std.mem.eql(u8, node.label, label));
    return n;
}

fn focusedNode(f: *const Ui.Frame) ?semantics.Node {
    for (f.semantics.nodes.items) |n| if (n.state.focused) return n;
    return null;
}

test "#530: paths are read against the values' type at compile time: a name that isn't a field, [] off a list, an index written in, all refused" {
    const ok = comptime parsePath(Order, "lines[].qty");
    try testing.expect(ok.err == null);
    try testing.expectEqual(3, ok.steps.len);
    try testing.expectEqualStrings("lines", ok.steps[0].field);
    try testing.expect(ok.steps[1] == .each);
    try testing.expectEqual(f64, Target(Order, comptime stepsOf(Order, "lines[].qty")));
    try testing.expectEqual(Text, Target(Order, comptime stepsOf(Order, "customer.email")));
    try testing.expectEqual(0, (comptime parsePath(Order, "")).steps.len);
    const Case = struct { path: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{ .path = "customer.emial", .says = "no field \"emial\" in" },
        .{ .path = "custmer", .says = "no field \"custmer\" in" },
        .{ .path = "lines.qty", .says = "\"lines\" is a list: write lines[]" },
        .{ .path = "gift[]", .says = "\"gift\" isn't a list" },
        .{ .path = "lines[0].qty", .says = "indexes are given at run time" },
        .{ .path = "customer.", .says = "an empty name" },
        .{ .path = "gift.x", .says = "\"gift\" has no fields" },
        .{ .path = "lines[", .says = "indexes are given at run time" },
    };
    inline for (cases) |c| {
        const p = comptime parsePath(Order, c.path);
        testing.expect(p.err != null and std.mem.indexOf(u8, p.err.?, c.says) != null) catch |e| {
            std.debug.print("{s}: {?s}\n", .{ c.path, p.err });
            return e;
        };
    }
}

test "#530: init copies the values; changed compares deeply, so typing and undoing is clean; reset puts back or starts anew" {
    var mine: Order = .{};
    try mine.customer.name.appendSlice(testing.allocator, "Ada");
    defer mine.customer.name.deinit(testing.allocator);
    var form = try F.init(testing.allocator, mine, .{});
    defer form.deinit();
    // A copy: the caller's text is its own.
    try testing.expectEqualStrings("Ada", form.values.customer.name.items);
    try testing.expect(form.values.customer.name.items.ptr != mine.customer.name.items.ptr);
    try testing.expect(!form.changed());
    try put(&form, &form.values.customer.name, "Ada L");
    try testing.expect(form.changed());
    try put(&form, &form.values.customer.name, "Ada");
    try testing.expect(!form.changed());
    // Rows, scalars and optionals too.
    try addLine(&form, 1, "Tea", 2);
    try testing.expect(form.changed());
    removeLine(&form, 0);
    try testing.expect(!form.changed());
    form.values.note = 0;
    try testing.expect(form.changed());
    form.values.note = null;
    form.values.gift = true;
    try testing.expect(form.changed());
    // Back to the start.
    try addLine(&form, 1, "Tea", 2);
    try form.reset(null);
    try testing.expect(!form.changed());
    try testing.expectEqual(0, form.values.lines.items.len);
    try testing.expect(!form.values.gift);
    // A new start: the values given, clean.
    var next: Order = .{ .starts = 5 };
    try next.customer.email.appendSlice(testing.allocator, "ada@example.org");
    defer next.customer.email.deinit(testing.allocator);
    try form.reset(next);
    try testing.expect(!form.changed());
    try testing.expectEqual(5, form.values.starts);
    try testing.expectEqualStrings("ada@example.org", form.values.customer.email.items);
    try testing.expectEqualStrings("ada@example.org", form.start.customer.email.items);
    try testing.expect(form.values.customer.email.items.ptr != form.start.customer.email.items.ptr);
}

test "#530: rules check every value at their path, rows included; every failing rule is kept; checks across fields add theirs; scalars are checked as text" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const rules = order_rules ++ [_]F.PathRules{ F.rule("gift", &.{.required}), F.rule("note", &.{.required}) };
    var form = try F.init(testing.allocator, .{ .starts = 3, .ends = 1 }, .{ .rules = &rules, .checks = &.{orderChecks} });
    defer form.deinit();
    try put(&form, &form.values.customer.name, "Ada Lovelace-King");
    try put(&form, &form.values.customer.email, "a");
    var f = try t.frame(100, 100, 1);
    var errs = try form.errors(&f);
    try testing.expect(hasError(errs, "customer.email", "At least 3 characters.", .rule));
    try testing.expect(hasError(errs, "customer.email", "Enter an email address, like name@example.org.", .rule));
    try testing.expect(hasError(errs, "ends", "Ends before it starts.", .check));
    try testing.expect(hasError(errs, "", "Add at least one line.", .check));
    try testing.expect(hasError(errs, "customer.name", "At most 10 characters.", .check));
    try testing.expect(hasError(errs, "gift", "This is required.", .rule)); // false is ""
    try testing.expect(hasError(errs, "note", "This is required.", .rule)); // null is ""
    try testing.expectEqual(7, errs.len);
    // Rules before checks.
    try testing.expectEqual(Source.rule, errs[0].source);
    try testing.expectEqual(Source.check, errs[errs.len - 1].source);
    try testing.expect(!try form.valid(&f));
    try f.end();

    form.values.ends = 4;
    form.values.gift = true;
    form.values.note = 0;
    try put(&form, &form.values.customer.name, "Ada");
    try put(&form, &form.values.customer.email, "ada@example.org");
    try addLine(&form, 1, "Tea", 0);
    try addLine(&form, 2, "", 2);
    try addLine(&form, 3, "Tea", 2);
    f = try t.frame(100, 100, 1);
    errs = try form.errors(&f);
    try testing.expect(hasError(errs, "lines[0].qty", "Between 1 and 99.", .rule));
    try testing.expect(hasError(errs, "lines[1].name", "This is required.", .rule));
    try testing.expect(hasError(errs, "lines[2].name", "Named twice.", .check));
    try testing.expectEqual(3, errs.len);
    try f.end();
    form.values.lines.items[0].qty = 1;
    try put(&form, &form.values.lines.items[1].name, "Milk");
    try put(&form, &form.values.lines.items[2].name, "Cake");
    f = try t.frame(100, 100, 1);
    try testing.expect(try form.valid(&f));
    try f.end();
}

test "#530: external errors show first and are cleared when their path's value changes; one at a path that leads nowhere stays until set again" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try F.init(testing.allocator, .{}, .{ .rules = &order_rules, .checks = &.{orderChecks} });
    defer form.deinit();
    try put(&form, &form.values.customer.name, "Ada");
    try put(&form, &form.values.customer.email, "ada@example.org");
    try addLine(&form, 1, "Tea", 2);
    const email: []const PathSegment = &.{ .{ .field = "customer" }, .{ .field = "email" } };
    const row: []const PathSegment = &.{ .{ .field = "lines" }, .{ .index = 0 } };
    var message = "Already registered.".*; // copied: the caller's may go
    try form.setErrors(&.{
        .{ .path = email, .message = &message },
        .{ .path = row, .message = "Out of stock." },
        .{ .path = &.{.{ .field = "coupon" }}, .message = "Coupon expired." },
        .{ .message = "Try again later." },
    });
    message[0] = 'X';
    var f = try t.frame(100, 100, 1);
    var errs = try form.errors(&f);
    try testing.expect(hasError(errs, "customer.email", "Already registered.", .external));
    try testing.expect(hasError(errs, "lines[0]", "Out of stock.", .external));
    try testing.expect(hasError(errs, "coupon", "Coupon expired.", .external));
    try testing.expect(hasError(errs, "", "Try again later.", .external));
    try testing.expectEqual(4, errs.len);
    try testing.expectEqualStrings("Already registered.", (try form.errorFor(&f, "customer.email", .{})).?);
    try f.end();
    // The same value typed again: still there. Another: gone, and the
    // rules speak again. A row's error goes when anything in it changes.
    try put(&form, &form.values.customer.email, "ada@example.org");
    f = try t.frame(100, 100, 1);
    try testing.expectEqual(4, (try form.errors(&f)).len);
    try f.end();
    try put(&form, &form.values.customer.email, "ad");
    form.values.lines.items[0].qty = 3;
    f = try t.frame(100, 100, 1);
    errs = try form.errors(&f);
    try testing.expect(!hasError(errs, "customer.email", "Already registered.", .external));
    try testing.expect(!hasError(errs, "lines[0]", "Out of stock.", .external));
    try testing.expectEqualStrings("At least 3 characters.", (try form.errorFor(&f, "customer.email", .{})).?);
    try testing.expect(hasError(errs, "coupon", "Coupon expired.", .external));
    // About the whole form: its value is all of them, which changed.
    try testing.expect(!hasError(errs, "", "Try again later.", .external));
    try f.end();
    // Set again: replaced. Reset: none.
    try form.setErrors(&.{.{ .path = email, .message = "Taken." }});
    f = try t.frame(100, 100, 1);
    errs = try form.errors(&f);
    try testing.expect(!hasError(errs, "coupon", "Coupon expired.", .external));
    try testing.expect(hasError(errs, "customer.email", "Taken.", .external));
    try f.end();
    try form.reset(null);
    f = try t.frame(100, 100, 1);
    for (try form.errors(&f)) |e| try testing.expect(e.source != .external);
    try f.end();
}

/// A form of one number, for a control's own check.
const Count = struct { qty: f64 = 3 };
const C = Form(Count);

fn countCheck(v: *const Count, issues: *C.Issues) void {
    if (v.qty == 7) issues.fail("qty", .{}, "Not seven.");
}

test "#530: a field shows its path's first error by source: external, then rules, then checks, then the control's own" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    const rules = [_]C.PathRules{C.rule("qty", &.{.range(1, 10)})};
    var form = try C.init(testing.allocator, .{}, .{ .rules = &rules, .checks = &.{countCheck}, .show = .submit });
    defer form.deinit();
    form.submitted = true; // every error shows
    var shown: ?[]const u8 = null;
    var field_rect: Rect = undefined;
    const S = struct {
        fn frame(tu: *t_ui.TestUi, fm: *C, out: *?[]const u8, r: *Rect) !std.ArrayList(Error) {
            var f = try tu.frame(300, 200, 1);
            const fld = try fm.field(&f, "qty", .{}, .{ .x = 0, .y = 0, .w = 200, .h = 80 }, "Count", .{});
            _ = try number.numberField(&f, @src(), fld.control, fld.value, .{});
            try fm.endField(&f, fld);
            r.* = fld.control;
            out.* = null;
            for (f.semantics.nodes.items) |n| if (n.role == .alert) {
                out.* = try testing.allocator.dupe(u8, n.label);
            };
            var errs: std.ArrayList(Error) = .empty;
            try errs.appendSlice(testing.allocator, try fm.errors(&f));
            try f.end();
            return errs;
        }
    };
    defer if (shown) |s| testing.allocator.free(s);
    form.values.qty = 7; // the check fails too; the external one shows
    try form.setErrors(&.{.{ .path = &.{.{ .field = "qty" }}, .message = "Out of stock." }});
    var errs = try S.frame(&t, &form, &shown, &field_rect);
    try testing.expectEqualStrings("Out of stock.", shown.?);
    try testing.expectEqual(Source.external, errs.items[0].source);
    try testing.expect(hasError(errs.items, "qty", "Not seven.", .check));
    errs.deinit(testing.allocator);
    testing.allocator.free(shown.?);
    // Changed: the external one is gone, the rule speaks first.
    form.values.qty = 50;
    errs = try S.frame(&t, &form, &shown, &field_rect);
    try testing.expectEqualStrings("Between 1 and 10.", shown.?);
    errs.deinit(testing.allocator);
    testing.allocator.free(shown.?);
    form.values.qty = 7;
    errs = try S.frame(&t, &form, &shown, &field_rect);
    try testing.expectEqualStrings("Not seven.", shown.?);
    errs.deinit(testing.allocator);
    testing.allocator.free(shown.?);
    // The control's own: text that isn't a number, nothing else wrong.
    form.values.qty = 5;
    errs = try S.frame(&t, &form, &shown, &field_rect);
    errs.deinit(testing.allocator);
    if (shown) |s| testing.allocator.free(s);
    t_ui.click(&t.ui, field_rect.x + field_rect.w / 2, field_rect.y + field_rect.h / 2);
    t_ui.typeText(&t.ui, "x");
    errs = try S.frame(&t, &form, &shown, &field_rect);
    errs.deinit(testing.allocator);
    if (shown) |s| testing.allocator.free(s);
    errs = try S.frame(&t, &form, &shown, &field_rect);
    defer errs.deinit(testing.allocator);
    try testing.expect(hasError(errs.items, "qty", control_message, .control));
    try testing.expectEqual(1, errs.items.len);
}

/// Name and Email over the rows' names, Send at the bottom.
const Scene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    form: F = undefined,
    email_built: bool = true,
    /// Submits this frame, after the fields, and what they gave.
    submits: usize = 0,
    results: [2]bool = .{ false, false },
    /// Row index removed after its fields, this frame.
    remove_after: ?usize = null,
    row_states: [4]FieldState = @splat(.{}),
    email_state: FieldState = .{},
    summary: bool = false,

    fn init(s: *Scene, opts: F.Options) !void {
        s.* = .{};
        try s.t.init();
        s.form = try F.init(testing.allocator, .{}, opts);
    }

    fn deinit(s: *Scene) void {
        s.form.deinit();
        s.t.deinit();
    }

    fn frame(s: *Scene) !void {
        s.f = try s.t.frame(400, 600, 1);
        const f = &s.f;
        const form = &s.form;
        if (s.summary) try formErrors(f, @src(), .{ .x = 0, .y = 400, .w = 400, .h = 200 }, form, .{});
        const a = try form.field(f, "customer.name", .{}, .{ .x = 10, .y = 10, .w = 300, .h = 70 }, "Name", .{});
        _ = try text_input.textInput(f, @src(), a.control, form.gpa, a.value, .{});
        try form.endField(f, a);
        const b = try form.field(f, "customer.email", .{}, .{ .x = 10, .y = 80, .w = 300, .h = 70 }, "Email", .{});
        if (s.email_built) _ = try text_input.textInput(f, @src(), b.control, form.gpa, b.value, .{});
        try form.endField(f, b);
        s.email_state = b.field.state;
        var k: usize = 0;
        while (k < form.values.lines.items.len) : (k +%= 1) {
            const ln = &form.values.lines.items[k];
            const r = try form.field(f, "lines[].name", .{k}, .{ .x = 10, .y = 150 + @as(f32, @floatFromInt(k)) * 70, .w = 300, .h = 70 }, "Item", .{ .key = ln.id });
            _ = try text_input.textInput(f, @src(), r.control, form.gpa, r.value, .{ .key = ln.id });
            try form.endField(f, r);
            s.row_states[k] = r.field.state;
            if (s.remove_after == k) {
                removeLine(form, k);
                s.remove_after = null;
                k -%= 1;
            }
        }
        for (0..s.submits) |j| s.results[j] = try form.submit(f);
        s.submits = 0;
        try f.end();
    }

    fn click(s: *Scene, r: Rect) void {
        t_ui.click(&s.t.ui, r.x + r.w / 2, r.y + r.h / 2);
    }
};

test "#530: show policies: blur waits for the field to be left, input for an edit, submit for a submit; a submit shows them all" {
    inline for (.{ Show.blur, Show.input, Show.submit }) |policy| {
        var s: Scene = undefined;
        try s.init(.{ .rules = &order_rules, .show = policy });
        defer s.deinit();
        try put(&s.form, &s.form.values.customer.name, "Ada");
        try s.frame();
        try s.frame();
        try testing.expect(findNode(&s.f, .alert, "This is required.") == null);
        s.click(findNode(&s.f, .text_input, "Email").?.bounds);
        t_ui.typeText(&s.t.ui, "a");
        try s.frame();
        try s.frame();
        const typed = findNode(&s.f, .alert, "At least 3 characters.") != null;
        try testing.expectEqual(policy == .input, typed);
        try testing.expectEqual(policy == .input, s.form.shows(s.email_state));
        t_ui.key(&s.t.ui, .tab);
        try s.frame();
        try s.frame();
        const left = findNode(&s.f, .alert, "At least 3 characters.") != null;
        try testing.expectEqual(policy != .submit, left);
        try testing.expect(findNode(&s.f, .text_input, "Email").?.state.invalid == (policy != .submit));
        s.submits = 1;
        try s.frame();
        try s.frame();
        try testing.expect(findNode(&s.f, .alert, "At least 3 characters.") != null);
        try testing.expect(s.form.shows(.{}));
        // Reset: not submitted, not touched.
        try s.form.reset(null);
        try s.frame();
        try s.frame();
        try testing.expect(findNode(&s.f, .alert, "This is required.") == null);
        try testing.expectEqual(FieldState{}, s.email_state);
    }
}

test "#530: a required rule marks the field required; a form's fields always keep the message's line, so an error coming moves nothing" {
    var s: Scene = undefined;
    try s.init(.{ .rules = &order_rules });
    defer s.deinit();
    try s.frame();
    try testing.expect(findNode(&s.f, .text_input, "Email").?.state.required);
    const control = findNode(&s.f, .text_input, "Email").?.bounds;
    try put(&s.form, &s.form.values.customer.email, "ada@example.org");
    try put(&s.form, &s.form.values.customer.name, "Ada");
    try s.frame();
    try testing.expectEqual(control, findNode(&s.f, .text_input, "Email").?.bounds);
    // Content: the same height with and without an error.
    var f = try s.t.frame(400, 300, 1);
    const ctl = try common.fixedContent(&f, 100, common.controlHeight(&f));
    const c = try F.fieldContent(&f, "Email", ctl, .{});
    const with = try field_mod.content(&f, "Email", ctl, .{ .@"error" = "x" });
    try testing.expectEqual(with.height(with.ctx, 200), c.height(c.ctx, 200));
    try f.end();
}

test "#530: touched is kept by the row's key: removing a row above leaves it with its row, not the next" {
    var s: Scene = undefined;
    try s.init(.{ .rules = &order_rules });
    defer s.deinit();
    try addLine(&s.form, 10, "", 1);
    try addLine(&s.form, 20, "", 1);
    try addLine(&s.form, 30, "", 1);
    try s.frame();
    try s.frame();
    // Into row 20 and out again: touched, its error shows.
    s.click(findAt(&s.f, 1).bounds);
    try s.frame();
    t_ui.key(&s.t.ui, .tab);
    try s.frame();
    try s.frame();
    try testing.expect(s.row_states[1].touched);
    try testing.expect(!s.row_states[2].touched);
    // Row 10 removed: row 20 is first, still touched; 30 isn't.
    removeLine(&s.form, 0);
    try s.frame();
    try testing.expect(s.row_states[0].touched);
    try testing.expect(!s.row_states[1].touched);
    try testing.expect(findNode(&s.f, .alert, "This is required.") != null);
}

/// The text field of row `k` (by its place: rows are 70 apart).
fn findAt(f: *const Ui.Frame, k: usize) semantics.Node {
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| if (node.role == .text_input and std.mem.eql(u8, node.label, "Item")) {
        if (n == k) return node;
        n += 1;
    };
    unreachable; // the tests build that many rows
}

test "#530: submit shows every error and focuses the first field built with one; true once valid, then submitting until finish, two in a frame give one true" {
    var s: Scene = undefined;
    try s.init(.{ .rules = &order_rules });
    defer s.deinit();
    try put(&s.form, &s.form.values.customer.name, "Ada");
    try addLine(&s.form, 1, "Tea", 1);
    try addLine(&s.form, 2, "", 1);
    try s.frame();
    s.submits = 2;
    try s.frame();
    try testing.expectEqual([2]bool{ false, false }, s.results);
    try testing.expect(!s.form.submitting and s.form.submitted);
    try s.frame();
    try testing.expectEqualStrings("Email", focusedNode(&s.f).?.label);
    try testing.expect(findNode(&s.f, .alert, "This is required.") != null);
    // Email fixed: the first now is row 2's name, though built last.
    try put(&s.form, &s.form.values.customer.email, "ada@example.org");
    s.submits = 1;
    try s.frame();
    try s.frame();
    try testing.expect(!s.results[0]);
    try testing.expect(std.meta.eql(findAt(&s.f, 1).bounds, focusedNode(&s.f).?.bounds));
    // All fixed: two submits in one frame, the first goes.
    try put(&s.form, &s.form.values.lines.items[1].name, "Milk");
    s.submits = 2;
    try s.frame();
    try testing.expectEqual([2]bool{ true, false }, s.results);
    try testing.expect(s.form.submitting);
    s.submits = 1;
    try s.frame();
    try testing.expect(!s.results[0]);
    s.form.finish();
    s.submits = 1;
    try s.frame();
    try testing.expect(s.results[0]);
}

test "#530: a field not built still counts against valid and submit, and moves focus nowhere" {
    var s: Scene = undefined;
    try s.init(.{ .rules = &order_rules });
    defer s.deinit();
    try put(&s.form, &s.form.values.customer.name, "Ada");
    s.email_built = false;
    try s.frame();
    s.submits = 1;
    try s.frame();
    try testing.expect(!s.results[0]);
    try s.frame();
    try testing.expect(focusedNode(&s.f) == null);
    var f = try s.t.frame(100, 100, 1);
    try testing.expect(!try s.form.valid(&f));
    try testing.expect(hasError(try s.form.errors(&f), "customer.email", "This is required.", .rule));
    try f.end();
}

test "#530: a row removed in the frame its error shows takes its error with it; the row after keeps its own" {
    var s: Scene = undefined;
    try s.init(.{ .rules = &order_rules });
    defer s.deinit();
    try put(&s.form, &s.form.values.customer.name, "Ada");
    try put(&s.form, &s.form.values.customer.email, "ada@example.org");
    try addLine(&s.form, 1, "", 1);
    try addLine(&s.form, 2, "Tea", 1);
    s.form.submitted = true;
    try s.form.setErrors(&.{.{ .path = &.{ .{ .field = "lines" }, .{ .index = 0 }, .{ .field = "name" } }, .message = "Server says no." }});
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "Server says no.") != null);
    // Row 1 removed after its fields, row 2 built at index 0 the same
    // frame: it shows nothing of row 1's (the frame drew row 1's own
    // before it went), the submit after it sees nothing left over.
    s.remove_after = 0;
    s.submits = 1;
    try s.frame();
    try testing.expect(s.results[0]);
    try testing.expectEqual(1, countNodes(&s.f, .alert, "Server says no."));
    try testing.expectEqual(0, countNodes(&s.f, .alert, "This is required.")); // the server spoke first
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "Server says no.") == null);
    try testing.expect(findNode(&s.f, .alert, "This is required.") == null);
    var f = try s.t.frame(100, 100, 1);
    try testing.expectEqual(0, (try s.form.errors(&f)).len);
    try f.end();
}

test "#521: a server's answer is about the values sent: one at a value edited since is dropped, one at a value kept stays" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try F.init(testing.allocator, .{}, .{ .rules = &order_rules, .checks = &.{orderChecks} });
    defer form.deinit();
    try put(&form, &form.values.customer.name, "Ada");
    try put(&form, &form.values.customer.email, "taken@example.org");
    try addLine(&form, 1, "Tea", 2);
    const email: []const PathSegment = &.{ .{ .field = "customer" }, .{ .field = "email" } };
    var f = try t.frame(100, 100, 1);
    try testing.expect(try form.submit(&f));
    try f.end();
    // Edited while the answer was on its way: the answer is about the
    // old address, and goes.
    try put(&form, &form.values.customer.email, "new@example.org");
    try form.setErrors(&.{.{ .path = email, .message = "Taken." }});
    form.finish();
    f = try t.frame(100, 100, 1);
    try testing.expectEqual(0, (try form.errors(&f)).len);
    try testing.expect(try form.submit(&f));
    try f.end();
    // Not edited: it stays, and stops the next submit.
    try form.setErrors(&.{.{ .path = email, .message = "Taken." }});
    form.finish();
    f = try t.frame(100, 100, 1);
    try testing.expect(hasError(try form.errors(&f), "customer.email", "Taken.", .external));
    try testing.expect(!try form.submit(&f));
    try f.end();
}

test "#521: a row removed after its number field said its text was invalid takes that with it; the row shifted into its place, same value and all, isn't blamed" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try F.init(testing.allocator, .{}, .{ .rules = &order_rules });
    defer form.deinit();
    try put(&form, &form.values.customer.name, "Ada");
    try put(&form, &form.values.customer.email, "ada@example.org");
    try addLine(&form, 1, "Tea", 2);
    // The same qty: only the row tells them apart.
    try addLine(&form, 2, "Milk", 2);
    const S = struct {
        /// Builds every row's qty; removes row `remove` after its field
        /// (once), then submits when `submit`.
        fn frame(tu: *t_ui.TestUi, fm: *F, remove: ?usize, submit: bool, first: *Rect) !bool {
            var f = try tu.frame(400, 400, 1);
            var k: usize = 0;
            var rm = remove;
            while (k < fm.values.lines.items.len) : (k +%= 1) {
                const ln = &fm.values.lines.items[k];
                const r = try fm.field(&f, "lines[].qty", .{k}, .{ .x = 10, .y = 10 + @as(f32, @floatFromInt(k)) * 80, .w = 300, .h = 70 }, "Qty", .{ .key = ln.id });
                _ = try number.numberField(&f, @src(), r.control, r.value, .{ .key = ln.id });
                try fm.endField(&f, r);
                if (k == 0) first.* = r.control;
                if (rm == k) {
                    removeLine(fm, k);
                    rm = null;
                    k -%= 1;
                }
            }
            const ok = if (submit) try fm.submit(&f) else false;
            try f.end();
            return ok;
        }
    };
    var first: Rect = undefined;
    _ = try S.frame(&t, &form, null, false, &first);
    t_ui.click(&t.ui, first.x + first.w / 2, first.y + first.h / 2);
    t_ui.typeText(&t.ui, "x");
    _ = try S.frame(&t, &form, null, false, &first);
    // Its text holds the submit back (a frame with no fields would
    // drop the field's state: each frame builds them).
    try testing.expect(!try S.frame(&t, &form, null, true, &first));
    // Row 0 goes after its field; Milk takes index 0, its text fine.
    try testing.expect(try S.frame(&t, &form, 0, true, &first));
    try testing.expectEqual(1, form.values.lines.items.len);
    try testing.expectEqualStrings("Milk", form.values.lines.items[0].name.items);
}

test "#521: identical rows told apart only by keys from outside them: the first removed after its field took its invalid text with it" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try F.init(testing.allocator, .{}, .{ .rules = &order_rules });
    defer form.deinit();
    try put(&form, &form.values.customer.name, "Ada");
    try put(&form, &form.values.customer.email, "ada@example.org");
    // The same in every way; the keys live beside the rows.
    try addLine(&form, 1, "Tea", 2);
    try addLine(&form, 1, "Tea", 2);
    var keys: std.ArrayList(u64) = .empty;
    defer keys.deinit(testing.allocator);
    try keys.appendSlice(testing.allocator, &.{ 10, 20 });
    const S = struct {
        fn frame(tu: *t_ui.TestUi, fm: *F, ks: *std.ArrayList(u64), remove: ?usize, submit: bool, first: *Rect) !bool {
            var f = try tu.frame(400, 400, 1);
            var k: usize = 0;
            var rm = remove;
            while (k < fm.values.lines.items.len) : (k +%= 1) {
                const key = ks.items[k];
                const r = try fm.field(&f, "lines[].qty", .{k}, .{ .x = 10, .y = 10 + @as(f32, @floatFromInt(k)) * 80, .w = 300, .h = 70 }, "Qty", .{ .key = key });
                _ = try number.numberField(&f, @src(), r.control, r.value, .{ .key = key });
                try fm.endField(&f, r);
                if (k == 0) first.* = r.control;
                if (rm == k) {
                    removeLine(fm, k);
                    _ = ks.orderedRemove(k);
                    rm = null;
                    k -%= 1;
                }
            }
            const ok = if (submit) try fm.submit(&f) else false;
            try f.end();
            return ok;
        }
    };
    var first: Rect = undefined;
    _ = try S.frame(&t, &form, &keys, null, false, &first);
    t_ui.click(&t.ui, first.x + first.w / 2, first.y + first.h / 2);
    t_ui.typeText(&t.ui, "x");
    _ = try S.frame(&t, &form, &keys, null, false, &first);
    try testing.expect(!try S.frame(&t, &form, &keys, null, true, &first));
    // The first row goes after its field; the second, key 20, takes
    // index 0 with the same value and row, its text fine.
    try testing.expect(try S.frame(&t, &form, &keys, 0, true, &first));
    try testing.expectEqual(1, form.values.lines.items.len);
}

test "#521: reset clears a bound control's own edits: a number field's invalid text goes with the values" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try C.init(testing.allocator, .{}, .{});
    defer form.deinit();
    const S = struct {
        fn frame(tu: *t_ui.TestUi, fm: *C, r: *Rect) !usize {
            var f = try tu.frame(300, 200, 1);
            const fld = try fm.field(&f, "qty", .{}, .{ .x = 0, .y = 0, .w = 200, .h = 80 }, "Count", .{});
            _ = try number.numberField(&f, @src(), fld.control, fld.value, .{});
            try fm.endField(&f, fld);
            r.* = fld.control;
            const n = (try fm.errors(&f)).len;
            try f.end();
            return n;
        }
    };
    var r: Rect = undefined;
    _ = try S.frame(&t, &form, &r);
    t_ui.click(&t.ui, r.x + r.w / 2, r.y + r.h / 2);
    t_ui.typeText(&t.ui, "x");
    _ = try S.frame(&t, &form, &r);
    try testing.expectEqual(1, try S.frame(&t, &form, &r));
    try form.reset(null);
    _ = try S.frame(&t, &form, &r);
    try testing.expectEqual(0, try S.frame(&t, &form, &r));
}

test "#530: the summary is an alert listing each path's first error, the whole form's and unbuilt fields' first, then fields as built; each link focuses its field" {
    var s: Scene = undefined;
    try s.init(.{ .rules = &order_rules, .checks = &.{orderChecks} });
    defer s.deinit();
    s.summary = true;
    s.email_built = false;
    try put(&s.form, &s.form.values.customer.email, "a");
    try s.frame();
    // Before a submit: nothing (only external errors list).
    try testing.expect(findNode(&s.f, .alert, "3 problems to fix") == null);
    try s.form.setErrors(&.{.{ .message = "Try again later." }});
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "1 problem to fix") != null);
    try s.form.setErrors(&.{});
    s.email_built = true;
    s.submits = 1;
    try s.frame();
    try s.frame();
    const alert = findNode(&s.f, .alert, "3 problems to fix").?;
    var links: [3][]const u8 = undefined;
    var n: usize = 0;
    for (s.f.semantics.nodes.items) |node| if (node.role == .link or (node.role == .label and node.parent != null and s.f.semantics.nodes.items[node.parent.?].id == alert.id)) {
        links[n] = node.label;
        n += 1;
    };
    try testing.expectEqual(3, n);
    try testing.expectEqualStrings("Add at least one line.", links[0]);
    try testing.expectEqualStrings("Name: This is required.", links[1]);
    try testing.expectEqualStrings("Email: At least 3 characters.", links[2]);
    // Activating a link focuses its field.
    s.click(findNode(&s.f, .link, "Email: At least 3 characters.").?.bounds);
    try s.frame();
    try s.frame();
    try testing.expectEqualStrings("Email", focusedNode(&s.f).?.label);
}

test "the summary names a row's field by its label and the row's number" {
    const gpa = testing.allocator;
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try F.init(gpa, .{}, .{ .rules = &order_rules });
    defer form.deinit();
    try addLine(&form, 1, "", 1);
    try addLine(&form, 2, "", 1);
    for (0..2) |frame| {
        var f = try t.frame(300, 400, 1);
        for (0..2) |k| {
            const a = try form.field(&f, "lines[].name", .{k}, .{ .x = 0, .y = @as(f32, @floatFromInt(k)) * 70, .w = 200, .h = 70 }, "Item", .{ .key = k });
            _ = try text_input.textInput(&f, @src(), a.control, form.gpa, a.value, .{ .key = k });
            try form.endField(&f, a);
        }
        try formErrors(&f, @src(), .{ .x = 0, .y = 160, .w = 300, .h = 200 }, &form, .{});
        // The second frame shows what the first's submit found.
        if (frame == 0) _ = try form.submit(&f) else {
            try testing.expect(findNode(&f, .link, "Item 1: This is required.") != null);
            try testing.expect(findNode(&f, .link, "Item 2: This is required.") != null);
        }
        try f.end();
    }
    try testing.expect(form.submitted);
}

test "#530: out of memory anywhere in a form's life comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var start: Order = .{ .starts = 1 }; // a check fails
            defer start.customer.name.deinit(gpa);
            try start.customer.name.appendSlice(gpa, "Ada");
            var form = try F.init(gpa, start, .{ .rules = &order_rules, .checks = &.{orderChecks} });
            defer form.deinit();
            try addLine(&form, 1, "", 1);
            try form.setErrors(&.{.{ .path = &.{.{ .field = "ends" }}, .message = "No." }});
            for (0..2) |_| {
                var f = try ui.begin(300, 400, 1);
                const a = try form.field(&f, "customer.email", .{}, .{ .x = 0, .y = 0, .w = 200, .h = 70 }, "Email", .{});
                _ = try text_input.textInput(&f, @src(), a.control, form.gpa, a.value, .{});
                try form.endField(&f, a);
                const b = try form.field(&f, "lines[].name", .{0}, .{ .x = 0, .y = 80, .w = 200, .h = 70 }, "Item", .{ .key = 1 });
                _ = try text_input.textInput(&f, @src(), b.control, form.gpa, b.value, .{ .key = 1 });
                try form.endField(&f, b);
                try formErrors(&f, @src(), .{ .x = 0, .y = 160, .w = 300, .h = 200 }, &form, .{});
                _ = try form.errorFor(&f, "lines[].name", .{0});
                _ = try form.submit(&f);
                try f.end();
            }
            try form.reset(start);
            try form.reset(null);
        }
    }.run, .{});
}

test "golden: a form's error summary, dark, light and high contrast" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try F.init(testing.allocator, .{}, .{ .rules = &order_rules, .checks = &.{orderChecks} });
    defer form.deinit();
    try put(&form, &form.values.customer.email, "a");
    const themes = [_]Theme{ Theme.dark, Theme.light, Theme.dark.highContrast() };
    inline for (.{ "form_errors_dark", "form_errors_light", "form_errors_high_contrast" }, 0..) |gname, k| {
        t.ui.theme = themes[k];
        for (0..2) |_| {
            var f = try t.frame(320, 280, 1);
            // As tall as its lines (none before the submit).
            const c = try formErrorsContent(&f, &form);
            const h = c.height(c.ctx, 300);
            try testing.expect((h > 0) == form.submitted);
            try formErrors(&f, @src(), .{ .x = 10, .y = 10, .w = 300, .h = h }, &form, .{});
            const a = try form.field(&f, "customer.name", .{}, .{ .x = 10, .y = 136, .w = 300, .h = 70 }, "Name", .{});
            _ = try text_input.textInput(&f, @src(), a.control, form.gpa, a.value, .{});
            try form.endField(&f, a);
            const b = try form.field(&f, "customer.email", .{}, .{ .x = 10, .y = 206, .w = 300, .h = 70 }, "Email", .{});
            _ = try text_input.textInput(&f, @src(), b.control, form.gpa, b.value, .{});
            try form.endField(&f, b);
            _ = try form.submit(&f);
            if (findNode(&f, .alert, "3 problems to fix") != null) {
                const bm = try t.render(&f);
                defer testing.allocator.free(bm.pixels);
                try golden.expectMatches(bm, gname);
            } else try f.end();
        }
        try form.reset(null);
        try put(&form, &form.values.customer.email, "a");
    }
}

const Plan = enum { free, paid };
const Wiz = struct {
    email: Text = .empty,
    plan: Plan = .free,
    lines: std.ArrayList(Line) = .empty,
    card: Text = .empty,
};
const W = Form(Wiz);

fn paid(v: *const Wiz) bool {
    return v.plan == .paid;
}

/// Account, plan (with its rows), billing (only when paid), review.
const wiz_steps = [_]W.Step{
    W.step("account", "Account", &.{"email"}, null),
    W.step("plan", "Plan", &.{ "plan", "lines[].qty" }, null),
    W.step("billing", "Billing", &.{"card"}, paid),
    W.step("review", "Review", &.{}, null),
};
const wiz_rules = [_]W.PathRules{
    W.rule("email", &.{ .required, .email }),
    W.rule("lines[].qty", &.{.range(1, 99)}),
    W.rule("card", &.{.required}),
};

/// No rows: about the whole form, on no step.
fn wizChecks(v: *const Wiz, issues: *W.Issues) void {
    if (v.lines.items.len == 0) issues.fail("", .{}, "Add a line.");
}

const Nav = union(enum) { next, back, go: []const u8, submit };

/// The current step's fields, then what `navs` asks, in order.
const WizScene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    form: W = undefined,
    navs: []const Nav = &.{},
    results: [3]bool = @splat(false),
    /// Enter means Next, asked after the widgets: what it gave.
    enter: bool = false,
    entered: bool = false,
    /// A button and a text area after the fields.
    extras: bool = false,
    area: Text = .empty,
    /// An async check answered ok before the fields are built.
    answer_id: ?u32 = null,

    fn init(s: *WizScene, opts: W.Options) !void {
        s.* = .{};
        try s.t.init();
        s.form = try W.init(testing.allocator, .{}, opts);
        try s.form.values.lines.append(s.form.gpa, .{ .id = 1, .qty = 0 });
    }

    fn deinit(s: *WizScene) void {
        s.area.deinit(testing.allocator);
        s.form.deinit();
        s.t.deinit();
    }

    fn frame(s: *WizScene) !void {
        s.f = try s.t.frame(400, 400, 1);
        const f = &s.f;
        const form = &s.form;
        if (s.answer_id) |id| _ = try form.answer(f, id, .ok);
        s.answer_id = null;
        switch (form.currentStep()) {
            0 => {
                const a = try form.field(f, "email", .{}, .{ .x = 10, .y = 10, .w = 300, .h = 70 }, "Email", .{});
                _ = try text_input.textInput(f, @src(), a.control, form.gpa, a.value, .{});
                try form.endField(f, a);
            },
            1 => for (form.values.lines.items, 0..) |ln, k| {
                const r = try form.field(f, "lines[].qty", .{k}, .{ .x = 10, .y = 10 + @as(f32, @floatFromInt(k)) * 70, .w = 300, .h = 70 }, "Qty", .{ .key = ln.id });
                _ = try number.numberField(f, @src(), r.control, r.value, .{ .key = ln.id });
                try form.endField(f, r);
            },
            2 => {
                const a = try form.field(f, "card", .{}, .{ .x = 10, .y = 10, .w = 300, .h = 70 }, "Card", .{});
                _ = try text_input.textInput(f, @src(), a.control, form.gpa, a.value, .{});
                try form.endField(f, a);
            },
            else => {},
        }
        if (s.extras) {
            _ = try @import("button.zig").button(f, @src(), .{ .x = 10, .y = 300, .w = 80, .h = 30 }, "Help", .{});
            _ = try @import("text_area.zig").textArea(f, @src(), .{ .x = 100, .y = 300, .w = 200, .h = 60 }, testing.allocator, &s.area, .{});
        }
        for (s.navs, 0..) |n, k| s.results[k] = switch (n) {
            .next => try form.next(f),
            .back => form.back(f),
            .go => |id| form.go(f, id),
            .submit => try form.submit(f),
        };
        s.navs = &.{};
        if (s.enter) s.entered = try form.nextOnEnter(f);
        s.enter = false;
        try f.end();
    }

    fn click(s: *WizScene, r: Rect) void {
        t_ui.click(&s.t.ui, r.x + r.w / 2, r.y + r.h / 2);
    }

    fn nav(s: *WizScene, navs: []const Nav) !void {
        s.navs = navs;
        try s.frame();
    }
};

const wiz_opts: W.Options = .{ .rules = &wiz_rules, .steps = &wiz_steps };

test "#531: a step's paths are read at compile time; Next is stopped only by the current step's errors, which then show and the first gets focus" {
    var s: WizScene = undefined;
    try s.init(wiz_opts);
    defer s.deinit();
    try testing.expectEqual(3, wiz_steps[1].paths[1].len); // lines, [], qty
    try s.frame();
    // Account: no email. Refused; plan's row (qty 0) and billing don't
    // count. Its error shows and Email gets focus.
    try s.nav(&.{.next});
    try testing.expect(!s.results[0]);
    try testing.expectEqual(0, s.form.currentStep());
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "This is required.") != null);
    try testing.expectEqualStrings("Email", focusedNode(&s.f).?.label);
    // Fixed: on to Plan, Account done.
    try put(&s.form, &s.form.values.email, "ada@example.org");
    try s.nav(&.{.next});
    try testing.expect(s.results[0]);
    try testing.expectEqual(1, s.form.currentStep());
    // Plan's row was never shown an error: nothing until a Next there.
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "Between 1 and 99.") == null);
    try s.nav(&.{.next});
    try testing.expect(!s.results[0]);
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "Between 1 and 99.") != null);
    try testing.expectEqualStrings("Qty", focusedControl(&s.f).?.label);
    // Fixed: billing is hidden (free), so on to Review.
    s.form.values.lines.items[0].qty = 2;
    try s.nav(&.{.next});
    try testing.expect(s.results[0]);
    try testing.expectEqual(3, s.form.currentStep());
    // The last: Next checks it and stays.
    try s.nav(&.{.next});
    try testing.expect(s.results[0]);
    try testing.expectEqual(3, s.form.currentStep());
}

test "#531: Next runs the checks fresh: a value changed after they ran this frame is what it sees" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .checks = &.{struct {
        fn c(v: *const Wiz, issues: *W.Issues) void {
            if (std.mem.eql(u8, v.email.items, "taken@example.org")) issues.fail("email", .{}, "Taken.");
        }
    }.c} });
    defer s.deinit();
    try put(&s.form, &s.form.values.email, "ada@example.org");
    var f = try s.t.frame(100, 100, 1);
    try testing.expectEqual(null, try s.form.errorFor(&f, "email", .{})); // checks ran
    try put(&s.form, &s.form.values.email, "taken@example.org");
    try testing.expect(!try s.form.next(&f));
    try f.end();
    // And the other way: taken when they ran, free when Next asks.
    f = try s.t.frame(100, 100, 1);
    try testing.expectEqualStrings("Taken.", (try s.form.errorFor(&f, "email", .{})).?);
    try put(&s.form, &s.form.values.email, "ada@example.org");
    try testing.expect(try s.form.next(&f));
    try f.end();
}

test "#531: back and go never check; go to a hidden or unknown step, back on the first, do nothing; reset goes back to the first" {
    var s: WizScene = undefined;
    try s.init(wiz_opts);
    defer s.deinit();
    try s.frame();
    // Account has errors: go jumps over them, showing none.
    try s.nav(&.{.{ .go = "review" }});
    try testing.expect(s.results[0]);
    try testing.expectEqual(3, s.form.currentStep());
    try s.nav(&.{.back});
    try testing.expect(s.results[0]);
    try testing.expectEqual(1, s.form.currentStep()); // billing is hidden
    try s.nav(&.{.back});
    try testing.expect(s.results[0]);
    try s.frame();
    try testing.expectEqual(0, s.form.currentStep());
    try testing.expect(findNode(&s.f, .alert, "This is required.") == null);
    try testing.expect(!s.form.submitted);
    try s.nav(&.{.back});
    try testing.expect(!s.results[0]);
    try s.nav(&.{.{ .go = "billing" }});
    try testing.expect(!s.results[0]);
    try s.nav(&.{.{ .go = "nowhere" }});
    try testing.expect(!s.results[0]);
    try testing.expectEqual(0, s.form.currentStep());
    // Reset: the first visible step, nothing left or refused.
    try put(&s.form, &s.form.values.email, "ada@example.org");
    try s.nav(&.{.next});
    try testing.expectEqual(1, s.form.currentStep());
    try s.form.reset(null);
    try testing.expectEqual(0, s.form.currentStep());
    var f = try s.t.frame(100, 100, 1);
    for (try s.form.steps(&f)) |p| try testing.expect(!p.done and p.error_count == 0);
    try f.end();
}

test "#531: a hidden step leaves the progress and submit; the current step hidden moves to the nearest visible one, the one before on a tie" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .checks = &.{wizChecks} });
    defer s.deinit();
    try put(&s.form, &s.form.values.email, "ada@example.org");
    s.form.values.lines.items[0].qty = 1;
    s.form.values.plan = .paid;
    var f = try s.t.frame(100, 100, 1);
    try testing.expectEqual(4, (try s.form.steps(&f)).len);
    try testing.expect(hasError(try s.form.errors(&f), "card", "This is required.", .rule));
    try f.end();
    try s.nav(&.{.{ .go = "billing" }});
    try testing.expectEqual(2, s.form.currentStep());
    // Free: billing hidden while current. Plan and Review are as near;
    // the one before wins. Its card error no longer counts.
    s.form.values.plan = .free;
    try testing.expectEqual(1, s.form.currentStep());
    f = try s.t.frame(100, 100, 1);
    const p = try s.form.steps(&f);
    try testing.expectEqual(3, p.len);
    try testing.expectEqualStrings("review", p[2].id);
    try testing.expectEqual(3, p[2].index);
    try testing.expect(!hasError(try s.form.errors(&f), "card", "This is required.", .rule));
    try testing.expect(try s.form.submit(&f));
    try f.end();
    // Nearest when only one side has one: the step after.
    s.form.finish();
    s.form.values.plan = .paid;
    s.form.current = 2;
    const first_hidden = [_]W.Step{ W.step("billing", "Billing", &.{"card"}, paid), W.step("account", "Account", &.{"email"}, null) };
    s.form.step_list = &first_hidden;
    s.form.current = 0;
    s.form.values.plan = .free;
    try testing.expectEqual(1, s.form.currentStep());
    // None visible: stays.
    s.form.step_list = first_hidden[0..1];
    s.form.current = 0;
    try testing.expectEqual(0, s.form.currentStep());
    f = try s.t.frame(100, 100, 1);
    try testing.expectEqual(0, (try s.form.steps(&f)).len);
    try f.end();
}

test "#531: submit jumps to the earliest step holding an error and focuses its first invalid field once built; errors on no step stay put" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .checks = &.{wizChecks} });
    defer s.deinit();
    try addWizLine(&s.form, 2, 5);
    // Errors on Account (email) and Plan (row 0): from Review, to Account.
    try s.nav(&.{.{ .go = "review" }});
    try s.nav(&.{.submit});
    try testing.expect(!s.results[0]);
    try testing.expectEqual(0, s.form.currentStep());
    try s.frame(); // Account's fields built: Email gets focus
    try s.frame();
    try testing.expectEqualStrings("Email", focusedNode(&s.f).?.label);
    // Email fixed: on Review again, the first invalid row on Plan.
    try put(&s.form, &s.form.values.email, "ada@example.org");
    try s.nav(&.{.{ .go = "review" }});
    s.form.values.lines.items[0].qty = 3;
    s.form.values.lines.items[1].qty = 0;
    try s.nav(&.{.submit});
    try testing.expectEqual(1, s.form.currentStep());
    try s.frame();
    try s.frame();
    try testing.expect(std.meta.eql(nthNode(&s.f, .spinbutton, "Qty", 1).bounds, focusedControl(&s.f).?.bounds));
    // No focus waits past the frame after: the app showed another step
    // instead, and Plan's fields, built later, aren't focused by the old
    // submit.
    try s.nav(&.{.{ .go = "review" }});
    try s.nav(&.{.submit});
    try testing.expectEqual(1, s.form.currentStep());
    s.form.current = 3;
    try s.frame();
    try s.frame();
    s.form.current = 1;
    try s.frame();
    try s.frame();
    try testing.expect(focusedNode(&s.f) == null);
    // Only an error about the whole form (no rows): no step holds it.
    s.form.values.lines.clearRetainingCapacity();
    try s.nav(&.{.{ .go = "review" }});
    try s.nav(&.{.submit});
    try testing.expect(!s.results[0]);
    try testing.expectEqual(3, s.form.currentStep());
}

/// The focused control: a number field's own node, not its text's.
fn focusedControl(f: *const Ui.Frame) ?semantics.Node {
    const n = focusedNode(f) orelse return null;
    if (n.label.len == 0) if (n.parent) |p| return f.semantics.nodes.items[p];
    return n;
}

fn textAreaNode(f: *const Ui.Frame) semantics.Node {
    for (f.semantics.nodes.items) |n| if (n.state.multiline) return n;
    unreachable; // the scene builds one
}

fn addWizLine(form: *W, id: u64, qty: f64) !void {
    try form.values.lines.append(form.gpa, .{ .id = id, .qty = qty });
}

fn nthNode(f: *const Ui.Frame, role: semantics.Role, label: []const u8, k: usize) semantics.Node {
    var n: usize = 0;
    for (f.semantics.nodes.items) |node| if (node.role == role and std.mem.eql(u8, node.label, label)) {
        if (n == k) return node;
        n += 1;
    };
    unreachable; // the tests build that many
}

test "#531: progress: each visible step's place, current, done once left with Next and valid, errors counted once they show" {
    var s: WizScene = undefined;
    try s.init(wiz_opts);
    defer s.deinit();
    try put(&s.form, &s.form.values.email, "ada@example.org");
    try s.nav(&.{.next});
    var f = try s.t.frame(100, 100, 1);
    var p = try s.form.steps(&f);
    try testing.expectEqual(3, p.len);
    try testing.expect(p[0].done and !p[0].current and p[0].error_count == 0);
    try testing.expectEqualStrings("Account", p[0].title);
    try testing.expect(p[1].current and !p[1].done);
    // Plan's row is wrong but not shown yet.
    try testing.expectEqual(0, p[1].error_count);
    try f.end();
    // Account broken again after it was left: not done, its error counts.
    try put(&s.form, &s.form.values.email, "ada");
    f = try s.t.frame(100, 100, 1);
    p = try s.form.steps(&f);
    try testing.expect(!p[0].done);
    try testing.expectEqual(1, p[0].error_count);
    try f.end();
    // A submit shows every step's.
    try s.nav(&.{.submit});
    f = try s.t.frame(100, 100, 1);
    p = try s.form.steps(&f);
    try testing.expectEqual(1, p[1].error_count);
    try testing.expect(p[0].current);
    try f.end();
}

test "#531: Enter means Next on a step that isn't the last; not from a text area or a button, not with Ctrl, not on the last step" {
    var s: WizScene = undefined;
    try s.init(wiz_opts);
    defer s.deinit();
    s.extras = true;
    try put(&s.form, &s.form.values.email, "ada@example.org");
    try s.frame();
    // In the email field.
    s.click(findNode(&s.f, .text_input, "Email").?.bounds);
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    s.enter = true;
    try s.frame();
    try testing.expect(s.entered);
    try testing.expectEqual(1, s.form.currentStep());
    // On the button: it presses the button.
    try s.nav(&.{.back});
    s.click(findNode(&s.f, .button, "Help").?.bounds);
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    s.enter = true;
    try s.frame();
    try testing.expect(!s.entered);
    try testing.expectEqual(0, s.form.currentStep());
    // In the text area: a new line.
    s.click(textAreaNode(&s.f).bounds);
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    s.enter = true;
    try s.frame();
    try testing.expect(!s.entered);
    try testing.expectEqual(0, s.form.currentStep());
    // Ctrl+Enter isn't Enter.
    s.click(findNode(&s.f, .text_input, "Email").?.bounds);
    try s.frame();
    s.t.ui.addEvent(.{ .key = .{ .key = .enter, .code = 0, .pressed = true, .mods = .{ .ctrl = true } } });
    s.enter = true;
    try s.frame();
    try testing.expect(!s.entered);
    // In a number field: Next.
    s.form.values.lines.items[0].qty = 1;
    try s.nav(&.{.{ .go = "plan" }});
    try s.frame();
    s.click(findNode(&s.f, .spinbutton, "Qty").?.bounds);
    try s.frame();
    t_ui.key(&s.t.ui, .enter);
    s.enter = true;
    try s.frame();
    try testing.expect(s.entered);
    try testing.expectEqual(3, s.form.currentStep());
    // On the last step: nothing.
    t_ui.key(&s.t.ui, .enter);
    s.enter = true;
    try s.frame();
    try testing.expect(!s.entered);
    try testing.expectEqual(3, s.form.currentStep());
}

test "#531: one navigation a frame: two Nexts move one step, Next then Back moves on, a refused Next keeps the frame's Back from going" {
    var s: WizScene = undefined;
    try s.init(wiz_opts);
    defer s.deinit();
    try put(&s.form, &s.form.values.email, "ada@example.org");
    s.form.values.lines.items[0].qty = 1;
    try s.nav(&.{ .next, .next });
    try testing.expectEqual([2]bool{ true, false }, s.results[0..2].*);
    try testing.expectEqual(1, s.form.currentStep());
    try s.nav(&.{ .back, .next });
    try testing.expectEqual([2]bool{ true, false }, s.results[0..2].*);
    try testing.expectEqual(0, s.form.currentStep());
    try s.nav(&.{ .next, .back, .{ .go = "review" } });
    try testing.expectEqual([3]bool{ true, false, false }, s.results);
    try testing.expectEqual(1, s.form.currentStep());
    // Refused: Plan with a bad row, then Back: still Plan.
    s.form.values.lines.items[0].qty = 0;
    try s.nav(&.{ .next, .back });
    try testing.expectEqual([2]bool{ false, false }, s.results[0..2].*);
    try testing.expectEqual(1, s.form.currentStep());
    // The next frame takes one again.
    try s.nav(&.{.back});
    try testing.expect(s.results[0]);
}

test "#531: out of memory in a multi-step form's life comes back as an error, leaking nothing and moving no step" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var form = try W.init(gpa, .{ .plan = .paid }, .{ .rules = &wiz_rules, .steps = &wiz_steps, .checks = &.{wizChecks} });
            defer form.deinit();
            try addWizLine(&form, 1, 0);
            try form.setErrors(&.{.{ .path = &.{.{ .field = "card" }}, .message = "Declined." }});
            for (0..3) |k| {
                var f = try ui.begin(300, 400, 1);
                const before = form.currentStep();
                const a = try form.field(&f, "email", .{}, .{ .x = 0, .y = 0, .w = 200, .h = 70 }, "Email", .{});
                _ = try text_input.textInput(&f, @src(), a.control, form.gpa, a.value, .{});
                try form.endField(&f, a);
                _ = try form.steps(&f);
                _ = form.next(&f) catch |e| {
                    try testing.expectEqual(before, form.currentStep());
                    return e;
                };
                _ = try form.nextOnEnter(&f);
                if (k == 1) _ = try form.submit(&f);
                if (k == 2) _ = form.go(&f, "plan");
                try f.end();
            }
        }
    }.run, .{});
}

test "#531: a server's answer (setErrors) at a step's path stops its Next, until the value changes" {
    var s: WizScene = undefined;
    try s.init(wiz_opts);
    defer s.deinit();
    try put(&s.form, &s.form.values.email, "ada@example.org");
    try s.form.setErrors(&.{.{ .path = &.{.{ .field = "email" }}, .message = "Taken." }});
    try s.nav(&.{.next});
    try testing.expect(!s.results[0]);
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "Taken.") != null);
    try put(&s.form, &s.form.values.email, "ada2@example.org");
    try s.nav(&.{.next});
    try testing.expect(s.results[0]);
}

const Trip = struct {
    country: Text = .empty,
    /// A multi-select's choices: a list of texts.
    visiting: std.ArrayList(Text) = .empty,
};
const TripForm = Form(Trip);
const trip_rules = [_]TripForm.PathRules{
    TripForm.rule("country", &.{.required}),
    TripForm.rule("visiting", &.{ .required, .maxLen(20) }),
};

test "#427: a combobox's text and a multi-select's list of texts are fields; rules read the list as its texts joined" {
    var ui = Ui.init(testing.allocator);
    defer ui.deinit();
    var form = try TripForm.init(testing.allocator, .{}, .{ .rules = &trip_rules });
    defer form.deinit();
    const combobox_mod = @import("combobox.zig");
    const opts = [_][]const u8{ "Kenya", "Uganda", "Tanzania" };
    var query: Text = .empty;
    defer query.deinit(testing.allocator);
    {
        var f = try ui.begin(400, 300, 1);
        const a = try form.field(&f, "country", .{}, .{ .x = 0, .y = 0, .w = 200, .h = 70 }, "Country", .{});
        _ = try combobox_mod.combobox(&f, @src(), a.control, form.gpa, a.value, &opts, .{ .label = "Country" });
        try form.endField(&f, a);
        const b = try form.field(&f, "visiting", .{}, .{ .x = 0, .y = 80, .w = 200, .h = 90 }, "Visiting", .{});
        _ = try combobox_mod.multiSelect(&f, @src(), b.control, form.gpa, b.value, &query, &opts, .{ .label = "Visiting" });
        try form.endField(&f, b);
        try testing.expect(!try form.submit(&f));
        const errs = try form.errors(&f);
        try testing.expectEqual(2, errs.len);
        try f.end();
    }
    try put(&form, &form.values.country, "Kenya");
    var one: Text = .empty;
    try one.appendSlice(form.gpa, "Uganda");
    try form.values.visiting.append(form.gpa, one);
    {
        var f = try ui.begin(400, 300, 1);
        try testing.expectEqual(0, (try form.errors(&f)).len);
        try f.end();
    }
    var two: Text = .empty;
    try two.appendSlice(form.gpa, "Tanzania");
    try form.values.visiting.append(form.gpa, two);
    {
        var f = try ui.begin(400, 300, 1);
        // "Uganda, Tanzania" is 16; a third makes it too long.
        try testing.expectEqual(0, (try form.errors(&f)).len);
        try f.end();
    }
    var three: Text = .empty;
    try three.appendSlice(form.gpa, "Kenya");
    try form.values.visiting.append(form.gpa, three);
    {
        var f = try ui.begin(400, 300, 1);
        try testing.expectEqual(1, (try form.errors(&f)).len);
        try f.end();
    }
    try testing.expect(form.changed());
}

// #532: async checks.

const Acct = struct { name: Text = .empty, email: Text = .empty };
const A = Form(Acct);

/// The app's side of an async check: counts starts, keeps the last
/// text, gives ids 1, 2, 3...
const Checker = struct {
    calls: usize = 0,
    buf: [64]u8 = undefined,
    len: usize = 0,
    fail: ?anyerror = null,

    fn start(ctx: ?*anyopaque, _: *Ui.Frame, text: []const u8) anyerror!u32 {
        const c: *Checker = @ptrCast(@alignCast(ctx.?));
        if (c.fail) |e| return e;
        c.calls += 1;
        @memcpy(c.buf[0..text.len], text);
        c.len = text.len;
        return @intCast(c.calls);
    }

    fn last(c: *const Checker) []const u8 {
        return c.buf[0..c.len];
    }
};

const acct_rules = [_]A.PathRules{
    A.rule("name", &.{ .required, .minLen(3) }),
    A.rule("email", &.{.required}),
};
const acct_async = [_]A.AsyncRule{A.asyncRule("name", Checker.start, "Couldn't check the name. Try again.")};

const AcctScene = struct {
    t: t_ui.TestUi = undefined,
    f: Ui.Frame = undefined,
    form: A = undefined,
    checker: Checker = .{},
    submits: usize = 0,
    submitted: bool = false,
    name_pending: bool = false,

    fn init(s: *AcctScene) !void {
        s.* = .{};
        try s.t.init();
        s.form = try A.init(testing.allocator, .{}, .{ .rules = &acct_rules, .async_rules = &acct_async });
        s.form.ctx = &s.checker;
    }

    fn deinit(s: *AcctScene) void {
        s.form.deinit();
        s.t.deinit();
    }

    /// A frame at `ms` on the clock.
    fn frameAt(s: *AcctScene, ms: i64) !void {
        s.t.ui.clock_ms = ms;
        s.f = try s.t.frame(400, 300, 1);
        const f = &s.f;
        const form = &s.form;
        const a = try form.field(f, "name", .{}, .{ .x = 10, .y = 10, .w = 300, .h = 70 }, "Name", .{});
        s.name_pending = a.pending;
        _ = try text_input.textInput(f, @src(), a.control, form.gpa, a.value, .{});
        try form.endField(f, a);
        const b = try form.field(f, "email", .{}, .{ .x = 10, .y = 90, .w = 300, .h = 70 }, "Email", .{});
        _ = try text_input.textInput(f, @src(), b.control, form.gpa, b.value, .{});
        try form.endField(f, b);
        for (0..s.submits) |_| s.submitted = try form.submit(f);
        s.submits = 0;
        try f.end();
    }
};

/// Clicks the Name field and types `text` in it, at `ms`.
fn typeIntoName(s: *AcctScene, text: []const u8, ms: i64) !void {
    const n = findNode(&s.f, .text_input, "Name").?.bounds;
    t_ui.click(&s.t.ui, n.x + n.w / 2, n.y + n.h / 2);
    t_ui.typeText(&s.t.ui, text);
    try s.frameAt(ms);
}

test "#532: a check starts 300 ms after the last edit, frames asked meanwhile; one start, with the latest text; pending and busy until answered" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    try typeIntoName(&s, "ad", 0);
    t_ui.typeText(&s.t.ui, "a");
    try s.frameAt(100);
    try testing.expect(s.f.redraw_in != null and s.f.redraw_in.? <= 300);
    // Waiting out the delay isn't checking: no spinner while typing.
    try testing.expect(!s.form.pending("name") and !s.form.checking());
    try s.frameAt(399);
    try testing.expectEqual(0, s.checker.calls);
    try testing.expect(s.f.redraw_in != null and s.f.redraw_in.? <= 1);
    try s.frameAt(400);
    try testing.expectEqual(1, s.checker.calls);
    try testing.expectEqualStrings("ada", s.checker.last());
    try s.frameAt(401);
    try testing.expect(s.form.pending("name") and s.form.checking() and s.name_pending);
    try testing.expect(findNode(&s.f, .text_input, "Name").?.state.busy);
    try testing.expect(try s.form.answer(&s.f, 1, .ok));
    try s.frameAt(402);
    try testing.expect(!s.form.pending("name") and !s.form.checking());
    try testing.expect(!findNode(&s.f, .text_input, "Name").?.state.busy);
    try s.frameAt(2000);
    try testing.expectEqual(1, s.checker.calls); // answered: not asked again
}

test "#532: leaving the field starts the check at once; two events in a frame, one start with the final text" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    const n = findNode(&s.f, .text_input, "Name").?.bounds;
    t_ui.click(&s.t.ui, n.x + n.w / 2, n.y + n.h / 2);
    t_ui.typeText(&s.t.ui, "grace");
    t_ui.key(&s.t.ui, .tab);
    try s.frameAt(50);
    try s.frameAt(51);
    try testing.expectEqual(1, s.checker.calls);
    try testing.expectEqualStrings("grace", s.checker.last());
    try s.frameAt(400);
    try testing.expectEqual(1, s.checker.calls);
}

test "#532: the sync rules gate the async one: empty or too short never asks" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    try typeIntoName(&s, "ab", 0);
    t_ui.key(&s.t.ui, .tab);
    try s.frameAt(10);
    try s.frameAt(1000);
    try s.frameAt(1001);
    try testing.expectEqual(0, s.checker.calls);
    try testing.expect(!s.form.pending("name"));
    try testing.expect(findNode(&s.f, .alert, "At least 3 characters.") != null);
}

test "#532: latest wins: an older answer is dropped, in either order; an unknown id too" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    try typeIntoName(&s, "ada", 0);
    try s.frameAt(300); // id 1: "ada"
    t_ui.typeText(&s.t.ui, "m");
    try s.frameAt(310);
    try s.frameAt(610); // id 2: "adam"
    try testing.expectEqual(2, s.checker.calls);
    try testing.expect(!try s.form.answer(&s.f, 1, .{ .invalid = "Taken." })); // older: dropped
    try testing.expect(s.form.pending("name"));
    try testing.expect(try s.form.answer(&s.f, 2, .ok));
    try testing.expect(!try s.form.answer(&s.f, 2, .{ .invalid = "Again." }));
    try testing.expect(!try s.form.answer(&s.f, 99, .ok));
    try s.frameAt(611);
    try testing.expect(!s.form.pending("name"));
    for (try s.form.errors(&s.f)) |e| try testing.expect(!std.mem.eql(u8, e.message, "Taken."));
}

test "#532: an answer for a value edited since is dropped, and the edit is checked in turn" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    try typeIntoName(&s, "ada", 0);
    try s.frameAt(300); // id 1
    t_ui.typeText(&s.t.ui, "m");
    try s.frameAt(310);
    try testing.expect(!try s.form.answer(&s.f, 1, .{ .invalid = "Taken." }));
    try s.frameAt(610);
    try testing.expectEqualStrings("adam", s.checker.last());
}

test "#532: an invalid answer shows as the field's error (once left), the control invalid; an edit clears it" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    try typeIntoName(&s, "ada", 0);
    t_ui.key(&s.t.ui, .tab);
    try s.frameAt(10);
    try testing.expectEqual(1, s.checker.calls);
    try testing.expect(try s.form.answer(&s.f, 1, .{ .invalid = "That name is taken." }));
    try s.frameAt(20);
    try s.frameAt(21);
    try testing.expect(findNode(&s.f, .alert, "That name is taken.") != null);
    try testing.expect(findNode(&s.f, .text_input, "Name").?.state.invalid);
    try testing.expect(!try s.form.valid(&s.f));
    try typeIntoName(&s, "x", 30);
    try s.frameAt(31);
    try testing.expect(findNode(&s.f, .alert, "That name is taken.") == null);
}

test "#532: submit refuses while a check is pending, starting one that wasn't; true once answered" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try put(&s.form, &s.form.values.name, "grace"); // set by code, never typed
    try put(&s.form, &s.form.values.email, "g@example.org");
    try s.frameAt(0);
    try testing.expectEqual(0, s.checker.calls);
    s.submits = 1;
    try s.frameAt(10);
    try testing.expect(!s.submitted);
    try testing.expect(!s.form.submitting);
    try testing.expectEqual(1, s.checker.calls);
    s.submits = 1;
    try s.frameAt(20);
    try testing.expect(!s.submitted);
    try testing.expectEqual(1, s.checker.calls); // still on its way: not asked twice
    try testing.expect(try s.form.answer(&s.f, 1, .ok));
    s.submits = 1;
    try s.frameAt(30);
    try testing.expect(s.submitted);
    try testing.expectEqual(1, s.checker.calls); // the answer reused
}

test "#532: a check that can't run is its field's error, never a pass; submit asks again; a start that fails is one too" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try put(&s.form, &s.form.values.email, "g@example.org");
    try s.frameAt(0);
    try typeIntoName(&s, "grace", 0);
    t_ui.key(&s.t.ui, .tab);
    try s.frameAt(10);
    try testing.expect(try s.form.answer(&s.f, 1, .failed));
    try s.frameAt(20);
    const errs = try s.form.errors(&s.f);
    try testing.expect(hasError(errs, "name", "Couldn't check the name. Try again.", .rule));
    try testing.expect(!try s.form.valid(&s.f));
    s.submits = 1;
    try s.frameAt(30);
    try testing.expect(!s.submitted);
    try testing.expectEqual(2, s.checker.calls); // asked again
    try testing.expect(try s.form.answer(&s.f, 2, .ok));
    try s.frameAt(40);
    try testing.expect(try s.form.valid(&s.f));
    // A start that fails at once (no network: NoIo).
    s.checker.fail = error.NoIo;
    try typeIntoName(&s, "x", 50);
    t_ui.key(&s.t.ui, .tab);
    try s.frameAt(60);
    try testing.expect(hasError(try s.form.errors(&s.f), "name", "Couldn't check the name. Try again.", .rule));
    try testing.expect(!s.form.pending("name"));
    // Out of memory starting it is passed on; the next frame tries again.
    s.checker.fail = error.OutOfMemory;
    try typeIntoName(&s, "y", 70);
    s.t.ui.clock_ms = 400;
    s.f = try s.t.frame(400, 300, 1);
    const a = try s.form.field(&s.f, "name", .{}, .{ .x = 10, .y = 10, .w = 300, .h = 70 }, "Name", .{});
    _ = try text_input.textInput(&s.f, @src(), a.control, s.form.gpa, a.value, .{});
    try testing.expectError(error.OutOfMemory, s.form.endField(&s.f, a));
    try s.f.end();
    s.checker.fail = null;
    try s.frameAt(401);
    try testing.expectEqualStrings("gracexy", s.checker.last());
}

test "#532: a check that can't run shows at its field once left, before any Send, linked from the summary" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    try typeIntoName(&s, "grace", 0);
    t_ui.key(&s.t.ui, .tab);
    try s.frameAt(10);
    try testing.expect(try s.form.answer(&s.f, 1, .failed));
    try s.frameAt(20);
    try s.frameAt(21);
    try testing.expect(findNode(&s.f, .alert, "Couldn't check the name. Try again.") != null);
}

test "#532: on a step, a check that can't start stops Next, its field focused; an answer moves one step even with a Next in the same frame" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .async_rules = &wiz_async });
    defer s.deinit();
    var checker: Checker = .{ .fail = error.NoIo };
    s.form.ctx = &checker;
    try put(&s.form, &s.form.values.email, "a@example.org");
    try s.frame();
    try s.nav(&.{.next});
    try testing.expect(!s.results[0]);
    try testing.expectEqual(0, s.form.currentStep());
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "Couldn't check, try again.") != null);
    try testing.expectEqual(1, (try s.form.steps(&s.f))[0].error_count);
    // Reachable again: the next Next asks; its answer and a second
    // Next in one frame move one step.
    checker.fail = null;
    try s.nav(&.{.next});
    try testing.expectEqual(1, checker.calls);
    s.f = try s.t.frame(400, 400, 1);
    try testing.expect(try s.form.answer(&s.f, 1, .ok));
    try testing.expect(!try s.form.next(&s.f));
    try s.f.end();
    try testing.expectEqual(1, s.form.currentStep());
}

test "#532: reset forgets checks: nothing pending, an answer after it dropped" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    try s.frameAt(0);
    try typeIntoName(&s, "ada", 0);
    try s.frameAt(300);
    try testing.expect(s.form.pending("name"));
    try s.form.reset(null);
    try testing.expect(!s.form.pending("name") and !s.form.checking());
    try testing.expect(!try s.form.answer(&s.f, 1, .ok));
}

const wiz_async = [_]W.AsyncRule{W.asyncRule("email", Checker.start, "Couldn't check, try again.")};

test "#532: a step's Next waits on its checks: busy meanwhile; ok moves on, invalid stays and shows; back drops the move" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .async_rules = &wiz_async });
    defer s.deinit();
    var checker: Checker = .{};
    s.form.ctx = &checker;
    try put(&s.form, &s.form.values.email, "a@example.org");
    try s.frame();
    try s.nav(&.{.next});
    try testing.expect(!s.results[0]);
    try testing.expectEqual(1, checker.calls);
    try testing.expectEqual(0, s.form.currentStep());
    try testing.expect(s.form.checking());
    try testing.expect((try s.form.steps(&s.f))[0].busy);
    try s.nav(&.{.next}); // a second Next: nothing new asked
    try testing.expectEqual(1, checker.calls);
    try testing.expect(try s.form.answer(&s.f, 1, .ok));
    try testing.expectEqual(1, s.form.currentStep());
    try testing.expect(!s.form.checking());
    // Back to the first step: done, Next reuses the answer.
    try s.nav(&.{.back});
    try s.nav(&.{.next});
    try testing.expect(s.results[0]);
    try testing.expectEqual(1, checker.calls);
    // An invalid answer: stays, shows, focuses the field.
    try s.nav(&.{.back});
    try put(&s.form, &s.form.values.email, "b@example.org");
    try s.frame();
    try s.nav(&.{.next});
    try testing.expectEqual(2, checker.calls);
    try testing.expect(try s.form.answer(&s.f, 2, .{ .invalid = "Already signed up." }));
    try testing.expectEqual(0, s.form.currentStep());
    try s.frame();
    try s.frame();
    try testing.expect(findNode(&s.f, .alert, "Already signed up.") != null);
    try testing.expect(findNode(&s.f, .text_input, "Email").?.state.focused);
    try testing.expect(!(try s.form.steps(&s.f))[0].busy);
    // Back while a Next waits: its answer moves nothing.
    try put(&s.form, &s.form.values.email, "c@example.org");
    try s.frame();
    try s.nav(&.{.next});
    try testing.expectEqual(3, checker.calls);
    try s.nav(&.{.back});
    try testing.expect(try s.form.answer(&s.f, 3, .ok));
    try testing.expectEqual(0, s.form.currentStep());
}

test "#532: a step's check that can't run says so at its field and stays; Next asks again; an edit while waiting drops the move" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .async_rules = &wiz_async });
    defer s.deinit();
    var checker: Checker = .{};
    s.form.ctx = &checker;
    try put(&s.form, &s.form.values.email, "a@example.org");
    try s.frame();
    try s.nav(&.{.next});
    try testing.expect(try s.form.answer(&s.f, 1, .failed));
    try testing.expectEqual(0, s.form.currentStep());
    try testing.expect(hasError(try s.form.errors(&s.f), "email", "Couldn't check, try again.", .rule));
    try s.nav(&.{.next});
    try testing.expectEqual(2, checker.calls);
    try put(&s.form, &s.form.values.email, "z@example.org"); // edited while it waits
    try s.frame();
    try testing.expect(!try s.form.answer(&s.f, 2, .ok));
    try testing.expectEqual(0, s.form.currentStep());
}

test "#532: a Back in the frame of a Next that waits does nothing, as a second navigation; the answer still moves on" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .async_rules = &wiz_async });
    defer s.deinit();
    var checker: Checker = .{};
    s.form.ctx = &checker;
    try put(&s.form, &s.form.values.email, "a@example.org");
    try s.frame();
    try s.nav(&.{ .next, .back });
    try testing.expect(!s.results[0] and !s.results[1]);
    try testing.expectEqual(1, checker.calls);
    s.answer_id = 1;
    try s.frame();
    try testing.expectEqual(1, s.form.currentStep());
}

test "#532: an answer in a frame with input moves on the frame after, once that input reached the step's fields; an edit drops the move" {
    var s: WizScene = undefined;
    try s.init(.{ .rules = &wiz_rules, .steps = &wiz_steps, .async_rules = &wiz_async });
    defer s.deinit();
    var checker: Checker = .{};
    s.form.ctx = &checker;
    try put(&s.form, &s.form.values.email, "a@example.org");
    try s.frame();
    s.click(findNode(&s.f, .text_input, "Email").?.bounds);
    try s.frame();
    try s.nav(&.{.next});
    try testing.expectEqual(1, checker.calls);
    // The answer and a keystroke in one frame, answered before the
    // fields are built: the keystroke still reaches the email.
    t_ui.typeText(&s.t.ui, "z");
    s.answer_id = 1;
    try s.frame();
    try testing.expectEqualStrings("a@example.orgz", s.form.values.email.items);
    try s.frame();
    try testing.expectEqual(0, s.form.currentStep()); // edited: the move dropped
    // Input that edits nothing: the move comes with the next frame.
    try s.nav(&.{.next});
    try testing.expectEqual(2, checker.calls);
    s.t.ui.addEvent(.{ .pointer_motion = .{ .x = 390, .y = 390 } });
    s.answer_id = 2;
    try s.frame();
    try testing.expectEqual(0, s.form.currentStep());
    try testing.expectEqual(0, s.f.redraw_in.?);
    try s.frame();
    try testing.expectEqual(1, s.form.currentStep());
    try testing.expectEqual(0, s.f.redraw_in.?); // moved mid-frame: built again
}

const acct_steps = [_]A.Step{ A.step("who", "Who", &.{ "name", "email" }, null), A.step("done", "Done", &.{}, null) };
const acct_async2 = [_]A.AsyncRule{ A.asyncRule("name", Checker.start, "Couldn't check the name."), A.asyncRule("email", Checker.start, "Couldn't check the email.") };

test "#532: a step's wait sees every check: a value edited in the frame keeps it from moving on another's answer" {
    var t: t_ui.TestUi = undefined;
    try t.init();
    defer t.deinit();
    var form = try A.init(testing.allocator, .{}, .{ .rules = &acct_rules, .steps = &acct_steps, .async_rules = &acct_async2 });
    defer form.deinit();
    var checker: Checker = .{};
    form.ctx = &checker;
    try put(&form, &form.values.name, "ada");
    try put(&form, &form.values.email, "a@example.org");
    var f = try t.frame(400, 300, 1);
    try testing.expect(!try form.next(&f));
    try f.end();
    try testing.expectEqual(2, checker.calls);
    f = try t.frame(400, 300, 1);
    _ = try form.errors(&f);
    try put(&form, &form.values.email, "b@example.org");
    try testing.expect(try form.answer(&f, 1, .ok));
    try f.end();
    try testing.expectEqual(0, form.currentStep());
}

test "#532: a delayed check that can't start asks a frame to show its error" {
    var s: AcctScene = undefined;
    try s.init();
    defer s.deinit();
    s.t.ui.system.caret_blink = false;
    s.checker.fail = error.NoIo;
    try s.frameAt(0);
    try typeIntoName(&s, "ada", 0);
    try s.frameAt(300);
    try testing.expect(s.f.redraw_in != null);
}

test "#532: out of memory around async checks comes back as an error, leaking nothing" {
    try testing.checkAllAllocationFailures(t_ui.no_growth, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var ui = Ui.init(gpa);
            defer ui.deinit();
            var checker: Checker = .{};
            var form = try A.init(gpa, .{}, .{ .rules = &acct_rules, .async_rules = &acct_async, .ctx = &checker });
            defer form.deinit();
            try form.values.name.appendSlice(gpa, "grace");
            for (0..3) |k| {
                ui.clock_ms = @intCast(k * 400);
                var f = try ui.begin(300, 400, 1);
                const a = try form.field(&f, "name", .{}, .{ .x = 0, .y = 0, .w = 200, .h = 70 }, "Name", .{});
                _ = try text_input.textInput(&f, @src(), a.control, form.gpa, a.value, .{});
                try form.endField(&f, a);
                if (k == 1) _ = try form.answer(&f, @intCast(checker.calls), .{ .invalid = "Taken." });
                _ = try form.submit(&f);
                try f.end();
            }
        }
    }.run, .{});
}
