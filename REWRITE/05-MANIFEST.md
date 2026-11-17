# 05 — Manifest: where every file, document section and import goes

**Authority.** The machine-readable files in `REWRITE/paths/` decide. This document explains
them. If the two ever disagree, the files win: fix this document (rule M1).

| File | Use |
|---|---|
| `paths/stack.paths` | `git filter-repo --force --paths-from-file` for nitrostack |
| `paths/reverse.paths` | same, for nitroreverse |
| `paths/edit.exclude` | `git filter-repo --force --invert-paths --paths-from-file` for nitroedit |
| `paths/expected/nitrostack.files` | exact sorted `git ls-files` after filtering nitrostack (1673 lines) |
| `paths/expected/nitroreverse.files` | same, nitroreverse (26 lines) |
| `paths/expected/nitroedit.files` | same, nitroedit (316 lines) |

These lists were simulated on 2026-11-17 against `git ls-tree -r 0b1bfc48`, which has 2012
files:
- nitrostack: 1673 files (74 outside `vendor/`, 1599 vendored);
- nitroreverse: 26 files (none vendored);
- nitroedit: 316 files (175 outside `vendor/`, 141 vendored);
- not carried: 10 files (§4).

Eight files are carried into two repos (§5). Every SOURCE file is covered.

---

## 1. Creating a repository (shared procedure)

Fill in `REPO` (nitrostack | nitroreverse | nitroedit) and the filter command from the table
above. Every step is a stop point. If a check fails, stop and ask the user (M10).

```sh
REPO=nitrostack
SOURCE=0b1bfc4809e6e7940cf99a4461ef8df705975b17

command -v git-filter-repo || echo "STOP: ask the user to run: sudo pacman -S git-filter-repo"
test ! -e ~/Projects/$REPO || echo "STOP: ~/Projects/$REPO already exists; ask the user"
git -C ~/nitro cat-file -e $SOURCE^{commit} && echo "source present"

git -C ~/Projects clone --no-local --single-branch --branch feature/reverse-engineering ~/nitro $REPO
cd ~/Projects/$REPO
git checkout -B main $SOURCE
git branch -D feature/reverse-engineering
git remote remove origin           # otherwise filter-repo turns origin's branches back into local ones
git filter-repo --force --paths-from-file ~/nitro/REWRITE/paths/stack.paths   # per-repo command
git ls-files | diff - ~/nitro/REWRITE/paths/expected/$REPO.files && echo "file list OK"
git for-each-ref --format='%(refname)'   # must print only refs/heads/main
git log --oneline | wc -l          # record in PROGRESS: preserved commits (dry run: 53 / 68 / 174)
git remote -v                      # must print nothing
git remote add origin ssh://git@codeberg.org/waterfall/$REPO.git
git ls-remote origin               # must print nothing (an empty remote); otherwise STOP
```

**Dry run (2026-11-17, git-filter-repo `c1511bf3728f`, on scratch clones).** This exact
procedure produced, for all three repos:
- a file list identical to the expected list, renames included (one pass);
- only `refs/heads/main`, a clean tree, and 53 (nitrostack), 68 (nitroreverse) and
  174 (nitroedit) commits;
- rename history that follows the moved files, for example
  `git log --follow src/widgets/picker.zig` shows 10 commits.

Without the `git remote remove origin` line, filter-repo re-created a local
`feature/reverse-engineering` branch from the remote-tracking ref. If any check differs
from these numbers, stop and ask (M10).

Do not push yet. Each repo's last Phase A goal (S-A8, R-A7, E-A8) does the first push,
after verification.

`--force` is needed because the `checkout -B`, `branch -D` and `remote remove` above make
the clone "not fresh" in filter-repo's eyes. That is safe only because it is a disposable clone
(rule M3).

## 2. nitrostack: the 74 files outside `vendor/`

`old → new` marks a rename made by `stack.paths`. All other files keep their SOURCE path.

