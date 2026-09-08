#!/usr/bin/env bash
#
# install_arch_packages.sh — provision an Arch / CachyOS machine to build and
# run nitro. Idempotent: safe to re-run.
#
# Package set is derived from what the build and the binary actually consume
# (see DEPENDENCIES.md for the measured inventory):
#
#   sdl3                 build.zig linkSystemLibrary("SDL3") + /usr/include/SDL3
#   vulkan-icd-loader    build.zig linkSystemLibrary("vulkan") -> libvulkan.so
#   pkgconf              zig's linkSystemLibrary resolves through pkg-config
#   ttf-dejavu           src/editor/run.zig:74 default font_path is
#                        /usr/share/fonts/TTF/DejaVuSans.ttf; the text/outline
#                        and text/shape tests skip without it
#   <vendor ICD>         a Vulkan driver, or the editor finds no device at all
#   glslang              AGENTS.md shader regen (glslangValidator -> pinned .spv)
#   vulkan-validation-layers  the debug renderer picks the layer up automatically
#   vulkan-tools         vulkaninfo, for confirming the ICD/driver matrix
#
# Optional language packages are installed only with --with-languages below.
# The editor's C grammar remains vendored; the optional packages provide
# version-matched dynamic grammars and highlight queries for the other shipped
# syntax entries.
# Deliberately NOT installed by the default package set:
#
#   base-devel/gcc  zig compiles src/text/stb_impl.c itself and links against
#                   its own bundled glibc (build.zig pins glibc 2.43 because
#                   GCC 16's crt1.o breaks zig 0.16.0's ELF linker)
#
# Zig is not an Arch package here; it is an upstream tarball. --with-zig
# installs the pinned one.
#
# Usage:
#   ./install_arch_packages.sh              # core + dev tooling, auto GPU driver
#   ./install_arch_packages.sh --check      # report only, install nothing
#   ./install_arch_packages.sh --with-zig   # also install pinned zig 0.16.0
#   ./install_arch_packages.sh --with-ime   # also install fcitx5 (CJK/IME work)
#   ./install_arch_packages.sh --with-lsp   # also install the distro language servers
#   ./install_arch_packages.sh --with-languages # also install shipped tree-sitter grammars
#   ./install_arch_packages.sh --no-driver  # skip GPU driver detection
#   ./install_arch_packages.sh --yes        # non-interactive pacman

set -euo pipefail

readonly ZIG_VERSION='0.16.0'
readonly ZIG_ARCHIVE="zig-x86_64-linux-${ZIG_VERSION}.tar.xz"
readonly ZIG_URL="https://ziglang.org/download/${ZIG_VERSION}/${ZIG_ARCHIVE}"
# Verified 2026-09-04 by downloading the tarball and extracting it.
readonly ZIG_SHA256='70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00'
readonly ZIG_PREFIX="${ZIG_PREFIX:-$HOME/langs}"

readonly FONT_PATH='/usr/share/fonts/TTF/DejaVuSans.ttf'

# Required to build and run.
readonly -a PKGS_CORE=(
  sdl3
  lua54
  vulkan-icd-loader
  pkgconf
  ttf-dejavu
)

# Required to work on the project (shader regen, validation, driver inspection).
readonly -a PKGS_DEV=(
  glslang
  vulkan-validation-layers
  vulkan-tools
)

# Optional: the language servers nitro configures that come from the distro
# rather than npm (the npm-based set is ./tools/lsp/install.sh, which needs npm
# from anywhere). shellcheck is what bash-language-server lints through, so
# without it that server starts but publishes no diagnostics.
readonly -a PKGS_LSP=(
  clang
  shellcheck
  zls
  gopls
  rust-analyzer
  lua-language-server
)

# Optional: system tree-sitter grammars and their version-matched highlight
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
want_lsp=0
want_driver=1
want_languages=0
noconfirm=0

for arg in "$@"; do
  case "$arg" in
    --check)      check_only=1 ;;
    --with-zig)   want_zig=1 ;;
    --with-ime)   want_ime=1 ;;
    --with-lsp)   want_lsp=1 ;;
    --no-driver)  want_driver=0 ;;
    --with-languages) want_languages=1 ;;
    --yes|-y)     noconfirm=1 ;;
    --help|-h)    sed -n '2,45p' "$0" | sed 's/^#\{0,1\} \{0,1\}//'; exit 0 ;;
    *)            printf 'unknown option: %s (try --help)\n' "$arg" >&2; exit 2 ;;
  esac
done

info()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m==> warning:\033[0m %s\n' "$*" >&2; }
die()   { printf '\033[1;31m==> error:\033[0m %s\n' "$*" >&2; exit 1; }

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
pkgs=("${PKGS_CORE[@]}" "${PKGS_DEV[@]}")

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
(( want_lsp )) && pkgs+=("${PKGS_LSP[@]}")
(( want_languages )) && pkgs+=("${PKGS_LANGUAGES[@]}")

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

# --- verification ------------------------------------------------------------
info 'verifying the build prerequisites'
fail=0
probe() { # label, command...
  local label=$1; shift
  if out=$("$@" 2>/dev/null); then
    printf '  \033[1;32m[ok]\033[0m      %-26s %s\n' "$label" "$out"
  else
    printf '  \033[1;31m[FAIL]\033[0m    %s\n' "$label"
    fail=1
  fi
}

probe 'pkg-config sdl3'   pkg-config --modversion sdl3
probe 'pkg-config vulkan' pkg-config --modversion vulkan
probe 'glslangValidator'  sh -c 'glslangValidator --version | head -1'
probe 'default font'      sh -c "test -r '$FONT_PATH' && echo '$FONT_PATH'"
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
  warn 'some prerequisites are still unsatisfied (see [FAIL] above)'
  (( check_only )) || exit 1
else
  info 'all prerequisites satisfied — build with:  zig build && zig build test --summary all'
fi

# NVIDIA note: nvidia-utils ships the Vulkan ICD but NOT the kernel module.
# The matching module package is distro/kernel dependent (nvidia,
# nvidia-open-dkms, nvidia-dkms, ...); CachyOS manages it separately.
if pacman -Qq nvidia-utils >/dev/null 2>&1 && ! ls /sys/module/nvidia >/dev/null 2>&1; then
  warn 'nvidia-utils installed but the nvidia kernel module is not loaded — install the matching module package (nvidia-open-dkms / nvidia-dkms) and reboot'
fi
