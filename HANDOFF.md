# HANDOFF — restart note (2026-09-04)

Context for a fresh agent/director session. Durable sources of truth: AGENTS.md (rules + commands +
repo layout), GOAL.md (spec + roadmap), PROGRESS.md (status + log), DEPENDENCIES.md (host deps +
linker recipe), vendor/VENDOR.md (pinned third-party code). This file is restart glue and may be
deleted once superseded.

## Where the project stands
- Phase 1 — Skeleton editor: ALL 9 roadmap items implemented (`[x]` in GOAL.md). The DoD line is
  open: measured input→submit p99 ≈ 7–9ms @60Hz vsync vs the 5ms contract — acquire-wait dominates;
  pacing/latency tuning is the remaining Phase 1 work.
- Verified (exact): `zig build test --summary all` → 81/81 tests; `zig build` and ReleaseFast exit 0;
  `./zig-out/bin/nitro run --frames 600 --type "…"` → 600 frames rendered + presented on the RTX 5070
  (driver 610.57.4), exit 0, zero leak reports; `./zig-out/bin/nitro replay 42 1000` deterministic.
- Full stack green: platform/sdl → core harness/state → buffer rope → editor commands → text
  atlas/shape → ui batcher → gpu vulkan (2 pipelines, dynamic rendering, persistent-mapped rings,
  swapchain-rebuild + device-loss recreate paths, in-tree sync model doc).
- Toolchain: zig 0.16.0 (PATH, not an Arch package); glslangValidator 1.4.357 (shaders → committed
  .spv blobs; regen command in AGENTS.md).

## Residual verifications (host gaps — install, then rerun)
1. `sudo pacman -S --needed fcitx5-im` → enable an IME in the session → type CJK into nitro → watch
   SDL_EVENT_TEXT_EDITING composition + commit (risk #9). Plumbing is in; a live daemon is needed.
2. `sudo pacman -S --needed vulkan-validation-layers` → rerun any `nitro run` smoke — the debug build
   picks the layer up automatically and prints validation messages.
3. Eyeball run: `./zig-out/bin/nitro --type "hello from nitro"` — agent screenshot capture was
   inconclusive (operator desktop in active use); a human should confirm glyph rendering.
4. Fault-inject device loss (RenderDoc / driver reset) to exercise the recreate path (risk #5).
5. X11: real submit→photon via VK_GOOGLE_display_timing (currently estimate-labeled, risk #4).

## Next up
1. Frame-pacing/latency tuning toward the 5ms contract (acquire-wait dominates; see PROGRESS).
2. The residual verifications above (IME daemon, validation layers, device-loss injection, X11 timing).
3. Then Phase 2 — Fluidity (springs, layout-stable animation, staged/shadow buffers) per GOAL.md.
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
