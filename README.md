# nitro

A Linux-first, GPU-owned, AI-native code editor. Zig + SDL3 on top of raw Vulkan
(D3D12 on Windows). Every pixel, every glyph and every animation is ours.

> **Status: pre-alpha.** This is the editor I built for myself. It works, I use it
> daily, and every feature below has been exercised by hand, but there are no
> releases, no stability promises, and no API or config compatibility yet.

The `editor-only` branch contains the text editor and its tools, without the
reverse-engineering program or the program switcher. Run `nitro` to open the editor.

## Building

Requires Zig **0.17.0**. Linux needs X11 and Wayland client headers, plus a
Vulkan loader and driver at runtime. The SDL3, Lua, tree-sitter, MD4C and font
sources are vendored and pinned.

```sh
# Arch, Fedora or Debian: installs editor build prerequisites only;
# language support installs on first open after one prompt
./install_arch_dependencies.sh     # or install_fedora_dependencies.sh, install_debian_dependencies.sh

zig build                          # builds; native Linux also installs to /usr/local
zig build -Dsystem-install=false   # local artifacts in zig-out/bin only
zig build test                     # unit tests
./zig-out/bin/nitro .              # open a directory
```

Windows x64 uses `build_windows.ps1`, which downloads the pinned Zig, verifies
its SHA-256, and builds the editor plus the `SDL3.dll` it needs:

```powershell
powershell -ExecutionPolicy Bypass -File .\build_windows.ps1
.\zig-out\bin\nitro.exe
```

Deterministic, self-terminating runs are part of the workflow. They capture a
real frame, so claims are checkable:

```sh
# The editor starts in Vim normal mode; `i` enters insert, then types.
./zig-out/bin/nitro run --frames 300 --type "ihello" --capture out.png
./zig-out/bin/nitro run --frames 1600 --file foo.c --edit "…" --edit-all --edit-decisions ar
```

## Why this exists

Editors are slow, and the two dominant answers to that are both unsatisfying.

Emacs is infinitely extensible and genuinely fast at its core, then gets in its
own way: single-threaded, synchronous UI, a redisplay engine nobody has
rethought in decades, and a plugin ecosystem where the UI thread is a shared
resource.

VS Code and Cursor are fast enough by hiding a browser and a DOM inside a native
window. That works until it doesn't: keystroke, IPC, extension host, DOM,
composite. The AI layer then sits on top of that same indirection. Cursor's
streaming edits are impressive, but they are still text arriving one HTTP chunk
at a time into a renderer that has to reflow.

Nitro removes the indirection instead of optimizing around it:

- **The GPU is ours.** Raw Vulkan 1.3, zero descriptor sets (bindless by device
  address), one vertex buffer per frame from a per-frame arena.
- **The buffer is a rope.** Persistent sum-tree snapshots make undo, multi-cursor
  and, the important one, speculative AI edits O(1) staged branches of the buffer.
- **AI is in the edit model, not bolted on.** Tokens stream into the buffer with
  typewriter inserts and collapsing deletions. Agent edits land as per-hunk
  accept or reject with no reflow and no cursor jump.
- **Latency is a contract, not a slogan.** p99 input-to-photon under 5ms, measured
  in-app by a live overlay. No allocations and no blocking syscalls on the frame
  path. All IO lives on workers behind lock-free rings.

The result is a native editor that feels like a game engine, not like a web app
in a trench coat.

## What it does today

**Editing.** Vim-style modal editing (motions, operators, text objects, registers,
visual and block mode, `:w`/`:q`), multi-cursor, selections, undo and redo,
explicit-save crash safety through a write-ahead journal, and external-change
adoption that never loses your undo history.

**Navigation.** Fuzzy file picker (`M-q`), command palette (`M-x`), buffer picker
(`M-w`), project-wide search (`M-c`), previous and next occurrence (`M-[`/`M-]`),
a `ctags` index for definitions without an LSP, and a 3D codebase graph
(`nitro graph`).

**Language intelligence.** Hand-rolled LSP client with diagnostics, hover,
completion, definitions, references and document symbols, plus tree-sitter
highlighting. The first file of a language offers to install its support;
`M-x install language support` does the same on demand.

**AI.** A crash-isolated Zig sidecar speaks JSON-lines over stdio to OpenAI,
Anthropic, OpenRouter or a local llama.cpp server. Browser OAuth login, ghost-text
completions, streamed edits with per-hunk review (`Alt+Up`/`Alt+Down`,
`Alt+Enter`, `Alt+Backspace`) and a scrubable edit timeline. An extension host
written in Lua, and it never loads code from the project you open.

