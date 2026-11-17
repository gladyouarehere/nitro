# EXPERIMENTAL 01: nitrostack@experimental, the C graphical stack

Read first: `README.md` (this folder), `00-DECISIONS.md` (X1–X17), and the main plan's
D16/D17. Widget goals also need `../04-WIDGETS.md`.

## Mission

A small C17 library, `libnitrostack`, on SDL3 + SDL_gpu. Any program in any language
builds on it. The first customer is the Lisp reverse-engineering program; later the Zig
editor (`03-EDITOR.md`). It owns:
- the window, input and IME;
- rendering, with analytic text;
- the frame loop helpers (pacing, idle skipping, capture, scripted input);
- the theme;
- **every interactive widget with its complete behaviour** (D10 in the main plan).

It never does file or process IO for apps. Scanning folders for a picker, for example, is
the app's job; the app feeds entries in (X8).

**Performance (D16):** typing, scrolling and clicking feel instant. Measure with the
stack's own stats. A visible slowdown, or a clear regression against the Zig stack (C-9),
means not done.

## Target layout

```
nitrostack (branch experimental)
├── AGENTS.md  GOAL.md  PROGRESS.md  README.md  DEPENDENCIES.md  THIRD_PARTY.md  LICENSE
├── Makefile                     # build/libnitrostack.{so,a}, build/nitrostack-demo, build/nitrostack-gallery
├── include/nitrostack.h         # the entire public API (X7)
├── src/                         # app, platform, gpu, batch, text (outline, shape), spring, pacing,
│                                #   capture (PNG), script, theme, input, focus, widgets/…, stb_impl.c
├── shaders/                     # *.glsl sources; bin/*.spv committed blobs
├── tests/                       # run.c (harness) + test_*.c; headless unless marked "window"
├── examples/demo/  examples/gallery/
├── tools/                       # bin2c.c; visual/with-routing.sh, visual/regress.sh, visual/golden/
└── vendor/                      # fonts/, stb/stb_truetype.h, SDL3-windows-3.4.14/ (C-8), VENDOR.md
```

**Make targets:**
- `make`: library, demo and gallery, release flags;
- `make test`: build and run the tests;
- `make asan`: debug build with tests under ASan + UBSan;
- `make shaders`: regenerate SPIR-V (needs `glslangValidator`);
- `make clean`.

`make CC=clang` must work too. The library exports only `ns_` symbols
(`-fvisibility=hidden` plus an `NS_API` attribute).

## Reference code (read with `git show main:<path>` in nitrostack)

| Port target | Zig reference (lines at SOURCE) |
|---|---|
| events, IME, clipboard, display sizes | `src/platform/sdl.zig` (647) |
| frame loop, app object | `src/framework/app.zig` (210) |
| pacing | `src/framework/pacing.zig` (92); mechanism in nitro AGENTS 661–678 |
| renderer seam, options, stats | `src/gpu/types.zig` (185), `src/gpu/root.zig` (46) |
| pipelines, push data, colour handling | `src/gpu/vulkan.zig` (3527); AGENTS 851–890 |
| PNG capture | `src/gpu/capture.zig` (166) |
| batcher, vertex format, scissor, fingerprint | `src/ui/batcher.zig` (715) |
| outlines, analytic glyphs | `src/text/outline.zig` (502), shaders `glyph.comp`, `text.vert`, `quad_text.frag` |
| shaping and line layout | `src/text/shape.zig` (440) |
| springs | `src/ui/spring.zig` (220) |
| splits | `src/ui/split.zig` (215) |
| fuzzy ranking, picker model | `src/widgets/fuzzy.zig` (301), `src/widgets/picker.zig` (1698; its `FileScan`/`SearchScan` IO stays in apps) |
| demo | `examples/demo/demo.zig` (133) |
| scripted input grammar | nitro `src/editor/run.zig` 3118–3215; AGENTS 160–166 |
| idle skipping | nitro AGENTS 639–660, `Batcher.fingerprintExcluding` |
| text sharpening | nitro AGENTS 728–740 (`--text-sharpen`, default 0.4) |

---

## Goals

Each goal ends with: log in `PROGRESS.md`, commit, `git push origin experimental`, then
tick the box in `~/nitro/REWRITE/EXPERIMENTAL/README.md`.

### C-0. Branch, clean slate, documents

1. S-A1 done. Create the worktree (E9):
   `git -C ~/Projects/nitrostack worktree add -b experimental ~/Projects/nitrostack-experimental main`.
   Work only in `~/Projects/nitrostack-experimental`.
2. One commit, "experimental: start the C stack", deleting:
   - all `src/**/*.zig`, `examples/demo/demo.zig`, `build.zig`, `build.zig.zon`,
     `build_sdl3_sources.zig`;
   - `vendor/SDL3/` and `vendor/Vulkan-Headers/`.

   Keep:
   - `src/gpu/shaders/*.glsl` and `*.hlsl`, moved to `shaders/` in a second, move-only
     commit;
   - `vendor/fonts/`, `vendor/stb/stb_truetype.h`, `vendor/SDL3-windows-3.4.14/`;
   - `tools/visual/with-routing.sh` and `test-routing.py`.
