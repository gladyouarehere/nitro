# HANDOFF — restart note (2026-09-04)

Context for a fresh agent/director session. Durable sources of truth: AGENTS.md (rules + commands +
repo layout), GOAL.md (spec + roadmap), PROGRESS.md (status + log), DEPENDENCIES.md (host deps +
linker recipe), vendor/VENDOR.md (pinned third-party code). This file is restart glue and may be
deleted once superseded.

## Where the project stands
- Phase 2 — Fluidity: the spring-engine roadmap item is complete. A 16-byte analytic critically
  damped scalar spring drives document scroll and caret x/y render coordinates; logical editor state
  stays immediate. Animated text/caret/IME is clipped below the overlay, and SDL candidate placement
  follows the rendered caret. No panel exists yet; future panel motion uses the same primitive.
- Native text is visibly working: printable ASCII is prewarmed in all four subpixel buckets, lazy
  Unicode bakes queue dirty R8 atlas subregions through frame-safe persistent staging, sampler UVs are
  normalized, and y-down editor coordinates render upright at top-left. Vulkan 1.3 dynamic rendering
  is queried/enabled, and both pipelines track swapchain format changes transactionally.
- Phase 1 — Skeleton editor: all 9 roadmap items and the DoD remain complete.
- Verified (exact): `zig build test --summary all` → 98/98 tests; `zig build` and ReleaseFast exit 0;
  active-window pixel capture of `./zig-out/bin/nitro run --type "hello from nitro"` visibly confirmed
  upright overlay and editor text; sustained ReleaseFast Unicode input over a full 120-sample window
  produced frame p99 0.52ms and input-processing→submit p99 1.02ms at reported 60Hz;
  `./zig-out/bin/nitro replay 42 1000` retained deterministic hashes and generation 664.
- Full stack green: platform/sdl → core harness/state → buffer rope → editor commands → text
  atlas/shape → UI analytic springs + fixed-stack scissored batcher → Vulkan. Per-frame animation is
  allocation-free and survives resize/device-loss stalls with a bounded monotonic delta.
- Toolchain: zig 0.16.0 (PATH, not an Arch package); glslangValidator 1.4.357 (shaders → committed
  .spv blobs; regen command in AGENTS.md).

## Residual verifications (host gaps — install, then rerun)
1. `./install_arch_packages.sh --with-ime` → enable an IME in the session → type CJK into nitro →
   watch SDL_EVENT_TEXT_EDITING composition + commit (risk #9). Plumbing is in; a live daemon is
   needed. `fcitx5` 5.1.21 is installed but no daemon has been configured/run.
2. ~~validation layers~~ **DONE (2026-09-04)**: `vulkan-validation-layers` 1.4.357.0-1.1 is installed;
   the debug build enables the layer automatically. Not yet *acted on* — no smoke run has been audited
   for validation output since the new atlas-upload/pipeline-replacement code landed. Do this first.
3. Fault-inject device loss (RenderDoc / driver reset) to exercise the recreate path (risk #5).
4. X11: real submit→photon via VK_GOOGLE_display_timing (currently estimate-labeled, risk #4).

## New machine? Run this first
`./install_arch_packages.sh --with-zig` provisions an Arch/CachyOS host: measured pacman set, GPU ICD
auto-detected from sysfs PCI display-class vendor IDs, plus the SHA-256-pinned zig 0.16.0 tarball
(zig is not an Arch package here). `--check` reports without installing. Per-package rationale lives
in DEPENDENCIES.md → "Resolution commands". Note `ttf-dejavu` is a hard runtime dependency:
`src/editor/run.zig:74` hard-codes `/usr/share/fonts/TTF/DejaVuSans.ttf`.

## Next up
1. Phase 2 layout-stable animation: span shrink/expand with no reflow during motion.
2. Then staged/shadow buffer mechanics and the scripted streaming-insert DoD demo.
3. Residual platform verification: IME daemon, validation layers, device-loss injection, X11 timing.
4. Phase 3 will need tree-sitter vendored by hash (DEPENDENCIES.md policy).

## Phase 1 gate — RESOLVED (2026-09-04)
- Native `linkLibC` was broken on this host (GCC 16 `crt1.o` `.sframe` → unhandled `R_X86_64_PC64`
  in Zig 0.16.0's self-hosted ELF linker; `-flld` segfaults; evidence in DEPENDENCIES.md).
- build.zig pins the default target to glibc 2.43 so Zig substitutes its bundled glibc; a `-Dtarget`
  override still wins. Verified: C link of libSDL3.so.0 + libvulkan builds and runs.

## Dependency facts (measured, see DEPENDENCIES.md)
- SDL3 3.4.14 system package; pkg-config name is lowercase `sdl3` (`-lSDL3`).
- Vulkan: system loader libvulkan 1.4.357; headers VENDORED (`vendor/Vulkan-Headers/include/`,
  tag v1.4.357, sha256 in vendor/VENDOR.md). Validation layers NOT installed (see residual #2).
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
