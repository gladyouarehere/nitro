#!/usr/bin/env bash
# Managed language tooling for one language. The editor embeds this script and
# runs --check on the first file of a language; --install runs only after the
# user accepts the prompt (or runs "install language support"). Everything it
# installs lives under $XDG_DATA_HOME/nitro, so no root access is needed.
#
# Exit codes: 0 support is ready, 1 missing but automatically installable,
# 2 missing system tooling that only the distribution can provide.
set -euo pipefail

readonly DATA="${XDG_DATA_HOME:-$HOME/.local/share}/nitro"
readonly LSP_DIR="$DATA/lsp"
readonly LSP_BIN="$LSP_DIR/node_modules/.bin"
readonly LANG_DIR="$DATA/languages"
readonly LANG_BIN="$LANG_DIR/bin"
readonly TS_DIR="$DATA/tree-sitter"
readonly MESSAGE_FILE="$DATA/language-support/last-message"

readonly ZLS_VERSION='0.17.0'
readonly ZLS_URL="https://github.com/zigtools/zls/releases/download/${ZLS_VERSION}/zls-x86_64-linux.tar.xz"
readonly ZLS_SHA256='dfa4514e1868803fdf2ae56832c88b9d400094d70ea6bb136b57bcc91af10258'

readonly BB_VERSION='1.13.220'
readonly BB_ARCHIVE="babashka-${BB_VERSION}-linux-amd64-static.tar.gz"
readonly BB_URL="https://github.com/babashka/babashka/releases/download/v${BB_VERSION}/${BB_ARCHIVE}"
readonly BB_SHA256='eb3edd128276f0b6fbdefcb18dc7d42652a95ea409a81b34f08e36b8ac3cbc3c'

readonly CHEZ_VERSION='10.4.1'
readonly CHEZ_ARCHIVE="csv${CHEZ_VERSION}.tar.gz"
readonly CHEZ_URL="https://github.com/cisco/ChezScheme/releases/download/v${CHEZ_VERSION}/${CHEZ_ARCHIVE}"
readonly CHEZ_SHA256='2e74952db7bc177f0c3602e2217a341ba677d733eec4cd7726418c3a4e1ef308'

readonly LUA_VERSION='3.19.1'
readonly LUA_URL="https://github.com/LuaLS/lua-language-server/releases/download/$LUA_VERSION/lua-language-server-$LUA_VERSION-linux-x64.tar.gz"
readonly LUA_SHA256='e9235d2d72ef55bc41cf8c99cda2ed64777682024b4bb81f5dea425060c5cbb8'
readonly LUA_PREFIX="$LSP_DIR/lua-language-server-$LUA_VERSION"

readonly PYRIGHT_VERSION='1.1.413'
readonly TS_SERVER_VERSION='6.0.0'
readonly TS_VERSION='5.9.3'
readonly VSCODE_SERVERS_VERSION='4.10.0'
readonly YAML_SERVER_VERSION='1.24.0'
readonly BASH_SERVER_VERSION='5.6.0'

# name|version|sha256|url|source directory inside the archive
readonly -a GRAMMARS=(
  'bash|0.25.1|2e785a761225b6c433410ef9c7b63cfb0a4e83a35a19e0f2aec140b42c06b52d|https://github.com/tree-sitter/tree-sitter-bash/archive/refs/tags/v0.25.1.tar.gz|tree-sitter-bash-0.25.1'
  'javascript|0.25.0|9712fc283d3dc01d996d20b6392143445d05867a7aad76fdd723824468428b86|https://github.com/tree-sitter/tree-sitter-javascript/archive/refs/tags/v0.25.0.tar.gz|tree-sitter-javascript-0.25.0'
  'lua|0.5.0|cf01b93f4b61b96a6d27942cf28eeda4cbce7d503c3bef773a8930b3d778a2d9|https://github.com/tree-sitter-grammars/tree-sitter-lua/archive/refs/tags/v0.5.0.tar.gz|tree-sitter-lua-0.5.0'
  'rust|0.24.2|061e90a539a55a6aa65dceb0ad6425c50ab1a6e3e6d4ba430e2795ed4550f10e|https://github.com/tree-sitter/tree-sitter-rust/archive/refs/tags/v0.24.2.tar.gz|tree-sitter-rust-0.24.2'
  'markdown|0.5.3|df845b1ab7c7c163ec57d7fa17170c92b04be199bddab02523636efec5224ab6|https://github.com/tree-sitter-grammars/tree-sitter-markdown/archive/refs/tags/v0.5.3.tar.gz|tree-sitter-markdown-0.5.3/tree-sitter-markdown'
)

