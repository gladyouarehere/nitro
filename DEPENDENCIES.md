# DEPENDENCIES — host requirements (measured on CachyOS x86_64; Linux and Windows builds)

## Windows x64 — self-contained build

Run `powershell -ExecutionPolicy Bypass -File .\build_windows.ps1` from the
repository root. On first use it downloads the official Zig 0.17.0 Windows
archive into ignored `.downloads/`, verifies SHA-256
`b5663f69581dcf391293fbf16c06cb80d81d806545ce618b4d0bab7f0eb8c428`,
and extracts it under ignored `.tools/`; subsequent builds are offline. The
Windows target defaults to `x86_64-windows-gnu`, using Zig's bundled MinGW
CRT and system import definitions, so Visual Studio and the Windows SDK are
not required.

SDL 3.4.14 headers, x64 import library, and redistributable `SDL3.dll` are
vendored under `vendor/SDL3-windows-3.4.14/`; the install step places the DLL
beside `nitro.exe` and `sidecar.exe`. Lua 5.4.9, stb, tree-sitter, and all five
built-in grammars (C, C++, Python, Scheme, Clojure) plus MD4C 0.5.2 compile
from the existing vendored sources. The signed DXIL
shader blobs are committed under `src/gpu/shaders/`, so DXC and Graphics Tools
are not build requirements. D3D12, DXGI, Kernel32, User32, GDI32, and Winsock
are operating-system components. In other words: PowerShell plus a normal
D3D12-capable Windows installation is sufficient to build and launch Nitro;
the bootstrap supplies the compiler and the repository supplies the runtime
DLL that is not part of Windows.

Terminal tabs use the operating-system ConPTY API (Kernel32) and therefore
require Windows 10 version 1809 / Windows Server 2019 or newer. They prefer the
system `WindowsPowerShell\\v1.0\\powershell.exe` and fall back to the system
`cmd.exe`; neither is searched from the project directory. One-shot shell
commands use PowerShell's base64 UTF-16LE command form so quotes and trailing
backslashes survive the Win32 command-line parser exactly.

An already-installed Zig can produce the same artifacts with `zig build` on
Windows, or can cross-build them from Linux with
`zig build -Dtarget=x86_64-windows-gnu`. The latter type-checks and links the
Windows application but cannot replace on-device D3D12 runtime verification.

## Linux build and system installation

`zig build` keeps the editor and sidecar under `zig-out/bin/` and, for a native
Linux build, also installs them under `/usr/local/lib/nitro/`. The command
`/usr/local/bin/nitro` runs the installed terminal launcher, and
`/usr/local/share/applications/nitro.desktop` adds an application-menu entry.
The installation copies complete binaries and replaces them by rename, so an
already-running editor can continue using its original executable.

Reverse-engineering analysis (`nitro re`) uses GNU binutils (`nm`, `objdump`,
`readelf`, `strip`) plus the system `ldconfig` cache. The Arch, Fedora and Debian
installers package `binutils` and verify those tools, and the test suite also
builds its C/C++ fixtures with Zig's bundled C/C++ compiler plus `strip`.

Bare `nitro` and `nitro PATH` launches return immediately and run the editor
in a new session, independent of the calling terminal. The launcher uses
`setsid` from util-linux, preserves arguments and the caller's working directory,
and logs output to `${XDG_STATE_HOME:-~/.local/state}/nitro/launcher.log`.
`nitro --foreground [PATH]` opts into an attached editor. Explicit subcommands
(`run`, `graph`, `version`, login/logout, conversion and headless tools) retain
terminal input/output and their exit status. The direct `zig-out/bin/nitro`
executable stays attached for development and scripted checks.

Compilation runs as the current user; the final installer requests sudo only
when destination directories require administrator access. Repeated builds
with identical installed files require neither writes nor another password.
Use `zig build -Dsystem-install=false` for local development, or
`-Dsystem-prefix=PATH` to change the system installation prefix. A custom
`--prefix`, `DESTDIR`, or explicit cross target disables the automatic system
copy. Windows builds keep their existing local executable/DLL installation.

`zig build test-install` tests the installer under a temporary prefix without
administrator access. Python 3 checks both detached launches against real
pseudo-terminal closure, argument forwarding, logs and foreground exit status.
These integration checks also run under `zig build test`;
test steps do not update the system installation.

