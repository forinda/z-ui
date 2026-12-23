// SPDX-License-Identifier: MIT

//! XKB keymaps, minimal: Wayland compositors send the keyboard layout as
//! an XKB keymap in its text format (https://xkbcommon.org/doc/current/
//! keymap-text-format-v1.html), the way xkbcommon writes one out. This
//! reads the parts that turn a key press into a keysym:
//!
//! - `xkb_keycodes`: key names (`<AC01>`) to keycodes (evdev code + 8);
//! - `xkb_types`: which modifiers a key type looks at, and which level
//!   each combination picks (Shift → level 2; Caps Lock too, for letters);
//! - `xkb_symbols`: each key's keysyms per group (layout) and level, its
//!   type, and `modifier_map` (which real modifier each modifier key sets).
//!
//! Real modifiers are the eight bits of wl_keyboard.modifiers: Shift,
//! Lock, Control, Mod1..Mod5. Virtual ones (NumLock, Alt, LevelThree,
//! Super...) become the real modifier their key is mapped to (Num_Lock in
//! `modifier_map Mod2` makes NumLock Mod2), which is what xkb_compat's
//! interpretations do for standard layouts.
//!
//! The keymap comes from the compositor: parsing is bounds-checked and
//! returns an error for text it can't read, never reads out of bounds.
//!
//! - `repeat=` in key blocks and xkb_compat interpretations: which keys
//!   repeat when held (`repeats`).
//!
//! - `preserve[]`: modifiers a level leaves unconsumed. Only Lock's is
//!   used: Caps Lock a level preserves still capitalizes it (AltGr+M's µ
//!   on German gives Μ), as xkbcommon does.
//!
//! ponytail: not read: actions (latches, locks done by the compositor
//! anyway); preserved modifiers other than Lock (zui matches shortcuts on
//! the key's name and all modifiers held, so it never removes consumed
//! ones to begin with); group wrapping options other than wrap;
//! preserve[] for modifiers no map[] entry names (xkbcomp adds a level 1
//! entry; keymaps xkbcommon writes always have the entry). Enough for the
//! layouts xkeyboard-config ships.

const std = @import("std");
const key = @import("../key.zig");

/// Highest keycode kept; evdev codes go up to ~0x2ff (+ 8).
pub const max_keycode = 0x400;
/// Groups (layouts) kept per key; XKB allows 4.
pub const max_groups = 4;
/// Levels kept per group; XKB's EIGHT_LEVEL types use 8.
pub const max_levels = 8;

/// What `Keymap.parse` fails with.
pub const Error = error{ OutOfMemory, InvalidKeymap };

/// A parsed keymap: keysyms per keycode, group and level.
pub const Keymap = struct {
    /// Everything the keymap holds; freed at once.
    arena: std.heap.ArenaAllocator,
    /// Indexed by keycode, up to `max_keycode`.
    keys: []KeyDef,
    types: []Type,
    /// Real modifier bits that mean Alt, Super and NumLock in this keymap.
    alt: u8,
    super: u8,
    num_lock: u8,

    /// One key: its keysyms per group and level, and each group's type.
    pub const KeyDef = struct {
        groups: u8 = 0,
        widths: [max_groups]u8 = @splat(0),
        syms: [max_groups][max_levels]key.Sym = @splat(@splat(.{})),
        /// Repeats when held: from `repeat=`, or its interpretation; null
        /// when the keymap doesn't say.
        repeat: ?bool = null,
        /// Index into `types`; `shift_only` when the keymap lacks the type.
        types: [max_groups]u16 = @splat(shift_only),
    };
    /// The type of a key group whose type the keymap lacks: Shift picks
    /// level 2.
    pub const shift_only = std.math.maxInt(u16);

    /// A key type: the real modifiers it looks at, and the level each
    /// combination of them picks (level 1, index 0, for the rest).
    pub const Type = struct { mask: u8, maps: []const Map };
    /// One of a type's combinations: the modifiers (of the type's mask)
    /// held, the level (0-based) they pick, the modifiers it leaves
    /// unconsumed.
    pub const Map = struct { mask: u8, level: u8, preserve: u8 = 0 };

    /// Parses XKB keymap text. Malformed text is `error.InvalidKeymap`,
    /// never a crash; free the result with `deinit`.
    pub fn parse(gpa: std.mem.Allocator, text: []const u8) Error!Keymap {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        var p: Parser = .{ .gpa = gpa, .arena = arena.allocator(), .lex = .{ .text = text } };
        defer p.deinit();
        p.keys = try p.arena.alloc(KeyDef, max_keycode + 1);
        @memset(p.keys, .{});
        p.explicit = try gpa.alloc([max_groups]?[]const u8, max_keycode + 1);
        @memset(p.explicit, @splat(null));
        try p.keymap();
        var km = try p.finish();
        // Only now: `p.arena` points at the local `arena`, so a copy taken
        // before `finish` would miss buffers it allocates.
        km.arena = arena;
        return km;
    }

    /// Frees everything the keymap holds.
    pub fn deinit(km: *Keymap) void {
        km.arena.deinit();
    }

    /// The keysym `keycode` produces with real modifiers `mods` (the
    /// wl_keyboard.modifiers bits) in `group`; none for unknown keys.
    pub fn symbol(km: *const Keymap, keycode: u32, mods: u8, group: u32) key.Sym {
        if (keycode > max_keycode) return .{};
        const k = &km.keys[keycode];
        if (k.groups == 0) return .{};
        const g = group % k.groups; // groups past the key's wrap around
        const l = km.level(k.types[g], mods);
        if (l.level >= k.widths[g]) return .{};
        var sym = k.syms[g][l.level];
        // Caps Lock the level doesn't consume (its type ignores Lock, or
        // the entry preserves it) still capitalizes letters (xkbcommon's
        // "caps transformation").
        if (mods & lock != 0 and l.consumed & lock == 0) sym.cp = upper(sym.cp);
        return sym;
    }

    /// The level `mods` pick in a type, and the modifiers that pick used
    /// up: the type's, less what the matched entry preserves.
    fn level(km: *const Keymap, type_index: u16, mods: u8) struct { level: usize, consumed: u8 } {
        if (type_index == shift_only) return .{ .level = if (mods & shift != 0) 1 else 0, .consumed = shift };
        const t = km.types[type_index];
        const active = mods & t.mask;
        for (t.maps) |m| if (m.mask == active) return .{ .level = m.level, .consumed = t.mask & ~m.preserve };
        return .{ .level = 0, .consumed = t.mask };
    }

    /// The named key `keycode` is, in `group`, or in the first group when
    /// that one names no key (a Cyrillic layout's Ctrl+C is still `c`).
    /// Within a group: a digit on any level names the key unless level 1
    /// is a letter or digit (AZERTY's digit row types `&`, `é`, `'` on level
    /// 1 and digits with Shift, so Ctrl+1 still matches); otherwise level 1,
    /// or the first level that names a key.
    pub fn keyOf(km: *const Keymap, keycode: u32, group: u32) key.Key {
        if (keycode > max_keycode) return .unknown;
        const k = &km.keys[keycode];
        if (k.groups == 0) return .unknown;
        const named = keyInGroup(k, group % k.groups);
        return if (named != .unknown) named else keyInGroup(k, 0);
    }

    fn keyInGroup(k: *const KeyDef, g: usize) key.Key {
        const syms = k.syms[g][0..k.widths[g]];
        if (syms.len == 0) return .unknown;
        const first = key.fromKeysym(syms[0].keysym);
        if (isAlnum(first)) return first;
        for (syms[1..]) |s| if (isDigit(key.fromKeysym(s.keysym))) return key.fromKeysym(s.keysym);
        if (first != .unknown) return first;
        for (syms[1..]) |s| if (key.fromKeysym(s.keysym) != .unknown) return key.fromKeysym(s.keysym);
        return .unknown;
    }

    /// Whether `keycode` repeats when held, as the keymap says: the key's
    /// own `repeat=`, else that of the xkb_compat interpretation of its
    /// first keysym; null when neither says.
    pub fn repeats(km: *const Keymap, keycode: u32) ?bool {
        if (keycode > max_keycode) return null;
        return km.keys[keycode].repeat;
    }

    /// The modifiers set in real modifier bits `mods`.
    pub fn modsOf(km: *const Keymap, mods: u8) key.Mods {
        return .{
            .shift = mods & shift != 0,
            .caps_lock = mods & lock != 0,
            .ctrl = mods & control != 0,
            .alt = mods & km.alt != 0,
            .super = mods & km.super != 0,
            .num_lock = mods & km.num_lock != 0,
        };
    }
};