mode="${1:-}"
language="${2:-}"
case "$mode" in
  --check|--install) [[ -n $language ]] || { printf 'usage: %s --check|--install LANGUAGE\n' "$0" >&2; exit 2; } ;;
  --list) printf '%s\n' python typescript typescriptreact javascript javascriptreact json jsonc html css scss less yaml shellscript zig rust go lua markdown scheme clojure c cpp; exit 0 ;;
  --help|-h) printf 'usage: %s --check|--install LANGUAGE | --list\n' "$0"; exit 0 ;;
  *) printf 'usage: %s --check|--install LANGUAGE\n' "$0" >&2; exit 2 ;;
esac

work=''
cleanup() { [[ -z $work ]] || rm -rf "$work"; }
trap cleanup EXIT

have() { command -v "$1" >/dev/null 2>&1; }
user_bin() { printf '%s' "${XDG_BIN_HOME:-$HOME/.local/bin}/$1"; }
formatter_present() {
  have "$1" || [[ -x "$(user_bin "$1")" ]] ||
    [[ -n ${UV_TOOL_BIN_DIR:-} && -x "$UV_TOOL_BIN_DIR/$1" ]]
}
refuse() {
  mkdir -p "$(dirname "$MESSAGE_FILE")"
  printf '%s\n' "$1" > "$MESSAGE_FILE"
  printf '%s\n' "$1" >&2
  exit 2
}

missing=0
system_missing=0
need() { missing=1; printf '[missing] %s\n' "$*" >&2; }
need_system() { system_missing=1; printf '[system] %s\n' "$*" >&2; }
ready() { printf '[ok] %s\n' "$*"; }

grammar_entry() {
  local wanted=$1 entry name version sha url source_dir
  for entry in "${GRAMMARS[@]}"; do
    IFS='|' read -r name version sha url source_dir <<<"$entry"
    if [[ $name == "$wanted" ]]; then
      printf '%s|%s|%s|%s|%s\n' "$name" "$version" "$sha" "$url" "$source_dir"
      return 0
    fi
  done
  return 1
}

grammar_ok() {
  local name=$1 entry version
  entry=$(grammar_entry "$name") || return 1
  IFS='|' read -r _ version _ _ _ <<<"$entry"
  [[ -r "$TS_DIR/libtree-sitter-$name.so" &&
     -r "$TS_DIR/queries/$name/highlights.scm" &&
     -r "$TS_DIR/$name.version" && $(<"$TS_DIR/$name.version") == "$version" ]]
}

grammar_present() {
  local name=$1
  grammar_ok "$name" && return 0
  [[ -r "/usr/lib/libtree-sitter-$name.so" &&
     -r "/usr/share/tree-sitter/queries/$name/highlights.scm" ]]
}

check_grammar() {
  local name=$1
  if grammar_present "$name"; then ready "tree-sitter $name"; else need "tree-sitter $name grammar"; fi
}

zls_present() {
  local executable="$LSP_BIN/zls"
  if [[ ! -x $executable ]]; then executable=$(command -v zls) || return 1; fi
  [[ $("$executable" --version 2>/dev/null) == "$ZLS_VERSION" ]]
}
pyright_present() { [[ -x "$LSP_BIN/pyright-langserver" ]] || have pyright-langserver; }
gopls_present() { [[ -x "$DATA/go/bin/gopls" ]] || have gopls; }
gofmt_present() { [[ -x "$DATA/go/bin/gofmt" ]] || have gofmt; }
lua_server_present() { [[ -x "$LSP_BIN/lua-language-server" ]] || have lua-language-server; }
bb_present() { [[ -x "$LANG_BIN/bb" ]] || have bb; }
chez_present() { [[ -x "$LANG_BIN/scheme" ]] || have scheme || have petite || have chez || have chezscheme; }
rust_analyzer_present() {
  local executable
  executable=$(command -v rust-analyzer) || return 1
  # Rustup's proxy exists even when the component is not installed.
  if have rustup && [[ $executable -ef $(command -v rustup) ]]; then
    rustup which rust-analyzer >/dev/null 2>&1
  else
    return 0
  fi
}

npm_server() {
  local server=$1
  [[ -x "$LSP_BIN/$server" ]] || have "$server"
}

