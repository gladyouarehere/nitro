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

## SDL3

- Source URL: https://github.com/libsdl-org/SDL
- Tag: `release-3.2.16`
- Tarball: https://github.com/libsdl-org/SDL/archive/refs/tags/release-3.2.16.tar.gz
- Tarball sha256: `a1af401fb49b824ba721683862439e014498f79753602827e174f3613357aff0`
- Fetched: 2026-09-09
- What is vendored: `include/`, `src/`, `wayland-protocols/` (the protocol XMLs
  SDL ships), plus two committed GENERATIONS:
  1. `build_config/SDL_build_config.h` — produced once by cmake configure
     (Wayland video only, X11/OpenGL/EGL/audio/joystick/haptic/HIDAPI/camera/
     dialog/power/sensor off, libdecor off, `SDL_WAYLAND_SHARED=ON` so
     libwayland-client/libxkbcommon are dlopened at runtime, `SDL_STATIC=ON`).
  2. `wayland-generated/` — client headers + `private-code` for all 22
     bundled protocol XMLs via `wayland-scanner client-header|private-code`
     (names match SDL's includes: `wayland.xml` → `wayland-client-protocol.h`).
- Built by: `build.zig` compiles the cmake-selected 253-file list
  (`build_sdl3_sources.zig`, generated from `compile_commands.json` of the same
  configure) directly into nitro with `-DUSING_GENERATED_CONFIG_H`. The editor
  no longer links `libSDL3.so` and `sdl3`/`pkgconf` are not build requirements.
- Regeneration: unpack the pinned tarball, run the cmake configure above with
  `-DCMAKE_EXPORT_COMPILE_COMMANDS=ON`, copy the generated
  `SDL_build_config.h`, regenerate the protocol translations from the
  in-tree XMLs, and regenerate `build_sdl3_sources.zig` from
  `compile_commands.json`.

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

## tree-sitter-scheme (grammar)

- Source URL: https://github.com/6cdh/tree-sitter-scheme
- Commit: `c6cb7c7d7a04b3f5d999c28e2e9c0c31b2d50ece` (main at fetch time,
  upstream package version `0.24.7-1`)
- Tarball: https://github.com/6cdh/tree-sitter-scheme/archive/c6cb7c7d7a04b3f5d999c28e2e9c0c31b2d50ece.tar.gz
- Tarball sha256: `0452ecf7daf2913fcf810959004f560e194eb057314d448c0c0aab9d6d1534de`
- Extracted: 2026-09-09
- What is vendored: generated `parser.c`, `tree_sitter/parser.h`, and
  `LICENSE`. The grammar has no external scanner. Nitro's query lives at
  `src/extensions/scheme/highlights.scm`.
- Built by: `build.zig` coreModule as one `-std=gnu11` C translation unit.
- Key file sha256: `5d4c1786eb70c3be05f395e5a26edbb7cca12e7547f7a1d8cdb94e092ee74d0d`
  (`parser.c`), `a1f6ef161fbaf48a0e10fca90ef5290a062462b307b3898aa562993853b9f80a`
  (`tree_sitter/parser.h`).
- Why vendored: Scheme files need deterministic syntax parsing without a
  host grammar package; this is the same generated-C boundary used by the C
  grammar.

## tree-sitter-clojure (grammar)

- Source URL: https://github.com/sogaiu/tree-sitter-clojure
- Commit: `e43eff80d17cf34852dcd92ca5e6986d23a7040f` (master at fetch time)
- Tarball: https://github.com/sogaiu/tree-sitter-clojure/archive/e43eff80d17cf34852dcd92ca5e6986d23a7040f.tar.gz
- Tarball sha256: `a1c9e4d0fff1994c7f6e7a543f3c3311c0f8dc5633e41fc2ec80c9c9171e5f20`
- Extracted: 2026-09-09
- What is vendored: generated `parser.c`, `src/tree_sitter/parser.h`, and
  `COPYING.txt`. Nitro's predicate-free query lives at
  `src/extensions/clojure/highlights.scm`.
- Built by: `src/editor/clojure_parser.c` includes this grammar's matching
  parser header before the generated parser. This is required because the
  generated Clojure parser uses newer variadic action macros than the
  tree-sitter-scheme header.
- Key file sha256: `a13eafdaf733f597c4cd2ba038834a37b06c4616ec907869504657829d8e3378`
  (`parser.c`), `8e819abdeba5864bf1aaf6e7b97522241c903d94a18395c6a75ed02984270ee8`
  (`src/tree_sitter/parser.h`), `a2010f343487d3f7618affe54f789f5487602331c0a8d03f49e9a7c547cf0499`
  (`COPYING.txt`).
- Why vendored: Clojure, ClojureScript, and Babashka files need deterministic
  syntax parsing without a host grammar package.
## tree-sitter-python (grammar)

- Source URL: https://github.com/tree-sitter/tree-sitter-python
- Tag: `v0.25.0`
- Tarball: https://github.com/tree-sitter/tree-sitter-python/archive/refs/tags/v0.25.0.tar.gz
- Tarball sha256: `4609a3665a620e117acf795ff01b9e965880f81745f287a16336f4ca86cf270c`
- Extracted: 2026-09-10
- What is vendored: generated `src/parser.c`, `src/scanner.c`, the matching
  `src/tree_sitter/{parser,alloc,array}.h`, and `LICENSE`.
- Built by: `build.zig` compiles the parser and scanner as GNU-mode C sources.
  `src/editor/highlight.zig` declares `tree_sitter_python()` and uses the
  predicate-free `src/extensions/python/highlights.scm` query.
- Key file sha256: `a895f10b3cf7b2608f3283b43cd5cfed70971c7ee4a0136abbaaccbc4a7a25e0`
  (src/parser.c), `6db82134ac2d4c90a1a1475487a625cface02662ebda9b7478cad9c7147e9afe`
  (src/scanner.c), `180b893c8734778fd32f372dfbc27bd6ad1cd2221f26150b31256ff6716320d2`
  (src/tree_sitter/parser.h).
- Why vendored: Python syntax highlighting must work without requiring the
  optional Arch `tree-sitter-python` package.



- Source URL: https://www.lua.org/ftp/lua-5.4.9.tar.gz
- Release: `5.4.9`
- Tarball SHA-256: `2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6`
- What is vendored: `src/` headers and C implementation under
  `vendor/lua54/src/`; the command-line interpreter and compiler front ends
  are intentionally excluded.
- Built by: `build.zig` compiles the Lua runtime sources with `LUA_USE_LINUX`
  and links them directly into nitro. The editor no longer links `liblua5.4.so`.
