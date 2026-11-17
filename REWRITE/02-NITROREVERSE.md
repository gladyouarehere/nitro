# 02 — nitroreverse: the reverse-engineering program

Read first: `README.md`, `00-DECISIONS.md`, and `05-MANIFEST.md` §1, §3, §8 (the
`REVERSE_ENGINEERING.md` row), §9b. Phase B also needs `04-WIDGETS.md` and the matching
nitrostack round.

**Prerequisite:** S-A8 is ticked. `~/Projects/nitrostack` exists on `main`, has been
pushed, and its tests pass.

## Mission and boundary

`nitroreverse` opens executables and shared libraries. It shows symbols, linked libraries,
targeted Intel disassembly and Ghidra C (r2ghidra). It supports renames and type overlays,
call chains and value traces. External agents control it over a JSON-lines socket and a
plain-file mirror. Full behaviour: `REVERSE_ENGINEERING.md` (moves with the repo).

It depends only on nitrostack. It has no editor code. The only exception is
`src/compat/` until W-0.R (D1).

**RE-specific rules to keep** (from nitro, copied into nitroreverse `AGENTS.md`):

1. Every RE operation where undo makes sense is undone with C-o/M-o and redone with
   C-u/M-u (nitro `AGENTS.md` docs table, `REVERSE_ENGINEERING.md` §Jump history).
2. Binary analysis never runs on the frame thread and never executes the target.
3. Cache everything reusable (the RE instance of D17): revisits never re-run r2 or Ghidra (bounded
   `(address, library)` pane cache; nitro AGENTS 127–129, `DEPENDENCIES.md` 233–238).

## Target layout after Phase A

```
nitroreverse/
├── AGENTS.md  GOAL.md  PROGRESS.md  README.md  DEPENDENCIES.md  THIRD_PARTY.md  LICENSE
├── REVERSE_ENGINEERING.md
├── build.zig  build.zig.zon  NITROSTACK_REV
├── install_arch_dependencies.sh  install_fedora_dependencies.sh  install_debian_dependencies.sh
├── src/
│   ├── main.zig        # nitroreverse entry (new)
│   ├── tests.zig       # aggregator (new): root.zig + compat
│   ├── root.zig  ui.zig  model.zig  analysis.zig  callgraph.zig  callview.zig  cli.zig
│   ├── control.zig  dataflow.zig  mirror.zig  preferences.zig  projects.zig
│   ├── fixture_tests.zig  test_support.zig
│   ├── testdata/       # demo.c demo_cpp.cpp demo_linked.c libfixture.c
│   └── compat/         # input.zig keymap.zig events.zig (deleted in W-0.R)
└── tools/              # build-fixtures.sh, check-stack.sh
```

---

## Phase A goals

### R-A1. Create the repository from history

1. Run `05-MANIFEST.md` §1 with `REPO=nitroreverse` and
   `git filter-repo --force --paths-from-file ~/nitro/REWRITE/paths/reverse.paths`.
2. Check:
   - `git ls-files | diff - ~/nitro/REWRITE/paths/expected/nitroreverse.files` prints nothing
     (26 files);
   - `git log --follow --oneline src/ui.zig | wc -l` is greater than 1;
   - the same holds for `src/compat/keymap.zig`.
3. Write `PROGRESS.md` (Current Status + first entry, as in S-A1). Commit locally. Do not
   push.

### R-A2. Build on `../nitrostack`

1. **`build.zig.zon`:**
   - `.name = .nitroreverse` and `minimum_zig_version = "0.17.0"`;
   - `.dependencies = .{ .nitrostack = .{ .path = "../nitrostack" } }`;
   - `.paths` = `build.zig`, `build.zig.zon`, `src`, `tools`, `LICENSE`;
   - fingerprint from the `zig build` error message.
2. **`build.zig`:**
   - Target default: same glibc pin as nitrostack. Call the target helper that S-A2
     exported from the stack's `build.zig` (`@import("nitrostack")` inside `build.zig`).
     If S-A2 recorded that this does not work in Zig 0.17, copy nitro `build.zig` lines
     26–45 and note the duplication in `GOAL.md`.
   - `const stack = b.dependency("nitrostack", .{ .target = target, .optimize = optimize }).module("nitrostack");`
   - Executable `nitroreverse`: root `src/main.zig`, `link_libc`,
     `addImport("nitrostack", stack)`.
   - Install `JetBrainsMonoNerdFont-OFL.txt` from
     `dep.path("vendor/fonts/jetbrains-mono-nerd/OFL.txt")` beside the binary.
   - `test` step on `src/tests.zig`, with the same import.
   - Fixture step, from nitro `build.zig` lines 111–129: run `tools/build-fixtures.sh`
     with the zig executable and `.zig-cache/re-fixtures`, then set `NITRO_RE_FIXTURES`
     on the test run. Linux only.
