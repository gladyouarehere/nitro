#!/usr/bin/env bash
# Integration checks only touch a disposable prefix, never /usr/local.
set -euo pipefail
installer="$(dirname -- "$(realpath -e -- "${BASH_SOURCE[0]}")")/install-system.sh"
fixture=$(mktemp -d)
running_pid=''
trap 'if [[ -n "$running_pid" ]]; then kill "$running_pid" 2>/dev/null || true; wait "$running_pid" 2>/dev/null || true; fi; chmod -R u+w "$fixture"; rm -rf -- "$fixture"' EXIT
mkdir -p "$fixture/source files"
cp -- "$(command -v sleep)" "$fixture/source files/nitro"
cp -- "$(type -P true)" "$fixture/source files/sidecar"
prefix="$fixture/installed files"
# Upgrade the launcher from the legacy direct-to-editor symlink.
mkdir -p "$prefix/bin" "$prefix/lib/nitro"
ln -s "$prefix/lib/nitro/nitro" "$prefix/bin/nitro"
bash "$installer" "$fixture/source files/nitro" "$fixture/source files/sidecar" "$prefix"
[[ -x "$prefix/bin/nitro" && ! -L "$prefix/bin/nitro" ]]
cmp -- "$(dirname -- "$installer")/nitro-launcher.sh" "$prefix/bin/nitro"
[[ $(stat -c %a -- "$prefix/bin/nitro") == 755 ]]
[[ $(stat -c %a -- "$prefix/lib/nitro/nitro") == 755 ]]
[[ $(stat -c %a -- "$prefix/lib/nitro/sidecar") == 755 ]]
[[ $(stat -c %a -- "$prefix/lib/nitro/JetBrainsMonoNerdFont-OFL.txt") == 644 ]]
cmp -- "$(dirname -- "$installer")/../vendor/fonts/jetbrains-mono-nerd/OFL.txt" "$prefix/lib/nitro/JetBrainsMonoNerdFont-OFL.txt"
[[ $(stat -c %a -- "$prefix/share/applications/nitro.desktop") == 644 ]]

# An unchanged installation leaves executable inodes untouched.
initial_inode=$(stat -c %i -- "$prefix/lib/nitro/nitro")
launcher_inode=$(stat -c %i -- "$prefix/bin/nitro")
bash "$installer" "$fixture/source files/nitro" "$fixture/source files/sidecar" "$prefix"
[[ $(stat -c %i -- "$prefix/lib/nitro/nitro") == "$initial_inode" ]]
[[ $(stat -c %i -- "$prefix/bin/nitro") == "$launcher_inode" ]]

# Update an executing binary and verify both the old process and new launch.
"$prefix/bin/nitro" --foreground 30 &
running_pid=$!
for i in {1..100}; do
  [[ $(readlink -- "/proc/$running_pid/exe" 2>/dev/null || true) == "$prefix/lib/nitro/nitro" ]] && break
  sleep 0.01
done
[[ $(readlink -- "/proc/$running_pid/exe") == "$prefix/lib/nitro/nitro" ]]
cp -- "$(type -P true)" "$fixture/source files/nitro"
bash "$installer" "$fixture/source files/nitro" "$fixture/source files/sidecar" "$prefix"
kill -0 "$running_pid"
[[ $(stat -c %i -- "$prefix/lib/nitro/nitro") != "$initial_inode" ]]
"$prefix/bin/nitro" --foreground

# Invalid build inputs must fail before creating an installation prefix.
if bash "$installer" "$fixture/missing" "$fixture/source files/sidecar" "$fixture/invalid prefix" 2>/dev/null; then
  echo 'installer accepted a missing editor binary' >&2
  exit 1
fi
[[ ! -e "$fixture/invalid prefix" ]]

# Zig 0.17 resolves installation prefixes in the maker. Exercise the automatic
# install guard before input validation so staged builds need no system access.
bash "$installer" --if-default-prefix "$fixture/custom prefix" "$fixture/zig-out" \
  "$fixture/missing" "$fixture/missing" "$fixture/skipped custom"
[[ ! -e "$fixture/skipped custom" ]]
DESTDIR="$fixture/staging" bash "$installer" --if-default-prefix "$fixture/zig-out" "$fixture/zig-out" \
  "$fixture/missing" "$fixture/missing" "$fixture/skipped destdir"
[[ ! -e "$fixture/skipped destdir" ]]
# Automatic installs also refresh the installation `nitro` on PATH starts.
# Every automatic call puts a fixture `nitro` first on PATH, so the
# developer's real installation is never replaced by these fake binaries.
mkdir -p "$fixture/decoy bin"
printf '#!/bin/sh\n' > "$fixture/decoy bin/nitro"
chmod 755 "$fixture/decoy bin/nitro"
PATH="$fixture/decoy bin:$PATH" bash "$installer" --if-default-prefix "$fixture/zig-out" "$fixture/./zig-out" \
  "$fixture/source files/nitro" "$fixture/source files/sidecar" "$fixture/automatic install"
[[ -x "$fixture/automatic install/bin/nitro" ]]
user_prefix="$fixture/user prefix"
bash "$installer" "$(command -v sleep)" "$fixture/source files/sidecar" "$user_prefix"
PATH="$user_prefix/bin:$PATH" bash "$installer" --if-default-prefix "$fixture/zig-out" "$fixture/zig-out" \
  "$fixture/source files/nitro" "$fixture/source files/sidecar" "$fixture/automatic install"
cmp -- "$fixture/source files/nitro" "$user_prefix/lib/nitro/nitro"

if [[ $EUID -ne 0 ]]; then
  # Verify the privilege handoff without granting privileges. Cached installs
  # in read-only directories must not invoke sudo at all.
  mkdir -p "$fixture/mock bin"
  cat > "$fixture/mock bin/sudo" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$NITRO_INSTALL_SUDO_LOG"
exit 73
SH
  chmod 755 "$fixture/mock bin/sudo"
  for directory in "$prefix" "$prefix/bin" "$prefix/lib" "$prefix/lib/nitro" "$prefix/share" "$prefix/share/applications"; do
    chmod a-w "$directory"
  done
  export NITRO_INSTALL_SUDO_LOG="$fixture/sudo args"
  PATH="$fixture/mock bin:$PATH" bash "$installer" "$fixture/source files/nitro" "$fixture/source files/sidecar" "$prefix"
  [[ ! -e "$NITRO_INSTALL_SUDO_LOG" ]]
  cp -- "$(command -v sleep)" "$fixture/source files/nitro"
  status=0
  PATH="$fixture/mock bin:$PATH" bash "$installer" "$fixture/source files/nitro" "$fixture/source files/sidecar" "$prefix" 2>/dev/null || status=$?
  [[ $status == 73 ]]
  mapfile -t sudo_args < "$NITRO_INSTALL_SUDO_LOG"
  [[ ${sudo_args[0]} == -- && ${sudo_args[1]} == bash && ${sudo_args[2]} == "$installer" ]]
  [[ ${sudo_args[3]} == "$fixture/source files/nitro" && ${sudo_args[4]} == "$fixture/source files/sidecar" && ${sudo_args[5]} == "$prefix" ]]
  "$prefix/bin/nitro" --foreground
fi
python3 "$(dirname -- "$installer")/test-launcher.py"
python3 "$(dirname -- "$installer")/visual/test-routing.py"
echo 'System installer checks passed (paths with spaces, modes, repeat builds, running upgrades, legacy launchers, detached launches, invalid inputs, custom prefixes, DESTDIR, PATH-active installs, privilege handoff).'
