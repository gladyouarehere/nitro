# HANDOFF — restart note (2026-09-04)

Current toolchain: **Zig 0.17.0** (upgraded 2026-10-22). Use
`zig build -Dsystem-install=false`, `zig build -Doptimize=fast -Dsystem-install=false`,
and `zig build test --summary all`. The 0.16 references below describe earlier
verification; see `PROGRESS.md` for the migration and current results.

Context for a fresh agent/director session. Durable sources of truth: AGENTS.md (rules + commands +
repo layout), GOAL.md (spec + roadmap), PROGRESS.md (status + log), DEPENDENCIES.md (host deps +
linker recipe), vendor/VENDOR.md (pinned third-party code). This file is restart glue and may be
deleted once superseded.

## Where the project stands
- Phase 2 (Fluidity) and Phase 3 (Intelligence) are complete. Phase 4 — AI-native editing has
  crash-safe persistence (prerequisite gate, risk #8) and the sidecar binary done (2026-09-05).
  Remaining Phase 4: ghost-text completions, streaming AI edits, per-hunk accept/reject UI (see
  "Next up" below). Phase 4 DoD: an AI edit streams into a file with the fluid animations at full
  frame rate; kill -9 on sidecar or editor mid-stream loses no user work. Tracked residuals live in
  PROGRESS.md "Current Status" (X11 presentation timing, IME daemon, LSP server→client requests
  answered MethodNotFound, didChange full-doc sync copies text once per change).
- Phase 2 modules/APIs added this session:
  - `src/text/shape.zig`: Span/layoutRun/runWidth — layout-stable span layout; PlacedGlyph gained
    scale_x/alpha so only following glyphs move and y is never scaled.
  - `src/ui/anim.zig`: fixed 128-span spring animator, insert-preferential eviction; insert expands
    0→1, delete collapses 1→0, scale doubles as opacity.
  - `src/editor/staging.zig`: staged branch (O(1) rope snapshot + anchors), typewriter revealedBytes,
    arena-owned previewBytes frame preview, StaleEdit generation gates, error.NotCodepointBoundary
    enforcement at stage time (three behavior tests), commit as ONE applyTransaction undo step
    (seam + rebase), reserve() preallocation; pinned shadow/base released when the pool empties.
    shadow() remains for branch mechanics/debug and is frame-unsafe when dirty.
  - `src/editor/state.zig`: pub Seam + applyTransaction.
  - `src/core/harness.zig`: public refreshDisplay (rebuilds without folding the replay hash).
  - `src/editor/run.zig`: frame loop pre-stages/reserves the stream, renders previewBytes while
    staged, refreshes display after commit; RunStats stream_revealed_bytes/stream_committed.
  - `src/main.zig`: `run --stream/--cps/--chunk/--chunk-frames`; `stream` subcommand printing both
    demo lines; CLI guards `--at` boundary + `--stream` UTF-8 (verified: usage + clean exit, no
    Vulkan init on bad input).
- Verified (exact): `zig build test --summary all` → 156/156 pass, 0 fail, 0 skip (3/3 steps
  succeeded; +3 staging codepoint-boundary tests, −2 deleted mirror tests under review dedup);
  `zig build` and `zig build -Doptimize=ReleaseFast` exit 0; `zig fmt --check` clean across the
  changed union. `./zig-out/bin/nitro replay 42 1000` → content_hash 3295499639128179655,
  display_hash 2353964954527251259, generation 664; `replay 7 500` → content_hash
  14787283938390550478, display_hash 3303601275975989653, generation 355. `./zig-out/bin/nitro
  stream` prints both invariant demo lines (stream + collapse, static_match/shortened_match, zero
  prefix drift). ReleaseFast live GPU stream: `run --frames 40000 --stream <154B multiline ASCII>
  --cps 45 --chunk 3 --chunk-frames 2` → exit 0, frame p50=0.08ms p99=0.76ms max=0.78ms,
  stream_revealed=154B stream_committed=true, 120Hz. Typing regression: `run --frames 600 --type
  <240 ASCII bytes>` → 120 samples, input-process→submit p99 1.08ms, frame p50 0.11ms p99 1.36ms
  max 1.58ms (far under the 5ms contract). CLI guards verified: `stream --at 999` prints usage and
  exits cleanly; `run --stream` with invalid UTF-8 argv prints "--stream TEXT must be valid UTF-8"
  + usage and never initializes Vulkan. Forced VK_LAYER_KHRONOS_validation on the live streaming
  path: 0 errors, 0 warnings.
- Phase 1 — Skeleton editor: all 9 roadmap items and the DoD remain complete.
- Full stack green: platform/sdl → core harness/state → buffer rope → editor commands → text
  atlas/shape → staged branch/preview + span spring animator → UI analytic springs + fixed-stack
  scissored batcher → Vulkan. Per-frame animation is allocation-free and survives resize/
  device-loss stalls with a bounded monotonic delta.
- Toolchain: zig 0.16.0 (PATH, not an Arch package); glslangValidator 1.4.357 (shaders → committed
  .spv blobs; regen command in AGENTS.md).

## Residual verifications (host gaps — install, then rerun)
1. `./install_arch_dependencies.sh --with-ime` → enable an IME in the session → type CJK into nitro →
   watch SDL_EVENT_TEXT_EDITING composition + commit (risk #9). Plumbing is in; a live daemon is
   needed. `fcitx5` 5.1.21 is installed but no daemon has been configured/run.
2. ~~Fault-inject device loss (RenderDoc / driver reset) to exercise the recreate path (risk #5).~~
   **DONE (2026-09-05)**: `NITRO_FAULT_DEVICE_LOST`/`_SITE`/`_REPEAT` fault injection added to
   src/gpu/vulkan.zig; the recreate path was exercised at all four call sites (fence/acquire/
   submit/present), incl. a 25× repeat stress — see PROGRESS 2026-09-05.
3. X11: real submit→photon via VK_GOOGLE_display_timing (currently estimate-labeled, risk #4).

Closed: ~~validation layers~~ **DONE (2026-09-04)**: `vulkan-validation-layers`
1.4.357.0-1.1 installed; forced `VK_LAYER_KHRONOS_validation` on the live streaming path →
0 errors, 0 warnings.

## New machine? Run this first
`./install_arch_dependencies.sh --with-zig` provisions an Arch/CachyOS host: measured pacman set, GPU ICD
auto-detected from sysfs PCI display-class vendor IDs, plus the SHA-256-pinned zig 0.16.0 tarball
(zig is not an Arch package here). `--check` reports without installing. Per-package rationale lives
in DEPENDENCIES.md → "Resolution commands". Note `ttf-dejavu` is a hard runtime dependency:
`src/editor/run.zig:74` hard-codes `/usr/share/fonts/TTF/DejaVuSans.ttf`.

## Next up (restart from here)

Ghost-text completions are complete (2026-09-05): `src/ai/client.zig` owns the
worker-threaded sidecar pipes and fixed SPSC result events; `src/editor/ghost.zig`
owns request/generation/cursor guarding, bounded preview bytes, the opacity spring,
and one-transaction acceptance. In the editor, Ctrl+Space requests, Tab accepts,
Escape dismisses, ordinary input supersedes, and a 450ms idle debounce requests
when a real sidecar model is configured. `nitro ghost` and `run --ghost ...` are
offline deterministic exercise paths; see the newest PROGRESS entry for evidence.

Recommended next goal (lowest unchecked roadmap item):
**Streaming AI edits: token typewriter, deletion collapse, char-diff morph, stable
anchoring; adversarial-stream tests.** The Phase 2 staging/typewriter/collapse
machinery already exists; connect it to real sidecar chunks without weakening the
generation guards or persistence gate. Per-hunk accept/reject remains after that.

Verify the world before starting: `zig build test --summary all` → 291/291 pass
(0 fail); `zig build` and `zig build -Doptimize=ReleaseFast` exit 0. Replay
fingerprints remain `replay 7 500` → 14787283938390550478 /
3303601275975989653 / 355 and `replay 42 1000` → 16639508288403462086 /
7361550693311097886 / 667.

Probe the sidecar manually: pipe JSON lines (one per line, each starting `{"v":1,...}`) into
`./zig-out/bin/sidecar` — `hello` first, then `generate` with `"provider":"llama_cpp"` and a
base_url pointing at any local OpenAI-compatible server.

Harness note: the `fast` worker flavor currently routes to an anthropic model that is hard
rate-limited; prefer `good` sessions or expect 429s.

## Phase 1 gate — RESOLVED (2026-09-04)
- Native `linkLibC` was broken on this host (GCC 16 `crt1.o` `.sframe` → unhandled `R_X86_64_PC64`
  in Zig 0.16.0's self-hosted ELF linker; `-flld` segfaults; evidence in DEPENDENCIES.md).
- build.zig pins the default target to glibc 2.43 so Zig substitutes its bundled glibc; a `-Dtarget`
  override still wins. Verified: C link of libSDL3.so.0 + libvulkan builds and runs.

## Dependency facts (measured, see DEPENDENCIES.md)
- SDL3 3.4.14 system package; pkg-config name is lowercase `sdl3` (`-lSDL3`).
- Vulkan: system loader libvulkan 1.4.357; headers VENDORED (`vendor/Vulkan-Headers/include/`,
  tag v1.4.357, sha256 in vendor/VENDOR.md). Validation layers installed
  (`vulkan-validation-layers` 1.4.357.0-1.1); the debug build enables the layer automatically.
- stb_truetype: VENDORED (`vendor/stb`, sha256 in vendor/VENDOR.md) — consumed via src/text/stb_impl.c.
- tree-sitter 0.26.9 system lib; consumable headers come from vendored source in Phase 3 (hash-pinned).
- C compilers: GCC 16.2.1, clang 22.1.8.

## Director/worker conventions that worked
- Self-contained briefs with frozen contracts; disjoint file scopes per agent; docs (GOAL/PROGRESS/
  AGENTS/HANDOFF) kept by the orchestrator; verification gates run only by the orchestrator.
- Verify every worker claim by building/running — agent-reported "verified" repeatedly meant
  "ast-check clean" only; real compile/link/runtime issues surfaced at the gate (rope root leak,
  cursor codepoint invariant, shelf packer, cImport boundary issues, VK_INCOMPLETE enumeration).
- `zig build test` prints nothing on success in zig 0.16.0; use `--summary all`.
- Never trust `tail`-suppressed build output when iterating: a printed `.zig-cache/...build ...`
  command line is the FAILURE footer, not success.
- Prior transcripts (audit only): history://phase0-scaffold-2, history://phase0-deps,
  history://RopeAgent, history://CmdAgent, history://HarnessAgent, history://FixAgent,
  history://SdlShell, history://VkBackend, history://GlyphAtlas, history://QuadBatcher,
  history://IntegrationAgent.
