<div align="center">

<img src="https://raw.githubusercontent.com/forinda/z-ui-website/main/public/logo.svg" alt="" width="72" height="72" />

# z-ui

**Native desktop UI, from the window down to the glyph.**

zui is a desktop UI framework written from scratch in Zig: no browser engine, no C libraries, not even libc.<br />
It speaks to the OS itself, draws its own pixels and reads its own fonts.

[**Getting started**](https://forinda.github.io/z-ui-website/guide/getting-started) &nbsp;·&nbsp;
[Examples](https://forinda.github.io/z-ui-website/guide/examples) &nbsp;·&nbsp;
[How it works](https://forinda.github.io/z-ui-website/how-it-works) &nbsp;·&nbsp;
[Features](https://forinda.github.io/z-ui-website/design/features) &nbsp;·&nbsp;
[API reference](https://forinda.github.io/z-ui/)

[![CI](https://github.com/forinda/z-ui/actions/workflows/ci.yml/badge.svg)](https://github.com/forinda/z-ui/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/forinda/z-ui?label=zui&color=fda51d&style=flat-square)](https://github.com/forinda/z-ui/releases/latest)
![Zig 0.17](https://img.shields.io/badge/zig-0.17-fda51d?style=flat-square)
[![MIT](https://img.shields.io/badge/license-MIT-181d24?style=flat-square)](LICENSE)

<a href="https://forinda.github.io/z-ui-website/guide/examples"><img src="https://raw.githubusercontent.com/forinda/z-ui-website/main/public/examples/widgets.png" alt="zui's widgets example: a sidebar file tree, tabs, a sortable table, controls, a color picker and a code view with a gutter" width="100%" /></a>

</div>

> **Pre-alpha.** Nothing is stable yet. zui runs on Linux (Wayland) today: v0.1.0 makes it usable there, v1.0 ships
> apps on Linux, Windows and macOS. [Where it stands](https://forinda.github.io/z-ui-website/design/features).

## What it is

Apps like VS Code are great but heavy: a browser runs underneath. zui is the base for fast, compact desktop apps, with
everything from the window to the glyph in one codebase you can read.
[**swala**](https://github.com/forinda/swala), a code editor built on it in its own repository, drives the work.

- **Platform:** the Wayland wire protocol over its own socket (no libwayland), D-Bus for the desktop's portals, AT-SPI
  for screen readers. Win32 and Cocoa to come.
- **Rendering:** a software renderer from a flat draw list, anti-aliased paths, gradients and clips, split across
  cores; damage tracked, so a frame redraws only what changed.
- **Text:** its own font engine (TrueType, OpenType, CFF, color emoji), shaping with ligatures and marks, bidirectional
  text, line breaking and grapheme clusters from the Unicode data.
- **Widgets:** buttons to tables, forms with validation, date pickers, menus, popups, a text area with folds and
  several carets. Each one a function, keyboard first, described for screen readers, in themes that pass a contrast
  audit.
- **Media:** PNG, JPEG, GIF, SVG and PDF decoders, written defensively: untrusted input returns an error, never reads
  out of bounds.

<table>
<tr>
<td width="33%"><a href="https://forinda.github.io/z-ui-website/guide/examples"><img src="https://raw.githubusercontent.com/forinda/z-ui-website/main/public/examples/form.png" alt="The form example: a sign-up form with validation errors" /></a></td>
<td width="33%"><a href="https://forinda.github.io/z-ui-website/guide/examples"><img src="https://raw.githubusercontent.com/forinda/z-ui-website/main/public/examples/signup.png" alt="The signup example: a sign-up in steps with a step indicator" /></a></td>
<td width="33%"><a href="https://forinda.github.io/z-ui-website/guide/examples"><img src="https://raw.githubusercontent.com/forinda/z-ui-website/main/public/examples/todo.png" alt="The todo example: a list of items with checkboxes" /></a></td>
</tr>
<tr>
<td align="center"><code>zig build form</code></td>
<td align="center"><code>zig build signup</code></td>
<td align="center"><code>zig build todo</code></td>
</tr>
</table>

## A first app

zui is a Zig package (Zig 0.17, nothing else). From an empty folder, a window with a line of text and a button
counting its clicks:

```sh
zig init --minimal
zig fetch --save git+https://github.com/forinda/z-ui#v0.5.0
```

`build.zig`: an executable importing zui's `zui` module.

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zui = b.dependency("z_ui", .{ .target = target, .optimize = optimize }).module("zui");

    const exe = b.addExecutable(.{
        .name = "hello",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zui", .module = zui }},
        }),
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    b.step("run", "Run the app").dependOn(&run.step);
}
```

`src/main.zig`: a widget is a function, and a frame is built from your state each time something changes; zui keeps
what widgets need between frames by stable ids (`@src()`).

```zig
const std = @import("std");
const zui = @import("zui");

/// The app's state. zui is immediate mode: `build` draws the window from
/// it every frame, and widgets say what happened to them.
const App = struct {
    clicks: u32 = 0,

    fn build(app: *App, f: *zui.Ui.Frame) !void {
        const w = zui.widgets;
        try f.add(.{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = f.width, .h = f.height }, .color = f.theme.colors.background } });

        var buf: [64]u8 = undefined;
        const text = if (app.clicks == 0) "Hello from zui." else try std.fmt.bufPrint(&buf, "Clicked {d} times.", .{app.clicks});

        // A column: the text, then the button, each as big as its content.
        const pad = f.theme.spacing.xl * f.scale;
        var l: zui.layout.Layout = .init(f.arena);
        const column = try l.node(.none, .{ .dir = .column, .padding = .all(pad), .gap = pad });
        const label = try l.node(column, .{ .content = try w.labelContent(f, text, .{}) });
        const button = try l.node(column, .{ .content = try w.buttonContent(f, "Click me") });
        l.solve(f.content);

        try w.label(f, l.rect(label), text, .{});
        if (try w.button(f, @src(), l.rect(button), "Click me", .{ .kind = .primary })) app.clicks += 1;
    }
};

pub fn main(init: std.process.Init) !void {
    var ui = zui.Ui.init(init.gpa);
    defer ui.deinit();
    // Widgets draw text in zui's bundled sans (Inter).
    var sans = try zui.Font.parse(zui.fonts.sans);
    var faces = [_]zui.text.Face{.{ .font = &sans, .id = try ui.glyphs.addFont(sans) }};
    ui.faces = &faces;

    var window = try zui.Window.openFromEnv(init.gpa, init.environ_map, "hello", null);
    defer window.close();

    var app: App = .{};
    try ui.run(init.io, &window, &app, App.build);
}
```

```sh
zig build run
```

[Getting started](https://forinda.github.io/z-ui-website/guide/getting-started) walks through it line by line;
[`examples/hello.zig`](examples/hello.zig) is the same app with its test. What changed in each release:
[CHANGELOG.md](CHANGELOG.md).

## Try it

Zig 0.17, nothing else: no system libraries.

```sh
git clone https://github.com/forinda/z-ui.git && cd z-ui
zig build hello      # a first zui app (examples/hello.zig)
zig build widgets    # every widget
zig build test       # all tests
```

## Contributing

Fixes are welcome at any size. [CONTRIBUTING.md](CONTRIBUTING.md) covers setting up, the workflow (tests first, one
story per pull request) and testing on Windows; [AGENTS.md](AGENTS.md) maps every file. Docs live on the
[website](https://forinda.github.io/z-ui-website/) ([repository](https://github.com/forinda/z-ui-website)), and a change in behaviour comes with a pull
request there.

## License

[MIT](LICENSE): use it in open or closed, commercial or personal projects; keep the copyright and permission notices
(the `LICENSE` text) with the code. Releases up to v0.5.0 are under MPL-2.0.

The bundled fonts in `src/ui/font/bundled/` (JetBrains Mono, Inter) are third-party works under the
[SIL Open Font License 1.1](src/ui/font/bundled/JetBrainsMono-OFL.txt), not MIT; their license texts sit beside them.
