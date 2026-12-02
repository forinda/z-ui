# Contributing

Thanks for helping. z-ui is built from scratch on purpose: the point is to
understand every layer. Keep that in mind when proposing dependencies (the
answer is usually no; tree-sitter is the one exception).

## Workflow

1. Pick an open **story** issue (sub-issue of an **epic**), or open one.
2. Comment that you're taking it.
3. Branch: `<issue-number>-short-name`, e.g. `12-wayland-registry`.
4. Open a PR that says `Closes #<issue>`. Keep PRs to one story.

## Labels

- `epic` — large area of work; stories hang under it as sub-issues
- `story` — one deliverable piece of an epic
- `area:*` — platform, render, font, text, core, widgets, editor, docs, build, a11y
- `bug`, `good first issue`, `help wanted`

## Code

- Zig 0.17. Run `zig fmt` before committing.
- `zig build test` must pass on your platform.
- Public declarations get `///` doc comments; each file gets a `//!` header
  saying what it does. These become the API docs.
- Prefer plain functions and concrete types. Interfaces only at backend seams
  (platform, renderer).
- Non-trivial logic ships with a test next to it (`test "..." {}`).
- No new third-party dependencies without an issue discussing it first.

## Commit messages

Conventional style: `feat(font): parse cmap format 4`, `fix(wayland): ...`,
`docs: ...`.

## License

By contributing you agree your contributions are licensed under
[MPL-2.0](LICENSE). New source files start with:

```zig
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
```
