# 01 — nitrostack: the shared graphical stack

Read first: `README.md` (status board, rules M1–M10, baseline), `00-DECISIONS.md`, and
`05-MANIFEST.md` §1, §2, §7, §8. Phase B additionally needs `04-WIDGETS.md`.

## Mission and boundary

nitrostack is the layer every Nitro program is built on, today and in the future (editor,
reverse engineering, viewers, simulations, games).

**It owns:**
- the SDL3 window, input, IME, clipboard and display sizes;
- the raw Vulkan (Linux) and D3D12 (Windows) renderers, capture and device-loss recovery;
- analytic text: outlines, shaping, the bundled font;
- the quad and text batcher, the 3D mesh pass, springs, the animation layer, frame pacing
  and the `App` loop;
- from Phase B: input actions, the script driver, theme, focus, and every interactive
  widget with its complete behaviour (D10);
- the smoke-window routing tools.

**It never knows about:** files, buffers, ropes, LSP, languages, binaries, disassembly,
editor or RE commands. A stack file importing app concepts is a bug. Any type with an app
name in it (`Kind.tags`, `Surface.chat`) must become an app-supplied tag before Phase B
ends.

**Performance:** the stack owns the performance goal (D16). Typing, scrolling and
clicking feel instant in every program built on it. The public API is `src/root.zig`. Apps import only `@import("nitrostack")`.

## Target layout after Phase A

```
nitrostack/
├── AGENTS.md  GOAL.md  PROGRESS.md  README.md  DEPENDENCIES.md  THIRD_PARTY.md  LICENSE
├── build.zig  build.zig.zon  build_sdl3_sources.zig
├── install_arch_dependencies.sh  install_fedora_dependencies.sh  install_debian_dependencies.sh
├── src/
│   ├── root.zig          # public API (was framework/root.zig, plus core, widgets, app_id)
│   ├── tests.zig         # test aggregator
│   ├── platform/  gpu/ (+ shaders/)  text/  ui/
│   ├── framework/        # app.zig, pacing.zig
│   ├── core/             # spsc.zig, math.zig, root.zig (new: no harness)
│   └── widgets/          # fuzzy.zig, picker.zig, root.zig (new)
├── examples/demo/        # demo.zig (moved), main.zig (new): the nitrostack-demo binary
├── tools/visual/         # with-routing.sh (+ --class), test-routing.py
└── vendor/               # SDL3, SDL3-windows-3.4.14, Vulkan-Headers, fonts, stb/stb_truetype.h, VENDOR.md
```

---

## Phase A goals

Every goal ends with: log the session in `PROGRESS.md` (nitro format, rule 5), commit, and
tick the README board. Push starts with S-A8 (the remote stays untouched until verified).

### S-A1. Create the repository from history

1. Run `05-MANIFEST.md` §1 with `REPO=nitrostack` and
   `git filter-repo --force --paths-from-file ~/nitro/REWRITE/paths/stack.paths`.
2. Check: `git ls-files | diff - ~/nitro/REWRITE/paths/expected/nitrostack.files` prints nothing.
3. Check that the renames happened: `git log --follow --oneline src/widgets/picker.zig | wc -l`
   is greater than 1, and the same for `examples/demo/demo.zig`.
4. Write `PROGRESS.md` with the "Current Status" block and the first entry:
   - SOURCE commit;
   - filter command;
   - number of preserved commits;
   - file count 1673;
   - "history before nitro@SOURCE lives in `~/nitro` (PROGRESS.md 6160 lines, not copied: D11)".
5. Commit "Import nitrostack from nitro@0b1bfc48" containing only `PROGRESS.md`. Do not push.

**Done when:** the file list is identical to the expected list, renames have history, and
the first commit exists locally.

### S-A2. Standalone build and the exported module

The tree does not build yet: `build.zig` is still nitro's. Rewrite it from
`git -C ~/nitro show 0b1bfc48:build.zig`, keeping exactly the stack parts.

**Keep, in a shared `configure(b, module)` helper** (used by the exported module and the
test module):
- `link_libc`;
- the `bundled_font` module (`vendor/fonts/jetbrains-mono-nerd/font.zig`);
- non-Windows: `/usr/lib` library path, `/usr/include` and the three dbus include
  discovery paths (nitro `build.zig` lines 176–194). SDL3's sources need dbus headers;
- `vendor/Vulkan-Headers/include` (non-Windows);
- `vendor/stb` include + `src/text/stb_impl.c`;
- Windows: `vendor/SDL3-windows-3.4.14` include/lib + `SDL3`, `kernel32`, `d3d12`,
  `dxgi`, `user32`, `gdi32`;