fn isDigit(k: key.Key) bool {
    return @backingInt(k) >= @backingInt(key.Key.@"0") and @backingInt(k) <= @backingInt(key.Key.@"9");
}

fn isAlnum(k: key.Key) bool {
    return isDigit(k) or (@backingInt(k) >= @backingInt(key.Key.a) and @backingInt(k) <= @backingInt(key.Key.z));
}

// Real modifiers: wl_keyboard.modifiers bits.
const shift = 1 << 0;
const lock = 1 << 1;
const control = 1 << 2;
const real_names = [_][]const u8{ "Shift", "Lock", "Control", "Mod1", "Mod2", "Mod3", "Mod4", "Mod5" };

/// Virtual modifiers and the keysyms whose keys set them.
const virtual_keysyms = [_]struct { name: []const u8, keysyms: []const u32 }{
    .{ .name = "NumLock", .keysyms = &.{0xff7f} },
    .{ .name = "Alt", .keysyms = &.{ 0xffe9, 0xffea } },
    .{ .name = "Meta", .keysyms = &.{ 0xffe7, 0xffe8 } },
    .{ .name = "Super", .keysyms = &.{ 0xffeb, 0xffec } },
    .{ .name = "Hyper", .keysyms = &.{ 0xffed, 0xffee } },
    .{ .name = "LevelThree", .keysyms = &.{ 0xfe03, 0xfe04, 0xfe05 } },
    .{ .name = "LevelFive", .keysyms = &.{ 0xfe11, 0xfe12, 0xfe13 } },
    .{ .name = "AltGr", .keysyms = &.{0xff7e} },
    .{ .name = "ScrollLock", .keysyms = &.{0xff14} },
};

/// One `modifier_map` entry: a real modifier (its bit number) and the key
/// it is mapped to, by keycode or, when null, by keysym.
pub const ModMapEntry = struct { real: u3, keycode: ?u32 = null, keysym: u32 = 0 };

/// The real modifiers virtual modifier `name` (NumLock, Alt, Super,
/// LevelThree...) stands for: those the modifier map puts on a key
/// (`keys`, by keycode) or keysym that sets it; 0 for a name zui doesn't
/// know or nothing maps. As xkb_compat's interpretations bind them for
/// standard layouts; X11's keymaps (`x11/xkb.zig`) bind them this way too.
pub fn bindModifiers(keys: []const Keymap.KeyDef, modmap: []const ModMapEntry, name: []const u8) u8 {
    const wanted = for (virtual_keysyms) |vk| {
        if (std.mem.eql(u8, vk.name, name)) break vk.keysyms;
    } else return 0;
    var mask: u8 = 0;
    for (modmap) |e| {
        const bit = @as(u8, 1) << e.real;
        if (e.keycode) |c| {
            if (c >= keys.len) continue;
            const k = &keys[c];
            for (0..k.groups) |g| for (k.syms[g][0..k.widths[g]]) |sym| {
                if (std.mem.indexOfScalar(u32, wanted, sym.keysym) != null) mask |= bit;
            };
        } else if (std.mem.indexOfScalar(u32, wanted, e.keysym) != null) mask |= bit;
    }
    return mask;
}

/// A set of modifiers as written: bits 0-7 real, 8 and up the virtual
/// modifiers in `Parser.vmods`.
const ModSet = u32;
const max_vmods = 24;

const Tok = union(enum) { word: []const u8, string: []const u8, keyname: []const u8, punct: u8, eof };

const Lexer = struct {
    text: []const u8,
    i: usize = 0,

    fn next(l: *Lexer) Error!Tok {
        while (l.i < l.text.len) {
            const c = l.text[l.i];
            if (std.ascii.isWhitespace(c)) {
                l.i += 1;
            } else if (c == '#' or (c == '/' and l.i + 1 < l.text.len and l.text[l.i + 1] == '/')) {
                while (l.i < l.text.len and l.text[l.i] != '\n') l.i += 1;
            } else break;
        }
        if (l.i >= l.text.len) return .eof;
        const start = l.i;
        const c = l.text[l.i];
        if (c == '"' or c == '<') {
            const close: u8 = if (c == '"') '"' else '>';
            var j = start + 1;
            while (j < l.text.len and l.text[j] != close) : (j += 1) {
                if (l.text[j] == '\\') j += 1; // an escaped character
            }
            if (j >= l.text.len) return error.InvalidKeymap;
            l.i = j + 1;
            const inside = l.text[start + 1 .. j];
            return if (c == '"') .{ .string = inside } else .{ .keyname = inside };
        }
        if (isWord(c)) {
            while (l.i < l.text.len and isWord(l.text[l.i])) l.i += 1;
            return .{ .word = l.text[start..l.i] };
        }
        l.i += 1;
        return .{ .punct = c };
    }

    fn isWord(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '.';
    }
};

