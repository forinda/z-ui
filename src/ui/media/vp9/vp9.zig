// SPDX-License-Identifier: MIT

//! `zui.media.vp9` (#986): a VP9 decoder (VP9 Bitstream & Decoding Process Specification v0.6), profiles 0
//! and 2 (4:2:0 at 8 and 10 or 12 bits): `frames` splits a packet's superframe, `Decoder.decode` takes one
//! frame at a time and gives the frame to show, `toRgbInto` makes it pixels by its colour space and range.

const decode = @import("decode.zig");
const header = @import("header.zig");

pub const Decoder = decode.Decoder;
pub const Picture = decode.Picture;
pub const Error = decode.Error;
pub const toRgbInto = decode.toRgbInto;
pub const frames = header.frames;
pub const max_frames = header.max_frames;
