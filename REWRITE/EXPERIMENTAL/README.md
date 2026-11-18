# EXPERIMENTAL: a C graphical stack and a Common Lisp reverse-engineering program

**Status:** The C stack has canonical theme and input actions, pane focus,
event routing, SDL_gpu gallery goldens (C-5), all ten C-6 widgets, the read-only CodeView (C-7) and a measured comparison with the Zig stack (C-9); the optional Windows build (C-8) was skipped. Nothing here changes the
main plan in `REWRITE/` (Phase A on `main`); the experiment lives on separate
**`experimental`** branches (D18).

## The idea, in one paragraph

The reverse-engineering program becomes a live Common Lisp (SBCL) image. The functions the
UI uses are the same functions an agent or the user calls over a socket, for example
`(rename #x401020 "parse_header")`, `(callers "main")`, `(highlight "len")`. There is no
separate agent API to maintain. The graphics move to a small **C** library on
**SDL_gpu**: one renderer path instead of hand-written Vulkan and D3D12 (about 9.5k Zig
lines today). It has a plain C interface every language can call: Lisp through CFFI, Zig
natively, anything else later. It is the Emacs architecture, a compiled display core plus
Lisp for everything else.

```
┌───────────────────────────────────────────────┐
│ nitroreverse@experimental: SBCL image         │
│ model, analysis, dataflow, renames, undo,     │
│ verbs, keymap, project files                  │
│ agent socket: restricted evaluator (verbs)    │
│ REPL socket: full eval, for the user only     │
├───────────────── CFFI, batched calls ─────────┤
│ nitrostack@experimental: libnitrostack (C17)  │
│ SDL3 window/input/IME · SDL_gpu · analytic    │
│ text · widgets · theme · springs · pacing     │
├───────────────────────────────────────────────┤
│ worker processes: binutils, radare2+r2ghidra  │
└───────────────────────────────────────────────┘
```

## Branches and repos

| Repo | Branch | Working directory (a git worktree, E9) | What gets built | Starts from |
|---|---|---|---|---|
| nitrostack | `experimental` | `~/Projects/nitrostack-experimental` | `libnitrostack` (C17, SDL_gpu), `nitrostack-demo`, `nitrostack-gallery` | `main` after S-A1 (the Zig code stays on `main` as the reference) |
| nitroreverse | `experimental` | `~/Projects/nitroreverse-experimental` | `nitroreverse` as an SBCL executable | `main` after R-A1 (the Zig code stays on `main`) |
| nitroedit | none | — | nothing in this experiment (see `03-EDITOR.md`) | |

`main` keeps going independently (Phase A). `experimental` is merged into `main` only by an
explicit user decision (L-11). Until then, nothing on `main` depends on `experimental`.

## Files in this folder

| File | Read it when |
|---|---|
| `README.md` | always first: status board, rules, prerequisites |
| `00-DECISIONS.md` | always: settled decisions X1–X17 for the experiment |
| `01-C-STACK.md` | working on nitrostack `experimental` |
| `02-LISP-RE.md` | working on nitroreverse `experimental` |
| `03-EDITOR.md` | if you wonder what happens to the editor |

Shared with the main plan, and also binding here:
- `../04-WIDGETS.md`: widget behaviour spec. It is language-neutral, and the C widgets
  implement the same canonical tables.
- `../00-DECISIONS.md` D7 (on-disk paths), D16 (performance), D17 (caching).
- `../README.md` rules M1–M3 and M10, and the answered questions Q1–Q3: focus follows the
  pointer (D19), reusable TabStack and MenuBar (D20), the name `nitroreverse`.

## How to hand this to an agent

> Read `~/nitro/REWRITE/EXPERIMENTAL/README.md`, `00-DECISIONS.md` and `01-C-STACK.md`
> (or `02-LISP-RE.md`) completely, and `~/nitro/REWRITE/04-WIDGETS.md` when the goal
> builds a widget. Execute the first unchecked goal below that belongs to that repo, in
> its experimental worktree (`~/Projects/nitrostack-experimental` or
> `~/Projects/nitroreverse-experimental`). Verify, log in that repo's `PROGRESS.md`, commit, push the
> `experimental` branch, then tick the box here and commit that in `~/nitro`.