const Parser = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    lex: Lexer,
    ahead: ?Tok = null,
    keys: []Keymap.KeyDef = &.{},
    /// Type names given per key and group (`type=`), resolved at the end.
    explicit: [][max_groups]?[]const u8 = &.{},
    codes: std.StringHashMapUnmanaged(u32) = .empty,
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    vmods: std.ArrayList([]const u8) = .empty,
    types: std.ArrayList(RawType) = .empty,
    modmap: std.ArrayList(ModMapEntry) = .empty,
    /// xkb_compat interpretations naming a keysym, with the repeat they
    /// set (`interpret.repeat=` applies to those after it).
    interps: std.ArrayList(Interp) = .empty,
    interp_repeat: ?bool = null,

    const Interp = struct { keysym: u32, repeat: ?bool };
    const RawType = struct { name: []const u8, mods: ModSet = 0, maps: std.ArrayList(RawMap) = .empty, preserves: std.ArrayList(RawPreserve) = .empty };
    const RawPreserve = struct { set: ModSet, keep: ModSet };
    const RawMap = struct { set: ModSet, level: u8 };

    fn deinit(p: *Parser) void {
        p.gpa.free(p.explicit);
        p.codes.deinit(p.gpa);
        p.aliases.deinit(p.gpa);
        p.vmods.deinit(p.gpa);
        for (p.types.items) |*t| {
            t.maps.deinit(p.gpa);
            t.preserves.deinit(p.gpa);
        }
        p.types.deinit(p.gpa);
        p.modmap.deinit(p.gpa);
        p.interps.deinit(p.gpa);
    }

    fn next(p: *Parser) Error!Tok {
        if (p.ahead) |t| {
            p.ahead = null;
            return t;
        }
        return p.lex.next();
    }

    fn peek(p: *Parser) Error!Tok {
        if (p.ahead == null) p.ahead = try p.lex.next();
        return p.ahead.?;
    }

    fn isPunct(t: Tok, c: u8) bool {
        return t == .punct and t.punct == c;
    }

    fn expect(p: *Parser, c: u8) Error!void {
        if (!isPunct(try p.next(), c)) return error.InvalidKeymap;
    }

    /// Skips an optional token `c`.
    fn optional(p: *Parser, c: u8) Error!void {
        if (isPunct(try p.peek(), c)) _ = try p.next();
    }

    /// Skips a statement: to its `;`, or up to the `}` that ends the
    /// enclosing block (left for the caller).
    fn skipStatement(p: *Parser) Error!void {
        var depth: usize = 0;
        while (true) {
            const t = try p.peek();
            switch (t) {
                .eof => return error.InvalidKeymap,
                .punct => |c| switch (c) {
                    '{', '[', '(' => depth += 1,
                    '}', ']', ')' => {
                        if (depth == 0) {
                            if (c == '}') return;
                            return error.InvalidKeymap;
                        }
                        depth -= 1;
                    },
                    ';' => if (depth == 0) {
                        _ = try p.next();
                        return;
                    },
                    else => {},
                },
                else => {},
            }
            _ = try p.next();
        }
    }

    /// Skips to the `,` or `}` that ends an element of a key's body.
    fn skipElement(p: *Parser) Error!void {
        var depth: usize = 0;
        while (true) {
            const t = try p.peek();
            switch (t) {
                .eof => return error.InvalidKeymap,
                .punct => |c| switch (c) {
                    '{', '[', '(' => depth += 1,
                    '}', ']', ')' => {
                        if (depth == 0) return if (c == '}') {} else error.InvalidKeymap;
                        depth -= 1;
                    },
                    ',' => if (depth == 0) return,
                    else => {},
                },
                else => {},
            }
            _ = try p.next();
        }
    }

    fn keymap(p: *Parser) Error!void {
        const head = try p.next();
        if (head != .word or !std.mem.eql(u8, head.word, "xkb_keymap")) return error.InvalidKeymap;
        if (try p.peek() == .string) _ = try p.next();
        try p.expect('{');
        while (true) {
            const t = try p.next();
            switch (t) {
                .punct => |c| if (c == '}') break else if (c != ';') return error.InvalidKeymap,
                .word => |w| {
                    if (try p.peek() == .string) _ = try p.next();
                    try p.expect('{');
                    if (std.mem.eql(u8, w, "xkb_keycodes")) {
                        try p.block(keycodeStatement);
                    } else if (std.mem.eql(u8, w, "xkb_types")) {
                        try p.block(typeStatement);
                    } else if (std.mem.eql(u8, w, "xkb_symbols")) {
                        try p.block(symbolStatement);
                    } else if (std.mem.eql(u8, w, "xkb_compat")) {
                        try p.block(compatStatement);
                    } else {
                        try p.block(virtualOnly); // geometry and the like: skipped
                    }
                },
                else => return error.InvalidKeymap,
            }
        }
        try p.optional(';');
        if (try p.next() != .eof) return error.InvalidKeymap;
    }

    /// Statements up to the closing `}` (and its `;`).
    fn block(p: *Parser, comptime statement: fn (*Parser) Error!void) Error!void {
        while (true) {
            const t = try p.peek();
            if (t == .eof) return error.InvalidKeymap;
            if (isPunct(t, '}')) break;
            if (isPunct(t, ';')) {
                _ = try p.next();
                continue;
            }
            try statement(p);
        }
        _ = try p.next();
        try p.optional(';');
    }

    fn virtualOnly(p: *Parser) Error!void {
        const t = try p.peek();
        if (t == .word and std.mem.eql(u8, t.word, "virtual_modifiers")) {
            _ = try p.next();
            while (true) {
                const n = try p.next();
                if (n == .word) _ = try p.vmod(n.word);
                const sep = try p.peek();
                if (isPunct(sep, ',')) {
                    _ = try p.next();
                } else break;
            }
        }
        try p.skipStatement();
    }

    /// `interpret.repeat= False;` and `interpret Keysym+... { repeat= True; ... };`;
    /// the rest of xkb_compat is skipped.
    // ponytail: interpretations are matched by keysym only (not `Any`, nor
    // their modifier conditions), and only for `repeat`; virtual modifiers
    // come from `virtual_keysyms` instead of their `virtualModifier=`,
    // which gives the same result for the layouts xkeyboard-config ships.
    fn compatStatement(p: *Parser) Error!void {
        const t = try p.peek();
        if (t != .word) return p.virtualOnly();
        if (std.mem.eql(u8, t.word, "interpret.repeat")) {
            _ = try p.next();
            try p.expect('=');
            p.interp_repeat = try p.boolValue();
            return p.skipStatement();
        }
        if (!std.mem.eql(u8, t.word, "interpret")) return p.virtualOnly();
        _ = try p.next();
        const name = try p.next();
        const keysym: ?u32 = if (name == .word) if (key.keysym(name.word)) |sym| sym.keysym else null else null;
        while (true) { // past `+AnyOf(all)` to the body
            const n = try p.next();
            if (isPunct(n, '{')) break;
            if (n == .eof or isPunct(n, ';') or isPunct(n, '}')) return error.InvalidKeymap;
        }
        var repeat = p.interp_repeat;
        while (true) {
            const b = try p.peek();
            if (b == .eof) return error.InvalidKeymap;
            if (isPunct(b, '}')) {
                _ = try p.next();
                break;
            }
            if (b == .word and std.mem.eql(u8, b.word, "repeat")) {
                _ = try p.next();
                try p.expect('=');
                repeat = try p.boolValue();
            }
            try p.skipStatement();
        }
        try p.optional(';');
        if (keysym) |k| try p.interps.append(p.gpa, .{ .keysym = k, .repeat = repeat });
    }

    /// The boolean after `=`; null when there is none (the `;` or `}`
    /// that follows is left for the statement) or it isn't one.
    fn boolValue(p: *Parser) Error!?bool {
        const v = try p.peek();
        if (v != .word) return null;
        _ = try p.next();
        return parseBool(v.word);
    }

    fn keycodeStatement(p: *Parser) Error!void {
        const t = try p.peek();
        switch (t) {
            .keyname => |name| {
                _ = try p.next();
                try p.expect('=');
                const v = try p.next();
                if (v == .word) {
                    const code = std.fmt.parseInt(u64, v.word, 0) catch max_keycode + 1;
                    if (code <= max_keycode) try p.codes.put(p.gpa, name, @intCast(code));
                }
                try p.skipStatement();
            },
            .word => |w| if (std.mem.eql(u8, w, "alias")) {
                _ = try p.next();
                const from = try p.next();
                try p.expect('=');
                const to = try p.next();
                if (from == .keyname and to == .keyname) try p.aliases.put(p.gpa, from.keyname, to.keyname);
                try p.skipStatement();
            } else try p.skipStatement(),
            else => try p.skipStatement(),
        }
    }

    fn typeStatement(p: *Parser) Error!void {
        const t = try p.peek();
        if (t != .word) return p.skipStatement();
        if (std.mem.eql(u8, t.word, "virtual_modifiers")) return p.virtualOnly();
        if (!std.mem.eql(u8, t.word, "type")) return p.skipStatement();
        _ = try p.next();
        const name = try p.next();
        if (name != .string) return error.InvalidKeymap;
        try p.expect('{');
        var raw: RawType = .{ .name = name.string };
        errdefer raw.maps.deinit(p.gpa);
        errdefer raw.preserves.deinit(p.gpa);
        while (true) {
            const s = try p.peek();
            if (s == .eof) return error.InvalidKeymap;
            if (isPunct(s, '}')) break;
            if (s == .word and std.mem.eql(u8, s.word, "modifiers")) {
                _ = try p.next();
                try p.expect('=');
                raw.mods = try p.modSet();
                try p.skipStatement();
            } else if (s == .word and std.mem.eql(u8, s.word, "map")) {
                _ = try p.next();
                try p.expect('[');
                const set = try p.modSet();
                try p.expect(']');
                try p.expect('=');
                const l = try p.next();
                if (l == .word) if (parseLevel(l.word)) |lv| {
                    if (raw.maps.items.len < 64) try raw.maps.append(p.gpa, .{ .set = set, .level = lv });
                };
                try p.skipStatement();
            } else if (s == .word and std.mem.eql(u8, s.word, "preserve")) {
                _ = try p.next();
                try p.expect('[');
                const set = try p.modSet();
                try p.expect(']');
                try p.expect('=');
                const keep = try p.modSet();
                if (raw.preserves.items.len < 64) try raw.preserves.append(p.gpa, .{ .set = set, .keep = keep });
                try p.skipStatement();
            } else try p.skipStatement();
        }
        _ = try p.next();
        try p.optional(';');
        if (p.types.items.len >= 256) return error.InvalidKeymap;
        try p.types.append(p.gpa, raw);
    }

    /// `Shift+Lock`, `none`, `NumLock`...
    fn modSet(p: *Parser) Error!ModSet {
        var set: ModSet = 0;
        while (true) {
            const t = try p.peek();
            if (t != .word) break;
            _ = try p.next();
            set |= try p.modName(t.word);
            if (!isPunct(try p.peek(), '+')) break;
            _ = try p.next();
        }
        return set;
    }

    fn modName(p: *Parser, name: []const u8) Error!ModSet {
        if (std.ascii.eqlIgnoreCase(name, "none")) return 0;
        if (std.ascii.eqlIgnoreCase(name, "all")) return 0xff;
        if (realMod(name)) |r| return @as(ModSet, 1) << r;
        const v = try p.vmod(name) orelse return 0;
        return @as(ModSet, 1) << @intCast(8 + v);
    }

    fn realMod(name: []const u8) ?u3 {
        for (real_names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(name, n)) return @intCast(i);
        return null;
    }

    /// The index of virtual modifier `name`, added if new (null when
    /// there are already too many).
    fn vmod(p: *Parser, name: []const u8) Error!?usize {
        for (p.vmods.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
        if (p.vmods.items.len >= max_vmods) return null;
        try p.vmods.append(p.gpa, name);
        return p.vmods.items.len - 1;
    }

    fn symbolStatement(p: *Parser) Error!void {
        const t = try p.peek();
        if (t != .word) return p.skipStatement();
        if (std.mem.eql(u8, t.word, "virtual_modifiers")) return p.virtualOnly();
        if (std.mem.eql(u8, t.word, "key")) {
            _ = try p.next();
            const name = try p.next();
            if (name != .keyname) return error.InvalidKeymap;
            try p.expect('{');
            const code = p.keycode(name.keyname);
            try p.keyBody(code);
            try p.expect('}');
            try p.optional(';');
            return;
        }
        if (std.mem.eql(u8, t.word, "modifier_map")) {
            _ = try p.next();
            const real = try p.next();
            const r = if (real == .word) realMod(real.word) else null;
            try p.expect('{');
            while (true) {
                const e = try p.next();
                switch (e) {
                    .keyname => |k| if (r) |bit| if (p.keycode(k)) |code| try p.modmap.append(p.gpa, .{ .real = bit, .keycode = code }),
                    .word => |w| if (r) |bit| if (key.keysym(w)) |sym| try p.modmap.append(p.gpa, .{ .real = bit, .keysym = sym.keysym }),
                    .punct => |c| if (c == '}') break else if (c != ',') return error.InvalidKeymap,
                    else => return error.InvalidKeymap,
                }
            }
            try p.optional(';');
            return;
        }
        try p.skipStatement();
    }

    fn keycode(p: *Parser, name: []const u8) ?u32 {
        if (p.codes.get(name)) |c| return c;
        if (p.aliases.get(name)) |to| return p.codes.get(to);
        return null;
    }

    /// A key's body: `[ syms ], [ syms ]` (groups in order) or elements
    /// like `type[Group1]= "X"` and `symbols[Group2]= [ ... ]`. Keys
    /// without a keycode are read and dropped.
    fn keyBody(p: *Parser, code: ?u32) Error!void {
        var next_group: usize = 0;
        while (true) {
            const t = try p.peek();
            if (t == .eof) return error.InvalidKeymap;
            if (isPunct(t, '}')) return;
            if (isPunct(t, ',')) {
                _ = try p.next();
                continue;
            }
            if (isPunct(t, '[')) {
                try p.symbolList(code, next_group);
                next_group += 1;
                continue;
            }
            if (t == .word and std.mem.eql(u8, t.word, "repeat")) {
                _ = try p.next();
                try p.expect('=');
                const v = try p.boolValue();
                if (code) |c| p.keys[c].repeat = v;
                continue;
            }
            if (t == .word and (std.mem.eql(u8, t.word, "type") or std.mem.eql(u8, t.word, "symbols"))) {
                const is_type = t.word[0] == 't';
                _ = try p.next();
                var group: ?usize = null; // all groups, for a type
                if (isPunct(try p.peek(), '[')) {
                    _ = try p.next();
                    const g = try p.next();
                    group = if (g == .word) parseGroup(g.word) else null;
                    try p.expect(']');
                    if (group == null) {
                        try p.skipElement();
                        continue;
                    }
                }
                try p.expect('=');
                if (is_type) {
                    const name = try p.next();
                    if (name != .string) return error.InvalidKeymap;
                    if (code) |c| {
                        if (group) |g| {
                            p.explicit[c][g] = name.string;
                        } else {
                            p.explicit[c] = @splat(name.string);
                        }
                    }
                } else {
                    const g = group orelse next_group;
                    if (!isPunct(try p.peek(), '[')) return error.InvalidKeymap;
                    try p.symbolList(code, g);
                    next_group = @max(next_group, g + 1);
                }
                continue;
            }
            try p.skipElement();
        }
    }

    /// `[ a, A, NoSymbol, { x, y } ]`: one keysym per level.
    fn symbolList(p: *Parser, code: ?u32, group: usize) Error!void {
        try p.expect('[');
        var n: usize = 0;
        while (true) {
            const t = try p.next();
            var sym: key.Sym = .{};
            switch (t) {
                .punct => |c| switch (c) {
                    ']' => break,
                    ',' => continue,
                    '{' => { // several keysyms on one level: the first one
                        // ponytail: xkbcommon types all of them; a Sym holds
                        // one keysym and code point, so the rest are dropped.
                        var depth: usize = 1;
                        var first = true;
                        while (depth > 0) {
                            const in = try p.next();
                            if (in == .eof) return error.InvalidKeymap;
                            if (isPunct(in, '{')) depth += 1;
                            if (isPunct(in, '}')) depth -= 1;
                            if (in == .word and first) {
                                sym = key.keysym(in.word) orelse .{};
                                first = false;
                            }
                        }
                    },
                    else => return error.InvalidKeymap,
                },
                .word => |w| sym = key.keysym(w) orelse .{},
                else => return error.InvalidKeymap,
            }
            if (code) |c| if (group < max_groups and n < max_levels) {
                const k = &p.keys[c];
                k.syms[group][n] = sym;
                k.widths[group] = @intCast(n + 1);
                k.groups = @max(k.groups, @as(u8, @intCast(group + 1)));
            };
            n += 1;
        }
    }

    /// Resolves virtual modifiers and key types into the keymap.
    fn finish(p: *Parser) Error!Keymap {
        // Each virtual modifier is the real modifiers its keys are mapped to.
        var vmask: [max_vmods]u8 = @splat(0);
        for (p.vmods.items, 0..) |name, v| vmask[v] = bindModifiers(p.keys, p.modmap.items, name);
        const real = struct {
            /// The real modifiers a set stands for (an unbound virtual
            /// modifier adds none).
            fn of(set: ModSet, masks: []const u8) u8 {
                var m: u8 = @truncate(set);
                for (masks, 0..) |mask, v| if (set & (@as(ModSet, 1) << @intCast(8 + v)) != 0) {
                    m |= mask;
                };
                return m;
            }
        };
        const masks = vmask[0..p.vmods.items.len];

        const types = try p.arena.alloc(Keymap.Type, p.types.items.len);
        for (p.types.items, types) |raw, *t| {
            var maps: std.ArrayList(Keymap.Map) = .empty;
            for (raw.maps.items) |m| {
                const mask = real.of(m.set, masks);
                // An entry naming only unbound modifiers can't happen (as
                // xkbcommon's entry_is_active): it isn't map[None].
                if (m.set != 0 and mask == 0) continue;
                // preserve[] for the same modifiers as the entry.
                var keep: u8 = 0;
                for (raw.preserves.items) |pr| if (pr.set == m.set) {
                    keep = real.of(pr.keep, masks);
                };
                if (m.level >= 1) try maps.append(p.arena, .{ .mask = mask, .level = m.level - 1, .preserve = keep });
            }
            t.* = .{ .mask = real.of(raw.mods, masks), .maps = maps.items };
        }

        // A key without its own repeat= takes its first keysym's
        // interpretation's.
        for (p.keys) |*k| if (k.repeat == null and k.groups > 0 and k.widths[0] > 0) {
            for (p.interps.items) |in| if (in.keysym == k.syms[0][0].keysym) {
                k.repeat = in.repeat;
                break;
            };
        };

        for (p.keys, p.explicit) |*k, names| {
            for (0..k.groups) |g| {
                const name = names[g] orelse automaticType(k.syms[g][0..k.widths[g]]);
                k.types[g] = for (p.types.items, 0..) |t, i| {
                    if (std.mem.eql(u8, t.name, name)) break @intCast(i);
                } else Keymap.shift_only;
            }
        }

        var km: Keymap = .{ .arena = undefined, .keys = p.keys, .types = types, .alt = 0, .super = 0, .num_lock = 0 };
        for (p.vmods.items, masks) |name, mask| {
            if (std.mem.eql(u8, name, "Alt")) km.alt = mask;
            if (std.mem.eql(u8, name, "Super")) km.super = mask;
            if (std.mem.eql(u8, name, "NumLock")) km.num_lock = mask;
        }
        return km;
    }
};