3. Documents for the branch:
   - **`AGENTS.md`:**
     - main rules 1–6 and 8–11, adapted to branch `experimental`;
     - rule 7 = the D16 performance goal; rule 12 = D17 caching;
     - rules E1–E8;
     - the X7 API rules;
     - Make commands;
     - smoke windows only via `tools/visual/with-routing.sh` (nitro AGENTS 772–836);
     - layout.
   - **`GOAL.md`:** vision, the D16 goal, decisions X3–X10, and C-1…C-9 as unchecked items.
   - **`README.md`:** what it is, how to build, how an app links it (`-I include
     -L build -lnitrostack`, or CFFI loading `build/libnitrostack.so`).
   - **`DEPENDENCIES.md`:** C compiler, make, pkg-config, SDL3 ≥ 3.2, glslang; dxc and
     spirv-cross only for C-8.
   - **`THIRD_PARTY.md`:** the vendored items that remain.
   - **`PROGRESS.md`:** fresh, first entry: branch point, deleted paths.
4. `git push -u origin experimental`.

**Done when:** the branch is pushed; the tree contains only the kept files and the new
documents.

### C-1. Build system, window, GPU device, frame basics

1. `Makefile` and `tools/bin2c.c` (X6): the font is embedded; the library builds as
   `.so` and `.a`.
2. `tests/run.c`: a tiny harness (register, assert, exit code). `make test` and
   `make asan` pass with an empty suite.
3. **`ns_app_create(const ns_app_options *)`:**
   - window title, size, `app_id`;
   - set the app id before SDL initializes video, with `SDL_SetAppMetadata` or
     `SDL_HINT_APP_ID`; verify the Wayland class with `hyprctl clients -j`;
   - `SDL_CreateGPUDevice` (SPIR-V; debug mode in debug builds),
     `SDL_ClaimWindowForGPUDevice`;
   - composition **`SDR_LINEAR`**: an sRGB swapchain written in linear light
     (`SDL_gpu.h` 1266–1269), which is exactly the Zig stack's SDR model (AGENTS 877–890);
   - present mode MAILBOX when supported (`SDL_WindowSupportsGPUPresentMode`), else VSYNC;
   - frames in flight via `SDL_SetGPUAllowedFramesInFlight`. Measure 1 versus 2 and
     record the latency difference.
4. **Events:** port the generic event set of `platform/sdl.zig` to one tagged C struct
   (`ns_event`): key, text, IME composition, mouse button/motion/wheel, resize, quit,
   focus. `ns_frame_begin(app, …)` returns that frame's events in an array owned by the
   frame arena.
5. **Frame:** `ns_frame_begin` / `ns_frame_end` with clear and present; resize handling;
   pacing ported from `pacing.zig` (deadline wait, re-base when late).
6. **Capture:**
   - `ns_app_options.capture_path` / `capture_frame`, and the PNG encoder ported from
     `capture.zig`;
   - if the swapchain texture cannot be a download source, render the capture frame
     through an offscreen target of the same format and blit it;
   - record which path SDL_gpu needed.
7. **Common flags:** `ns_args_parse(argc, argv, ns_app_options *)` handles `--frames N`,
   `--window WxH`, `--capture PATH`, `--capture-frame M` and `--font PATH`, so every
   program (including Lisp) gets the same flags.

**Verify:** `make test`, `make asan`, and the demo clears to the theme background:
`tools/visual/with-routing.sh --class nitrostack-demo -- build/nitrostack-demo --frames 120 --capture /tmp/c1.png --window 1280x800`.
The capture's size is correct and its colour is as expected. Resizing works.

### C-2. Batcher and solid quads; demo port

1. Port `ui/batcher.zig`: the vertex format (keep it 20 bytes if the shaders allow), quads,
   the scissor stack, and the fingerprint that excludes the stats overlay.
2. Upload through `SDL_GPUTransferBuffer` with cycling, so there is no stall and no
   frame-loop `malloc` after warm-up (X9; add the counting-allocator test).
3. Solid pipeline from `quad.vert` + `quad_solid.frag`, rebound per X5.
4. Port the demo's quad animation.

**Verify:** compare the capture with the Zig demo at the same frame (`nitrostack-demo`
from `main`, built in a worktree) using `magick compare -metric AE`. Record the number,
and check by eye that it looks the same.

### C-3. Analytic text (gate for L-2)

1. Port `text/outline.zig`: stb_truetype outline extraction and the curve table uploaded
   to a storage buffer.
2. Port `glyph.comp`, `text.vert` and `quad_text.frag` to the SDL_gpu set layout (X5).
   Keep the sharpening dial (AGENTS 728–740, default 0.4).
3. Port `text/shape.zig`: identity shaper and line layout, with `font_px` = em size
   (AGENTS 741–745).
