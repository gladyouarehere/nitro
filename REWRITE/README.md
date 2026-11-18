# REWRITE: split nitro into three repositories

**Status:** plan, ready to execute. Written 2026-11-17 from an inventory of `~/nitro` at
commit `0b1bfc48` (see "Source" below). Every number, line reference and file path in this
folder was measured on that commit. Re-check each one before acting on it (rule M1).

This is a **split plus a UI unification**. It is **not** a language rewrite: Zig 0.17.0
stays (decision D3). "REWRITE" is just the folder name.

## Why

1. **Context.** Questions about one product should not have to load the other product's
   code and documents. Today `AGENTS.md` (997 lines), `PROGRESS.md` (6160 lines) and
   `GOAL.md` mix editor, reverse-engineering and graphics work.
2. **Coupling.** One Zig module rooted at `src/main.zig` lets any file import any other.
   The reverse surface imports `editor/input.zig`, `editor/picker.zig` and
   `core/harness.zig`. Through `harness.zig` it compiles `editor/state.zig`, the rope and
   the command layer. The mode host (`framework/modes.zig`) runs both programs in one
   process and changes the process cwd on every tab switch.
3. **Behaviour drift.** The same component behaves differently in the two programs: tree
   Left/Right, picker clicks, double-click timing, context-menu wraparound, confirm keys,
   focus rings, dividers, colours and scrolling. Each program draws its own widgets and
   handles their keys itself. `04-WIDGETS.md` lists every difference with file:line
   evidence. The fix is one widget implementation in the stack that owns its behaviour
   (decision D10).

## Target repositories

| Repo | Local path | Remote (`origin`) | Binaries | Owns |
|---|---|---|---|---|
| **nitrostack** | `~/Projects/nitrostack` | `ssh://git@codeberg.org/waterfall/nitrostack.git` | `nitrostack-demo` | SDL3 window/input/IME, Vulkan + D3D12 renderers, analytic text, batcher, mesh, springs, pacing, `App` loop, capture, script driver, widgets, theme, smoke-window routing tools |
| **nitroedit** | `~/Projects/nitroedit` | `ssh://git@codeberg.org/waterfall/nitroedit.git` | `nitro`, `sidecar` | the editor: rope, commands, modal, LSP, tree-sitter, AI sidecar, terminal, notebooks, Markdown/PDF, sessions, installers |
| **nitroreverse** | `~/Projects/nitroreverse` | `ssh://git@codeberg.org/waterfall/nitroreverse.git` | `nitroreverse` | reverse-engineering surface: binutils/r2 workers, model, call/value views, control socket, agent mirror |

Dependencies may only point this way: `nitroedit → nitrostack ← nitroreverse`.
Never app → app, never stack → app (D1).

## Files in this folder

| File | Read it when |
|---|---|
| `README.md` | always first: status board, session rules, baseline |
| `00-DECISIONS.md` | always: settled decisions D1–D20 and their evidence |
| `01-NITROSTACK.md` | working in nitrostack (Phase A extraction, Phase B widgets) |
| `02-NITROREVERSE.md` | working in nitroreverse |
| `03-NITROEDIT.md` | working in nitroedit |
| `04-WIDGETS.md` | Phase B, or any change to UI interaction behaviour |
| `05-MANIFEST.md` | when creating a repository, and whenever it is unclear where a file belongs |
| `EXPERIMENTAL/` | the C-stack + Common Lisp reverse-engineering experiment on `experimental` branches (D18). Read its own README |

## How to hand this to an agent

Use one agent session per goal. Prompt template (replace the file and repo):

> Read `~/nitro/REWRITE/README.md`, `~/nitro/REWRITE/00-DECISIONS.md` and
> `~/nitro/REWRITE/01-NITROSTACK.md` completely, and the parts of `05-MANIFEST.md` the goal
> cites. Execute the first unchecked goal on the status board in README.md that belongs to
> nitrostack. Follow its steps, run its verification, log it, commit and push. Then tick its
> box in README.md.

Run the goals in board order. A goal may start only when every goal above it is ticked,
except where the board marks goals as parallel.

## Status board

Tick a box only when the goal's "Done when" list is fully true. Add the date and the
target repo's commit hash, like this:
`- [x] S-A1 … (2026-11-18, nitrostack@abc1234)`.

