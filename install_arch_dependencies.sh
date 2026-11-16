#!/usr/bin/env bash
#
# install_arch_dependencies.sh — provision an Arch / CachyOS machine to build and
# run nitro. Idempotent: safe to re-run.
#
# Package set is derived from what the build and the binary actually consume
# (see DEPENDENCIES.md for the measured inventory):
#
#   vulkan-icd-loader    runtime: the editor dlopens libvulkan.so.1; the GPU
#                        driver package pulls this in automatically
#   ttf-dejavu           reference face for historical outline/shape tests;
#                        editor runtime embeds JetBrains Mono Nerd Font
#   <vendor ICD>         a Vulkan driver, or the editor finds no device at all
#   glslang              AGENTS.md shader regen (glslangValidator -> pinned .spv)
#   vulkan-validation-layers  the debug renderer picks the layer up automatically
#   vulkan-tools         vulkaninfo, for confirming the ICD/driver matrix
#   libx11/libxext/...   X11 headers plus runtime-loaded backend libraries
#
# SDL3, Lua 5.4, tree-sitter and stb_truetype are vendored in vendor/ and
# compiled by zig; they are not system packages any more.
#
# Language servers, formatters, evaluator runtimes, and the dynamic grammars
# used by the shipped language table are part of the default editor install.
# The editor's C/C++/Python/Scheme/Clojure grammars remain vendored; the system
# tree-sitter packages provide version-matched grammars and highlight queries
# for the other shipped syntax entries.
# The base-devel meta-package is not required. Clang and Make are explicit
# because the managed Chez runtime is built from its pinned source release;
# distro language packages may pull their own compiler/runtime dependencies.
#
# Zig is not an Arch package here; it is an upstream tarball. --with-zig
# installs the pinned one.
#
# Usage:
#   ./install_arch_dependencies.sh              # editor + all language tooling
#   ./install_arch_dependencies.sh --check      # report only, install nothing
#   ./install_arch_dependencies.sh --with-zig   # also install pinned zig 0.17.0
#   ./install_arch_dependencies.sh --with-ime   # also install fcitx5 (CJK/IME work)
#   ./install_arch_dependencies.sh --with-lsp   # compatibility no-op; now the default
#   ./install_arch_dependencies.sh --with-languages # compatibility no-op; now the default
#   ./install_arch_dependencies.sh --no-driver  # skip GPU driver detection
#   ./install_arch_dependencies.sh --yes        # non-interactive pacman

set -euo pipefail

readonly ZIG_VERSION='0.17.0'
readonly ZIG_ARCHIVE="zig-x86_64-linux-${ZIG_VERSION}.tar.xz"
readonly ZIG_URL="https://ziglang.org/download/${ZIG_VERSION}/${ZIG_ARCHIVE}"
# Official Zig 0.17.0 archive digest from https://ziglang.org/download/index.json.
readonly ZIG_SHA256='1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026'
readonly ZIG_PREFIX="${ZIG_PREFIX:-$HOME/langs}"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

readonly FONT_PATH='/usr/share/fonts/TTF/DejaVuSans.ttf'
# Required to build and run. SDL3 itself is vendored, but compiling its X11
# backend needs the X11 extension headers; those same packages provide the
# libraries SDL dlopens only when the X11 backend is selected.
readonly -a PKGS_CORE=(
  poppler # pdfinfo/pdftoppm for native PDF viewing
  libx11
  libxext
  libxcursor
  libxi
  libxfixes
  libxrandr
  libxss
  ttf-dejavu
)
readonly -a PKGS_DEV=(
  binutils # nm/objdump/readelf/strip: reverse-engineering analysis + test fixtures
  glslang
  vulkan-validation-layers
  vulkan-tools
)

# Language servers and formatters nitro configures that come from the distro.
# The npm-based servers and Zig-compatible ZLS are pinned by tools/lsp/install.sh
# and installed below. shellcheck is what bash-language-server uses for diagnostics.
readonly -a PKGS_LSP=(
  clang
  curl
  make
  nodejs
  npm
  python-black
  ruff
  shellcheck
  go
  gopls
  rust
  rust-analyzer
  lua-language-server
)

# System tree-sitter grammars and their version-matched highlight
# queries. C stays vendored; these packages enable the shipped dynamic
# highlighting entries without growing the editor binary.
readonly -a PKGS_LANGUAGES=(
  tree-sitter-bash
  tree-sitter-javascript
  tree-sitter-lua
  tree-sitter-markdown
  tree-sitter-python
  tree-sitter-rust
)

