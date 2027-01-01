// SPDX-License-Identifier: MIT

//! A PostScript interpreter of the Level 2 subset pages use (PostScript
//! Language Reference, 3rd edition, chapters 3, 4, 5 and 8), drawing into
//! the PDF reader's items (`content.Item`) and text (`content.Span`), so a
//! page draws, scales and is searched as a PDF page is.
//!
//! The operand, dictionary and execution stacks; names, strings, arrays
//! and dictionaries in a memory of its own; procedures, loops, `stopped`
//! and errors caught by it; the graphics state, paths (arcs as cubics),
//! fills, strokes and clips, images and masks (`image`, `imagemask`,
//! `colorimage`) from strings, procedures and `currentfile` through the
//! PDF reader's filters; fonts: the standard ones drawn with zui's bundled
//! fonts, embedded Type 1 programs read by the PDF reader's Type 1 code at
//! their `eexec`, Type 3 fonts by their procedures; `showpage` ends it.
//!
//! Untrusted programs: no operator reads or writes a file but the program
//! itself (`file`, `run`, `deletefile` are refused); operators run
//! (`max_ops`, loops count every turn), memory made (`max_vm`), stack
//! depths, procedures nested as read, interpreters nested (an image's data
//! procedure, a Type 3 glyph) and every item made are all capped: past
//! them the program ends and what it drew is kept.
//!
//! ponytail: `restore` puts back the graphics state but not memory; Level
//! 3 (shadings, smooth patterns, CID fonts, `setpagedevice` beyond its
//! page size) left out: patterns fill gray; filter parameters (predictors)
//! unread; a binary filter straight on `currentfile` reads the rest of
//! the program; `initclip` lets go only of clips made at its own level.

const std = @import("std");
const scan = @import("scan.zig");
const path = @import("../../render/path.zig");
const Color = @import("../../render/color.zig").Color;
const content = @import("../pdf/content.zig");
const font_mod = @import("../pdf/font.zig");
const type1 = @import("../pdf/type1.zig");
const encodings = @import("../pdf/encodings.zig");
const filters = @import("../pdf/filters.zig");
const ZFont = @import("../../font/Font.zig");
const bundled = @import("../../font/bundled.zig");
const jpeg = @import("../jpeg.zig");

const Transform = path.Transform;
const Point = path.Point;
const Segment = path.Segment;

pub const Limits = struct {
    /// Operators and objects run, every loop turn and nested run counted.
    max_ops: usize = 1 << 24,
    /// Bytes of strings, arrays and dictionaries made.
    max_vm: usize = 64 << 20,
    max_operands: usize = 1 << 16,
    max_dicts: usize = 256,
    max_exec: usize = 4096,
    /// Graphics states saved at once.
    max_saves: usize = 256,
    /// Interpreters running inside an operator (image data, Type 3 glyphs).
    max_nesting: usize = 16,
    /// Procedures inside procedures as they're read.
    max_proc_depth: usize = 256,
    out: content.Limits = .{},
};

/// The program's errors (PLRM 3.11), caught by `stopped`; `Quit` ends it.
const Err = error{ Typecheck, StackUnderflow, StackOverflow, Undefined, Rangecheck, InvalidAccess, Syntax, LimitCheck, InvalidExit, UndefinedResult, InvalidFont, NoCurrentPoint, IOError, InvalidRestore, Stop, Quit, OutOfMemory };

pub const Error = error{OutOfMemory};

const Ref = struct { id: u32, off: u32, len: u32 };

const Val = union(enum) {
    null,
    mark,
    int: i64,
    real: f64,
    boolean: bool,
    name: u32,
    op: Op,
    string: Ref,
    array: Ref,
    dict: u32,
    file: u32,
    save: u32,
    fontid: u32,
    gstate: u32,
};

const Obj = struct {
    v: Val,
    /// Executable.
    x: bool = false,

    fn lit(v: Val) Obj {
        return .{ .v = v };
    }
};

const Key = struct { kind: u8, v: u64 };

const Dict = struct {
    map: std.AutoArrayHashMapUnmanaged(Key, Obj) = .empty,
};

const File = struct {
    s: scan.Scanner,
    closed: bool = false,
    /// A DCT filter's picture: what `image` takes whole.
    picture: ?jpeg.Image = null,
    /// An eexec file: where its encrypted data starts in its parent (file 0).
    eexec_from: ?usize = null,
    eexec_hex: bool = false,
    /// A filter not yet read: its source and parameters, decoded when
    /// first read (the program reads on past `filter` first).
    pending: ?Pending = null,
    /// Filters under it (its source's and theirs): `materialize` goes down the chain.
    depth: u8 = 0,
};

/// Filters on filters at most this deep (security review of #978: each is a frame of `materialize`).
const max_filter_depth = 32;

const Pending = struct {
    src: Obj,
    name: []const u8,
    count: ?i64 = null,
    eod: ?[]const u8 = null,
};

const Frame = union(enum) {
    file: u32,
    proc: struct { r: Ref, i: u32 },
    loop: Obj,
    repeat: struct { n: i64, proc: Obj },
    for_int: struct { cur: i64, inc: i64, limit: i64, proc: Obj },
    for_real: struct { cur: f64, inc: f64, limit: f64, proc: Obj },
    forall: struct { what: Obj, i: u32, proc: Obj },
    stopped,
};

const Base = enum { gray, rgb, cmyk };

const Space = union(enum) {
    gray,
    rgb,
    cmyk,
    indexed: struct { base: Base, hival: u32, lookup: []const u8 },
    /// Separation and DeviceN: `n` tints through `tint` into `base`.
    tinted: struct { base: Base, n: u8, tint: Obj },
    pattern,

    fn comps(s: Space) u8 {
        return switch (s) {
            .gray, .indexed, .pattern => 1,
            .rgb => 3,
            .cmyk => 4,
            .tinted => |t| t.n,
        };
    }
};

const GState = struct {
    ctm: Transform = .identity,
    color: Color = .{ .r = 0, .g = 0, .b = 0 },
    space: Space = .gray,
    width: f32 = 1,
    cap: path.Cap = .butt,
    join: path.Join = .miter,
    miter: f32 = 10,
    dash: []const f32 = &.{},
    dash_phase: f32 = 0,
    /// The current path, in device (page) space.
    path: std.ArrayList(Segment) = .empty,
    cur: ?Point = null,
    start: ?Point = null,
    font: ?u32 = null,
    /// Clips opened (as groups) since this state began.
    opened: usize = 0,
    /// Pushed by `save`, not `gsave`.
    by_save: bool = false,
};

/// A font's glyphs: outlines in ems, glyph space `1 / unit` to an em.
const Face = struct { font: font_mod.Font, unit: f32 };

const Op = enum {
    // Stack.
    pop,
    exch,
    dup,
    copy,
    index,
    roll,
    clear,
    count,
    mark,
    cleartomark,
    counttomark,
    // Arithmetic.
    add,
    sub,
    mul,
    div,
    idiv,
    mod,
    abs,
    neg,
    ceiling,
    floor,
    round,
    truncate,
    sqrt,
    atan,
    cos,
    sin,
    exp,
    ln,
    log,
    rand,
    srand,
    rrand,
    cvi,
    cvr,
    // Relations and bits.
    eq,
    ne,
    gt,
    ge,
    lt,
    le,
    @"and",
    @"or",
    xor,
    not,
    bitshift,
    // Control.
    exec,
    @"if",
    ifelse,
    @"for",
    repeat,
    loop,
    exit,
    stop,
    stopped,
    countexecstack,
    quit,
    // Types.
    type,
    cvlit,
    cvx,
    xcheck,
    executeonly,
    noaccess,
    readonly,
    rcheck,
    wcheck,
    cvn,
    cvs,
    cvrs,
    // Arrays, strings, dictionaries.
    array,
    @"[",
    @"]",
    @"<<",
    @">>",
    length,
    get,
    put,
    getinterval,
    putinterval,
    aload,
    astore,
    forall,
    string,
    dict,
    begin,
    end,
    def,
    load,
    store,
    known,
    where,
    currentdict,
    countdictstack,
    cleardictstack,
    undef,
    maxlength,
    search,
    anchorsearch,
    token,
    bind,
    packedarray,
    setpacking,
    currentpacking,
    // Memory and the rest.
    save,
    restore,
    vmstatus,
    setglobal,
    currentglobal,
    gcheck,
    usertime,
    realtime,
    print,
    @"=",
    @"==",
    pstack,
    stack,
    flush,
    flushfile,
    setuserparams,
    setsystemparams,
    findresource,
    defineresource,
    undefineresource,
    resourcestatus,
    file,
    run,
    deletefile,
    renamefile,
    // Graphics state.
    gsave,
    grestore,
    grestoreall,
    initgraphics,
    setlinewidth,
    currentlinewidth,
    setlinecap,
    currentlinecap,
    setlinejoin,
    currentlinejoin,
    setmiterlimit,
    currentmiterlimit,
    setdash,
    currentdash,
    setflat,
    currentflat,
    setstrokeadjust,
    setoverprint,
    setsmoothness,
    sethalftone,
    setscreen,
    setcolorscreen,
    settransfer,
    setcolortransfer,
    setblackgeneration,
    setundercolorremoval,
    setcolorrendering,
    currenttransfer,
    currentblackgeneration,
    currentundercolorremoval,
    currentcolortransfer,
    currentscreen,
    currenthalftone,
    currentcolorrendering,
    currentsmoothness,
    currentoverprint,
    currentstrokeadjust,
    // Colour.
    setgray,
    currentgray,
    setrgbcolor,
    currentrgbcolor,
    sethsbcolor,
    setcmykcolor,
    currentcmykcolor,
    setcolorspace,
    currentcolorspace,
    setcolor,
    makepattern,
    setpattern,
    // Matrices.
    matrix,
    identmatrix,
    initmatrix,
    defaultmatrix,
    currentmatrix,
    setmatrix,
    translate,
    scale,
    rotate,
    concat,
    concatmatrix,
    transform,
    itransform,
    dtransform,
    idtransform,
    invertmatrix,
    // Paths.
    newpath,
    currentpoint,
    moveto,
    rmoveto,
    lineto,
    rlineto,
    curveto,
    rcurveto,
    arc,
    arcn,
    arct,
    arcto,
    closepath,
    flattenpath,
    reversepath,
    strokepath,
    charpath,
    pathbbox,
    clippath,
    initclip,
    clip,
    eoclip,
    rectclip,
    // Painting.
    fill,
    eofill,
    stroke,
    rectfill,
    rectstroke,
    erasepage,
    showpage,
    copypage,
    image,
    imagemask,
    colorimage,
    shfill,
    setpagedevice,
    currentpagedevice,
    gstate,
    currentgstate,
    setgstate,
    status,
    // Fonts.
    findfont,
    scalefont,
    makefont,
    setfont,
    currentfont,
    rootfont,
    selectfont,
    definefont,
    undefinefont,
    show,
    ashow,
    widthshow,
    awidthshow,
    xshow,
    yshow,
    xyshow,
    kshow,
    glyphshow,
    stringwidth,
    setcachedevice,
    setcachedevice2,
    setcharwidth,
    // Files.
    currentfile,
    read,
    readstring,
    readhexstring,
    readline,
    closefile,
    filter,
    eexec,
    bytesavailable,
};

const black: Color = .{ .r = 0, .g = 0, .b = 0 };