/// XKB's booleans: True/Yes/On and False/No/Off (any case), 1 and 0.
fn parseBool(word: []const u8) ?bool {
    for ([_][]const u8{ "true", "yes", "on", "1" }) |w| if (std.ascii.eqlIgnoreCase(word, w)) return true;
    for ([_][]const u8{ "false", "no", "off", "0" }) |w| if (std.ascii.eqlIgnoreCase(word, w)) return false;
    return null;
}

/// "2" or "Level2": 1-based, at most `max_levels`.
fn parseLevel(word: []const u8) ?u8 {
    const digits = if (word.len > 5 and std.ascii.eqlIgnoreCase(word[0..5], "level")) word[5..] else word;
    const l = std.fmt.parseInt(u8, digits, 10) catch return null;
    return if (l >= 1 and l <= max_levels) l else null;
}

/// "Group2" or "2": the 0-based group.
fn parseGroup(word: []const u8) ?usize {
    const digits = if (word.len > 5 and std.ascii.eqlIgnoreCase(word[0..5], "group")) word[5..] else word;
    const g = std.fmt.parseInt(u8, digits, 10) catch return null;
    return if (g >= 1 and g <= max_groups) g - 1 else null;
}

/// The type a key without one gets, from its keysyms (as xkbcomp does):
/// a small letter then a capital make it alphabetic (any capital: the
/// Georgian layout's [ა, A] is), keypad keysyms a keypad key.
fn automaticType(syms: []const key.Sym) []const u8 {
    const keypad = for (syms) |s| {
        if (s.keysym >= 0xff80 and s.keysym <= 0xffbd) break true;
    } else false;
    return switch (syms.len) {
        0, 1 => "ONE_LEVEL",
        2 => if (casePair(syms[0], syms[1])) "ALPHABETIC" else if (keypad) "KEYPAD" else "TWO_LEVEL",
        3, 4 => if (casePair(syms[0], syms[1]))
            (if (syms.len == 4 and casePair(syms[2], syms[3])) "FOUR_LEVEL_ALPHABETIC" else "FOUR_LEVEL_SEMIALPHABETIC")
        else if (keypad) "FOUR_LEVEL_KEYPAD" else "FOUR_LEVEL",
        else => "EIGHT_LEVEL",
    };
}

