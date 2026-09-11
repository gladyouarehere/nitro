-- Shipped language catalog. Grammars remain off the binary's hot path: the
-- common system packages are dlopen'd only for a matching file. Missing
-- packages degrade to plain text while their language server still runs.
local function language(name, extensions, server, syntax)
  syntax = syntax or {}
  syntax.extensions = extensions
  syntax.server = server
  editor.language(name, syntax)
end

local function tree_sitter(name)
  return {
    grammar = "/usr/lib/libtree-sitter-" .. name .. ".so",
    symbol = "tree_sitter_" .. name:gsub("-", "_"),
    highlights_file = "/usr/share/tree-sitter/queries/" .. name .. "/highlights.scm",
  }
end

language("python", { ".py", ".pyi" }, { "pyright-langserver", "--stdio" }, { grammar = "builtin:python" })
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
language("zig", { ".zig" }, { "zls" })
language("rust", { ".rs" }, { "rust-analyzer" }, tree_sitter("rust"))
language("go", { ".go" }, { "gopls" })
language("lua", { ".lua" }, { "lua-language-server" }, tree_sitter("lua"))
language("markdown", { ".md", ".markdown" }, {}, tree_sitter("markdown"))
language("scheme", { ".scm", ".ss", ".sls" }, {}, { grammar = "builtin:scheme" })
language("clojure", { ".bb", ".clj", ".cljs", ".cljc" }, {}, { grammar = "builtin:clojure" })
