# Editor core

swala's model of a file being edited, with no window: the text, every change made to it, and positions that follow
the text. Tests, agents and (later) remote peers drive this model; the view only draws it. It lives in `src/editor/`
and uses nothing from zui but its pure text functions.

| File | What |
|---|---|
| `src/editor/rope.zig` | `Rope`: immutable balanced tree over owned or mapped text; lines; `replace` returns a new rope; `save` |
| `src/editor/Buffer.zig` | `Buffer`: a rope plus the log of operations; anchors; undo/redo per author |
| `src/editor/selection.zig` | `Selections`: cursors and selections (many at once) as anchors; moves, typing, deleting |
| `src/editor/Editor.zig` | `Editor`: buffer, each author's selections, and `Command`s run by name |
| `src/editor/Document.zig` | `Document`: an `Editor` over a file; saving, modified state |
| `src/editor/view.zig` | swala's window onto an `Editor`: drawing, keys, clicks |

## The rope

A file can be bigger than memory (a 56 GB SQL dump), so the rope never needs the whole text at once.

**Leaves over backings.** A `Rope` is a balanced binary tree (AVL). Its leaves are slices of a *backing*: bytes the
rope owns (typed or pasted text), or a file mapped read-only (`fromFile`, `mmap`). An opened file is one leaf over its
mapping. Nothing is read until looked at, and the OS pages in only what is, so memory follows what is on screen and
what was edited, not the file's size. (Windows reads the file whole for now.)

**Sums in the nodes.** Every node knows its subtree's length in bytes, and its newlines once counted. An offset is
found by walking down: go left if it falls in the left subtree's bytes, else right with the offset reduced. A line
number is found the same way with newlines. Both are O(log n).

**Edits share.** A rope never changes. `replace(from, to, text)` splits the tree at `from` and `to` and joins the head,
a new leaf for `text` and the tail. Splitting and joining build only the nodes on the path, O(log n), and rebalance
with AVL rotations; everything else is shared, reference counted (nodes and backings). Two small owned leaves are
merged when joined, so typing doesn't leave a leaf per key. `clone` is a snapshot: the same root.

**Lines counted in the background.** Newlines are counted per 1 MiB block of a backing: at once for owned text, by a
thread for a mapped file (tens of seconds for tens of GB). Until then the line-number queries (`lineCount`,
`lineStart`, `lineOf`) return null. The local ones (`lineStartAt`, `lineEndAt`, `nextLineStart`) scan from an offset
and always work, so selections never wait for a count: they find lines by scanning, never by number. A node's count,
once known, is cached in it.

Lines end at `\n`. `\r\n` is one ending: `lineEndAt` stops before the `\r`, so a line's text never includes it.

**Saving** (`save`) writes leaf by leaf into a new temp file beside the original, syncs it to disk, then renames it
over the original. A
crash midway leaves the old file whole, and a mapping of the old file stays valid: the renamed-over file lives on while
mapped.