pub const Interp = struct {
    /// Memory made by the program: freed when the run ends.
    vm: std.mem.Allocator,
    /// The page's: what's drawn lives here.
    a: std.mem.Allocator,
    out: *content.Output,
    limits: Limits,

    os: std.ArrayList(Obj) = .empty,
    es: std.ArrayList(Frame) = .empty,
    ds: std.ArrayList(u32) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    name_map: std.StringHashMapUnmanaged(u32) = .empty,
    strings: std.ArrayList([]u8) = .empty,
    arrays: std.ArrayList([]Obj) = .empty,
    dicts: std.ArrayList(Dict) = .empty,
    files: std.ArrayList(File) = .empty,
    faces: std.ArrayList(Face) = .empty,
    /// Review of #1112: an embedded Type 1 face by its CharStrings dictionary, which a re-encoded copy of its font
    /// (every entry but FID) still shares.
    charstring_faces: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    gstates: std.ArrayList(GState) = .empty,
    gs: GState = .{},
    saves: std.ArrayList(GState) = .empty,

    systemdict: u32 = 0,
    userdict: u32 = 0,
    fontdir: u32 = 0,
    errordict: u32 = 0,
    std_enc: Obj = .lit(.null),
    iso_enc: Obj = .lit(.null),
    sans: ?u32 = null,
    mono: ?u32 = null,

    ops: usize = 0,
    used: usize = 0,
    /// Bytes of image pixels put on the page (`limits.out.max_decoded`).
    drawn: usize = 0,
    nested: usize = 0,
    groups: usize = 0,
    rng: u32 = 1,
    char_width: ?[2]f64 = null,
    /// The page's size from `setpagedevice`, in points.
    page_size: ?[2]f32 = null,
    segments: usize = 0,
    span_bytes: usize = 0,
    /// The last error the program met (tests and the curious).
    last_error: ?Err = null,
    /// The last name looked up and not found.
    undefined_name: ?[]const u8 = null,
    /// The last operator that failed.
    failed_op: ?Op = null,

    /// Makes the interpreter over `program` (borrowed). `vm` is freed by
    /// the caller once it's run; `a` keeps what's drawn.
    pub fn init(vm: std.mem.Allocator, a: std.mem.Allocator, out: *content.Output, program: []const u8, limits: Limits) Error!Interp {
        var it: Interp = .{ .vm = vm, .a = a, .out = out, .limits = limits };
        it.setup(program) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable, // the setup's sizes are fixed and small
        };
        return it;
    }

    fn setup(it: *Interp, program: []const u8) Err!void {
        it.systemdict = try it.newDict();
        it.userdict = try it.newDict();
        const globaldict = try it.newDict();
        it.fontdir = try it.newDict();
        it.errordict = try it.newDict();
        const statusdict = try it.newDict();
        const err = try it.newDict();
        inline for (comptime std.enums.values(Op)) |o| {
            try it.defIn(it.systemdict, try it.nameObj(@tagName(o)), .{ .v = .{ .op = o }, .x = true });
        }
        const sd = it.systemdict;
        try it.defIn(sd, try it.nameObj("systemdict"), .lit(.{ .dict = sd }));
        try it.defIn(sd, try it.nameObj("userdict"), .lit(.{ .dict = it.userdict }));
        try it.defIn(sd, try it.nameObj("globaldict"), .lit(.{ .dict = globaldict }));
        try it.defIn(sd, try it.nameObj("statusdict"), .lit(.{ .dict = statusdict }));
        try it.defIn(sd, try it.nameObj("errordict"), .lit(.{ .dict = it.errordict }));
        try it.defIn(sd, try it.nameObj("$error"), .lit(.{ .dict = err }));
        try it.defIn(sd, try it.nameObj("FontDirectory"), .lit(.{ .dict = it.fontdir }));
        try it.defIn(sd, try it.nameObj("GlobalFontDirectory"), .lit(.{ .dict = it.fontdir }));
        try it.defIn(sd, try it.nameObj("true"), .lit(.{ .boolean = true }));
        try it.defIn(sd, try it.nameObj("false"), .lit(.{ .boolean = false }));
        try it.defIn(sd, try it.nameObj("null"), .lit(.null));
        try it.defIn(sd, try it.nameObj("languagelevel"), .lit(.{ .int = 3 }));
        try it.defIn(sd, try it.nameObj("version"), try it.stringObj("3010"));
        try it.defIn(sd, try it.nameObj("product"), try it.stringObj("zui"));
        try it.defIn(sd, try it.nameObj("revision"), .lit(.{ .int = 1 }));
        try it.defIn(sd, try it.nameObj("serialnumber"), .lit(.{ .int = 0 }));
        // Standard and ISO Latin-1 encodings as arrays of names.
        var std_names: [256]?[]const u8 = undefined;
        var iso_names: [256]?[]const u8 = undefined;
        for (0..256) |c| {
            std_names[c] = encodings.name(.standard, @intCast(c));
            iso_names[c] = isoLatin1(@intCast(c));
        }
        it.std_enc = try it.nameArray(&std_names);
        it.iso_enc = try it.nameArray(&iso_names);
        try it.defIn(sd, try it.nameObj("StandardEncoding"), it.std_enc);
        try it.defIn(sd, try it.nameObj("ISOLatin1Encoding"), it.iso_enc);
        try it.ds.appendSlice(it.vm, &.{ sd, globaldict, it.userdict });
        try it.files.append(it.vm, .{ .s = .{ .bytes = program } });
        try it.es.append(it.vm, .{ .file = 0 });
    }

    fn nameArray(it: *Interp, names: *const [256]?[]const u8) Err!Obj {
        const r = try it.newArray(256);
        const arr = it.arrayOf(r);
        for (arr, names) |*o, n| o.* = try it.nameObj(n orelse ".notdef");
        return .lit(.{ .array = r });
    }

    /// Runs the program to its end, its first `showpage`, a `quit`, an
    /// error nothing catches or a limit.
    pub fn runProgram(it: *Interp) Error!void {
        it.exec(0) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
        // Clips still open closed, so the items nest.
        // Every level popped, `save`'s too (grestore stops at those).
        while (it.saves.items.len > 0) it.grestoreOne() catch break;
        it.closeOpened(it.gs.opened) catch return error.OutOfMemory;
    }

    // ---- Memory ----

    fn charge(it: *Interp, n: usize) Err!void {
        it.used +|= n;
        if (it.used > it.limits.max_vm) return error.Quit;
    }

    fn intern(it: *Interp, s: []const u8) Err!u32 {
        if (it.name_map.get(s)) |id| return id;
        try it.charge(s.len + 32);
        const copy = try it.vm.dupe(u8, s);
        const id: u32 = @intCast(it.names.items.len);
        try it.names.append(it.vm, copy);
        try it.name_map.put(it.vm, copy, id);
        return id;
    }

    fn nameObj(it: *Interp, s: []const u8) Err!Obj {
        return .lit(.{ .name = try it.intern(s) });
    }

    fn newDict(it: *Interp) Err!u32 {
        try it.charge(64);
        const id: u32 = @intCast(it.dicts.items.len);
        try it.dicts.append(it.vm, .{});
        return id;
    }

    fn newString(it: *Interp, n: usize) Err!Ref {
        if (n > 1 << 24) return error.LimitCheck;
        try it.charge(n + 16);
        const b = try it.vm.alloc(u8, n);
        @memset(b, 0);
        const id: u32 = @intCast(it.strings.items.len);
        try it.strings.append(it.vm, b);
        return .{ .id = id, .off = 0, .len = @intCast(n) };
    }

    fn stringObj(it: *Interp, s: []const u8) Err!Obj {
        const r = try it.newString(s.len);
        @memcpy(it.bytesOf(r), s);
        return .lit(.{ .string = r });
    }

    fn newArray(it: *Interp, n: usize) Err!Ref {
        if (n > 1 << 20) return error.LimitCheck;
        try it.charge(n * @sizeOf(Obj) + 16);
        const b = try it.vm.alloc(Obj, n);
        @memset(b, .lit(.null));
        const id: u32 = @intCast(it.arrays.items.len);
        try it.arrays.append(it.vm, b);
        return .{ .id = id, .off = 0, .len = @intCast(n) };
    }

    fn bytesOf(it: *Interp, r: Ref) []u8 {
        return it.strings.items[r.id][r.off..][0..r.len];
    }

    fn arrayOf(it: *Interp, r: Ref) []Obj {
        return it.arrays.items[r.id][r.off..][0..r.len];
    }

    fn keyOf(it: *Interp, o: Obj) Err!Key {
        return switch (o.v) {
            .name => |n| .{ .kind = 0, .v = n },
            .string => |r| .{ .kind = 0, .v = try it.intern(it.bytesOf(r)) },
            .int => |v| .{ .kind = 1, .v = @bitCast(v) },
            .real => |v| if (v == @trunc(v) and @abs(v) < 1e18) .{ .kind = 1, .v = @bitCast(@as(i64, @intFromFloat(v))) } else .{ .kind = 2, .v = @bitCast(v) },
            .boolean => |b| .{ .kind = 3, .v = @intFromBool(b) },
            .null => return error.Typecheck,
            .dict => |d| .{ .kind = 4, .v = d },
            .array => |r| .{ .kind = 5, .v = @as(u64, r.id) << 32 | r.off },
            .op => |p| .{ .kind = 6, .v = @backingInt(p) },
            .fontid => |f| .{ .kind = 7, .v = f },
            else => .{ .kind = 8, .v = 0 },
        };
    }

    fn defIn(it: *Interp, d: u32, k: Obj, v: Obj) Err!void {
        const key = try it.keyOf(k);
        const map = &it.dicts.items[d].map;
        if (!map.contains(key)) {
            if (map.count() >= 1 << 20) return error.LimitCheck;
            try it.charge(48);
        }
        try map.put(it.vm, key, v);
    }

    fn getIn(it: *Interp, d: u32, k: Obj) Err!?Obj {
        return it.dicts.items[d].map.get(try it.keyOf(k));
    }

    fn getName(it: *Interp, d: u32, name: []const u8) ?Obj {
        const id = it.name_map.get(name) orelse return null;
        return it.dicts.items[d].map.get(.{ .kind = 0, .v = id });
    }

    fn lookup(it: *Interp, k: Obj) Err!?Obj {
        const key = try it.keyOf(k);
        var i = it.ds.items.len;
        while (i > 0) {
            i -= 1;
            if (it.dicts.items[it.ds.items[i]].map.get(key)) |v| return v;
        }
        return null;
    }

    // ---- Operand stack ----

    fn push(it: *Interp, o: Obj) Err!void {
        if (it.os.items.len >= it.limits.max_operands) return error.StackOverflow;
        try it.os.append(it.vm, o);
    }

    fn pushInt(it: *Interp, v: i64) Err!void {
        return it.push(.lit(.{ .int = v }));
    }

    fn pushReal(it: *Interp, v: f64) Err!void {
        if (!std.math.isFinite(v)) return error.UndefinedResult;
        return it.push(.lit(.{ .real = v }));
    }

    fn pushBool(it: *Interp, v: bool) Err!void {
        return it.push(.lit(.{ .boolean = v }));
    }

    fn pop(it: *Interp) Err!Obj {
        return it.os.pop() orelse error.StackUnderflow;
    }

    fn need(it: *Interp, n: usize) Err!void {
        if (it.os.items.len < n) return error.StackUnderflow;
    }

    fn peek(it: *Interp, depth: usize) Err!*Obj {
        if (it.os.items.len <= depth) return error.StackUnderflow;
        return &it.os.items[it.os.items.len - 1 - depth];
    }

    fn popNum(it: *Interp) Err!f64 {
        const o = try it.pop();
        return switch (o.v) {
            .int => |v| @floatFromInt(v),
            .real => |v| v,
            else => error.Typecheck,
        };
    }

    fn popF(it: *Interp) Err!f32 {
        const v = try it.popNum();
        if (!std.math.isFinite(v) or @abs(v) > 1e15) return error.Rangecheck;
        return @floatCast(v);
    }

    fn popInt(it: *Interp) Err!i64 {
        const o = try it.pop();
        return switch (o.v) {
            .int => |v| v,
            else => error.Typecheck,
        };
    }

    fn popBool(it: *Interp) Err!bool {
        const o = try it.pop();
        return switch (o.v) {
            .boolean => |v| v,
            else => error.Typecheck,
        };
    }

    fn popString(it: *Interp) Err!Ref {
        const o = try it.pop();
        return switch (o.v) {
            .string => |r| r,
            else => error.Typecheck,
        };
    }

    fn popArray(it: *Interp) Err!Ref {
        const o = try it.pop();
        return switch (o.v) {
            .array => |r| r,
            else => error.Typecheck,
        };
    }

    fn popDict(it: *Interp) Err!u32 {
        const o = try it.pop();
        return switch (o.v) {
            .dict => |d| d,
            else => error.Typecheck,
        };
    }

    fn popProc(it: *Interp) Err!Obj {
        const o = try it.pop();
        if (o.v != .array) return error.Typecheck;
        return o;
    }

    fn numOf(o: Obj) ?f64 {
        return switch (o.v) {
            .int => |v| @floatFromInt(v),
            .real => |v| v,
            else => null,
        };
    }

    /// A matrix operand: an array of six numbers.
    fn matrixOf(it: *Interp, r: Ref) Err!Transform {
        const a = it.arrayOf(r);
        if (a.len != 6) return error.Rangecheck;
        var v: [6]f32 = undefined;
        for (&v, a) |*x, o| {
            const n = numOf(o) orelse return error.Typecheck;
            if (!std.math.isFinite(n) or @abs(n) > 1e15) return error.Rangecheck;
            x.* = @floatCast(n);
        }
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }

    fn putMatrix(it: *Interp, r: Ref, t: Transform) Err!void {
        const a = it.arrayOf(r);
        if (a.len != 6) return error.Rangecheck;
        for (a, [_]f32{ t.a, t.b, t.c, t.d, t.e, t.f }) |*o, v| o.* = .lit(.{ .real = v });
    }

    fn newMatrix(it: *Interp, t: Transform) Err!Obj {
        const r = try it.newArray(6);
        try it.putMatrix(r, t);
        return .lit(.{ .array = r });
    }

    // ---- Execution ----

    /// Review of #1112: an operator going over `n` bytes or elements (a comparison, a search, a copy) counted
    /// as an operation each 64 of them, so a loop of them on big strings ends at `max_ops` too.
    fn work(it: *Interp, n: usize) Err!void {
        it.ops +|= n >> 6;
        if (it.ops > it.limits.max_ops) return error.Quit;
    }

    /// `n` elements gone over (operands, entries, segments): an operation each four.
    fn workItems(it: *Interp, n: usize) Err!void {
        return it.work(n *| 16);
    }

    fn tick(it: *Interp) Err!void {
        it.ops += 1;
        if (it.ops > it.limits.max_ops) return error.Quit;
    }

    fn pushFrame(it: *Interp, f: Frame) Err!void {
        if (it.es.items.len >= it.limits.max_exec) return error.LimitCheck;
        try it.es.append(it.vm, f);
    }

    /// Runs until the execution stack is back to `base` frames.
    fn exec(it: *Interp, base: usize) Err!void {
        while (it.es.items.len > base) {
            it.step() catch |e| switch (e) {
                error.OutOfMemory, error.Quit => return e,
                else => try it.recover(e, base),
            };
        }
    }

    /// An error: back to the innermost `stopped` above `base`, true
    /// pushed; none, the error goes on out.
    fn recover(it: *Interp, e: Err, base: usize) Err!void {
        it.last_error = e;
        var i = it.es.items.len;
        while (i > base) {
            i -= 1;
            if (it.es.items[i] == .stopped) {
                it.es.shrinkRetainingCapacity(i);
                return it.pushBool(true);
            }
        }
        return e;
    }

    fn step(it: *Interp) Err!void {
        try it.tick();
        const top = &it.es.items[it.es.items.len - 1];
        switch (top.*) {
            .file => |id| {
                try it.materialize(id);
                const f = &it.files.items[id];
                if (f.closed) {
                    _ = it.es.pop();
                    return;
                }
                const tok = f.s.next(it.vm) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        _ = it.es.pop();
                        return error.Syntax;
                    },
                } orelse {
                    _ = it.es.pop();
                    return;
                };
                try it.token(id, tok);
            },
            .proc => |*p| {
                if (p.i >= p.r.len) {
                    _ = it.es.pop();
                    return;
                }
                const o = it.arrays.items[p.r.id][p.r.off + p.i];
                p.i += 1;
                // The last object: its frame goes first, so a procedure
                // calling itself last doesn't grow the stack.
                if (p.i == p.r.len) _ = it.es.pop();
                if (o.x and o.v != .array and o.v != .string) return it.execObj(o, 0);
                return it.push(o);
            },
            .loop => |proc| return it.call(proc),
            .repeat => |*r| {
                if (r.n <= 0) {
                    _ = it.es.pop();
                    return;
                }
                r.n -= 1;
                return it.call(r.proc);
            },
            .for_int => |*f| {
                if ((f.inc >= 0 and f.cur > f.limit) or (f.inc < 0 and f.cur < f.limit)) {
                    _ = it.es.pop();
                    return;
                }
                const v = f.cur;
                const proc = f.proc;
                f.cur = std.math.add(i64, f.cur, f.inc) catch {
                    // Past an i64: this turn is the last.
                    f.inc = 0;
                    f.cur = 1;
                    f.limit = 0;
                    try it.pushInt(v);
                    return it.call(proc);
                };
                try it.pushInt(v);
                return it.call(proc);
            },
            .for_real => |*f| {
                if ((f.inc >= 0 and f.cur > f.limit) or (f.inc < 0 and f.cur < f.limit)) {
                    _ = it.es.pop();
                    return;
                }
                const v = f.cur;
                f.cur += f.inc;
                const proc = f.proc;
                try it.pushReal(v);
                return it.call(proc);
            },
            .forall => |*f| return it.forallStep(f),
            .stopped => {
                _ = it.es.pop();
                return it.pushBool(false);
            },
        }
    }

    fn forallStep(it: *Interp, f: anytype) Err!void {
        const proc = f.proc;
        switch (f.what.v) {
            .array => |r| {
                if (f.i >= r.len) {
                    _ = it.es.pop();
                    return;
                }
                const o = it.arrays.items[r.id][r.off + f.i];
                f.i += 1;
                try it.push(o);
            },
            .string => |r| {
                if (f.i >= r.len) {
                    _ = it.es.pop();
                    return;
                }
                const b = it.strings.items[r.id][r.off + f.i];
                f.i += 1;
                try it.pushInt(b);
            },
            .dict => |d| {
                const map = &it.dicts.items[d].map;
                if (f.i >= map.count()) {
                    _ = it.es.pop();
                    return;
                }
                const k = map.keys()[f.i];
                const v = map.values()[f.i];
                f.i += 1;
                try it.push(try it.keyObj(k));
                try it.push(v);
            },
            else => {
                _ = it.es.pop();
                return error.Typecheck;
            },
        }
        return it.call(proc);
    }

    fn keyObj(it: *Interp, k: Key) Err!Obj {
        _ = it;
        return switch (k.kind) {
            0 => .lit(.{ .name = @intCast(k.v) }),
            1 => .lit(.{ .int = @bitCast(k.v) }),
            2 => .lit(.{ .real = @bitCast(k.v) }),
            3 => .lit(.{ .boolean = k.v != 0 }),
            4 => .lit(.{ .dict = @intCast(k.v) }),
            6 => .{ .v = .{ .op = @fromBackingInt(@intCast(k.v)) }, .x = true },
            7 => .lit(.{ .fontid = @intCast(k.v) }),
            else => .lit(.null),
        };
    }

    /// Runs `proc` (an executable array, or anything else as `exec` does).
    fn call(it: *Interp, proc: Obj) Err!void {
        if (proc.v == .array and proc.x) {
            if (proc.v.array.len == 0) return;
            return it.pushFrame(.{ .proc = .{ .r = proc.v.array, .i = 0 } });
        }
        return it.execObj(proc, 0);
    }

    /// Runs `proc` to its end now, from inside an operator.
    fn callNow(it: *Interp, proc: Obj) Err!void {
        if (it.nested >= it.limits.max_nesting) return error.LimitCheck;
        it.nested += 1;
        defer it.nested -= 1;
        const base = it.es.items.len;
        // Review of #1112: a procedure failing leaves none of its frames to run on after the operator's fallback.
        errdefer it.es.shrinkRetainingCapacity(@min(base, it.es.items.len));
        try it.call(proc);
        try it.exec(base);
    }

    /// An object executed: a name looked up, an operator run, a procedure
    /// called, anything literal pushed.
    fn execObj(it: *Interp, o: Obj, depth: usize) Err!void {
        if (!o.x) return it.push(o);
        switch (o.v) {
            .name => |n| {
                const v = try it.lookup(o) orelse {
                    it.undefined_name = it.names.items[n];
                    return error.Undefined;
                };
                if (depth > 32) return error.LimitCheck;
                if (v.x and v.v == .array) return it.call(v);
                return it.execObj(v, depth + 1);
            },
            .op => |p| {
                // An operator failing leaves its operands as they were
                // (PLRM 3.11): the top ones kept and put back.
                const before = it.os.items.len;
                const k = @min(before, 12);
                var kept: [12]Obj = undefined;
                @memcpy(kept[0..k], it.os.items[before - k ..]);
                it.runOp(p) catch |e| {
                    it.failed_op = p;
                    if (e != error.OutOfMemory and it.os.items.len >= before - k) {
                        it.os.shrinkRetainingCapacity(before - k);
                        it.os.appendSliceAssumeCapacity(kept[0..k]);
                    }
                    return e;
                };
            },
            .array => return it.call(o),
            .string => |r| {
                const id: u32 = @intCast(it.files.items.len);
                try it.files.append(it.vm, .{ .s = .{ .bytes = it.bytesOf(r) } });
                return it.pushFrame(.{ .file = id });
            },
            .file => |id| return it.pushFrame(.{ .file = id }),
            .null => {},
            else => return it.push(o),
        }
    }

    /// A token read from file `id`.
    fn token(it: *Interp, id: u32, tok: scan.Token) Err!void {
        switch (tok) {
            .int => |v| {
                it.files.items[id].s.skipOneSpace();
                return it.pushInt(v);
            },
            .real => |v| {
                it.files.items[id].s.skipOneSpace();
                return it.pushReal(v);
            },
            .string => |s| {
                const o = try it.stringObj(s);
                it.vm.free(s);
                return it.push(o);
            },
            .literal => |n| {
                it.files.items[id].s.skipOneSpace();
                return it.push(try it.nameObj(n));
            },
            .immediate => |n| {
                it.files.items[id].s.skipOneSpace();
                return it.push(try it.lookup(try it.nameObj(n)) orelse return error.Undefined);
            },
            .name => |n| {
                const o: Obj = .{ .v = .{ .name = try it.intern(n) }, .x = true };
                if (!(n.len == 1 and (n[0] == '[' or n[0] == ']')) and !std.mem.eql(u8, n, "<<") and !std.mem.eql(u8, n, ">>")) it.files.items[id].s.skipOneSpace();
                return it.execObj(o, 0);
            },
            .open_proc => return it.push(try it.readProc(id)),
            .close_proc => return error.Syntax,
        }
    }

    /// A procedure's body read from file `id`, up to its `}`.
    fn readProc(it: *Interp, id: u32) Err!Obj {
        var stack: std.ArrayList(std.ArrayList(Obj)) = .empty;
        defer {
            for (stack.items) |*l| l.deinit(it.vm);
            stack.deinit(it.vm);
        }
        try stack.append(it.vm, .empty);
        while (true) {
            try it.tick();
            const s = &it.files.items[id].s;
            const tok = s.next(it.vm) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Syntax,
            } orelse return error.Syntax;
            const top = &stack.items[stack.items.len - 1];
            switch (tok) {
                .int => |v| try top.append(it.vm, .lit(.{ .int = v })),
                .real => |v| try top.append(it.vm, .lit(.{ .real = v })),
                .string => |b| {
                    const o = try it.stringObj(b);
                    it.vm.free(b);
                    try top.append(it.vm, o);
                },
                .literal => |n| try top.append(it.vm, try it.nameObj(n)),
                .immediate => |n| try top.append(it.vm, try it.lookup(try it.nameObj(n)) orelse return error.Undefined),
                .name => |n| try top.append(it.vm, .{ .v = .{ .name = try it.intern(n) }, .x = true }),
                .open_proc => {
                    if (stack.items.len >= it.limits.max_proc_depth) return error.LimitCheck;
                    try stack.append(it.vm, .empty);
                },
                .close_proc => {
                    var body = stack.pop().?;
                    defer body.deinit(it.vm);
                    const r = try it.newArray(body.items.len);
                    @memcpy(it.arrayOf(r), body.items);
                    const proc: Obj = .{ .v = .{ .array = r }, .x = true };
                    if (stack.items.len == 0) return proc;
                    try stack.items[stack.items.len - 1].append(it.vm, proc);
                },
            }
        }
    }

    /// The innermost file being read: what `currentfile` names.
    fn currentFile(it: *Interp) u32 {
        var i = it.es.items.len;
        while (i > 0) {
            i -= 1;
            if (it.es.items[i] == .file) return it.es.items[i].file;
        }
        return 0;
    }

    // ---- Operators ----

    fn runOp(it: *Interp, p: Op) Err!void {
        switch (p) {
            .pop => _ = try it.pop(),
            .exch => {
                try it.need(2);
                const n = it.os.items.len;
                std.mem.swap(Obj, &it.os.items[n - 1], &it.os.items[n - 2]);
            },
            .dup => try it.push((try it.peek(0)).*),
            .copy => try it.copyOp(),
            .index => {
                const n = try it.popInt();
                if (n < 0) return error.Rangecheck;
                try it.push((try it.peek(@intCast(@min(n, 1 << 30)))).*);
            },
            .roll => {
                const j = try it.popInt();
                const n = try it.popInt();
                if (n < 0) return error.Rangecheck;
                if (n > it.os.items.len) return error.StackUnderflow;
                if (n == 0) return;
                try it.workItems(@intCast(n));
                const k: usize = @intCast(@mod(j, n));
                const top = it.os.items[it.os.items.len - @as(usize, @intCast(n)) ..];
                std.mem.rotate(Obj, top, top.len - k);
            },
            .clear => it.os.clearRetainingCapacity(),
            .count => try it.pushInt(@intCast(it.os.items.len)),
            .mark, .@"[", .@"<<" => try it.push(.lit(.mark)),
            .cleartomark => {
                const n = try it.toMark();
                it.os.shrinkRetainingCapacity(it.os.items.len - n - 1);
            },
            .counttomark => try it.pushInt(@intCast(try it.toMark())),
            .add, .sub, .mul => try it.arith(p),
            .div => {
                const b = try it.popNum();
                const a = try it.popNum();
                if (b == 0) return error.UndefinedResult;
                try it.pushReal(a / b);
            },
            .idiv, .mod => {
                const b = try it.popInt();
                const a = try it.popInt();
                if (b == 0) return error.UndefinedResult;
                if (a == std.math.minInt(i64) and b == -1) return error.UndefinedResult;
                try it.pushInt(if (p == .idiv) @divTrunc(a, b) else @rem(a, b));
            },
            .abs, .neg, .ceiling, .floor, .round, .truncate => {
                const o = try it.pop();
                switch (o.v) {
                    .int => |v| try it.pushInt(switch (p) {
                        .abs => if (v == std.math.minInt(i64)) return error.UndefinedResult else @intCast(@abs(v)),
                        .neg => std.math.negate(v) catch return error.UndefinedResult,
                        else => v,
                    }),
                    .real => |v| try it.pushReal(switch (p) {
                        .abs => @abs(v),
                        .neg => -v,
                        .ceiling => @ceil(v),
                        .floor => @floor(v),
                        .round => @floor(v + 0.5),
                        else => @trunc(v),
                    }),
                    else => return error.Typecheck,
                }
            },
            .sqrt => {
                const v = try it.popNum();
                if (v < 0) return error.Rangecheck;
                try it.pushReal(@sqrt(v));
            },
            .atan => {
                const den = try it.popNum();
                const num = try it.popNum();
                if (num == 0 and den == 0) return error.UndefinedResult;
                var deg = std.math.atan2(num, den) * 180 / std.math.pi;
                if (deg < 0) deg += 360;
                try it.pushReal(deg);
            },
            .cos => try it.pushReal(@cos(try it.popNum() * std.math.pi / 180)),
            .sin => try it.pushReal(@sin(try it.popNum() * std.math.pi / 180)),
            .exp => {
                const e = try it.popNum();
                const b = try it.popNum();
                try it.pushReal(std.math.pow(f64, b, e));
            },
            .ln, .log => {
                const v = try it.popNum();
                if (v <= 0) return error.Rangecheck;
                try it.pushReal(if (p == .ln) @log(v) else @log10(v));
            },
            .rand => {
                it.rng = it.rng *% 1103515245 +% 12345;
                try it.pushInt(@intCast(it.rng >> 1));
            },
            .srand => it.rng = @truncate(@as(u64, @bitCast(try it.popInt()))),
            .rrand => try it.pushInt(@intCast(it.rng)),
            .cvi => {
                const o = try it.pop();
                const v: f64 = switch (o.v) {
                    .int => |v| return it.pushInt(v),
                    .real => |v| v,
                    .string => |r| std.fmt.parseFloat(f64, std.mem.trim(u8, it.bytesOf(r), " \t\r\n")) catch return error.Typecheck,
                    else => return error.Typecheck,
                };
                if (!std.math.isFinite(v) or @abs(v) > 9e18) return error.Rangecheck;
                try it.pushInt(@intFromFloat(@trunc(v)));
            },
            .cvr => {
                const o = try it.pop();
                try it.pushReal(switch (o.v) {
                    .int => |v| @floatFromInt(v),
                    .real => |v| v,
                    .string => |r| std.fmt.parseFloat(f64, std.mem.trim(u8, it.bytesOf(r), " \t\r\n")) catch return error.Typecheck,
                    else => return error.Typecheck,
                });
            },
            .eq, .ne => {
                const b = try it.pop();
                const a = try it.pop();
                try it.work(it.lenOf(a) +| it.lenOf(b));
                const e = it.equal(a, b);
                try it.pushBool(if (p == .eq) e else !e);
            },
            .gt, .ge, .lt, .le => {
                const b = try it.pop();
                const a = try it.pop();
                const order: std.math.Order = blk: {
                    if (numOf(a)) |x| if (numOf(b)) |y| break :blk std.math.order(x, y);
                    if (a.v == .string and b.v == .string) {
                        try it.work(@as(usize, a.v.string.len) +| b.v.string.len);
                        break :blk std.mem.order(u8, it.bytesOf(a.v.string), it.bytesOf(b.v.string));
                    }
                    return error.Typecheck;
                };
                try it.pushBool(switch (p) {
                    .gt => order == .gt,
                    .ge => order != .lt,
                    .lt => order == .lt,
                    else => order != .gt,
                });
            },
            .@"and", .@"or", .xor => {
                const b = try it.pop();
                const a = try it.pop();
                if (a.v == .boolean and b.v == .boolean) {
                    try it.pushBool(switch (p) {
                        .@"and" => a.v.boolean and b.v.boolean,
                        .@"or" => a.v.boolean or b.v.boolean,
                        else => a.v.boolean != b.v.boolean,
                    });
                } else if (a.v == .int and b.v == .int) {
                    try it.pushInt(switch (p) {
                        .@"and" => a.v.int & b.v.int,
                        .@"or" => a.v.int | b.v.int,
                        else => a.v.int ^ b.v.int,
                    });
                } else return error.Typecheck;
            },
            .not => {
                const a = try it.pop();
                switch (a.v) {
                    .boolean => |v| try it.pushBool(!v),
                    .int => |v| try it.pushInt(~v),
                    else => return error.Typecheck,
                }
            },
            .bitshift => {
                const s = try it.popInt();
                const v = try it.popInt();
                const u: u32 = @truncate(@as(u64, @bitCast(v)));
                const r: u32 = if (s >= 32 or s <= -32) 0 else if (s >= 0) u << @intCast(s) else u >> @intCast(-s);
                try it.pushInt(@as(i32, @bitCast(r)));
            },
            .exec => {
                // Review of #1112: `exec` of the `exec` operator runs here, on the native stack: nested at most
                // `max_nesting` deep, as `callNow` is.
                if (it.nested >= it.limits.max_nesting) return error.LimitCheck;
                it.nested += 1;
                defer it.nested -= 1;
                try it.execObj(try it.pop(), 0);
            },
            .@"if" => {
                const proc = try it.popProc();
                if (try it.popBool()) try it.call(proc);
            },
            .ifelse => {
                const no = try it.popProc();
                const yes = try it.popProc();
                try it.call(if (try it.popBool()) yes else no);
            },
            .@"for" => {
                const proc = try it.popProc();
                const limit = try it.pop();
                const inc = try it.pop();
                const init_ = try it.pop();
                if (init_.v == .int and inc.v == .int and limit.v == .int) {
                    try it.pushFrame(.{ .for_int = .{ .cur = init_.v.int, .inc = inc.v.int, .limit = limit.v.int, .proc = proc } });
                } else {
                    const first = numOf(init_) orelse return error.Typecheck;
                    const d = numOf(inc) orelse return error.Typecheck;
                    const l = numOf(limit) orelse return error.Typecheck;
                    if (!std.math.isFinite(first) or !std.math.isFinite(d) or !std.math.isFinite(l)) return error.Rangecheck;
                    try it.pushFrame(.{ .for_real = .{ .cur = first, .inc = d, .limit = l, .proc = proc } });
                }
            },
            .repeat => {
                const proc = try it.popProc();
                const n = try it.popInt();
                if (n < 0) return error.Rangecheck;
                try it.pushFrame(.{ .repeat = .{ .n = n, .proc = proc } });
            },
            .loop => try it.pushFrame(.{ .loop = try it.popProc() }),
            .exit => {
                var i = it.es.items.len;
                while (i > 0) {
                    i -= 1;
                    switch (it.es.items[i]) {
                        .loop, .repeat, .for_int, .for_real, .forall => {
                            it.es.shrinkRetainingCapacity(i);
                            return;
                        },
                        .stopped, .file => return error.InvalidExit,
                        else => {},
                    }
                }
                return error.InvalidExit;
            },
            .stop => return error.Stop,
            .stopped => {
                // Review of #1112: `stopped` of an operator runs it here, on the native stack, as `exec` does.
                if (it.nested >= it.limits.max_nesting) return error.LimitCheck;
                it.nested += 1;
                defer it.nested -= 1;
                const o = try it.pop();
                try it.pushFrame(.stopped);
                try it.execObj(o, 0);
            },
            .countexecstack => try it.pushInt(@intCast(it.es.items.len)),
            .quit => return error.Quit,
            .type => {
                const o = try it.pop();
                try it.push(.{ .v = .{ .name = try it.intern(switch (o.v) {
                    .null => "nulltype",
                    .mark => "marktype",
                    .int => "integertype",
                    .real => "realtype",
                    .boolean => "booleantype",
                    .name => "nametype",
                    .op => "operatortype",
                    .string => "stringtype",
                    .array => "arraytype",
                    .dict => "dicttype",
                    .file => "filetype",
                    .save => "savetype",
                    .fontid => "fonttype",
                    .gstate => "gstatetype",
                }) }, .x = true });
            },
            .cvlit => (try it.peek(0)).x = false,
            .cvx => (try it.peek(0)).x = true,
            .xcheck => try it.pushBool((try it.pop()).x),
            .executeonly, .noaccess, .readonly => _ = try it.peek(0),
            .rcheck, .wcheck => {
                _ = try it.pop();
                try it.pushBool(true);
            },
            .cvn => {
                const o = try it.pop();
                if (o.v != .string) return error.Typecheck;
                try it.push(.{ .v = .{ .name = try it.intern(it.bytesOf(o.v.string)) }, .x = o.x });
            },
            .cvs => try it.cvs(null),
            .cvrs => {
                const r = try it.popString();
                const radix = try it.popInt();
                if (radix < 2 or radix > 36) return error.Rangecheck;
                try it.push(.lit(.{ .string = r }));
                try it.cvs(@intCast(radix));
            },
            .array => {
                const n = try it.popInt();
                if (n < 0) return error.Rangecheck;
                try it.push(.lit(.{ .array = try it.newArray(@intCast(@min(n, 1 << 21))) }));
            },
            .@"]" => {
                const n = try it.toMark();
                const r = try it.newArray(n);
                @memcpy(it.arrayOf(r), it.os.items[it.os.items.len - n ..]);
                it.os.shrinkRetainingCapacity(it.os.items.len - n - 1);
                try it.push(.lit(.{ .array = r }));
            },
            .@">>" => {
                const n = try it.toMark();
                if (n % 2 != 0) return error.Rangecheck;
                const d = try it.newDict();
                const items = it.os.items[it.os.items.len - n ..];
                var i: usize = 0;
                while (i < n) : (i += 2) try it.defIn(d, items[i], items[i + 1]);
                it.os.shrinkRetainingCapacity(it.os.items.len - n - 1);
                try it.push(.lit(.{ .dict = d }));
            },
            .length => {
                const o = try it.pop();
                try it.pushInt(switch (o.v) {
                    .string, .array => |r| r.len,
                    .dict => |d| @intCast(it.dicts.items[d].map.count()),
                    .name => |n| @intCast(it.names.items[n].len),
                    else => return error.Typecheck,
                });
            },
            .get => try it.get(),
            .put => try it.put(),
            .getinterval => {
                const n = try it.popInt();
                const i = try it.popInt();
                const o = try it.pop();
                switch (o.v) {
                    .string, .array => |r| {
                        if (i < 0 or n < 0 or i > r.len or n > r.len - i) return error.Rangecheck;
                        const sub: Ref = .{ .id = r.id, .off = r.off + @as(u32, @intCast(i)), .len = @intCast(n) };
                        try it.push(.{ .v = if (o.v == .string) .{ .string = sub } else .{ .array = sub }, .x = o.x });
                    },
                    else => return error.Typecheck,
                }
            },
            .putinterval => {
                const src = try it.pop();
                const i = try it.popInt();
                const dst = try it.pop();
                if (i < 0) return error.Rangecheck;
                switch (dst.v) {
                    .string => |r| {
                        if (src.v != .string) return error.Typecheck;
                        const s = it.bytesOf(src.v.string);
                        if (i > r.len or s.len > r.len - @as(usize, @intCast(i))) return error.Rangecheck;
                        try it.work(s.len);
                        std.mem.copyForwards(u8, it.bytesOf(r)[@intCast(i)..], s);
                    },
                    .array => |r| {
                        if (src.v != .array) return error.Typecheck;
                        const s = it.arrayOf(src.v.array);
                        if (i > r.len or s.len > r.len - @as(usize, @intCast(i))) return error.Rangecheck;
                        try it.work(s.len *| @sizeOf(Obj));
                        std.mem.copyForwards(Obj, it.arrayOf(r)[@intCast(i)..], s);
                    },
                    else => return error.Typecheck,
                }
            },
            .aload => {
                const o = try it.pop();
                if (o.v != .array) return error.Typecheck;
                try it.workItems(o.v.array.len);
                for (it.arrayOf(o.v.array)) |e| try it.push(e);
                try it.push(o);
            },
            .astore => {
                const o = try it.pop();
                if (o.v != .array) return error.Typecheck;
                const arr = it.arrayOf(o.v.array);
                try it.need(arr.len);
                try it.workItems(arr.len);
                @memcpy(arr, it.os.items[it.os.items.len - arr.len ..]);
                it.os.shrinkRetainingCapacity(it.os.items.len - arr.len);
                try it.push(o);
            },
            .forall => {
                const proc = try it.popProc();
                const what = try it.pop();
                switch (what.v) {
                    .array, .string, .dict => try it.pushFrame(.{ .forall = .{ .what = what, .i = 0, .proc = proc } }),
                    else => return error.Typecheck,
                }
            },
            .string => {
                const n = try it.popInt();
                if (n < 0) return error.Rangecheck;
                try it.push(.lit(.{ .string = try it.newString(@intCast(@min(n, 1 << 25))) }));
            },
            .dict => {
                _ = try it.popInt();
                try it.push(.lit(.{ .dict = try it.newDict() }));
            },
            .begin => {
                const d = try it.popDict();
                if (it.ds.items.len >= it.limits.max_dicts) return error.LimitCheck;
                try it.ds.append(it.vm, d);
            },
            .end => {
                if (it.ds.items.len <= 3) return error.InvalidAccess;
                _ = it.ds.pop();
            },
            .def => {
                const v = try it.pop();
                const k = try it.pop();
                try it.defIn(it.ds.items[it.ds.items.len - 1], k, v);
            },
            .load => {
                const k = try it.pop();
                try it.push(try it.lookup(k) orelse return error.Undefined);
            },
            .store => {
                const v = try it.pop();
                const k = try it.pop();
                const key = try it.keyOf(k);
                var i = it.ds.items.len;
                while (i > 0) {
                    i -= 1;
                    const d = it.ds.items[i];
                    if (it.dicts.items[d].map.getPtr(key)) |slot| {
                        slot.* = v;
                        return;
                    }
                }
                try it.defIn(it.ds.items[it.ds.items.len - 1], k, v);
            },
            .known => {
                const k = try it.pop();
                const d = try it.popDict();
                try it.pushBool(try it.getIn(d, k) != null);
            },
            .where => {
                const k = try it.pop();
                const key = try it.keyOf(k);
                var i = it.ds.items.len;
                while (i > 0) {
                    i -= 1;
                    const d = it.ds.items[i];
                    if (it.dicts.items[d].map.contains(key)) {
                        try it.push(.lit(.{ .dict = d }));
                        return it.pushBool(true);
                    }
                }
                try it.pushBool(false);
            },
            .currentdict => try it.push(.lit(.{ .dict = it.ds.items[it.ds.items.len - 1] })),
            .countdictstack => try it.pushInt(@intCast(it.ds.items.len)),
            .cleardictstack => it.ds.shrinkRetainingCapacity(3),
            .undef => {
                const k = try it.pop();
                const d = try it.popDict();
                _ = it.dicts.items[d].map.orderedRemove(try it.keyOf(k));
            },
            .maxlength => {
                const d = try it.popDict();
                try it.pushInt(@intCast(it.dicts.items[d].map.count() + 16));
            },
            .search, .anchorsearch => {
                const seek = try it.popString();
                const o = try it.pop();
                if (o.v != .string) return error.Typecheck;
                const s = it.bytesOf(o.v.string);
                const k = it.bytesOf(seek);
                // A search may compare much of the pattern at each place.
                try it.work(if (p == .anchorsearch) k.len else s.len *| @max(1, k.len));
                const at: ?usize = if (p == .anchorsearch) (if (std.mem.startsWith(u8, s, k)) 0 else null) else std.mem.indexOf(u8, s, k);
                if (at) |i| {
                    const r = o.v.string;
                    const post: Ref = .{ .id = r.id, .off = r.off + @as(u32, @intCast(i + k.len)), .len = r.len - @as(u32, @intCast(i + k.len)) };
                    const match: Ref = .{ .id = r.id, .off = r.off + @as(u32, @intCast(i)), .len = @intCast(k.len) };
                    const pre: Ref = .{ .id = r.id, .off = r.off, .len = @intCast(i) };
                    try it.push(.lit(.{ .string = post }));
                    try it.push(.lit(.{ .string = match }));
                    if (p == .search) try it.push(.lit(.{ .string = pre }));
                    try it.pushBool(true);
                } else {
                    try it.push(o);
                    try it.pushBool(false);
                }
            },
            .token => try it.tokenOp(),
            .bind => try it.bind(try it.peek(0), 0),
            .packedarray => {
                const n = try it.popInt();
                if (n < 0 or n > it.os.items.len) return error.Rangecheck;
                const r = try it.newArray(@intCast(n));
                @memcpy(it.arrayOf(r), it.os.items[it.os.items.len - @as(usize, @intCast(n)) ..]);
                it.os.shrinkRetainingCapacity(it.os.items.len - @as(usize, @intCast(n)));
                try it.push(.lit(.{ .array = r }));
            },
            .setpacking, .setglobal => _ = try it.popBool(),
            .currentpacking, .currentglobal => try it.pushBool(false),
            .gcheck => {
                // Simple objects are global; composite ones all live in local memory here.
                const o = try it.pop();
                try it.pushBool(switch (o.v) {
                    .string, .array, .dict, .file, .gstate => false,
                    else => true,
                });
            },
            .save => {
                try it.gsave(true);
                try it.push(.lit(.{ .save = @intCast(it.saves.items.len) }));
            },
            .restore => {
                const o = try it.pop();
                if (o.v != .save) return error.Typecheck;
                if (o.v.save == 0 or o.v.save > it.saves.items.len) return error.InvalidRestore;
                while (it.saves.items.len >= o.v.save) try it.grestoreOne();
            },
            .vmstatus => {
                try it.pushInt(0);
                try it.pushInt(@intCast(it.used));
                try it.pushInt(@intCast(it.limits.max_vm));
            },
            .usertime, .realtime => try it.pushInt(@intCast(it.ops / 1000)),
            .print, .@"=", .@"==" => _ = try it.pop(),
            .pstack, .stack, .flush => {},
            .flushfile, .closefile => {
                const o = try it.pop();
                if (o.v != .file) return error.Typecheck;
                if (p == .closefile) try it.closeFile(o.v.file);
            },
            .setuserparams, .setsystemparams => _ = try it.popDict(),
            .findresource => {
                const cat = try it.pop();
                const key = try it.pop();
                const c = if (cat.v == .name) it.names.items[cat.v.name] else return error.Typecheck;
                if (std.mem.eql(u8, c, "Font")) {
                    try it.push(key);
                    return it.findfont();
                }
                if (std.mem.eql(u8, c, "Encoding") and key.v == .name) {
                    const n = it.names.items[key.v.name];
                    if (std.mem.eql(u8, n, "StandardEncoding")) return it.push(it.std_enc);
                    if (std.mem.eql(u8, n, "ISOLatin1Encoding")) return it.push(it.iso_enc);
                }
                if (std.mem.eql(u8, c, "ProcSet") or std.mem.eql(u8, c, "Category")) {
                    if (try it.getIn(it.userdict, key)) |v| return it.push(v);
                }
                return error.Undefined;
            },
            .defineresource => {
                const cat = try it.pop();
                const inst = try it.pop();
                const key = try it.pop();
                if (cat.v == .name and std.mem.eql(u8, it.names.items[cat.v.name], "Font")) {
                    try it.push(key);
                    try it.push(inst);
                    return it.definefont();
                }
                try it.defIn(it.userdict, key, inst);
                try it.push(inst);
            },
            .undefineresource => {
                _ = try it.pop();
                _ = try it.pop();
            },
            .resourcestatus => {
                _ = try it.pop();
                _ = try it.pop();
                try it.pushBool(false);
            },
            // No file but the program itself is read or written.
            .file, .run, .deletefile, .renamefile => return error.InvalidAccess,
            .gsave => try it.gsave(false),
            .grestore => try it.grestore(),
            .grestoreall => {
                while (it.saves.items.len > 0 and !it.saves.items[it.saves.items.len - 1].by_save) try it.grestoreOne();
                // Review of #1112: the state at the save boundary put back too, the save kept.
                try it.grestore();
            },
            .initgraphics => {
                it.gs.ctm = .identity;
                it.gs.color = black;
                it.gs.space = .gray;
                it.gs.width = 1;
                it.gs.cap = .butt;
                it.gs.join = .miter;
                it.gs.miter = 10;
                it.gs.dash = &.{};
                it.gs.path.clearRetainingCapacity();
                it.gs.cur = null;
            },
            .setlinewidth => it.gs.width = @abs(try it.popF()),
            .currentlinewidth => try it.pushReal(it.gs.width),
            .setlinecap => it.gs.cap = switch (try it.popInt()) {
                0 => .butt,
                1 => .round,
                2 => .square,
                else => return error.Rangecheck,
            },
            .currentlinecap => try it.pushInt(switch (it.gs.cap) {
                .butt => 0,
                .round => 1,
                .square => 2,
            }),
            .setlinejoin => it.gs.join = switch (try it.popInt()) {
                0 => .miter,
                1 => .round,
                2 => .bevel,
                else => return error.Rangecheck,
            },
            .currentlinejoin => try it.pushInt(switch (it.gs.join) {
                .miter => 0,
                .round => 1,
                .bevel => 2,
            }),
            .setmiterlimit => {
                const m = try it.popF();
                if (m < 1) return error.Rangecheck;
                it.gs.miter = m;
            },
            .currentmiterlimit => try it.pushReal(it.gs.miter),
            .setdash => {
                const phase = try it.popF();
                const r = try it.popArray();
                const arr = it.arrayOf(r);
                if (arr.len > 64) return error.LimitCheck;
                const d = try it.a.alloc(f32, arr.len);
                for (d, arr) |*x, o| {
                    const v = numOf(o) orelse return error.Typecheck;
                    if (!(v >= 0) or v > 1e9) return error.Rangecheck;
                    x.* = @floatCast(v);
                }
                it.gs.dash = d;
                it.gs.dash_phase = phase;
            },
            .currentdash => {
                const r = try it.newArray(it.gs.dash.len);
                for (it.arrayOf(r), it.gs.dash) |*o, v| o.* = .lit(.{ .real = v });
                try it.push(.lit(.{ .array = r }));
                try it.pushReal(it.gs.dash_phase);
            },
            .setflat, .setsmoothness => _ = try it.popNum(),
            .currentflat => try it.pushReal(1),
            .setstrokeadjust, .setoverprint => _ = try it.popBool(),
            .sethalftone, .setcolorrendering => _ = try it.pop(),
            .setscreen => {
                _ = try it.pop();
                _ = try it.pop();
                _ = try it.pop();
            },
            .setcolorscreen => for (0..12) |_| {
                _ = try it.pop();
            },
            .settransfer, .setblackgeneration, .setundercolorremoval => _ = try it.pop(),
            .setcolortransfer => for (0..4) |_| {
                _ = try it.pop();
            },
            .currenttransfer, .currentblackgeneration, .currentundercolorremoval => try it.push(.{ .v = .{ .array = try it.newArray(0) }, .x = true }),
            .currentcolortransfer => for (0..4) |_| try it.push(.{ .v = .{ .array = try it.newArray(0) }, .x = true }),
            .currentscreen => {
                try it.pushReal(60);
                try it.pushReal(45);
                try it.push(.{ .v = .{ .array = try it.newArray(0) }, .x = true });
            },
            .currenthalftone, .currentcolorrendering => {
                const d = try it.newDict();
                try it.defIn(d, try it.nameObj("HalftoneType"), .lit(.{ .int = 1 }));
                try it.push(.lit(.{ .dict = d }));
            },
            .currentsmoothness => try it.pushReal(0.02),
            .currentoverprint, .currentstrokeadjust => try it.pushBool(false),
            .setgray => {
                const g = clamp01(try it.popNum());
                it.gs.space = .gray;
                it.gs.color = gray(g);
            },
            .currentgray => {
                const c = it.gs.color;
                try it.pushReal((0.3 * @as(f64, @floatFromInt(c.r)) + 0.59 * @as(f64, @floatFromInt(c.g)) + 0.11 * @as(f64, @floatFromInt(c.b))) / 255);
            },
            .setrgbcolor => {
                const b = clamp01(try it.popNum());
                const g = clamp01(try it.popNum());
                const r = clamp01(try it.popNum());
                it.gs.space = .rgb;
                it.gs.color = rgb(r, g, b);
            },
            .currentrgbcolor => {
                const c = it.gs.color;
                for ([_]u8{ c.r, c.g, c.b }) |v| try it.pushReal(@as(f64, @floatFromInt(v)) / 255);
            },
            .sethsbcolor => {
                const v = clamp01(try it.popNum());
                const s = clamp01(try it.popNum());
                const h = clamp01(try it.popNum());
                it.gs.space = .rgb;
                it.gs.color = hsb(h, s, v);
            },
            .setcmykcolor => {
                const k = clamp01(try it.popNum());
                const y = clamp01(try it.popNum());
                const m = clamp01(try it.popNum());
                const c = clamp01(try it.popNum());
                it.gs.space = .cmyk;
                it.gs.color = cmyk(c, m, y, k);
            },
            .currentcmykcolor => {
                const c = it.gs.color;
                for ([_]u8{ 255 - c.r, 255 - c.g, 255 - c.b }) |v| try it.pushReal(@as(f64, @floatFromInt(v)) / 255);
                try it.pushReal(0);
            },
            .setcolorspace => try it.setcolorspace(),
            .currentcolorspace => {
                const r = try it.newArray(1);
                it.arrayOf(r)[0] = try it.nameObj(switch (it.gs.space) {
                    .gray => "DeviceGray",
                    .rgb => "DeviceRGB",
                    .cmyk => "DeviceCMYK",
                    .indexed => "Indexed",
                    .tinted => "Separation",
                    .pattern => "Pattern",
                });
                try it.push(.lit(.{ .array = r }));
            },
            .setcolor => try it.setcolor(),
            .makepattern => {
                _ = try it.popArray();
                const d = try it.popDict();
                try it.push(.lit(.{ .dict = d }));
            },
            .setpattern => {
                _ = try it.pop();
                it.gs.space = .pattern;
                it.gs.color = gray(0.5);
            },
            .matrix => try it.push(try it.newMatrix(.identity)),
            .identmatrix, .defaultmatrix => {
                const r = try it.popArray();
                try it.putMatrix(r, .identity);
                try it.push(.lit(.{ .array = r }));
            },
            .initmatrix => it.gs.ctm = .identity,
            .currentmatrix => {
                const r = try it.popArray();
                try it.putMatrix(r, it.gs.ctm);
                try it.push(.lit(.{ .array = r }));
            },
            .setmatrix => it.gs.ctm = try it.matrixOf(try it.popArray()),
            .translate, .scale, .rotate, .concat => try it.matrixOp(p),
            .concatmatrix => {
                const r3 = try it.popArray();
                const m2 = try it.matrixOf(try it.popArray());
                const m1 = try it.matrixOf(try it.popArray());
                try it.putMatrix(r3, m1.then(m2));
                try it.push(.lit(.{ .array = r3 }));
            },
            .transform, .itransform, .dtransform, .idtransform => try it.transformOp(p),
            .invertmatrix => {
                const r2 = try it.popArray();
                const m = try it.matrixOf(try it.popArray());
                try it.putMatrix(r2, m.inverse() orelse return error.UndefinedResult);
                try it.push(.lit(.{ .array = r2 }));
            },
            .newpath => {
                it.gs.path.clearRetainingCapacity();
                it.gs.cur = null;
                it.gs.start = null;
            },
            .currentpoint => {
                const c = it.gs.cur orelse return error.NoCurrentPoint;
                const inv = it.gs.ctm.inverse() orelse return error.UndefinedResult;
                const u = inv.apply(c);
                try it.pushReal(u.x);
                try it.pushReal(u.y);
            },
            .moveto, .rmoveto, .lineto, .rlineto => {
                const y = try it.popF();
                const x = try it.popF();
                const rel = p == .rmoveto or p == .rlineto;
                const at = if (rel) try it.relative(x, y) else it.gs.ctm.apply(.{ .x = x, .y = y });
                if (p == .moveto or p == .rmoveto) try it.moveTo(at) else try it.lineTo(at);
            },
            .curveto, .rcurveto => {
                var v: [6]f32 = undefined;
                var i: usize = 6;
                while (i > 0) {
                    i -= 1;
                    v[i] = try it.popF();
                }
                var pts: [3]Point = undefined;
                for (&pts, 0..) |*q, k| q.* = if (p == .rcurveto) try it.relative(v[2 * k], v[2 * k + 1]) else it.gs.ctm.apply(.{ .x = v[2 * k], .y = v[2 * k + 1] });
                try it.curveTo(pts[0], pts[1], pts[2]);
            },
            .arc, .arcn => {
                const a2 = try it.popF();
                const a1 = try it.popF();
                const r = try it.popF();
                const y = try it.popF();
                const x = try it.popF();
                try it.arcPath(x, y, r, a1, a2, p == .arcn);
            },
            .arct, .arcto => try it.arct(p == .arcto),
            .closepath => try it.closePath(),
            .flattenpath, .strokepath => {},
            .reversepath => try it.reversePath(),
            .charpath => {
                _ = try it.popBool();
                const s = try it.popString();
                _ = try it.showText(it.bytesOf(s), .{ .draw = false, .charpath = true });
            },
            .pathbbox => {
                const inv = it.gs.ctm.inverse() orelse return error.UndefinedResult;
                try it.workItems(it.gs.path.items.len);
                var lo: Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
                var hi: Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
                for (it.gs.path.items) |s| for (segPoints(s)) |q| if (q) |pt| {
                    const u = inv.apply(pt);
                    lo = .{ .x = @min(lo.x, u.x), .y = @min(lo.y, u.y) };
                    hi = .{ .x = @max(hi.x, u.x), .y = @max(hi.y, u.y) };
                };
                if (!std.math.isFinite(lo.x)) return error.NoCurrentPoint;
                for ([_]f32{ lo.x, lo.y, hi.x, hi.y }) |v| try it.pushReal(v);
            },
            .clippath => {
                it.gs.path.clearRetainingCapacity();
                const big: f32 = 1e5;
                try it.moveTo(.{ .x = -big, .y = -big });
                try it.lineTo(.{ .x = big, .y = -big });
                try it.lineTo(.{ .x = big, .y = big });
                try it.lineTo(.{ .x = -big, .y = big });
                try it.closePath();
            },
            .initclip => {
                try it.closeOpened(it.gs.opened);
                it.gs.opened = 0;
            },
            .clip, .eoclip => try it.clipPath(if (p == .eoclip) .even_odd else .non_zero),
            .rectclip => {
                try it.rects();
                try it.clipPath(.non_zero);
                it.gs.path.clearRetainingCapacity();
                it.gs.cur = null;
            },
            .fill, .eofill => try it.fillPath(if (p == .eofill) .even_odd else .non_zero),
            .stroke => try it.strokePath(),
            .rectfill => {
                const saved = it.gs.path;
                it.gs.path = .empty;
                defer {
                    it.gs.path.deinit(it.vm);
                    it.gs.path = saved;
                }
                const cur = it.gs.cur;
                const start = it.gs.start;
                try it.rects();
                try it.fillPath(.non_zero);
                it.gs.cur = cur;
                it.gs.start = start;
            },
            .rectstroke => {
                // An optional matrix after the rectangles.
                const top = try it.peek(0);
                const m: ?Transform = if (top.v == .array and top.v.array.len == 6 and (it.os.items.len >= 2 and it.os.items[it.os.items.len - 2].v != .array)) try it.matrixOf((try it.pop()).v.array) else null;
                const saved = it.gs.path;
                it.gs.path = .empty;
                defer {
                    it.gs.path.deinit(it.vm);
                    it.gs.path = saved;
                }
                const ctm = it.gs.ctm;
                const cur = it.gs.cur;
                const start = it.gs.start;
                try it.rects();
                if (m) |t| it.gs.ctm = t.then(ctm);
                try it.strokePath();
                it.gs.ctm = ctm;
                it.gs.cur = cur;
                it.gs.start = start;
            },
            .erasepage => {},
            .showpage, .copypage => return error.Quit,
            .image => try it.image(.image),
            .imagemask => try it.image(.mask),
            .colorimage => try it.image(.color),
            .shfill => try it.shfill(try it.popDict()),
            .gstate => {
                if (it.gstates.items.len >= 1 << 16) return error.LimitCheck;
                try it.charge(256);
                var g = it.gs;
                try it.charge(it.gs.path.items.len * @sizeOf(Segment));
                g.path = try it.gs.path.clone(it.vm);
                g.opened = 0;
                try it.gstates.append(it.vm, g);
                try it.push(.lit(.{ .gstate = @intCast(it.gstates.items.len - 1) }));
            },
            .currentgstate => {
                const o = try it.pop();
                if (o.v != .gstate) return error.Typecheck;
                var g = it.gs;
                try it.charge(it.gs.path.items.len * @sizeOf(Segment));
                g.path = try it.gs.path.clone(it.vm);
                g.opened = 0;
                it.gstates.items[o.v.gstate] = g;
                try it.push(o);
            },
            .setgstate => {
                const o = try it.pop();
                if (o.v != .gstate) return error.Typecheck;
                // Its clips aren't this level's: what this level opened stays open.
                const opened = it.gs.opened;
                const g = it.gstates.items[o.v.gstate];
                try it.charge(g.path.items.len * @sizeOf(Segment));
                const kept = try g.path.clone(it.vm);
                it.gs = g;
                it.gs.path = kept;
                it.gs.opened = opened;
            },
            .status => {
                const o = try it.pop();
                switch (o.v) {
                    .file => |id| try it.pushBool(!it.files.items[id].closed),
                    .string => try it.pushBool(false),
                    else => return error.Typecheck,
                }
            },
            .setpagedevice => {
                const d = try it.popDict();
                if (it.getName(d, "PageSize")) |ps| if (ps.v == .array) {
                    const arr = it.arrayOf(ps.v.array);
                    if (arr.len >= 2) if (numOf(arr[0])) |w| if (numOf(arr[1])) |h| if (w > 0 and h > 0 and w < 1e5 and h < 1e5) {
                        it.page_size = .{ @floatCast(w), @floatCast(h) };
                    };
                };
            },
            .currentpagedevice => {
                const d = try it.newDict();
                const r = try it.newArray(2);
                const sz = it.page_size orelse .{ 612, 792 };
                it.arrayOf(r)[0] = .lit(.{ .real = sz[0] });
                it.arrayOf(r)[1] = .lit(.{ .real = sz[1] });
                try it.defIn(d, try it.nameObj("PageSize"), .lit(.{ .array = r }));
                try it.push(.lit(.{ .dict = d }));
            },
            .findfont => try it.findfont(),
            .scalefont => {
                const s = try it.popF();
                try it.makefont(.scaling(s, s));
            },
            .makefont => try it.makefont(try it.matrixOf(try it.popArray())),
            .setfont => it.gs.font = try it.popDict(),
            .currentfont, .rootfont => {
                if (it.gs.font) |f| try it.push(.lit(.{ .dict = f })) else {
                    try it.push(try it.nameObj("Helvetica"));
                    try it.findfont();
                }
            },
            .selectfont => {
                const o = try it.pop();
                const key = try it.pop();
                try it.push(key);
                try it.findfont();
                if (o.v == .array) {
                    try it.makefont(try it.matrixOf(o.v.array));
                } else {
                    try it.push(o);
                    const s = try it.popF();
                    try it.makefont(.scaling(s, s));
                }
                it.gs.font = try it.popDict();
            },
            .definefont => try it.definefont(),
            .undefinefont => _ = try it.pop(),
            .show => _ = try it.showText(it.bytesOf(try it.popString()), .{}),
            .ashow => {
                const s = try it.popString();
                const ay = try it.popF();
                const ax = try it.popF();
                _ = try it.showText(it.bytesOf(s), .{ .a = .{ ax, ay } });
            },
            .widthshow, .awidthshow => {
                const s = try it.popString();
                var a: [2]f32 = .{ 0, 0 };
                if (p == .awidthshow) {
                    a[1] = try it.popF();
                    a[0] = try it.popF();
                }
                const ch = try it.popInt();
                const cy = try it.popF();
                const cx = try it.popF();
                _ = try it.showText(it.bytesOf(s), .{ .a = a, .c = .{ cx, cy }, .ch = if (ch >= 0 and ch < 256) @intCast(ch) else null });
            },
            .xshow, .yshow, .xyshow => {
                const widths = try it.pop();
                const s = try it.popString();
                _ = try it.showText(it.bytesOf(s), .{ .widths = widths, .widths_kind = switch (p) {
                    .xshow => .x,
                    .yshow => .y,
                    else => .xy,
                } });
            },
            .kshow => {
                const s = try it.popString();
                const proc = try it.popProc();
                _ = try it.showText(it.bytesOf(s), .{ .kern = proc });
            },
            .glyphshow => {
                const n = try it.pop();
                if (n.v != .name) return error.Typecheck;
                try it.showGlyphName(it.names.items[n.v.name]);
            },
            .stringwidth => {
                const s = try it.popString();
                const w = try it.showText(it.bytesOf(s), .{ .draw = false });
                try it.pushReal(w.x);
                try it.pushReal(w.y);
            },
            .setcachedevice, .setcachedevice2 => {
                const n: usize = if (p == .setcachedevice) 6 else 10;
                try it.need(n);
                const base = it.os.items.len - n;
                const wx = numOf(it.os.items[base]) orelse return error.Typecheck;
                const wy = numOf(it.os.items[base + 1]) orelse return error.Typecheck;
                it.os.shrinkRetainingCapacity(base);
                it.char_width = .{ wx, wy };
            },
            .setcharwidth => {
                const wy = try it.popNum();
                const wx = try it.popNum();
                it.char_width = .{ wx, wy };
            },
            .currentfile => try it.push(.lit(.{ .file = it.currentFile() })),
            .read => {
                const id = try it.popFile();
                try it.materialize(id);
                const f = &it.files.items[id];
                if (f.closed or f.s.pos >= f.s.bytes.len) return it.pushBool(false);
                try it.pushInt(f.s.bytes[f.s.pos]);
                f.s.pos += 1;
                try it.pushBool(true);
            },
            .readstring, .readhexstring => {
                const r = try it.popString();
                const id = try it.popFile();
                const dst = it.bytesOf(r);
                const n = if (p == .readstring) try it.readRaw(id, dst) else try it.readHex(id, dst);
                try it.push(.lit(.{ .string = .{ .id = r.id, .off = r.off, .len = @intCast(n) } }));
                try it.pushBool(n == dst.len);
            },
            .readline => {
                const r = try it.popString();
                const id = try it.popFile();
                try it.materialize(id);
                const f = &it.files.items[id];
                const dst = it.bytesOf(r);
                var n: usize = 0;
                var ended = false;
                while (!f.closed and f.s.pos < f.s.bytes.len) {
                    const c = f.s.bytes[f.s.pos];
                    f.s.pos += 1;
                    if (c == '\n' or c == '\r') {
                        if (c == '\r' and f.s.pos < f.s.bytes.len and f.s.bytes[f.s.pos] == '\n') f.s.pos += 1;
                        ended = true;
                        break;
                    }
                    if (n == dst.len) return error.Rangecheck;
                    dst[n] = c;
                    n += 1;
                }
                try it.push(.lit(.{ .string = .{ .id = r.id, .off = r.off, .len = @intCast(n) } }));
                try it.pushBool(ended or n > 0);
            },
            .filter => try it.filter(),
            .eexec => try it.eexec(),
            .bytesavailable => {
                const id = try it.popFile();
                try it.materialize(id);
                const f = it.files.items[id];
                try it.pushInt(if (f.closed) -1 else @intCast(f.s.bytes.len - f.s.pos));
            },
        }
    }

    fn popFile(it: *Interp) Err!u32 {
        const o = try it.pop();
        return switch (o.v) {
            .file => |id| id,
            .string => |r| {
                // A string as a file to read from.
                const id: u32 = @intCast(it.files.items.len);
                try it.files.append(it.vm, .{ .s = .{ .bytes = it.bytesOf(r) } });
                return id;
            },
            else => error.Typecheck,
        };
    }

    fn closeFile(it: *Interp, id: u32) Err!void {
        const f = &it.files.items[id];
        if (f.closed) return;
        f.closed = true;
        // An eexec file closed: the program reads on after its data.
        if (f.eexec_from) |from| {
            const parent = &it.files.items[0];
            const used = f.s.pos + 4;
            if (!f.eexec_hex) {
                parent.s.pos = @min(from + used, parent.s.bytes.len);
            } else {
                var digits: usize = 0;
                var at = from;
                while (at < parent.s.bytes.len and digits < 2 * used) : (at += 1) {
                    if (std.ascii.isHex(parent.s.bytes[at])) digits += 1;
                }
                parent.s.pos = at;
            }
        }
    }

    fn readRaw(it: *Interp, id: u32, dst: []u8) Err!usize {
        try it.materialize(id);
        const f = &it.files.items[id];
        if (f.closed) return 0;
        const n = @min(dst.len, f.s.bytes.len - f.s.pos);
        // A string read into itself overlaps.
        @memmove(dst[0..n], f.s.bytes[f.s.pos..][0..n]);
        f.s.pos += n;
        return n;
    }

    fn readHex(it: *Interp, id: u32, dst: []u8) Err!usize {
        try it.materialize(id);
        const f = &it.files.items[id];
        if (f.closed) return 0;
        var n: usize = 0;
        var half: ?u8 = null;
        while (n < dst.len and f.s.pos < f.s.bytes.len) {
            const c = f.s.bytes[f.s.pos];
            f.s.pos += 1;
            const v = std.fmt.charToDigit(c, 16) catch continue;
            if (half) |h| {
                dst[n] = h << 4 | v;
                n += 1;
                half = null;
            } else half = v;
        }
        return n;
    }

    fn toMark(it: *Interp) Err!usize {
        var i = it.os.items.len;
        while (i > 0) {
            i -= 1;
            if (it.os.items[i].v == .mark) {
                // What `]`, `>>`, cleartomark and counttomark go over.
                try it.workItems(it.os.items.len - i);
                return it.os.items.len - 1 - i;
            }
        }
        try it.workItems(it.os.items.len);
        return error.StackUnderflow;
    }

    fn copyOp(it: *Interp) Err!void {
        const top = try it.peek(0);
        switch (top.v) {
            .int => |n| {
                _ = it.os.pop();
                if (n < 0) return error.Rangecheck;
                if (n > it.os.items.len) return error.StackUnderflow;
                const k: usize = @intCast(n);
                if (it.os.items.len + k > it.limits.max_operands) return error.StackOverflow;
                try it.workItems(k);
                const start = it.os.items.len - k;
                try it.os.ensureUnusedCapacity(it.vm, k);
                for (0..k) |i| it.os.appendAssumeCapacity(it.os.items[start + i]);
            },
            .array, .string, .dict => {
                const dst = try it.pop();
                const src = try it.pop();
                switch (dst.v) {
                    .array => |r| {
                        if (src.v != .array) return error.Typecheck;
                        const s = it.arrayOf(src.v.array);
                        if (s.len > r.len) return error.Rangecheck;
                        try it.work(s.len *| @sizeOf(Obj));
                        std.mem.copyForwards(Obj, it.arrayOf(r), s);
                        try it.push(.{ .v = .{ .array = .{ .id = r.id, .off = r.off, .len = @intCast(s.len) } }, .x = dst.x });
                    },
                    .string => |r| {
                        if (src.v != .string) return error.Typecheck;
                        const s = it.bytesOf(src.v.string);
                        if (s.len > r.len) return error.Rangecheck;
                        try it.work(s.len);
                        std.mem.copyForwards(u8, it.bytesOf(r), s);
                        try it.push(.lit(.{ .string = .{ .id = r.id, .off = r.off, .len = @intCast(s.len) } }));
                    },
                    .dict => |d| {
                        if (src.v != .dict) return error.Typecheck;
                        const from = &it.dicts.items[src.v.dict].map;
                        try it.workItems(from.count());
                        for (from.keys(), from.values()) |k, v| {
                            if (!it.dicts.items[d].map.contains(k)) try it.charge(48);
                            try it.dicts.items[d].map.put(it.vm, k, v);
                        }
                        try it.push(dst);
                    },
                    else => unreachable,
                }
            },
            else => return error.Typecheck,
        }
    }

    fn arith(it: *Interp, p: Op) Err!void {
        const b = try it.pop();
        const a = try it.pop();
        if (a.v == .int and b.v == .int) {
            const r = switch (p) {
                .add => std.math.add(i64, a.v.int, b.v.int),
                .sub => std.math.sub(i64, a.v.int, b.v.int),
                else => std.math.mul(i64, a.v.int, b.v.int),
            } catch {
                // Past an i64: a real, as PostScript's integers overflow to reals.
                const x: f64 = @floatFromInt(a.v.int);
                const y: f64 = @floatFromInt(b.v.int);
                return it.pushReal(switch (p) {
                    .add => x + y,
                    .sub => x - y,
                    else => x * y,
                });
            };
            return it.pushInt(r);
        }
        const x = numOf(a) orelse return error.Typecheck;
        const y = numOf(b) orelse return error.Typecheck;
        try it.pushReal(switch (p) {
            .add => x + y,
            .sub => x - y,
            else => x * y,
        });
    }

    /// A string's or name's bytes, else 0: what comparing it goes over.
    fn lenOf(it: *const Interp, o: Obj) usize {
        return switch (o.v) {
            .string => |r| r.len,
            .name => |n| it.names.items[n].len,
            else => 0,
        };
    }

    fn equal(it: *Interp, a: Obj, b: Obj) bool {
        if (numOf(a)) |x| if (numOf(b)) |y| return x == y;
        const as: ?[]const u8 = switch (a.v) {
            .string => |r| it.bytesOf(r),
            .name => |n| it.names.items[n],
            else => null,
        };
        const bs: ?[]const u8 = switch (b.v) {
            .string => |r| it.bytesOf(r),
            .name => |n| it.names.items[n],
            else => null,
        };
        if (as != null and bs != null) return std.mem.eql(u8, as.?, bs.?);
        if (std.meta.activeTag(a.v) != std.meta.activeTag(b.v)) return false;
        return switch (a.v) {
            .null, .mark => true,
            .boolean => |v| v == b.v.boolean,
            .op => |v| v == b.v.op,
            .array => |r| r.id == b.v.array.id and r.off == b.v.array.off and r.len == b.v.array.len,
            .dict => |d| d == b.v.dict,
            .file => |f| f == b.v.file,
            .fontid => |f| f == b.v.fontid,
            .gstate => |g| g == b.v.gstate,
            .save => |s| s == b.v.save,
            else => false,
        };
    }

    /// `any string cvs` (or `num radix string cvrs`): its text into the string.
    fn cvs(it: *Interp, radix: ?u8) Err!void {
        const r = try it.popString();
        const o = try it.pop();
        var buf: [64]u8 = undefined;
        const text: []const u8 = switch (o.v) {
            .int => |v| if (radix) |b| std.fmt.bufPrint(&buf, "{s}", .{blk: {
                var tmp: [64]u8 = undefined;
                const u: u32 = @truncate(@as(u64, @bitCast(v)));
                const len = std.fmt.printInt(&tmp, u, b, .upper, .{});
                break :blk tmp[0..len];
            }}) catch unreachable else std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable,
            .real => |v| std.fmt.bufPrint(&buf, "{d}", .{v}) catch "0.0",
            .boolean => |v| if (v) "true" else "false",
            .name => |n| it.names.items[n],
            .string => |s| it.bytesOf(s),
            .op => |p| @tagName(p),
            else => "--nostringval--",
        };
        const dst = it.bytesOf(r);
        if (text.len > dst.len) return error.Rangecheck;
        std.mem.copyForwards(u8, dst, text);
        try it.push(.lit(.{ .string = .{ .id = r.id, .off = r.off, .len = @intCast(text.len) } }));
    }

    fn get(it: *Interp) Err!void {
        const k = try it.pop();
        const o = try it.pop();
        switch (o.v) {
            .array, .string => |r| {
                const i = switch (k.v) {
                    .int => |v| v,
                    else => return error.Typecheck,
                };
                if (i < 0 or i >= r.len) return error.Rangecheck;
                if (o.v == .array) return it.push(it.arrays.items[r.id][r.off + @as(u32, @intCast(i))]);
                return it.pushInt(it.strings.items[r.id][r.off + @as(u32, @intCast(i))]);
            },
            .dict => |d| try it.push(try it.getIn(d, k) orelse return error.Undefined),
            else => return error.Typecheck,
        }
    }

    fn put(it: *Interp) Err!void {
        const v = try it.pop();
        const k = try it.pop();
        const o = try it.pop();
        switch (o.v) {
            .array, .string => |r| {
                const i = switch (k.v) {
                    .int => |x| x,
                    else => return error.Typecheck,
                };
                if (i < 0 or i >= r.len) return error.Rangecheck;
                const at = r.off + @as(u32, @intCast(i));
                if (o.v == .array) {
                    it.arrays.items[r.id][at] = v;
                } else {
                    const b = switch (v.v) {
                        .int => |x| x,
                        else => return error.Typecheck,
                    };
                    it.strings.items[r.id][at] = @truncate(@as(u64, @bitCast(b)));
                }
            },
            .dict => |d| try it.defIn(d, k, v),
            else => return error.Typecheck,
        }
    }

    fn tokenOp(it: *Interp) Err!void {
        const o = try it.pop();
        var s: scan.Scanner = switch (o.v) {
            .string => |r| .{ .bytes = it.bytesOf(r) },
            .file => |id| blk: {
                try it.materialize(id);
                break :blk it.files.items[id].s;
            },
            else => return error.Typecheck,
        };
        const tok = s.next(it.vm) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Syntax,
        } orelse return it.pushBool(false);
        const val: Obj = switch (tok) {
            .int => |v| .lit(.{ .int = v }),
            .real => |v| .lit(.{ .real = v }),
            .string => |b| blk: {
                const so = try it.stringObj(b);
                it.vm.free(b);
                break :blk so;
            },
            .literal => |n| try it.nameObj(n),
            .immediate => |n| try it.lookup(try it.nameObj(n)) orelse return error.Undefined,
            .name => |n| .{ .v = .{ .name = try it.intern(n) }, .x = true },
            .open_proc => blk: {
                // A procedure read from a scratch file over the same bytes.
                const id: u32 = @intCast(it.files.items.len);
                try it.files.append(it.vm, .{ .s = s });
                const proc = try it.readProc(id);
                s = it.files.items[id].s;
                break :blk proc;
            },
            .close_proc => return error.Syntax,
        };
        switch (o.v) {
            .string => |r| {
                s.skipOneSpace();
                try it.push(.lit(.{ .string = .{ .id = r.id, .off = r.off + @as(u32, @intCast(s.pos)), .len = r.len - @as(u32, @intCast(s.pos)) } }));
            },
            .file => |id| it.files.items[id].s = s,
            else => unreachable,
        }
        try it.push(val);
        try it.pushBool(true);
    }

    /// Names in a procedure that name operators replaced by them, nested
    /// procedures too.
    fn bind(it: *Interp, o: *Obj, depth: usize) Err!void {
        if (o.v != .array or depth > 64) return;
        for (it.arrayOf(o.v.array)) |*e| {
            // Security review of #978: a procedure nesting one shared array many times over is visited as often:
            // each element an operation.
            try it.tick();
            if (e.x and e.v == .name) {
                if (try it.lookup(e.*)) |v| if (v.v == .op) {
                    e.* = v;
                };
            } else if (e.x and e.v == .array) try it.bind(e, depth + 1);
        }
    }

    // ---- Graphics state ----

    fn gsave(it: *Interp, by_save: bool) Err!void {
        if (it.saves.items.len >= it.limits.max_saves) return error.LimitCheck;
        var copy = it.gs;
        try it.charge(it.gs.path.items.len * @sizeOf(Segment));
        copy.path = try it.gs.path.clone(it.vm);
        copy.by_save = by_save;
        try it.saves.append(it.vm, copy);
        // Clips opened from here on are this level's.
        it.saves.items[it.saves.items.len - 1].opened = it.gs.opened;
        it.gs.opened = 0;
        it.gs.by_save = false;
    }

    fn grestore(it: *Interp) Err!void {
        if (it.saves.items.len == 0) return;
        if (it.saves.items[it.saves.items.len - 1].by_save) {
            // grestore stops at a save: the state stays, a copy of it.
            const s = it.saves.items[it.saves.items.len - 1];
            // Every step that can fail before the state changes: a budget refused leaves it as it was.
            try it.charge(s.path.items.len * @sizeOf(Segment));
            const kept = try s.path.clone(it.vm);
            try it.closeOpened(it.gs.opened);
            it.gs.path.deinit(it.vm);
            it.gs = s;
            it.gs.path = kept;
            it.gs.opened = 0;
            it.gs.by_save = false;
            return;
        }
        return it.grestoreOne();
    }

    fn grestoreOne(it: *Interp) Err!void {
        const s = it.saves.pop() orelse return;
        try it.closeOpened(it.gs.opened);
        it.gs.path.deinit(it.vm);
        it.gs = s;
        it.gs.by_save = false;
    }

    fn closeOpened(it: *Interp, n: usize) Err!void {
        for (0..n) |_| {
            try it.out.items.append(it.a, .end_group);
            it.groups -|= 1;
        }
    }

    fn matrixOp(it: *Interp, p: Op) Err!void {
        // An optional matrix operand: the transform written into it, the CTM left.
        const top = try it.peek(0);
        if (top.v == .array and p != .concat) {
            const r = (try it.pop()).v.array;
            const m: Transform = switch (p) {
                .translate => blk: {
                    const xy = try it.popYThenX();
                    break :blk .translation(xy[0], xy[1]);
                },
                .scale => blk: {
                    const xy = try it.popYThenX();
                    break :blk .scaling(xy[0], xy[1]);
                },
                .rotate => .rotation(try it.popF() * std.math.pi / 180),
                else => return error.Typecheck,
            };
            try it.putMatrix(r, m);
            return it.push(.lit(.{ .array = r }));
        }
        const m: Transform = switch (p) {
            .translate => blk: {
                const xy = try it.popYThenX();
                break :blk .translation(xy[0], xy[1]);
            },
            .scale => blk: {
                const xy = try it.popYThenX();
                break :blk .scaling(xy[0], xy[1]);
            },
            .rotate => .rotation(try it.popF() * std.math.pi / 180),
            else => try it.matrixOf(try it.popArray()),
        };
        it.gs.ctm = m.then(it.gs.ctm);
    }

    /// Two numbers, x under y: (x, y).
    fn popYThenX(it: *Interp) Err!struct { f32, f32 } {
        const y = try it.popF();
        const x = try it.popF();
        return .{ x, y };
    }

    fn transformOp(it: *Interp, p: Op) Err!void {
        const top = try it.peek(0);
        const m = if (top.v == .array) try it.matrixOf((try it.pop()).v.array) else it.gs.ctm;
        const y = try it.popF();
        const x = try it.popF();
        const t: Transform = switch (p) {
            .transform, .dtransform => m,
            else => m.inverse() orelse return error.UndefinedResult,
        };
        const d = p == .dtransform or p == .idtransform;
        const lin: Transform = if (d) .{ .a = t.a, .b = t.b, .c = t.c, .d = t.d } else t;
        const r = lin.apply(.{ .x = x, .y = y });
        try it.pushReal(r.x);
        try it.pushReal(r.y);
    }

    // ---- Colour ----

    fn setcolorspace(it: *Interp) Err!void {
        const o = try it.pop();
        const name, const arr = switch (o.v) {
            .name => |n| .{ it.names.items[n], &[_]Obj{} },
            .array => |r| blk: {
                const a = it.arrayOf(r);
                if (a.len == 0 or a[0].v != .name) return error.Typecheck;
                break :blk .{ it.names.items[a[0].v.name], a };
            },
            else => return error.Typecheck,
        };
        if (std.mem.eql(u8, name, "DeviceGray") or std.mem.eql(u8, name, "CIEBasedA")) {
            it.gs.space = .gray;
            it.gs.color = black;
        } else if (std.mem.eql(u8, name, "DeviceRGB") or std.mem.eql(u8, name, "CIEBasedABC")) {
            it.gs.space = .rgb;
            it.gs.color = black;
        } else if (std.mem.eql(u8, name, "DeviceCMYK") or std.mem.eql(u8, name, "CIEBasedDEFG")) {
            it.gs.space = .cmyk;
            it.gs.color = black;
        } else if (std.mem.eql(u8, name, "Pattern")) {
            it.gs.space = .pattern;
        } else if (std.mem.eql(u8, name, "Indexed") and arr.len == 4) {
            const base = try it.baseOf(arr[1]);
            const hival = arr[2].v;
            if (hival != .int or hival.int < 0 or hival.int > 4095) return error.Rangecheck;
            const n = @as(usize, @intCast(hival.int + 1)) * @as(usize, switch (base) {
                .gray => 1,
                .rgb => 3,
                .cmyk => 4,
            });
            it.drawn +|= n;
            if (it.drawn > it.limits.out.max_decoded) return error.LimitCheck;
            const table = try it.a.alloc(u8, n);
            switch (arr[3].v) {
                .string => |r| {
                    const s = it.bytesOf(r);
                    @memset(table, 0);
                    @memcpy(table[0..@min(n, s.len)], s[0..@min(n, s.len)]);
                },
                .array => {
                    // A procedure: called for each index.
                    const per = n / @as(usize, @intCast(hival.int + 1));
                    for (0..@as(usize, @intCast(hival.int + 1))) |i| {
                        try it.pushInt(@intCast(i));
                        try it.callNow(arr[3]);
                        var k = per;
                        while (k > 0) {
                            k -= 1;
                            table[i * per + k] = @intFromFloat(@round(clamp01(try it.popNum()) * 255));
                        }
                    }
                },
                else => return error.Typecheck,
            }
            it.gs.space = .{ .indexed = .{ .base = base, .hival = @intCast(hival.int), .lookup = table } };
            it.gs.color = it.indexColor(it.gs.space.indexed, 0);
        } else if ((std.mem.eql(u8, name, "Separation") and arr.len == 4) or (std.mem.eql(u8, name, "DeviceN") and arr.len >= 4)) {
            const n: usize = if (name[0] == 'S') 1 else switch (arr[1].v) {
                .array => |r| r.len,
                else => return error.Typecheck,
            };
            if (n == 0 or n > 8) return error.Rangecheck;
            it.gs.space = .{ .tinted = .{ .base = try it.baseOf(arr[2]), .n = @intCast(n), .tint = arr[3] } };
            var ones: [8]f64 = @splat(1);
            it.gs.color = try it.tint(it.gs.space.tinted, ones[0..n]);
        } else return error.Undefined;
    }

    fn baseOf(it: *Interp, o: Obj) Err!Base {
        const n = switch (o.v) {
            .name => |n| it.names.items[n],
            .array => |r| blk: {
                const a = it.arrayOf(r);
                if (a.len == 0 or a[0].v != .name) return error.Typecheck;
                break :blk it.names.items[a[0].v.name];
            },
            else => return error.Typecheck,
        };
        if (std.mem.eql(u8, n, "DeviceGray") or std.mem.eql(u8, n, "CIEBasedA")) return .gray;
        if (std.mem.eql(u8, n, "DeviceCMYK") or std.mem.eql(u8, n, "CIEBasedDEFG")) return .cmyk;
        return .rgb;
    }

    fn indexColor(it: *Interp, ix: anytype, i: usize) Color {
        _ = it;
        const k = @min(i, ix.hival);
        const l = ix.lookup;
        const v = struct {
            fn at(b: []const u8, j: usize) f64 {
                return if (j < b.len) @as(f64, @floatFromInt(b[j])) / 255 else 0;
            }
        }.at;
        return switch (ix.base) {
            .gray => gray(v(l, k)),
            .rgb => rgb(v(l, 3 * k), v(l, 3 * k + 1), v(l, 3 * k + 2)),
            .cmyk => cmyk(v(l, 4 * k), v(l, 4 * k + 1), v(l, 4 * k + 2), v(l, 4 * k + 3)),
        };
    }

    /// Tints through a Separation's or DeviceN's procedure into its base.
    fn tint(it: *Interp, t: anytype, comps: []const f64) Err!Color {
        const keep = it.os.items.len;
        for (comps) |c| try it.pushReal(c);
        it.callNow(t.tint) catch |e| switch (e) {
            error.OutOfMemory, error.Quit => return e,
            else => {
                it.os.shrinkRetainingCapacity(@min(keep, it.os.items.len));
                return black;
            },
        };
        const n: usize = switch (t.base) {
            .gray => 1,
            .rgb => 3,
            .cmyk => 4,
        };
        var v: [4]f64 = @splat(0);
        var k = n;
        while (k > 0) {
            k -= 1;
            v[k] = clamp01(it.popNum() catch 0);
        }
        it.os.shrinkRetainingCapacity(@min(keep, it.os.items.len));
        return switch (t.base) {
            .gray => gray(v[0]),
            .rgb => rgb(v[0], v[1], v[2]),
            .cmyk => cmyk(v[0], v[1], v[2], v[3]),
        };
    }

    fn setcolor(it: *Interp) Err!void {
        switch (it.gs.space) {
            .gray => it.gs.color = gray(clamp01(try it.popNum())),
            .rgb => {
                const b = clamp01(try it.popNum());
                const g = clamp01(try it.popNum());
                it.gs.color = rgb(clamp01(try it.popNum()), g, b);
            },
            .cmyk => {
                const k = clamp01(try it.popNum());
                const y = clamp01(try it.popNum());
                const m = clamp01(try it.popNum());
                it.gs.color = cmyk(clamp01(try it.popNum()), m, y, k);
            },
            .indexed => |ix| {
                const v = try it.popNum();
                it.gs.color = it.indexColor(ix, if (v > 0) @intFromFloat(@min(v, 4095)) else 0);
            },
            .tinted => |t| {
                var c: [8]f64 = undefined;
                var k: usize = t.n;
                while (k > 0) {
                    k -= 1;
                    c[k] = clamp01(try it.popNum());
                }
                it.gs.color = try it.tint(t, c[0..t.n]);
            },
            .pattern => {
                _ = try it.pop();
                it.gs.color = gray(0.5);
            },
        }
    }

    // ---- Shadings ----

    /// A PostScript function (PLRM 3.10: types 2 and 3, an array of
    /// one-output functions, or a procedure) at `x`: its outputs.
    fn evalFunction(it: *Interp, f: Obj, x_in: f64, out: *[8]f64, depth: usize) Err!usize {
        if (depth > 8) return error.LimitCheck;
        try it.tick();
        switch (f.v) {
            .dict => |d| {
                var x = x_in;
                if (it.getName(d, "Domain")) |dom| if (dom.v == .array and dom.v.array.len >= 2) {
                    const a = it.arrayOf(dom.v.array);
                    x = @max(numOf(a[0]) orelse 0, @min(x, numOf(a[1]) orelse 1));
                };
                switch (intOf(it.getName(d, "FunctionType")) orelse return 0) {
                    2 => {
                        const c0 = it.getName(d, "C0");
                        const c1 = it.getName(d, "C1");
                        const n = numOf(it.getName(d, "N") orelse Obj.lit(.{ .int = 1 })) orelse 1;
                        const xn = std.math.pow(f64, @max(x, 0), n);
                        const len = @min(8, if (c0) |c| (if (c.v == .array) c.v.array.len else 1) else 1);
                        for (0..len) |i| {
                            const lo = if (c0) |c| (if (c.v == .array and i < c.v.array.len) numOf(it.arrayOf(c.v.array)[i]) orelse 0 else 0) else 0;
                            const hi = if (c1) |c| (if (c.v == .array and i < c.v.array.len) numOf(it.arrayOf(c.v.array)[i]) orelse 1 else 1) else 1;
                            out[i] = lo + xn * (hi - lo);
                        }
                        return len;
                    },
                    3 => {
                        const fs = it.getName(d, "Functions") orelse return 0;
                        if (fs.v != .array or fs.v.array.len == 0) return 0;
                        const funcs = it.arrayOf(fs.v.array);
                        const bounds: []const Obj = if (it.getName(d, "Bounds")) |b| (if (b.v == .array) it.arrayOf(b.v.array) else &.{}) else &.{};
                        const enc: []const Obj = if (it.getName(d, "Encode")) |e| (if (e.v == .array) it.arrayOf(e.v.array) else &.{}) else &.{};
                        const dom: [2]f64 = if (it.getName(d, "Domain")) |o| (if (o.v == .array and o.v.array.len >= 2) .{ numOf(it.arrayOf(o.v.array)[0]) orelse 0, numOf(it.arrayOf(o.v.array)[1]) orelse 1 } else .{ 0, 1 }) else .{ 0, 1 };
                        var i: usize = 0;
                        while (i < bounds.len and i + 1 < funcs.len and x >= (numOf(bounds[i]) orelse 0)) i += 1;
                        const lo = if (i == 0) dom[0] else numOf(bounds[i - 1]) orelse dom[0];
                        const hi = if (i < bounds.len) numOf(bounds[i]) orelse dom[1] else dom[1];
                        const e0 = if (2 * i + 1 < enc.len) numOf(enc[2 * i]) orelse 0 else 0;
                        const e1 = if (2 * i + 1 < enc.len) numOf(enc[2 * i + 1]) orelse 1 else 1;
                        const t = if (hi > lo) e0 + (x - lo) / (hi - lo) * (e1 - e0) else e0;
                        return it.evalFunction(funcs[i], t, out, depth + 1);
                    },
                    // ponytail: sampled (0) and calculator (4) functions: none.
                    else => return 0,
                }
            },
            .array => |r| {
                if (f.x) {
                    const keep = it.os.items.len;
                    try it.pushReal(x_in);
                    try it.callNow(f);
                    const n = @min(it.os.items.len -| keep, 8);
                    for (0..n) |i| out[i] = numOf(it.os.items[it.os.items.len - n + i]) orelse 0;
                    it.os.shrinkRetainingCapacity(@min(keep, it.os.items.len));
                    return n;
                }
                const a = it.arrayOf(r);
                var one: [8]f64 = undefined;
                for (a[0..@min(a.len, 8)], 0..) |sub, i| out[i] = if (try it.evalFunction(sub, x_in, &one, depth + 1) > 0) one[0] else 0;
                return @min(a.len, 8);
            },
            else => return 0,
        }
    }

    fn colorOf(base: Base, v: []const f64) Color {
        return switch (base) {
            .gray => gray(clamp01(if (v.len > 0) v[0] else 0)),
            .rgb => rgb(clamp01(if (v.len > 0) v[0] else 0), clamp01(if (v.len > 1) v[1] else 0), clamp01(if (v.len > 2) v[2] else 0)),
            .cmyk => cmyk(clamp01(if (v.len > 0) v[0] else 0), clamp01(if (v.len > 1) v[1] else 0), clamp01(if (v.len > 2) v[2] else 0), clamp01(if (v.len > 3) v[3] else 0)),
        };
    }

    /// `shfill`: an axial (2) or radial (3) shading over all the clip
    /// leaves, its colours sampled from its function as gradient stops.
    fn shfill(it: *Interp, d: u32) Err!void {
        if (it.limits.out.text_only) return;
        const kind = intOf(it.getName(d, "ShadingType")) orelse return error.Typecheck;
        if (kind != 2 and kind != 3) return; // ponytail: other shadings
        const cs = it.getName(d, "ColorSpace") orelse return error.Typecheck;
        const base = try it.baseOf(cs);
        const co = it.getName(d, "Coords") orelse return error.Typecheck;
        if (co.v != .array) return error.Typecheck;
        const c = it.arrayOf(co.v.array);
        if (c.len != @as(usize, if (kind == 2) 4 else 6)) return error.Rangecheck;
        var v: [6]f32 = undefined;
        for (c, 0..) |o, i| {
            const n = numOf(o) orelse return error.Typecheck;
            if (!std.math.isFinite(n) or @abs(n) > 1e7) return error.Rangecheck;
            v[i] = @floatCast(n);
        }
        const func = it.getName(d, "Function") orelse return error.Typecheck;
        const dom: [2]f64 = if (it.getName(d, "Domain")) |o| (if (o.v == .array and o.v.array.len >= 2) .{ numOf(it.arrayOf(o.v.array)[0]) orelse 0, numOf(it.arrayOf(o.v.array)[1]) orelse 1 } else .{ 0, 1 }) else .{ 0, 1 };
        const steps = 32;
        const stops = try it.a.alloc(path.Stop, steps + 1);
        for (stops, 0..) |*st, k| {
            const f = @as(f64, @floatFromInt(k)) / steps;
            var out: [8]f64 = @splat(0);
            const n = try it.evalFunction(func, dom[0] + f * (dom[1] - dom[0]), &out, 0);
            st.* = .{ .offset = @floatCast(f), .color = colorOf(base, out[0..n]) };
        }
        const g: path.Gradient = .{ .stops = stops, .transform = it.gs.ctm };
        const paint: path.Paint = if (kind == 2)
            .{ .linear = .{ .from = .{ .x = v[0], .y = v[1] }, .to = .{ .x = v[2], .y = v[3] }, .gradient = g } }
        else
            .{ .radial = .{ .center = .{ .x = v[3], .y = v[4] }, .radius = v[5], .focus = .{ .x = v[0], .y = v[1] }, .gradient = g } };
        // ponytail: Extend false painted as padded; a radial shading's first circle a point.
        const big: f32 = 1e5;
        const rect = try it.a.dupe(Segment, &.{ .{ .move = .{ .x = -big, .y = -big } }, .{ .line = .{ .x = big, .y = -big } }, .{ .line = .{ .x = big, .y = big } }, .{ .line = .{ .x = -big, .y = big } }, .close });
        try it.room(1);
        try it.out.items.append(it.a, .{ .shape = .{ .segments = rect, .paint = paint } });
    }

    // ---- Paths ----

    fn addSeg(it: *Interp, s: Segment) Err!void {
        if (it.gs.path.items.len >= it.limits.out.max_segments) return error.LimitCheck;
        try it.gs.path.append(it.vm, s);
    }

    fn relative(it: *Interp, dx: f32, dy: f32) Err!Point {
        const c = it.gs.cur orelse return error.NoCurrentPoint;
        const t = it.gs.ctm;
        return .{ .x = c.x + t.a * dx + t.c * dy, .y = c.y + t.b * dx + t.d * dy };
    }

    fn moveTo(it: *Interp, p: Point) Err!void {
        try finite(p);
        // A moveto after a moveto replaces it.
        if (it.gs.path.items.len > 0 and it.gs.path.items[it.gs.path.items.len - 1] == .move) {
            it.gs.path.items[it.gs.path.items.len - 1] = .{ .move = p };
        } else try it.addSeg(.{ .move = p });
        it.gs.cur = p;
        it.gs.start = p;
    }

    fn lineTo(it: *Interp, p: Point) Err!void {
        try finite(p);
        if (it.gs.cur == null) return error.NoCurrentPoint;
        try it.addSeg(.{ .line = p });
        it.gs.cur = p;
    }

    fn curveTo(it: *Interp, c1: Point, c2: Point, p: Point) Err!void {
        try finite(c1);
        try finite(c2);
        try finite(p);
        if (it.gs.cur == null) return error.NoCurrentPoint;
        try it.addSeg(.{ .cubic = .{ .c1 = c1, .c2 = c2, .to = p } });
        it.gs.cur = p;
    }

    fn closePath(it: *Interp) Err!void {
        if (it.gs.cur == null) return;
        if (it.gs.path.items.len > 0 and it.gs.path.items[it.gs.path.items.len - 1] != .close) try it.addSeg(.close);
        it.gs.cur = it.gs.start;
    }

    fn arcPath(it: *Interp, cx: f32, cy: f32, r: f32, a1: f32, a2_in: f32, neg: bool) Err!void {
        var a2 = a2_in;
        if (!neg and a2 < a1) a2 = a1 + @mod(a2 - a1, 360);
        if (neg and a2 > a1) a2 = a1 - @mod(a1 - a2, 360);
        const ctm = it.gs.ctm;
        const rad = std.math.pi / 180.0;
        const pt = struct {
            fn at(x: f32, y: f32, rr: f32, a: f32) Point {
                return .{ .x = x + rr * @cos(a), .y = y + rr * @sin(a) };
            }
        }.at;
        const p0 = ctm.apply(pt(cx, cy, r, a1 * rad));
        if (it.gs.cur != null) try it.lineTo(p0) else try it.moveTo(p0);
        const sweep = (a2 - a1) * rad;
        if (sweep == 0) return;
        const n: usize = @intFromFloat(@min(@ceil(@abs(sweep) / (std.math.pi / 2.0)), 8));
        const th = sweep / @as(f32, @floatFromInt(n));
        const k = 4.0 / 3.0 * @tan(th / 4) * r;
        var a = a1 * rad;
        for (0..n) |_| {
            const b = a + th;
            const q0 = pt(cx, cy, r, a);
            const q3 = pt(cx, cy, r, b);
            const q1: Point = .{ .x = q0.x - k * @sin(a), .y = q0.y + k * @cos(a) };
            const q2: Point = .{ .x = q3.x + k * @sin(b), .y = q3.y - k * @cos(b) };
            try it.curveTo(ctm.apply(q1), ctm.apply(q2), ctm.apply(q3));
            a = b;
        }
    }

    fn arct(it: *Interp, push_points: bool) Err!void {
        const r = try it.popF();
        const y2 = try it.popF();
        const x2 = try it.popF();
        const y1 = try it.popF();
        const x1 = try it.popF();
        const c = it.gs.cur orelse return error.NoCurrentPoint;
        const inv = it.gs.ctm.inverse() orelse return error.UndefinedResult;
        const p0 = inv.apply(c);
        const v1x = p0.x - x1;
        const v1y = p0.y - y1;
        const v2x = x2 - x1;
        const v2y = y2 - y1;
        const l1 = @sqrt(v1x * v1x + v1y * v1y);
        const l2 = @sqrt(v2x * v2x + v2y * v2y);
        const cross = v1x * v2y - v1y * v2x;
        if (l1 == 0 or l2 == 0 or @abs(cross) < 1e-9 * l1 * l2 or r == 0) {
            try it.lineTo(it.gs.ctm.apply(.{ .x = x1, .y = y1 }));
            if (push_points) for ([_]f32{ x1, y1, x1, y1 }) |v| try it.pushReal(v);
            return;
        }
        const cosang = (v1x * v2x + v1y * v2y) / (l1 * l2);
        const half = std.math.acos(std.math.clamp(cosang, -1, 1)) / 2;
        const d = r / @tan(half);
        const t1: Point = .{ .x = x1 + v1x / l1 * d, .y = y1 + v1y / l1 * d };
        const t2: Point = .{ .x = x1 + v2x / l2 * d, .y = y1 + v2y / l2 * d };
        // The centre along the bisector.
        const bx = v1x / l1 + v2x / l2;
        const by = v1y / l1 + v2y / l2;
        const bl = @sqrt(bx * bx + by * by);
        const h = r / @sin(half);
        const cx = x1 + bx / bl * h;
        const cy = y1 + by / bl * h;
        const a1 = std.math.atan2(t1.y - cy, t1.x - cx) * 180 / std.math.pi;
        const a2 = std.math.atan2(t2.y - cy, t2.x - cx) * 180 / std.math.pi;
        try it.lineTo(it.gs.ctm.apply(t1));
        try it.arcPath(cx, cy, r, a1, a2, cross > 0);
        if (push_points) for ([_]f32{ t1.x, t1.y, t2.x, t2.y }) |v| try it.pushReal(v);
    }

    fn reversePath(it: *Interp) Err!void {
        // ponytail: subpaths reversed as polylines through their ends.
        const items = it.gs.path.items;
        try it.workItems(items.len);
        var out: std.ArrayList(Segment) = .empty;
        defer out.deinit(it.vm);
        var i = items.len;
        var first = true;
        while (i > 0) {
            i -= 1;
            const end = segEnd(items[i]) orelse continue;
            if (first) try out.append(it.vm, .{ .move = end }) else try out.append(it.vm, .{ .line = end });
            first = items[i] == .move;
        }
        it.gs.path.clearRetainingCapacity();
        try it.gs.path.appendSlice(it.vm, out.items);
    }

    /// The rectangles operand of rectfill, rectstroke, rectclip into the path.
    fn rects(it: *Interp) Err!void {
        const top = try it.peek(0);
        var nums: std.ArrayList(f32) = .empty;
        defer nums.deinit(it.vm);
        switch (top.v) {
            .array => |r| {
                _ = try it.pop();
                for (it.arrayOf(r)) |o| try nums.append(it.vm, @floatCast(numOf(o) orelse return error.Typecheck));
            },
            .string => return error.Typecheck, // ponytail: encoded number strings
            else => {
                const h = try it.popF();
                const w = try it.popF();
                const y = try it.popF();
                const x = try it.popF();
                try nums.appendSlice(it.vm, &.{ x, y, w, h });
            },
        }
        if (nums.items.len % 4 != 0) return error.Rangecheck;
        const t = it.gs.ctm;
        var i: usize = 0;
        while (i < nums.items.len) : (i += 4) {
            const x = nums.items[i];
            const y = nums.items[i + 1];
            const w = nums.items[i + 2];
            const h = nums.items[i + 3];
            try it.moveTo(t.apply(.{ .x = x, .y = y }));
            try it.lineTo(t.apply(.{ .x = x + w, .y = y }));
            try it.lineTo(t.apply(.{ .x = x + w, .y = y + h }));
            try it.lineTo(t.apply(.{ .x = x, .y = y + h }));
            try it.closePath();
        }
    }

    // ---- Painting ----

    fn room(it: *Interp, items: usize) Err!void {
        if (it.out.items.items.len + items > it.limits.out.max_items) return error.Quit;
    }

    fn fillPath(it: *Interp, rule: path.FillRule) Err!void {
        defer {
            it.gs.path.clearRetainingCapacity();
            it.gs.cur = null;
        }
        if (it.gs.path.items.len == 0 or it.limits.out.text_only) return;
        try it.pageSegments(it.gs.path.items.len);
        try it.room(1);
        try it.out.items.append(it.a, .{ .shape = .{
            .segments = try it.a.dupe(Segment, it.gs.path.items),
            .paint = .{ .solid = it.gs.color },
            .rule = rule,
        } });
    }

    fn strokePath(it: *Interp) Err!void {
        defer {
            it.gs.path.clearRetainingCapacity();
            it.gs.cur = null;
        }
        if (it.gs.path.items.len == 0 or it.limits.out.text_only) return;
        const ctm = it.gs.ctm;
        // The path back in user space, stroked there through the CTM.
        const inv = ctm.inverse() orelse return;
        try it.pageSegments(it.gs.path.items.len);
        const segs = try it.a.dupe(Segment, it.gs.path.items);
        for (segs) |*s| s.* = mapSeg(s.*, inv);
        try it.room(1);
        try it.out.items.append(it.a, .{ .shape = .{
            .segments = segs,
            .paint = .{ .solid = it.gs.color },
            .stroke = .{ .width = it.gs.width, .join = it.gs.join, .cap = it.gs.cap, .miter_limit = it.gs.miter, .dashes = it.gs.dash, .dash_offset = it.gs.dash_phase },
            .transform = ctm,
        } });
    }

    /// Review of #1112: every segment a page keeps (fills, strokes, clips, glyphs) counted, past four times
    /// `max_segments` the page ending, so a loop putting a long path again and again holds no more.
    fn pageSegments(it: *Interp, n: usize) Err!void {
        it.segments +|= n;
        if (it.segments > it.limits.out.max_segments * 4) return error.Quit;
    }

    fn clipPath(it: *Interp, rule: path.FillRule) Err!void {
        if (it.limits.out.text_only) return;
        if (it.gs.path.items.len == 0) return;
        // Past the renderer's nesting: drawn unclipped (as the PDF reader does).
        if (it.groups >= it.limits.out.max_groups) return;
        try it.room(2);
        try it.pageSegments(it.gs.path.items.len);
        const segs = try it.a.dupe(Segment, it.gs.path.items);
        try it.out.items.append(it.a, .{ .group = .{
            .box = boxOf(segs),
            .clip = .{ .segments = segs, .paint = .{ .solid = black }, .rule = rule },
        } });
        it.groups += 1;
        it.gs.opened += 1;
    }

    // ---- Images ----

    const ImageKind = enum { image, mask, color };

    fn image(it: *Interp, kind: ImageKind) Err!void {
        var w: i64 = 0;
        var h: i64 = 0;
        var bpc: i64 = 1;
        var im: Transform = .identity;
        var sources: [4]Obj = undefined;
        var nsrc: usize = 1;
        var ncomp: usize = 1;
        var space: Space = .gray;
        var decode: ?[]const Obj = null;
        var polarity = false;
        const top = try it.peek(0);
        if (top.v == .dict and kind != .color) {
            const d = (try it.pop()).v.dict;
            w = intOf(it.getName(d, "Width")) orelse return error.Typecheck;
            h = intOf(it.getName(d, "Height")) orelse return error.Typecheck;
            bpc = if (kind == .mask) 1 else intOf(it.getName(d, "BitsPerComponent")) orelse return error.Typecheck;
            const m = it.getName(d, "ImageMatrix") orelse return error.Typecheck;
            if (m.v != .array) return error.Typecheck;
            im = try it.matrixOf(m.v.array);
            const multi = if (it.getName(d, "MultipleDataSources")) |o| o.v == .boolean and o.v.boolean else false;
            space = if (kind == .mask) .gray else it.gs.space;
            ncomp = space.comps();
            const src = it.getName(d, "DataSource") orelse return error.Typecheck;
            if (multi) {
                if (src.v != .array or src.v.array.len < ncomp or ncomp > 4) return error.Typecheck;
                for (0..ncomp) |k| sources[k] = it.arrayOf(src.v.array)[k];
                nsrc = ncomp;
            } else sources[0] = src;
            if (it.getName(d, "Decode")) |o| if (o.v == .array) {
                decode = it.arrayOf(o.v.array);
            };
            if (kind == .mask) polarity = if (decode) |dd| dd.len >= 1 and (numOf(dd[0]) orelse 0) == 1 else false;
        } else {
            if (kind == .color) {
                const n = try it.popInt();
                if (n != 1 and n != 3 and n != 4) return error.Rangecheck;
                ncomp = @intCast(n);
                const multi = try it.popBool();
                nsrc = if (multi) ncomp else 1;
                var k = nsrc;
                while (k > 0) {
                    k -= 1;
                    sources[k] = try it.pop();
                }
                space = switch (ncomp) {
                    1 => .gray,
                    3 => .rgb,
                    else => .cmyk,
                };
            } else sources[0] = try it.pop();
            im = try it.matrixOf(try it.popArray());
            if (kind == .mask) {
                polarity = try it.popBool();
                bpc = 1;
            } else bpc = try it.popInt();
            h = try it.popInt();
            w = try it.popInt();
        }
        if (w <= 0 or h <= 0) return error.Rangecheck;
        if (bpc != 1 and bpc != 2 and bpc != 4 and bpc != 8 and bpc != 12 and bpc != 16) return error.Rangecheck;
        const pixels = std.math.mul(u64, @intCast(w), @intCast(h)) catch return error.LimitCheck;
        if (pixels > it.limits.out.image.max_pixels) return error.LimitCheck;
        const uw: usize = @intCast(w);
        const uh: usize = @intCast(h);
        const bits: usize = @intCast(bpc);

        // Read the data whatever's drawn, so the program reads on after it.
        var planes: [4][]const u8 = undefined;
        var picture: ?jpeg.Image = null;
        for (0..nsrc) |k| {
            const comps = if (nsrc == 1) ncomp else 1;
            const row = (uw * comps * bits + 7) / 8;
            planes[k] = try it.readSource(sources[k], row * uh);
            if (sources[k].v == .file) if (it.files.items[sources[k].v.file].picture) |pic| {
                if (pic.width == uw and pic.height == uh) picture = pic;
            };
        }
        if (it.limits.out.text_only) return;
        // Security review of #978: every image's pixels counted against the page's decoded budget.
        it.drawn +|= uw * uh * 4;
        if (it.drawn > it.limits.out.max_decoded) return error.LimitCheck;
        const out = try it.a.alloc(u32, uw * uh);
        if (picture) |pic| {
            @memcpy(out, pic.pixels);
        } else {
            const maxv: f64 = @floatFromInt((@as(u32, 1) << @intCast(bits)) - 1);
            const color = it.gs.color;
            var comps: [8]f64 = undefined;
            for (0..uh) |y| for (0..uw) |x| {
                for (0..ncomp) |c| {
                    const plane = if (nsrc == 1) planes[0] else planes[c];
                    const per = if (nsrc == 1) ncomp else 1;
                    const idx = if (nsrc == 1) c else 0;
                    const row = (uw * per * bits + 7) / 8;
                    const v = sample(plane, y * row, (x * per + idx) * bits, bits);
                    var f = @as(f64, @floatFromInt(v)) / maxv;
                    // A mask's Decode is its polarity, taken already.
                    if (kind != .mask) if (decode) |dd| if (dd.len >= 2 * (c + 1)) {
                        const lo = numOf(dd[2 * c]) orelse 0;
                        const hi = numOf(dd[2 * c + 1]) orelse 1;
                        f = lo + f * (hi - lo);
                    };
                    if (space == .indexed and decode == null) f = @floatFromInt(v);
                    comps[c] = f;
                }
                const px: u32 = switch (kind) {
                    .mask => blk: {
                        const bit = comps[0] >= 0.5;
                        break :blk if (bit == polarity) premul(color) else 0;
                    },
                    else => premul(switch (space) {
                        .gray, .pattern => gray(clamp01(comps[0])),
                        .rgb => rgb(clamp01(comps[0]), clamp01(comps[1]), clamp01(comps[2])),
                        .cmyk => cmyk(clamp01(comps[0]), clamp01(comps[1]), clamp01(comps[2]), clamp01(comps[3])),
                        .indexed => |ix| it.indexColor(ix, @intFromFloat(@max(0, @min(comps[0], 4095)))),
                        .tinted => |t| try it.tint(t, comps[0..t.n]),
                    }),
                };
                out[y * uw + x] = px;
            };
        }
        // The unit square to image space (its first row at y = 1), then
        // to user space through the image matrix's inverse, then to the page.
        const inv = im.inverse() orelse return;
        const s: Transform = .{ .a = @floatFromInt(uw), .d = -@as(f32, @floatFromInt(uh)), .f = @floatFromInt(uh) };
        try it.room(1);
        try it.out.items.append(it.a, .{ .image = .{ .transform = s.then(inv).then(it.gs.ctm), .width = @intCast(uw), .height = @intCast(uh), .pixels = out } });
    }

    /// `n` bytes from an image's data source (zeros where it runs out).
    fn readSource(it: *Interp, src: Obj, n: usize) Err![]const u8 {
        try it.charge(n);
        const buf = try it.vm.alloc(u8, n);
        @memset(buf, 0);
        var got: usize = 0;
        switch (src.v) {
            .string => |r| {
                const s = it.bytesOf(r);
                if (s.len > 0) while (got < n) {
                    const k = @min(s.len, n - got);
                    @memcpy(buf[got..][0..k], s[0..k]);
                    got += k;
                };
            },
            .file => |id| got = try it.readRaw(id, buf),
            .array => while (got < n) {
                try it.callNow(src);
                const o = try it.pop();
                if (o.v != .string) return error.Typecheck;
                const s = it.bytesOf(o.v.string);
                if (s.len == 0) break;
                const k = @min(s.len, n - got);
                @memcpy(buf[got..][0..k], s[0..k]);
                got += k;
            },
            else => return error.Typecheck,
        }
        return buf;
    }

    // ---- Filters and eexec ----

    fn filter(it: *Interp) Err!void {
        const nameo = try it.pop();
        if (nameo.v != .name) return error.Typecheck;
        const name = it.names.items[nameo.v.name];
        // Parameters, if any (unread but for SubFileDecode's).
        var count: ?i64 = null;
        var eod: ?[]const u8 = null;
        if ((try it.peek(0)).v == .dict) {
            _ = try it.pop();
        } else if (std.mem.eql(u8, name, "SubFileDecode")) {
            const s = try it.pop();
            if (s.v == .string) eod = it.bytesOf(s.v.string);
            count = try it.popInt();
        }
        const src = try it.pop();
        switch (src.v) {
            .string, .file, .array => {},
            else => return error.Typecheck,
        }
        if (!known(name)) return error.Undefined;
        const depth: u8 = if (src.v == .file) it.files.items[src.v.file].depth + 1 else 0;
        if (depth > max_filter_depth) return error.LimitCheck;
        const file: File = .{ .s = .{ .bytes = &.{} }, .pending = .{ .src = src, .name = name, .count = count, .eod = eod }, .depth = depth };
        const id: u32 = @intCast(it.files.items.len);
        try it.files.append(it.vm, file);
        try it.push(.lit(.{ .file = id }));
    }

    /// A pending filter's data read from its source and decoded, now.
    fn materialize(it: *Interp, id: u32) Err!void {
        const pend = it.files.items[id].pending orelse return;
        it.files.items[id].pending = null;
        const name = pend.name;
        const src = pend.src;
        const eod = pend.eod;
        const count = pend.count;
        // The source's bytes up to the filter's end of data.
        const data: []const u8 = switch (src.v) {
            .string => |r| it.bytesOf(r),
            .file => |pid| blk: {
                try it.materialize(pid);
                const f = &it.files.items[pid];
                if (f.closed) break :blk "";
                const rest = f.s.bytes[f.s.pos..];
                const end = endOfData(name, rest, eod, count);
                f.s.pos += end.next;
                break :blk rest[0..end.len];
            },
            .array => blk: {
                var acc: std.ArrayList(u8) = .empty;
                while (acc.items.len < 1 << 24) {
                    try it.callNow(src);
                    const o = try it.pop();
                    if (o.v != .string or o.v.string.len == 0) break;
                    try it.charge(o.v.string.len);
                    try acc.appendSlice(it.vm, it.bytesOf(o.v.string));
                }
                break :blk acc.items;
            },
            else => return error.Typecheck,
        };
        const limit = @min(it.limits.max_vm -| it.used, 1 << 26);
        var file: File = .{ .s = .{ .bytes = &.{} } };
        if (std.mem.eql(u8, name, "DCTDecode") or std.mem.eql(u8, name, "DCT")) {
            const pic = jpeg.decode(it.vm, data, .{ .max_pixels = it.limits.out.image.max_pixels, .orient = false }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IOError,
            };
            try it.charge(pic.pixels.len * 4);
            // The picture's samples as RGB bytes, and the picture for `image`.
            const rgbs = try it.vm.alloc(u8, pic.pixels.len * 3);
            for (pic.pixels, 0..) |px, i| {
                rgbs[3 * i] = @truncate(px >> 16);
                rgbs[3 * i + 1] = @truncate(px >> 8);
                rgbs[3 * i + 2] = @truncate(px);
            }
            file = .{ .s = .{ .bytes = rgbs }, .picture = pic };
        } else if (std.mem.eql(u8, name, "SubFileDecode") or std.mem.eql(u8, name, "NullEncode")) {
            file = .{ .s = .{ .bytes = data } };
        } else {
            const pdf_name = if (std.mem.eql(u8, name, "ASCIIHexDecode") or std.mem.eql(u8, name, "ASCII85Decode") or std.mem.eql(u8, name, "RunLengthDecode") or std.mem.eql(u8, name, "LZWDecode") or std.mem.eql(u8, name, "FlateDecode")) name else return error.Undefined;
            const d = filters.decode(it.vm, data, &.{.{ .name = pdf_name }}, limit) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.IOError,
            };
            try it.charge(d.data.len);
            file = .{ .s = .{ .bytes = d.data } };
        }
        it.files.items[id] = file;
    }

    /// `file eexec`: a Type 1 font program's encrypted part. Its whole
    /// program (from its clear part's start through `cleartomark`) is
    /// read by the PDF reader's Type 1 code; the font dictionary the clear
    /// part left on the stack becomes the font, and the program reads on
    /// after it. Elsewhere, the decrypted part is run.
    fn eexec(it: *Interp) Err!void {
        const id = try it.popFile();
        if (id == 0) {
            const prog = it.files.items[0].s.bytes;
            const at = it.files.items[0].s.pos;
            const start = fontStart(prog, at);
            const end = fontEnd(prog, at) orelse prog.len;
            const face = type1.Type1.parse(it.vm, prog[start..end], null) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            it.files.items[0].s.pos = end;
            const d = (try it.peek(0)).v;
            if (d == .dict) {
                _ = try it.pop();
                if (face) |t| {
                    const fid: u32 = @intCast(it.faces.items.len);
                    try it.faces.append(it.vm, .{ .font = .{ .face = .{ .type1 = t }, .scale = t.scale }, .unit = t.scale });
                    try it.defIn(d.dict, try it.nameObj("FID"), .lit(.{ .fontid = fid }));
                    // Its CharStrings as the program would have made them (names to glyph numbers: the program's
                    // own aren't run), unless it has some: what a re-encoded copy shares, and what `known` asks.
                    const cs = it.getName(d.dict, "CharStrings") orelse blk: {
                        try it.workItems(t.names.len);
                        const nd = try it.newDict();
                        for (t.names, 0..) |gn, g| try it.defIn(nd, try it.nameObj(gn), .lit(.{ .int = @intCast(g) }));
                        const o: Obj = .lit(.{ .dict = nd });
                        try it.defIn(d.dict, try it.nameObj("CharStrings"), o);
                        break :blk o;
                    };
                    if (cs.v == .dict) try it.charstring_faces.put(it.vm, cs.v.dict, fid);
                }
                if (it.getName(d.dict, "FontName")) |n| try it.defIn(it.fontdir, n, .lit(.{ .dict = d.dict }));
            }
            return;
        }
        // Another file: decrypted and run.
        try it.materialize(id);
        const f = &it.files.items[id];
        const rest = f.s.bytes[f.s.pos..];
        const hex = rest.len >= 4 and std.ascii.isHex(rest[0]) and std.ascii.isHex(rest[1]) and std.ascii.isHex(rest[2]) and std.ascii.isHex(rest[3]);
        var raw: std.ArrayList(u8) = .empty;
        if (hex) {
            var half: ?u8 = null;
            for (rest) |c| {
                const v = std.fmt.charToDigit(c, 16) catch continue;
                if (half) |hh| {
                    try raw.append(it.vm, hh << 4 | v);
                    half = null;
                } else half = v;
            }
        } else try raw.appendSlice(it.vm, rest);
        try it.charge(raw.items.len);
        var r: u16 = 55665;
        for (raw.items) |*c| {
            const cipher = c.*;
            c.* = cipher ^ @as(u8, @truncate(r >> 8));
            r = (@as(u16, cipher) +% r) *% 52845 +% 22719;
        }
        const plain = raw.items[@min(4, raw.items.len)..];
        const nid: u32 = @intCast(it.files.items.len);
        try it.files.append(it.vm, .{ .s = .{ .bytes = plain }, .eexec_from = if (id == 0) f.s.pos else null, .eexec_hex = hex });
        try it.pushFrame(.{ .file = nid });
    }

    // ---- Fonts ----

    fn fallbackFace(it: *Interp, mono: bool) Err!u32 {
        const slot = if (mono) &it.mono else &it.sans;
        if (slot.*) |f| return f;
        const z = ZFont.parse(if (mono) bundled.mono else bundled.sans) catch unreachable;
        const id: u32 = @intCast(it.faces.items.len);
        try it.faces.append(it.vm, .{ .font = .{ .face = .{ .sfnt = z }, .scale = 1 / @as(f32, @floatFromInt(z.units_per_em)), .fallback = true }, .unit = 0.001 });
        slot.* = id;
        return id;
    }

    fn findfont(it: *Interp) Err!void {
        const key = try it.pop();
        if (try it.getIn(it.fontdir, key)) |f| return it.push(f);
        const name: []const u8 = switch (key.v) {
            .name => |n| it.names.items[n],
            .string => |r| it.bytesOf(r),
            else => return error.Typecheck,
        };
        // A font not here: one of zui's, under that name, as Ghostscript
        // substitutes one.
        const mono = std.mem.indexOf(u8, name, "Courier") != null or std.mem.indexOf(u8, name, "Mono") != null;
        const fid = try it.fallbackFace(mono);
        const d = try it.newDict();
        try it.defIn(d, try it.nameObj("FontName"), .lit(.{ .name = try it.intern(name) }));
        try it.defIn(d, try it.nameObj("FontType"), .lit(.{ .int = 1 }));
        try it.defIn(d, try it.nameObj("FontMatrix"), try it.newMatrix(.{ .a = 0.001, .d = 0.001 }));
        try it.defIn(d, try it.nameObj("Encoding"), it.std_enc);
        try it.defIn(d, try it.nameObj("PaintType"), .lit(.{ .int = 0 }));
        try it.defIn(d, try it.nameObj("FID"), .lit(.{ .fontid = fid }));
        try it.defIn(it.fontdir, key, .lit(.{ .dict = d }));
        try it.push(.lit(.{ .dict = d }));
    }

    fn makefont(it: *Interp, m: Transform) Err!void {
        const src = try it.popDict();
        const d = try it.newDict();
        const from = &it.dicts.items[src].map;
        try it.charge(from.count() * 48);
        try it.dicts.items[d].map.ensureTotalCapacity(it.vm, from.count());
        for (from.keys(), from.values()) |k, v| it.dicts.items[d].map.putAssumeCapacity(k, v);
        const fm = if (it.getName(src, "FontMatrix")) |o| (if (o.v == .array) it.matrixOf(o.v.array) catch Transform{ .a = 0.001, .d = 0.001 } else Transform{ .a = 0.001, .d = 0.001 }) else Transform{ .a = 0.001, .d = 0.001 };
        try it.defIn(d, try it.nameObj("FontMatrix"), try it.newMatrix(fm.then(m)));
        try it.push(.lit(.{ .dict = d }));
    }

    fn definefont(it: *Interp) Err!void {
        const font = try it.pop();
        const key = try it.pop();
        if (font.v != .dict) return error.Typecheck;
        const d = font.v.dict;
        if (it.getName(d, "FID") == null) {
            const ft = intOf(it.getName(d, "FontType")) orelse 1;
            if (ft == 3) {
                if (it.getName(d, "BuildChar") == null and it.getName(d, "BuildGlyph") == null) return error.InvalidFont;
                try it.defIn(d, try it.nameObj("FID"), .lit(.{ .fontid = std.math.maxInt(u32) }));
            } else if (ft == 42 and try it.type42(d)) {
                // Its TrueType program read.
            } else if (if (it.getName(d, "CharStrings")) |cs| (if (cs.v == .dict) it.charstring_faces.get(cs.v.dict) else null) else null) |fid| {
                // A copy of an embedded font (re-encoded): its face.
                try it.defIn(d, try it.nameObj("FID"), .lit(.{ .fontid = fid }));
            } else {
                // A Type 1 dictionary with no program read: zui's font.
                const name = if (it.getName(d, "FontName")) |n| (if (n.v == .name) it.names.items[n.v.name] else "") else "";
                const mono = std.mem.indexOf(u8, name, "Courier") != null;
                try it.defIn(d, try it.nameObj("FID"), .lit(.{ .fontid = try it.fallbackFace(mono) }));
            }
        }
        if (it.getName(d, "FontMatrix") == null) try it.defIn(d, try it.nameObj("FontMatrix"), try it.newMatrix(.{ .a = 0.001, .d = 0.001 }));
        try it.defIn(it.fontdir, key, font);
        try it.push(font);
    }

    /// A Type 42 font's TrueType program (its `sfnts` strings, an odd
    /// one's last byte padding) read: its FID set; false if it doesn't read.
    fn type42(it: *Interp, d: u32) Err!bool {
        const sf = it.getName(d, "sfnts") orelse return false;
        if (sf.v != .array) return false;
        var bytes: std.ArrayList(u8) = .empty;
        for (it.arrayOf(sf.v.array)) |o| {
            if (o.v != .string) return false;
            const b = it.bytesOf(o.v.string);
            try it.charge(b.len);
            try bytes.appendSlice(it.vm, b[0 .. b.len - b.len % 2]);
        }
        const z = ZFont.parse(bytes.items) catch return false;
        const fid: u32 = @intCast(it.faces.items.len);
        // Glyph space is the em (its FontMatrix the identity).
        try it.faces.append(it.vm, .{ .font = .{ .face = .{ .sfnt = z }, .scale = 1 / @as(f32, @floatFromInt(z.units_per_em)) }, .unit = 1 });
        try it.defIn(d, try it.nameObj("FID"), .lit(.{ .fontid = fid }));
        return true;
    }

    const Show = struct {
        draw: bool = true,
        charpath: bool = false,
        a: [2]f32 = .{ 0, 0 },
        c: [2]f32 = .{ 0, 0 },
        ch: ?u8 = null,
        widths: ?Obj = null,
        widths_kind: enum { x, y, xy } = .x,
        kern: ?Obj = null,
    };

    /// Shows (or measures) `s` in the current font from the current
    /// point; the width in user space.
    fn showText(it: *Interp, s: []const u8, how: Show) Err!Point {
        const fd = it.gs.font orelse blk: {
            try it.push(try it.nameObj("Helvetica"));
            try it.findfont();
            try it.makefont(.scaling(12, 12));
            const d = try it.popDict();
            it.gs.font = d;
            break :blk d;
        };
        const measure = !how.draw and !how.charpath;
        if (!measure and it.gs.cur == null) return error.NoCurrentPoint;
        const fm = if (it.getName(fd, "FontMatrix")) |o| (if (o.v == .array) try it.matrixOf(o.v.array) else return error.InvalidFont) else return error.InvalidFont;
        const enc: []const Obj = if (it.getName(fd, "Encoding")) |o| (if (o.v == .array) it.arrayOf(o.v.array) else &.{}) else &.{};
        const ft = intOf(it.getName(fd, "FontType")) orelse 1;
        const fid: ?u32 = if (it.getName(fd, "FID")) |o| (if (o.v == .fontid and o.v.fontid < it.faces.items.len) o.v.fontid else null) else null;
        const face: ?Face = if (ft == 3) null else if (fid) |f| it.faces.items[f] else it.faces.items[try it.fallbackFace(false)];
        const ctm = it.gs.ctm;
        const lin: Transform = .{ .a = ctm.a, .b = ctm.b, .c = ctm.c, .d = ctm.d };
        const start = it.gs.cur orelse ctm.apply(.{ .x = 0, .y = 0 });
        var cp = start;
        var total: Point = .{ .x = 0, .y = 0 };
        // Text for search: each code's character.
        var text: std.ArrayList(u8) = .empty;
        var carets: std.ArrayList(f32) = .empty;
        const keep_text = how.draw and !it.limits.out.text_only or how.draw;
        const widths: []const Obj = if (how.widths) |o| switch (o.v) {
            .array => |r| it.arrayOf(r),
            else => &.{},
        } else &.{};
        var wi: usize = 0;
        for (s, 0..) |code, i| {
            try it.tick();
            const gname: []const u8 = if (code < enc.len and enc[code].v == .name) it.names.items[enc[code].v.name] else ".notdef";
            var adv: Point = .{ .x = 0, .y = 0 }; // user space
            if (face) |f| {
                // A Type 42 font's glyphs by its CharStrings' numbers.
                const g = if (ft == 42) it.charIndex(fd, gname) orelse glyphOf(f, gname) else glyphOf(f, gname);
                const wx = f.font.advance(g) / f.unit;
                adv = fm.apply(.{ .x = wx, .y = 0 });
                adv = .{ .x = adv.x - fm.e, .y = adv.y - fm.f };
                // Review of #1112: text alone (a search) makes no outline; charpath's path still needs one.
                if (!measure and (how.charpath or !it.limits.out.text_only)) {
                    var segs: std.ArrayList(Segment) = .empty;
                    // Review of #1112: charpath's outline is the VM's, let go once in the path; a drawn one the page's.
                    const holder = if (how.charpath) it.vm else it.a;
                    defer if (how.charpath) segs.deinit(it.vm);
                    try f.font.outline(holder, g, &segs);
                    if (how.charpath) try it.charge(segs.items.len * @sizeOf(Segment));
                    const glyph = (Transform{ .a = 1 / f.unit, .d = 1 / f.unit }).then(fm).then(lin).then(.translation(cp.x, cp.y));
                    if (how.charpath) {
                        for (segs.items) |sg| try it.addSeg(mapSeg(sg, glyph));
                    } else if (segs.items.len > 0 and !it.limits.out.text_only) {
                        try it.pageSegments(segs.items.len);
                        try it.room(1);
                        try it.out.items.append(it.a, .{ .shape = .{ .segments = segs.items, .paint = .{ .solid = it.gs.color }, .transform = glyph } });
                    }
                }
            } else {
                adv = try it.type3Glyph(fd, code, gname, fm, cp, measure);
            }
            if (how.ch) |ch| if (ch == code) {
                adv.x += how.c[0];
                adv.y += how.c[1];
            };
            adv.x += how.a[0];
            adv.y += how.a[1];
            if (widths.len > 0) {
                const wx: f32 = if (how.widths_kind != .y) @floatCast(numOf(if (wi < widths.len) widths[wi] else Obj.lit(.null)) orelse 0) else 0;
                if (how.widths_kind != .y) wi += 1;
                const wy: f32 = if (how.widths_kind != .x) @floatCast(numOf(if (wi < widths.len) widths[wi] else Obj.lit(.null)) orelse 0) else 0;
                if (how.widths_kind != .x) wi += 1;
                adv = .{ .x = wx, .y = wy };
            }
            const dev = lin.apply(adv);
            if (keep_text and !measure) {
                const along = @sqrt((cp.x - start.x) * (cp.x - start.x) + (cp.y - start.y) * (cp.y - start.y));
                var buf: [4]u8 = undefined;
                // A name with no character (a Type 3 font's own): its code, if printable.
                const u = encodings.unicode(gname) orelse if (code >= 0x20 and code < 0x7f) code else '?';
                const n = std.unicode.utf8Encode(u, &buf) catch 1;
                for (0..n) |_| try carets.append(it.vm, along);
                try text.appendSlice(it.vm, buf[0..n]);
            }
            cp = .{ .x = cp.x + dev.x, .y = cp.y + dev.y };
            total = .{ .x = total.x + adv.x, .y = total.y + adv.y };
            if (how.kern) |proc| if (i + 1 < s.len) {
                it.gs.cur = cp;
                try it.pushInt(code);
                try it.pushInt(s[i + 1]);
                try it.callNow(proc);
                cp = it.gs.cur orelse cp;
            };
        }
        if (!measure) it.gs.cur = cp;
        if (how.draw and text.items.len > 0) try it.addSpan(text.items, carets.items, start, cp, fm, lin, face);
        return total;
    }

    fn charIndex(it: *Interp, fd: u32, name: []const u8) ?u16 {
        const cs = it.getName(fd, "CharStrings") orelse return null;
        if (cs.v != .dict) return null;
        const v = it.getName(cs.v.dict, name) orelse return null;
        return if (v.v == .int and v.v.int >= 0 and v.v.int <= 0xffff) @intCast(v.v.int) else null;
    }

    fn addSpan(it: *Interp, text: []const u8, carets: []const f32, start: Point, end: Point, fm: Transform, lin: Transform, face: ?Face) Err!void {
        if (it.out.spans.items.len >= it.limits.out.max_spans) return;
        it.span_bytes += text.len;
        if (it.span_bytes > it.limits.out.max_text) return;
        const unit: f32 = if (face) |f| f.unit else 0.001;
        const fml: Transform = .{ .a = fm.a, .b = fm.b, .c = fm.c, .d = fm.d };
        const up = fml.then(lin).apply(.{ .x = 0, .y = 1 / unit });
        const size = @sqrt(up.x * up.x + up.y * up.y);
        const dx = end.x - start.x;
        const dy = end.y - start.y;
        const width = @sqrt(dx * dx + dy * dy);
        const across = fml.then(lin).apply(.{ .x = 1, .y = 0 });
        const al = @sqrt(across.x * across.x + across.y * across.y);
        const dir: Point = if (width > 0) .{ .x = dx / width, .y = dy / width } else if (al > 0) .{ .x = across.x / al, .y = across.y / al } else .{ .x = 1, .y = 0 };
        const cs = try it.a.alloc(f32, text.len + 1);
        @memcpy(cs[0..text.len], carets);
        cs[text.len] = width;
        try it.out.spans.append(it.a, .{
            .text = try it.a.dupe(u8, text),
            .x = start.x,
            .y = start.y,
            .size = if (std.math.isFinite(size)) size else 0,
            .width = width,
            .carets = cs,
            .dir = dir,
            .up = if (size > 0) .{ .x = up.x / size, .y = up.y / size } else .{ .x = 0, .y = 1 },
        });
    }

    fn showGlyphName(it: *Interp, name: []const u8) Err!void {
        // A one-code encoding naming the glyph, shown through `show`.
        const fd = it.gs.font orelse return error.InvalidFont;
        const enc_key = try it.nameObj("Encoding");
        const old = try it.getIn(fd, enc_key);
        const r = try it.newArray(1);
        it.arrayOf(r)[0] = try it.nameObj(name);
        try it.defIn(fd, enc_key, .lit(.{ .array = r }));
        defer if (old) |o| it.defIn(fd, enc_key, o) catch {};
        _ = try it.showText(&.{0}, .{});
    }

    /// A Type 3 glyph run by its font's procedure; its advance in user space.
    fn type3Glyph(it: *Interp, fd: u32, code: u8, gname: []const u8, fm: Transform, cp: Point, measure: bool) Err!Point {
        const glyph_proc = it.getName(fd, "BuildGlyph");
        const char_proc = it.getName(fd, "BuildChar");
        if (glyph_proc == null and char_proc == null) return error.InvalidFont;
        try it.gsave(false);
        defer it.grestore() catch {};
        const lin: Transform = .{ .a = it.gs.ctm.a, .b = it.gs.ctm.b, .c = it.gs.ctm.c, .d = it.gs.ctm.d };
        it.gs.ctm = fm.then(lin).then(.translation(cp.x, cp.y));
        it.gs.path.clearRetainingCapacity();
        it.gs.cur = null;
        // Review of #1112: a glyph's width its own, a glyph shown inside it keeping its own.
        const outer_width = it.char_width;
        defer it.char_width = outer_width;
        it.char_width = null;
        const items = it.out.items.items.len;
        try it.push(.lit(.{ .dict = fd }));
        if (glyph_proc) |p| {
            try it.push(try it.nameObj(gname));
            try it.callNow(p);
        } else {
            try it.pushInt(code);
            try it.callNow(char_proc.?);
        }
        // Measured only: what it drew taken back.
        if (measure) {
            while (it.out.items.items.len > items) {
                if (it.out.items.pop().? == .group) it.groups -|= 1;
            }
            it.gs.opened = 0;
        }
        const w = it.char_width orelse .{ 0, 0 };
        const fml: Transform = .{ .a = fm.a, .b = fm.b, .c = fm.c, .d = fm.d };
        return fml.apply(.{ .x = @floatCast(w[0]), .y = @floatCast(w[1]) });
    }
};

