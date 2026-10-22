#!/usr/bin/env bash
# Python-only integration gate: real Pyright diagnostics/hover plus the real
# Nitro save path running Ruff (or Black as the documented fallback).
set -uo pipefail
cd "$(dirname "$0")/../.."

strict=0
for argument in "$@"; do
  case "$argument" in
    --download)
      npm ci --prefix tools/lsp --ignore-scripts --no-audit --no-fund || exit 1
      ;;
    --strict) strict=1 ;;
    *)
      printf 'usage: %s [--download] [--strict]\n' "$0" >&2
      exit 2
      ;;
  esac
done

managed_bin="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/lsp/node_modules/.bin"
export PATH="$PWD/tools/lsp/node_modules/.bin:$managed_bin:$PATH"

test_dir=$(mktemp -d /tmp/nitro-python-test-suite.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
zig build -Doptimize=ReleaseFast -Dsystem-install=false \
  --cache-dir "$test_dir/zig-local" \
  --global-cache-dir "$test_dir/zig-global" || exit 1

passed=0
failed=0
skipped=0
failures=()

run_lsp_check() {
  local fixture=$1
  local feature=$2
  local output
  if ! output=$(./zig-out/bin/nitro lsp-check "tools/lsp/fixtures/$fixture" "$feature" 2>&1); then
    printf 'FAIL %-24s (%s)\n' "$fixture" "$feature"
    printf '%s\n' "$output" | tail -8 | sed 's/^/     /'
    failures+=("$fixture ($feature)")
    failed=$((failed + 1))
    return
  fi
  if ! printf '%s\n' "$output" | grep -q '^PASS '; then
    printf 'FAIL %-24s (%s)\n' "$fixture" "$feature"
    printf '%s\n' "$output" | tail -8 | sed 's/^/     /'
    failures+=("$fixture ($feature)")
    failed=$((failed + 1))
    return
  fi
  printf 'PASS %-24s %s\n' "$fixture" "$feature"
  passed=$((passed + 1))
}

if ! command -v pyright-langserver >/dev/null 2>&1; then
  if (( strict )); then
    printf 'FAIL Python LSP: pyright-langserver is not installed\n'
    failures+=("pyright-langserver missing")
    failed=$((failed + 1))
  else
    printf 'SKIP Python LSP: pyright-langserver is not installed\n'
    skipped=$((skipped + 1))
  fi
else
  # One valid file exercises decorators, protocols, TypedDicts, overloads,
  # async generators, comprehensions, pattern matching, and UTF-8-safe source
  # positions while asking the real client for hover.
  run_lsp_check python_advanced.py hover
  # This file is syntactically valid but contains a wrong return type and an
  # undefined name: parser-only fixtures would miss both semantic failures.
  run_lsp_check python_diagnostics.py diagnostics
  # Missing colons must produce parser diagnostics, and are also the case in
  # which format-on-save must visibly report that it preserved the buffer.
  run_lsp_check python_syntax_errors.py diagnostics
fi

formatter_available=0
if command -v ruff >/dev/null 2>&1 || command -v black >/dev/null 2>&1; then
  formatter_available=1
fi
if (( ! formatter_available )); then
  if (( strict )); then
    printf 'FAIL Python format: neither ruff nor black is installed\n'
    failures+=("Python formatter missing")
    failed=$((failed + 1))
  else
    printf 'SKIP Python format: neither ruff nor black is installed\n'
    skipped=$((skipped + 1))
  fi
else
  cp tools/lsp/fixtures/python_format.py "$test_dir/format.py"
  format_log="$test_dir/nitro.log"
  if ./zig-out/bin/nitro run --no-session --frames 120 --file "$test_dir/format.py" --save-frame 40 >"$format_log" 2>&1 &&
    cmp -s "$test_dir/format.py" tools/lsp/fixtures/python_format.expected.py; then
    printf 'PASS %-24s explicit save via Nitro + formatter\n' python_format.py
    passed=$((passed + 1))
  else
    printf 'FAIL %-24s explicit save via Nitro + formatter\n' python_format.py
    if [[ -f "$test_dir/format.py" ]]; then
      diff -u tools/lsp/fixtures/python_format.expected.py "$test_dir/format.py" | tail -40 | sed 's/^/     /' || true
    fi
    tail -8 "$format_log" | sed 's/^/     /'
    failures+=("python_format.py (formatter)")
    failed=$((failed + 1))
  fi
fi

printf '\n%d passed, %d failed, %d skipped\n' "$passed" "$failed" "$skipped"
if (( failed )); then
  printf 'failing: %s\n' "${failures[*]}"
  exit 1
fi