Another program changing a mapped file shows through. Rewritten in place, lines come out wrong (searches stop at the
leaf's end, never read past it). Truncated, a read past its new end would fault (SIGBUS) and kill the editor: a log
file rotated while open is enough. `mapped.zig` registers every mapping and installs a SIGBUS handler; a fault inside
one of ours maps a page of zeros over the faulting page (`MAP_FIXED`) and returns, so the read continues and sees NULs.
The mapping is marked truncated (`Rope.truncated`), the title says "(shrank on disk)", and saving refuses (the size
changed, #192). A fault anywhere else goes to the handler that was there before. That is Linux: macOS doesn't fault
there, reads go on seeing the old bytes or zeros, and nothing tells (`mapped.faults`).

Once counted, finding a line's start or end skips 1 MiB blocks without a newline by their counts, so a gigabyte line
is crossed in about a thousand steps.

Limits (`ponytail:` in `rope.zig`, `mapped.zig`): before counting, scanning for a line's start or end is linear in
the line's length;
at most 64 files are mapped at once (more are read into memory).

### Drawing a big file

swala's view (`lines.zig`) asks the rope for lines by number once they're counted. Until then it estimates: bytes per
line from the file's first 64 KiB give a line count (for the scroll range) and, for line i, the first line start at or
after byte `i × bytes per line`. The gutter shows no numbers until they're known, and the document's description says
"counting lines". Each visible line is read leaf by leaf to its end, or until it holds as many grapheme clusters as
the view has columns (plus two), so a short line costs its length and a 1 GB line what shows. The widest line (the horizontal scroll range) is measured whole for files up to
64 MiB; for bigger ones it is the widest line shown so far.

A gigabyte line must not cost its length per frame or per key:

- Rows: until lines are counted, finding the next row (or aligning an estimate to a line start) reads at most 256 KiB
  (`scan_budget`); with no newline by then, a row starts there, provisionally, at a character boundary, with no line
  break at its end.
- Text: a row is read up to 64 bytes a column (`bytesFor`): a cluster of a million combining marks is cut.
- Columns: a row is read from a column at the view's left edge, not from column 0. `Clusters` walks a span of the rope
  a window at a time, nothing allocated; the view keeps marks (column, byte) on long lines and walks on from the
  nearest, so the next frame, the caret's column and a click start near where the view is. Tab stops still count
  from the line's start. The first walk far into a long line reads up to there, once.
- Caret steps (`selection.zig`): right reads the next cluster from the caret, left a 4 KiB window before it; up and
  down walk to the column. Nothing copies the line.

Pixels are f32 when drawn, exact only up to 16M: at 17 px a line, a million lines. So zui's `Scroll` keeps its offset
and content size in f64, and swala computes each row's y from line 0's (far above the view) in f64, converting only
the result, a position within the view, to f32. Horizontal positions stay f32: scrolled past 16M pixels, text is
drawn and hit a few pixels off.

## Operations

A `Buffer` is a rope and a log. `edit(author, edits)` takes one or more replacements (`Edit{ from, to, text }`, one
per cursor), sorted and not overlapping, in the current text's offsets. They are applied last to first, so each one's
offsets are still right when its turn comes, and each becomes an `Op`:

- `id`: replica and Lamport clock. Each op takes `clock + 1`; `witness(c)` raises the clock past an op seen from
  another replica, so ops can be put in one order across replicas (by clock, then replica).
- `author`: who made it (`local` = 0 is the user; agents and peers get other numbers).
- `group`: the `edit` call it came from, the unit of undo.
- `at`, `removed`, `inserted`: what changed, in the text as it was just before. Enough to revert it.

Invalid edits (out of order, overlapping, past the end, `from > to`) return `error.InvalidEdit` and change nothing.

## Anchors

`addAnchor(at, bias)` gives a position that follows the text. After each op, every anchor is moved (`transform`):

- before the replaced text, its start included: stays;
- after it, its end included: moves by the length difference;
- strictly inside removed text, or exactly where text was only inserted: the bias decides. `.left` goes to the
  start, `.right` past the new text. A cursor is a right anchor (typing pushes it along). At a selection's start,
  a `.left` anchor stays before text inserted there, so the selection grows to take it in; a `.right` one moves past
  it and the selection doesn't grow. swala's selections use `.right` for both ends.

Removed anchors' slots are reused.

## Undo and redo

Each author has an undo and a redo stack of groups. `undo(author)` takes the author's last group and builds its
inverse (`invert`): for each op, replace its inserted text with what it removed.

The inverse must use offsets of the text as it is now, not as it was:

1. Within the group, ops were applied last to first, so a later op sits before an earlier one and shifts it. Op k's
   inserted text starts at its `at` plus the length differences of the group's ops after it.
2. Then every group since is gone through: an edit entirely before the range shifts it, one entirely after leaves it
   alone, one that overlaps it means someone changed that text since. Then `undo` returns `error.Conflict` and drops
   the group from the author's history (the next undo goes further back).
3. Groups that cancel out are skipped: an edit and the undo right after it (or an undo and its redo), matched like
   brackets. Without this, undoing twice in a row would conflict with the first undo.

Typing is one undo step per run, not per key: `editWith(…, .{ .merge = true })` joins the author's last group when
that was typing too and nothing happened since (no other group in the log, no undo). Only insertions join, and
only where they don't land inside text the step inserted (`landsInside`): undoing the step would otherwise have to
take out text with new text in its middle. The step's inserted text is kept as ranges (`typing`, touching ranges
merged, so a run at one cursor is one range) and moved along as the step grows, so the check costs one comparison
per range, however long the run. `endTyping(author)` ends a run; `Editor.run` calls it for every command but `insert`, so typing, moving the
caret and typing again are two steps. Because a
merged group's ops go forward (each after the last) while a multi-cursor group's go backward, `invert` moves each op
through every op after it in the group, then through the groups since, with the same rules. Insertions that end up
at the same offset keep their order: the group's later op is earlier in the text.

The inverse is applied as a new group (so the log only grows) that remembers which group it reverts (`inverts`), and
goes on the redo stack. `redo` does the same from the redo stack back to undo. A new `edit` clears the author's redo.

Limits (`ponytail:` in `Buffer.zig`): one replica. Anchors are offsets moved by each local op and remote ops can't be
merged yet; collaboration (E16) makes anchors (op id, offset in its insertion) and merges ops by id. The log keeps
every op's text for the buffer's life.

## Selections

A `Selection` is two anchors, `tail` (where it started) and `head` (the caret), both right-biased: typing at a cursor
pushes it along. Empty, it is a cursor. Since they are anchors, every edit, anyone's, moves them; `normalize` then
sorts the list and merges selections that overlap or cursors that meet, so the list stays sorted, disjoint and
non-empty. Another author's edit moves the anchors without the selections knowing, so `insert`, `delete` and
`addCursor` normalize first: two cursors that an edit brought together type once.

Moves (`move(motion, extend)`):

- `word_left`/`word_right` go to the start of the word before or the end of the word after: back or forward past what
  isn't a word, then past the word. Word characters are ASCII letters, digits, `_`, and every non-ASCII byte (a
  simplification of UAX #29).
- `left`/`right` step over one grapheme cluster (`zui.grapheme`, UAX #29) within the line's text; at a line's edge
  they go to the neighbouring line's end or start, so `\r\n` is one step. Without `extend`, a selection collapses to
  its start (left) or end (right) instead.
- `up`/`down` go to the same column on the next line: columns count graphemes, tabs to the next stop of
  `lines.tab_width`, as swala draws them. The column is kept as `goal`, so passing a short line doesn't lose it.
  Up on the first line goes to the start, down on the last to the end.
- `line_start`, `line_end`, `doc_start`, `doc_end`.

Editing works on every selection at once, as one `Buffer.edit`:

- `insert(text)` replaces each selection (a cursor replaces nothing) and leaves the carets after the text, also for
  selections made backwards (heads are turned to the ends first). Typing at
  cursors merges into the previous typing step; replacing a selection starts a new step.
- `delete(forward)` removes each selection, or for a cursor the grapheme before (Backspace) or after (Delete) it.
  Cursors that reach the same text make one edit.
- `addCursor(up)` adds a cursor above the first or below the last caret, at its column; `addCursorAt(at)` adds one at an
  offset (Alt+click); `collapse` keeps the first.

Limits (`ponytail:` in `selection.zig`): words are simplified, and undo doesn't put back the selections an edit was
made with.

## The view

swala's window (`view.zig`) draws an `Editor` and edits through it, as the local author:

- Key presses go through the view's `Keymap` (below). Typed text is `insert`, unless the keymap took the key that
  typed it.
- A press on the text places the caret (Shift extends the first selection, Alt adds a cursor); holding it and moving
  selects. The modifiers are the ones held when the button went down, followed through key events in order.
- Clicks are placed by the last frame's geometry: line from y (the line drawn there: before lines are counted, the
  view keeps each drawn row's start), column from x (`lines.byteAtColumn`, the nearest place between grapheme
  clusters). Columns count clusters, as selections do, so clicks, carets and arrow keys agree.
- After a command, the view scrolls the first caret into view, with a column and the scrollbar's room to spare.
- The first caret is the frame's `text_area`: input methods open their candidates beside it. What they compose (the
  preedit) is drawn there, underlined, over the text after it; it types nothing until committed.