| SOURCE path | In nitrostack | Note |
|---|---|---|
| `build.zig`, `build.zig.zon` | same | carried for history; rewritten in S-A2 |
| `build_sdl3_sources.zig` | same | SDL3 source list, unchanged |
| `LICENSE`, `THIRD_PARTY.md`, `.gitignore`, `.gitattributes` | same | trimmed in S-A7 |
| `src/platform/root.zig`, `src/platform/sdl.zig` | same | |
| `src/gpu/{capture,dx12,root,types,vulkan,vulkan_c,vulkan_load}.zig` | same | |
| `src/gpu/shaders/*` (37 files: GLSL, SPIR-V, HLSL, CSO, D3D12-NOTES.md) | same | committed blobs, regenerated only with the glslang command in nitro `AGENTS.md` 841–850 |
| `src/text/{default_font,outline,root,shape}.zig`, `src/text/stb_impl.c` | same | |
| `src/ui/{anim,batcher,mesh,root,split,spring}.zig` | same | |
| `src/framework/{app,pacing,root}.zig` | same | `root.zig` loses its `pub const modes` line (S-A3) |
| `src/framework/demo.zig` | → `examples/demo/demo.zig` | becomes an external consumer (S-A4) |
| `src/core/spsc.zig`, `src/core/math.zig` | same | `core/root.zig` stays in nitroedit; S-A3 writes a new stack `src/core/root.zig` |
| `src/editor/fuzzy.zig` | → `src/widgets/fuzzy.zig` | |
| `src/editor/picker.zig` | → `src/widgets/picker.zig` | its relative imports (`../core/spsc.zig`, `fuzzy.zig`) still resolve at the same depth |
| `tools/visual/with-routing.sh`, `tools/visual/test-routing.py` | same | gains `--class` (S-A6) |
| `vendor/VENDOR.md` | same | trimmed to the stack sections (§7) |

Vendor directories in nitrostack:
- `vendor/SDL3/` (1453 files)
- `vendor/SDL3-windows-3.4.14/` (89)
- `vendor/Vulkan-Headers/` (51)
- `vendor/fonts/` (4)
- `vendor/stb/stb_truetype.h`

## 3. nitroreverse: all 26 files

| SOURCE path | In nitroreverse | Note |
|---|---|---|
| `src/reverse/*.zig` (14 files) | `src/*.zig` | flattened; same-directory imports such as `@import("model.zig")` are unchanged |
| `src/reverse/testdata/{demo.c,demo_cpp.cpp,demo_linked.c,libfixture.c}` | `src/testdata/…` | |
| `tools/reverse/build-fixtures.sh` | `tools/build-fixtures.sh` | line 10 `src="$script_dir/../../src/reverse/testdata"` must become `src="$script_dir/../src/testdata"` (R-A2) |
| `src/editor/input.zig` | `src/compat/input.zig` | temporary (D1); deleted in W-0.R |
| `src/editor/keymap.zig` | `src/compat/keymap.zig` | temporary; deleted in W-0.R |
| `src/core/harness.zig` | `src/compat/events.zig` | temporary; R-A3 cuts it down to `InputEvent`, `MousePoint`, `MouseButton`, `MouseWheel` (drops `Harness`, `DisplayList`, `runScript` and its 9 tests, and the `editor/state.zig` import) |
| `REVERSE_ENGINEERING.md` | same | entry points rewritten in R-A6 |
| `LICENSE`, `.gitignore`, `.gitattributes` | same | trimmed in R-A6 |

New files written in Phase A (no history): `build.zig`, `build.zig.zon`, `src/main.zig`
(the `nitroreverse` entry), `NITROSTACK_REV`, `tools/check-stack.sh`, `AGENTS.md`, `GOAL.md`,
`PROGRESS.md`, `README.md`, `DEPENDENCIES.md`, `THIRD_PARTY.md`, and the provisioning
scripts (R-A6).

## 4. Not carried (10 files)

| SOURCE path | Reason |
|---|---|
| `src/framework/modes.zig`, `src/framework/fiber.zig`, `src/modes_setup.zig` | D8: mode host dropped |
| `.tasks/.gitattributes`, `.tasks/.gitignore`, `.tasks/config.json`, `.tasks/log.ndjson` | local task-tool state of the old repo |
| `was.scm`, `hello.scm`, `main.py` | user scratch files at the repo root; ask the user before moving them anywhere |

