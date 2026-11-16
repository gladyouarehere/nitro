#!/usr/bin/env bash
# Provision Fedora to build and run Nitro, including all shipped language tools.
# Zig is already supplied by the user; this script never installs or replaces it.
# SDL3, Lua, Vulkan headers, and the built-in tree-sitter grammars are vendored.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
readonly ZIG_VERSION='0.17.0'
readonly -a PKGS_CORE=(
  glibc-devel pkgconf-pkg-config
  libX11-devel libXext-devel libXcursor-devel libXi-devel
  libXfixes-devel libXrandr-devel libXScrnSaver-devel
  libXrender-devel libxcb-devel
  wayland-devel libxkbcommon-devel dbus-devel
  systemd-devel liburing-devel libglvnd-devel
  vulkan-loader dejavu-sans-fonts dejavu-sans-mono-fonts
  poppler-utils file xdg-utils openssh-clients
)
readonly -a PKGS_DEV=(binutils glslang vulkan-validation-layers vulkan-tools)
readonly -a PKGS_TOOLS=(
  clang clang-tools-extra make curl tar xz gzip
  # File provides select Fedora's default versioned Node/npm packages and
  # their unversioned launchers, instead of imposing another Node version.
  /usr/bin/node /usr/bin/npm black ruff ShellCheck
  golang gopls rust cargo rustfmt rust-analyzer ctags
)
# Fedora ships these as source crates, not loadable parser libraries. The
# Fedora helper compiles their packaged C sources and matching queries.
readonly -a PKGS_GRAMMARS=(
  rust-tree-sitter-bash-devel rust-tree-sitter-javascript-devel
  rust-tree-sitter-lua-devel rust-tree-sitter-rust-devel
)
readonly -a PKGS_IME=(fcitx5 fcitx5-configtool fcitx5-gtk fcitx5-qt)

usage() {
  cat <<'EOF'
Usage: ./install_fedora_dependencies.sh [OPTIONS]
  --check           Report prerequisites without installing or downloading
  --yes, -y         Accept DNF's package installation prompt
  --with-ime        Also install fcitx5 and its GTK/Qt integrations
  --no-driver       Keep the existing Vulkan driver packages
  --with-lsp        Compatibility flag; language tooling is always included
  --with-languages  Compatibility flag; language tooling is always included
  --help, -h        Show this help

Run as your normal user; only DNF uses sudo. Requires Zig 0.17.0 on PATH.
Managed servers, grammars, Babashka, and Chez use $XDG_DATA_HOME/nitro
(default ~/.local/share/nitro). Zig is never installed or replaced.
EOF
}
info() { printf '==> %s\n' "$*"; }
warn() { printf '==> warning: %s\n' "$*" >&2; }
die() { printf '==> error: %s\n' "$*" >&2; exit 1; }

check_only=0
want_ime=0
want_driver=1
assume_yes=0
for arg in "$@"; do
  case "$arg" in
    --check) check_only=1 ;;
    --with-ime) want_ime=1 ;;
    --no-driver) want_driver=0 ;;
    --yes|-y) assume_yes=1 ;;
    --with-lsp|--with-languages) ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'unknown option: %s (try --help)\n' "$arg" >&2; exit 2 ;;
  esac
done

command -v dnf >/dev/null || die 'dnf not found; this script targets Fedora.'
command -v rpm >/dev/null || die 'rpm not found; this script targets Fedora.'
# shellcheck source=/dev/null
source /etc/os-release
[[ ${ID:-} == fedora ]] || die 'this script targets Fedora Linux.'
[[ $(uname -m) == x86_64 ]] || die 'the pinned ZLS/Babashka/Lua bundles require x86_64 Linux.'

fail=0
if command -v zig >/dev/null && [[ $(zig version) == "$ZIG_VERSION" ]]; then
  info "using existing Zig $ZIG_VERSION at $(command -v zig)"
elif (( check_only )); then
  warn "Zig $ZIG_VERSION is required on PATH; Zig will not be installed by this script"
  fail=1
else
  die "put your existing Zig $ZIG_VERSION on PATH before running this script"
fi