- The scrollbars lie over the text with no track drawn: only a thumb takes presses, so a click at the text's right or
  bottom edge places the caret.
- Each visible line draws the part of each selection on it (one more column past its end for the line break), then
  its text, then its carets: bars 2 logical pixels wide, only while the window is focused (`Frame.focused`, the
  compositor's `activated`).
- The document's description adds the caret's line and column: `lines 1-7 of 100; line 3, column 5`.

Carets and clicks use columns times the width of "0", as the text is laid out: right for monospace ASCII, off for
wide characters (text layout, E4, will measure).

## Commands

`Editor` is the core as the rest of swala (and anything outside it) sees it: a `Buffer`, a `Selections` per author,
and `run(author, command)`. Nothing edits but through a command, so keys (once bound, #66), the palette, tests,
agents and remote peers all do the same thing the same way.

`Command` is a tagged union: the tag is the command's name, its payload the arguments (`move: { motion, extend }`,
`insert: { text }`, `delete: { forward }`, `add_cursor`, `collapse`, `select: { tail, head }`, `select_all`, `undo`,
`redo`). `runJson` takes the same as JSON, `{"insert": {"text": "x"}}`, parsed by `std.json` straight into the union:
an unknown name or field, a missing or mistyped argument, or two commands in one object is `error.InvalidCommand` and
changes nothing. Offsets an outsider passes are clamped to the text.

Each author's selections are made on first use (one cursor at the start). An agent typing at its cursors moves the
user's cursor only as any edit does, through anchors, and undo stays per author.

## Key bindings

`keymap.zig` binds key strokes to actions. An action is an `Editor.Command` or something swala does around the editor
(`save`, `copy`, `cut`, `paste`). Bindings are written as text: a stroke is modifiers then a key, `ctrl+shift+z` (key names as `zui.Key` has
them, case and `_` ignored: `PageDown`), and a chord is strokes separated by spaces, `ctrl+k ctrl+c` (up to 4).
Modifiers must match exactly; Caps Lock and Num Lock don't count. `bind` replaces what the keys were bound to,
`unbind` removes it.

`Keymap.press(key)` follows a chord: a stroke that completes a binding gives its action; one that (with the strokes
before) starts a longer binding gives `pending` and waits, longest first (with `ctrl+k` and `ctrl+k ctrl+c` both
bound, Ctrl+K waits, so `ctrl+k` alone never runs, as in other editors). A stroke that breaks a chord counts on its
own (Ctrl+K then Ctrl+Z undoes). Modifier and lock keys pressed alone don't end a chord, nor does the held first
stroke repeating; repeats of a chord's last key are taken too, so holding `x` in `ctrl+k x` types nothing. Losing
focus forgets the chord (`reset`). The view drops the text event of a key the keymap took, so a chord's second stroke
doesn't type. Modifiers, locks and `unknown` can't be bound.

`Keymap.default` holds swala's keys: arrows (Ctrl: by word, Shift: extend), Home/End (Ctrl: document), Backspace,
Delete (Ctrl too, by character for now), Enter, Tab (Shift too), Escape (one cursor), Ctrl+A, Ctrl+Z, Ctrl+Shift+Z
or Ctrl+Y, Ctrl+Alt+Up/Down (add a cursor), Ctrl+S (save), Ctrl+C or Ctrl+Insert (copy), Ctrl+X or Shift+Delete (cut),
Ctrl+V or Shift+Insert (paste). Copying takes each non-empty selection's text, one per line; cutting then deletes it.
There is no settings file to change them from yet.

## Documents and saving

A `Document` is an `Editor` over a file (`Document.open`: mapped, lines counted in the background) plus what saving
needs: the path, the file's size and modification time as last read or written, and the local author's history
when last saved.

- **Modified.** `Buffer.mark(author)` says where an author's history stands: the group on top of their undo stack, as
  the group it stands for (a redo inverts an undo that inverts the original, so it stands for the original), and how
  many changes everyone else made (each typed key counts, even one that joins a step). The document is modified when its mark differs from the saved one, so undoing (or
  redoing) back to the saved text makes it unmodified again. Saving ends the typing run first, or typing on would
  join the saved step.
- **Saving** (Ctrl+S in swala). If the file's size, mtime or inode changed since it was read, someone else wrote it
  (or renamed another file over it): the save refuses (`error.ChangedOnDisk`) rather than overwrite their work. Otherwise `Rope.save` writes a temp file
  beside it with the old file's permissions, syncs it, and renames it over the old one; any failure leaves the old
  file whole and the text modified. Writing a big file takes a while, so the file is checked again just before the
  rename (`prepareSave`, `finishSave`), against the file as it was when the save began. If reading the text to write it
found the file it maps cut short (a program holding the old file open truncates it), the save stops
(`error.Truncated`) rather than write NULs over the good file; a text already read as cut short isn't saved either. Errors are logged.
- **Title.** The window title is `● name - swala` while modified (`Frame.title`; zui sends it only when it changes).

Limits (`ponytail:` in `Document.zig`): the file must exist; a file changed on disk can't be reloaded or merged yet;
a change between the last check and the rename is still overwritten (rename can't compare and swap; the window is a
stat and a rename long).
