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
