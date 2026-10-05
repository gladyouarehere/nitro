#!/usr/bin/env bash
# Complete Fedora's language tooling without another editor or third-party RPM
# repository. RPM grammar sources and their matching queries stay together.
set -euo pipefail

readonly DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nitro"
readonly GRAMMAR_DIR="$DATA_DIR/tree-sitter"
readonly SERVER_BIN="$DATA_DIR/lsp/node_modules/.bin"
readonly LUA_VERSION='3.19.1'
readonly LUA_PREFIX="$DATA_DIR/lsp/lua-language-server-$LUA_VERSION"
readonly LUA_URL="https://github.com/LuaLS/lua-language-server/releases/download/$LUA_VERSION/lua-language-server-$LUA_VERSION-linux-x64.tar.gz"
readonly LUA_SHA256='e9235d2d72ef55bc41cf8c99cda2ed64777682024b4bb81f5dea425060c5cbb8'
readonly MARKDOWN_VERSION='0.5.3'
readonly MARKDOWN_URL="https://github.com/tree-sitter-grammars/tree-sitter-markdown/releases/download/v$MARKDOWN_VERSION/tree-sitter-markdown.tar.gz"
readonly MARKDOWN_SHA256='22e40c51810e64c6bf073f0147f3abc167473206789e6dcbed4ba198ff3ca119'
readonly -a RPM_GRAMMARS=(bash javascript lua rust)

check_only=0
for arg in "$@"; do
  case "$arg" in
    --check) check_only=1 ;;
    --help|-h) printf 'usage: %s [--check]\n' "$0"; exit 0 ;;
    *) printf 'unknown option: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

grammar_ok() {
  [[ -r "$GRAMMAR_DIR/libtree-sitter-$1.so" &&
     -r "$GRAMMAR_DIR/queries/$1/highlights.scm" &&
     -r "$GRAMMAR_DIR/$1.version" && $(<"$GRAMMAR_DIR/$1.version") == "$2" ]]
}
lua_ok() {
  [[ -x "$LUA_PREFIX/bin/lua-language-server" ]] &&
    [[ $("$LUA_PREFIX/bin/lua-language-server" --version 2>/dev/null) == "$LUA_VERSION" ]]
}
fail=0
if (( check_only )); then
  if lua_ok && [[ -x "$SERVER_BIN/lua-language-server" ]]; then
    printf '  [ok]      managed Lua language server %s\n' "$LUA_VERSION"
  else
    printf '  [missing] managed Lua language server %s\n' "$LUA_VERSION"
    fail=1
  fi
  for name in "${RPM_GRAMMARS[@]}" markdown; do
    if [[ $name == markdown ]]; then
      version="$MARKDOWN_VERSION:$MARKDOWN_SHA256"
    else
      version=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "rust-tree-sitter-$name-devel" 2>/dev/null) || version=missing
    fi
    if [[ $version != missing ]] && grammar_ok "$name" "$version"; then
      printf '  [ok]      managed tree-sitter %s\n' "$name"
    else
      printf '  [missing] managed tree-sitter %s\n' "$name"
      fail=1
    fi
  done
  exit "$fail"
fi

for tool in rpm clang curl sha256sum tar install; do
  command -v "$tool" >/dev/null || { printf '%s is required\n' "$tool" >&2; exit 1; }
done
support_tmp=$(mktemp -d)
trap 'rm -rf "$support_tmp"' EXIT
mkdir -p "$GRAMMAR_DIR" "$SERVER_BIN"

download() {
  curl -fLsS -o "$3" "$1"
  printf '%s  %s\n' "$2" "$3" | sha256sum -c -
}
build_grammar() {
  local name=$1 source_dir=$2 version=$3
  local -a sources=("$source_dir/src/parser.c")
  if grammar_ok "$name" "$version"; then
    printf 'tree-sitter %s is current.\n' "$name"
    return
  fi
  [[ ! -f "$source_dir/src/scanner.c" ]] || sources+=("$source_dir/src/scanner.c")
  printf 'Building tree-sitter %s...\n' "$name"
  clang -shared -fPIC -O2 -I "$source_dir/src" "${sources[@]}" -o "$support_tmp/$name.so"
  mkdir -p "$GRAMMAR_DIR/queries/$name"
  install -m 644 "$support_tmp/$name.so" "$GRAMMAR_DIR/libtree-sitter-$name.so"
  install -m 644 "$source_dir/queries/highlights.scm" "$GRAMMAR_DIR/queries/$name/highlights.scm"
  printf '%s\n' "$version" > "$GRAMMAR_DIR/$name.version"
}
for name in "${RPM_GRAMMARS[@]}"; do
  pkg="rust-tree-sitter-$name-devel"
  version=$(rpm -q --qf '%{VERSION}-%{RELEASE}' "$pkg")
  mapfile -t parsers < <(rpm -ql "$pkg" | awk '/\/src\/parser\.c$/')
  (( ${#parsers[@]} == 1 )) || { printf 'expected one parser.c in %s\n' "$pkg" >&2; exit 1; }
  build_grammar "$name" "${parsers[0]%/src/parser.c}" "$version"
done

version="$MARKDOWN_VERSION:$MARKDOWN_SHA256"
if ! grammar_ok markdown "$version"; then
  download "$MARKDOWN_URL" "$MARKDOWN_SHA256" "$support_tmp/markdown.tar.gz"
  mkdir "$support_tmp/markdown"
  tar -xzf "$support_tmp/markdown.tar.gz" -C "$support_tmp/markdown"
  build_grammar markdown "$support_tmp/markdown/tree-sitter-markdown" "$version"
fi

if ! lua_ok; then
  download "$LUA_URL" "$LUA_SHA256" "$support_tmp/lua.tar.gz"
  mkdir -p "$LUA_PREFIX"
  tar -xzf "$support_tmp/lua.tar.gz" -C "$LUA_PREFIX"
fi
# Use a launcher so the server finds the scripts beside its real executable.
# Bash %q safely preserves spaces/metacharacters in XDG_DATA_HOME.
printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$LUA_PREFIX/bin/lua-language-server" > "$support_tmp/lua-language-server"
install -m 755 "$support_tmp/lua-language-server" "$SERVER_BIN/lua-language-server"
lua_ok
printf 'Fedora language support installed in %s.\n' "$DATA_DIR"