- non-Windows: the four `vendor/SDL3` include paths + `build_sdl3_sources.zig` sources
  with their flags (nitro lines 240–250);
- translate-c bindings via `addCBindings`, exactly as nitro lines 252–275: `c_sdl` (with
  `SDL_vulkan.h` on non-Windows), `c_stb`, `c_vulkan` (non-Windows);
- the default target logic: glibc pin to the host and the Windows gnu default (nitro
  lines 26–45).

**Drop** (they belong to nitroedit):
- md4c, tree-sitter and its grammars, `clojure_parser.c`, `notebook_png.c`,
  `lua_budget.c`, Lua;
- `c_markdown`, `c_lua`, `c_tree_sitter`, `c_time`, `c_terminal`;
- the system-install step and the sidecar.

**Drop** `c_ucontext` (D8). Before removing each binding, check with
`grep -rn 'c_<name>' src` that no stack file imports it.

**Add:**
- `b.addModule("nitrostack", .{ .root_source_file = b.path("src/root.zig"), … })`,
  configured with the helper. This is what apps get from `dep.module("nitrostack")`.
- `test` step: `b.addTest` on `src/tests.zig` with the same configuration.
- `nitrostack-demo` executable: root module `examples/demo/main.zig` with
  `addImport("nitrostack", stack_module)`. Install it, plus
  `JetBrainsMonoNerdFont-OFL.txt` beside it (nitro lines 143–150) and, on Windows,
  `SDL3.dll`.
- A `pub fn` in `build.zig` that returns the default target query (the glibc pin logic
  above), so apps call it from their own `build.zig` via `@import("nitrostack")` instead
  of copying it. Verify that Zig 0.17 lets an app's `build.zig` import a path
  dependency's `build.zig` this way. If it does not, record that in `PROGRESS.md`; the
  apps then copy nitro lines 26–45 and note the duplication.
- Document in `README.md` the two files apps install from the dependency:
  `dep.path("vendor/fonts/jetbrains-mono-nerd/OFL.txt")` and
  `dep.path("vendor/SDL3-windows-3.4.14/bin/SDL3.dll")`.

**`build.zig.zon`:**
- `.name = .nitrostack` and `minimum_zig_version = "0.17.0"`;
- `.paths` = `build.zig`, `build.zig.zon`, `build_sdl3_sources.zig`, `src`, `vendor`,
  `examples`, `LICENSE`, `THIRD_PARTY.md`;
- fingerprint: run `zig build` once. Zig rejects a wrong value and prints the value to use
  (measured 2026-11-17). Put that value in.

S-A3 and S-A4 make the tree compile. This goal is done when `zig build --help` lists the
`test` step and the build graph resolves.

**Done when:** `zig build --help` shows the `test` step; build.zig contains no
editor-only C sources; committed.

### S-A3. Public API root, window app id, and dropping the mode host

1. `git mv src/framework/root.zig src/root.zig` and commit (move only, M6). Then edit
   `src/root.zig`:
   - fix relative paths (`../platform/sdl.zig` → `platform/sdl.zig`, etc.);
   - remove `pub const modes`;
   - add `pub const core = @import("core/root.zig");` and
     `pub const widgets = @import("widgets/root.zig");`;
   - `default_font`, `pacing`, `App`, `AppOptions` and `Frame` keep their names;
   - update the doc comment's example to `@import("nitrostack")`.
2. New `src/core/root.zig` exporting `spsc` and `math` with
   `test { refAllDecls }` (the nitro version, lines 1–17, minus `harness`). New
   `src/widgets/root.zig` exporting `fuzzy` and `picker`.
3. `src/framework/app.zig`: remove the mode-host-only fields `borrowed_window` and
   `borrowed_renderer` and their branches, if nothing else uses them. Check with
   `grep -rn borrowed src examples`. Keep `winPtr()` and `rendererPtr()`, which RE uses.
4. **App id (D6).**
   - Add `app_id: ?[:0]const u8 = null` to `platform.Window` init options and to
     `App` options (forwarded).
   - When set, apply it before SDL initializes video: `SDL_SetHint(SDL_HINT_APP_ID, …)`
     or `SDL_SetAppMetadata`; check which one sets both the Wayland `app_id` and the X11
     class in the vendored SDL 3.2.16 sources.
   - `null` keeps today's behaviour (class derived from the executable), so Phase A
     behaviour is unchanged.
   - Add a unit test for the option plumbing. Record the real effect, the `class` shown by
     `hyprctl clients -j`, in S-A4.
