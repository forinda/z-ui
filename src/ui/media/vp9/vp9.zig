// SPDX-License-Identifier: MIT

//! `zui.media.vp9` (#986): a VP9 decoder (VP9 Bitstream & Decoding Process Specification v0.6), profiles 0
//! and 2 (4:2:0 at 8 and 10 or 12 bits): `frames` splits a packet's superframe, `Decoder.decode` takes one
//! frame at a time and gives the frame to show, `toRgbInto` makes it pixels by its colour space and range.
//!
//! ponytail: references of another size are scaled as §8.5.2.3 says, unchecked against libvpx (no fixture
//! has one); prediction and the loop filter work sample by sample, and the boolean decoder (`vp8.Bools`) reads
//! a bit at a time, all on the caller's thread with no frame threading: SIMD and threads when 1080p is slow.

const decode = @import("decode.zig");
const header = @import("header.zig");

pub const Decoder = decode.Decoder;
pub const Picture = decode.Picture;
pub const Error = decode.Error;
pub const toRgbInto = decode.toRgbInto;
pub const frames = header.frames;
pub const max_frames = header.max_frames;
