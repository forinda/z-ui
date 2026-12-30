// SPDX-License-Identifier: MIT

//! `zui.media.vp9` (#986): a VP9 decoder (VP9 Bitstream & Decoding Process Specification v0.6), profiles 0
//! and 2 (4:2:0 at 8 and 10 or 12 bits): `frames` splits a packet's superframe, `Decoder.decode` takes one
//! frame at a time and gives the frame to show, `toRgbInto` makes it pixels by its colour space and range.
//! Specification: https://storage.googleapis.com/downloads.webmproject.org/docs/vp9/vp9-bitstream-specification-v0.6-20160331-draft.pdf
//!
//! ponytail: references of another size are scaled as §8.5.2.3 says, unchecked against libvpx (no fixture
//! has one); prediction and the loop filter work sample by sample, and the boolean decoder (`vp8.Bools`) reads
//! a bit at a time, all on the caller's thread with no frame threading: SIMD and threads when 1080p is slow.

const decode = @import("decode.zig");
const header = @import("header.zig");

/// A stream's decoder: `init(gpa, max_pixels)`, `decode` a frame at a time, `reset` on a seek, `deinit`.
pub const Decoder = decode.Decoder;
/// A decoded frame's planes, owned by the decoder and valid only until its next `decode`: make it pixels
/// (`toRgbInto`) or copy it before decoding again.
pub const Picture = decode.Picture;
/// What `Decoder.decode` refuses: `Malformed`, `Unsupported` (profiles 1 and 3, RGB), `TooLarge` (past
/// `max_pixels`), `OutOfMemory`.
pub const Error = decode.Error;
/// A picture as opaque 8-bit ARGB pixels in a caller's `w` × `h` image, cut or black around it.
pub const toRgbInto = decode.toRgbInto;
/// A packet's frames: a superframe's (Annex B) in order, else the packet itself; into a caller's buffer of
/// `max_frames` slices of the packet.
pub const frames = header.frames;
/// The most frames a superframe holds (Annex B: 8).
pub const max_frames = header.max_frames;