## Status board

The two tracks run in parallel. Cross-track dependencies are marked *Needs …*: L-2 needs C-3, and L-8 needs C-6 and C-7.

### C stack (nitrostack@experimental)

- [x] **C-0** Branch, clean slate, documents (01 §C-0). (2026-11-17, nitrostack@3260ba5d)
- [x] **C-1** Build system, window, SDL_gpu device, clear/present/resize, pacing, capture, flags (01 §C-1; 2026-11-17, nitrostack@194df6c4)
- [x] **C-2** Batcher and solid quads; demo port (01 §C-2; 2026-11-18, nitrostack@4e564378)
- [x] **C-3** Analytic text: outlines, glyph shaders, shaping and layout (01 §C-3; 2026-11-18, nitrostack@4f9f45ff)
- [x] **C-4** Springs, idle skipping, script driver and stats (01 §C-4; 2026-11-18, nitrostack@87b44513)
- [x] **C-5** Theme, input actions, focus, widget foundations, gallery and goldens (01 §C-5; 2026-11-18, nitrostack@a6022524)
- [x] **C-6** Widgets, in the order the RE needs them (01 §C-6; 2026-11-18, nitrostack@7a11b19d):
  - [x] C-6.1 Split (2026-11-18, nitrostack@12bdb0a)
  - [x] C-6.2 ScrollView (2026-11-18, nitrostack@914bfd20)
  - [x] C-6.3 TreeView (2026-11-18, nitrostack@dd2e0e6c)
  - [x] C-6.4 ListView + Picker (2026-11-18, nitrostack@04e8b424)
  - [x] C-6.5 TextField (2026-11-18, nitrostack@32dae0c9)
  - [x] C-6.6 ContextMenu + MenuBar (2026-11-18, nitrostack@318afe09)
  - [x] C-6.7 ConfirmDialog (2026-11-18, nitrostack@ddbd9dbd)
  - [x] C-6.8 TabStrip + TabStack (2026-11-18, nitrostack@b9c2956d)
  - [x] C-6.9 Toast, ProgressCard, StatusBar (2026-11-18, nitrostack@f5d98d7a)
  - [x] C-6.10 Text rules (2026-11-18, nitrostack@7a11b19d)
- [x] **C-7** CodeView: the read-only code pane widget (01 §C-7) (2026-11-18, nitrostack@21974a87)
- [ ] **C-8** Windows build (01 §C-8). *Optional, later; skipped by the user on 2026-11-18.*
- [x] **C-9** Performance comparison with the Zig stack (01 §C-9) (2026-11-18, nitrostack@d1990f6d)

### Lisp reverse-engineering program (nitroreverse@experimental)

- [x] **L-0** Branch, clean slate, oracle worktree, documents (02 §L-0). *Needs R-A1.* (2026-11-18, nitroreverse@fc371f8b)
- [x] **L-1** SBCL project skeleton, vendored dependencies, executable, tests (02 §L-1) (2026-11-18, nitroreverse@3ecc9728)
- [x] **L-2** FFI to the C stack + **GC and frame-time spike: decision gate** (02 §L-2). *Needs C-3.* (measured 2026-11-18, nitroreverse@a5fcbd55; user authorized continuing with unchanged GC settings; remeasure on real analysis results in L-4)
- [x] **L-3** Core: frame-thread rule, verb layer, undo timeline, agent and REPL sockets (02 §L-3; 2026-11-18, nitroreverse@891b363732)
- [x] **L-4** Model and binutils analysis, with parity against the Zig oracle (02 §L-4; 2026-11-18, nitroreverse@e5d20b21d7)
- [x] **L-5** Decompiler worker and pane cache (02 §L-5; 2026-11-18, nitroreverse@be082a4729)
- [ ] **L-6** Persistence: same files as today, round-trip parity (02 §L-6)
- [ ] **L-7** Renames, types, highlights, agent mirror (02 §L-7)
- [ ] **L-8** UI on stack widgets (02 §L-8). *Needs C-6 and C-7.*
- [ ] **L-9** Call graph, call-chain canvas, value traces (02 §L-9)
- [ ] **L-10** Compatibility adapters and the full parity run (02 §L-10)
- [ ] **L-11** User decision: replace the Zig nitroreverse or not (02 §L-11)