/// Whether `small` is a small letter and `capital` a capital, as
/// xkbcommon's implicit types ask (xkb_keysym_is_lower / is_upper), not
/// whether one is the other's case: [i, İ] and [ა, A] both count.
fn casePair(small: key.Sym, capital: key.Sym) bool {
    return isLower(small.cp) and case.isCapital(capital.cp);
}

const case = @import("../../text/case.zig");

/// A keysym's capital, as xkbcommon gives it: Unicode's simple uppercase
/// mapping, except ß, which xkbcommon capitalizes to ẞ (Unicode keeps
/// ß → SS for full case mapping only).
fn upper(c: u21) u21 {
    return if (c == 0xdf) 0x1e9e else case.upper(c);
}

/// Whether xkbcommon counts `c` as a small letter: it has a capital, ß
/// included, and isn't a title case letter (ǅ has both cases).
fn isLower(c: u21) bool {
    return upper(c) != c and !case.isCapital(c);
}

const testing = std.testing;
const sample = @embedFile("testdata/us_ru.xkb");

// More real modifier bits.
const mod1 = 1 << 3;
const mod2 = 1 << 4;
const mod4 = 1 << 6;
const mod5 = 1 << 7;

fn cp(km: *const Keymap, keycode: u32, mods: u8, group: u32) u21 {
    return km.symbol(keycode, mods, group).cp;
}

