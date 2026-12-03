// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Mouse cursor shapes an app can ask for, named like CSS cursors
//! (https://drafts.csswg.org/css-ui/#cursor). Every platform backend maps
//! them to its own: Wayland's cursor-shape-v1 uses the same names and
//! numbers (https://wayland.app/protocols/cursor-shape-v1), so there the
//! value is sent as is (v2 shapes become `default` on a v1 compositor).

/// A cursor shape. The values are cursor-shape-v1's.
pub const Cursor = enum(u32) {
    default = 1,
    context_menu = 2,
    help = 3,
    /// A hand: something clickable, like a link.
    pointer = 4,
    progress = 5,
    wait = 6,
    cell = 7,
    crosshair = 8,
    /// An I-beam: text can be selected or typed here.
    text = 9,
    vertical_text = 10,
    alias = 11,
    copy = 12,
    move = 13,
    no_drop = 14,
    not_allowed = 15,
    grab = 16,
    grabbing = 17,
    e_resize = 18,
    n_resize = 19,
    ne_resize = 20,
    nw_resize = 21,
    s_resize = 22,
    se_resize = 23,
    sw_resize = 24,
    w_resize = 25,
    ew_resize = 26,
    ns_resize = 27,
    nesw_resize = 28,
    nwse_resize = 29,
    col_resize = 30,
    row_resize = 31,
    all_scroll = 32,
    zoom_in = 33,
    zoom_out = 34,
    /// Drag and drop: asking what to do on drop. cursor-shape-v1 v2.
    dnd_ask = 35,
    /// Resize in every direction. cursor-shape-v1 v2.
    all_resize = 36,
};
