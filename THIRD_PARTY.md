# Third-party notices

Nitro is MIT-licensed (`LICENSE`). It compiles or ships the following
third-party components. Each is used under a permissive license; the full text
sits next to the code under `vendor/`, and `vendor/VENDOR.md` records the
pinned version, source URL and sha256 of every file.

| Component | License | Copyright | Text |
|---|---|---|---|
| SDL 3.2.16 (Linux source build) | zlib | © 1997-2025 Sam Lantinga | `vendor/SDL3/LICENSE.txt` |
| SDL 3.4.14 (Windows devel/runtime) | zlib | © 1997-2025 Sam Lantinga | `vendor/SDL3-windows-3.4.14/LICENSE.txt` |
| Lua 5.4.9 | MIT | © 1994-2026 Lua.org, PUC-Rio | `vendor/lua54/LICENSE` |
| tree-sitter 0.26.13 (runtime) | MIT | © 2018 Max Brunsfeld | `vendor/tree-sitter/LICENSE` |
| tree-sitter-c 0.24.2 | MIT | © 2014 Max Brunsfeld | `vendor/tree-sitter-c/LICENSE` |
| tree-sitter-cpp 0.23.4 | MIT | © 2014 Max Brunsfeld | `vendor/tree-sitter-cpp/LICENSE` |
| tree-sitter-python 0.25.0 | MIT | © 2016 Max Brunsfeld | `vendor/tree-sitter-python/LICENSE` |
| tree-sitter-scheme | MIT | © 2022 6cdh | `vendor/tree-sitter-scheme/LICENSE` |
| tree-sitter-clojure | CC0-1.0 | public domain dedication | `vendor/tree-sitter-clojure/COPYING.txt` |
| MD4C 0.5.2 | MIT | © 2016-2024 Martin Mitáš | `vendor/md4c/LICENSE.md` |
| stb_truetype / stb_image | MIT or public domain | © 2017 Sean Barrett | dual-license block in `vendor/stb/stb_truetype.h`, `vendor/stb/stb_image.h` |
| Vulkan-Headers 1.4.357 | Apache-2.0 OR MIT | © 2015-2026 The Khronos Group Inc. | `vendor/Vulkan-Headers/LICENSE.md` |
| JetBrains Mono Nerd Font 3.4.0 | SIL OFL 1.1 | © 2020 The JetBrains Mono Project Authors | `vendor/fonts/jetbrains-mono-nerd/OFL.txt` |

Nitro elects the **MIT** option for Vulkan-Headers, which upstream offers as
`Apache-2.0 OR MIT` in every vendored header; the MIT text is the one in
`LICENSE` applied to © 2015-2026 The Khronos Group Inc.

## Redistributing binaries

The zlib (SDL), MIT (Lua, tree-sitter, MD4C) and OFL (font) notices must travel
with a binary distribution. The native installer already places
`JetBrainsMonoNerdFont-OFL.txt` beside the executable; ship this file and the
`vendor/*/LICENSE*` texts the same way when you package Nitro. Windows builds
additionally redistribute `SDL3.dll` under the zlib license above.