3. `tools/build-fixtures.sh` line 10: `src="$script_dir/../../src/reverse/testdata"` →
   `src="$script_dir/../src/testdata"`. Commit this alone ("fix fixture path after
   flatten").
4. `NITROSTACK_REV`: the nitrostack `main` commit you build against.
   `tools/check-stack.sh` as specified in D4.

**Done when:** `zig build --help` lists `test`, and `tools/check-stack.sh` passes.

### R-A3. Rewrite imports, compat input, drop the mode host

1. **`src/compat/events.zig`** (was `core/harness.zig`):
   - keep `InputEvent` (the whole union, unchanged), `MousePoint`, `MouseButton` and
     `MouseWheel`;
   - delete the `editor/state.zig` import, `DisplayCursor`, `DisplayList`, `Harness`,
     `ReplayResult`, `runScript` and the harness tests (9 test blocks; they remain in
     nitroedit);
   - commit this deletion separately (M6).
2. **`src/compat/keymap.zig` and `src/compat/input.zig`:**
   - `../core/harness.zig` → `events.zig`;
   - `../platform/sdl.zig` → `@import("nitrostack").platform`.

   Change nothing else. The 9 compat tests must pass unchanged.
3. **Stack imports:** every site in `05-MANIFEST.md` §9b. After the flatten, `ui.zig` and
   `callview.zig` still say `../ui/batcher.zig` and so on; replace each with the
   `nitrostack.…` spelling.
4. **Mode host removal (D8).** At SOURCE on Linux, every RE window ran hosted
   (`src/main.zig` 174–175 and 185–188 call `modes_setup.run`). So the non-hosted
   branches are the Windows code paths. Keep exactly those:
   - `ui.zig` 4979–5001: delete `hosted`, `borrowed` and the publish block; always use
     the App's own window and renderer, and `app.renderer.uploadOutlines` (or whatever the
     non-hosted branch did);
   - 5023: delete `modes_mod.park()`;
   - 5025–5026: quit = `frame.quit or session.quit`;
   - 5045: delete the `modes_mod.handleEvent` interception (the Programs menu clicks and
     the Shift+Alt shortcuts);
   - 5066: delete `modes_mod.draw` (the top-right menu bar disappears; D8);
   - 746: delete `modes_mod.setCwd(...)`. It only moved the process cwd (modes.zig
     308–321); RE itself never reads the process cwd (no `std.fs.cwd()` use outside
     tests at SOURCE).
   - **Check one edge case and record it:** a relative path sent with `nitroreverse open
     PATH` or the socket. Before, the process cwd followed the last opened binary. Find
     out whether `cli.zig`/`control.zig` absolutize the path in the client (then nothing
     changes) or the window resolves it against its own cwd. If the latter, make the
     client absolutize it (an `open` relative to the caller is the documented intent,
     nitro AGENTS 125), and log the change.
5. `grep -rn 'modes_mod\|modes\.zig\|harness\|editor/' src` finds nothing except
   `compat/` internals.

**Done when:** `zig build` compiles `nitroreverse`, with no references to editor or mode-host
code outside `compat/`.

### R-A4. `nitroreverse` entry point and CLI rename (Q3: named after the repo)

1. New `src/main.zig`:
   - collect `argv[1..]` and do exactly what nitro's `re` branch did
     (`src/main.zig` 181–196), without the `modes.available` path:
     `reverse.handleArgs(gpa, io, environ_map, args)`;
   - a bare `nitroreverse` = old `nitro re` = the project menu
     (`REVERSE_ENGINEERING.md` 12–25).
   - The old bare `nitro` (RE menu as a branch default, main.zig 172–179) is **not**
     reproduced.
2. Pass `app_id = "nitroreverse"` to `App` (S-A3 option).
3. Rename user-visible strings: `grep -rn '"nitro re\|nitro re ' src` → `nitroreverse`. This
   covers usage and help text in `cli.zig`, error text in `control.zig`, comments, and the
   mirror `view.txt` and `README` text the mirror writes.

   **Do not** rename: on-disk paths, environment variables, the hidden
   `.<name>.nitro-re.json` files (D7), or JSON field names in the control protocol.
4. Record in `PROGRESS.md` the complete list of renamed strings.

