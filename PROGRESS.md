# PROGRESS — nitro work log

## Current Status

- **Phase:** 1 — Skeleton editor: all 9 items implemented; DoD line open (overlay p99 < 5ms not yet met)
- **Next up:** frame-pacing/latency tuning toward the 5ms contract (acquire-wait dominates), install
  vulkan-validation-layers + fcitx5-im for the two deferred verifications, X11 display_timing, then
  Phase 2 (springs, layout-stable animation, staged buffers)
- **Working code:** `./zig-out/bin/nitro` opens a real window: typing renders via rope → command layer →
  display list → shaped runs → atlas → batcher → Vulkan. `--type "…"` injects text through the real input
  path (smoke), `--frames N` self-terminates. `nitro replay` stays headless-deterministic.
- **Blockers:** none. Two verifications deferred by host gaps (no IME daemon, no validation layers) —
  install commands in PROGRESS log below.

## Log
> Newest first. Append-only — see AGENTS.md rule 5 for entry format. Fix mistakes with a new entry.

## 2026-09-04 — Phase 1 platform: SDL3 shell, Vulkan backend, atlas, batcher, editable view
- Phase: 1 — Goal: SDL3 window/input/IME; Vulkan 2D backend; glyph atlas; quad batcher; editable view;
  latency overlay
