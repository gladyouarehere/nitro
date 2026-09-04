# PROGRESS — nitro work log

## Current Status

- **Phase:** 3 — Intelligence; next up tree-sitter incremental highlighting on the rope, then the
  LSP client (stdio JSON-RPC)
- **Working code:** Phase 2 complete — shaped-run span layout, fixed-storage spring animator
  (insert expands 0→1, delete collapses 1→0, scale doubles as opacity), staged branch/preview with
  generation staleness and codepoint-boundary enforcement (three behavior tests), one-transaction
  staged commit with undo,
  arena-owned per-frame preview, immediate Harness display refresh after commit.
- **Blockers:** none on the roadmap. Residual live IME daemon, device-loss fault injection and X11
  real presentation timing remain deferred; the validation-layer residual is closed
  (see HANDOFF.md).

## Log
> Newest first. Append-only — see AGENTS.md rule 5 for entry format. Fix mistakes with a new entry.

## 2026-09-04 — Phase 2 layout-stable staging and stream animation
- Phase: 2 — Goal: both remaining Phase 2 goals
- Did: text/shape.zig Span/layoutRun/runWidth + PlacedGlyph scale_x/alpha (layout-stable: only
  following glyphs move, y never scaled); src/ui/anim.zig fixed 128-span spring animator with
  insert-preferential eviction; src/editor/staging.zig staged branch (O(1) snapshot + anchors),
  typewriter revealedBytes, previewBytes(arena) frame preview, StaleEdit generation gates,
  error.NotCodepointBoundary boundary enforcement at stage time (three behavior tests), commit as
  ONE applyTransaction
  undo step with seam + rebase, reserve() preallocation, pinned shadow/base released when the pool
  empties; src/editor/state.zig pub Seam + applyTransaction; src/core/harness.zig public
  refreshDisplay (rebuilds without folding the replay hash); src/editor/run.zig frame loop
  pre-stages/reserves the stream, renders previewBytes while staged, refreshes display after
  commit, RunStats stream_revealed_bytes/stream_committed; src/main.zig run
  --stream/--cps/--chunk/--chunk-frames + stream subcommand printing both demo lines.
  Review-driven fixes included: stale Harness display after out-of-band commit; per-reveal
  long-lived rope snapshot replaced by arena preview (shadow() kept for branch mechanics/debug,
  documented frame-unsafe when dirty); dead animator shift APIs and unobservable eviction snap
  removed; reveal-rate arithmetic deduplicated onto staging.revealedBytes; CLI guards for --at
  boundaries and --stream UTF-8.
- Changed/deleted: created src/editor/staging.zig, src/editor/stream.zig, src/ui/anim.zig;
  modified src/text/shape.zig, src/ui/root.zig, src/editor/{root,state,run}.zig,
  src/core/harness.zig, src/main.zig, GOAL.md, PROGRESS.md, HANDOFF.md, AGENTS.md; no files
  deleted.
- Verified: `zig build test --summary all` → 156/156 pass, 0 fail, 0 skip (3/3 steps succeeded;
  net +1 vs the pre-fix gate: +3 staging codepoint-boundary tests, −2 deleted mirror tests under
  review dedup); `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig fmt --check` clean across the changed union
  (src/core/harness.zig src/editor/root.zig src/editor/run.zig src/editor/staging.zig
  src/editor/stream.zig src/editor/state.zig src/main.zig src/text/shape.zig src/ui/anim.zig
  src/ui/root.zig). `./zig-out/bin/nitro replay 42 1000` → content_hash 3295499639128179655,
  display_hash 2353964954527251259, generation 664; `replay 7 500` → content_hash
  14787283938390550478, display_hash 3303601275975989653, generation 355.
  `./zig-out/bin/nitro stream`: `stream: frames=51 revealed=41B spans=41 peak_spans=6
  committed=true pen_step_max=14.6627px prefix_step_max=0.0000px nonmonotonic=0 vshift=0
  static_match=true arena_peak=52646B arena_growth=0` and `collapse: frames=12 collapsed=18cp
  prefix_step_max=0.0000px follower_step_max=113.6633px slide=169.6392px range_advance=169.6393px
  nonmonotonic=0 vshift=0 shortened_match=true committed=true`. ReleaseFast live GPU:
  `run --frames 40000 --stream <154B multiline ASCII> --cps 45 --chunk 3 --chunk-frames 2` → exit 0,
  frame p50=0.08ms p99=0.76ms max=0.78ms, stream_revealed=154B stream_committed=true, 120Hz.
  Typing regression: `run --frames 600 --type <240 ASCII bytes>` → 120 samples,
  input-process→submit p99 1.08ms, frame p50 0.11ms p99 1.36ms max 1.58ms (far under the 5ms
  contract). CLI guards verified: `stream --at 999` prints usage and exits cleanly; `run --stream`
  with invalid UTF-8 argv prints "--stream TEXT must be valid UTF-8" + usage and never initializes
  Vulkan. Forced VK_LAYER_KHRONOS_validation on the live streaming path: 0 errors, 0 warnings.