check_case() {
  case "$language" in
    python)
      pyright_present && ready "Pyright" || need "Pyright"
      if formatter_present ruff || formatter_present black; then ready "Python formatter"; else need "Ruff or Black"; fi
      ;;
    go)
      gopls_present && ready "gopls" || need "gopls"
      gofmt_present && ready "gofmt" || need "gofmt"
      ;;
    zig)
      zls_present && ready "ZLS $ZLS_VERSION" || need "ZLS $ZLS_VERSION"
      if [[ -r "$TS_DIR/libtree-sitter-zig.so" && -r "$TS_DIR/queries/zig/highlights.scm" ]]; then
        ready "tree-sitter zig"
      else
        need "tree-sitter zig grammar"
      fi
      ;;
    scheme)
      chez_present && ready "Chez Scheme" || need "Chez Scheme $CHEZ_VERSION"
      ;;
    clojure)
      bb_present && ready "Babashka" || need "Babashka $BB_VERSION"
      ;;
    c|cpp)
      if have clangd && have clang-format; then
        ready "clangd and clang-format"
      else
        need_system 'C/C++ support needs clangd and clang-format from your distribution'
      fi
      ;;
    markdown)
      check_grammar markdown
      ;;
    rust)
      if rust_analyzer_present; then
        ready "rust-analyzer"
      elif have rustup; then
        need "rust-analyzer (rustup component)"
      else
        need_system 'Rust support needs rust-analyzer; install Rust and run: rustup component add rust-analyzer'
      fi
      check_grammar rust
      ;;
    lua)
      lua_server_present && ready "lua-language-server" || need "lua-language-server $LUA_VERSION"
      check_grammar lua
      ;;
    shellscript)
      npm_server bash-language-server && ready "bash-language-server" || need "bash-language-server"
      check_grammar bash
      ;;
    javascript|javascriptreact)
      npm_server typescript-language-server && ready "typescript-language-server" || need "typescript-language-server"
      check_grammar javascript
      ;;
    typescript|typescriptreact)
      npm_server typescript-language-server && ready "typescript-language-server" || need "typescript-language-server"
      ;;
    json|jsonc)
      npm_server vscode-json-language-server && ready "JSON language server" || need "vscode-json-language-server"
      ;;
    html)
      npm_server vscode-html-language-server && ready "HTML language server" || need "vscode-html-language-server"
      ;;
    css|scss|less)
      npm_server vscode-css-language-server && ready "CSS language server" || need "vscode-css-language-server"
      ;;
    yaml)
      npm_server yaml-language-server && ready "YAML language server" || need "yaml-language-server"
      ;;
    *)
      need_system "no managed language support for $language"
      ;;
  esac
  if (( system_missing )); then exit 2; fi
  if (( missing )); then exit 1; fi
  exit 0
}

# --- installation -----------------------------------------------------------
require_tools() {
  local tool
  for tool in "$@"; do
    have "$tool" || refuse "$tool is required to install $language support"
  done
}

require_binary_platform() {
  [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] ||
    refuse "the managed $language binary requires x86_64 Linux; install it with your system package manager"
}

compiler() {
  local candidate
  for candidate in "${CC:-}" clang cc gcc; do
    if [[ -n $candidate ]] && have "$candidate"; then printf '%s\n' "$candidate"; return 0; fi
  done
  refuse 'a C compiler (clang, cc or gcc) is required to build a tree-sitter grammar'
}

download() {
  local url=$1 sha=$2 destination=$3
  require_tools curl sha256sum
  curl -fLsS -o "$destination" "$url"
  printf '%s  %s\n' "$sha" "$destination" | sha256sum -c -
}

install_npm() {
  require_tools npm
  mkdir -p "$LSP_DIR"
  npm install --prefix "$LSP_DIR" --save-exact --ignore-scripts --no-audit --no-fund "$@"
}

install_zls() {
  local archive
  if zls_present; then printf 'ZLS %s is already installed.\n' "$ZLS_VERSION"; return; fi
  require_binary_platform
  archive="$work/zls.tar.xz"
  download "$ZLS_URL" "$ZLS_SHA256" "$archive"
  mkdir -p "$LSP_DIR" "$LSP_BIN" "$work/extract"
  tar -xJf "$archive" -C "$work/extract" zls
  install -m 755 "$work/extract/zls" "$LSP_DIR/zls-$ZLS_VERSION"
  ln -sfn "$LSP_DIR/zls-$ZLS_VERSION" "$LSP_BIN/zls"
}

install_bb() {
  local archive
  if bb_present; then printf 'Babashka %s is already installed.\n' "$BB_VERSION"; return; fi
  require_binary_platform
  archive="$work/$BB_ARCHIVE"
  download "$BB_URL" "$BB_SHA256" "$archive"
  tar -xzf "$archive" -C "$work" bb
  mkdir -p "$LANG_BIN"
  install -m 755 "$work/bb" "$LANG_BIN/bb"
}

