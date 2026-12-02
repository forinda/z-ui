# 06 — Accessibility, shipping, docs, WebAssembly

## Accessibility
Custom-drawn UIs are invisible to screen readers unless they export a tree.
- **AccessKit**: Rust core with official C bindings (`accesskit-c`, cbindgen
  header, prebuilt releases). Adapters: UI Automation (Windows), AT-SPI
  (Linux), NSAccessibility (macOS). DVUI already integrates it from Zig.
- Design implication: every widget should carry role/label/state so a11y
  tree can be built from the same per-frame tree. Cheap to plan now,
  expensive to retrofit.
- Cost: pulls a prebuilt Rust static lib. Make it an optional build flag.
- https://github.com/AccessKit/accesskit-c

## Cross-compilation and shipping
Zig cross-compiles C deps (SDL3, FreeType, HarfBuzz, tree-sitter) out of
the box: `zig build -Dtarget=x86_64-windows`, `aarch64-macos`, etc.
Caveat: macOS targets need Apple SDK frameworks (Metal, AppKit) — build on
macOS CI runners or supply an SDK.

| OS | Artifact | Notes |
|----|----------|-------|
| Linux | tarball, AppImage, Flatpak later | Static-ish link, X11 + Wayland via SDL3 |
| Windows | .zip, then MSIX/installer | `/SUBSYSTEM:windows`, embed manifest for DPI awareness |
| macOS | .app bundle → .dmg | Info.plist, codesign + notarize for distribution |

CI: GitHub Actions matrix (ubuntu, windows, macos) running `zig build test`
and packaging steps.

## Documentation
Zig autodoc from doc comments (`///`, `//!`):

```zig
const docs = b.addInstallDirectory(.{
    .source_dir = lib.getEmittedDocs(),
    .install_dir = .prefix,
    .install_subdir = "docs",
});
b.step("docs", "Generate API docs").dependOn(&docs.step);
```

Produces a static site in `zig-out/docs` — host on GitHub Pages. Add
hand-written guides (getting started, widget catalogue) in `docs/` as
markdown. Example programs double as docs.
- https://zig.guide/build-system/generating-documentation/

## WebAssembly
- SDL3 supports Emscripten; Zig targets `wasm32-emscripten` /
  `wasm32-freestanding`.
- Simplest path: keep the draw list as the seam, then write a tiny JS host
  that renders the draw list with WebGL2 (or Canvas2D) and forwards events.
  Avoids Emscripten entirely for a `wasm32-freestanding` build.
- Requires: no hard dependency on threads, filesystem behind an interface.
- Defer until desktop MVP works.