// ---- Helpers ----

fn glyphOf(f: Face, name: []const u8) u16 {
    return switch (f.font.face) {
        .type1 => |*t| t.glyphNamed(name) orelse 0,
        .sfnt => |*z| if (encodings.unicode(name)) |u| z.glyphIndex(u) else 0,
        .cff => |*c| c.glyphNamed(name) orelse 0,
    };
}

fn intOf(o: ?Obj) ?i64 {
    const v = o orelse return null;
    return switch (v.v) {
        .int => |i| i,
        .real => |r| if (std.math.isFinite(r) and @abs(r) < 1e15) @intFromFloat(r) else null,
        else => null,
    };
}

fn finite(p: Point) error{Rangecheck}!void {
    if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y) or @abs(p.x) > 1e7 or @abs(p.y) > 1e7) return error.Rangecheck;
}

fn clamp01(v: f64) f64 {
    return if (v > 0) @min(v, 1) else 0;
}

fn byte(v: f64) u8 {
    return @intFromFloat(@round(clamp01(v) * 255));
}

fn gray(g: f64) Color {
    return .{ .r = byte(g), .g = byte(g), .b = byte(g) };
}

fn rgb(r: f64, g: f64, b: f64) Color {
    return .{ .r = byte(r), .g = byte(g), .b = byte(b) };
}

