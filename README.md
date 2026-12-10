<img src="https://raw.githubusercontent.com/forinda/z-ui-website/main/public/logo.svg" alt="" width="72" height="72">

# z-ui

A lean desktop UI framework written from scratch in Zig: no browser engine, no C libraries, not even libc. It talks to the OS
directly, draws its own pixels and reads its own fonts. [**swala**](https://github.com/forinda/swala), a code editor
built on it in its own repository, drives the work.

> **Pre-alpha.** Nothing is stable yet. zui runs on Linux (Wayland) today: v0.1.0 makes it usable there, v1.0 ships
> apps on Linux, Windows and macOS. [Where z-ui stands](https://forinda.github.io/z-ui-website/design/features).

## Why

Apps like VS Code are great but heavy: a browser runs underneath. z-ui aims to be the base for fast, compact desktop
apps, with everything from the window to the glyphs in one small codebase you can read:

- **Platform:** the Wayland wire protocol (no libwayland); Win32 and Cocoa to come
- **Rendering:** a software rasterizer first, GPU backends later
- **Text:** its own font engine (TrueType/OpenType) and text layout
- **UI:** immediate-style API, state kept by stable ID, flexbox-like layout

## Use it

zui is a Zig package. In your project:

```sh
zig fetch --save git+https://github.com/forinda/z-ui#v0.1.0
```

then import its `zui` module into your executable in `build.zig`:

```zig
const zui = b.dependency("z_ui", .{ .target = target, .optimize = optimize }).module("zui");
exe.root_module.addImport("zui", zui);
```

[Getting started](https://forinda.github.io/z-ui-website/guide/getting-started) walks through a first app. What
changed in each release: [CHANGELOG.md](CHANGELOG.md).

## Try it

Requires Zig 0.17, nothing else.

```sh
zig build hello              # a first zui app (examples/hello.zig)
zig build widgets            # every widget
zig build test               # run the tests
```

## Learn more

[Getting started](https://forinda.github.io/z-ui-website/guide/getting-started) writes a first app on zui. Docs, design
notes and how each layer works: **[forinda.github.io/z-ui-website](https://forinda.github.io/z-ui-website/)**.
Want to help? See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE). Use it in open or closed, commercial or personal
projects; keep the copyright and permission notices (the `LICENSE` text) with the code. Releases up to v0.5.0 are under MPL-2.0.

The bundled fonts in `src/ui/font/bundled/` (JetBrains Mono, Inter) are third-party works under the
[SIL Open Font License 1.1](src/ui/font/bundled/JetBrainsMono-OFL.txt), not MIT; their license texts sit beside them.