`BUGS/1.md` ("the text in the editor pane looks burry fix it") and `tasks.md` (an Explorer
reveal-path feature request) are editor notes. They go to nitroedit.

## 5. Files carried into two repos

Each copy keeps its history. Each copy is then trimmed to its own repo at HEAD.

| File | Repos | Trim |
|---|---|---|
| `build.zig`, `build.zig.zon` | stack, edit | rewritten per repo (S-A2, E-A2) |
| `LICENSE` | all three | unchanged, MIT |
| `.gitignore`, `.gitattributes` | all three | keep the generic entries (`zig-out/`, `.zig-cache/`); editor-only entries (`*.nitro-lock`, `*.nitro-wal*`, `.ruff_cache/`, `/tags`, `node_modules/`) only in nitroedit |
| `THIRD_PARTY.md` | stack, edit | rows for the vendor directories each repo holds (§7) |
| `vendor/VENDOR.md` | stack, edit | sections per §7 |
| `src/editor/input.zig`, `src/editor/keymap.zig`, `src/core/harness.zig` | edit (original), reverse (compat) | see §3 |

## 6. nitroedit: the 175 files outside `vendor/` (everything else)

The exact list is `paths/expected/nitroedit.files`. In groups:

- **Root:** `AGENTS.md`, `GOAL.md`, `PROGRESS.md`, `README.md`, `DEPENDENCIES.md`,
  `EXTENDING.md`, `THIRD_PARTY.md`, `LICENSE`, `BUGS/1.md`, `tasks.md`, `build.zig`,
  `build.zig.zon`, `build_windows.ps1`, `install_{arch,fedora,debian}_dependencies.sh`,
  `examples/experiment_lab.ipynb`, `.gitignore`, `.gitattributes`.
- **Code:**
  - `src/main.zig`, `src/tests.zig`, `src/core/{harness,root}.zig`;
  - `src/editor/**` (every file except `fuzzy.zig` and `picker.zig`), including its `.c`,
    `.lua`, `.py` and `.sh` assets;
  - `src/buffer/**`, `src/lsp/**`, `src/ai/**`, `src/scheme/**`, `src/clojure/**`,
    `src/extensions/**`;
  - `sidecar/src/*.zig`.
- **Tools:**
  - `tools/install-system.sh`, `tools/nitro-launcher.sh`, `tools/nitro.desktop`,
    `tools/test-install-system.sh`, `tools/test-launcher.py`,
    `tools/test-notebook-output.py`;
  - `tools/lsp/**`, `tools/go/**`, `tools/languages/**`;
  - `tools/visual/regress.sh`, `tools/visual/golden/*.png` (8 goldens).
- **Vendor:**
  - `vendor/lua54/` (64 files), `vendor/md4c/` (5);
  - `vendor/tree-sitter/` (48), `vendor/tree-sitter-c/` (3), `vendor/tree-sitter-cpp/` (7),
    `vendor/tree-sitter-python/` (6), `vendor/tree-sitter-scheme/` (3),
    `vendor/tree-sitter-clojure/` (3);
  - `vendor/stb/stb_image.h` (used by `src/editor/notebook_png.c`);
  - `vendor/VENDOR.md`.

At HEAD, E-A7 replaces `PROGRESS.md` with a fresh log (D11). The old log stays in the git
history.

## 7. Vendor documentation split

`vendor/VENDOR.md` section headings, by SOURCE line:

| Line | Section | nitrostack | nitroedit |
|---|---|---|---|
| 5 | JetBrains Mono Nerd Font | ✔ | |
| 21 | tree-sitter-cpp | | ✔ |
| 35 | Vulkan-Headers | ✔ | |
| 49 | stb_truetype | ✔ | |
| 63 | stb_image | | ✔ |
| 76 | SDL3 | ✔ | |
| 105 | SDL3 Windows devel/runtime | ✔ | |
| 128–229 | tree-sitter runtime, -c, -scheme, -clojure, -python | | ✔ |
| 230 | Lua 5.4.9 | | ✔ |
| 241 | MD4C | | ✔ |