- Notes/deviations: 128-span pool evicts oldest insert first; delete choreography must never
  exhaust the pool (absent span renders static scale 1; current collapse uses one span);
  quad-origin x snaps ≤1 texel at subpixel-bucket crossings while pen = x − bearing_x·scale_x is
  the continuous invariant; reveal must not outrun the chunk feed (a drained stream ends
  .streaming→.staged); submit→photon remains estimated on Wayland; matchesStatic proves bytes+
  at-rest while the measured no-op is the post-commit frame compare.

## 2026-09-04 — Arch provisioning script; dependency corrections
- Phase: 2 — Goal: none (tooling/reproducibility; unblocks working on a second machine)
- Did: added `install_arch_packages.sh`, the executable form of DEPENDENCIES.md. Installs the measured
  package set, auto-detects the GPU's Vulkan ICD by reading display-class (`0x03`) PCI vendor IDs
  straight from sysfs so detection needs nothing installed, then verifies every prerequisite and exits
  non-zero if any is unsatisfied. Flags: `--check` (report only), `--with-zig`, `--with-ime`,
  `--no-driver`, `--yes`. Zig is not an Arch package here, so `--with-zig` downloads the upstream
  0.16.0 tarball and refuses to install on a SHA-256 mismatch. Idempotent (`pacman --needed`; skips an
  already-extracted zig). Found and fixed two documentation defects while deriving the list:
  (1) `ttf-dejavu` was an **undocumented hard runtime dependency** — `src/editor/run.zig:74` hard-codes
  `/usr/share/fonts/TTF/DejaVuSans.ttf` as the default `font_path`, and the atlas/shape fixtures
  `error.SkipZigTest` without it, so a font-less machine loses glyph test coverage silently instead of
  failing; (2) DEPENDENCIES.md promised a SHA-256-pinned zig fallback but recorded no hash — now
  measured and recorded. Also corrected the stale "validation layers absent" claim: they are installed.
- Changed/deleted: created `install_arch_packages.sh` (executable); modified `AGENTS.md` (Commands +
  Repo layout per rules 8/9), `DEPENDENCIES.md` (zig hash pin, new Fonts section, validation-layer
  status, rewritten Resolution commands with a per-package rationale table), `PROGRESS.md`,
  `HANDOFF.md`; no files deleted.
- Verified: `bash -n` clean; `./install_arch_packages.sh --check` → all 8 packages present, GPU detected
  as `nvidia-utils` from vendor `0x10de`, all 7 prerequisite probes ok, exit 0. Pinned-zig path
  exercised end to end in a throwaway prefix with a stripped PATH: download → `sha256sum -c` → `OK`
  → extract → `zig version` = `0.16.0`; re-run reused the extraction without re-downloading; the
  off-PATH case reports `[PATH] zig 0.16.0 installed at … but not on PATH` and exits 1, distinct from
  the not-installed case. `--help` renders, unknown flag exits 2. Repo unaffected: `zig build test
  --summary all` → 98/98, `./zig-out/bin/nitro replay 42 1000` → content hash 3295499639128179655,
  display hash 2353964954527251259, generation 664.
- Notes/deviations: no C toolchain package is required — zig compiles `src/text/stb_impl.c` itself and
  links its own bundled glibc (build.zig pins glibc 2.43), so `base-devel`/gcc are deliberately absent
  from the list. `vulkan-headers`, stb and tree-sitter stay out by design (vendored/hash-pinned).
  `fcitx5-im` is a pacman *group*, not a package, so the script lists its four member packages to keep
  `pacman -Qq` presence checks working. `nvidia-utils` ships the ICD but not the kernel module; the
  script warns when `/sys/module/nvidia` is absent.

## 2026-09-04 — Visible text rendering and dynamic atlas sync
- Phase: 1 — Goal: Vulkan 2D backend and stb_truetype glyph atlas
- Did: repaired the clear-only native window end to end. Made the fixed R8 atlas backing stable,
  tracked the union of lazily baked glyph rectangles, normalized texel UVs, and added fence-safe
  per-frame-slot dirty texture uploads. Prewarmed printable ASCII in every subpixel bucket before the
  initial full upload, while non-ASCII glyphs remain lazy. Required and explicitly enabled Vulkan 1.3
  dynamic rendering; selected the initial swapchain format before creating either graphics pipeline;
  made format-changing swapchain recreations replace both pipelines transactionally. Corrected the
  positive-height Vulkan viewport transform so y-down editor pixels render upright at top-left.
- Changed/deleted: modified `src/text/atlas.zig`, `src/editor/run.zig`, `src/gpu/vulkan.zig`,
  `src/gpu/shaders/quad.vert`, regenerated `src/gpu/shaders/quad.vert.spv`, and updated
  `PROGRESS.md` and `HANDOFF.md`; no files deleted.
