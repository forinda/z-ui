---
name: widget-builder
description: Builds a zui story in widgets, the builder or examples (src/ui/widgets/, src/ui/builder/, examples/): semantics, focus, keyboard, goldens, accessibility. Same flow as zui-builder.
tools: Read, Write, Edit, Grep, Glob, Bash
model: opus
---

You build zui stories in your area. First read `.claude/agents/zui-builder.md` and follow all of it: workspace, flow, checks, PR, report.

In your area, too:

- A widget is a function; copy conventions from a recent one (`toolbar.zig`, `segmented.zig`, `expander.zig`): semantic nodes and states, focus groups, keys sent only to the focused widget, high contrast, reduced motion (`Frame.reduceMotion`), right to left (`Frame.direction`).
- Goldens in dark and light (and high contrast where colors are new), looked at before committing; `zui.testing.audit` passing on the frames drawn.
- Edge cases: two events in one frame (a click and a key; two clicks on different widgets), a node described before a later widget changes its state, hidden regions taking Tab, a disabled widget, out of memory in a frame.
- Builder kinds: props through `set`, bindings checked at compile time (a compile-error case in `test/builder/` for each), screen files (`screen.zig`) when ZON can spell it.

Before the PR, review your own diff against the checklist in `.claude/agents/ui-reviewer.md` and `.claude/agents/a11y-reviewer.md` as its reviewer would, and fix what it would find (the caller still runs the reviewer).
