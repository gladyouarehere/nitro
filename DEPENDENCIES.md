# DEPENDENCIES — Phase 0 (measured on this machine, CachyOS x86_64)

> Windows hosts (2026-09-12 port): the dependency recipe there is different —
> pinned zig 0.16.0 Windows tarball (`zig-x86_64-windows-0.16.0.zip`, sha256
> `68659eb5f1e4eb1437a722f1dd889c5a322c9954607f5edcf337bc3684a75a7e`),
> Windows SDK for the d3d12/dxgi import libs, vendored SDL3 + Lua 5.4.9 (see
> vendor/VENDOR.md), no Vulkan loader. Commands: AGENTS.md §Commands.

## Zig toolchain

Installed and on PATH: **zig 0.16.0** (`zig version`). Not from the Arch `zig`
package (`pacman -Q zig` → not found), so it is either an upstream tarball or an
AUR/toolchain-manager install. Pin strategy: record the exact version `0.16.0`
in the GOAL.md Phase 0 checklist once verified. Portable fallback, now pinned
(risk #10): `https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz`,
SHA-256 `70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00`
(downloaded, hashed and extracted 2026-09-04; extracts to
`zig-x86_64-linux-0.16.0/`, reports `0.16.0`). `install_arch_packages.sh
--with-zig` installs exactly that tarball and refuses to proceed on a hash
mismatch. Installed here at `~/langs/zig-x86_64-linux-0.16.0/zig`.

**Measured linker caveat (zig 0.16.0 + GCC 16 host):** linking any C library
(`-lc -lSDL3 -lvulkan`, even hello-world) fails: Zig's self-hosted ELF linker
dies on GCC 16's `crt1.o` `.sframe` section (`unhandled relocation type
R_X86_64_PC64`), and `-flld` (zig's lld path) segfaults `build-exe` (exit 139);
`zig cc -fuse-ld=gold/bfd` hits the same sframe error. **Working workaround,
verified:** cross-target against zig's bundled glibc stubs —
`zig build-exe hello.zig -lc -lSDL3 -lvulkan -target x86_64-linux-gnu.6.1 -L/usr/lib -isystem /usr/include`
builds, links real `libSDL3.so.0` (DT_NEEDED verified via `readelf -d`), and
runs (`SDL_GetNumVideoDrivers()` → 6). Phase 1 build.zig should use this
target/linker recipe; revisit when zig or GCC updates fix the sframe relocation.

## SDL3

Present as a system package: `pacman -Q sdl3` → **sdl3 3.4.14-1.1**;
`pkg-config --modversion sdl3` → **3.4.14** (note: the .pc name is lowercase
`sdl3`; `SDL3` is not registered). Headers at `/usr/include/SDL3/SDL.h`,
loader entries `libSDL3.so.0` / `libSDL3.so` present in `ldconfig -p`.
Install command (if missing): `sudo pacman -S sdl3`.
Consumption in build.zig: **pkg-config system link** — query `sdl3` for
cflags/link args (`pkg-config --libs sdl3` → `-lSDL3`). Recommendation:
system package. It is version-pinned by the repo on Arch, boring, and matches
decision #2; vendored-by-hash is deferred until a reproducibility need exists.

## Vulkan

Loader present. `pkg-config --modversion vulkan` →
**1.4.357** (that is the ICD loader package `vulkan-icd-loader 1.4.357.0-1.1`);
`ldconfig -p` shows `libvulkan.so.1` and `libvulkan.so` (x86_64 and lib32).
Headers are resolved via the **vendored pinned tree**:
`vendor/Vulkan-Headers/include/` (KhronosGroup/Vulkan-Headers tag v1.4.357,
tarball SHA-256 `7dc0dbcf1d49dd3d7da3761c251c6097dfbaac475321a4a8a99269d3d5abecdc`,
extracted 2026-09-03, documented in `vendor/VENDOR.md`). The system
`vulkan-headers` package is absent (see transcript) but **optional** —
`sudo pacman -S vulkan-headers` remains listed as an alternative in the
resolution section, not required.
Loader strategy: link the system Khronos loader `libvulkan.so` via
pkg-config (`pkg-config --libs vulkan` → `-lvulkan`), raw Vulkan 1.3, no
intermediary layers required. Minimum driver matrix (GOAL.md risk #5):
RADV (Mesa) and NVIDIA proprietary — both expose the loader through
`vulkan-icd-loader`; verify at runtime with `vulkaninfo` when an ICD is
exercised. The hand-rolled VMA-style allocator is OUR code, not a dependency.
Validation layers: `vulkan-validation-layers` **1.4.357.0-1.1 is now installed**
(2026-09-04, superseding the "absent" note in earlier entries) — the layer JSON
is at `/usr/share/vulkan/explicit_layer.d/VkLayer_khronos_validation.json` and
the debug renderer picks it up automatically. `vulkan-tools` 1.4.357.0-1.1
provides `vulkaninfo`.

## tree-sitter

Present as a system package: `pacman -Q tree-sitter` → **tree-sitter
0.26.9-1.1**; `pkg-config --modversion tree-sitter` → **0.26.9**. Note: no
`/usr/include/tree-sitter/api.h` on this machine's include path — the runtime
library is installed but the parser-consumable headers come with the vendored
source anyway. Strategy (decision #7): **vendored C source pinned by hash in
`vendor/`**, built through the C interop path; no zig package manager
dependency. The system package is incidental and not consumed.

## stb_truetype

VENDORED (2026-09-04): `vendor/stb/stb_truetype.h`, fetched from nothings/stb
master at the last commit touching the file; sha256 recorded in
`vendor/VENDOR.md`. Consumed via `src/text/stb_impl.c`
(`#define STB_TRUETYPE_IMPLEMENTATION` + cImport of declarations) with the
`-Ivendor/stb` include path from build.zig. No rect-pack dependency.

## Fonts — required at runtime

`src/editor/run.zig` hard-codes the default `font_path`
`/usr/share/fonts/TTF/DejaVuSans.ttf`, and the `src/text/outline.zig` +
`src/text/shape.zig` fixtures read the same path (they `error.SkipZigTest`
when it is missing, so a font-less machine silently loses glyph coverage from
the suite instead of failing). On Arch that file belongs to **`ttf-dejavu`**
(`pacman -Qoq` → `ttf-dejavu 2.37+18+g9b5d1b2f-8`). This is a hard dependency
for the windowed editor: without it the font load fails at startup. It was
missing from this document until 2026-09-04.

## Pin policy

Everything is pinned by hash per GOAL.md risk #10. In Phase 0, system
packages are acceptable with recorded versions (this document is that
record: sdl3 3.4.14, vulkan-icd-loader 1.4.357, tree-sitter 0.26.9, zig
0.16.0); a rebuild of this machine or a contributor on a different distro
re-resolves through the pinned-tarball fallbacks described per section. The
`vendor/` directory already hosts the Vulkan-Headers tree (pinned: tag
v1.4.357, SHA-256 recorded in `vendor/VENDOR.md`); tree-sitter and
stb_truetype join it in Phase 1, landing with SHA-256 pins and no
package-manager coupling.

## Resolution commands

`./install_arch_packages.sh` is the executable form of this document — it
installs the measured package set, auto-detects the GPU's Vulkan ICD from
display-class PCI vendor IDs in sysfs, and verifies every prerequisite.
`--check` reports without installing.

```sh
./install_arch_packages.sh              # core + dev packages + GPU ICD
./install_arch_packages.sh --check      # report only
./install_arch_packages.sh --with-zig   # + pinned, sha256-verified zig 0.16.0
./install_arch_packages.sh --with-ime   # + fcitx5 (risk #9 IME verification)
```

Package set and the reason each one is needed:

| Package | Why |
|---|---|
| `sdl3` | `build.zig` `linkSystemLibrary("SDL3")`, headers `/usr/include/SDL3` |
| `vulkan-icd-loader` | `linkSystemLibrary("vulkan")` → `libvulkan.so` |
| `pkgconf` | zig's `linkSystemLibrary` resolves through pkg-config |
| `ttf-dejavu` | default `font_path` (see Fonts section) |
| `nvidia-utils` / `vulkan-radeon` / `vulkan-intel` | the Vulkan ICD; without one, no device is found. `vulkan-swrast` is the software fallback |
| `glslang` | graphics/compute shader regen → pinned `.spv` blobs (AGENTS.md) |
| `vulkan-validation-layers` | debug renderer enables the layer automatically |
| `vulkan-tools` | `vulkaninfo`, driver-matrix checks (risk #5) |

Deliberately NOT packages: `vulkan-headers` and stb_truetype are vendored and
hash-pinned in `vendor/`; tree-sitter is consumed as vendored source in Phase 3;
no C toolchain is required because zig compiles `src/text/stb_impl.c` itself and
links against its own bundled glibc (see the linker note below).

NVIDIA caveat: `nvidia-utils` ships the Vulkan ICD but **not** the kernel
module; the matching module package (`nvidia-open-dkms`, `nvidia-dkms`, …) is
kernel/distro dependent. The script warns when the module is not loaded.

## Known issue: C linking on this host (Phase 1 gate)

Native `linkLibC` fails on this host: Zig 0.16.0's self-hosted ELF linker dies on GCC 16's
`crt1.o` `.sframe` section (`R_X86_64_PC64` unhandled); `-flld` segfaults (transcript below).
VERIFIED workaround: cross-target `-target x86_64-linux-gnu.6.1` so Zig substitutes its own glibc
stubs (the warning "providing instead 2.43.0" is expected) — a test binary linking real
`libSDL3.so.0` + `libvulkan` built exit 0 and ran successfully (transcript).
RESOLVED (2026-09-04): build.zig pins the default target to glibc 2.43
(`std.Target.Query.glibc_version`) so Zig substitutes its bundled glibc for
host crt files; `-Dtarget` override still wins. The editor links SDL3 +
Vulkan + stb and runs (see PROGRESS.md 2026-09-04 platform entry).

## Verification transcript

```
$ zig version
0.16.0

$ pkg-config --modversion sdl3
3.4.14

$ pkg-config --modversion SDL3
Package SDL3 was not found in the pkg-config search path.
Perhaps you should add the directory containing `SDL3.pc'
to the PKG_CONFIG_PATH environment variable
Package 'SDL3' not found

$ ls /usr/include/SDL3/SDL.h
/usr/include/SDL3/SDL.h

$ ldconfig -p | grep -i sdl
	libSDL3.so.0 (libc6,x86-64) => /usr/lib/libSDL3.so.0
	libSDL3.so (libc6,x86-64) => /usr/lib/libSDL3.so
	libSDL2-2.0.so.0 (libc6,x86-64) => /usr/lib/libSDL2-2.0.so.0
	libSDL2-2.0.so (libc6,x86-64) => /usr/lib/libSDL2-2.0.so
	libSDL_image-1.2.so.0 (libc6,x86-64) => /usr/lib/libSDL_image-1.2.so.0
	libSDL-1.2.so.0 (libc6,x86-64) => /usr/lib/libSDL-1.2.so.0
	libSDL-1.2.so (libc6,x86-64) => /usr/lib/libSDL-1.2.so

$ pkg-config --modversion vulkan
1.4.357

$ pkg-config --modversion vulkan-headers
Package vulkan-headers was not found in the pkg-config search path.
Perhaps you should add the directory containing `vulkan-headers.pc'
to the PKG_CONFIG_PATH environment variable
Package 'vulkan-headers' not found

$ ls /usr/include/vulkan/vulkan.h
ls: cannot access '/usr/include/vulkan/vulkan.h': No such file or directory

$ ldconfig -p | grep -i vulkan
	libvulkan.so.1 (libc6,x86-64) => /usr/lib/libvulkan.so.1
	libvulkan.so.1 (libc6) => /usr/lib32/libvulkan.so.1
	libvulkan.so (libc6,x86-64) => /usr/lib/libvulkan.so
	libvulkan.so (libc6) => /usr/lib32/libvulkan.so
	libgstvulkan-1.0.so.0 (libc6,x86-64) => /usr/lib/libgstvulkan-1.0.so.0
	libgstvulkan-1.0.so (libc6,x86-64) => /usr/lib/libgstvulkan-1.0.so

$ pkg-config --modversion tree-sitter
0.26.9

$ ls /usr/include/tree-sitter/api.h
ls: cannot access '/usr/include/tree-sitter/api.h': No such file or directory

$ ls /usr/include/stb*
ls: cannot access '/usr/include/stb*': No such file or directory

$ pacman -Q stb
error: package 'stb' was not found

$ cc --version
cc (GCC) 16.2.1 20260810
Copyright (C) 2026 Free Software Foundation, Inc.

$ clang --version
clang version 22.1.8

$ pacman -Q sdl3 vulkan-icd-loader tree-sitter zig
sdl3 3.4.14-1.1
vulkan-icd-loader 1.4.357.0-1.1
tree-sitter 0.26.9-1.1
error: package 'zig' was not found

$ pkg-config --libs sdl3
-lSDL3

$ pkg-config --libs vulkan
-lvulkan

$ uname -m
x86_64
$ zig build-exe /tmp/hello.zig -lc -lSDL3 -lvulkan
error: fatal linker error: unhandled relocation type R_X86_64_PC64 at offset 0x1c
    note: in /usr/lib/gcc/x86_64-pc-linux-gnu/16/../../../../lib/crt1.o:.sframe
(exit 1; same for -fno-llvm; `-flld` exits 139 (segfault))

$ zig build-exe hello.zig -lc -lSDL3 -lvulkan -target x86_64-linux-gnu.6.1 -L/usr/lib -isystem /usr/include
warning: zig cannot build new glibc version 6.1.0; providing instead 2.43.0
(exit 0)

$ readelf -d /tmp/hello-t2 | grep NEEDED
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [ld-linux-x86-64.so.2]

$ zig build-exe hello2.zig -lc -lSDL3 -lvulkan -target x86_64-linux-gnu.6.1 -L/usr/lib -isystem /usr/include   # references SDL_GetNumVideoDrivers
(exit 0)

$ readelf -d /tmp/hello2 | grep NEEDED
 0x0000000000000001 (NEEDED)             Shared library: [libSDL3.so.0]
 0x0000000000000001 (NEEDED)             Shared library: [libm.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [libc.so.6]
 0x0000000000000001 (NEEDED)             Shared library: [ld-linux-x86-64.so.2]

$ /tmp/hello2
6
```
