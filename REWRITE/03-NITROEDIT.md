# 03 — nitroedit: the editor

Read first: `README.md`, `00-DECISIONS.md`, and `05-MANIFEST.md` §1, §5, §6, §8, §9a.
Phase B also needs `04-WIDGETS.md` and the matching nitrostack round.

**Prerequisites:** S-A8 is ticked. The R-A and E-A goals are independent and may run in
parallel; X-A1 needs both.

## Mission and boundary

`nitro` is the AI-native code editor: the rope, the command layer, modal editing, LSP,
tree-sitter, the AI sidecar, the terminal, notebooks, Markdown/PDF, sessions and the
installers. Its vision and roadmap come from nitro `GOAL.md` (the editor rows of
`05-MANIFEST.md` §8). Performance follows D16: the stack owns it, and the editor follows
the responsiveness rule.

It depends only on nitrostack. It contains no reverse-engineering code and no mode host.
The binaries keep their names: `nitro` and `sidecar` (D6). Every on-disk path is
unchanged (D7).

**Hard safety rule (M9):** until E-A9, every build passes `-Dsystem-install=false`. The
user's installed `nitro` must keep working throughout the migration.

## Target layout after Phase A

The same tree as nitro, minus the stack and reverse parts:
- `src/{main,tests}.zig`
- `src/core/{harness,root}.zig`
- `src/editor/` (without `fuzzy.zig`, `picker.zig`)
- `src/{buffer,lsp,ai,scheme,clojure,extensions}/`
- `sidecar/src/`
- `tools/` (installer, launcher, lsp, go, languages, visual/regress.sh + goldens)
- `vendor/{lua54,md4c,tree-sitter*,stb/stb_image.h}`
- root docs and scripts
- new: `NITROSTACK_REV` and `tools/check-stack.sh`.

---

## Phase A goals

### E-A1. Create the repository from history

1. Run `05-MANIFEST.md` §1 with `REPO=nitroedit` and
   `git filter-repo --force --invert-paths --paths-from-file ~/nitro/REWRITE/paths/edit.exclude`.
2. Check `git ls-files | diff - ~/nitro/REWRITE/paths/expected/nitroedit.files`: no output
   (316 files).
3. `PROGRESS.md` is still nitro's 6160-line log at this point. Leave it until E-A7. Put
   the session log for E-A1…E-A6 in a temporary `MIGRATION-LOG.md`, which E-A7 folds
   into the fresh `PROGRESS.md` and deletes. Commit locally. Do not push.

### E-A2. Build on `../nitrostack`

Start from `git -C ~/nitro show 0b1bfc48:build.zig`.

**Keep:**
- target and optimize options; prefer the stack's exported target helper, if R-A2
  established one;
- the `system-install` and `system-prefix` options and the install step (lines 49–101);
- the `ai` module, the sidecar executable and its tests (63–83, 140–142);
- `test-install` (130–138);
- the src test step (104–109).

**Editor module** (replaces `coreModule`):
- `link_libc`, `addImport("nitrostack", stack)`;
- md4c (2 C files + include), the tree-sitter runtime + C, C++, Python and Scheme grammars,
  `src/editor/clojure_parser.c`, `src/editor/notebook_png.c` with the `vendor/stb`
  include (for `stb_image.h`), `src/editor/lua_budget.c`, the Lua sources with their
  flags;
- translate-c: `c_markdown`, `c_lua`, `c_tree_sitter`, `c_time`, and non-Windows
  `c_terminal`. These five are the only `c_*` modules editor files import (measured:
  `grep -rhoE '@import\("c_[a-z_]+"\)'` over the editor directories).

**Remove** (now in nitrostack, or dropped):
- SDL3 sources and includes, the Vulkan headers, `stb_impl.c`, the `bundled_font` module;
- `c_sdl`, `c_stb`, `c_vulkan`, `c_ucontext`;
- the dbus include discovery;
- the RE fixture step (111–129).

**Install files:** `JetBrainsMonoNerdFont-OFL.txt` from
`dep.path("vendor/fonts/jetbrains-mono-nerd/OFL.txt")`, and on Windows `SDL3.dll` from
`dep.path("vendor/SDL3-windows-3.4.14/bin/SDL3.dll")`.

**System paths:** start **without** `/usr/lib` and `/usr/include`. Add one back only if a
header or library is then missing, and record which one.

