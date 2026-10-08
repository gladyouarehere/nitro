-- Shipped language package. Language policy belongs here, not in the runner.
editor.language("c", {
  extensions = { ".c", ".h" },
  server = { "clangd" },
  grammar = "builtin:c",
})
editor.language("cpp", {
  extensions = { ".C", ".H", ".cc", ".cpp", ".cxx", ".c++", ".hpp", ".hh", ".hxx", ".h++", ".cppm", ".ixx", ".ipp", ".tpp", ".inl" },
  server = { "clangd" },
  grammar = "builtin:cpp",
})
