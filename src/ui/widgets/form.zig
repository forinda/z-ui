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
//! (what `textInput` edits: give it `form.gpa`), rows are
//! `std.ArrayList(Row)` of structs, and the rest bool, integers, floats,
//! enums and optionals of them; nested structs hold more. `start` is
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
//! isn't text is checked as text: a number as `{d}`, a bool as "true" or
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
//!    number (its node `invalid`), said as `control_message`.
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
//! then `endField`. It gives the field the path's error, the required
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
// ponytail: no multi-step forms (the next story), no async checks (E36),
// no widget chosen by a value's type, no data shaped at run time
// (zod's `safeParse(unknown)`).

const std = @import("std");
const Ui = @import("../core/Ui.zig");
const Rect = @import("../render/DrawList.zig").Rect;
const Id = @import("../core/id.zig").Id;
const validate = @import("../core/validate.zig");
const layout = @import("../core/layout.zig");
const measure = @import("../text/measure.zig");
const lucide = @import("../icons/lucide.zig");
const field_mod = @import("field.zig");
const label_mod = @import("label.zig");
const icon = @import("icon.zig");
const common = @import("common.zig");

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

/// One step of a path: a field's name, or every row of a list.
const Step = union(enum) { field: []const u8, each };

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
        };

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
                const steps = comptime stepsOf(T, path);
                const idx = indexArray(steps, path, indexes);
                issues.put(pathOf(issues.arena, steps, &idx), message);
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
            };
        }

        /// The rules `rules` (borrowed) for every value at `path`, a
        /// path to text or a scalar, checked against `T` at compile
        /// time; rows' `[]` take every row.
        pub fn rule(comptime path: []const u8, rules: []const Rule) PathRules {
            const steps = comptime stepsOf(T, path);
            comptime leafOnly(Target(T, steps), path);
            return .{ .pattern = path, .rules = rules, .visit = struct {
                fn visit(values: *const T, arena: std.mem.Allocator, r: []const Rule, out: *std.ArrayList(Error)) error{OutOfMemory}!void {
                    var prefix: std.ArrayList(PathSegment) = .empty;
                    try visitRules(T, steps, values, arena, &prefix, r, out);
                }
            }.visit };
        }

        /// A form starting at a copy of `values` (the caller keeps its
        /// own). Free with `deinit`.
        pub fn init(gpa: std.mem.Allocator, values: T, opts: Options) error{OutOfMemory}!Self {
            var mine = try dupeValue(gpa, T, values);
            errdefer freeValue(gpa, T, &mine);
            return .{
                .gpa = gpa,
                .values = mine,
                .start = try dupeValue(gpa, T, values),
                .rules = opts.rules,
                .checks = opts.checks,
                .show = opts.show,
                .external_arena = .init(gpa),
                .frames = .{ .{ .arena = .init(gpa) }, .{ .arena = .init(gpa) } },
            };
        }

        pub fn deinit(form: *Self) void {
            freeValue(form.gpa, T, &form.values);
            freeValue(form.gpa, T, &form.start);
            form.external_arena.deinit();
            for (&form.frames) |*fr| fr.arena.deinit();
        }

        /// Whether the values differ from where they started, deeply.
        pub fn changed(form: *const Self) bool {
            return !eqlValue(T, &form.values, &form.start);
        }

        /// Puts the values back to `start`, or starts again at a copy of
        /// `new`; forgets touched, edited, submitted and external
        /// errors. On out of memory nothing changes.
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
            form.generation +%= 1;
        }

        /// Replaces the external errors with copies of `list` (paths
        /// from outside: one that leads nowhere is about the whole
        /// form). Each is cleared once its path's value changes; on out
        /// of memory the old ones stay.
        pub fn setErrors(form: *Self, list: []const External) error{OutOfMemory}!void {
            var arena: std.heap.ArenaAllocator = .init(form.gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            var kept: std.ArrayList(Kept) = .empty;
            try kept.ensureTotalCapacityPrecise(a, list.len);
            for (list) |e| kept.appendAssumeCapacity(.{
                .path = try dupePath(a, e.path),
                .message = try a.dupe(u8, e.message),
                .hash = hashAt(T, &form.values, e.path),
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
        pub fn errors(form: *Self, f: *Ui.Frame) error{OutOfMemory}![]const Error {
            form.sync(f);
            form.prune();
            const arena = f.arena;
            var out: std.ArrayList(Error) = .empty;
            for (form.external.items) |e| try out.append(arena, .{ .path = try dupePath(arena, e.path), .message = try arena.dupe(u8, e.message), .source = .external });
            for (form.rules) |r| try r.visit(&form.values, arena, r.rules, &out);
            form.check_cache = null;
            try out.appendSlice(arena, try form.checkIssues(f));
            for (form.fieldsBuilt()) |b| if (b.own_invalid) {
                const said = for (out.items) |e| {
                    if (eqlPath(e.path, b.path)) break true;
                } else false;
                if (!said) try out.append(arena, .{ .path = try dupePath(arena, b.path), .message = control_message, .source = .control });
            };
            return out.items;
        }

        /// Whether there are no errors at all, built or not.
        pub fn valid(form: *Self, f: *Ui.Frame) error{OutOfMemory}!bool {
            return (try form.errors(f)).len == 0;
        }

        /// The first error at `path` with `indexes` (what its field
        /// shows), shown or not; null for none. In the frame's arena.
        pub fn errorFor(form: *Self, f: *Ui.Frame, comptime path: []const u8, indexes: anytype) error{OutOfMemory}!?[]const u8 {
            const steps = comptime stepsOf(T, path);
            const V = Target(T, steps);
            comptime leafOnly(V, path);
            const idx = indexArray(steps, path, indexes);
            form.sync(f);
            form.prune();
            return form.firstError(f, path, V, ptrAt(T, steps, &form.values, &idx), try pathOf(f.arena, steps, &idx));
        }

        /// A field for the value at `path` (a row index for each `[]`)
        /// in `rect`, labelled `label`: build its control in `control`
        /// on `value`, then `endField`. The path's error, the required
        /// mark and touched come from the form.
        pub fn field(form: *Self, f: *Ui.Frame, comptime path: []const u8, indexes: anytype, rect: Rect, label: []const u8, opts: FieldOptions) error{OutOfMemory}!Bound(Target(T, stepsOf(T, path))) {
            const steps = comptime stepsOf(T, path);
            const V = Target(T, steps);
            comptime leafOnly(V, path);
            const idx = indexArray(steps, path, indexes);
            form.sync(f);
            form.prune();
            const value = ptrAt(T, steps, &form.values, &idx);
            const p = try pathOf(f.arena, steps, &idx);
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
            fld.shown_error = if (message != null and form.shows(fld.state)) message else null;
            return .{ .field = fld, .control = fld.control, .value = value, .path = p };
        }

        /// Ends what `field` started (`fld` is its `Bound`).
        pub fn endField(form: *Self, f: *Ui.Frame, fld: anytype) error{OutOfMemory}!void {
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
            // Nothing built: no field (its path still counts).
            const invalid = own_invalid orelse return;
            const fr = &form.frames[form.cur];
            const a = fr.arena.allocator();
            try fr.fields.append(a, .{ .path = try dupePath(a, fld.path), .control = control, .label = try a.dupe(u8, fld.field.label), .own_invalid = invalid });
        }

        /// Checks everything and shows every error. True when the values
        /// can be used: the form is then `submitting` until `finish`.
        /// False with errors (the first field built with one gets focus:
        /// this frame's fields, else the last frame's) or while a submit
        /// is under way.
        pub fn submit(form: *Self, f: *Ui.Frame) error{OutOfMemory}!bool {
            if (form.submitting) return false;
            form.submitted = true;
            const errs = try form.errors(f);
            if (errs.len == 0) {
                form.submitting = true;
                return true;
            }
            if (f.input != null) for (form.fieldsBuilt()) |b| {
                if (b.control == .none) continue;
                for (errs) |e| if (eqlPath(e.path, b.path)) {
                    f.focus(b.control);
                    return false;
                };
            };
            return false;
        }

        /// The submit `submit` started is over (sent, or refused: then
        /// `setErrors`).
        pub fn finish(form: *Self) void {
            form.submitting = false;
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
        fn sync(form: *Self, f: *const Ui.Frame) void {
            if (f.serial == form.serial) return;
            form.serial = f.serial;
            form.cur ^= 1;
            const fr = &form.frames[form.cur];
            _ = fr.arena.reset(.retain_capacity);
            fr.fields = .empty;
            form.check_cache = null;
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

/// A field a form built (`fieldsBuilt`): what the summary links to.
pub const BuiltField = struct {
    path: []const PathSegment,
    /// The control's focusable region; none when it has none (disabled).
    control: Id,
    label: []const u8,
    /// The control said its value is invalid itself.
    own_invalid: bool,
};

/// A compile error unless `V` is what a field or rule holds.
fn leafOnly(comptime V: type, comptime path: []const u8) void {
    const k = kindOf(V);
    if (k != .text and k != .scalar) @compileError("zui.Form: \"" ++ path ++ "\" is a " ++ @typeName(V) ++ ": a field and its rules hold text or a scalar");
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
/// were built ("Email: Enter an email address..."), each a link (click,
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
                return fm.submitted or x.source == .external;
            }
        }.listed;
        if (!listed(form, e)) continue;
        for (errs[0..k]) |prev| if (listed(form, prev) and eqlPath(prev.path, e.path)) continue :next;
        const at = for (built, 0..) |b, j| {
            if (b.path.len > 0 and eqlPath(b.path, e.path)) break j;
        } else null;
        try items.append(f.arena, if (at) |j| .{
            .text = if (built[j].label.len > 0) try std.fmt.allocPrint(f.arena, "{s}: {s}", .{ built[j].label, e.message }) else e.message,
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

const Parsed = struct { steps: []const Step = &.{}, err: ?[]const u8 = null };

/// `path` read against `S`: its steps, or what's wrong with it. Names
/// joined by dots, `[]` after a list for every row; "" is the whole
/// value.
fn parsePath(comptime S: type, comptime path: []const u8) Parsed {
    comptime {
        var steps: []const Step = &.{};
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
            steps = steps ++ [_]Step{.{ .field = name }};
            while (i < path.len and path[i] == '[') : (i += 2) {
                if (i + 1 >= path.len or path[i + 1] != ']') return .{ .err = "indexes are given at run time: write []" };
                if (kindOf(cur) != .list) return .{ .err = "\"" ++ path[0..i] ++ "\" isn't a list" };
                cur = Elem(cur);
                steps = steps ++ [_]Step{.each};
            }
            if (i == path.len) return .{ .steps = steps };
            if (path[i] != '.') return .{ .err = "a name after []: write [].name" };
            i += 1;
        }
    }
}

/// `path`'s steps; a compile error naming what's wrong.
fn stepsOf(comptime S: type, comptime path: []const u8) []const Step {
    const p = comptime parsePath(S, path);
    if (p.err) |e| @compileError("zui.Form: " ++ e ++ " (in \"" ++ path ++ "\")");
    return p.steps;
}

/// The type a path's steps lead to.
fn Target(comptime S: type, comptime steps: []const Step) type {
    var cur = S;
    for (steps) |s| cur = switch (s) {
        .field => |n| @FieldType(cur, n),
        .each => Elem(cur),
    };
    return cur;
}

/// How many row indexes a path takes.
fn rowCount(comptime steps: []const Step) usize {
    var n: usize = 0;
    for (steps) |s| n += @intFromBool(s == .each);
    return n;
}

/// `indexes` (a tuple of integers) as an array, its count checked
/// against `steps` at compile time.
fn indexArray(comptime steps: []const Step, comptime path: []const u8, indexes: anytype) [rowCount(steps)]usize {
    const n = comptime rowCount(steps);
    if (@typeInfo(@TypeOf(indexes)).@"struct".field_names.len != n)
        @compileError(std.fmt.comptimePrint("zui.Form: \"{s}\" takes {d} row index(es)", .{ path, n }));
    var out: [n]usize = undefined;
    inline for (0..n) |k| out[k] = @intCast(indexes[k]);
    return out;
}

/// The value at `steps` with the rows `idx`, in `v`. A row index past
/// the list's end is the caller's bug (a safety panic).
fn ptrAt(comptime S: type, comptime steps: []const Step, v: *S, idx: []const usize) *Target(S, steps) {
    if (steps.len == 0) return v;
    return switch (steps[0]) {
        .field => |n| ptrAt(@FieldType(S, n), steps[1..], &@field(v, n), idx),
        .each => ptrAt(Elem(S), steps[1..], &v.items[idx[0]], idx[1..]),
    };
}

/// The path `steps` with rows `idx`, in `arena`.
fn pathOf(arena: std.mem.Allocator, comptime steps: []const Step, idx: []const usize) error{OutOfMemory}![]const PathSegment {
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
fn visitRules(comptime S: type, comptime steps: []const Step, v: *const S, arena: std.mem.Allocator, prefix: *std.ArrayList(PathSegment), rules: []const Rule, out: *std.ArrayList(Error)) error{OutOfMemory}!void {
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
const semantics = @import("../core/semantics.zig");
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