**Surfaces.** File tree, binary splits, nine workspaces, real PTY terminals
(ConPTY on Windows), a native Python notebook canvas with a live Jupyter kernel,
Markdown preview, PDF viewing, HDR output on Wayland, and analytic outline text
that stays crisp at any zoom.

**Performance, measured** (ReleaseFast, reference machine, in-app):

| Path | Number |
|---|---|
| Typing, p99 input to submit | 0.82 ms after frame pacing |
| C file with clangd and tree-sitter, frame p99 | 1.40 ms |
| 154-byte multiline AI stream, frame p99 | 0.34 ms |
| Idle CPU, blink settled | 1.2% of one core, no redraws at all |

## Programs on the same stack

The window, GPU renderer, analytic text and UI batcher are a reusable layer, not
editor internals. `src/framework/root.zig` exposes the generic `Window` (input
events, IME, clipboard), `Renderer`, `Batcher`, `Font`/`shape`, springs, frame
pacing, and an `App` that wires them together. `nitro demo` is a complete program
on it:

```sh
./zig-out/bin/nitro demo --frames 300 --capture demo.png
```

The editor, the 3D graph view and the demo share those modules. New tools,
viewers, simulations and games should too; start at `AGENTS.md` → "Program
layer", with `src/framework/demo.zig` as the reference.

## Languages

Files are matched by extension. A language gets its language server, its
tree-sitter grammar, or both. When a grammar is unavailable the file stays
editable as plain text and every server feature still works. Nothing is
downloaded at editor install time: opening the first file of a language offers
**Install / Not now / Never ask** for that language's support.

| Language | Extensions | Language server | Highlighting |
|---|---|---|---|
| C | `.c` `.h` | clangd | built in |
| C++ | `.C` `.H` `.cc` `.cpp` `.cxx` `.c++` `.hpp` `.hh` `.hxx` `.h++` `.cppm` `.ixx` `.ipp` `.tpp` `.inl` | clangd | built in |
| Zig | `.zig` | ZLS | tree-sitter, compiled on first open |
| Rust | `.rs` | rust-analyzer | tree-sitter |
| Go | `.go` | gopls | plain text |
| Python | `.py` `.pyi` `.ipynb` | Pyright | built in |
| JavaScript, JSX | `.js` `.mjs` `.cjs` `.jsx` | typescript-language-server | tree-sitter |
| TypeScript, TSX | `.ts` `.mts` `.cts` `.tsx` | typescript-language-server | plain text |
| JSON, JSONC | `.json` `.jsonc` | vscode-json-language-server | plain text |
| HTML | `.html` `.htm` | vscode-html-language-server | plain text |
| CSS, SCSS, Less | `.css` `.scss` `.less` | vscode-css-language-server | plain text |
| YAML | `.yml` `.yaml` | yaml-language-server | plain text |
| Shell | `.sh` `.bash` | bash-language-server | tree-sitter |
| Lua | `.lua` | lua-language-server | tree-sitter |
| Markdown | `.md` `.markdown` | none, native preview | tree-sitter |
| Scheme | `.scm` `.ss` `.sls` | none, Chez evaluator | built in |
| Clojure, Babashka | `.bb` `.clj` `.cljs` `.cljc` | none, Babashka evaluator | built in |

Any other language can be added from `~/.config/nitro/init.lua` with an extension
list, a server argv and a tree-sitter grammar path. See `EXTENDING.md`.

## Pre-alpha caveats

- Linux is the target. Windows builds and is verified there. macOS is not
  implemented.
- UI preferences and directory sessions may change format between commits.
  Nothing is guaranteed to survive an upgrade yet.
- AI features need your own provider credentials (`nitro login openrouter`, or
  `--ai-provider`/`--ai-model`/`--ai-base-url` for a local server).
- One maintainer. Issues may sit. Patches are welcome and reviewed.
- Extensions load only from `~/.config/nitro/`, never from the project you open.

## Docs and license

`AGENTS.md` (agent handbook: rules, commands, layout, program layer) ·
`GOAL.md` (vision, decisions, roadmap) · `PROGRESS.md` (measured work log) ·
`EXTENDING.md` (settings, commands, keys, languages) · `vendor/VENDOR.md` (pinned
dependencies).

MIT, see `LICENSE`. Third-party components and their notices are in
`THIRD_PARTY.md`.