4. API: `ns_text_run(app, x, y, utf8, len, font_px, ns_color_token)` plus a measuring
   function. One call per run, never per glyph.
5. The demo draws text.

**Verify:**
- Text capture against the Zig demo at the same font size: AE / RMSE recorded, plus a
  side-by-side crop in `PROGRESS.md`.
- Fractional zoom (2.75×) renders crisply.
- The library stays self-contained (`ldd`: SDL3 and libc only).

### C-4. Springs, idle skipping, script driver, stats

1. Port `ui/spring.zig` with its tests.
2. Idle skipping in `ns_frame_begin`/`end`: identical-fingerprint frames skip drawing, and
   the wait blocks until the next deadline or event (the nitro mechanism, AGENTS 639–660).
3. Script driver: `ns_app_options.script` takes the nitro token grammar:
   - key chords (`C-p`, `M-x`, `enter`, …), `type:TEXT`, `wait`, `wait:N`, `resize:WxH`;
   - `click:`, `dclick:`, `down:`, `move:`, `up:`, `rightclick:` and `wheel:`, all in
     logical coordinates.

   It produces real `ns_event`s, one action per presented frame.
4. `ns_app_stats`: frame time p50/p99, input→submit p50/p99, idle frames, draws skipped.

**Verify:**
- Idle CPU of a static demo is near zero (record `pidstat` or `top`).
- A scripted scroll runs at the display rate.
- `ns_app_stats` numbers are logged.

### C-5. Theme, input actions, focus, widget foundations, gallery

1. **Theme tokens:** the `../04-WIDGETS.md` §0 table (the editor palette) plus the
   syntax tokens.
2. **Input action table:** 04 §0.
3. **Event routing:** overlay first, then the focused widget, then the app (04 §0).
4. **Focus manager:** `../04-WIDGETS.md` §0 "Focus" (D19): focus follows the pointer
   between panes on motion, text entry is sticky, a drag never moves focus, and there is
   one pane ring.
5. **Gallery:**
   - `build/nitrostack-gallery --scene NAME` with deterministic scenes;
   - `tools/visual/regress.sh`, adapted from nitro's: pinned 1280x800, routing preflight,
     crop and hash, `--update`;
   - a golden for each scene.

### C-6. Widgets, in the order the RE needs them

One sub-goal per widget. For each, implement `../04-WIDGETS.md` §n:
- the canonical table, row by row, as headless tests;
- outcome enums;
- options from a closed set;
- a gallery scene + golden;
- a frame-arena allocation test.

| Sub-goal | Widget | 04 § |
|---|---|---|
| C-6.1 | Split / Divider | §1 |
| C-6.2 | ScrollView | §2 |
| C-6.3 | TreeView with find and filter | §4 |
| C-6.4 | ListView + Picker; fuzzy ranking ported from `widgets/fuzzy.zig` with its 9 tests; entries supplied by the app | §3 |
| C-6.5 | TextField | §5 |
| C-6.6 | ContextMenu + MenuBar (reusable, D20) | §6 |
| C-6.7 | ConfirmDialog | §7 |
| C-6.8 | TabStrip + TabStack (D20) | §8 |
| C-6.9 | Toast, ProgressCard, StatusBar | §9 |
| C-6.10 | Text interaction rules: word, double-click, hover settle, zoom steps | §10 |

### C-7. CodeView: the read-only code pane

A widget the RE needs for its assembly and C panes. Write its canonical table into
`../04-WIDGETS.md` as **§11** in this goal, so the Zig plan gets it too.

- **Rows per frame:** a gutter label (an address) and spans (text, syntax token, optional
  mark-colour index). Monospace.
- **Behaviour:**
  - scrolling per §2;
  - selection and copy, double-click word, and hover-word highlight after 350 ms, all
    per §10;
  - word marks in six theme colours;
  - jump landing flash (§10);
  - zoom per pane.
- **Outcomes:** `clicked(row, byte_column, span)`, `context_requested`,
  `selection_changed`.
- **Reference behaviour:** RE `ui.zig` `drawAssemblyPane` 5466, `drawDecompilerPane`
  5551, `drawWordMarks` 5650, `decompColumnAt` 3567, `asmColumnAt` 3758,
  `selectRange`/`copySelection` 3783–3851.

### C-8. Windows build (optional, later)

Cross-compile with MinGW-w64 (or `zig cc` as a C cross compiler), using the vendored SDL3
Windows package. Produce DXIL with `spirv-cross` → HLSL → `dxc`, or port the hand-written
HLSL that already exists. Install `dxc` and `spirv-cross` only with the user's consent.
Real Windows verification needs a Windows machine: ask the user.

### C-9. Performance comparison with the Zig stack

Run the same scenes (demo, gallery scroll) on nitrostack `main` (Zig) and `experimental`
(C). Measure:
- frame p50/p99;
- input→submit p50/p99;
- idle CPU;
- startup time;
- resident memory.

Put a table in `GOAL.md`. A visible slowdown or a clear regression must be explained or
fixed (D16). Report the numbers to the user.
