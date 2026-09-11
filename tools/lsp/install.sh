#!/usr/bin/env bash
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly DESTINATION="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/lsp"
readonly BIN_DIR="$DESTINATION/node_modules/.bin"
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
  return "$failed"
}

if (( check_only )); then
  check_servers
  exit
fi

command -v npm >/dev/null 2>&1 || {
  printf 'npm is required to install Nitro language servers\n' >&2
  exit 1
}
mkdir -p "$DESTINATION"
install -m 644 "$SCRIPT_DIR/package.json" "$SCRIPT_DIR/package-lock.json" "$DESTINATION/"
npm ci --prefix "$DESTINATION" --ignore-scripts --no-audit --no-fund
check_servers
printf 'Language servers installed in %s. Restart nitro to use them.\n' "$DESTINATION"