fn cmyk(c: f64, m: f64, y: f64, k: f64) Color {
    return rgb(1 - @min(1, c + k), 1 - @min(1, m + k), 1 - @min(1, y + k));
}

fn hsb(h: f64, s: f64, v: f64) Color {
    const i = @floor(h * 6);
    const f = h * 6 - i;
    const p = v * (1 - s);
    const q = v * (1 - s * f);
    const t = v * (1 - s * (1 - f));
    return switch (@as(u8, @intFromFloat(@mod(i, 6)))) {
        0 => rgb(v, t, p),
        1 => rgb(q, v, p),
        2 => rgb(p, v, t),
        3 => rgb(p, q, v),
        4 => rgb(t, p, v),
        else => rgb(v, p, q),
    };
}

fn premul(c: Color) u32 {
    return 0xff000000 | @as(u32, c.r) << 16 | @as(u32, c.g) << 8 | c.b;
}

/// Sample `bits` wide at bit `at` of the row starting at byte `row`.
fn sample(plane: []const u8, row: usize, at: usize, bits: usize) u32 {
    const b = row + at / 8;
    if (bits == 8 or bits == 16) {
        if (b + bits / 8 > plane.len) return 0;
        return if (bits == 8) plane[b] else if (bits == 16) @as(u32, plane[b]) << 8 | plane[b + 1] else 0;
    }
    if (bits == 12) {
        if (b + 1 >= plane.len) return 0;
        const v = @as(u32, plane[b]) << 8 | plane[b + 1];
        return if (at % 8 == 0) v >> 4 else v & 0xfff;
    }
    if (b >= plane.len) return 0;
    const shift: u3 = @intCast(8 - bits - at % 8);
    return (plane[b] >> shift) & ((@as(u32, 1) << @intCast(bits)) - 1);
}