**Done when:** `nitroreverse --help` (or whatever SOURCE printed for `nitro re --help`)
prints the new name, and nothing else changed (compare the outputs side by side).

### R-A5. Tests and fixtures: parity count

1. `src/tests.zig` imports `root.zig` (the old reverse aggregator) and `compat/*.zig`.
2. `grep -rc '^\s*test "' src | awk -F: '{s+=$2} END {print s}'` = **129**: 120 RE plus
   9 compat (keymap 8, input 1). The harness tests were removed in R-A3.
3. `zig build test --summary all`: every test passes, including the fixture tests (real
   ELF binaries built by `tools/build-fixtures.sh`). Record pass/skip/total for the X-A1
   sum, and add the row "nitroreverse runner (R-A5)" to the README baseline.

### R-A6. Documents, provisioning, install

- **`REVERSE_ENGINEERING.md`:**
  - rewrite "Status" and "Entry points" (lines 1–27): `nitroreverse` is its own program on
    nitrostack, no longer a branch prototype;
  - replace every `nitro re` with `nitroreverse`;
  - "Architecture / files" (624–658): new paths; drop `editor/input.zig` and
    `editor/picker.zig` as dependencies (say `compat/` and `nitrostack.widgets.picker`);
  - "Verification performed" (732–759): new commands, and the measured test count from
    R-A5. The old "806 pass" was already stale at SOURCE: the whole suite ran 883.
- **`AGENTS.md`:**
  - nitro rules 1–11, with rule 7 replaced by the D16 responsiveness rule, plus rule 12
    = D17 caching, plus the three RE rules above;
  - Commands: build, test, fixtures, `nitroreverse` CLI (nitro AGENTS 123–143 renamed),
    smoke via `../nitrostack/tools/visual/with-routing.sh --class nitroreverse -- …`;
  - repo layout;
  - "UI behaviour comes from nitrostack widgets; never re-implement it (D10)".
- **`GOAL.md`:**
  - vision (the `REVERSE_ENGINEERING.md` "One sentence");
  - the D16 responsiveness rule (no performance contract; the stack owns performance);
  - decisions: Zig, nitrostack, binutils/r2 on workers, the cache rule, the undo rule;
  - roadmap: "What works" headings as checked items dated by their nitro commits; every
    bullet of "Limits and next steps" (659–699) as unchecked items, including "No
    idle-frame fingerprint", which W-0 closes;
  - Phase B adoption rounds W-0…W-10 (.R) as unchecked items.
- **`README.md`:** short pitch, build, `nitroreverse` usage, a link to
  `REVERSE_ENGINEERING.md`, and the D4 sibling-checkout note.
- **`DEPENDENCIES.md`:** nitro `DEPENDENCIES.md` 202–238 (binutils, `strings`, radare2,
  r2ghidra, the `~/.local/share/nitro/r2ghidra` auto-detection), Zig 0.17.0, and
  "graphics prerequisites: `../nitrostack/DEPENDENCIES.md`".
- **`THIRD_PARTY.md`:** RE vendors nothing. Name the OFL font notice installed from
  nitrostack.
- **Provisioning:** `install_{arch,fedora,debian}_dependencies.sh` call
  `../nitrostack/install_<distro>_dependencies.sh "$@"` first, then install `binutils`
  (moved from nitro `PKGS_DEV`, Arch script line 66). Optionally `radare2` and `r2ghidra`
  (Arch: `sudo pacman -S radare2 r2ghidra`, `DEPENDENCIES.md` 207–211). Run `bash -n` on
  each and `--check`.
- **Install:** `zig build` installs to `zig-out/bin`. Add a documented manual install,
  `install -Dm755 zig-out/bin/nitroreverse ~/.local/bin/nitroreverse` plus the OFL file. A
  shared installer in nitrostack is a later goal, not Phase A. Do **not** install over
  anything without asking the user (M9 spirit).

### R-A7. Phase A verification and first push

Record exact outputs in `PROGRESS.md`:

1. `zig build test --summary all`: count as in R-A5.
2. `zig build -Doptimize=fast`: OK.
3. Window smoke, the same scene as nitro `REVERSE_ENGINEERING.md` 737–740:

   ```sh
   ../nitrostack/tools/visual/with-routing.sh --class nitroreverse -- \
     ./zig-out/bin/nitroreverse --project .zig-cache/re-fixtures/demo_debug \
     --frames 320 --capture /tmp/re-split.png --capture-frame 300 --window 1280x800
   ```

   Exit 0. Compare with the same command run from SOURCE
   (`~/nitro/zig-out/bin/nitro re …`, with routing class `nitro`). The only expected
   visual difference is the missing top-right Programs/Running menu bar (D8). Record any
   other pixel difference and explain it, or fix it.