## Zig toolchain

The supported toolchain is **Zig 0.17.0** (`zig version`), installed on this
host at `~/langs/zig-x86_64-linux-0.17.0/zig`. The package manifest and the
Linux provisioners (Arch, Fedora, Debian) require this version; the Windows
bootstrap pins it too.
The official Linux x86_64 archive is
`https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz`, with
SHA-256 `1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026`
(from the official [download index](https://ziglang.org/download/index.json)).
`install_arch_dependencies.sh --with-zig` verifies that digest before extraction.

Zig 0.17 translates C headers through explicit `build.zig` steps, importing the
generated modules instead of `@cImport`. Installation uses maker-resolved lazy
paths; custom prefixes and `DESTDIR` are checked in the installer. Configuration
has no binary-deletion side effects, and `zig build test` retains local binaries.
Use `-Doptimize=fast` for optimized builds.

**Historical linker caveat (Zig 0.16.0 + GCC 16 host; resolved):** linking any C library
(`-lc -lSDL3 -lvulkan`, even hello-world) failed: Zig's self-hosted ELF linker
died on GCC 16's `crt1.o` `.sframe` section (`unhandled relocation type
R_X86_64_PC64`), and `-flld` (zig's lld path) segfaulted `build-exe` (exit 139);
`zig cc -fuse-ld=gold/bfd` hit the same sframe error. The shipped build instead
pins the default target's glibc version so Zig substitutes its bundled glibc
(see the historical linker section below and PROGRESS.md 2026-09-04/2026-10-31); the current
0.17.0 toolchain builds normally.

## SDL3

SDL 3.2.16 is vendored under `vendor/SDL3/` and compiled statically into the
editor by `build.zig` (config header + Wayland protocol generations pinned in
`vendor/VENDOR.md`). The `sdl3` and `pkgconf` packages are not needed. Both
Wayland and X11 video drivers are compiled in and selected by SDL from the
session; `SDL_VIDEODRIVER=wayland|x11` can force either one. Wayland dlopens
`libwayland-client.so.0`, `libwayland-cursor.so.0`, and `libxkbcommon.so.0`.
X11 dlopens `libX11.so.6` plus the available Xext, Xcursor, Xi, Xfixes, Xrandr,
and Xss modules; its Vulkan path uses `VK_KHR_xlib_surface`, with an XCB
fallback through `libX11-xcb.so.1`. The corresponding Arch packages are build
requirements because SDL's vendored X11 C sources include their headers.
`libdbus-1.so.3` remains optional platform plumbing.

## Lua 5.4

Lua 5.4.9 is now vendored under `vendor/lua54/src/` and compiled into the
editor by `build.zig`; `liblua5.4.so` and the `lua54` package are no longer
required to build. The vendored source is pinned in `vendor/VENDOR.md`.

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

## tree-sitter and grammar packages

The tree-sitter runtime and C, Python, Scheme, and Clojure grammars are
vendored and compiled into the editor. The system `tree-sitter` package is
incidental and not consumed. Python support uses the pinned
`vendor/tree-sitter-python/` grammar plus the predicate-free query at
`src/extensions/python/highlights.scm`; the Arch `tree-sitter-python` package
is installed with the complete language tool set but is not consumed by Python.

## Language tooling (installed on first use)

The distro provisioners install only the generic prerequisites for managed
language support: a C compiler and make (grammar and Chez builds), curl with
tar/xz (pinned archives), Node/npm (the language-server bundle), and ctags
(tags navigation). They never download servers, grammars, toolchains, or
evaluator runtimes. Fedora keeps its default versioned Node/npm file provides;
Debian and Arch use their packaged Node/npm. For proprietary NVIDIA drivers,
follow [RPM Fusion's NVIDIA setup](https://rpmfusion.org/Howto/NVIDIA) on
Fedora; each provisioner preserves existing driver installations.

Opening the first file of a language runs
`src/editor/language_support_install.sh --check LANG` on a worker. A missing,
automatically installable result opens the centered **Yes / No / Never** prompt;
**Yes** runs `--install LANG`, **No** skips this session, and **Never** appends
the language to `${XDG_DATA_HOME:-~/.local/share}/nitro/language-support/declined`.
`M-x install language support` installs the current file's language, or opens a
language picker when no typed file is open. Scripted `--frames` runs never show
the automatic prompt.

Managed paths and pins (all under `${XDG_DATA_HOME:-~/.local/share}/nitro`):

- `lsp/`: npm-installed Pyright 1.1.413, TypeScript/JavaScript 5.9.3 +
  typescript-language-server 6.0.0, vscode-langservers-extracted 4.10.0,
  yaml-language-server 1.24.0, bash-language-server 5.6.0, plus ZLS 0.17.0
  (SHA-256 `dfa4514e1868803fdf2ae56832c88b9d400094d70ea6bb136b57bcc91af10258`)
  and lua-language-server 3.19.1
  (SHA-256 `e9235d2d72ef55bc41cf8c99cda2ed64777682024b4bb81f5dea425060c5cbb8`).
- `tree-sitter/`: version-marked managed grammars for Bash 0.25.1, JavaScript
  0.25.0, Lua 0.5.0, Rust 0.24.2, Markdown 0.5.3, and Zig 1.1.2. System grammar
  packages are still accepted when their library and query files exist.
- `languages/`: Babashka 1.13.220
  (SHA-256 `eb3edd128276f0b6fbdefcb18dc7d42652a95ea409a81b34f08e36b8ac3cbc3c`)
  and Chez Scheme 10.4.1 built from source with X11/curses disabled
  (SHA-256 `2e74952db7bc177f0c3602e2217a341ba677d733eec4cd7726418c3a4e1ef308`).
  Evaluator clients and raw REPL tabs resolve this managed directory before
  `PATH`.
- `go/`: the pinned Go toolchain and gopls/toolbox installed by the existing Go
  worker after the first-Go-file prompt.

C/C++ support is deliberately system-owned: the prompt reports that `clangd`
and `clang-format` must come from the distribution instead of inventing an
unmanaged download path. Rust uses an existing `rust-analyzer`, or
`rustup component add rust-analyzer` when rustup is present. Failure logs live
beside the installed tooling (`install.log`, `go/install.log`,
`tree-sitter/zig-install.log`).

## Reverse-engineering tooling (optional, runtime)

`nitro re` needs binutils (`nm`, `objdump`, `readelf`) and GNU `strings`; the
install scripts already provide them. Disassembly is Intel-syntax objdump. The
Ghidra C pane uses radare2 plus the **r2ghidra** plugin; neither is required to
build, and a missing plugin is reported in the pane rather than falling back to
pseudo-C:

```sh
sudo pacman -S radare2 r2ghidra   # Arch
```

The worker inherits the launch environment. A locally unpacked r2ghidra package
can be used without root by exporting both variables before launching:

```sh
R2_LIBR_PLUGINS=/path/to/usr/lib/radare2/6.2.2 \
SLEIGHHOME=/path/to/usr/lib/radare2/6.2.2/r2ghidra_sleigh \
./zig-out/bin/nitro re --project ./target
```

The worker also auto-detects a user-local install at
`$XDG_DATA_HOME/nitro/r2ghidra` (or `~/.local/share/nitro/r2ghidra`) containing
`libcore_r2ghidra.so` and `r2ghidra_sleigh/`, and supplies
`R2_LIBR_PLUGINS`/`SLEIGHHOME` to r2. An explicit `SLEIGHHOME` in the launch
environment always wins.

The decompiler request runs `aa` before `pdgj` on the analysis worker with a
120-second bound; it never touches the frame thread. Binary analysis is
read-only and never executes the target.

The RE surface caches every reusable navigation result: each function's
disassembly and decompilation is parked under `(address, library)` in a bounded
8-entry session cache, so jump history and other revisits never spawn `r2` or
run `aa`/Ghidra again; only a first visit pays that cost. New RE panes and
queries must follow the same rule instead of recomputing on every return.

## stb_truetype

VENDORED (2026-09-04): `vendor/stb/stb_truetype.h`, fetched from nothings/stb
master at the last commit touching the file; sha256 recorded in
`vendor/VENDOR.md`. Consumed via `src/text/stb_impl.c`
(`#define STB_TRUETYPE_IMPLEMENTATION` + cImport of declarations) with the
`-Ivendor/stb` include path from build.zig. No rect-pack dependency.

## Notebook Python runtime and PNG output

Opening, editing, saving, and converting Python nbformat-v4 notebooks do not
require Jupyter or Python packages. Cell execution uses Nitro's selected Python
interpreter (`NITRO_PYTHON`, project `.venv`/`venv`, then global Python), with
`ipykernel` and `jupyter_client` installed in that environment:

```sh
python -m pip install ipykernel jupyter_client
```

Use the environment's interpreter, not a system-wide privileged pip command.
Nitro reports the selected interpreter's install command when dependencies are
missing; it does not install or execute notebook code automatically.
Matplotlib, pandas, and other analysis packages remain project dependencies.
The bridge launches that interpreter directly rather than trusting a different
Python from a kernelspec.

Native PNG output uses the hash-pinned `vendor/stb/stb_image.h`, compiled by
`src/editor/notebook_png.c` in PNG-only, memory-only mode. No Pillow, browser,
or system image library is required by the viewer. Encoded images are limited
to 16 MiB, dimensions to 4096 per edge, pixels to 4 Mi, and intermediate decoder
allocations to 32 MiB each.


## Fonts — bundled at runtime

Every native binary embeds JetBrains Mono Nerd Font regular TTF from Nerd Fonts
v3.4.0 (JetBrains Mono 2.304), under the included SIL Open Font License. No
installed font is required to launch on Linux or Windows. All surfaces and
graph labels use this face by default; `editor.settings.font_path` or `--font`
can select a custom TTF. Asset hashes and source URLs are in `vendor/VENDOR.md`.
Some historical outline/shape comparison fixtures still require Arch's
`ttf-dejavu` and skip when that reference font is absent.

## Pin policy

Everything is pinned by hash per GOAL.md risk #10. System packages are limited
to the platform/runtime set (Vulkan loader and ICDs, X11/Wayland libraries,
Poppler, DBus, and the DejaVu face historical tests use); SDL3, Lua,
tree-sitter, stb, MD4C, Vulkan-Headers and the bundled font are vendored and
recorded with SHA-256 in `vendor/VENDOR.md`. The supported toolchain is Zig
0.17.0. The Phase 0 host-package versions below (sdl3 3.4.14,
vulkan-icd-loader 1.4.357, tree-sitter 0.26.9) remain only as that host’s
historical record; a different machine re-resolves through the pinned-tarball
fallbacks per section.

## Resolution commands

`./install_arch_dependencies.sh` is the executable form of this document — it
installs the measured package set, auto-detects the GPU's Vulkan ICD from
display-class PCI vendor IDs in sysfs, and verifies every prerequisite.
`--check` reports without installing.

```sh
./install_arch_dependencies.sh              # editor prerequisites + GPU ICD; no language tooling
./install_arch_dependencies.sh --check      # report only
./install_arch_dependencies.sh --with-zig   # + pinned, sha256-verified zig 0.17.0
./install_arch_dependencies.sh --with-ime   # + fcitx5 (risk #9 IME verification)
./install_fedora_dependencies.sh           # Fedora editor prerequisites; existing Zig; no language tools
./install_fedora_dependencies.sh --check   # report only; no installs or downloads
./install_fedora_dependencies.sh --yes     # accept DNF's package prompt
./install_fedora_dependencies.sh --with-ime # + Fedora fcitx5 integrations
./install_debian_dependencies.sh           # Debian editor prerequisites; existing Zig; no language tools
./install_debian_dependencies.sh --check   # report only; no installs or downloads
```

Package set and the reason each one is needed:

Editor build requirements: **zig 0.17.0**, the X11
header packages (`libx11`, `libxext`, `libxcursor`, `libxi`, `libxfixes`,
`libxrandr`, `libxss`), and dbus headers (`libdbus-1-dev` on Debian/Ubuntu,
`dbus-devel` on Fedora, the `dbus` package on Arch; only its headers are used,
`libdbus-1.so.3` stays dlopened). SDL3, Lua, tree-sitter and stb sources are vendored and
compiled from `vendor/`. The provisioners also install Clang and Make because
the on-demand language installers build pinned grammars and Chez from source.

Runtime requirements (the machine's, not shippable): the Vulkan loader
(`libvulkan.so.1` — dlopened at startup, also pulled in by any GPU driver
package), a GPU driver ICD, and either the Wayland compositor stack
(`libwayland-client.so.0`, `libwayland-cursor.so.0`, `libxkbcommon.so.0`) or
the X11 stack listed above. `libdbus-1.so.3` is optional. These are dlopened by
vendored SDL at runtime, so the binary itself remains linked only to glibc and
libm.

Dev-only: `glslang` (shader regen), `vulkan-validation-layers` (debug layer),
`vulkan-tools` (vulkaninfo). Language packages are runtime/editor tooling, not
optional development extras.

Deliberately NOT packages: `vulkan-headers`, stb_truetype, the tree-sitter
runtime, Lua 5.4, and SDL3 are vendored and hash-pinned in `vendor/` and
compiled by zig itself. X11 packages are the exception for platform headers
and runtime modules. Clang and Make are installed for the pinned Chez runtime
build; the editor links against zig's bundled glibc (see below).

NVIDIA caveat: `nvidia-utils` ships the Vulkan ICD but **not** the kernel
module; the matching module package (`nvidia-open-dkms`, `nvidia-dkms`, …) is
kernel/distro dependent. The script warns when the module is not loaded.

## Historical: C linking on this host (Phase 1 gate — resolved)

Native `linkLibC` fails on this host: Zig 0.16.0's self-hosted ELF linker dies on GCC 16's
`crt1.o` `.sframe` section (`R_X86_64_PC64` unhandled); `-flld` segfaults (transcript below).
VERIFIED workaround: cross-target `-target x86_64-linux-gnu.6.1` so Zig substitutes its own glibc
stubs (the warning "providing instead 2.43.0" is expected) — a test binary linking real
`libSDL3.so.0` + `libvulkan` built exit 0 and ran successfully (transcript).
RESOLVED (2026-09-04): build.zig pins the default target's glibc
(`std.Target.Query.glibc_version`) so Zig substitutes its bundled glibc for
host crt files; `-Dtarget` override still wins. The editor links SDL3 +
Vulkan + stb and runs (see PROGRESS.md 2026-09-04 platform entry).
REVISED (2026-10-31): the pin follows the build host's detected glibc version
instead of a hardcoded 2.43 — a 2.43 target produced binaries requiring
`GLIBC_2.43` from host libm, unrunnable on Debian 13's glibc 2.41 (see
PROGRESS.md).

**Historical host ABI note (2026-09-09, Zig 0.16.0):** this machine has glibc 2.44 while
Zig 0.16.0's bundled target stubs stop at glibc 2.43. `build.zig` therefore
enables `linker_allow_shlib_undefined` on the compile steps; the host dynamic
loader resolves platform references at runtime. SDL3 and Lua 5.4 are vendored,
the Vulkan loader and Wayland/X11 libraries are dlopened, and the resulting
ReleaseFast binary has only glibc and libm in its `DT_NEEDED` list.

## Historical verification transcript (Zig 0.16.0, 2026-09-04)

Kept as the evidence behind the linker notes above. The current 0.17.0
toolchain builds and links normally.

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

## Document viewing (2026-09-17)

Markdown preview uses the hash-pinned MIT-licensed MD4C parser and entity
decoder in `vendor/md4c/`; no system Markdown library or browser is required.
PDF viewing uses Poppler's `pdfinfo` and `pdftoppm` executables on PATH. The
Arch/CachyOS installer includes `poppler` by default; this host has Poppler
26.08.0. Windows builds remain self-contained for text/Markdown; PDF viewing
requires a separately installed Poppler exposing those executables on PATH.
Missing tools, damaged documents, and password-protected PDFs produce an
in-pane explanation while the editor remains usable.

Both GPU backends add a document-image pipeline over fixed 16 MiB per-slot
buffers (plus staging on D3D12). The Vulkan push block extends to 64 bytes
with `pixels` at byte 56; no descriptor sets are introduced. No shader compiler
is required to build; SPIR-V/DXIL artifacts are pinned next to their sources.
