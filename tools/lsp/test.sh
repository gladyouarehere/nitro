#!/usr/bin/env bash
# Runs every configured language server through nitro's own LSP client:
# spawn, initialize, didOpen, then a real feature response, then teardown.
# A server that is not installed is reported as SKIP unless --strict.
set -uo pipefail
cd "$(dirname "$0")/../.."

strict=0
for argument in "$@"; do
  case "$argument" in
    --download) npm ci --prefix tools/lsp --ignore-scripts --no-audit --no-fund || exit 1 ;;
    --strict) strict=1 ;;
    *) printf 'usage: %s [--download] [--strict]\n' "$0" >&2; exit 2 ;;
  esac
done

managed_bin="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/lsp/node_modules/.bin"
export PATH="$PWD/tools/lsp/node_modules/.bin:$managed_bin:$PATH"
zig build -Doptimize=ReleaseFast -Dsystem-install=false || exit 1

# fixture : server binary the language table asks for : feature to verify.
checks=(
  "bad.py:pyright-langserver:diagnostics"
  "python_advanced.py:pyright-langserver:hover"
  "python_diagnostics.py:pyright-langserver:diagnostics"
  "python_syntax_errors.py:pyright-langserver:diagnostics"
  "bad.ts:typescript-language-server:diagnostics"
  "bad.tsx:typescript-language-server:diagnostics"
  "bad.js:typescript-language-server:diagnostics"
  "bad.jsx:typescript-language-server:diagnostics"
  "bad.json:vscode-json-language-server:diagnostics"
  "bad.jsonc:vscode-json-language-server:diagnostics"
  "bad.css:vscode-css-language-server:diagnostics"
  "bad.scss:vscode-css-language-server:diagnostics"
  "bad.less:vscode-css-language-server:diagnostics"
  "bad.yaml:yaml-language-server:diagnostics"
  "sample.html:vscode-html-language-server:hover"
  "bad.c:clangd:diagnostics"
  "bad.cpp:clangd:diagnostics"
  "bad.zig:zls:diagnostics"
  "bad.rs:rust-analyzer:diagnostics"
  "go/bad.go:gopls:diagnostics"
  "bad.lua:lua-language-server:diagnostics"
)
# bash-language-server only lints through shellcheck; without it, hover is the
# strongest thing the server can still be held to.
if command -v shellcheck >/dev/null 2>&1; then
  checks+=("bad.sh:bash-language-server:diagnostics")
else
  checks+=("bad.sh:bash-language-server:hover")
fi

passed=0 failed=0 skipped=0 failures=()
for check in "${checks[@]}"; do
  IFS=: read -r fixture server feature <<<"$check"
  unavailable=0
  unavailable_reason=""
  if ! command -v "$server" >/dev/null 2>&1; then
    unavailable=1
    unavailable_reason="$server is not installed"
  # Arch's rust-analyzer launcher can be present while its selected Rust
  # toolchain is absent.  Treat that the same as any other unavailable server
  # instead of reporting a misleading editor/LSP failure.
  elif [[ "$server" == rust-analyzer ]] && ! timeout 3s "$server" --version >/dev/null 2>&1; then
    unavailable=1
    unavailable_reason="$server is installed but its Rust toolchain is unavailable"
  fi
  if (( unavailable )); then
    if (( strict )); then
      printf 'FAIL %-12s %s\n' "$fixture" "$unavailable_reason"
      failures+=("$fixture ($unavailable_reason)"); failed=$((failed + 1))
    else
      printf 'SKIP %-12s %s\n' "$fixture" "$unavailable_reason"
      skipped=$((skipped + 1))
    fi
    continue
  fi
  output=$(./zig-out/bin/nitro lsp-check "tools/lsp/fixtures/$fixture" "$feature" 2>&1)
  if printf '%s' "$output" | grep -q '^PASS '; then
    printf '%s\n' "$output" | grep '^PASS '
    passed=$((passed + 1))
  else
    printf 'FAIL %-12s (%s, %s)\n' "$fixture" "$server" "$feature"
    printf '%s\n' "$output" | tail -5 | sed 's/^/     /'
    failures+=("$fixture ($server)"); failed=$((failed + 1))
  fi
done

printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
if (( failed )); then
  printf 'failing: %s\n' "${failures[*]}"
  exit 1
fi
