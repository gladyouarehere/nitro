# Vendored C dependencies

Pinned by hash per GOAL.md risk #10 ("all C deps pinned by hash").

## Vulkan-Headers

- Source URL: https://github.com/KhronosGroup/Vulkan-Headers
- Tag: `v1.4.357` (matches the installed system loader, libvulkan.so 1.4.357)
- Tarball: https://github.com/KhronosGroup/Vulkan-Headers/archive/refs/tags/v1.4.357.tar.gz
- Tarball sha256: `7dc0dbcf1d49dd3d7da3761c251c6097dfbaac475321a4a8a99269d3d5abecdc`
- Extracted: 2026-09-03
- What is vendored: only the `include/` subtree (header-only), extracted into
  `vendor/Vulkan-Headers/include/`. The tarball itself is not kept in the repo.
- Why vendored: the `vulkan-headers` package is not installed system-wide on this
  machine, while the loader (`/usr/lib/libvulkan.so`) is. Vendoring the
  header-only include tree keeps the build self-contained and pinned; the
  loader stays a system dependency (linked via `linkSystemLibrary("vulkan")`).

## stb_truetype

- Source URL: https://github.com/nothings/stb (file `stb_truetype.h`)
- Commit: `6e9f34d5429cf16790ec43c9bac3f1ee4ad1f760` (2024-07-15, last commit
  touching stb_truetype.h on master at fetch time)
- Fetched from: https://raw.githubusercontent.com/nothings/stb/master/stb_truetype.h
  (byte-identical to the raw file at the pinned commit — verified by sha256)
- File sha256: `ecd30b05e0dd4fea3a13c26810dd9e1992dc379049482c393d5a19e6b5090aab`
- Fetched: 2026-09-04
- What is vendored: the single header at `vendor/stb/stb_truetype.h`. The
  implementation is compiled once via `src/text/stb_impl.c`; Zig consumers
  `@cImport` the header WITHOUT `STB_TRUETYPE_IMPLEMENTATION`.
- Why vendored: no system stb package exists (see DEPENDENCIES.md); pinned by
  hash per GOAL.md risk #10.

## tree-sitter (runtime)

- Source URL: https://github.com/tree-sitter/tree-sitter
- Tag: `v0.26.13` (latest stable of the 0.26 line, matching the system
  package's 0.26.x series recorded in DEPENDENCIES.md; the system package is
  incidental and not consumed)
- Tarball: https://github.com/tree-sitter/tree-sitter/archive/refs/tags/v0.26.13.tar.gz
- Tarball sha256: `ece24c3c5e2a76384075e830c7139b59fce8fb01e4ef8436fab08bbe10444c89`
- Extracted: 2026-09-05
- What is vendored: the C runtime only — `lib/include/tree_sitter/api.h` and
  the whole `lib/src/` tree (lib.c is the upstream amalgamation TU; it
  `#include`s every other .c file, and `wasm_store.c` compiles to nothing
  without `TREE_SITTER_FEATURE_WASM`). Extracted into
  `vendor/tree-sitter/lib/`. The CLI, bindings and tests are NOT vendored.
- Built by: build.zig coreModule — one C TU (`lib/src/lib.c`, `-std=gnu11`)
  plus the include paths above. Zig consumers `@cImport` api.h and declare
  `extern tree_sitter_c()` themselves (the grammar's parser.c exports it).
- Key file sha256: `4e28f87edb86e5134d36ff7ba7e09a964ba9966a4b620c2735e3572b53c157d3`
  (lib/src/lib.c), `379611afd1492ece6a1c4c503ffc9c2a9827152444583205c6f35040dd418bfe`
  (lib/include/tree_sitter/api.h)
- Why vendored: decision #7 (tree-sitter via C interop), pinned by hash per
  GOAL.md risk #10; the system package ships no `/usr/include/tree_sitter/api.h`.
## tree-sitter-c (grammar)

- Source URL: https://github.com/tree-sitter/tree-sitter-c
- Tag: `v0.24.2` (latest release at fetch time)
- Tarball: https://github.com/tree-sitter/tree-sitter-c/archive/refs/tags/v0.24.2.tar.gz
- Tarball sha256: `2eeb4db31f8fa0865e45488503d13403923bcb485a1bdb637abff8c42dd97364`
- Extracted: 2026-09-05
- What is vendored: `src/parser.c` (the generated LR tables; it defines and
  exports `tree_sitter_c()`), `src/tree_sitter/parser.h` (its include) and
  the grammar's `LICENSE`. The grammar has no external scanner.
  `node-types.json`, `grammar.json` and `queries/` are NOT vendored — the
  highlights query is a minimal predicate-free adaptation of upstream
  `queries/highlights.scm` embedded in `src/editor/highlight.zig` (upstream's
  uses a `#match?` regex predicate this query engine does not evaluate).
- Built by: build.zig coreModule — one C TU (`-std=gnu11`, matching the
  upstream default of a GNU-mode C compiler; strict `-std=c11` hides glibc's
  `le16toh`/`fdopen` declarations).
- Key file sha256: `f2883ff9b21f4a5bd5553c1b10366c418947d17a7bc6bf256124a7542f079dd2`
  (src/parser.c), `180b893c8734778fd32f372dfbc27bd6ad1cd2221f26150b31256ff6716320d2`
  (src/tree_sitter/parser.h)
- Why vendored: decision #7; C grammar only, per the Phase 3 scope (no Zig
  grammar port).