- Did: (1) `src/platform/sdl.zig` — SDL3 shell: window (RESIZABLE|HIGH_PIXEL_DENSITY|VULKAN), event pump →
  harness InputEvents (pure mapping fns, SDL-free tests), text-input/editing (IME composition state +
  SDL_SetTextInputArea caret anchoring), Ctrl+Z/Y undo/redo mapping. (2) `src/gpu/vulkan.zig` (~1.7k lines)
  — raw Vulkan 1.3: SDL-driven instance + surface, discrete-pick, graphics+present queues, MAILBOX→FIFO
  swapchain, hand-rolled bump allocator (persistent-mapped per-frame vertex/index rings, staged device-local
  atlas upload), 2 pipelines over shared quad.vert (embedded SPIR-V), dynamic rendering + dynamic
  viewport/scissor, sync model documented in-tree (2 frames in flight, per-frame fences, rebuild-proof
  semaphores), swapchain-rebuild + device-loss recreate paths, debug-utils naming via vkGetInstanceProcAddr
  dispatch. (3) `src/text/` — stb_truetype vendored by sha256 (vendor/stb + VENDOR.md), shelf-packed R8
  coverage atlas with 4-bucket subpixel cache (risk #3), identity shaper + line layout (decision #16).
  (4) `src/ui/batcher.zig` — arena quad batcher, scissor ops, greedy (pipeline, scissor) coalescing, frozen
  20-byte Vertex. (5) `src/editor/run.zig` + `main.zig` — the editable view: frame loop (per-frame arena),
  scroll-to-cursor, blinking caret, composition rendering, latency overlay (p50/p99/max frame +
  measured input→submit + labeled photon estimate), `--frames N` smoke flag, `--type "…"` demo injection
  through the real input path. (6) Shaders compiled to pinned .spv blobs (glslangValidator 1.4.357, blobs
  committed; regen command in AGENTS.md). (7) build.zig links libc/SDL3/vulkan + vendored headers (the
  Phase 1 gate recipe, applied).
- Changed/deleted: created src/platform/{root,sdl}.zig, src/gpu/vulkan.zig, src/gpu/shaders/*.{vert,frag,spv},
  src/text/{atlas,shape}.zig + stb_impl.c, src/ui/batcher.zig, src/editor/run.zig, vendor/stb/stb_truetype.h;
  rewrote build.zig (coreModule helper), src/tests.zig (+platform), module roots for gpu/text/ui/platform,
  src/main.zig (subcommands: default=editor, run, replay, version).
- Verified (exact): `zig build test --summary all` → 81/81 tests passed (Debug); `zig build` +
  `-Doptimize=ReleaseFast` exit 0; live smoke `./zig-out/bin/nitro run --frames 600 --type "…"`: 600 frames
  rendered + presented on the NVIDIA RTX 5070 (driver 610.57.4, RADV/NVIDIA matrix pending second GPU),
  exit 0, zero leak reports, `frame p50=0.15ms p99=1.97ms max=2.18ms input->submit p99=8.68ms vsync=60Hz`;
  `./zig-out/bin/nitro replay 42 1000` unchanged (deterministic). Verification caught and fixed: u16
  batcher op cast, atlas shelf packer never advanced shelf_y (sprites overlapped, atlas never grew), two
  test-expectation bugs, missing stb symbols (ad-hoc gate), ~20 cImport boundary issues (VK_INCOMPLETE
  extension enumeration with >64 entries — NVIDIA driver hits this; anonymous &.{} literals not coercing
  to [*c] params — replaced with typed arrays/one() helper), debug-utils functions not statically exported
  (loaded via vkGetInstanceProcAddr), Renderer.textures list leak.
- Notes/deviations: (a) measured input→submit p99 ≈ 7–9ms at 60Hz vsync — acquire-wait dominates; the
  5ms contract needs the pacing/latency pass (mailboxes + present timing), tracked as the Phase 1 DoD
  remainder; (b) live fcitx5 composition verification deferred — no IME daemon installed (`sudo pacman -S
  fcitx5-im` + session setup, then exercise TEXT_EDITING/commit); (c) debug validation deferred — no
  validation layers installed (`sudo pacman -S vulkan-validation-layers`, then rerun any smoke — the debug
  path picks the layer up automatically); (d) X11 VK_GOOGLE_display_timing real-photon timing still TODO,
  estimate is labeled as estimate (risk #4); (e) device-loss recreate path implemented, not yet
  fault-injected; (f) screenshot-based visual proof not captured — the operator desktop was in active use;
  the user should run `./zig-out/bin/nitro --type "hello"` for eyeball verification.

## 2026-09-04 — Phase 1 core: rope, command layer, headless harness
- Phase: 1 — Goal: headless harness (input queue → editor core → display list, deterministic replay +
  rope fuzz); command/transaction layer + generation counters; persistent sum-tree rope + marks/anchors
- Did: (1) `src/buffer/rope.zig` — refcounted persistent sum-tree rope: immutable ≤512B leaf chunks,
  `{bytes, newlines}` summaries, path-copy edits, O(1) snapshot via refcount bumps, per-rope anchor table
  with gravity shift rules; 17 test blocks incl. fuzz (4 seeds × 2500 ops, content + every anchor compared
  to the oracle after EVERY op) against `src/buffer/gap_oracle.zig` (naive gap-buffer oracle). (2)
  `src/editor/commands.zig` — typed EditOp/Transaction + History: atomic apply (validate whole tx in
  sequential frames → pre-allocate everything → mutate), per-op inverse records, undo/redo move entries
  between stacks, generation +1 on every successful apply/undo/redo, monotonic, never reused (risk #6).
  (3) `src/editor/state.zig` — EditorState view model: byte cursor with codepoint-aligned movement +
  cursorTo boundary snap, all mutations via History (decision #15), seam-rule undo/redo cursor
  ({undo_cursor, redo_cursor} per entry). `src/core/harness.zig` — InputEvent queue → EditorState →
  DisplayList rebuilt from a per-step arena (retain capacity; the future zero-alloc frame-loop shape),
  deterministic `runScript`/`ReplayResult` with content + rolling display hashes. `src/main.zig` —
  `nitro replay [seed] [events]` subcommand. (4) `build.zig` — Phase 1 C-link gate cleared: default
  target pins glibc 2.43 so Zig substitutes its bundled glibc for GCC 16's crt1.o (`.sframe` /
  R_X86_64_PC64 in the self-hosted linker); verified C link of libSDL3.so.0 + libvulkan builds and runs.
- Changed/deleted: created src/buffer/rope.zig, src/buffer/gap_oracle.zig, src/editor/commands.zig,
  src/editor/state.zig, src/core/harness.zig; rewrote module roots src/{buffer,editor,core}/root.zig
  (re-exports + test aggregation); extended src/main.zig; build.zig default target + header.
- Verified (exact): `zig build test --summary all` → 45/45 tests passed (3s, Debug); `zig build` exit 0;
  `zig build -Doptimize=ReleaseFast` exit 0; `./zig-out/bin/nitro` → `nitro 0.0.0`;
  `./zig-out/bin/nitro replay 7` → seed=7 events=500 final_bytes=507 generation=355, byte-identical across
  runs and optimize modes; one-off gate probe (`zig build-exe` with `-lc -lSDL3 -lvulkan
  -target x86_64-linux-gnu.2.43`) exit 0, ran, correct DT_NEEDED.
- Notes/deviations: verification caught two real subagent bugs — (a) rope leaked the entire old tree on
  every insert/delete (root slot ref never released; fixed by releasing the old root before reassigning);
  (b) byte-stepped cursor movement could land mid-codepoint, later edits then split codepoints and the
  buffer could become invalid UTF-8, after which undo correctly rejected the captured text
  (error.InvalidUtf8); fixed by codepoint-aligned cursor movement + the seam-based undo/redo cursor rule.
  The fuzz-vs-oracle and leak-checking test design caught both exactly as intended. v1 simplifications
  (documented in-code): rope-level delete may split codepoints (state keeps alignment), display cursor_col
  is byte-based, anchor shifting is O(A) per edit, undo stack unbounded. Rope/frame-path benchmark numbers
  are deferred to the SDL/Vulkan integration where the latency overlay exists to measure them (perf
  contract rule 6).

## 2026-09-04 — Phase 0 dependency plan
- Phase: 0 — Goal: Dependency plan: SDL3 and Vulkan headers vendored/resolved, loader strategy documented
- Did: DEPENDENCIES.md — measured system inventory with verbatim transcript (zig 0.16.0 on PATH, not an
  Arch package; sdl3 3.4.14-1.1 via pkg-config name `sdl3`; vulkan-icd-loader 1.4.357 with headers
  vendored under vendor/Vulkan-Headers v1.4.357 sha256-pinned (see vendor/VENDOR.md); tree-sitter
  0.26.9 system lib present, headers via vendored source; stb_truetype missing → vendored-by-hash
  Phase 1; cc = GCC 16.2.1, clang 22.1.8). Strategies: SDL3 + Vulkan loader = system packages via
  pkg-config; tree-sitter + stb = vendored-by-hash in vendor/ (Phase 1).
- Changed/deleted: created DEPENDENCIES.md
- Verified: all claims from commands run on this machine; transcript embedded in DEPENDENCIES.md.
- Notes/deviations: vulkan-headers system package absent by design (vendored instead); loader matrix
  RADV + NVIDIA proprietary per risk #5.

## 2026-09-04 — Phase 0 scaffold + toolchain pin
- Phase: 0 — Goal: Repo scaffold / CI-verification path
- Did: build.zig (nitro exe + sidecar exe + `test` step via src/tests.zig aggregator importing all 9
  modules); src/main.zig headless entry with `pub const version = "0.0.0"` + semver unit test; 8 module
  root.zig placeholders; sidecar/src/main.zig identity probe; build.zig.zon with fingerprint +
  minimum_zig_version 0.16.0; .gitignore (zig-out/, .zig-cache/).
- Changed/deleted: build.zig, build.zig.zon, src/main.zig, src/tests.zig,
  src/{core,gpu,buffer,text,ui,editor,lsp,ai}/root.zig, sidecar/src/main.zig, .gitignore
- Verified (exact): `zig version` → `0.16.0`; `zig build` exit 0; `zig build test --summary all` →
  `3/3 steps succeeded; 2/2 tests passed`; `zig build -Doptimize=ReleaseFast && ./zig-out/bin/nitro` →
  stdout `nitro 0.0.0`, exit 0.
- Notes/deviations: headless core per decision #14 — zero C deps in the exe; observed local constraint:
  linking C (linkLibC) fails on this host (GCC 16 crt1.o .sframe vs Zig 0.16.0 self-hosted linker;
  -flld segfault) — documented in build.zig header, must be resolved in Phase 1 before SDL3/vulkan link.

## 2026-09-03 — Deep architecture review; risk register added
- Phase: 0 — Goal: Foundation (planning pass before build)
- Did: full risk analysis of the planned stack; added core decisions #14–#17 (headless core split,
  typed command/transaction layer, shaped-run layout from day 1, refcounted rope + marks API), new
  "Risk register" section (12 ranked risks with standing mitigations), and roadmap amendments:
  Phase 1 gains headless harness + command layer + IME verification + subpixel glyph cache + device-loss
  path; Phase 4 gains crash-safe persistence as a prerequisite gate + adversarial-stream tests.
- Changed/deleted: GOAL.md (decisions table, risk register, Phases 1/4, non-goals)
- Verified: n/a (planning)
- Notes/deviations: honest correction — `VK_GOOGLE_display_timing` is not reliably available via the
  Wayland WSI; latency overlay must distinguish measured (input→submit) from estimated (submit→photon).
  Highest-leverage new decision is #14 (headless core split) — enables deterministic replay/fuzz tests
  and must exist before Phase 1 code, not after.

## 2026-09-03 — Project docs created
- Phase: 0 — Goal: Foundation
- Did: wrote AGENTS.md (agent handbook/workflow), GOAL.md (vision, perf contract, core decisions, phased roadmap), PROGRESS.md (this file)
- Changed/deleted: created AGENTS.md, GOAL.md, PROGRESS.md
- Verified: n/a (docs only)
- Notes/deviations: stack decision of record = Zig + SDL3 + raw Vulkan (Linux-first), Xi-style persistent rope, Zig AI sidecar over stdio JSON-lines, 3D-ready renderer seam. Reference for all future sessions: AGENTS.md rules.