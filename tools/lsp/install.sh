#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
destination="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/lsp"
mkdir -p "$destination"
install -m 644 package.json package-lock.json "$destination/"
npm ci --prefix "$destination" --ignore-scripts --no-audit --no-fund
printf 'Language servers installed in %s. Restart nitro to use them.\n' "$destination"