test "letters: Shift or Caps Lock for capitals, both for small" {
    var km = try Keymap.parse(testing.allocator, sample);
    defer km.deinit();
    try testing.expectEqual('a', cp(&km, 38, 0, 0));
    try testing.expectEqual('A', cp(&km, 38, shift, 0));
    try testing.expectEqual('A', cp(&km, 38, lock, 0));
    try testing.expectEqual('a', cp(&km, 38, shift | lock, 0));
    try testing.expectEqual('a', cp(&km, 38, control | mod1, 0)); // not the type's modifiers
    // Implicit type: two letters make it alphabetic.
    try testing.expectEqual('Z', cp(&km, 52, lock, 0));
}

test "two levels: Shift only, Caps Lock ignored" {
    var km = try Keymap.parse(testing.allocator, sample);
    defer km.deinit();
    try testing.expectEqual('1', cp(&km, 10, 0, 0));
    try testing.expectEqual('!', cp(&km, 10, shift, 0));
    try testing.expectEqual('1', cp(&km, 10, lock, 0));
    try testing.expectEqual(0xff09, km.symbol(23, 0, 0).keysym); // Tab
    try testing.expectEqual(0xfe20, km.symbol(23, shift, 0).keysym); // ISO_Left_Tab
}

test "keypad: NumLock types digits, Shift undoes it" {
    var km = try Keymap.parse(testing.allocator, sample);
    defer km.deinit();
    try testing.expectEqual(0xff95, km.symbol(79, 0, 0).keysym); // KP_Home
    try testing.expectEqual('7', cp(&km, 79, mod2, 0));
    try testing.expectEqual(0xff95, km.symbol(79, mod2 | shift, 0).keysym);
}

test "four levels: the third with LevelThree (AltGr, mapped to Mod5)" {
    var km = try Keymap.parse(testing.allocator, sample);
    defer km.deinit();
    try testing.expectEqual('2', cp(&km, 11, 0, 0));
    try testing.expectEqual('@', cp(&km, 11, shift, 0));
    try testing.expectEqual(0xb2, cp(&km, 11, mod5, 0)); // ²
    try testing.expectEqual(0xbd, cp(&km, 11, mod5 | shift, 0)); // ½
}

test "groups: the second layout, wrapping for keys with one group" {
    var km = try Keymap.parse(testing.allocator, sample);
    defer km.deinit();
    try testing.expectEqual(0x444, cp(&km, 38, 0, 1)); // ф
    try testing.expectEqual(0x424, cp(&km, 38, shift, 1)); // Ф
    try testing.expectEqual(0x439, cp(&km, 24, 0, 1)); // й, from an unnamed second list
    try testing.expectEqual(0xff1b, km.symbol(9, 0, 1).keysym); // Escape: one group, wrapped
    try testing.expectEqual(0x444, cp(&km, 38, 0, 3)); // group 3 of 2 wraps to the second
}