fn segPoints(s: Segment) [3]?Point {
    return switch (s) {
        .move, .line => |p| .{ p, null, null },
        .quad => |q| .{ q.c, q.to, null },
        .cubic => |c| .{ c.c1, c.c2, c.to },
        .close => .{ null, null, null },
    };
}

fn segEnd(s: Segment) ?Point {
    return switch (s) {
        .move, .line => |p| p,
        .quad => |q| q.to,
        .cubic => |c| c.to,
        .close => null,
    };
}

fn mapSeg(s: Segment, t: Transform) Segment {
    return switch (s) {
        .move => |p| .{ .move = t.apply(p) },
        .line => |p| .{ .line = t.apply(p) },
        .quad => |q| .{ .quad = .{ .c = t.apply(q.c), .to = t.apply(q.to) } },
        .cubic => |c| .{ .cubic = .{ .c1 = t.apply(c.c1), .c2 = t.apply(c.c2), .to = t.apply(c.to) } },
        .close => .close,
    };
}

fn boxOf(segs: []const Segment) content.Box {
    var lo: Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
    var hi: Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
    for (segs) |s| for (segPoints(s)) |q| if (q) |p| {
        lo = .{ .x = @min(lo.x, p.x), .y = @min(lo.y, p.y) };
        hi = .{ .x = @max(hi.x, p.x), .y = @max(hi.y, p.y) };
    };
    if (!std.math.isFinite(lo.x)) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = lo.x, .y = lo.y, .w = hi.x - lo.x, .h = hi.y - lo.y };
}