5. `zig build` and `zig build test` compile. Fix only import paths here; if anything else
   needs changing, stop (M4).

**Done when:**
- the stack compiles and tests run;
- `src/root.zig` exports the names listed in `05-MANIFEST.md` §9 ("New spelling" columns);
- `grep -rn 'modes\|fiber\|ucontext\|harness' src examples` finds nothing except comments
  explaining the removal.

### S-A4. `nitrostack-demo` as an external consumer

1. `examples/demo/demo.zig`: change `@import("root.zig")` to `@import("nitrostack")` and
   `@import("../gpu/capture.zig")` to `nitrostack.gpu.capture`.
2. New `examples/demo/main.zig`. It parses exactly the flags `nitro demo` parsed:
   `--frames`, `--window`, `--capture`, `--capture-frame` and `--font` (nitro
   `src/main.zig` lines 260–322; reproduce the same parsing and the same errors). Then it
   calls `demo.run`. Pass `app_id = "nitrostack-demo"`.
3. **Verify:**
   - Run SOURCE `nitro demo --frames 300 --capture A.png` and
     `nitrostack-demo --frames 300 --capture B.png --window 1280x800`, both through
     `tools/visual/with-routing.sh` (with `--class` from S-A6, or temporarily
     `NITRO_CLASS`).
   - The images must match. If the demo is time-driven and not frame-driven, compare at
     the same `--capture-frame` and record the per-pixel difference instead of claiming
     identity.
   - Record the window class.

**Done when:** the demo builds and runs, the capture matches or the difference is
explained, and the window class is recorded.

### S-A5. Stack tests: parity count

1. `src/tests.zig` imports `root.zig` and every leaf root (`platform/root.zig`,
   `gpu/root.zig`, `text/root.zig`, `ui/root.zig`, `core/root.zig`, `widgets/root.zig`,
   `framework/app.zig`, `framework/pacing.zig`). Every test block in a moved file must run.
2. Count test blocks: `grep -rc '^\s*test "' src | awk -F: '{s+=$2} END {print s}'`. It
   must be **143** (README baseline: `gpu/dx12.zig` has 15, which do not compile on Linux).