install_chez() {
  local archive compiler_name jobs
  if chez_present; then printf 'Chez Scheme %s is already installed.\n' "$CHEZ_VERSION"; return; fi
  require_tools make
  compiler_name=$(compiler) || exit 2
  archive="$work/$CHEZ_ARCHIVE"
  download "$CHEZ_URL" "$CHEZ_SHA256" "$archive"
  tar -xzf "$archive" -C "$work"
  jobs="${NITRO_BUILD_JOBS:-2}"
  (
    cd "$work/csv$CHEZ_VERSION" || exit 1
    ./configure --threads --disable-x11 --disable-curses --installprefix="$LANG_DIR/chez-$CHEZ_VERSION" CC="$compiler_name" || exit 1
    make -s -j"$jobs" || exit 1
    make -s install || exit 1
  ) || exit 1
  mkdir -p "$LANG_BIN"
  ln -sfn "$LANG_DIR/chez-$CHEZ_VERSION/bin/scheme" "$LANG_BIN/scheme"
  ln -sfn "$LANG_DIR/chez-$CHEZ_VERSION/bin/petite" "$LANG_BIN/petite"
}

install_lua() {
  local archive
  if lua_server_present; then printf 'lua-language-server is already installed.\n'; return; fi
  require_binary_platform
  archive="$work/lua.tar.gz"
  download "$LUA_URL" "$LUA_SHA256" "$archive"
  mkdir -p "$LUA_PREFIX" "$LSP_BIN"
  tar -xzf "$archive" -C "$LUA_PREFIX"
  # A launcher keeps the bundled scripts beside the real executable.
  printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$LUA_PREFIX/bin/lua-language-server" > "$LSP_BIN/lua-language-server"
  chmod 755 "$LSP_BIN/lua-language-server"
}

install_grammar() {
  local name=$1 entry version sha url source_dir archive source cc
  entry=$(grammar_entry "$name") || refuse "unknown grammar: $name"
  IFS='|' read -r _ version sha url source_dir <<<"$entry"
  if grammar_present "$name"; then printf 'tree-sitter %s is already installed.\n' "$name"; return; fi
  require_tools tar
  cc=$(compiler) || exit 2
  archive="$work/$name.tar.gz"
  download "$url" "$sha" "$archive"
  mkdir "$work/src"
  tar -xzf "$archive" -C "$work/src"
  source="$work/src/$source_dir"
  [[ -r "$source/src/parser.c" ]] || refuse "tree-sitter $name archive layout changed"
  local -a sources=("$source/src/parser.c")
  [[ ! -f "$source/src/scanner.c" ]] || sources+=("$source/src/scanner.c")
  "$cc" -shared -fPIC -O2 -std=c11 -I "$source/src" "${sources[@]}" -o "$work/libtree-sitter-$name.so"
  mkdir -p "$TS_DIR/queries/$name"
  install -m 644 "$work/libtree-sitter-$name.so" "$TS_DIR/libtree-sitter-$name.so.tmp"
  mv -f "$TS_DIR/libtree-sitter-$name.so.tmp" "$TS_DIR/libtree-sitter-$name.so"
  install -m 644 "$source/queries/highlights.scm" "$TS_DIR/queries/$name/highlights.scm.tmp"
  mv -f "$TS_DIR/queries/$name/highlights.scm.tmp" "$TS_DIR/queries/$name/highlights.scm"
  printf '%s\n' "$version" > "$TS_DIR/$name.version.tmp"
  mv -f "$TS_DIR/$name.version.tmp" "$TS_DIR/$name.version"
}

install_case() {
  rm -f "$MESSAGE_FILE"
  work=$(mktemp -d)
  case "$language" in
    python|go)
      refuse "$language tooling is installed by the editor itself"
      ;;
    zig)
      install_zls
      ;;
    scheme)
      install_chez
      ;;
    clojure)
      install_bb
      ;;
    markdown)
      install_grammar markdown
      ;;
    rust)
      if ! rust_analyzer_present; then
        have rustup || refuse 'Rust support needs rust-analyzer; install Rust and run: rustup component add rust-analyzer'
        rustup component add rust-analyzer
      fi
      install_grammar rust
      ;;
    lua)
      install_lua
      install_grammar lua
      ;;
    shellscript)
      install_npm "bash-language-server@$BASH_SERVER_VERSION"
      install_grammar bash
      ;;
    javascript|javascriptreact)
      install_npm "typescript-language-server@$TS_SERVER_VERSION" "typescript@$TS_VERSION"
      install_grammar javascript
      ;;
    typescript|typescriptreact)
      install_npm "typescript-language-server@$TS_SERVER_VERSION" "typescript@$TS_VERSION"
      ;;
    json|jsonc|html|css|scss|less)
      install_npm "vscode-langservers-extracted@$VSCODE_SERVERS_VERSION"
      ;;
    yaml)
      install_npm "yaml-language-server@$YAML_SERVER_VERSION"
      ;;
    c|cpp)
      refuse 'C/C++ support needs clangd and clang-format from your distribution'
      ;;
    *)
      refuse "no managed language support for $language"
      ;;
  esac
}

if [[ $mode == --check ]]; then
  check_case
else
  install_case
fi
