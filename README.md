# nitro

A Linux-first, GPU-owned, AI-native code editor. Zig + SDL3 on top of raw Vulkan
(D3D12 on Windows) — every pixel, every text glyph and every animation is ours.

> **Status: pre-alpha.** This is the editor I built for myself. It works, I use it
> daily, and every feature below has been exercised by hand — but there are no
> releases, no stability promises, and no API or config compatibility yet.

## Why this exists

Editors are slow, and the two dominant answers to that are both unsatisfying.

Emacs is infinitely extensible and structurably fast, then gets in its own way:
single-threaded, synchronous UI, redisplay that hasn't been rethought in decades,
and a plugin ecosystem where the UI thread is a shared resource.

VS Code and Cursor are fast *enough* by hiding a browser and a DOM in a native
window. That works until it doesn't: keystroke → IPC → extension host → DOM →
composite, and the AI layer sits on top of that same indirection. Cursor's
streaming edits are impressive, but they are still text arriving one HTTP chunk
at a time into a renderer that has to reflow.

Nitro throws out the indirection instead of optimizing around it:

- **The GPU is ours.** Raw Vulkan 1.3, zero descriptor sets (bindless by device
  address), one vertex buffer per frame from a per-frame arena.
- **The buffer is a rope.** Persistent sum-tree snapshots make undo, multi-cursor,
  and — the point — speculative AI edits O(1) staged branches of the buffer.
- **AI is in the edit model, not bolted on.** Tokens stream into the buffer with
  typewriter inserts and collapsing deletions; agent edits land as per-hunk
  accept/reject with no reflow and no cursor jump.
- **Latency is a contract, not a slogan.** p99 input-to-photon < 5ms, measured
  in-app by a live overlay. No allocations and no blocking syscalls on the frame
  path; all IO lives on workers behind lock-free rings.

The result is a native editor that feels like a game engine, not like a web app
in a trench coat.

## What it does today

**Editing** — Vim-style modal editing (motions, operators, text objects, registers,
visual/block, `:w`/`:q`), multi-cursor, selections, undo/redo, explicit-save crash
safety via write-ahead journal, external-change adoption that never loses your
undo history.

**Navigation** — fuzzy file picker (`M-q`), command palette (`M-x`), buffer picker
(`M-w`), project-wide search (`M-c`), head/next occurrence (`M-[`/`M-]`), `ctags`
index with LSP-independent definitions, 3D codebase graph (`nitro graph`).

**Language intelligence** — hand-rolled LSP client: diagnostics, hover,
completion, definitions, references, symbols. Ships with clangd, Pyright, gopls,
ZLS, plus tree-sitter highlighting for C/C++, Python, Zig, Scheme, Clojure,
Markdown and friends. Missing servers and grammars install themselves on first
open.

**AI** — a crash-isolated Zig sidecar speaks JSON-lines over stdio to OpenAI,
Anthropic, OpenRouter, or a local llama.cpp server. Browser OAuth login, ghost-text
completions, streamed edits with per-hunk review (`Alt+Up`/`Alt+Down`, `Alt+Enter`,
`Alt+Backspace`), and a scrubable edit timeline. An extension host written in Lua,
with no code loaded from project directories.

**Surfaces** — file tree, binary splits, nine workspaces, real PTY terminals
(ConPTY on Windows), native Python notebook canvas with a live Jupyter kernel,
Markdown preview, PDF viewing, HDR output on Wayland, and analytic outline text
that stays crisp at any zoom.

**Performance, measured** (ReleaseFast, reference machine, in-app):

| Path | Number |
|---|---|
| Typing, p99 input→submit | 0.82 ms after frame pacing |
| C file with clangd + tree-sitter, frame p99 | 1.40 ms |
| 154-byte multiline AI stream, frame p99 | 0.34 ms |
| Idle CPU, blink settled | 1.2% of one core (no redraws at all) |

## Building

Requires Zig **0.17.0**. Linux needs X11/wayland client headers plus a Vulkan
loader and driver at runtime; the SDL3, Lua, tree-sitter, MD4C and font sources
are vendored and pinned.

```sh
# Arch / Fedora / Debian: installs toolchain deps and language tooling
./install_arch_packages.sh     # or install_fedora_packages.sh, install_debian_packages.sh

zig build                      # builds; native Linux also installs to /usr/local
zig build -Dsystem-install=false   # local artifacts in zig-out/bin only
zig build test                 # unit tests
./zig-out/bin/nitro .          # open a directory
```

Windows x64 (`build_windows.ps1` downloads the pinned Zig, verifies its SHA-256,
and builds the editor plus the SDL3.dll it needs):

```powershell
powershell -ExecutionPolicy Bypass -File .\build_windows.ps1
.\zig-out\bin\nitro.exe
```

Deterministic, self-terminating runs are part of the workflow — they capture a
real frame, so claims are checkable:

```sh
./zig-out/bin/nitro run --frames 300 --type "hello" --capture out.png
./zig-out/bin/nitro run --frames 1600 --file foo.c --edit "…" --edit-all --edit-decisions ar
```

## Pre-alpha caveats

- Linux is the target; Windows builds and is verified there, **macOS is not
  implemented**.
- UI preferences and directory sessions may change format between commits.
  Nothing is guaranteed to survive an upgrade yet.
- AI features need your own provider credentials (`nitro login openrouter`, or
  `--ai-provider`/`--ai-model`/`--ai-base-url` for a local server).
- One maintainer. Issues may sit; patches are welcome and reviewed.
- Extensions load only from `~/.config/nitro/` — never from the project you open.

## How this was built

AI-assisted implementation, human-directed design. The architecture, the settled
decisions in `GOAL.md`, the performance contract and every acceptance check are
mine; AI wrote a large share of the code against them. Every feature in this
README has been run by hand, and `PROGRESS.md` keeps the receipts — including the
assumptions that turned out wrong and the measurements that corrected them. If
you want to judge the project, judge it by `zig build test` and the capture
commands above.

## Docs, license

`GOAL.md` (vision, decisions, roadmap) · `PROGRESS.md` (measured work log) ·
`EXTENDING.md` (settings, commands, keys, languages) · `vendor/VENDOR.md` (pinned
dependencies).

MIT — see `LICENSE`. Third-party components and their notices: `THIRD_PARTY.md`.