3. `zig build test --summary all`: record the runner's pass/skip/total. On Linux expect
   about 128 compiled tests (143 minus dx12's 15, minus any other comptime-gated ones).
   Explain every difference by file.
4. The number goes into the X-A1 parity sum. Write it into the README baseline table, in a
   new row "nitrostack runner (S-A5)".

**Done when:** all tests pass; the block count is 143; the runner count is recorded and
explained.

### S-A6. Tools and provisioning scripts

1. **`tools/visual/with-routing.sh`:**
   - add `--class NAME` (default `nitro`, so the old behaviour is kept);
   - the pid-scoped match uses the class from that option (line 61:
     `client.get("class") == "nitro"`);
   - update `test-routing.py` to cover both a default and an explicit class;
   - run `python3 tools/visual/test-routing.py`.
2. **Provisioning:** create `install_arch_dependencies.sh`, `install_fedora_dependencies.sh`
   and `install_debian_dependencies.sh` for the stack. Derive each from
   `git -C ~/nitro show 0b1bfc48:install_<distro>_dependencies.sh` and keep only:
   - the X11 development packages SDL needs (Arch `PKGS_CORE` lines 54–64 without
     `poppler`);
   - `ttf-dejavu`, but only if a stack file still uses DejaVu (check with
     `grep -rn DejaVu src tools`). At SOURCE the only use is the installer's own
     "default font" probe (Arch script lines 50 and 243), so drop both;
   - `glslang`, `vulkan-validation-layers`, `vulkan-tools`;
   - GPU ICD detection, `--with-zig`, `--with-ime`, `--check`, `--yes`, `--no-driver`.

   Remove `poppler`, `binutils`, the language prerequisites and the language
   compatibility flags. Put a header comment in each script: "derived from
   nitro@0b1bfc48; apps call this first".
3. Check every script with `bash -n`, and run `--check` on this host (no installs).

**Done when:** the routing tests pass, the three scripts pass `bash -n`, and the Arch
script's `--check` runs.

### S-A7. nitrostack documents

Write these from the sources named in `05-MANIFEST.md` §8. Copy measured facts with their
dates; do not paraphrase numbers.

- **`AGENTS.md`:**
  - nitro rules 1–11 (lines 22–62) verbatim, except rule 7, which becomes the D16
    performance goal; add the D17 caching rule as rule 12;
  - Commands: build, test, demo, routing, provisioning, SPIR-V regeneration (nitro
    841–850), fault injection (837–840);
  - test-window routing (772–836);
  - resource model, 3D pass, colour pipeline (851–890);
  - idle and pacing mechanism (639–678);
  - text crispness and fonts (728–754, without the `ui.json` paragraph);
  - Wayland preference (279–284);
  - "Program layer" rewritten for an external module (891–945 without mode tabs);
  - repo layout;
  - a rule taken from D10: widgets own behaviour, apps never re-implement it.
- **`GOAL.md`:**
  - vision ("the stack every Nitro program is built on");
  - the performance goal, practices and measurement tools (D16), replacing nitro
    GOAL 24–36's "non-negotiable" contract;
  - the core decisions assigned to the stack (§8 table);
  - roadmap: Phase 0 items, then the stack items listed in §8 as checked with their
    original dates;
  - Phase B rounds W-0…W-10 as unchecked items;
  - verification debt (nitro GOAL 475–505).
- **`README.md`:** what it is, how an app depends on it (D4 snippet), demo command, nitro
  README 112–127 rewritten for the external-module form.
- **`DEPENDENCIES.md`:** the §8 rows for the stack.
- **`THIRD_PARTY.md`** and **`vendor/VENDOR.md`:** trimmed per §7.
- **`.gitignore`, `.gitattributes`:** generic entries only (§5).

**Done when:** every document exists; no document mentions the editor's or RE's features
except as "programs that use the stack"; committed.

### S-A8. Phase A verification and first push

Run and record exact output in `PROGRESS.md`:

1. `zig build test --summary all`: all pass, count as recorded in S-A5.
2. `zig build -Doptimize=fast`: OK.
3. `zig build -Dtarget=x86_64-windows-gnu -Doptimize=fast --prefix <tmp>`: OK, with
   `nitrostack-demo.exe`, `SDL3.dll` and the OFL notice in `<tmp>/bin`. This passed at
   SOURCE.
4. `tools/visual/with-routing.sh --class nitrostack-demo -- ./zig-out/bin/nitrostack-demo --frames 300 --capture /tmp/…png`:
   the capture exists and looks as in S-A4.
5. `git ls-remote origin` is empty, then `git push -u origin main`.
6. Tick S-A1…S-A8 with dates and commit hashes.

**Done when:** pushed, and the board is updated in `~/nitro/REWRITE/README.md` (commit
that in `~/nitro`).

---

## Phase B: the stack side of each widget round

Every round follows the same contract. The canonical behaviour for round W-n is in
`04-WIDGETS.md`, in the section with the same number.

**Widget API contract (applies to all rounds):**

1. **State:** a struct the app owns (for example `TreeView`). It holds selection, scroll
   springs, hover, timers and query text. It holds no app data, only indices and ids.
2. **Data:** the app supplies rows, entries or labels through a small source interface,
   or as a per-frame slice in the frame arena. The widget never owns app strings beyond
   the frame unless it copies them into fixed storage. Zero allocations on the frame path
   (D16).
3. **Input:** `handle(event: nitrostack.Event, now_ns) -> ?Outcome`. The widget consumes
   the events it owns (keys, pointer, wheel) and returns a typed outcome (`activated`,
   `opened`, `toggled`, `accepted`, `cancelled`, `changed`, `context_requested`, …).
   Events it does not own are returned unconsumed, so the app can handle app commands.
   Time is passed in, never read inside, so tests are deterministic.
4. **Drawing:** `draw(batcher, font, rect, theme, now_ns)`. Colours come only from theme
   tokens. Metrics (row height, padding, icon size) scale with the widget's font size, so
   zoom changes nothing else.
5. **Options:** a closed enum or struct set by the app at init. A new need becomes a new
   option, with tests (D10). There are no callbacks into app code during `handle` or
   `draw`.
6. **Tests:**
   - one headless test per behaviour row in `04-WIDGETS.md` (keys, pointer, timing,
     wraparound);
   - one gallery scene with a golden capture under `tools/visual/golden/`;
   - one test that runs `draw` with a frame-arena-only allocator and asserts zero other
     allocations.

### W-0. Foundations (must land before any widget)

1. **Input actions** (`src/input/`):
   - the chord type and script chord parser, moved from nitro `editor/keymap.zig`
     (`Chord`, `scriptChord`, lines 401–427);
   - one fixed table that maps key events to UI actions for widgets: up/down (also
     Ctrl+P/Ctrl+N), left/right, page, home/end, accept, cancel, next/prev field,
     delete back/forward, copy, paste, select all, readline motions inside text fields.
     Values come from `04-WIDGETS.md` §0.
   - Routing contract: the focused widget handles first; an unconsumed event then goes to
     the app keymap.
2. **Script driver and common flags** (`src/script/`):
   - move nitro `editor/run.zig` `ScriptAction` / `parseScript` (lines 3118–3215) and the
     pointer tokens (`click`, `dclick`, `down`, `move`, `up`, `rightclick`, `wheel`,
     `type:`, `wait`, `resize`; nitro AGENTS 160–166) into the stack;
   - it must produce **platform events**, not editor events, so every app's real keymap
     is exercised;
   - add `App` support for `--frames`, `--script`, `--capture`, `--capture-frame`,
     `--window` and `--font`, so every program can run deterministic smokes the same way.
3. **Theme** (`src/theme.zig`): named tokens. Initial values from `04-WIDGETS.md` §0
   "Theme". No widget may use a literal colour.
4. **Focus manager:** one keyboard owner; only the owner draws focus chrome. The policy
   is `04-WIDGETS.md` §0 "Focus" (D19): focus follows the pointer between panes on motion,
   text entry is sticky, a drag never moves focus, and there is one pane ring.
5. **Idle skipping in `App`:** move the editor's mechanism into `App`, so every program
   stops drawing when nothing changes (nitro AGENTS 639–660:
   `Batcher.fingerprintExcluding`, deadline wait, caret phase). The RE surface gains it;
   it has none today (`REVERSE_ENGINEERING.md` "No idle-frame fingerprint").
   - Measure idle CPU and p99 for the demo before and after.
6. **Gallery:**
   - `nitrostack-demo gallery --scene NAME` draws deterministic scenes;
   - `tools/visual/regress.sh` for the stack, adapted from nitro
     `tools/visual/regress.sh`: crops, hashes, `--update`, pinned 1280x800 with routing
     preflight.

**Done when:**
- all six parts exist with tests;
- the gallery has a scene per foundation (theme swatches, focus ring, scripted input echo);
- p99 and idle numbers are logged;
- the RE and editor adoption goals (W-0.R, W-0.E) are unblocked.

### W-1 … W-10. One round per widget

For each round:
1. Read `04-WIDGETS.md` §n completely.
2. Re-check every "Today" citation at SOURCE (M1).
3. Implement the widget under `src/widgets/` per the API contract, with every row of the
   canonical table as a headless test.
4. Add the gallery scene and golden.
5. Push.
6. Unblock the .R and .E adoption goals.

Rounds:

| Round | Widget | Seeds to reuse (move or adapt from nitro@SOURCE) |
|---|---|---|
| W-1 | Divider / Split | `ui/split.zig` (already in the stack), with the editor divider look and hit rules |
| W-2 | ScrollView | `editor/surface_scroll.zig` (`Scroll`, `listWheel`, `Rows`, `tuneWheelSpring`) and `ui/spring.zig` |
| W-3 | ListView + Picker overlay | `widgets/picker.zig` model (replace `Kind` with an app tag), and the editor picker drawing in `editor/run.zig` (panel rect, rows, `drawPickerPath`) |
| W-4 | TreeView, with find and filter | `editor/file_tree.zig` key handling (lines 381–470), `editor/tree_style.zig` primitives |
| W-5 | TextField | editor `CreatePrompt` (run.zig 514) and `RemoteConnectPrompt` (423), RE `RenameState` (ui.zig 190–215) |
| W-6 | ContextMenu + MenuBar | `editor/tree_context.zig` `Menu` (lines 29–96); MenuBar is a reusable widget (D20), not wired to any program menu |
| W-7 | ConfirmDialog | editor close/language prompts (run.zig 2146–2201, 8030–8090), RE confirm (ui.zig 1395–1416, 1658–1682) |
| W-8 | TabStrip + TabStack | editor buffer tabs; RE `drawTabStrip` (ui.zig 5329–5358) and its tab model `openCallTab` … `closeTab` (1418–1482) |
| W-9 | Toast, ProgressCard, StatusBar | editor toasts (run.zig 1577–1640), the centered install card, the bottom bar; RE `setStatus` / `drawStatusBar` (ui.zig 623–640, 6131) |
| W-10 | Text interaction rules | editor `documentDoubleClick` (run.zig 1725), `hover_delay_ns` (1370), `steppedFontPx` (4452); RE `steppedFontPx` (ui.zig 122), `hover_delay_s` (101), `wordAt` (3580) |