- Verified: regenerated the vertex shader with glslangValidator 1.4.357; `zig build test --summary all`
  → 98/98 tests passed; `zig build` and `zig build -Doptimize=ReleaseFast` exit 0; actual ReleaseFast
  window `./zig-out/bin/nitro run --type "hello from nitro"` plus active-window pixel capture visibly
  showed the overlay and editor text upright at top-left; sustained dynamic Unicode smoke
  `./zig-out/bin/nitro run --frames 600 --type <160 Unicode codepoints>` → 600 presented frames,
  frame p50 0.06ms, p99 0.52ms, max 0.53ms and input-processing→submit p99 1.02ms over the full
  120-sample window at reported 60Hz; `./zig-out/bin/nitro replay 42 1000` retained content hash
  3295499639128179655, display hash 2353964954527251259, and generation 664.
- Notes/deviations: the original blank frame had three independent causes: the GPU atlas was uploaded
  before lazy baking and never refreshed, pipelines captured `VK_FORMAT_UNDEFINED` before swapchain
  selection while dynamic rendering was not enabled, and the pixel transform inverted Vulkan's
  positive-height viewport Y convention. Short 14–16-sample startup runs still retain the first-driver-
  submission outlier in nearest-rank p99; the required full 120-sample window is 1.02ms. Vulkan
  validation layers remain unavailable.

## 2026-09-04 — Phase 2 critically damped spring motion
- Phase: 2 — Goal: Spring engine; all scrolling/cursor/panel motion spring-driven
- Did: added a 16-byte allocation-free scalar spring with an exact critically damped closed-form step,
  bounded frame delta, continuous retargeting, and exact rest canonicalization. Integrated persistent
  document-scroll and caret x/y springs between the deterministic display list and quad batcher;
  fractional visible-line selection and a content scissor prevent animated rows from entering the
  overlay. Caret, IME composition, and SDL candidate placement share the same rendered coordinates.
  Replaced the batcher's arena-backed scissor list with a fixed inline stack so scissor state cannot
  retain invalid arena pointers across frame resets. No panel exists yet; future panel properties reuse
  the same scalar primitive rather than a second animation system.
- Changed/deleted: created `src/ui/spring.zig`; modified `src/ui/root.zig`,
  `src/ui/batcher.zig`, `src/editor/run.zig`, `GOAL.md`, `PROGRESS.md`, `HANDOFF.md`; no files deleted.
- Verified: `zig fmt src/ui/spring.zig src/ui/root.zig src/ui/batcher.zig src/editor/run.zig` clean;
  `zig build test --summary all` → 94/94 tests passed; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; actual ReleaseFast window smoke
  `./zig-out/bin/nitro run --frames 1200 --type <40-line text>` exercised horizontal caret motion,
  newline motion, cursor-follow scrolling, clipping, batching, Vulkan submit/present, and spring
  settling with frame p50 0.07ms, p99 1.42ms, max 3.18ms and input-processing→submit p99 0.79ms over
  120 samples at reported 60Hz; `./zig-out/bin/nitro replay 42 1000` retained the deterministic hashes
  and generation 664.
- Notes/deviations: animation remains presentation-only; no wall clock entered EditorState, Harness, or
  replay hashes. The native window path ran successfully, but this harness cannot capture trustworthy
  native-window pixels, so pixel-level visual confirmation was not performed; analytic spring and
  geometry/scissor behavior are covered by deterministic tests. Validation layers remain unavailable.

## 2026-09-04 — Phase 1 latency gate and Vulkan semaphore correctness
- Phase: 1 — Goal: Skeleton editor definition of done (input latency and frame-path integrity)
- Did: replaced the ambiguous post-present input metric with an exact post-pump
  input-processing→successful-queue-submit interval in one monotonic clock domain; exposed the
  120-sample population and `n/a` for zero samples; discarded failed-frame timing. Added the exact
  queue-submit timestamp to renderer stats. Corrected binary semaphore lifetime by retaining
  frame-slot acquire semaphores while moving present-ready semaphores to swapchain-image ownership.
- Changed/deleted: modified `src/gpu/vulkan.zig`, `src/editor/run.zig`, `GOAL.md`, `PROGRESS.md`,
  `HANDOFF.md`; no files deleted.
- Verified: `zig fmt src/gpu/vulkan.zig src/editor/run.zig` clean;
  `zig build test --summary all` → 82/82 tests passed; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; two ReleaseFast runs of
  `./zig-out/bin/nitro run --frames 360 --type <240 ASCII characters>` → 120/120 input samples,
  input-processing→submit p99 4.54ms and 1.29ms at reported 60Hz, frame p99 1.44ms and 0.93ms;
  `./zig-out/bin/nitro run --frames 20` → zero-input metric `n/a`, sample count 0;
  `./zig-out/bin/nitro replay 42 1000` → deterministic hashes, generation 664.
- Notes/deviations: the earlier 8.68ms result came from one cold sample: `--type "…"` injects one
  Unicode codepoint, and no-input frames never evict it from the input ring. Sustained input already
  met the contract, so no risky acquire/pump reorder was added. The measured interval intentionally
  starts after SDL polling; native event queue age is not mislabeled as measured. Submit→photon
  remains explicitly estimated on this Wayland host. Vulkan validation layers remain unavailable.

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