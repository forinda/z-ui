# z-ui

A lean, composable, cross-platform desktop UI framework in Zig — built from
the ground up, driven by **swala**, a code editor built on top of it.

> Status: early design. Nothing usable yet. Progress is tracked in
> [milestones](../../milestones) and [issues](../../issues) (epics and stories).

The framework (`zui`, `src/ui/`) and swala (`src/editor/`) live
together for now. Once swala is ready it moves to its own repo; zui stays here.

## Why

Editors like VS Code are great but heavy (Electron). z-ui aims to be the
foundation for fast, compact desktop apps — first target: a code editor —
without a browser engine underneath.

Everything is written in Zig and talks directly to the OS:

- **Platform:** Wayland wire protocol (no libwayland), Win32, Cocoa via the
  Objective-C runtime
- **Rendering:** software rasterizer first, GPU backends later
- **Text:** own font engine (TrueType/OpenType parsing, rasterization, kerning, ligatures)
- **UI:** immediate-style API, state kept by stable ID, flexbox-like layout

## Layout

```
docs/       pointer to the website (docs live there), handoff notes
src/ui/     zui framework (never imports editor code)
src/editor/ swala, the editor app
```

## Build

Requires Zig 0.17.

```sh
zig build test   # run tests
zig build run    # run swala
zig build docs   # API docs into zig-out/docs (once E0 lands)
```

## Docs

The docs live on the website, https://forinda.github.io/z-ui-website/:

- [Getting started](https://forinda.github.io/z-ui-website/guide/getting-started)
- [Design](https://forinda.github.io/z-ui-website/design)
- [Roadmap](https://forinda.github.io/z-ui-website/design/roadmap)
- [Features](https://forinda.github.io/z-ui-website/design/features): what is built and what is still missing
- [How it works](https://forinda.github.io/z-ui-website/how-it-works)
- [Contributing](CONTRIBUTING.md)
- [Agent and code rules](AGENTS.md)
- [Security policy](SECURITY.md)
- [Code of Conduct](CODE_OF_CONDUCT.md)

## License

[MPL-2.0](LICENSE). Use it in open or closed, commercial or personal
projects. Changes to z-ui files must stay under MPL-2.0 and copyright
notices must be kept.

The bundled fonts in `src/ui/font/bundled/` (JetBrains Mono, Inter) are third-party works under the
[SIL Open Font License 1.1](src/ui/font/bundled/JetBrainsMono-OFL.txt), not MPL-2.0; their license texts sit beside them.
