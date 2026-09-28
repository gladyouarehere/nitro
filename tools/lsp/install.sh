#!/usr/bin/env bash
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly DESTINATION="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/lsp"
readonly BIN_DIR="$DESTINATION/node_modules/.bin"
readonly ZLS_VERSION='0.16.0'
readonly ZLS_URL="https://github.com/zigtools/zls/releases/download/${ZLS_VERSION}/zls-x86_64-linux.tar.xz"
readonly ZLS_SHA256='ded6d562a0b86ee878b1ddf70ffab2797ce3cdca3b02d6077548f9d56dff96b6'
readonly ZLS_BINARY="$DESTINATION/zls-$ZLS_VERSION"
readonly -a SERVERS=(
  bash-language-server
  pyright-langserver
  typescript-language-server
  vscode-css-language-server
  vscode-html-language-server
  vscode-json-language-server
  yaml-language-server
)

check_only=0
for argument in "$@"; do
  case "$argument" in
    --check) check_only=1 ;;
    --help|-h) printf 'usage: %s [--check]\n' "$0"; exit 0 ;;
    *) printf 'unknown option: %s\n' "$argument" >&2; exit 2 ;;
  esac
done

check_servers() {
  local failed=0 server
  for server in "${SERVERS[@]}"; do
    if [[ -x "$BIN_DIR/$server" ]]; then
      printf '  [ok]      managed %-32s %s\n' "$server" "$BIN_DIR/$server"
    else
      printf '  [missing] managed %s\n' "$server" >&2
      failed=1
    fi
  done
  if [[ -x "$BIN_DIR/zls" && $("$BIN_DIR/zls" --version 2>/dev/null) == "$ZLS_VERSION" ]]; then
    printf '  [ok]      managed %-32s %s\n' "zls $ZLS_VERSION" "$BIN_DIR/zls"
  else
    printf '  [missing] managed zls %s\n' "$ZLS_VERSION" >&2
    failed=1
  fi
  return "$failed"
}

if (( check_only )); then
  check_servers
  exit
fi

for required in npm curl sha256sum tar install; do
  command -v "$required" >/dev/null 2>&1 || {
    printf '%s is required to install Nitro language servers\n' "$required" >&2
    exit 1
  }
done
mkdir -p "$DESTINATION"
install -m 644 "$SCRIPT_DIR/package.json" "$SCRIPT_DIR/package-lock.json" "$DESTINATION/"
npm ci --prefix "$DESTINATION" --ignore-scripts --no-audit --no-fund
if [[ ! -x "$ZLS_BINARY" ]] || [[ $("$ZLS_BINARY" --version 2>/dev/null) != "$ZLS_VERSION" ]]; then
  archive=$(mktemp)
  extract_dir=$(mktemp -d)
  trap 'rm -f "$archive"; rm -rf "$extract_dir"' EXIT
  curl -fLsS -o "$archive" "$ZLS_URL"
  printf '%s  %s\n' "$ZLS_SHA256" "$archive" | sha256sum -c -
  tar -xJf "$archive" -C "$extract_dir" zls
  install -m 755 "$extract_dir/zls" "$ZLS_BINARY"
fi
ln -sfn "$ZLS_BINARY" "$BIN_DIR/zls"
check_servers
printf 'Language servers installed in %s. Restart nitro to use them.\n' "$DESTINATION"