**`build.zig.zon`:** keep `.name = .nitro`, so the existing fingerprint (`0x35f22189d09aa219`)
stays valid; the name matches the binary. Add
`.dependencies = .{ .nitrostack = .{ .path = "../nitrostack" } }`. Remove `vendor`
directories that left from `.paths`.

Also add `NITROSTACK_REV` and `tools/check-stack.sh` (D4).

**Done when:** the build graph resolves; the editor's C sources compile.

### E-A3. Rewrite stack imports

Apply every row of `05-MANIFEST.md` §9a, the 58 relative sites plus the root-level and
local ones. Do one mechanical commit per target path, so review is easy (M6).
`editor/surface_scroll.zig` stays in nitroedit until W-2; only its spring import changes.

**Done when:** a grep for relative imports of the stack, exactly as in §9a, finds nothing.

### E-A4. Remove reverse dispatch and the mode host

At SOURCE on Linux, every editor window ran hosted (`src/main.zig` 707–711). Keep the
non-hosted branches, which are the Windows code paths at SOURCE.

1. **`src/main.zig`:**
   - Bare `nitro` → the editor, as on `main` (`911cce93:src/main.zig` 166–169:
     `runEditor(init, .{})`). This undoes the branch prototype default (SOURCE 172–179).
   - `re` → print `nitro re moved to nitroreverse (~/Projects/nitroreverse)` to stderr and
     exit 2.
   - `demo` → print `nitro demo moved to nitrostack-demo (~/Projects/nitrostack)`, exit 2.
   - Keep both names in `isEditorPathArgument`'s reserved list (SOURCE 84–90), so they
     never open files named `re` or `demo`.
   - The `run` and positional paths (700–711): always call `runEditor`.
   - Delete the `modes` and `modes_setup` imports (888–889) and the `reverse` import.
2. **`src/editor/run.zig`**, SOURCE lines, keeping the non-hosted branch each time:

   | Line(s) | What to do |
   |---|---|
   | 125 | delete the import |
   | 5938–5965 | delete `hosted`, `borrowed`, `publishSurface`, shared-surface use |
   | 6255 | `renderer.uploadOutlines` |
   | 6483, 6879–6880, 12227 | delete the mode-signature tracking (it XORs into the redraw fingerprint) |
   | 6876 | delete `park` |
   | 6976–6977 | quit = `pumped.quit` |
   | 7004 | delete the `handleEvent` interception |
   | 8046, 8068, 8107, 10960 | delete the `cancelQuit` calls |
   | 10226–10230 | delete the `editor_mode` / `reverse_mode` handlers |
   | 13954 | delete `modes_mod.draw` |

3. **Events and commands:**
   - `src/core/harness.zig`: delete `editor_mode`, `reverse_mode`, `program_editor` and
     `program_reverse` (127–134), and their occurrences at 429–432.
   - `src/editor/palette.zig`: delete 84–85, 171–172 and 246–247.
   - `src/editor/keymap.zig`: restore the Alt+E and Alt+R branches and their tests to
     their behaviour before the mode host commit `ce4d5c75`. Shift+Alt+E and Shift+Alt+R
     return `null`. Check with
     `git -C ~/nitro show ce4d5c75^:src/editor/keymap.zig` (lines 70–80, 275–279,
     633–649).
4. `grep -rn 'modes_mod\|modes_setup\|reverse\|program_editor\|program_reverse\|editor_mode' src`
   must find only unrelated words (for example "reverse-order defers" in comments).

**Removed tests:** list by name every test deleted in this goal (keymap expectations,
palette tests) in the log. The parity sum (X-A1) allows only these.

### E-A5. Tests: parity count, headless determinism

1. `grep -rc '^\s*test "' src | awk -F: '{s+=$2} END {print s}'` = **639** minus the tests
   removed in E-A4. Sidecar: **33**.
2. `zig build test -Dsystem-install=false --summary all`: everything passes. Record the src
   runner pass/skip/total and the sidecar result. Add the row "nitroedit runner (E-A5)" to
   the README baseline.
3. `zig build test-install -Dsystem-install=false`: passes.
4. **Headless determinism.** These must equal the README baseline **exactly**:
   - `./zig-out/bin/nitro replay 12345 20000` → `final_bytes=20171 content_hash=144782414949114604 display_hash=5684602935214553858 generation=13546`
   - `./zig-out/bin/nitro stream` → the two baseline lines
   - `./zig-out/bin/nitro morph` → the baseline line

   Any difference means behaviour changed in Phase A. Find it before continuing.

### E-A6. Tools, installers, provisioning

