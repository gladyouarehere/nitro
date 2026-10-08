# Vendored C dependencies

Pinned by hash per GOAL.md risk #10 ("all C deps pinned by hash").

## JetBrains Mono Nerd Font

- Source: https://github.com/ryanoasis/nerd-fonts
- Release: `v3.4.0`, JetBrains Mono `2.304`.
- Archive: https://github.com/ryanoasis/nerd-fonts/releases/download/v3.4.0/JetBrainsMono.tar.xz
- Archive sha256: `ef552a3e638f25125c6ad4c51176a6adcdce295ab1d2ffacf0db060caf8c1582`.
- TTF sha256: `0ec29a68b539ece7078fc714cebff0c0accb2f4948f8f7963d9f5e86633b12d9`.
- Fetched: 2026-10-08. `vendor/fonts/jetbrains-mono-nerd/` retains the original
  `JetBrainsMonoNerdFont-Regular.ttf`, `OFL.txt` and release `README.md`.
- License: SIL Open Font License 1.1, as distributed by upstream. The file is
  unmodified. `font.zig` embeds it behind the `bundled_font` build-module seam;
  `src/text/default_font.zig` supplies every native surface, graph and CLI stream.
  This avoids system-font dependencies and source-directory paths at runtime.
  Builds and the native installer place `JetBrainsMonoNerdFont-OFL.txt` beside
  the executable; retain that notice when distributing the binaries.

## tree-sitter-cpp

- Source: https://github.com/tree-sitter/tree-sitter-cpp
- Tag: `v0.23.4`.
- Archive: https://github.com/tree-sitter/tree-sitter-cpp/releases/download/v0.23.4/tree-sitter-cpp.tar.xz
- Archive sha256: `4333032439bef29e71c4d7a8d3acb0c4a498dc9d767980419859ed6fbeeeef29`.
- Parser sha256: `2a35a43b4af6c9f7b69624ac00c2c50808912591450dc79c05dea03ac1bae814`.
- Scanner sha256: `cf60387d290271f4d2fb558d0569b2b9ef879cb72206a9df5cc73b0b1a4b20ff`.
- Fetched: 2026-10-08. Vendored `src/parser.c`, `src/scanner.c`, their three
  `src/tree_sitter/` headers, `queries/highlights.scm` and upstream MIT `LICENSE`.
- Built statically on Linux and Windows by `build.zig`. Nitro composes its
  existing C captures with `src/extensions/c/cpp-highlights.scm`, adapted from
  upstream to the compact palette; C++ syntax does not depend on distro grammars.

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

## stb_image
- Source URL: https://github.com/nothings/stb (file `stb_image.h`)
- Commit: `013ac3beddff3dbffafd5177e7972067cd2b5083`
- Fetched from: https://raw.githubusercontent.com/nothings/stb/013ac3beddff3dbffafd5177e7972067cd2b5083/stb_image.h
- File sha256: `594c2fe35d49488b4382dbfaec8f98366defca819d916ac95becf3e75f4200b3`
- Fetched: 2026-10-07
- What is vendored: `vendor/stb/stb_image.h`; its upstream dual MIT/public-domain
  license is included in the header.
- Built by: `src/editor/notebook_png.c`, with PNG-only, memory-only decoding.
  Notebook workers bound encoded bytes, image dimensions, pixel count, and
  intermediate allocation size before publishing cached RGBA to native rendering.


## SDL3