`THIRD_PARTY.md` table rows follow the same split. The Vulkan-Headers MIT election
paragraph goes to nitrostack. The "Redistributing binaries" section goes to both, each with
its own components. nitroedit adds: "the OFL font notice and Windows `SDL3.dll` come from
nitrostack".

## 8. Document section mapping (SOURCE line numbers)

### `AGENTS.md` (997 lines)

| Lines | Content | Goes to |
|---|---|---|
| 1–21 | intro, documents table | rewritten per repo |
| 22–62 | rules 1–11 | all three; rule 7 replaced per D16 (stack: performance goal, apps: responsiveness rule); add rule 12 (D17 caching); rename files in rule texts where needed |
| 67–110 | Arch/Fedora/Debian provisioning | nitroedit (editor packages); nitrostack (graphics subset, S-A6); nitroreverse (RE subset, R-A6) |
| 113–119 | build/install/test commands | nitroedit; the stack and reverse equivalents are written new |
| 120, 123–143 | `nitro re …` commands, fixtures | nitroreverse, as `nitroreverse …` |
| 121 | `nitro` = RE menu (branch default) | dropped: bare `nitro` is the editor again, as on `main` |
| 122, 144–167, 171–178, 181–203 | editor commands | nitroedit |
| 160–166 | `--script`, `--capture`, `--window` grammar | nitroedit now; also nitrostack docs once W-0 moves the script driver |
| 168–169 | `tools/visual/regress.sh` | nitroedit |
| 170 | `tools/visual/with-routing.sh` | nitrostack (apps call `../nitrostack/tools/visual/with-routing.sh`) |
| 179 | `nitro graph` | nitroedit (`src/editor/graph.zig` scans source trees) |
| 180 | `nitro demo` | nitrostack, as `nitrostack-demo` |
| 206–254 | directory sessions, startup focus, divider dragging, presentation metadata | nitroedit; divider look and hit rules are also evidence in `04-WIDGETS.md` §1 |
| 255–278 | native Linux installation, launcher | nitroedit |
| 279–284 | Wayland-first with X11 fallback | nitrostack (platform behaviour) |
| 285–294 | positional launches | nitroedit |
| 295–322 | notebooks | nitroedit |
| 323–331 | Windows build | nitroedit (`build_windows.ps1`); nitrostack documents its own Windows cross build |
| 332–568 | keybinds, mouse, pickers, completion, Explorer, toasts, PDFs, Markdown, binary notice, ctags | nitroedit; widget behaviour cited in `04-WIDGETS.md` |
| 569–605 | Scheme, Clojure, extensions, format on save | nitroedit |
| 606–638 | jump landing, horizontal scroll, highlight continuity, undo floor, buffers | nitroedit |
| 639–678 | idle cost and frame pacing | nitrostack (mechanism: `paceFrame`, `fingerprintExcluding`, deadline wait); nitroedit keeps its measured numbers |
| 679–692 | following external file changes | nitroedit |
| 693–727 | modal editing, selection anchor | nitroedit |
| 728–754 | text crispness, fonts, `font_px` = em | nitrostack; the editor's `ui.json` persistence paragraph stays in nitroedit |
| 755–771 | persistence model | nitroedit |
| 772–836 | test-window routing on Hyprland | nitrostack (authoritative); apps link to it |
| 837–840 | device-loss fault injection | nitrostack |
| 841–850 | SPIR-V regeneration | nitrostack |
| 851–890 | bindless resource model, 3D pass, colour pipeline | nitrostack |
| 891–945 | Program layer, mode tabs | nitrostack, without mode tabs (D8) |
| 946–997 | repo layout | rewritten per repo |

### `GOAL.md` (524 lines)