## Rules for experimental sessions (E1–E8)

- **E1 Not from memory (= M1).** Re-check every cited file:line before using it. Zig
  reference code is read from the same repo's `main` branch
  (`git show main:src/text/outline.zig`) or from `~/nitro` at SOURCE `0b1bfc48`.
- **E2 One goal per session.** Done = verified, logged, committed, pushed (`git push -u
  origin experimental` the first time), and ticked here.
- **E3 `main` is untouchable** from experimental sessions. No merges, rebases or pushes to
  `main`. The only merge happens in L-11, by user decision.
- **E4 Port behaviour, not code.** The Zig code shows *what* to reproduce: algorithms,
  formats, constants, test cases. Write idiomatic C or Lisp; do not transliterate line by
  line. Where the Zig behaviour is a known bug or a divergence listed in `../04-WIDGETS.md`,
  implement the canonical behaviour instead.
- **E5 Performance (D16)** and **caching (D17)** apply as written in the main
  `00-DECISIONS.md`. The C stack owns the performance goal; the Lisp program follows the
  responsiveness rule and the caching rule.
- **E6 Parity is measured.** The Zig reverse-engineering program is the oracle: same
  fixtures, same JSON outputs (L-4 onwards). Differences are either fixed, or listed as
  deliberate with a reason.
- **E7 Never write the user's real project files** before L-6 passes its round-trip test.
  Until then, run with `NITRO_RE_CONFIG` pointing at a temporary directory, and on copied
  fixture binaries.
- **E8 Stop and ask** (= M10): at the L-2 gate; when a dependency would need network
  access at build time; when a decision in `00-DECISIONS.md` turns out to be wrong.
- **E9 One worktree per branch, so agents can run in parallel.**
  - `~/Projects/nitrostack` and `~/Projects/nitroreverse` stay on `main` for the main-plan
    agents.
  - The experimental branches live in the worktrees from the table above, created in
    C-0 and L-0 with `git worktree add`.
  - Never `git switch` branches inside another agent's working directory.

## Prerequisites on this host (checked 2026-11-17)

| Need | State |
|---|---|
| `sbcl` | installed, SBCL 2.6.9 (`/usr/bin/sbcl`) |
| Quicklisp | present at `~/quicklisp`, with `cffi-20260101-git`, `alexandria-20241012-git`, `babel-20260101-git`, `trivial-features-20250622-git` (the source for vendoring in L-1) |
| SDL3 (system) | `sdl3` 3.4.18 installed; `pkg-config --modversion sdl3` → `3.4.18` |
| SDL3 headers vendored in nitro | 3.2.16. SDL_gpu there has HDR_EXTENDED_LINEAR, MAILBOX, `SDL_SetGPUAllowedFramesInFlight`, and only fence queries (`SDL_gpu.h` lines 1251–1253, 1284–1287, 3824, 4089) |
| `gcc`, `clang`, `make`, `pkg-config` | installed |
| `glslangValidator` | installed (SPIR-V) |
| `dxc`, `spirv-cross` | **not installed**; available in Arch `extra` (`directx-shader-compiler` 1.10.2605.37, `spirv-cross` 1.4.363). Needed only for C-8 (Windows) |
| `git-filter-repo` | installed (`c1511bf3728f`); dry run of all three extractions passed (`../05-MANIFEST.md` §1) |
