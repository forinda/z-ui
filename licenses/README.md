# licenses

Notices for third-party data zui compiles into every app, which an app ships along with its binary:

| File | For |
|---|---|
| `unicode.txt` | Unicode License v3 (https://www.unicode.org/license.txt): the tables generated from the Unicode Character Database (grapheme clusters, bidi, line breaks, case, general categories; `src/ui/text/*_tables.zig`) |
| `x11-keysyms.txt` | the notices of X11's `keysymdef.h`, which the keysym table is generated from (`src/ui/platform/keysym_table.zig`) |

The fonts' licenses stay beside the fonts (`src/ui/font/bundled/*.txt`). `build.zig` gathers the `.txt` files here
and there into one folder, the named path `licenses`, for an app's `build.zig` to install:

```zig
b.installDirectory(.{
    .source_dir = zui_dep.namedLazyPath("licenses"),
    .install_dir = .prefix,
    .install_subdir = "share/licenses/<app>",
});
```

A generator that adds a new kind of data adds its notice here.