| Lines | Content | Goes to |
|---|---|---|
| 1–23 | delivery rule, vision | nitroedit (editor vision); nitrostack and nitroreverse write their own short vision |
| 24–36 | performance contract | nitrostack only, reworded as a goal with practices and tools (D16); apps get the responsiveness rule |
| 38–62 | core decisions table | nitrostack: #1, 2, 3, 4, 6, 10, 12, 13, 16, 18, 19, 20 (rewritten: the program layer is now the stack repo). nitroedit: #1, 5, 7, 8, 9, 11, 14, 15, 17, and a pointer that #2–4, 6, 10, 12, 13, 16, 18–20 live in nitrostack. nitroreverse: #1 and a pointer to the stack decisions, plus its own decisions (R-A6) |
| 63–83 | architecture | nitroedit; the stack part is rewritten for nitrostack |
| 84–122 | risk register | split by subject: renderer, toolchain and IME risks → stack; the rest → editor |
| 127–130 | Phase 0 items | all three: toolchain pin, test command, dependency plan |
| 136, 142, 144, 149, 151, 155 | SDL3 window/IME, Wayland preference, Vulkan backend, glyphs, quad batcher, latency overlay | nitrostack (checked, keep the dates) |
| 163, 165 | spring engine, layout-stable animation layer | nitrostack |
| 215, 225, 226 | `font_px` em, sharpening, capture/script | nitrostack |
| 229–232 | analytic glyphs, HDR, bindless, 3D capability | nitrostack (232's graph *view* is noted as living in nitroedit) |
| 274, 277, 280, 282 | idle skipping, frame pacing, power-saver scrolling, pre-layout fingerprint | nitrostack mechanism + nitroedit items |
| 294 | grid fitting (open) | nitrostack |
| 467–474 | Phase 7, programs on the stack | nitrostack (the repo itself now fulfils it) |
| 475–505 | verification debt (RADV, display HDR, display timing, live IME) | nitrostack |
| everything else in 132–466, 507–524 | editor phases, non-goals, v0.1 definition of done | nitroedit |

### `DEPENDENCIES.md` (492 lines)

| Line | Section | Goes to |
|---|---|---|
| 3 | Windows x64 self-contained build | nitrostack (toolchain, SDL DLL) and nitroedit (`build_windows.ps1`) |
| 38 | Linux build and system installation | nitroedit (installer); nitrostack (glibc pin, dbus include paths) |
| 75 | Zig toolchain | all three (pin 0.17.0) |
| 102, 122, 239, 272 | SDL3, Vulkan, stb_truetype, fonts | nitrostack |
| 116, 146, 155, 247, 478 | Lua, tree-sitter, language tooling, notebook runtime, document viewing | nitroedit |
| 202 | reverse-engineering tooling | nitroreverse |
| 282, 294 | pin policy, resolution commands | all three, trimmed |
| 346, 369 | historical transcripts | stay only in `~/nitro` |

### Other documents

| Document | Goes to |
|---|---|
| `README.md` 112–127 "Programs on the same stack" | nitrostack `README.md` |
| `README.md` everything else | nitroedit `README.md` |
| `EXTENDING.md` | nitroedit; **delete lines 132–140** (mode tabs, D8) |
| `REVERSE_ENGINEERING.md` | nitroreverse; rewrite "Status" and "Entry points" (lines 1–27) and replace `nitro re` with `nitroreverse` everywhere |
| `PROGRESS.md` | not copied (D11); nitroedit keeps it only in history |

## 9. Import rewrite tables

In both apps, every relative import of a stack file becomes an access through the named
module: `const nitrostack = @import("nitrostack");`. The new spellings below assume the
public root that S-A3 creates. If S-A3 names something differently, update this table first.

### 9a. nitroedit: imports into the stack (measured at SOURCE with `git grep`)

**Relative imports from subdirectories.** Measured with:

    git -C ~/nitro grep -h -o '@import("\.\./\(core/spsc\|core/math\|platform\|gpu\|text\|ui\|framework\)[^"]*")' 0b1bfc48 -- src/editor src/lsp src/ai src/scheme src/clojure src/buffer src/core/harness.zig ':!src/editor/picker.zig' ':!src/editor/fuzzy.zig' | sort | uniq -c

| SOURCE import | Count | New spelling |
|---|---|---|
| `../core/spsc.zig` | 14 | `nitrostack.core.spsc`. Files: ai/client, clojure/client, scheme/client, lsp/client, lsp/lifecycle, editor/{document, file_tree_scan, notebook_kernel, notebook_view, persistence, remote_workspace, tags, tree_context, ui_preferences} |
| `../ui/batcher.zig` | 9 | `nitrostack.ui.batcher` |
| `../text/outline.zig` | 8 | `nitrostack.text.outline` |
| `../ui/root.zig` | 5 | `nitrostack.ui` |
| `../text/shape.zig` | 5 | `nitrostack.text.shape` |
| `../ui/spring.zig` | 3 | `nitrostack.ui.spring` (one of them is `editor/surface_scroll.zig`, which stays in nitroedit until W-2) |
| `../text/default_font.zig` | 3 | `nitrostack.default_font` |
| `../platform/sdl.zig` | 3 | `nitrostack.platform` (editor/graph, editor/input, editor/keymap) |
| `../gpu/root.zig` | 2 | `nitrostack.gpu` |
| `../ui/mesh.zig` | 1 | `nitrostack.ui.mesh` |
| `../gpu/vulkan.zig` | 1 | `nitrostack.gpu.backend`; editor/graph only. `gpu/root.zig` already exports `backend`, which is `vulkan.zig` on Linux; graph is Linux-only |
| `../gpu/capture.zig` | 1 | `nitrostack.gpu.capture` |
| `../framework/pacing.zig` | 1 | `nitrostack.pacing` |
| `../framework/modes.zig` | 1 | removed (D8); editor/run |
| `../core/math.zig` | 1 | `nitrostack.core.math`; editor/graph |
| **total** | **58** | |

**Root-level and directory-local imports** (different spellings, edit each by hand):

| File | SOURCE import | New |
|---|---|---|
| `src/main.zig` | `framework/demo.zig`, `framework/modes.zig`, `modes_setup.zig`, `reverse/cli.zig` | all removed (D6, D8) |
| `src/tests.zig` | `core/root.zig`, `platform/root.zig`, `framework/root.zig`, `gpu/root.zig`, `text/root.zig`, `ui/root.zig`, `reverse/root.zig` | keep `core/root.zig`; remove the others (the stack and nitroreverse test them) |
| `src/core/root.zig` | `spsc.zig`, `math.zig` | `nitrostack.core.spsc`, `nitrostack.core.math`, or drop the re-exports if nothing uses them through `core` |
| `src/editor/lsp_completion.zig`, `src/editor/root.zig` | `fuzzy.zig` | `nitrostack.widgets.fuzzy` |
| `src/editor/root.zig`, `src/editor/run.zig` | `picker.zig` | `nitrostack.widgets.picker` |

### 9b. nitroreverse: 15 import sites (measured at SOURCE, deduplicated per file)

| SOURCE import (from `src/reverse/`) | File(s) | New spelling |
|---|---|---|
| `../core/spsc.zig` | analysis, control | `nitrostack.core.spsc` |
| `../editor/picker.zig` | ui | `nitrostack.widgets.picker` |
| `../editor/input.zig` | ui | `compat/input.zig` (until W-0.R) |
| `../core/harness.zig` | ui | `compat/events.zig` (until W-0.R) |
| `../framework/modes.zig` | ui | removed (D8) |
| `../framework/root.zig` | ui | `nitrostack` (the module root) |
| `../gpu/capture.zig` | ui | `nitrostack.gpu.capture` |
| `../platform/sdl.zig` | ui | `nitrostack.platform` |
| `../text/outline.zig` | callview, ui | `nitrostack.text.outline` |
| `../text/shape.zig` | callview, ui | `nitrostack.text.shape` |
| `../ui/batcher.zig` | callview, ui | `nitrostack.ui.batcher` |
| `../ui/split.zig` | ui | `nitrostack.ui.split` |
| `../ui/spring.zig` | callview | `nitrostack.ui.spring` |

Inside `src/compat/`:
- `keymap.zig` and `input.zig` import `../core/harness.zig` → `events.zig`;
- they import `../platform/sdl.zig` → `nitrostack.platform`;
- `input.zig` imports `keymap.zig`, unchanged.