4. Live agent path while a window runs (nitro `REVERSE_ENGINEERING.md` 743–751):
   `nitroreverse status`, `decompile main`, `disassembly main`,
   `rename-var main value total`, `decompile main` (declares `uint32_t total;`),
   `rename main main_agent`, `decompile main_agent`. Use a copied fixture binary so
   renames do not touch real projects, and run them with `NITRO_RE_CONFIG` and
   `NITRO_RE_SOCKET` pointing at temporary paths.
5. The window class is `nitroreverse` (`hyprctl clients -j` during the smoke).
6. `tools/check-stack.sh` passes. `git ls-remote origin` is empty. Then
   `git push -u origin main`.
7. Tick R-A1…R-A7 in `~/nitro/REWRITE/README.md` and commit that in `~/nitro`.

---

## Phase B: adoption (R-B, the .R part of each round)

Do a round's .R part only after its .S part is pushed. Each one:
- bumps `NITROSTACK_REV`;
- replaces the RE code below with the stack widget;
- deletes the replaced code in the same goal;
- applies every "Changes vs today: RE" item from `04-WIDGETS.md`, and nothing else;
- re-runs R-A7's checks 1–4. The goldens change where `04-WIDGETS.md` says they will.
  Update them deliberately with the reason in the commit message.

| Round | RE code that the stack replaces (ui.zig unless noted, SOURCE lines) |
|---|---|
| W-0.R | `src/compat/` (all three files). RE handles `nitrostack.Event` with stack input actions; RE commands (`x`, `d`, `h`, `H`, `c`, `t`, `=`, `-`, C-o/C-u/M-o/M-u) become an RE keymap over the unconsumed events; palette constants 64–101 become theme tokens; idle skipping comes from `App`; `--frames`/`--capture`/`--window` come from the stack flags; pane focus and its ring come from the stack focus manager (D19; RE already focuses on hover, `ui.zig` 3247, ring 5301) |
| W-1.R | `contentSplit` / `dividerAt` / `beginDrag` / `dragTo` / `endDrag` / `dividerRect` 4608–4687, `drawDividerHighlight` 5319 |
| W-2.R | `row_scroll`, `ensureCursorVisible`, `clampScroll`, `clampRowScroll` 2205–2226 / 4409, the asm/decomp scroll fields, the picker wheel 3163–3177 |
| W-3.R | `drawPicker` 6069, `pickerRect` / `pickerRows` / `pickerFooterBaseline` 4766–4791, `handlePickerEvent` 3125–3190, `pointerOverPicker` 2919 |
| W-4.R | `Row`/`RowKind` 160–183, `rebuildRows` 1782 (becomes the tree's data source), `moveCursor`, `activateRow` 2194–2251, left/right 3084–3103, the sidebar filter `appendFilter` … `applyFilter` 2008–2034 (becomes the TextField filter option), `drawProject` sidebar part 5190 |
| W-5.R | `RenameState` 190–215, `beginRename` … `applyRename` 4246–4385, `drawRenameOverlay` 6013 |
| W-6.R | `ContextMenu` state, `openContextMenu` 3896, `contextRowAt` 4032, `runContextAction` 4042 (keeps the action meaning), `drawContextMenu` 5977, the menu key block 2951–2990 |
| W-7.R | `confirm` state, `handleConfirmEvent` 1395, `handleConfirmMouse` 1658, `confirmLayout` 5402, `drawConfirmOverlay` 5423 |
| W-8.R | `tabLabel` / `tabExtent` / `tabAt` 1618–1657, `drawTabStrip` 5329, the sidebar tabs `sidebarTabRect` / `sidebarTabAt` 4498–4517; the main-area tab model `openCallTab` / `selectTab` / `cycleTab` / `closeTab` 1418–1482 → TabStack (Assembly is the `home` tab) |
| W-9.R | `setStatus` / `setStatusFmt` / `statusText` 623–640, `drawStatusBar` 6131, plus the transient/persistent message split |
| W-10.R | `wordAt` 3580, `paneWordAt` 3590, `updateHoverWord` / `settledHoverWord` 3628–3640, `isWordByte` 5641, `steppedFontPx` / `applyZoom` 122–170, selection copy 3783–3851 (uses the stack rules) |

Track the size of `ui.zig` after each round (7749 lines at SOURCE) in `PROGRESS.md`. The
point of Phase B is that it shrinks.
