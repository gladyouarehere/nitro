-- Shipped language catalog. Grammars remain off the binary's hot path: the
-- common system packages are dlopen'd only for a matching file. Missing
-- packages degrade to plain text while their language server still runs.
local function language(name, extensions, server, syntax)
  syntax = syntax or {}
  syntax.extensions = extensions
  syntax.server = server
  editor.language(name, syntax)
end

-- Grammar paths: system .so packages on POSIX; user-installed .dll files
-- under %LOCALAPPDATA%/nitro/tree-sitter on Windows, where a missing grammar
-- degrades to plain text (nil) instead of a broken path.
local function tree_sitter(name)
  if package.config:sub(1, 1) == "\\" then
    local grammar = (os.getenv("LOCALAPPDATA") or "") .. "/nitro/tree-sitter/libtree-sitter-" .. name .. ".dll"
    local file = io.open(grammar, "r")
    if file then
      file:close()
      return {
        grammar = grammar,
        symbol = "tree_sitter_" .. name:gsub("-", "_"),
        -- System query directories do not exist on Windows; keep the vendored
        -- C fallback instead of pointing at a path that cannot exist.
      }
    end
    return nil
  end
  local data = os.getenv("XDG_DATA_HOME") or ((os.getenv("HOME") or "") .. "/.local/share")
  local managed = data .. "/nitro/tree-sitter/"
  local grammar = managed .. "libtree-sitter-" .. name .. ".so"
  local file = io.open(grammar, "r")
  if file then
    file:close()
    return {
      grammar = grammar,
      symbol = "tree_sitter_" .. name:gsub("-", "_"),
      highlights_file = managed .. "queries/" .. name .. "/highlights.scm",
    }
  end
  return {
    grammar = "/usr/lib/libtree-sitter-" .. name .. ".so",
    symbol = "tree_sitter_" .. name:gsub("-", "_"),
    highlights_file = "/usr/share/tree-sitter/queries/" .. name .. "/highlights.scm",
  }
end

-- Grammars no distribution packages (Zig) live only in the managed directory.
-- The path is returned even before the editor's first-open installer has
-- built it, so highlighting starts as soon as that background install lands.
local function managed_tree_sitter(name)
  if package.config:sub(1, 1) == "\\" then return tree_sitter(name) end
  local data = os.getenv("XDG_DATA_HOME") or ((os.getenv("HOME") or "") .. "/.local/share")
  local managed = data .. "/nitro/tree-sitter/"
  return {
    grammar = managed .. "libtree-sitter-" .. name .. ".so",
    symbol = "tree_sitter_" .. name:gsub("-", "_"),
    highlights_file = managed .. "queries/" .. name .. "/highlights.scm",
  }
end

language("python", { ".py", ".pyi", ".ipynb" }, { "pyright-langserver", "--stdio" }, { grammar = "builtin:python" })
language("typescript", { ".ts", ".mts", ".cts" }, { "typescript-language-server", "--stdio" })
language("typescriptreact", { ".tsx" }, { "typescript-language-server", "--stdio" })
language("javascript", { ".js", ".mjs", ".cjs" }, { "typescript-language-server", "--stdio" }, tree_sitter("javascript"))
language("javascriptreact", { ".jsx" }, { "typescript-language-server", "--stdio" }, tree_sitter("javascript"))
language("json", { ".json" }, { "vscode-json-language-server", "--stdio" })
language("jsonc", { ".jsonc" }, { "vscode-json-language-server", "--stdio" })
language("html", { ".html", ".htm" }, { "vscode-html-language-server", "--stdio" })
language("css", { ".css" }, { "vscode-css-language-server", "--stdio" })
language("scss", { ".scss" }, { "vscode-css-language-server", "--stdio" })
language("less", { ".less" }, { "vscode-css-language-server", "--stdio" })
language("yaml", { ".yml", ".yaml" }, { "yaml-language-server", "--stdio" })
language("shellscript", { ".sh", ".bash" }, { "bash-language-server", "start" }, tree_sitter("bash"))
language("zig", { ".zig" }, { "zls" }, managed_tree_sitter("zig"))
language("rust", { ".rs" }, { "rust-analyzer" }, tree_sitter("rust"))
language("go", { ".go" }, { "gopls" })
language("lua", { ".lua" }, { "lua-language-server" }, tree_sitter("lua"))
language("markdown", { ".md", ".markdown" }, {}, tree_sitter("markdown"))
language("scheme", { ".scm", ".ss", ".sls" }, {}, { grammar = "builtin:scheme" })
language("clojure", { ".bb", ".clj", ".cljs", ".cljc" }, {}, { grammar = "builtin:clojure" })