pkgs=("${PKGS_CORE[@]}" "${PKGS_DEV[@]}" "${PKGS_TOOLS[@]}" "${PKGS_GRAMMARS[@]}")
nvidia=0
if (( want_driver )); then
  # Mesa supplies the AMD/Intel ICDs and lavapipe fallback on Fedora. Preserve
  # proprietary NVIDIA installations; do not enable a third-party repository
  # or choose a kernel module on the user's behalf.
  pkgs+=(mesa-vulkan-drivers)
  for dev in /sys/bus/pci/devices/*; do
    [[ -r "$dev/class" && -r "$dev/vendor" ]] || continue
    [[ $(<"$dev/class") == 0x03* && $(<"$dev/vendor") == 0x10de ]] || continue
    nvidia=1
  done
  if (( nvidia )); then
    if rpm -q xorg-x11-drv-nvidia-libs >/dev/null 2>&1; then
      info 'keeping the installed RPM Fusion NVIDIA Vulkan driver'
    else
      warn 'NVIDIA detected: Mesa provides NVK where supported; proprietary drivers require RPM Fusion (https://rpmfusion.org/Howto/NVIDIA)'
    fi
  fi
fi
if (( want_ime )); then
  pkgs+=("${PKGS_IME[@]}")
fi

missing=()
for pkg in "${pkgs[@]}"; do
  if version=$(rpm -q --whatprovides --qf '%{VERSION}-%{RELEASE}\n' "$pkg" 2>/dev/null); then
    printf '  [ok]      %-38s %s\n' "$pkg" "$version"
  else
    printf '  [missing] %s\n' "$pkg"
    missing+=("$pkg")
  fi
done

if (( check_only )); then
  info 'check mode; nothing installed or downloaded'
  if (( ${#missing[@]} )); then fail=1; fi
elif (( ${#missing[@]} )); then
  dnf_args=(install)
  if (( assume_yes )); then dnf_args+=(-y); fi
  info "installing ${#missing[@]} packages with DNF"
  if (( EUID == 0 )); then
    dnf "${dnf_args[@]}" -- "${missing[@]}"
  else
    command -v sudo >/dev/null || die 'sudo is required to install system packages'
    sudo dnf "${dnf_args[@]}" -- "${missing[@]}"
  fi
else
  info 'all RPM packages already present'
fi

language_args=()
if (( check_only )); then language_args+=(--check); fi
# Keep this order: npm ci recreates node_modules, so the Fedora helper installs
# its Lua server launcher afterwards.
for installer in tools/lsp/install.sh tools/languages/install.sh tools/go/install.sh tools/fedora/install-language-support.sh; do
  if ! "$SCRIPT_DIR/$installer" "${language_args[@]}"; then fail=1; fi
done

probe() {
  local label=$1 out
  shift
  if out=$("$@" 2>/dev/null); then
    printf '  [ok]      %-38s %s\n' "$label" "$out"
  else
    printf '  [FAIL]    %s\n' "$label"
    fail=1
  fi
}
font_path() {
  local path
  for path in /usr/share/fonts/dejavu-sans-mono-fonts/DejaVuSansMono.ttf \
    /usr/share/fonts/dejavu/DejaVuSansMono.ttf; do
    if [[ -r $path ]]; then printf '%s\n' "$path"; return 0; fi
  done
  return 1
}
vulkan_icds() {
  local -a paths=()
  shopt -s nullglob
  paths=(/usr/share/vulkan/icd.d/*.json /etc/vulkan/icd.d/*.json)
  shopt -u nullglob
  (( ${#paths[@]} )) || return 1
  printf '%s\n' "${paths[@]}"
}
info 'verifying prerequisites'
probe 'reference monospace test font' font_path
probe 'Vulkan loader' sh -c '/sbin/ldconfig -p | grep "libvulkan.so.1"'
probe 'Vulkan ICD' vulkan_icds
probe 'validation layer' test -r /usr/share/vulkan/explicit_layer.d/VkLayer_khronos_validation.json
probe 'glslangValidator' glslangValidator --version
probe 'binutils RE tools' sh -c 'nm --version | head -1; objdump --version | head -1; readelf --version | head -1'
for tool in clang clangd clang-format node npm black ruff shellcheck go gopls cargo rustfmt rust-analyzer ctags pdfinfo pdftoppm file nm objdump readelf strip; do
  probe "$tool" command -v "$tool"
done

if (( nvidia )) && rpm -q xorg-x11-drv-nvidia-libs >/dev/null 2>&1 && [[ ! -d /sys/module/nvidia ]]; then
  warn 'the proprietary NVIDIA libraries are installed but the kernel module is not loaded; see https://rpmfusion.org/Howto/NVIDIA'
fi
if (( fail )); then
  warn 'some prerequisites are unsatisfied; see [missing]/[FAIL] above'
  exit 1
fi
info 'all prerequisites satisfied; build with: zig build && zig build test --summary all'
