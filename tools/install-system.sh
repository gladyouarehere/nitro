#!/usr/bin/env bash
# Copies completed builds; only this step requests administrator access.
set -euo pipefail
umask 022

# The build configurer cannot observe these maker-time paths in Zig 0.17.
# Custom prefixes and DESTDIR staging must never trigger an automatic install.
automatic=false
if [[ ${1:-} == --if-default-prefix ]]; then
  [[ $# -ge 5 ]] || { echo 'missing automatic-install arguments' >&2; exit 2; }
  if [[ -n ${DESTDIR:-} || $(realpath -m -- "$2") != "$(realpath -m -- "$3")" ]]; then
    exit 0
  fi
  automatic=true
  shift 3
fi

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo 'usage: install-system.sh NITRO SIDECAR [PREFIX]' >&2
  exit 2
fi
nitro_source=$(realpath -e -- "$1")
sidecar_source=$(realpath -e -- "$2")
script_path=$(realpath -e -- "${BASH_SOURCE[0]}")
desktop_source="$(dirname -- "$script_path")/nitro.desktop"
launcher_source="$(dirname -- "$script_path")/nitro-launcher.sh"
font_license_source="$(dirname -- "$script_path")/../vendor/fonts/jetbrains-mono-nerd/OFL.txt"
prefix=$(realpath -m -- "${3:-/usr/local}")
lib_dir="$prefix/lib/nitro"
bin_dir="$prefix/bin"
desktop_dir="$prefix/share/applications"
for source in "$nitro_source" "$sidecar_source"; do
  [[ -f "$source" && -x "$source" ]] || { echo "not an executable: $source" >&2; exit 1; }
done
[[ -f "$desktop_source" ]] || { echo "missing desktop entry: $desktop_source" >&2; exit 1; }
[[ -f "$launcher_source" ]] || { echo "missing terminal launcher: $launcher_source" >&2; exit 1; }
[[ -f "$font_license_source" ]] || { echo "missing bundled font license: $font_license_source" >&2; exit 1; }

# `zig build` must update the Nitro that `nitro` actually starts: another
# installation earlier on PATH (e.g. ~/.local) would otherwise keep running an
# old build while this prefix correctly reports "up to date".
if [[ $automatic == true ]] && active=$(type -P nitro); then
  active_prefix=$(realpath -m -- "$(dirname -- "$active")/..")
  if [[ $active_prefix != "$prefix" && -x "$active_prefix/lib/nitro/nitro" ]]; then
    bash "$script_path" "$nitro_source" "$sidecar_source" "$active_prefix"
  fi
fi

# Repeating an unchanged build needs neither writes nor another sudo prompt.
if [[ -x "$lib_dir/nitro" && -x "$lib_dir/sidecar" ]] &&
   [[ -f "$bin_dir/nitro" && ! -L "$bin_dir/nitro" ]] &&
   cmp -s -- "$launcher_source" "$bin_dir/nitro" &&
   cmp -s -- "$nitro_source" "$lib_dir/nitro" &&
   cmp -s -- "$sidecar_source" "$lib_dir/sidecar" &&
   cmp -s -- "$desktop_source" "$desktop_dir/nitro.desktop" &&
   cmp -s -- "$font_license_source" "$lib_dir/JetBrainsMonoNerdFont-OFL.txt"; then
  echo "Nitro system installation is up to date: $bin_dir/nitro"
  exit 0
fi

# Find the nearest existing parent for a new prefix, then check all existing
# destination directories before making any changes or asking for a password.
existing_parent="$prefix"
while [[ ! -e "$existing_parent" ]]; do existing_parent=$(dirname -- "$existing_parent"); done
needs_sudo=false
for directory in "$existing_parent" "$bin_dir" "$prefix/lib" "$lib_dir" "$prefix/share" "$desktop_dir"; do
  if [[ -d "$directory" && ! -w "$directory" ]]; then needs_sudo=true; fi
done
if [[ "$needs_sudo" == true && $EUID -ne 0 ]]; then
  echo "Installing Nitro to $prefix requires administrator access." >&2
  exec sudo -- bash "$script_path" "$nitro_source" "$sidecar_source" "$prefix"
fi

mkdir -p -- "$lib_dir" "$bin_dir" "$desktop_dir"
temporary_files=()
trap 'rm -f -- "${temporary_files[@]}"' EXIT
install_atomic() {
  local source=$1 destination=$2 mode=$3 temporary
  temporary=$(mktemp "$(dirname -- "$destination")/.nitro-install.XXXXXX")
  temporary_files+=("$temporary")
  install -m "$mode" -- "$source" "$temporary"
  # Rename instead of truncating executables: running sessions keep their
  # existing inode and the next launch receives the completed new build.
  mv -fT -- "$temporary" "$destination"
}
install_atomic "$sidecar_source" "$lib_dir/sidecar" 0755
install_atomic "$nitro_source" "$lib_dir/nitro" 0755
install_atomic "$font_license_source" "$lib_dir/JetBrainsMonoNerdFont-OFL.txt" 0644
install_atomic "$desktop_source" "$desktop_dir/nitro.desktop" 0644
install_atomic "$launcher_source" "$bin_dir/nitro" 0755
echo "Installed Nitro: $bin_dir/nitro (desktop entry: $desktop_dir/nitro.desktop)"