# Optional: risk #9 / IME composition verification.
readonly -a PKGS_IME=(
  fcitx5
  fcitx5-configtool
  fcitx5-gtk
  fcitx5-qt
)

check_only=0
want_zig=0
want_ime=0
want_driver=1
legacy_language_flag=0
noconfirm=0

for arg in "$@"; do
  case "$arg" in
    --check)      check_only=1 ;;
    --with-zig)   want_zig=1 ;;
    --with-ime)   want_ime=1 ;;
    --with-lsp)   legacy_language_flag=1 ;;
    --no-driver)  want_driver=0 ;;
    --with-languages) legacy_language_flag=1 ;;
    --yes|-y)     noconfirm=1 ;;
    --help|-h)    sed -n '2,45p' "$0" | sed 's/^#\{0,1\} \{0,1\}//'; exit 0 ;;
    *)            printf 'unknown option: %s (try --help)\n' "$arg" >&2; exit 2 ;;
  esac
done

info()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m==> warning:\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31m==> error:\033[0m %s\n' "$*" >&2; exit 1; }

if (( legacy_language_flag )); then
  warn '--with-lsp/--with-languages are compatibility no-ops; all shipped language tooling is installed by default'
fi

command -v pacman >/dev/null || die 'pacman not found — this script targets Arch-based systems.'

# --- GPU driver (Vulkan ICD) -------------------------------------------------
# Read display-class (0x03) PCI devices straight from sysfs so detection itself
# needs no packages installed.
detect_drivers() {
  local dev class vendor
  local -A seen=()
  for dev in /sys/bus/pci/devices/*; do
    class=$(cat "$dev/class" 2>/dev/null) || continue
    [[ $class == 0x03* ]] || continue
    vendor=$(cat "$dev/vendor" 2>/dev/null) || continue
    case "$vendor" in
      0x10de) seen[nvidia-utils]=1 ;;
      0x1002) seen[vulkan-radeon]=1 ;;
      0x8086) seen[vulkan-intel]=1 ;;
      *)      warn "unrecognized display-class PCI vendor $vendor — install its Vulkan ICD manually" ;;
    esac
  done
  printf '%s\n' "${!seen[@]}"
}

# --- assemble the package list ----------------------------------------------
pkgs=("${PKGS_CORE[@]}" "${PKGS_DEV[@]}" "${PKGS_LSP[@]}" "${PKGS_LANGUAGES[@]}")

if (( want_driver )); then
  mapfile -t drivers < <(detect_drivers)
  if (( ${#drivers[@]} )); then
    info "detected GPU driver package(s): ${drivers[*]}"
    pkgs+=("${drivers[@]}")
  else
    warn 'no display-class GPU detected — adding vulkan-swrast (lavapipe) as a software fallback'
    pkgs+=(vulkan-swrast)
  fi
fi

(( want_ime )) && pkgs+=("${PKGS_IME[@]}")

# --- report ------------------------------------------------------------------
missing=()
for p in "${pkgs[@]}"; do
  if pacman -Qq -- "$p" >/dev/null 2>&1; then
    printf '  \033[1;32m[ok]\033[0m      %-26s %s\n' "$p" "$(pacman -Qq --info -- "$p" 2>/dev/null | awk '/^Version/{print $3; exit}')"
  else
    printf '  \033[1;33m[missing]\033[0m %s\n' "$p"
    missing+=("$p")
  fi
done

if (( check_only )); then
  info 'check mode — nothing installed'
  package_fail=${#missing[@]}
else
  if (( ${#missing[@]} )); then
    info "installing ${#missing[@]} package(s) via pacman"
    if (( noconfirm )); then
      sudo pacman -S --needed --noconfirm -- "${missing[@]}"
    else
      sudo pacman -S --needed -- "${missing[@]}"
    fi
  else
    info 'all pacman packages already present'
  fi
  package_fail=0
fi

# --- zig ---------------------------------------------------------------------
zig_ok=0
if command -v zig >/dev/null 2>&1 && [[ $(zig version) == "$ZIG_VERSION" ]]; then
  zig_ok=1
fi

if (( zig_ok )); then
  info "zig $ZIG_VERSION present at $(command -v zig)"
elif (( check_only )); then
  warn "zig $ZIG_VERSION not on PATH (found: $(command -v zig >/dev/null 2>&1 && zig version || echo none))"
elif (( want_zig )); then
  dest="$ZIG_PREFIX/zig-x86_64-linux-$ZIG_VERSION"
  if [[ -x "$dest/zig" ]]; then
    info "pinned zig already extracted at $dest"
  else
    command -v curl >/dev/null || die 'curl is required to download zig'
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    info "downloading $ZIG_URL"
    curl -SLf --progress-bar -o "$tmp/$ZIG_ARCHIVE" "$ZIG_URL"
    info 'verifying sha256'
    printf '%s  %s\n' "$ZIG_SHA256" "$tmp/$ZIG_ARCHIVE" | sha256sum -c - \
      || die 'zig tarball sha256 mismatch — refusing to install'
    mkdir -p "$ZIG_PREFIX"
    tar -xJf "$tmp/$ZIG_ARCHIVE" -C "$ZIG_PREFIX"
    info "extracted to $dest"
  fi
  zig_installed_at="$dest"
  if ! command -v zig >/dev/null 2>&1 || [[ $(zig version) != "$ZIG_VERSION" ]]; then
    warn "add zig to PATH, e.g.:  export PATH=\"$dest:\$PATH\""
  fi
else
  warn "zig $ZIG_VERSION is required and is not an Arch package here."
  warn "re-run with --with-zig to install the pinned tarball into $ZIG_PREFIX"
fi

# --- language tool bundles --------------------------------------------------
# npm servers and non-repository evaluator runtimes are installed into Nitro's
# XDG data directory. The editor resolves these managed paths directly; users
# do not need to edit PATH.
if (( check_only )); then
  info 'checking managed language tooling'
else
  info 'installing managed language tooling'
fi
language_fail=0
language_args=()
(( check_only )) && language_args+=(--check)
if ! "$SCRIPT_DIR/tools/lsp/install.sh" "${language_args[@]}"; then
  language_fail=1
fi
if ! "$SCRIPT_DIR/tools/languages/install.sh" "${language_args[@]}"; then
  language_fail=1
fi
if ! "$SCRIPT_DIR/tools/go/install.sh" "${language_args[@]}"; then
  language_fail=1
fi

# --- verification ------------------------------------------------------------
info 'verifying the build prerequisites'
fail=$(( package_fail || language_fail ))
probe() { # label, command...
  local label=$1; shift
  if out=$("$@" 2>/dev/null); then
    printf '  \033[1;32m[ok]\033[0m      %-26s %s\n' "$label" "$out"
  else
    printf '  \033[1;31m[FAIL]\033[0m    %s\n' "$label"
    fail=1
  fi
}

probe 'glslangValidator'  sh -c 'glslangValidator --version | head -1'
probe 'binutils RE tools' sh -c 'nm --version | head -1; objdump --version | head -1; readelf --version | head -1'
probe 'default font'      sh -c "test -r '$FONT_PATH' && echo '$FONT_PATH'"
probe 'Vulkan loader'     sh -c 'ldconfig -p | grep -m1 "libvulkan.so.1"'
probe 'vulkan ICD'        sh -c 'ls /usr/share/vulkan/icd.d/*.json 2>/dev/null | tr "\n" " "'
probe 'validation layer'  sh -c 'ls /usr/share/vulkan/explicit_layer.d/VkLayer_khronos_validation.json'
if command -v zig >/dev/null 2>&1 && [[ $(zig version) == "$ZIG_VERSION" ]]; then
  probe 'zig' sh -c 'zig version'
elif [[ -n ${zig_installed_at:-} && -x "${zig_installed_at:-}/zig" ]]; then
  printf '  \033[1;33m[PATH]\033[0m    %-26s %s\n' 'zig' \
    "$ZIG_VERSION installed at $zig_installed_at but not on PATH"
  fail=1
else
  probe 'zig' sh -c 'zig version'
fi

if (( fail )); then
  warn 'some prerequisites are still unsatisfied (see [missing]/[FAIL] above)'
  exit 1
else
  info 'all prerequisites satisfied — build with:  zig build && zig build test --summary all'
fi

# NVIDIA note: nvidia-utils ships the Vulkan ICD but NOT the kernel module.
# The matching module package is distro/kernel dependent (nvidia,
# nvidia-open-dkms, nvidia-dkms, ...); CachyOS manages it separately.
if pacman -Qq nvidia-utils >/dev/null 2>&1 && ! ls /sys/module/nvidia >/dev/null 2>&1; then
  warn 'nvidia-utils installed but the nvidia kernel module is not loaded — install the matching module package (nvidia-open-dkms / nvidia-dkms) and reboot'
fi