test "keys are named by their first level, falling back to the first group" {
    var km = try Keymap.parse(testing.allocator, sample);
    defer km.deinit();
    try testing.expectEqual(key.Key.a, km.keyOf(38, 0));
    try testing.expectEqual(key.Key.a, km.keyOf(38, 1)); // ф: Ctrl+ф is Ctrl+A
    try testing.expectEqual(key.Key.tab, km.keyOf(23, 0));
    try testing.expectEqual(key.Key.kp_7, km.keyOf(79, 0));
    try testing.expectEqual(key.Key.shift_left, km.keyOf(50, 0));
    try testing.expectEqual(key.Key.unknown, km.keyOf(200, 0)); // not in the keymap
    try testing.expectEqual(key.Key.unknown, km.keyOf(1 << 30, 0));
}

test "modifier bits become named modifiers through the keymap" {
    var km = try Keymap.parse(testing.allocator, sample);
    defer km.deinit();
    try testing.expectEqual(key.Mods{ .shift = true, .ctrl = true }, km.modsOf(shift | control));
    try testing.expectEqual(key.Mods{ .alt = true }, km.modsOf(mod1));
    try testing.expectEqual(key.Mods{ .super = true }, km.modsOf(mod4));
    try testing.expectEqual(key.Mods{ .caps_lock = true, .num_lock = true }, km.modsOf(lock | mod2));
    try testing.expectEqual(key.Mods{}, km.modsOf(mod5)); // AltGr: a level, not a modifier here
}

test "bindModifiers: a virtual modifier is the real ones its keys or keysyms are mapped to" {
    var keys: [300]Keymap.KeyDef = @splat(.{});
    keys[64].groups = 1;
    keys[64].widths[0] = 1;
    keys[64].syms[0][0] = .{ .keysym = 0xffe9 }; // Alt_L
    const map = [_]ModMapEntry{ .{ .real = 3, .keycode = 64 }, .{ .real = 6, .keysym = 0xffeb }, .{ .real = 4, .keycode = 999 } };
    try testing.expectEqual(1 << 3, bindModifiers(&keys, &map, "Alt"));
    try testing.expectEqual(1 << 6, bindModifiers(&keys, &map, "Super"));
    try testing.expectEqual(0, bindModifiers(&keys, &map, "NumLock"));
    try testing.expectEqual(0, bindModifiers(&keys, &map, "Nonsense"));
}

test "malformed keymaps are errors, never crashes" {
    try testing.expectError(error.InvalidKeymap, Keymap.parse(testing.allocator, ""));
    try testing.expectError(error.InvalidKeymap, Keymap.parse(testing.allocator, "xkb_keymap {"));
    try testing.expectError(error.InvalidKeymap, Keymap.parse(testing.allocator, "xkb_keymap { xkb_keycodes \"unterminated { };"));
    // Every prefix and a few corruptions of a real keymap: an error or a
    // keymap, never out-of-bounds reads (the test allocator catches leaks).
    for (0..sample.len) |n| {
        if (Keymap.parse(testing.allocator, sample[0..n])) |parsed| {
            var km = parsed;
            km.deinit();
        } else |_| {}
    }
    var buf: [sample.len]u8 = sample.*;
    for (0..sample.len / 7) |i| {
        const at = (i * 7919) % buf.len;
        const old = buf[at];
        buf[at] = "{}[]<>\";=,+9"[i % 12];
        if (Keymap.parse(testing.allocator, &buf)) |parsed| {
            var km = parsed;
            _ = km.symbol(38, 0xff, 7);
            km.deinit();
        } else |_| {}
        buf[at] = old;
    }
    // Keycodes past the limit are skipped, not indexed.
    var km = try Keymap.parse(testing.allocator, "xkb_keymap { xkb_keycodes { <BIG> = 99999999999; <A> = 38; }; xkb_symbols { key <BIG> { [ a ] }; key <A> { [ b ] }; }; };");
    defer km.deinit();
    try testing.expectEqual('b', cp(&km, 38, 0, 0));
}

const levels_keymap =
    \\xkb_keymap { xkb_keycodes { <A> = 38; <B> = 39; <C> = 40; <RALT> = 108; };
    \\xkb_types { virtual_modifiers LevelThree,LevelFive;
    \\  type "TWO_LEVEL" { modifiers= Shift; map[Shift]= 2; };
    \\  type "ALPHABETIC" { modifiers= Shift+Lock; map[Shift]= 2; map[Lock]= 2; };
    \\  type "EIGHT_LEVEL" { modifiers= Shift+LevelThree+LevelFive; map[Shift]= 2; map[LevelThree]= 3;
    \\    map[Shift+LevelThree]= 4; map[LevelFive]= 5; map[Shift+LevelFive]= 6; };
    \\};
    \\xkb_symbols {
    \\  key <A> { type= "EIGHT_LEVEL", [ a, A, adiaeresis, Adiaeresis, x, X ] };
    \\  key <B> { type= "TWO_LEVEL", [ lstroke, Lstroke ] };
    \\  key <C> { [ zcaron, Zcaron ] };
    \\  key <RALT> { [ ISO_Level3_Shift ] };
    \\  modifier_map Mod5 { <RALT> };
    \\}; };
;

test "an unbound virtual modifier doesn't disable the bound ones" {
    var km = try Keymap.parse(testing.allocator, levels_keymap);
    defer km.deinit();
    try testing.expectEqual('a', cp(&km, 38, 0, 0)); // map[LevelFive] can't happen: not level 5
    try testing.expectEqual(0xe4, cp(&km, 38, mod5, 0)); // ä: LevelThree still works
    try testing.expectEqual(0xc4, cp(&km, 38, mod5 | shift, 0)); // Ä
}

test "Caps Lock capitalizes letters on keys whose type ignores it" {
    var km = try Keymap.parse(testing.allocator, levels_keymap);
    defer km.deinit();
    try testing.expectEqual(0x141, cp(&km, 39, lock, 0)); // ł → Ł, as xkbcommon does
    try testing.expectEqual(0x141, cp(&km, 39, lock | shift, 0));
    try testing.expectEqual(0xc4, cp(&km, 38, lock | mod5, 0)); // ä → Ä
    // ž/Ž (odd capital, even small) is a letter pair: alphabetic, so
    // Shift+Caps gives the small letter again.
    try testing.expectEqual(0x17d, cp(&km, 40, lock, 0));
    try testing.expectEqual(0x17e, cp(&km, 40, lock | shift, 0));
}

