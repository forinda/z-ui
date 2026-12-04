<img src="https://raw.githubusercontent.com/forinda/z-ui-website/main/public/logo.svg" alt="" width="72" height="72">

# z-ui

A lean desktop UI framework written from scratch in Zig: no browser engine, no C libraries, not even libc. It talks to the OS
directly, draws its own pixels and reads its own fonts. **swala**, a code editor built on it, drives the work. For
syntax it uses tree-sitter, the one third-party dependency: vendored and built from source, for swala only. swala
highlights JSON, Zig and Markdown.

> **Pre-alpha.** Nothing is stable yet. Today swala opens, scrolls, edits and saves files on Linux (Wayland); Windows
> and macOS come later. [Where z-ui stands](https://forinda.github.io/z-ui-website/design/features).

## Why

Apps like VS Code are great but heavy: a browser runs underneath. z-ui aims to be the base for fast, compact desktop
apps, with everything from the window to the glyphs in one small codebase you can read:

- **Platform:** the Wayland wire protocol (no libwayland); Win32 and Cocoa to come
- **Rendering:** a software rasterizer first, GPU backends later
- **Text:** its own font engine (TrueType/OpenType) and text layout
- **UI:** immediate-style API, state kept by stable ID, flexbox-like layout

## Try it

Requires Zig 0.17, nothing else.

```sh
zig build run -- README.md   # run swala on a file
zig build hello              # a first zui app (examples/hello.zig)
zig build test               # run the tests
```

## Learn more

[Getting started](https://forinda.github.io/z-ui-website/guide/getting-started) writes a first app on zui. Docs, design
notes and how each layer works: **[forinda.github.io/z-ui-website](https://forinda.github.io/z-ui-website/)**.
Want to help? See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MPL-2.0](LICENSE). Use it in open or closed, commercial or personal
projects. Changes to z-ui files must stay under MPL-2.0 and copyright
notices must be kept.

The bundled fonts in `src/ui/font/bundled/` (JetBrains Mono, Inter) are third-party works under the
[SIL Open Font License 1.1](src/ui/font/bundled/JetBrainsMono-OFL.txt), not MPL-2.0; their license texts sit beside them.
tree-sitter and its grammars in `vendor/` are under their own MIT licenses ([vendor/README.md](vendor/README.md)).