### Phase A: split, with zero behaviour change

- [x] **S-A1** Create nitrostack from history (01 §S-A1) (2026-11-17, nitrostack@92a402d3)
- [ ] **S-A2** nitrostack standalone build and exported module (01 §S-A2)
- [ ] **S-A3** Public API root, window app id, and dropping the mode host (01 §S-A3)
- [ ] **S-A4** `nitrostack-demo` as an external consumer (01 §S-A4)
- [ ] **S-A5** Stack tests: parity count (01 §S-A5)
- [ ] **S-A6** Tools and provisioning scripts (01 §S-A6)
- [ ] **S-A7** nitrostack documents (01 §S-A7)
- [ ] **S-A8** nitrostack Phase A verification and first push (01 §S-A8)
- [x] **R-A1** Create nitroreverse from history (02 §R-A1) (2026-11-18, nitroreverse@af704363; local only, run before S-A8 on the user's instruction)
- [ ] **R-A2** Build on `../nitrostack` (02 §R-A2)
- [ ] **R-A3** Rewrite imports, compat input, drop the mode host (02 §R-A3)
- [ ] **R-A4** `nitroreverse` entry point and CLI rename (02 §R-A4)
- [ ] **R-A5** Tests and fixtures: parity count (02 §R-A5)
- [ ] **R-A6** Documents, provisioning, install (02 §R-A6)
- [ ] **R-A7** nitroreverse Phase A verification and first push (02 §R-A7)
- [ ] **E-A1** Create nitroedit from history (03 §E-A1). *The E-A goals may run in parallel with the R-A goals once S-A8 is ticked (different repos); X-A1 needs both.*
- [ ] **E-A2** Build on `../nitrostack` (03 §E-A2)
- [ ] **E-A3** Rewrite stack imports (03 §E-A3)
- [ ] **E-A4** Remove reverse dispatch and the mode host (03 §E-A4)
- [ ] **E-A5** Tests: parity count, headless determinism (03 §E-A5)
- [ ] **E-A6** Tools, installers, provisioning (03 §E-A6)
- [ ] **E-A7** nitroedit documents (03 §E-A7)
- [ ] **E-A8** nitroedit Phase A verification, goldens, first push (03 §E-A8)
- [ ] **E-A9** Switch the user's installed `nitro` to nitroedit (03 §E-A9; **ask the user first**)
- [ ] **X-A1** Archive nitro: pointer in `~/nitro/README.md`, cross-repo parity sum (README §X-A1)

### Phase B: one behaviour per widget

**Paused (D18)** until the user decides the EXPERIMENTAL path. If the C stack wins, these
rounds are done once, in C.

Each round W-n has three parts in this order: **.S** (stack implements, with headless tests
and a gallery golden), **.R** (nitroreverse adopts and deletes its own code), **.E**
(nitroedit adopts and deletes its own code). A round is done only when all three are ticked.
Canonical behaviour comes from `04-WIDGETS.md`.

- [ ] **W-0.S** Foundations: input actions, script driver and common flags, theme tokens, focus manager, idle skipping in `App`, gallery program (01 §W-0)
- [ ] **W-0.R** nitroreverse adopts W-0 and deletes `src/compat/` (02 §R-B)
- [ ] **W-0.E** nitroedit adopts the theme tokens and the stack script driver (03 §E-B)
- [ ] **W-1** Divider / Split (.S [ ] .R [ ] .E [ ])
- [ ] **W-2** ScrollView (.S [ ] .R [ ] .E [ ])
- [ ] **W-3** ListView + Picker overlay (.S [ ] .R [ ] .E [ ])
- [ ] **W-4** TreeView + find / filter (.S [ ] .R [ ] .E [ ])
- [ ] **W-5** TextField (.S [ ] .R [ ] .E [ ])
- [ ] **W-6** ContextMenu + MenuBar, both reusable (.S [ ] .R [ ] .E [ ])
- [ ] **W-7** ConfirmDialog (.S [ ] .R [ ] .E [ ])
- [ ] **W-8** TabStrip + TabStack (.S [ ] .R [ ] .E [ ])
- [ ] **W-9** Toast, ProgressCard, StatusBar (.S [ ] .R [ ] .E [ ])
- [ ] **W-10** Text interaction rules: word, double-click, hover word, selection, copy, zoom (.S [ ] .R [ ] .E [ ])

### Phase C: after unification (scope only; plan it when Phase B is done)

- [ ] **E-C1** Editor frame loop onto `App` (03 §E-C)
- [ ] **E-C2** Decompose `editor/run.zig` (17,292 lines) along the widget seams (03 §E-C)

## Rules for every migration session (M1–M10)

These come on top of each target repo's own `AGENTS.md` rules.

- **M1 Not from memory.** Before each step, open the file and lines it cites, at SOURCE:
  `git -C ~/nitro show 0b1bfc48:<path>`. If reality differs from this folder, stop. Write
  the difference into the target repo's `PROGRESS.md`, correct the doc in
  `~/nitro/REWRITE/`, commit that correction in `~/nitro`, then continue.
- **M2 One goal per session.** A goal is done when it is verified, logged in the target
  repo's `PROGRESS.md`, committed, pushed, and ticked here.
- **M3 `~/nitro` is read-only** except for `REWRITE/` (status board and corrections) and, in X-A1, `README.md`. Never run
  `git filter-repo`, `reset`, `rebase` or branch deletion in `~/nitro`. Filter only fresh
  clones inside `~/Projects`.
- **M4 Phase A changes no behaviour.** Allowed: moving files; rewriting import paths; build
  files; removing the mode host (D8); the CLI and binary rename (D6); the app id (D6);
  documents. Everything else waits for Phase B, or needs a written decision first.
- **M5 Parity is measured.** Compare against the baseline table below. A test that
  disappears is a failure unless its removal is listed by name in the goal.
- **M6 Moves and edits in separate commits**, so `git log --follow` and blame keep working.
- **M7 Stack first.** For a cross-repo change: commit and push nitrostack, then update the
  app's `NITROSTACK_REV` (D4) in the same session.
- **M8 Smoke windows** go only through `nitrostack/tools/visual/with-routing.sh`, which is
  pid-scoped. Never install a global Hyprland rule outside the golden suite. Source rules:
  `~/nitro/AGENTS.md` lines 772–836.
- **M9 Never install over the user's `nitro`** before E-A9. Every nitroedit build passes
  `-Dsystem-install=false`, because a native `zig build` otherwise installs into
  `/usr/local` or the `nitro` found on PATH (`~/nitro/build.zig` lines 51–53, 86–101).
- **M10 Stop and ask the user** when:
  - a remote is not empty;
  - `git filter-repo` is missing;
  - a new open question blocks the goal (Q1–Q3 were answered on 2026-11-17);
  - a test count differs from expectation without a listed reason;
  - a step would write outside the three repos and `~/nitro/REWRITE/`.

## Source

- Repository: `~/nitro`, branch `feature/reverse-engineering`.
- **SOURCE = `0b1bfc4809e6e7940cf99a4461ef8df705975b17`** ("style(re): softer focus outline
  with more padding", 2026-11-17).
- `main` (`911cce93`) is an ancestor of SOURCE: `main` is 0 commits ahead and SOURCE is 51
  ahead. Worktree branch `refactor/reusable-framework` (`~/nitro-framework`) is fully
  contained. No remote branch has commits that SOURCE lacks (checked 2026-11-17).
- Commits on top of SOURCE in `~/nitro` may touch only `REWRITE/`, plus `PROGRESS.md`
  (the planning log entry) and, in X-A1, `README.md`. None of those three is ported. Check
  with `git -C ~/nitro diff --stat 0b1bfc48 HEAD -- . ':!REWRITE' ':!PROGRESS.md' ':!README.md'`,
  which must print nothing. If it prints anything, list those commits under "Source delta"
  below and port them by hand.

### Source delta (commits after SOURCE that must be ported)

| nitro commit | Files | Ported to | Status |
|---|---|---|---|
| none yet | | | |

## Baseline at SOURCE (measured 2026-11-17, this host, Zig 0.17.0)

| Check | Command (in `~/nitro`) | Result |
|---|---|---|
| Unit tests | `zig build test -Dsystem-install=false --summary all` | **883 total: 881 pass, 2 skip**, 25/25 steps; sidecar tests passed (cached run); installer and launcher tests OK |
| Linux build | `zig build -Dsystem-install=false --prefix <tmp>` | exit 0 |
| Windows cross build | `zig build -Dtarget=x86_64-windows-gnu -Doptimize=fast -Dsystem-install=false --prefix <tmp>` | exit 0: `nitro.exe`, `sidecar.exe`, `SDL3.dll`, OFL notice |
| Headless replay | `nitro replay 12345 20000` | `final_bytes=20171 content_hash=144782414949114604 display_hash=5684602935214553858 generation=13546` |
| Headless stream | `nitro stream` | `stream: frames=51 revealed=41B spans=41 peak_spans=6 committed=true … static_match=true arena_growth=0` and `collapse: frames=12 collapsed=18cp … shortened_match=true committed=true` |
| Headless morph | `nitro morph` | `morph: anchored=7B rediff_start=7 typewriter_runs=6 delete_runs=2 insert_runs=6 morphs=6 prefix_wiggle=0B final_match=true committed=true arena_growth=0` |

**Test blocks per destination**, counted with `grep -c '^\s*test "'`. This counts source
blocks, not runner results: Windows-only files such as `gpu/dx12.zig` (15 blocks) do not
compile on Linux.

| Destination | Files | Test blocks |
|---|---|---|
| nitrostack | platform, gpu, text, ui, framework (app, pacing, demo, root), core/spsc, core/math, editor/fuzzy (9), editor/picker (19) | 143 (dx12: 15) |
| nitroreverse | `src/reverse/*.zig` | 120 |
| nitroreverse compat copies | editor/keymap (8), editor/input (1); `core/harness` copied without its tests | 9 (also stay in nitroedit) |
| nitroedit | editor (without fuzzy and picker), buffer, lsp, ai, scheme, clojure, core/harness, main.zig | 639 |
| nitroedit sidecar | `sidecar/src/*.zig` | 33 |
| not carried | framework/modes (8), framework/fiber (1), modes_setup (0) | 9 |

**Parity rule for the src test runners (X-A1):**

    stack_total + edit_total + reverse_total = 883 − 9 (mode host dropped) + 9 (compat duplicates) = 883

Here a total is pass + skip as printed by `--summary all`. Any other sum must be explained
test by test in the X-A1 log.

## Answered questions (user, 2026-11-17)

- **Q1 Focus model → keyboard focus follows the pointer between panes (D19).** The
  user's reason: a key aimed at a pane (RE `c`, `x`, `h`, scrolling, …) should act on
  the pane under the pointer, which is visibly highlighted. Clicking into the assembly
  pane just to target it would select some instruction nobody meant to select and
  destroy the context.
  - The rules, including text-entry stickiness and drags, are in `04-WIDGETS.md`
    §0 "Focus".
  - The pane ring is the RE style the user tuned (`0b1bfc48`).
- **Q2 Mode tabs → dropped; no program switching.** The stack still builds the means
  for such UIs, for later features (D20):
  - a reusable **TabStack**: panes stacked behind tabs (W-8);
  - a reusable **MenuBar** (W-6).
- **Q3 Binary name → `nitroreverse`**, the same as the repo. The CLI changes from
  `nitro re X` to `nitroreverse X`. On-disk paths and environment variables do not
  change (D7).

## X-A1: archive nitro (after E-A8, before Phase B)

1. In each of the three repos, run the src test runner with `--summary all` and record the
   totals. Check the parity rule above and log the three totals and the sum in nitroedit's
   `PROGRESS.md`.
2. Prepend a short notice to `~/nitro/README.md`: the project now lives in the three repos
   (give their paths and remotes); `~/nitro` is archived at SOURCE plus `REWRITE/`. Commit
   and push on `feature/reverse-engineering`. Do not merge into `main` and do not delete
   branches. Branch policy stays with the user.
3. Tick X-A1.

## Glossary

- **SOURCE**: the nitro commit above. All extraction starts from it.
- **Phase A**: mechanical split. Every program behaves exactly as at SOURCE, except the
  listed removals (D8) and renames (D6).
- **Phase B**: unification. Stack widgets own interaction behaviour, and the apps delete
  their copies.
- **compat**: the temporary copy of editor input files inside nitroreverse
  (`src/compat/`). It exists only from R-A1 until W-0.R.
- **gallery**: the stack sample program that shows every widget in deterministic scenes
  for golden captures (W-0.S).