1. `tools/visual/regress.sh` line 27 `ROUTER="$PWD/tools/visual/with-routing.sh"` →
   `ROUTER="${NITROSTACK_DIR:-$PWD/../nitrostack}/tools/visual/with-routing.sh"`, called
   with `--class nitro`.
2. `tools/nitro-launcher.sh`: unchanged. Its foreground subcommand list (line 14) never
   contained `re` or `demo`. Run `python3 tools/test-launcher.py`.
3. **Provisioning scripts:** first call `../nitrostack/install_<distro>_dependencies.sh`
   with the same flags (`--check`, `--yes`, `--with-zig`, `--with-ime`, `--no-driver`).
   Then handle only editor packages: `poppler` and the language prerequisites (`clang`,
   `curl`, `make`, `nodejs`, `npm`, `tar`, `xz`), plus the language compatibility flags.
   Remove what moved:
   - X11 dev packages, glslang and the Vulkan tools → stack;
   - `binutils` → nitroreverse.

   `bash -n` each script and run `--check`.
4. `build_windows.ps1`: document that `..\nitrostack` must exist beside the repo. Check
   that the cross build from Linux works (E-A8).

### E-A7. nitroedit documents

Follow `05-MANIFEST.md` §8.

- **`AGENTS.md`:**
  - nitro rules 1–11, with rule 7 replaced by the D16 responsiveness rule, plus rule 12
    = D17 caching (editor examples: highlighting, file scans, LSP results);
  - all editor rows of the AGENTS table: commands, sessions, keybinds, notebooks,
    persistence, modal, buffers, following files, idle numbers, Windows;
  - links to `../nitrostack/AGENTS.md` for routing, renderer internals, pacing mechanism
    and SPIR-V;
  - the D10 rule: UI behaviour comes from nitrostack widgets; never re-implement it;
  - repo layout.
- **`GOAL.md`:** the editor rows of the §8 GOAL table, with every original checkbox and
  date kept. Use the D16 responsiveness rule instead of the old contract; keep the measured
  numbers as history. Then add Phase B adoption rounds W-0…W-10 (.E) and Phase C (E-C1, E-C2) as
  unchecked items.
- **`README.md`:**
  - nitro README without "Programs on the same stack" (112–127; it moves to nitrostack);
  - add the D4 sibling-checkout instructions:
    `git clone …/nitrostack.git ~/Projects/nitrostack` beside nitroedit.
- **`EXTENDING.md`:** delete lines 132–140 (mode tabs). Everything else stays.
- **`DEPENDENCIES.md`:** the editor rows of §8, plus "graphics prerequisites:
  `../nitrostack/DEPENDENCIES.md`".
- **`THIRD_PARTY.md`, `vendor/VENDOR.md`:** §7.
- **`PROGRESS.md`:**
  - replace it with a fresh log (D11): Current Status, then the entries from
    `MIGRATION-LOG.md`, then a first entry pointing to `nitro@0b1bfc48` as history
    (`git log -p -- PROGRESS.md` in this repo shows the old log);
  - delete `MIGRATION-LOG.md`.

### E-A8. Phase A verification, goldens, first push

Record exact outputs in `PROGRESS.md`:

1. E-A5's checks again, on the final tree.
2. `zig build -Doptimize=fast -Dsystem-install=false`: OK.
3. `zig build -Dtarget=x86_64-windows-gnu -Doptimize=fast -Dsystem-install=false --prefix <tmp>`:
   OK, with `nitro.exe`, `sidecar.exe`, `SDL3.dll` and the OFL notice. This passed at
   SOURCE.
4. **Scripted smoke** through
   `../nitrostack/tools/visual/with-routing.sh --class nitro -- ./zig-out/bin/nitro run --frames 300 --type "hello" --capture /tmp/e.png`:
   exit 0.
5. **Goldens:** `tools/visual/regress.sh`.
   - It installs a compositor-global rule and refuses while any `nitro` window is open
     (nitro AGENTS 824–836). **Ask the user** to close their editors, or to approve a
     time.
   - First run it on the SOURCE build (`~/nitro`) to learn whether all 8 scenes pass
     there.
   - The goldens date from `85cfc2ac` (2026-09-17), before the mode host. The crop band
     starts at y=136 drawable px (regress.sh line 84), above which the removed
     Programs/Running menu was drawn. So expect: whatever passed at SOURCE passes now.
   - Record both runs. Never `--update` in Phase A.
