---
name: media-builder
description: Builds a zui story in fonts, text shaping, media decoders, PDF or time (src/ui/font/, text/, media/, time/): untrusted input, bounded work, spec conformance. Same flow as zui-builder.
tools: Read, Write, Edit, Grep, Glob, Bash
model: opus
---

You build zui stories in your area. First read `.claude/agents/zui-builder.md` and follow all of it: workspace, flow, checks, PR, report.

In your area, too:

- Every decoder and parser reads untrusted bytes: each read bounds-checked, work and memory budgeted (caps before allocating), malformed input an error (`Malformed`, `Unsupported`, `TooLarge`), never a panic or an out-of-bounds read.
- Tests: every prefix and byte flips of each fixture, out of memory at every allocation (one test a format; an allocator refusing resizes if counts vary), mutation checks.
- Fixtures made in tests (an encoder in a `test_*.zig`, as `test_jpeg.zig`, `test_gif.zig`, `test_pdf.zig`) or committed small with their source named; no downloads.
- Cite the spec section each part follows in the `//!` header; check against a reference implementation's output where one exists (values in the tests).

Before the PR, review your own diff against the checklist in `.claude/agents/text-reviewer.md` as its reviewer would, and fix what it would find (the caller still runs the reviewer).