/// The filters `filter` makes.
fn known(name: []const u8) bool {
    for ([_][]const u8{ "ASCIIHexDecode", "ASCII85Decode", "RunLengthDecode", "LZWDecode", "FlateDecode", "DCTDecode", "SubFileDecode", "NullEncode" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const End = struct { len: usize, next: usize };

/// Where a filter reading `rest` of a file stops: the data's length, and
/// how far the file moves on.
fn endOfData(name: []const u8, rest: []const u8, eod: ?[]const u8, count: ?i64) End {
    if (std.mem.eql(u8, name, "ASCIIHexDecode")) {
        const e = std.mem.indexOfScalar(u8, rest, '>') orelse return .{ .len = rest.len, .next = rest.len };
        return .{ .len = e + 1, .next = e + 1 };
    }
    if (std.mem.eql(u8, name, "ASCII85Decode")) {
        const e = std.mem.indexOf(u8, rest, "~>") orelse return .{ .len = rest.len, .next = rest.len };
        return .{ .len = e + 2, .next = e + 2 };
    }
    if (std.mem.eql(u8, name, "SubFileDecode")) {
        if (eod) |m| if (m.len > 0) {
            // ponytail: the count'th occurrence: the first.
            const e = std.mem.indexOf(u8, rest, m) orelse return .{ .len = rest.len, .next = rest.len };
            return .{ .len = e, .next = e + m.len };
        };
        if (count) |c| if (c > 0) {
            const n: usize = @intCast(@min(c, @as(i64, @intCast(rest.len))));
            return .{ .len = n, .next = n };
        };
    }
    return .{ .len = rest.len, .next = rest.len };
}

/// Where a Type 1 program whose `eexec` is at `at` starts in `prog`: its
/// `%!` comment, else its font dictionary's `dict begin`.
fn fontStart(prog: []const u8, at: usize) usize {
    const before = prog[0..at];
    var best: ?usize = null;
    for ([_][]const u8{ "%!PS-AdobeFont", "%!FontType1" }) |m| {
        if (std.mem.lastIndexOf(u8, before, m)) |i| best = @max(best orelse 0, i);
    }
    if (best) |b| return b;
    var i = before.len;
    while (std.mem.lastIndexOf(u8, before[0..i], "dict begin")) |k| {
        if (k < 4 or !std.mem.endsWith(u8, std.mem.trimEnd(u8, before[0..k], " "), "dup")) return std.mem.lastIndexOfAny(u8, before[0..k], "\r\n") orelse 0;
        i = k;
    }
    return 0;
}

/// Where a Type 1 program whose `eexec` is at `at` ends: past the
/// `cleartomark` after its zeros.
fn fontEnd(prog: []const u8, at: usize) ?usize {
    var i = at;
    while (std.mem.indexOfPos(u8, prog, i, "0000000000000000000000000000000000000000000000000000000000000000")) |z| {
        // Review of #1112: the zeros and white space walked once, to what follows them: one pass however many
        // runs there are.
        var j = z;
        while (j < prog.len and (prog[j] == '0' or scan.isSpace(prog[j]))) j += 1;
        if (std.mem.startsWith(u8, prog[j..], "cleartomark")) return j + "cleartomark".len;
        i = @max(j, z + 1);
    }
    return null;
}

/// PostScript's ISOLatin1Encoding (PLRM E.5) code `c`'s glyph name.
fn isoLatin1(c: u8) ?[]const u8 {
    return switch (c) {
        0x27 => "quoteright",
        0x60 => "quoteleft",
        0x90 => "dotlessi",
        0x91 => "grave",
        0x92 => "acute",
        0x93 => "circumflex",
        0x94 => "tilde",
        0x95 => "macron",
        0x96 => "breve",
        0x97 => "dotaccent",
        0x98 => "dieresis",
        0x9a => "ring",
        0x9b => "cedilla",
        0x9d => "hungarumlaut",
        0x9e => "ogonek",
        0x9f => "caron",
        0xa0 => "space",
        0xad => "hyphen",
        0x80...0x8f, 0x99, 0x9c => null,
        else => if (c >= 0xa1) encodings.win_ansi[c] else encodings.name(.standard, c),
    };
}

// ---- Tests ----

const testing = std.testing;

const Run = struct {
    arena: std.heap.ArenaAllocator,
    out: content.Output = .{},
    it: Interp = undefined,

    fn deinit(r: *Run) void {
        r.arena.deinit();
    }
};

fn testRun(program: []const u8) !*Run {
    const r = try testing.allocator.create(Run);
    r.* = .{ .arena = .init(testing.allocator) };
    errdefer {
        r.arena.deinit();
        testing.allocator.destroy(r);
    }
    r.it = try Interp.init(r.arena.allocator(), r.arena.allocator(), &r.out, program, .{});
    try r.it.runProgram();
    return r;
}

fn done(r: *Run) void {
    r.arena.deinit();
    testing.allocator.destroy(r);
}

fn expectStack(program: []const u8, want: []const f64) !void {
    const r = try testRun(program);
    defer done(r);
    try testing.expectEqual(want.len, r.it.os.items.len);
    for (want, r.it.os.items) |w, o| try testing.expectApproxEqAbs(w, Interp.numOf(o) orelse return error.TestUnexpectedResult, 1e-6);
}

test "ps interp (#978): stack, arithmetic and control as PLRM 8.2 defines them" {
    try expectStack("1 2 add 7 3 sub 2.5 4 mul", &.{ 3, 4, 10 });
    try expectStack("7 2 idiv -7 2 mod 1 2 div", &.{ 3, -1, 0.5 });
    try expectStack("1 2 3 3 -1 roll", &.{ 2, 3, 1 });
    try expectStack("1 2 3 2 copy 4 index", &.{ 1, 2, 3, 2, 3, 1 });
    try expectStack("0 1 1 10 { add } for", &.{55});
    try expectStack("0 10 { 1 add } repeat", &.{10});
    try expectStack("0 { 1 add dup 5 eq { exit } if } loop", &.{5});
    try expectStack("0 [ 1 2 3 ] { add } forall", &.{6});
    try expectStack("/f { dup 1 le { pop 1 } { dup 1 sub f mul } ifelse } def 5 f", &.{120});
    try expectStack("1 0 0.5 { } for", &.{});
    try expectStack("0 1.0 -0.25 0 { add } for", &.{2.5});
    try expectStack("3 dup 2 gt { 10 } { 20 } ifelse", &.{ 3, 10 });
    try expectStack("90 sin 0 cos 1 0 atan 2 0.5 exp", &.{ 1, 1, 90, 1.4142135 });
    try expectStack("9223372036854775807 1 add 0 gt { 1 } if", &.{1});
    try expectStack("1 2 3 count", &.{ 1, 2, 3, 3 });
    try expectStack("[2 0 0 2 5 5] concat 1 1 transform 3 3 matrix scale 0 get", &.{ 7, 7, 3 });
    try expectStack("mark 1 2 counttomark exch pop exch pop exch pop", &.{2});
    try expectStack("5 1 bitshift 8 -2 bitshift 6 3 and 6 3 or 6 3 xor", &.{ 10, 2, 2, 7, 5 });
}

test "ps interp: dictionaries, strings, names, stopped and errors" {
    try expectStack("/d 4 dict def d /x 7 put d /x get d /y known { 1 } { 0 } ifelse", &.{ 7, 0 });
    try expectStack("<< /a 1 /b 2 >> dup length exch /b get", &.{ 2, 2 });
    try expectStack("/x 1 def /x 2 store x", &.{2});
    try expectStack("/x where { pop 1 } { 0 } ifelse", &.{0});
    try expectStack("(hello) length (hello) 1 3 getinterval length", &.{ 5, 3 });
    try expectStack("(abcabc) (ca) search pop length exch pop exch length", &.{ 2, 2 });
    try expectStack("(abc) dup 0 65 put 0 get", &.{65});
    try expectStack("{ 1 0 div } stopped { 2 } if", &.{ 1, 0, 2 });
    try expectStack("{ undefinedname } stopped { 3 } if", &.{3});
    try expectStack("{ 1 stop 2 } stopped { 4 } if", &.{ 1, 4 });
    try expectStack("12 10 string cvs length", &.{2});
    try expectStack("1 gcheck { 1 } { 0 } ifelse 1 array gcheck { 1 } { 0 } ifelse", &.{ 1, 0 });
    try expectStack("(3.5) cvr (42) cvi 2.7 cvi -2.7 cvi", &.{ 3.5, 42, 2, -2 });
    try expectStack("/p { 1 add } bind def 1 p", &.{2});
    try expectStack("(1 2 add) cvx exec", &.{3});
    try expectStack("(  42 rest) token pop exch pop", &.{42});
    // An error nothing catches ends the program; what ran is kept.
    try expectStack("1 2 undefinedname 3", &.{ 1, 2 });
    // Files outside the program are refused.
    try expectStack("{ (/etc/passwd) (r) file } stopped { pop pop 9 } if", &.{9});
    // A failing operator's operands stay.
    try expectStack("{ 1 0 idiv } stopped pop", &.{ 1, 0 });
}

test "ps interp: paths filled and stroked through the CTM, clips as groups, showpage ends it" {
    const r = try testRun(
        \\0.5 setgray 10 10 moveto 100 10 lineto 100 50 lineto closepath fill
        \\gsave 2 2 scale 1 0 0 setrgbcolor 5 setlinewidth 0 0 moveto 10 10 lineto stroke grestore
        \\gsave 0 0 50 50 rectclip 0 0 1 setrgbcolor 0 0 100 100 rectfill grestore
        \\newpath 50 50 20 0 360 arc fill
        \\showpage 1 0 0 setrgbcolor 0 0 10 10 rectfill
    );
    defer done(r);
    const items = r.out.items.items;
    try testing.expectEqual(@as(usize, 6), items.len);
    try testing.expectEqual(@as(u8, 128), items[0].shape.paint.solid.r);
    try testing.expectEqual(@as(f32, 100), items[0].shape.segments[1].line.x);
    // The stroke in user space, its width there, the CTM its transform.
    try testing.expectEqual(@as(f32, 5), items[1].shape.stroke.?.width);
    try testing.expectEqual(@as(f32, 2), items[1].shape.transform.a);
    try testing.expectEqual(@as(f32, 10), items[1].shape.segments[1].line.x);
    try testing.expect(items[2] == .group and items[2].group.clip != null);
    try testing.expectEqual(@as(u8, 255), items[3].shape.paint.solid.b);
    try testing.expect(items[4] == .end_group);
    // The circle: a move, four cubics, ending where it began.
    const c = items[5].shape.segments;
    try testing.expectEqual(@as(usize, 5), c.len);
    try testing.expectApproxEqAbs(@as(f32, 70), c[4].cubic.to.x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 50), c[4].cubic.to.y, 1e-3);
}

test "ps interp: text in the standard fonts drawn with zui's, as spans; stringwidth; Type 3 fonts by their procedures" {
    const r = try testRun(
        \\/Helvetica findfont 20 scalefont setfont 10 100 moveto (Hi) show
        \\(Hi) stringwidth pop /w exch def
        \\/T3 << /FontType 3 /FontMatrix [0.01 0 0 0.01 0 0] /FontBBox [0 0 100 100]
        \\  /Encoding 256 array dup 65 /box put
        \\  /BuildChar { pop pop 100 0 0 0 100 100 setcachedevice 0 0 100 100 rectfill } >> definefont pop
        \\/T3 findfont 10 scalefont setfont 0 0 moveto (AA) show currentpoint
    );
    defer done(r);
    // Two glyphs of Inter, then the Type 3 boxes (each 10 × 10 at its pen).
    const items = r.out.items.items;
    try testing.expectEqual(@as(usize, 4), items.len);
    try testing.expectEqual(@as(usize, 2), r.out.spans.items.len);
    try testing.expectEqualStrings("Hi", r.out.spans.items[0].text);
    try testing.expectApproxEqAbs(@as(f32, 20), r.out.spans.items[0].size, 1e-3);
    try testing.expectEqualStrings("AA", r.out.spans.items[1].text);
    const os = r.it.os.items;
    try testing.expectApproxEqAbs(@as(f64, 20), Interp.numOf(os[0]).?, 1e-4); // two advances of 10
    try testing.expectApproxEqAbs(@as(f64, 0), Interp.numOf(os[1]).?, 1e-4);
    const w = Interp.numOf((try r.it.getIn(r.it.userdict, try r.it.nameObj("w"))).?).?;
    try testing.expect(w > 10 and w < 30);
    // The second box at x = 10.
    try testing.expectApproxEqAbs(@as(f32, 10), items[3].shape.segments[0].move.x, 1e-3);
}

test "ps interp: images from strings, procedures and currentfile, masks, colorimage" {
    const r = try testRun(
        \\gsave 10 10 scale 2 2 8 [2 0 0 -2 0 2] <00ff80c0> image grestore
        \\gsave 4 4 scale 4 1 true [4 0 0 1 0 0] { <a0> } imagemask grestore
        \\2 1 8 [2 0 0 1 0 0] currentfile /ASCIIHexDecode filter false 3 colorimage
        \\ff0000 00ff00>
        \\1 1 0 setrgbcolor 0 0 5 5 rectfill
    );
    defer done(r);
    const items = r.out.items.items;
    try testing.expectEqual(@as(usize, 4), items.len);
    const g = items[0].image;
    try testing.expectEqual(@as(u32, 2), g.width);
    try testing.expectEqualSlices(u32, &.{ 0xff000000, 0xffffffff, 0xff808080, 0xffc0c0c0 }, g.pixels);
    // [w 0 0 -h 0 h]: the unit square is user space, its first row at the top; then the CTM.
    try testing.expectEqual(Transform{ .a = 10, .d = 10 }, g.transform);
    // 1010: painted where the bit is 1, transparent elsewhere.
    try testing.expectEqualSlices(u32, &.{ 0xff000000, 0, 0xff000000, 0 }, items[1].image.pixels);
    // The dictionary form: Decode [1 0] is that polarity, [0 1] the other.
    for ([_][]const u8{ "[1 0]", "[0 1]" }, [_][4]u32{ .{ 0xff000000, 0, 0xff000000, 0 }, .{ 0, 0xff000000, 0, 0xff000000 } }) |dec, want| {
        var prog: [200]u8 = undefined;
        const text = try std.fmt.bufPrint(&prog, "<< /ImageType 1 /Width 4 /Height 1 /ImageMatrix [4 0 0 1 0 0] /DataSource <a0> /Decode {s} >> imagemask", .{dec});
        const m = try testRun(text);
        defer done(m);
        try testing.expectEqualSlices(u32, &want, m.out.items.items[0].image.pixels);
    }
    try testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff00ff00 }, items[2].image.pixels);
    // The program read on after the data.
    try testing.expectEqual(@as(u8, 255), items[3].shape.paint.solid.g);
}

