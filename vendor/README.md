# vendor

Third-party code that swala builds from source. zui uses none of it: nothing under `src/ui/` links it, and zui stays
free of libc. Each directory keeps its upstream license; none of it is under MPL-2.0. Adding anything here is a
decision made in an issue first ([#251](https://github.com/forinda/z-ui/issues/251) for tree-sitter).

| Directory | What | Upstream | Version | License |
|---|---|---|---|---|
| `tree-sitter/` | the parsing runtime: `lib/src` (built as the amalgamation `lib.c`, wasm off) and `lib/include` | [tree-sitter/tree-sitter](https://github.com/tree-sitter/tree-sitter) | v0.27.2 (`3fb7be4`) | MIT |
| `tree-sitter-json/` | JSON grammar: the generated `src/parser.c` and its headers, `queries/` | [tree-sitter/tree-sitter-json](https://github.com/tree-sitter/tree-sitter-json) | `254c42a` on master: v0.24.8 and the fix for exponents with a `+` (`1e+2`), not yet in a release | MIT |
| `tree-sitter-zig/` | Zig grammar: `src/parser.c` and its headers, `queries/highlights.scm` and `injections.scm` | [tree-sitter-grammars/tree-sitter-zig](https://github.com/tree-sitter-grammars/tree-sitter-zig) | `6479aa1` on master: v1.1.2 and ABI 15, queries synced with nvim-treesitter, corpus for Zig 0.15 | MIT |
| `tree-sitter-markdown/` | Markdown, two grammars: `tree-sitter-markdown` (blocks) and `tree-sitter-markdown-inline` (inline text), each `src/parser.c`, `src/scanner.c`, headers and `queries/` | [tree-sitter-grammars/tree-sitter-markdown](https://github.com/tree-sitter-grammars/tree-sitter-markdown) | v0.5.4 (`41ff24a`) | MIT |

Building it links libc into swala: on Linux swala uses the system's glibc, dynamically, where it was a static binary
before, and its release builds allocate with malloc.

Changes from upstream: `tree-sitter/lib/src/wasm-stdlib/` and the `.def` files (Windows DLL exports) are left out;
swala builds neither wasm support nor a shared library. Of the grammars, only the generated sources, their headers,
the queries swala uses and the license are copied. Nothing else is changed.

The Zig and Markdown queries come from nvim-treesitter: where several patterns capture one node, the last written
wins, and they use `#lua-match?` (Lua patterns, translated to swala's regex). swala reads them that way
(`later_wins` in `src/editor/syntax/languages.zig`).

To update: copy the same paths from the new tag, update the table, and run `zig build test`. A grammar's
`LANGUAGE_VERSION` (in its `parser.c`) must lie between the runtime's `TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION`
and `TREE_SITTER_LANGUAGE_VERSION` (`tree-sitter/lib/include/tree_sitter/api.h`).