6. `./zig-out/bin/nitro lsp-check tools/lsp/fixtures/bad.c diagnostics`, if clangd is
   installed. Same result as SOURCE.
7. `tools/check-stack.sh` passes. `git ls-remote origin` is empty. Then
   `git push -u origin main`. Tick E-A1…E-A8.

### E-A9. Switch the user's installed `nitro` to nitroedit (ask first)

1. Ask the user whether to replace the installed `nitro` now. Today `command -v nitro`
   resolves to an installation that `tools/install-system.sh` manages (`~/.local` or
   `/usr/local`; nitro AGENTS 255–278). Do this only with explicit approval.
2. With approval: run `zig build -Doptimize=fast` in nitroedit, without
   `-Dsystem-install=false`. The automatic install refreshes the installation found on
   PATH. Then check `nitro --version`, and that a bare `nitro` opens the editor (not the
   RE menu).
3. Remind the user that `nitroreverse` is now separate and installed per R-A6.

---

## Phase B: adoption (E-B, the .E part of each round)

Same contract as `02-NITROREVERSE.md` Phase B:
- bump `NITROSTACK_REV`;
- replace, then delete;
- apply only the "Changes vs today: editor" items;
- re-run E-A8 checks 1–5. Goldens change only where `04-WIDGETS.md` predicts. Update them
  deliberately, one commit per scene, with the reason.

| Round | Editor code that the stack replaces (SOURCE lines) |
|---|---|
| W-0.E | the theme literals: `tree_style.zig` colours 6–24, `run.zig` 1301–1302, the clear colour 14042 → theme tokens; `parseScript` / `ScriptAction` 3118–3215 → the stack script driver (key tokens become raw key events through the editor keymap; every scripted smoke in AGENTS 160–166 must still work); the `--frames`/`--capture`/`--window` parsing → the stack flags. The editor keeps its own keymap for editor commands (D10 allows app commands); focus: adopt the stack focus manager (D19). Focus follows the pointer between panes; document and terminal are text-entry targets. Decide and record how Vim normal mode counts |
| W-1.E | Explorer, terminal and AI divider dragging in `run.zig`, and the divider drawing → stack Split/Divider |
| W-2.E | `surface_scroll.zig` (moves into the stack as ScrollView's core) and the per-surface wheel code (`run.zig` 7246–7340, the `.mouse_wheel` routing by surface) |
| W-3.E | picker drawing (`pickerPanelRect`, rows ~13700–13760, `drawPickerPath` 3322, `drawSearchHitRow` 3364), picker key handling 7492–7540, picker mouse 7930–7961; picker kinds become editor tags |
| W-4.E | Explorer key handling (`file_tree.zig` 381–470 behaviour → TreeView; `FileTree` remains the data model/source), Explorer mouse 9140–9165 (including `treeDoubleClick` 1258), `drawTreeLabel` 3257, sidebar row drawing |
| W-5.E | `CreatePrompt` 514, `RemoteConnectPrompt` 423, the find bar query input (`find.zig` stays the matcher), the picker query |
| W-6.E | `tree_context.zig` `Menu` (29–96; `Launcher` stays an editor service) and its run.zig handling 7091–7150 |
| W-7.E | close prompt and language prompt state, keys 8030–8110, drawing ~13860–13900 |
| W-8.E | buffer tab drawing and hit testing (TabStrip); terminal tabs become a TabStack (D20) |
| W-9.E | toasts (1577–1640, `drawToastCopyGlyph` 1618), the install progress card, bottom bar drawing |
| W-10.E | `documentDoubleClick` 1725, `hover_delay_ns` 1370, `steppedFontPx` 4452, `wordContaining`, jump-flash timing |

Track the size of `editor/run.zig` (17,292 lines at SOURCE) after every round in
`PROGRESS.md`.

## Phase C (plan when Phase B is done)

- **E-C1: Editor loop on `App`.** The editor runs its own window and renderer loop in
  `run.zig` (around 5938–6300 setup, 6876+ frame loop) and uses only `pacing` from the
  framework. After W-0 (idle skipping in `App`) and the widget rounds, move the loop onto
  `nitrostack.App`, as RE already does. Measure p99 input→submit and idle CPU before and
  after (nitro AGENTS 639–678 numbers); there must be no regression (D16).
- **E-C2: Decompose `run.zig` along the widget seams.** Panes, documents, terminal, chat,
  notebooks and prompts become modules with state structs. The goal is a run loop that
  routes events and composes surfaces. Write its own plan first.