test "ps interp: limits end runaway programs; deep recursion, huge allocations, stack floods" {
    for ([_][]const u8{
        "{ } loop",
        "/f { f } def f",
        "/f { 1 f } def f",
        "{ 1 } loop",
        "0 1 1e30 { pop } for",
        "1000000000 string",
        "1 1 1000000 { 1000 array pop } for",
        "1 1 1000000 { pop (abcdefghijklmnopqrstuvwxyz) 26 string copy pop } for",
        "/d 1 dict def 0 1 2000000 { d exch dup put } for",
        "{ 10 10 moveto 20 20 lineto } loop",
        // Left saved at the end: every level let go.
        "save gsave save 0 0 10 10 rectclip",
    }) |p| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var out: content.Output = .{};
        var it = try Interp.init(arena.allocator(), arena.allocator(), &out, p, .{ .max_ops = 1 << 20, .max_vm = 8 << 20 });
        try it.runProgram();
    }
}

fn runAll(gpa: std.mem.Allocator, program: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var out: content.Output = .{};
    var it = try Interp.init(arena.allocator(), arena.allocator(), &out, program, .{ .max_ops = 1 << 18, .max_vm = 4 << 20 });
    try it.runProgram();
}

test "ps interp: every prefix and flipped bytes of a real program never panic; out of memory anywhere leaks nothing" {
    const file = @embedFile("../testdata/ps/shapes.eps");
    for (0..file.len) |n| try runAll(testing.allocator, file[0..n]);
    var buf: [file.len]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(978);
    for (0..400) |_| {
        buf = file.*;
        for (0..3) |_| buf[prng.random().uintLessThan(usize, buf.len)] = prng.random().int(u8);
        try runAll(testing.allocator, &buf);
    }
    try testing.checkAllAllocationFailures(testing.allocator, runAll, .{file});
}

