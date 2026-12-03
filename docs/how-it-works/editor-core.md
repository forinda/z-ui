# Editor core

swala's model of a file being edited, with no window: the text, every change made to it, and positions that follow
the text. Tests, agents and (later) remote peers drive this model; the view only draws it. It lives in `src/editor/`
and uses nothing from zui but its pure text functions.

| File | What |
|---|---|
| `src/editor/rope.zig` | `Rope`: immutable text in shared chunks; lines; `replace` returns a new rope |
| `src/editor/Buffer.zig` | `Buffer`: a rope plus the log of operations; anchors; undo/redo per author |

## The rope

A `Rope` is a list of chunks of at most `chunk_size` (1024) bytes, and two prefix sums: the byte offset where each
chunk starts (`starts`) and the newlines before it (`newlines`). So:

- the chunk holding an offset is a binary search over `starts` (`chunkAt`);
- `lineStart(n)` binary-searches `newlines` for the chunk holding the n-th newline, then scans that one chunk;
- `lineOf(offset)` is the newlines before the offset's chunk plus those in the chunk up to it.

A rope never changes. `replace(from, to, text)` builds a new one: the chunks before and after the edit are shared
(their reference count goes up), and only the bytes around the edit (`head ++ text ++ tail`) become new chunks, split
into nearly equal pieces. `clone` is a snapshot: the same chunks, its own lists. When the last rope using a chunk
goes, the chunk is freed.

Lines end at `\n`. `\r\n` is one ending: `lineEnd` stops before the `\r`, so a line's text never includes it.

Limits (`ponytail:` in `rope.zig`): each edit copies the chunk list and the sums, O(chunks), well under a millisecond
for a 64 MiB file. A balanced tree with summaries (Zed's SumTree) is the upgrade. Small chunks left by edits aren't
merged.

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
  start, `.right` past the new text. A cursor is a right anchor (typing pushes it along); the start of a selection
  that should not grow is a left one.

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

The inverse is applied as a new group (so the log only grows) that remembers which group it reverts (`inverts`), and
goes on the redo stack. `redo` does the same from the redo stack back to undo. A new `edit` clears the author's redo.

Limits (`ponytail:` in `Buffer.zig`): one replica. Anchors are offsets moved by each local op and remote ops can't be
merged yet; collaboration (E16) makes anchors (op id, offset in its insertion) and merges ops by id. The log keeps
every op's text for the buffer's life.