test "AZERTY's digit row is named by its digits, so Ctrl+1 matches" {
    var km = try Keymap.parse(testing.allocator, @embedFile("testdata/fr_azerty.xkb"));
    defer km.deinit();
    try testing.expectEqual(.@"1", km.keyOf(10, 0)); // & 1
    try testing.expectEqual(.@"2", km.keyOf(11, 0)); // é 2: nothing on level 1
    try testing.expectEqual(.@"4", km.keyOf(13, 0)); // ' 4: a digit beats punctuation
    try testing.expectEqual(.@"6", km.keyOf(15, 0)); // - 6
    try testing.expectEqual(.a, km.keyOf(24, 0)); // where US has q
    try testing.expectEqual('&', cp(&km, 10, 0, 0)); // what it types doesn't change
    // US keys keep their names: digits are on level 1 there.
    var us = try Keymap.parse(testing.allocator, sample);
    defer us.deinit();
    try testing.expectEqual(.@"1", us.keyOf(10, 0));
    try testing.expectEqual(.@"2", us.keyOf(11, 0)); // 2 @ ² ½
}

test "whether a key repeats: its own repeat=, else its interpretation's, else unknown" {
    var km = try Keymap.parse(testing.allocator, @embedFile("testdata/repeat.xkb"));
    defer km.deinit();
    try testing.expectEqual(false, km.repeats(24)); // q: repeat= No
    try testing.expectEqual(true, km.repeats(50)); // Shift_L: repeat= Yes
    try testing.expectEqual(false, km.repeats(77)); // Num_Lock: interpret, default False
    try testing.expectEqual(true, km.repeats(66)); // Caps_Lock: interpret, repeat= True
    try testing.expectEqual(null, km.repeats(10)); // 1: nothing says (Any isn't matched)
    try testing.expectEqual(null, km.repeats(999));
}

test "several keysyms on one level: the first names it" {
    var km = try Keymap.parse(testing.allocator, @embedFile("testdata/repeat.xkb"));
    defer km.deinit();
    try testing.expectEqual('w', cp(&km, 25, 0, 0));
    try testing.expectEqual('W', cp(&km, 25, shift, 0));
    try testing.expectEqual(.w, km.keyOf(25, 0));
}

test "repeat= with no value reads as unknown, not the token after it" {
    const text = @embedFile("testdata/repeat.xkb");
    // The key's body ends right after it: the `}` must still end it.
    const no_value = try std.mem.replaceOwned(u8, testing.allocator, text, "repeat= No, [               q,               Q ] };", "[ q, Q ], repeat= };");
    defer testing.allocator.free(no_value);
    var km = try Keymap.parse(testing.allocator, no_value);
    defer km.deinit();
    try testing.expectEqual(null, km.repeats(24));
    try testing.expectEqual('q', cp(&km, 24, 0, 0)); // the symbols after it still read
    // Caps_Lock's interpretation ends right after it. Patterns stay within
    // a line: checkouts may end lines with CRLF.
    const no_true = try std.mem.replaceOwned(u8, testing.allocator, text, "repeat= True;", "");
    defer testing.allocator.free(no_true);
    const in_compat = try std.mem.replaceOwned(u8, testing.allocator, no_true, "LockMods(modifiers=Lock);", "LockMods(modifiers=Lock); repeat=");
    defer testing.allocator.free(in_compat);
    var km2 = try Keymap.parse(testing.allocator, in_compat);
    defer km2.deinit();
    try testing.expectEqual(null, km2.repeats(66)); // Caps_Lock: no value given
    try testing.expectEqual(false, km2.repeats(77)); // the next interpretation still reads
}

test "Caps Lock capitalizes letters of any script with case (Armenian)" {
    var km = try Keymap.parse(testing.allocator, @embedFile("testdata/repeat.xkb"));
    defer km.deinit();
    try testing.expectEqual(0x561, cp(&km, 26, 0, 0)); // ա
    try testing.expectEqual(0x531, cp(&km, 26, lock, 0)); // Ա: the key is ALPHABETIC
    try testing.expectEqual(0x561, cp(&km, 26, shift | lock, 0));
}

test "Caps Lock matches xkbcommon on real keymaps (Turkish i and ı, German ß and µ, Georgian)" {
    // testdata/{tr,de,ge}.xkb: keymaps as xkbcommon 1.13 compiles and
    // sends them (xkb_keymap_get_as_string, xkeyboard-config); expected
    // code points from xkb_state_key_get_one_sym on the same keymaps.
    const Case = struct { file: []const u8, keycode: u32, plain: u21, caps: u21, caps_shift: u21 };
    const cases = [_]Case{
        .{ .file = @embedFile("testdata/tr.xkb"), .keycode = 48, .plain = 'i', .caps = 0x130, .caps_shift = 'i' }, // İ
        .{ .file = @embedFile("testdata/tr.xkb"), .keycode = 31, .plain = 0x131, .caps = 'I', .caps_shift = 0x131 },
        .{ .file = @embedFile("testdata/de.xkb"), .keycode = 20, .plain = 0xdf, .caps = 0x1e9e, .caps_shift = '?' }, // ẞ
        .{ .file = @embedFile("testdata/ge.xkb"), .keycode = 38, .plain = 0x10d0, .caps = 'A', .caps_shift = 0x10d0 },
    };
    for (cases) |c| {
        var km = try Keymap.parse(testing.allocator, c.file);
        defer km.deinit();
        try testing.expectEqual(c.plain, cp(&km, c.keycode, 0, 0));
        try testing.expectEqual(c.caps, cp(&km, c.keycode, lock, 0));
        try testing.expectEqual(c.caps_shift, cp(&km, c.keycode, shift | lock, 0));
    } // Caps Lock on a level its type doesn't capitalize: AltGr+M's µ
    // becomes Greek Μ, as xkbcommon's caps transformation (keysym upper
    // case, from the same Unicode data) does.
    var de = try Keymap.parse(testing.allocator, @embedFile("testdata/de.xkb"));
    defer de.deinit();
    const altgr = 1 << 7; // LevelThree is Mod5
    try testing.expectEqual(0xb5, cp(&de, 58, altgr, 0));
    try testing.expectEqual(0x39c, cp(&de, 58, altgr | lock, 0));
    // ß: xkbcommon capitalizes it to ẞ (UnicodeData has no simple
    // capital for it). Turkish AltGr+S, a level Caps Lock is preserved on:
    var tr = try Keymap.parse(testing.allocator, @embedFile("testdata/tr.xkb"));
    defer tr.deinit();
    try testing.expectEqual(0xdf, cp(&tr, 39, altgr, 0));
    try testing.expectEqual(0x1e9e, cp(&tr, 39, altgr | lock, 0));
    // French [s, S, ß, ẞ] has no type: ß small and ẞ capital make it
    // FOUR_LEVEL_ALPHABETIC, so Shift undoes Caps Lock on AltGr too.
    var fr = try Keymap.parse(testing.allocator, @embedFile("testdata/fr.xkb"));
    defer fr.deinit();
    try testing.expectEqual(0x1e9e, cp(&fr, 39, altgr | lock, 0));
    try testing.expectEqual(0xdf, cp(&fr, 39, shift | altgr | lock, 0));
}
