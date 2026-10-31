#!/usr/bin/env bash
# Complete Debian's language tooling without another editor or third-party
# repository. Debian packages no reusable grammar libraries, so pinned upstream
# parser sources are compiled into Nitro's managed tree-sitter directory.
set -euo pipefail

readonly DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nitro"
readonly GRAMMAR_DIR="$DATA_DIR/tree-sitter"
readonly SERVER_BIN="$DATA_DIR/lsp/node_modules/.bin"
readonly LUA_VERSION='3.19.1'
readonly LUA_PREFIX="$DATA_DIR/lsp/lua-language-server-$LUA_VERSION"
readonly LUA_URL="https://github.com/LuaLS/lua-language-server/releases/download/$LUA_VERSION/lua-language-server-$LUA_VERSION-linux-x64.tar.gz"
readonly LUA_SHA256='e9235d2d72ef55bc41cf8c99cda2ed64777682024b4bb81f5dea425060c5cbb8'

# name|version|sha256|url|source directory inside the archive
readonly -a GRAMMARS=(
  'bash|0.25.1|2e785a761225b6c433410ef9c7b63cfb0a4e83a35a19e0f2aec140b42c06b52d|https://github.com/tree-sitter/tree-sitter-bash/archive/refs/tags/v0.25.1.tar.gz|tree-sitter-bash-0.25.1'
  'javascript|0.25.0|9712fc283d3dc01d996d20b6392143445d05867a7aad76fdd723824468428b86|https://github.com/tree-sitter/tree-sitter-javascript/archive/refs/tags/v0.25.0.tar.gz|tree-sitter-javascript-0.25.0'
  'lua|0.5.0|cf01b93f4b61b96a6d27942cf28eeda4cbce7d503c3bef773a8930b3d778a2d9|https://github.com/tree-sitter-grammars/tree-sitter-lua/archive/refs/tags/v0.5.0.tar.gz|tree-sitter-lua-0.5.0'
  'rust|0.24.2|061e90a539a55a6aa65dceb0ad6425c50ab1a6e3e6d4ba430e2795ed4550f10e|https://github.com/tree-sitter/tree-sitter-rust/archive/refs/tags/v0.24.2.tar.gz|tree-sitter-rust-0.24.2'
  'markdown|0.5.3|df845b1ab7c7c163ec57d7fa17170c92b04be199bddab02523636efec5224ab6|https://github.com/tree-sitter-grammars/tree-sitter-markdown/archive/refs/tags/v0.5.3.tar.gz|tree-sitter-markdown-0.5.3/tree-sitter-markdown'
)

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
  for entry in "${GRAMMARS[@]}"; do
    IFS='|' read -r name version sha _ _ <<<"$entry"
    if grammar_ok "$name" "$version:$sha"; then
      printf '  [ok]      managed tree-sitter %s %s\n' "$name" "$version"
    else
      printf '  [missing] managed tree-sitter %s %s\n' "$name" "$version"
      fail=1
    fi
  done
  exit "$fail"
fi

for tool in clang curl sha256sum tar install; do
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
  clang -shared -fPIC -O2 -std=c11 -I "$source_dir/src" "${sources[@]}" -o "$support_tmp/$name.so"
  mkdir -p "$GRAMMAR_DIR/queries/$name"
  install -m 644 "$support_tmp/$name.so" "$GRAMMAR_DIR/libtree-sitter-$name.so"
  install -m 644 "$source_dir/queries/highlights.scm" "$GRAMMAR_DIR/queries/$name/highlights.scm"
  printf '%s\n' "$version" > "$GRAMMAR_DIR/$name.version"
}
for entry in "${GRAMMARS[@]}"; do
  IFS='|' read -r name version sha url source_dir <<<"$entry"
  version="$version:$sha"
  if grammar_ok "$name" "$version"; then
    printf 'tree-sitter %s is current.\n' "$name"
    continue
  fi
  archive="$support_tmp/$name.tar.gz"
  download "$url" "$sha" "$archive"
  mkdir "$support_tmp/$name"
  tar -xzf "$archive" -C "$support_tmp/$name"
  build_grammar "$name" "$support_tmp/$name/$source_dir" "$version"
done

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
printf 'Debian language support installed in %s.\n' "$DATA_DIR"
