#!/usr/bin/env bash
# Install the non-repository language runtimes used by Nitro's Scheme and
# Clojure integrations, plus the Zig tree-sitter grammar no distribution
# packages. Every archive is an immutable upstream release asset and is
# rejected unless its recorded SHA-256 matches.
set -euo pipefail

readonly BB_VERSION='1.13.220'
readonly BB_ARCHIVE="babashka-${BB_VERSION}-linux-amd64-static.tar.gz"
readonly BB_URL="https://github.com/babashka/babashka/releases/download/v${BB_VERSION}/${BB_ARCHIVE}"
readonly BB_SHA256='eb3edd128276f0b6fbdefcb18dc7d42652a95ea409a81b34f08e36b8ac3cbc3c'

readonly CHEZ_VERSION='10.4.1'
readonly CHEZ_ARCHIVE="csv${CHEZ_VERSION}.tar.gz"
readonly CHEZ_URL="https://github.com/cisco/ChezScheme/releases/download/v${CHEZ_VERSION}/${CHEZ_ARCHIVE}"
readonly CHEZ_SHA256='2e74952db7bc177f0c3602e2217a341ba677d733eec4cd7726418c3a4e1ef308'

readonly DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/languages"
# The editor embeds this same grammar installer for the first .zig open.
readonly ZIG_GRAMMAR_INSTALLER="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/../../src/editor/zig_grammar_install.sh"
readonly BIN_DIR="$DATA_DIR/bin"
readonly CHEZ_PREFIX="$DATA_DIR/chez-$CHEZ_VERSION"

check_only=0
for argument in "$@"; do
  case "$argument" in
    --check) check_only=1 ;;
    --help|-h) printf 'usage: %s [--check]\n' "$0"; exit 0 ;;
    *) printf 'unknown option: %s\n' "$argument" >&2; exit 2 ;;
  esac
done

bb_ok() {
  [[ -x "$BIN_DIR/bb" ]] && "$BIN_DIR/bb" --version 2>&1 | grep -Fq "$BB_VERSION"
}

chez_ok() {
  [[ -x "$BIN_DIR/scheme" ]] && "$BIN_DIR/scheme" --version 2>&1 | grep -Fq "$CHEZ_VERSION"
}

check_runtimes() {
  local failed=0
  bash "$ZIG_GRAMMAR_INSTALLER" --check || failed=1
  if bb_ok; then
    printf '  [ok]      managed %-32s %s\n' "Babashka $BB_VERSION" "$BIN_DIR/bb"
  else
    printf '  [missing] managed Babashka %s\n' "$BB_VERSION" >&2
    failed=1
  fi
  if chez_ok; then
    printf '  [ok]      managed %-32s %s\n' "Chez Scheme $CHEZ_VERSION" "$BIN_DIR/scheme"
  else
    printf '  [missing] managed Chez Scheme %s\n' "$CHEZ_VERSION" >&2
    failed=1
  fi
  return "$failed"
}

if (( check_only )); then
  check_runtimes
  exit
fi

for required in curl sha256sum tar install make clang; do
  command -v "$required" >/dev/null 2>&1 || {
    printf '%s is required to install Nitro language runtimes\n' "$required" >&2
    exit 1
  }
done

mkdir -p "$BIN_DIR"
runtime_tmp=$(mktemp -d)
trap 'rm -rf "$runtime_tmp"' EXIT

if bb_ok; then
  printf 'Babashka %s is already installed in %s.\n' "$BB_VERSION" "$BIN_DIR"
else
  printf 'Downloading Babashka %s...\n' "$BB_VERSION"
  curl -SLf --progress-bar -o "$runtime_tmp/$BB_ARCHIVE" "$BB_URL"
  printf '%s  %s\n' "$BB_SHA256" "$runtime_tmp/$BB_ARCHIVE" | sha256sum -c -
  tar -xzf "$runtime_tmp/$BB_ARCHIVE" -C "$runtime_tmp" bb
  install -m 755 "$runtime_tmp/bb" "$BIN_DIR/bb"
fi

if chez_ok; then
  printf 'Chez Scheme %s is already installed in %s.\n' "$CHEZ_VERSION" "$BIN_DIR"
else
  printf 'Downloading and building Chez Scheme %s...\n' "$CHEZ_VERSION"
  curl -SLf --progress-bar -o "$runtime_tmp/$CHEZ_ARCHIVE" "$CHEZ_URL"
  printf '%s  %s\n' "$CHEZ_SHA256" "$runtime_tmp/$CHEZ_ARCHIVE" | sha256sum -c -
  tar -xzf "$runtime_tmp/$CHEZ_ARCHIVE" -C "$runtime_tmp"
  (
    cd "$runtime_tmp/csv$CHEZ_VERSION"
    ./configure --threads --disable-x11 --disable-curses --installprefix="$CHEZ_PREFIX" CC=clang
    make -s -j"${NITRO_BUILD_JOBS:-2}"
    make -s install
  )
  ln -sfn "$CHEZ_PREFIX/bin/scheme" "$BIN_DIR/scheme"
  ln -sfn "$CHEZ_PREFIX/bin/petite" "$BIN_DIR/petite"
fi

bash "$ZIG_GRAMMAR_INSTALLER"

check_runtimes
printf 'Language runtimes installed in %s.\n' "$DATA_DIR"