test "ps interp: an embedded Type 1 font read at its eexec (binary or hex), defined under its FontName, its glyphs drawn" {
    const op = type1.op;
    // Review of #1112: also a re-encoded copy (every entry but FID, as fonts are re-encoded) drawing with its face.
    for ([_]bool{ false, true }) |hex| for ([_]bool{ false, true }) |copy| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // A: a 500-unit square from its side bearing 100; B: a triangle.
        const font = try type1.testProgram(a, &.{
            .{ ".notdef", &.{ 0, 250, op.hsbw, op.endchar } },
            .{ "A", &.{ 100, 700, op.hsbw, 0, 0, op.rmoveto, 500, op.hlineto, 500, op.vlineto, -500, op.hlineto, op.closepath, op.endchar } },
            .{ "B", &.{ 0, 600, op.hsbw, 0, 0, op.rmoveto, 600, 0, op.rlineto, -300, 600, op.rlineto, op.closepath, op.endchar } },
        }, &.{}, hex);
        // As fonts come: a dictionary begun, its name, then eexec and 512 zeros.
        var prog: std.ArrayList(u8) = .empty;
        const nl = std.mem.indexOfScalar(u8, font, '\n').? + 1;
        try prog.appendSlice(a, font[0..nl]);
        try prog.appendSlice(a, "12 dict begin /FontName /ZuiTest def /FontType 1 def /PaintType 0 def\n");
        const ee = std.mem.indexOf(u8, font, "currentfile eexec").?;
        try prog.appendSlice(a, font[nl..ee]);
        try prog.appendSlice(a, "currentdict end currentfile eexec\n");
        const zeros = std.mem.indexOf(u8, font, "\n0000000000000000").?;
        try prog.appendSlice(a, font[ee + "currentfile eexec\n".len .. zeros]);
        try prog.append(a, '\n');
        for (0..8) |_| {
            try prog.appendNTimes(a, '0', 64);
            try prog.append(a, '\n');
        }
        try prog.appendSlice(a, "cleartomark\n");
        if (copy) try prog.appendSlice(a, "/ZuiTest findfont dup length dict begin { 1 index /FID ne { def } { pop pop } ifelse } forall currentdict end /ZuiCopy exch definefont pop /ZuiCopy findfont 10 scalefont setfont 20 30 moveto (AB) show currentpoint\n") else try prog.appendSlice(a, "/ZuiTest findfont 10 scalefont setfont 20 30 moveto (AB) show currentpoint\n");
        var out: content.Output = .{};
        var it = try Interp.init(a, a, &out, prog.items, .{});
        try it.runProgram();
        try testing.expectEqual(@as(?Err, null), it.last_error);
        try testing.expectEqual(@as(usize, 2), out.items.items.len);
        // A's square: its first point at its side bearing, 1 unit (100 / 1000 × 10) past the pen.
        const sq = out.items.items[0].shape;
        const first = sq.transform.apply(sq.segments[0].move);
        try testing.expectApproxEqAbs(@as(f32, 21), first.x, 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 30), first.y, 1e-3);
        // The pen after both: 20 + 7 + 6.
        try testing.expectApproxEqAbs(@as(f64, 33), Interp.numOf(it.os.items[0]).?, 1e-4);
        try testing.expectEqualStrings("AB", out.spans.items[0].text);
    };
}

test "ps interp: a Type 42 font: its sfnts read as TrueType, glyphs by its CharStrings' numbers, the em its glyph space" {
    const test_font = @import("../../font/test_font.zig");
    var tf: test_font.TestFont = .{};
    defer tf.deinit();
    const ttf = try tf.build(false);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prog: std.ArrayList(u8) = .empty;
    try prog.appendSlice(a, "/T42 << /FontType 42 /FontMatrix [1 0 0 1 0 0] /FontName /T42 /PaintType 0\n/Encoding 256 array dup 65 /zz put dup 66 /yy put\n/CharStrings << /.notdef 0 /zz 3 >>\n/sfnts [<");
    for (ttf) |b| try prog.print(a, "{x:0>2}", .{b});
    // An odd string's last byte is padding.
    try prog.appendSlice(a, "00>] >> definefont pop\n/T42 findfont 10 scalefont setfont 0 0 moveto (A) show currentpoint (B) show currentpoint\n");
    var out: content.Output = .{};
    var it = try Interp.init(a, a, &out, prog.items, .{});
    try it.runProgram();
    try testing.expectEqual(@as(?Err, null), it.last_error);
    // zz is glyph 3 (600 units, 6 at size 10), not the .notdef cmap-less lookup would give (500);
    // yy, in no CharStrings and no Unicode: glyph 0, 5 more.
    try testing.expectApproxEqAbs(@as(f64, 6), Interp.numOf(it.os.items[0]).?, 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 11), Interp.numOf(it.os.items[2]).?, 1e-4);
}

test "ps interp: arcs on the circle, closepath kept, transforms in PostScript's order, clips balanced at the end" {
    // The CTM's new transform applies first: (1, 1) scaled by 2, then moved 10.
    try expectStack("10 0 translate 2 2 scale 1 1 transform", &.{ 12, 2 });
    const r = try testRun("newpath 0 0 10 0 90 arc 0 0 moveto 5 5 lineto 0 5 lineto closepath fill 0 0 20 20 rectclip save gsave 0 0 10 10 rectclip save 0 0 5 5 rectclip");
    defer done(r);
    const segs = r.out.items.items[0].shape.segments;
    // The quarter arc's middle on the circle, as Bézier's 4/3 tan(θ/4) puts it.
    const c = segs[1].cubic;
    const mid: Point = .{ .x = (10 + 3 * c.c1.x + 3 * c.c2.x + c.to.x) / 8, .y = (0 + 3 * c.c1.y + 3 * c.c2.y + c.to.y) / 8 };
    try testing.expectApproxEqAbs(@as(f32, 10), @sqrt(mid.x * mid.x + mid.y * mid.y), 0.01);
    try testing.expect(segs[segs.len - 1] == .close);
    var open: i32 = 0;
    for (r.out.items.items) |i| switch (i) {
        .group => open += 1,
        .end_group => open -= 1,
        else => {},
    };
    try testing.expectEqual(@as(i32, 0), open);
}

test "security review of #978: intervals past any length, bombs of bind and functions, chains of filters, hostile operands" {
    // Each refused or capped, never a panic or a hang; what's left on the stack says the error was caught.
    try expectStack("{ (abc) 2147483647 2147483647 getinterval } stopped { clear 1 } { clear 0 } ifelse", &.{1});
    try expectStack("{ (abc) 2147483647 (x) putinterval } stopped { clear 1 } { clear 0 } ifelse", &.{1});
    try expectStack("{ [1 2] 2147483647 [3] putinterval } stopped { clear 1 } { clear 0 } ifelse", &.{1});
    try expectStack("{ 1 1 8 [1 0 0 1 0 0] {<00>} false 1000 colorimage } stopped { clear 1 } { clear 0 } ifelse", &.{1});
    try expectStack("{ 1 1 8 [1 0 0 1 0 0] {<00>} false -1 colorimage } stopped { clear 1 } { clear 0 } ifelse", &.{1});
    try expectStack("{ (00) 40 { /ASCIIHexDecode filter } repeat } stopped { clear 1 } { clear 0 } ifelse", &.{1});
    // A reversed Domain, a function nesting itself as arrays (each call an operation).
    try expectStack("<< /ShadingType 2 /ColorSpace /DeviceGray /Coords [0 0 10 0] /Function << /FunctionType 2 /Domain [1 0] /C0 [0] /C1 [1] /N 1 >> >> shfill 7", &.{7});
    // A string read into itself.
    try expectStack("/s (abcdef) def s 0 () /SubFileDecode filter s readstring pop length", &.{6});
    // A procedure of 2^40 visits: capped by max_ops, the run ending.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: content.Output = .{};
    var it = try Interp.init(arena.allocator(), arena.allocator(), &out, "/p {1} def 40 { /p [/p load /p load] cvx def } repeat /p load bind", .{ .max_ops = 1 << 16 });
    try it.runProgram();
    try testing.expect(it.ops > 1 << 16);
}

test "security review of #978: image data and pixels counted against the budgets" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: content.Output = .{};
    var limits: Limits = .{ .max_vm = 1 << 20 };
    limits.out.max_decoded = 1 << 16;
    // 200 × 200 pixels: 160 KB of pixels past the 64 KB page budget, its 40 KB of samples within the VM's.
    var it = try Interp.init(arena.allocator(), arena.allocator(), &out, "200 200 8 [200 0 0 200 0 0] {<00>} image", limits);
    try it.runProgram();
    for (out.items.items) |i| try testing.expect(i != .image);
    // 2000 × 2000 samples: past the VM's budget before they're read.
    var out2: content.Output = .{};
    var it2 = try Interp.init(arena.allocator(), arena.allocator(), &out2, "2000 2000 8 [2000 0 0 2000 0 0] {<00>} image", limits);
    try it2.runProgram();
    try testing.expect(it2.used > limits.max_vm);
    for (out2.items.items) |i| try testing.expect(i != .image);
}

test "security review of #978: a budget refused restoring a state leaves the clips' groups balanced" {
    inline for (.{
        "0 0 10 10 rectclip 0 0 moveto 1000 { 1 1 lineto } repeat save { gsave 0 0 5 5 rectclip grestore } loop",
        "0 0 moveto 1000 { 1 1 lineto } repeat /g gstate def 0 0 10 10 rectclip { g setgstate 0 0 5 5 rectclip } loop",
    }) |program| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var out: content.Output = .{};
        var it = try Interp.init(arena.allocator(), arena.allocator(), &out, program, .{ .max_vm = 1 << 20 });
        try it.runProgram();
        var open: i32 = 0;
        for (out.items.items) |i| switch (i) {
            .group => open += 1,
            .end_group => open -= 1,
            else => {},
        };
        try testing.expectEqual(@as(i32, 0), open);
    }
}

test "review of #1112: bulk operators counted by what they go over; exec nested in exec bounded; eexec's zeros scanned once" {
    // A loop comparing two 1 MB strings ends at max_ops long before 2^16 turns.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: content.Output = .{};
    var it = try Interp.init(arena.allocator(), arena.allocator(), &out, "/s 1000000 string def /t 1000000 string def { s t eq pop s (x) search pop pop } loop", .{ .max_ops = 1 << 20 });
    try it.runProgram();
    try testing.expect(it.ops > 1 << 20);
    // exec of exec of exec...: a LimitCheck, not the native stack.
    try expectStack("{ 60000 { /exec load } repeat exec } stopped { clear 1 } { clear 0 } ifelse", &.{1});
    // A long run of zeros with no cleartomark: no Type 1 program found, and quickly.
    var prog: std.ArrayList(u8) = .empty;
    try prog.appendSlice(arena.allocator(), "%!PS\n0 dict currentfile eexec\n");
    try prog.appendNTimes(arena.allocator(), '0', 1 << 20);
    try testing.expectEqual(@as(?usize, null), fontEnd(prog.items, 0));
}

test "review of #1112: stopped nested in stopped bounded; anchorsearch a prefix's cost; grestoreall back at its save; rectangles keep the path's start" {
    // Each level a native frame: past max_nesting a LimitCheck (an inner stopped catching it), the run going on.
    try expectStack("{ 60000 { /stopped load } repeat stopped } stopped clear 7", &.{7});
    // A 32 KB anchorsearch well within the budget.
    try expectStack("32768 string dup anchorsearch { pop pop 1 } { pop 0 } ifelse", &.{1});
    try expectStack("save 5 setlinewidth grestoreall currentlinewidth exch pop", &.{1});
    try expectStack("0 0 moveto 10 0 lineto 50 50 5 5 rectfill closepath currentpoint", &.{ 0, 0 });
    try expectStack("0 0 moveto 10 0 lineto 50 50 5 5 rectstroke closepath currentpoint", &.{ 0, 0 });
}

test "review of #1112: a failing tint procedure's rest not run; a nested Type 3 glyph's width its own; 12-bit samples read" {
    // The tint stops at the undefined name: its setrgbcolor never runs, the space stays Separation.
    try expectStack("[/Separation /Spot /DeviceGray { pop undefinedTint 1 0 0 setrgbcolor }] setcolorspace 0.5 setcolor currentcolorspace 0 get /Separation eq { 1 } { 0 } ifelse", &.{1});
    // An outer glyph of width 100 showing an inner one of width 20 advances by its own.
    try expectStack(
        \\/In << /FontType 3 /FontMatrix [1 0 0 1 0 0] /FontBBox [0 0 1 1] /Encoding 256 array dup 66 /b put
        \\  /BuildChar { pop pop 20 0 setcharwidth } >> definefont pop
        \\/Out << /FontType 3 /FontMatrix [1 0 0 1 0 0] /FontBBox [0 0 1 1] /Encoding 256 array dup 65 /a put
        \\  /BuildChar { pop pop 100 0 setcharwidth /In findfont setfont 0 0 moveto (B) show } >> definefont pop
        \\/Out findfont setfont 0 0 moveto (A) show currentpoint pop
    , &.{100});
    const r = try testRun("1 1 12 [1 0 0 1 0 0] <fff0> image");
    defer done(r);
    try testing.expectEqual(@as(u32, 0xffffffff), r.out.items.items[0].image.pixels[0]);
}

test "review of #1112: a path put again and again holds no more than the page's segments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: content.Output = .{};
    var it = try Interp.init(arena.allocator(), arena.allocator(), &out, "0 0 moveto 10000 { 1 1 lineto } repeat { clip initclip } loop", .{});
    try it.runProgram();
    try testing.expect(it.segments <= it.limits.out.max_segments * 4 + 10001);
}

test "review of #1112: charpath in a loop keeps nothing on the page" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var out: content.Output = .{};
    var it = try Interp.init(arena.allocator(), arena.allocator(), &out, "/Helvetica findfont 10 scalefont setfont { 0 0 moveto (AAAAAAAA) true charpath newpath } loop", .{ .max_ops = 1 << 18 });
    try it.runProgram();
    try testing.expectEqual(@as(usize, 0), out.items.items.len);
    // Its outlines charged: the VM budget, or the operations, ends the loop.
    try testing.expect(it.used > it.limits.max_vm or it.ops > it.limits.max_ops);
}
