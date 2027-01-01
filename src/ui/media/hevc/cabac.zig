// SPDX-License-Identifier: MIT

//! HEVC's CABAC (Rec. ITU-T H.265 §9.3): the context variables' init from
//! initValue (9.3.2.2: slope and offset, 9-6), the arithmetic decoding
//! engine (9.3.4.3: decisions, bypass, terminate; the same arithmetic as
//! H.264's, its LPS ranges and transitions), wavefront synchronization's
//! saved contexts (9.3.2.4), and the engine started again where a
//! substream or PCM samples end.
//!
//! Untrusted input: a read past the data reads zeros, `overrun` says so.

const std = @import("std");
const tab = @import("cabac_tables.zig");
const h264_tab = @import("../h264/cabac_tables.zig");

pub const Ctx = tab.Ctx;
pub const total = tab.total;

pub const State = struct { state: u8, mps: u1 };

pub const Engine = struct {
    b: []const u8,
    at: usize = 0,
    range: u32 = 510,
    offset: u32 = 0,
    ctx: [tab.total]State = undefined,

    /// initType (9.3.2.2): I 0; P 1, or 2 with cabac_init_flag; B 2, or 1 with it.
    pub fn initType(slice_type: u2, cabac_init: bool) usize {
        return switch (slice_type) {
            2 => 0,
            1 => if (cabac_init) 2 else 1,
            else => if (cabac_init) 1 else 2,
        };
    }

    /// Every context for a slice of `qp` and `init_type` (9.3.2.2).
    pub fn initContexts(e: *Engine, qp: i32, init_type: usize) void {
        const q = std.math.clamp(qp, 0, 51);
        for (&e.ctx, tab.init[init_type]) |*c, v| {
            const m: i32 = @as(i32, v >> 4) * 5 - 45;
            const n: i32 = (@as(i32, v & 15) << 3) - 16;
            const pre = std.math.clamp(((m * q) >> 4) + n, 1, 126);
            c.* = if (pre <= 63) .{ .state = @intCast(63 - pre), .mps = 0 } else .{ .state = @intCast(pre - 64), .mps = 1 };
        }
    }

    /// The arithmetic decoder started at byte `byte` (9.3.2.6).
    pub fn start(e: *Engine, byte: usize) void {
        e.at = byte * 8;
        e.range = 510;
        e.offset = 0;
        for (0..9) |_| e.offset = (e.offset << 1) | e.bit();
    }

    fn bit(e: *Engine) u32 {
        const at = e.at;
        e.at += 1;
        if (at >= e.b.len * 8) return 0;
        return (e.b[at >> 3] >> @intCast(7 - (at & 7))) & 1;
    }

    /// Whether the engine has read past the data by more than its window: a slice cut short.
    pub fn overrun(e: *const Engine) bool {
        return e.at > e.b.len * 8 + 16;
    }

    /// The byte after a terminating bin of 1 and its alignment (9.3.4.3.5: the last bit read is the
    /// alignment bit or pcm_flag's): where PCM samples or the next substream start.
    pub fn nextByte(e: *const Engine) usize {
        return (e.at + 7) / 8;
    }

    /// DecodeDecision (9.3.4.3.2) of context `i`.
    pub fn decision(e: *Engine, i: usize) u1 {
        const c = &e.ctx[i];
        const q = (e.range >> 6) & 3;
        const lps: u32 = h264_tab.range_lps[c.state][q];
        e.range -= lps;
        var b: u1 = undefined;
        if (e.offset >= e.range) {
            b = 1 - c.mps;
            e.offset -= e.range;
            e.range = lps;
            if (c.state == 0) c.mps = 1 - c.mps;
            c.state = h264_tab.trans_lps[c.state];
        } else {
            b = c.mps;
            c.state = h264_tab.trans_mps[c.state];
        }
        while (e.range < 256) {
            e.range <<= 1;
            e.offset = (e.offset << 1) | e.bit();
        }
        return b;
    }

    /// A decision of element `c`'s context `inc`.
    pub fn dec(e: *Engine, c: Ctx, inc: usize) u1 {
        return e.decision(@as(usize, @backingInt(c)) + inc);
    }

    /// DecodeBypass (9.3.4.3.4).
    pub fn bypass(e: *Engine) u1 {
        e.offset = (e.offset << 1) | e.bit();
        if (e.offset >= e.range) {
            e.offset -= e.range;
            return 1;
        }
        return 0;
    }

    /// `n` bypass bins, most significant first.
    pub fn bypassBits(e: *Engine, n: u5) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = (v << 1) | e.bypass();
        return v;
    }

    /// DecodeTerminate (9.3.4.3.5).
    pub fn terminate(e: *Engine) u1 {
        e.range -= 2;
        if (e.offset >= e.range) return 1;
        while (e.range < 256) {
            e.range <<= 1;
            e.offset = (e.offset << 1) | e.bit();
        }
        return 0;
    }
};

test "#977: contexts from initValue as 9.3.2.2 says: 154 is the equiprobable state at any QP" {
    var e: Engine = .{ .b = &.{} };
    e.initContexts(30, 0);
    // initValue 154: slope 9 (m 0), offset 10 (n 64): preCtxState 64, pStateIdx 0, valMps 1.
    const sao_merge = @backingInt(Ctx.transquant_bypass);
    try std.testing.expectEqual(State{ .state = 0, .mps = 1 }, e.ctx[sao_merge]);
    // split_cu_flag's first (139 at initType 0): slope 8, offset 11: m −5, n 72: at QP 30, 72 − 10 = 62:
    // pStateIdx 1, valMps 0.
    try std.testing.expectEqual(State{ .state = 1, .mps = 0 }, e.ctx[@backingInt(Ctx.split_cu)]);
}
