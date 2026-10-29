#!/usr/bin/env bash
# Build the Zig tree-sitter grammar into Nitro's managed grammar directory.
# No distribution packages it. The editor embeds this exact script and runs it
# in the background on the first .zig open; tools/languages/install.sh runs it
# during setup. The upstream release archive is rejected unless its recorded
# SHA-256 matches.
#   --check   report whether the pinned grammar is installed; no downloads
set -euo pipefail

readonly VERSION='1.1.2'
readonly URL="https://github.com/tree-sitter-grammars/tree-sitter-zig/releases/download/v${VERSION}/tree-sitter-zig.tar.xz"
readonly SHA256='80cbc2cae284b539930f9958003f8f28d4c056ddc3bed912f61bf64e7d6fd680'
# The editor's managed grammar location (src/extensions/languages.lua).
readonly GRAMMAR_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nitro/tree-sitter"

installed() {
  [[ -r "$GRAMMAR_DIR/libtree-sitter-zig.so" &&
     -r "$GRAMMAR_DIR/queries/zig/highlights.scm" &&
     -r "$GRAMMAR_DIR/zig.version" &&
     $(<"$GRAMMAR_DIR/zig.version") == "$VERSION:$SHA256" ]]
}

if [[ ${1:-} == --check ]]; then
  if installed; then
    printf '  [ok]      managed %-32s %s\n' "tree-sitter-zig $VERSION" "$GRAMMAR_DIR/libtree-sitter-zig.so"
    exit 0
  fi
  printf '  [missing] managed tree-sitter-zig %s\n' "$VERSION" >&2
  exit 1
fi
if installed; then
  printf 'tree-sitter-zig %s is already installed in %s.\n' "$VERSION" "$GRAMMAR_DIR"
  exit 0
fi

compiler=
for candidate in "${CC:-}" clang cc gcc; do
  if [[ -n $candidate ]] && command -v "$candidate" >/dev/null 2>&1; then
    compiler=$candidate
    break
  fi
done
[[ -n $compiler ]] || { printf 'a C compiler (clang, cc or gcc) is required\n' >&2; exit 1; }
for required in curl sha256sum tar xz install; do
  command -v "$required" >/dev/null 2>&1 || { printf '%s is required\n' "$required" >&2; exit 1; }
done

work=$(mktemp -d)
mkdir -p "$GRAMMAR_DIR/queries/zig"
# The editor shows these stages (1 download, 2 verify, 3 compile, 4 install)
# as a progress card while the first .zig file waits for its grammar.
readonly STAGE_FILE="$GRAMMAR_DIR/.zig-install-stage"
stage() { printf '%s\n' "$1" > "$STAGE_FILE"; }
trap 'rm -rf "$work"; rm -f "$STAGE_FILE"' EXIT
printf 'Downloading and building tree-sitter-zig %s...\n' "$VERSION"
stage 1
curl -fLsS -o "$work/tree-sitter-zig.tar.xz" "$URL"
stage 2
printf '%s  %s\n' "$SHA256" "$work/tree-sitter-zig.tar.xz" | sha256sum -c -
mkdir "$work/src"
tar -xJf "$work/tree-sitter-zig.tar.xz" -C "$work/src"
stage 3
"$compiler" -shared -fPIC -O2 -I "$work/src/src" "$work/src/src/parser.c" -o "$work/libtree-sitter-zig.so"
stage 4
# The editor reads the query first and only then loads the library, so the
# library lands before the query and the version marker last, each by atomic
# rename: a concurrent editor never loads a half-written grammar.
install -m 644 "$work/libtree-sitter-zig.so" "$GRAMMAR_DIR/.libtree-sitter-zig.so.tmp"
mv -f "$GRAMMAR_DIR/.libtree-sitter-zig.so.tmp" "$GRAMMAR_DIR/libtree-sitter-zig.so"
install -m 644 "$work/src/queries/highlights.scm" "$GRAMMAR_DIR/queries/zig/.highlights.scm.tmp"
mv -f "$GRAMMAR_DIR/queries/zig/.highlights.scm.tmp" "$GRAMMAR_DIR/queries/zig/highlights.scm"
printf '%s:%s\n' "$VERSION" "$SHA256" > "$GRAMMAR_DIR/.zig.version.tmp"
mv -f "$GRAMMAR_DIR/.zig.version.tmp" "$GRAMMAR_DIR/zig.version"
printf 'tree-sitter-zig %s installed in %s.\n' "$VERSION" "$GRAMMAR_DIR"
