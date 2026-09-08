-- Shipped language package. Language policy belongs here, not in the runner.
editor.language("c", {
  extensions = { ".c", ".h" },
  server = { "clangd" },
  grammar = "builtin:c",
})
editor.language("cpp", {
  extensions = { ".cc", ".cpp", ".cxx", ".hpp", ".hh", ".hxx" },
  server = { "clangd" },
  -- A proper C++ grammar can be supplied by a local package.
})