- Source URL: https://github.com/libsdl-org/SDL
- Tag: `release-3.2.16`
- Tarball: https://github.com/libsdl-org/SDL/archive/refs/tags/release-3.2.16.tar.gz
- Tarball sha256: `a1af401fb49b824ba721683862439e014498f79753602827e174f3613357aff0`
- Fetched: 2026-09-09
- What is vendored: `include/`, `src/`, `wayland-protocols/` (the protocol XMLs
  SDL ships), plus two committed GENERATIONS:
  1. `build_config/SDL_build_config.h` — produced once by cmake configure and
     extended 2026-09-11 with the matching Linux X11 feature definitions
     (Wayland + X11 video, OpenGL/EGL/audio/joystick/haptic/HIDAPI/camera/
     dialog/power/sensor off, libdecor off; both display stacks are dlopened,
     `SDL_STATIC=ON`).
  2. `wayland-generated/` — client headers + `private-code` for all 22
     bundled protocol XMLs via `wayland-scanner client-header|private-code`
     (names match SDL's includes: `wayland.xml` → `wayland-client-protocol.h`).
- Built by: `build.zig` compiles the cmake-selected 253-file list plus all 22
  X11 backend translations (275 files total in `build_sdl3_sources.zig`)
  directly into nitro with `-DUSING_GENERATED_CONFIG_H`. The editor does not
  link `libSDL3.so`; `sdl3`/`pkgconf` are not build requirements, while X11
  extension headers are.
- Regeneration: unpack the pinned tarball, run the cmake configure above with
  `-DCMAKE_EXPORT_COMPILE_COMMANDS=ON`, copy the generated
  `SDL_build_config.h`, regenerate the protocol translations from the in-tree
  XMLs, regenerate the base `build_sdl3_sources.zig` from
  `compile_commands.json`, then retain the 22 `src/video/x11/*.c` entries and
  dynamic-X11 feature definitions documented above.

## SDL3 Windows devel/runtime

- Source URL: https://github.com/libsdl-org/SDL/releases
- Release: `release-3.4.14`
- Archive: https://github.com/libsdl-org/SDL/releases/download/release-3.4.14/SDL3-devel-3.4.14-VC.zip
- Archive sha256: `2fe279e70d426e9c644b625acb3083eb3cfb263a92f2c5718aff18d24a8b6e96`
- Extracted: 2026-09-12
- What is vendored: the 86 public `include/SDL3/*.h` headers, x64
  `lib/x64/SDL3.lib` import library, `bin/SDL3.dll`, and upstream
  `LICENSE.txt`, isolated under `vendor/SDL3-windows-3.4.14/`. x86 binaries,
  CMake metadata, examples, and PDBs are excluded.
- Key binary sha256: `SDL3.dll`
  `9fa7bcb4c3667bfe4cf5e5b740a1da708151af0d499c2d0afee50c9874ba181c`;
  `SDL3.lib`
  `237e514cf888a996fe088338dffaa25a9f6bdc1a0952e898fa4df00a0967d182`.
- Built by: Windows `coreModule` compiles against these headers/import library;
  the install step copies the DLL beside `nitro.exe`. Linux deliberately keeps
  its independently pinned 3.2.16 source build so header/runtime versions never
  mix across platforms.
- Why vendored: this official zlib-licensed redistributable is the only
  non-system Windows runtime DLL Nitro needs; pinning it makes a clean checkout
  buildable without an SDL installation.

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
## Lua 5.4.9

- Source URL: https://www.lua.org/ftp/lua-5.4.9.tar.gz
- Release: `5.4.9`
- Tarball SHA-256: `2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6`
- What is vendored: `src/` headers and C implementation under
  `vendor/lua54/src/`; the command-line interpreter and compiler front ends
  are intentionally excluded.
- Built by: `build.zig` compiles the Lua runtime sources directly into Nitro,
  defining `LUA_USE_LINUX` only on Linux. The editor never links a host Lua DLL.

## MD4C — native Markdown document preview

- Source: https://github.com/mity/md4c/tree/release-0.5.2 (MIT).
- Version: `release-0.5.2`, fetched 2026-09-17 from the tag's raw `src/` files.
- Vendored: `md4c.[ch]`, `entity.[ch]`, and `LICENSE.md` in `vendor/md4c/`.
  Both operating systems compile the parser and entity decoder into Nitro;
  parsing and native layout run on the document worker.
- SHA-256:
  - `md4c.c`: `52e39843b96b64d0281bf795128bcc88c9c4dc52d7436737e9f4306648dc4590`
  - `md4c.h`: `4efd19bf7ec270691d5b4189f496886e421768a814b5e817eb945aa85e859f18`
  - `entity.c`: `69d9362cd3b61261c3ed9d9f226ae1c66a3209f9db03805b1d114841ee3a6c1f`
  - `entity.h`: `7d021cb683c0e7643df6ce0db51d75f8cbc313be9ec754cb4dc18c40ebaa400b`
  - `LICENSE.md`: `d30937367d5413e7eaa218b1640b8946ff76fd34d97152f6979fd96169d5d0fc`
