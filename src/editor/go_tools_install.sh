#!/usr/bin/env bash
# Shared by the distro provisioners and the editor's background worker.
set -euo pipefail

readonly ROOT="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/go"
readonly BIN="$ROOT/bin"
readonly USER_BIN="${XDG_BIN_HOME:-$HOME/.local/bin}"
readonly GO_VERSION=1.27.3
# name|module package at an immutable version. Existing tools are retained.
readonly TOOLS=(
  'gopls|golang.org/x/tools/gopls@v0.24.0'
  'godoc|golang.org/x/tools/cmd/godoc@v0.1.0-deprecated'
  'pkgsite|golang.org/x/pkgsite/cmd/pkgsite@v0.6.0'
  'goimports|golang.org/x/tools/cmd/goimports@v0.52.0'
  'gofumpt|mvdan.cc/gofumpt@v0.12.0'
  'dlv|github.com/go-delve/delve/cmd/dlv@v1.27.2'
  'staticcheck|honnef.co/go/tools/cmd/staticcheck@v0.8.2'
  'govulncheck|golang.org/x/vuln/cmd/govulncheck@v1.9.0'
  'gotests|github.com/cweill/gotests/gotests@v1.9.0'
  'gotestsum|gotest.tools/gotestsum@v1.13.0'
  'gomodifytags|github.com/fatih/gomodifytags@v1.17.0'
  'impl|github.com/josharian/impl@v1.5.0'
  'goplay|github.com/haya14busa/goplay/cmd/goplay@v1.0.0'
  'stringer|golang.org/x/tools/cmd/stringer@v0.52.0'
  'callgraph|golang.org/x/tools/cmd/callgraph@v0.52.0'
  'deadcode|golang.org/x/tools/cmd/deadcode@v0.52.0'
  'gonew|golang.org/x/tools/cmd/gonew@v0.52.0'
  'gotype|golang.org/x/tools/cmd/gotype@v0.52.0'
  'goyacc|golang.org/x/tools/cmd/goyacc@v0.52.0'
  'bundle|golang.org/x/tools/cmd/bundle@v0.52.0'
  'fiximports|golang.org/x/tools/cmd/fiximports@v0.52.0'
  'benchstat|golang.org/x/perf/cmd/benchstat@v0.0.0-20261009192801-be2c69fb417e'
  'stress|golang.org/x/tools/cmd/stress@v0.52.0'
  'air|github.com/air-verse/air@v1.67.4'
)

check=0 lsp_only=0
for argument in "$@"; do
  case "$argument" in
    --check) check=1 ;;
    --lsp) lsp_only=1 ;;
    --help|-h) printf 'usage: install.sh [--check] [--lsp]\n'; exit 0 ;;
    *) printf 'unknown option: %s\n' "$argument" >&2; exit 2 ;;
  esac
done

find_tool() {
  local name=$1 candidate
  for candidate in "$BIN/$name" "$USER_BIN/$name"; do
    if [[ -x "$candidate" ]]; then printf '%s\n' "$candidate"; return; fi
  done
  command -v "$name" 2>/dev/null
}

check_tools() {
  local name entry path failed=0
  for name in go gofmt; do
    if path=$(find_tool "$name"); then printf '[ok] %s %s\n' "$name" "$path";
    else printf '[missing] %s\n' "$name"; failed=1; fi
  done
  for entry in "${TOOLS[@]}"; do
    name=${entry%%|*}
    if (( lsp_only )) && [[ $name != gopls ]]; then continue; fi
    if path=$(find_tool "$name"); then printf '[ok] %s %s\n' "$name" "$path";
    else printf '[missing] %s\n' "$name"; failed=1; fi
  done
  return "$failed"
}
if (( check )); then check_tools; exit; fi

mkdir -p -- "$BIN" "$USER_BIN"
# All Nitro processes and command-line setup share the same installation lock.
exec 9>"$ROOT/install.lock"
flock 9
work=$(mktemp -d "$ROOT/.install.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

expose_tool() {
  local name=$1 source=$2 existing
  if [[ $source != "$BIN/$name" ]]; then
    ln -s -- "$source" "$work/$name-link"
    mv -fT -- "$work/$name-link" "$BIN/$name"
  fi
  # Never replace an existing user command, including a dangling symlink.
  existing=$(command -v "$name" 2>/dev/null || true)
  if [[ ! -e "$USER_BIN/$name" && ! -L "$USER_BIN/$name" ]] && [[ -z $existing || $existing == "$BIN/$name" ]]; then
    ln -s -- "$BIN/$name" "$USER_BIN/$name" 2>/dev/null || [[ -e "$USER_BIN/$name" || -L "$USER_BIN/$name" ]]
  fi
}

if ! go_binary=$(find_tool go); then
  case "$(uname -m)" in
    x86_64) arch=amd64; checksum=65efbc80fdc1fa2cd2631cad5b481777a68e8725f34e89f50fc6ac714e379b40 ;;
    aarch64) arch=arm64; checksum=a06e99309dbcbdca1a8ccd2282c3ee146e55930886e26b4f1193269587165f49 ;;
    *) printf 'Unsupported Go bootstrap architecture: %s\n' "$(uname -m)" >&2; exit 1 ;;
  esac
  printf 'Installing Go %s toolchain…\n' "$GO_VERSION"
  curl --fail --location --silent --show-error --connect-timeout 15 --max-time 300 --retry 2 \
    "https://go.dev/dl/go${GO_VERSION}.linux-${arch}.tar.gz" -o "$work/go.tar.gz"
  printf '%s  %s\n' "$checksum" "$work/go.tar.gz" | sha256sum -c -
  tar -xzf "$work/go.tar.gz" -C "$work"
  if [[ ! -d "$ROOT/go$GO_VERSION" ]]; then mv -- "$work/go" "$ROOT/go$GO_VERSION"; fi
  go_binary="$ROOT/go$GO_VERSION/bin/go"
fi
expose_tool go "$go_binary"
if ! gofmt_binary=$(find_tool gofmt); then
  go_root=$(GOTOOLCHAIN=local "$go_binary" env GOROOT)
  gofmt_binary="$go_root/bin/gofmt"
fi
[[ -x $gofmt_binary ]] || { printf 'Go installation is missing gofmt\n' >&2; exit 1; }
expose_tool gofmt "$gofmt_binary"
export PATH="$BIN:$PATH"
# Install independently of the open project's workspace, vendoring, target and
# build flags. Keep its proxy/private-module settings and checksum database.
unset GOOS GOARCH GOROOT
export GOWORK=off GOFLAGS= GOTOOLCHAIN=auto
cd "$work"
failed=0
for entry in "${TOOLS[@]}"; do
  name=${entry%%|*}; package=${entry#*|}
  if (( lsp_only )) && [[ $name != gopls ]]; then continue; fi
  if path=$(find_tool "$name"); then
    expose_tool "$name" "$path"
    printf '[ok] %s %s\n' "$name" "$path"
    continue
  fi
  printf 'Installing %s (%s)…\n' "$name" "$package"
  # Build to a staging directory, then rename; a running server keeps its inode.
  if GOBIN="$work" timeout --foreground --signal=TERM --kill-after=5s 600s "$go_binary" install "$package"; then
    mv -fT -- "$work/$name" "$BIN/$name"
    expose_tool "$name" "$BIN/$name"
  else
    printf '[failed] %s; rerun tools/go/install.sh to retry\n' "$name" >&2
    failed=1
  fi
done
exit "$failed"
