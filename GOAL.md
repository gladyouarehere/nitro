# nitro — GOAL

**One sentence:** a Linux-first, GPU-owned, AI-native code editor that makes Cursor look like software
from 20 years ago — built bottom-up in Zig + SDL3 + raw Vulkan, with every layer owned by us.

## Vision

- An editor where **latency is the product**: every keystroke renders within the frame budget, every
  animation is spring-driven, every AI token streams into view as fluid motion.
- **AI-native, not AI-bolted-on**: AI edits stream into the buffer with typewriter inserts, collapsing
  deletions, and character-level diff morphing — never "red flash, reflow, jump". Speculative agent edits
  are O(1) staged branches of the buffer, accepted or rejected per hunk, visualized inline.
- **GPU-owned**: we render every pixel ourselves through raw Vulkan. No UI framework, no scene-graph
  middleware, no abstraction we don't control. The renderer is 3D-capable by design (agent/codebase 3D
  views are a future pipeline, not a rewrite).
- **Frontier text tech endgame**: analytic (Slug-style) glyph rendering — no atlas, perfect AA at any
  zoom, variable-font animation. MSDF as the intermediate step. Nobody's editor has this.

## Performance contract (non-negotiable)

1. **p99 input-to-photon < 5ms** on the reference machine, measured in-app, not benchmarked externally.
   A latency overlay is built from Phase 1 and always available.
2. **Zero allocations on the frame path.** Frame arena reset per frame; all GPU uploads via
   persistent-mapped rings. Allocation is a code-review red flag on the hot path.
3. **No blocking syscalls on the main thread.** IO (LSP, sidecar, disk) lives on worker threads, handed
   off via lock-free SPSC rings.
4. **No reflow during animation.** Layout-stable animation: deletions collapse to zero size while
   neighbors slide; insertions expand from zero width. Full relayout only on commit.
5. **Springs, not tweens** — critically damped springs drive every moving value (scroll, cursor, panels,
   glyph spans). No easing curves.
6. Numbers over vibes: any perf claim in `PROGRESS.md` needs a measured number.

## Core decisions (settled — do not relitigate; see AGENTS.md rule 1)

| # | Area | Decision | Why |
|---|------|----------|-----|
| 1 | Language | **Zig**, toolchain pinned in Phase 0 | comptime specialization, best-in-class cross-compilation (kept for future), C interop for tree-sitter/SDL, one toolchain for editor + sidecar |
| 2 | Window/input/IME | **SDL3**, forever | best-in-class input, IME/text-events, DPI; `SDL_Vulkan_CreateSurface` hands us the VkSurface |
| 3 | Rendering | **Raw Vulkan 1.3** (Linux) / **raw D3D12** (Windows) (REVISED 2026-09-12 — see PROGRESS.md) | presentation-timing control (`VK_GOOGLE_display_timing`) makes input-to-photon measurable; async compute queue enables Slug/GPU shaping; bindless (Vulkan: buffer device address; D3D12: one shader-visible descriptor heap + tables — this machine's runtime rejects root descriptors); HDR (`VK_EXT_hdr_metadata` / `SetHDRMetaData`); no middleman. One `Renderer` interface seam (`gpu/root.zig`, comptime backend switch) — the Windows port rode exactly this seam |
| 4 | 3D-readiness | Depth buffer = per-pass toggle; camera/projection math in core; pipelines pluggable | future 3D agent-workspace / codebase-graph views must be an added pipeline, not a rewrite |
| 5 | Text buffer | **Xi-style persistent sum-tree rope** | O(1) snapshots power undo, multi-cursor, and — critically — AI speculative edits as staged buffer branches |
| 6 | Fonts/shaping | stb_truetype outline extraction + shaped-run identity v1 → **Slug-style analytic** now; HarfBuzz shaping remains the next shaping upgrade; the temporary MSDF stage was skipped (REVISED 2026-09-06 — see PROGRESS.md) | landing the owned zoom-independent endgame directly removes raster cache/upload complexity; shaped runs still preserve the HarfBuzz/bidi upgrade seam |
| 7 | Syntax | tree-sitter, C interop | incremental parsing, industry standard |
| 8 | LSP | hand-rolled JSON-RPC over stdio | local, no TLS needed; every language support for free |
| 9 | AI plumbing | separate **Zig sidecar** binary, JSON-lines over stdio; owns HTTPS/SSE/provider APIs (OpenAI, Anthropic, OpenRouter, local llama.cpp) | crash-isolated, provider churn never touches core, hot-swappable behind protocol |
| 10 | Animation | critically damped spring solver (~60 lines) drives all motion; span-level animation state between buffer and quad batcher | the "fluid" secret; springs never feel late or dead |
| 11 | Diffing | patience diff (lines) + intraline Myers (chars), streaming re-diff of active tail only, stable anchoring so committed text never wiggles | Cursor-feel without DOM hacks |
| 12 | Threading | main thread (frame build + submit), IO pool, shaping workers; SPSC ring handoff; no locks on frame path | latency discipline |
| 13 | Memory | per-frame arena + persistent allocators; persistent-mapped GPU upload ring | zero-alloc frame path |
| 14 | Core split | **headless core** (`libnitro`: buffer, commands, keymap, layout, staging, springs — zero SDL/Vulkan deps) + thin platform shell that drives it | deterministic input-replay tests, rope fuzzing, frame-budget CI gates without GPU; retrofit = rewrite, so day-1 |
| 15 | Edit model | all buffer mutations flow through a **typed command/transaction layer** | undo, per-hunk AI staging, macros, and future collab all sit on transactions; direct-rope-call shortcuts are forbidden |
| 16 | Layout model | layout operates on **shaped runs** (glyph cluster arrays) from day 1; v1 shaper is identity + kerning off | retrofitting HarfBuzz/bidi onto char==glyph layout is a rewrite, not a refactor |
| 17 | Rope memory | refcounted tree nodes + snapshot retention policy (AI staged branches pinned explicitly); marks/anchors are part of the rope API from birth | persistent structures must reclaim dead versions; cursors/LSP ranges/staged regions must survive edits |
| 19 | Depth convention | **Reverse-Z with an infinite far plane**: near maps to 1, distance to 0, the attachment clears to 0 and the test is `GREATER`; `D32_SFLOAT` preferred, integer depth is a fallback that keeps the pass correct without the precision. Vulkan clip space (y-down) is produced by negating the projection's y, which is why outward faces reach the rasterizer CLOCKWISE | float depth spends its exponent bits near zero, so putting the far distance there is what makes one buffer precise across a whole scene; there is no far plane to tune, and the winding rule is pinned by a test that runs real geometry through the real projection rather than by a comment |
| 18 | GPU resource binding | **Bindless via buffer device address** (decision #3's "bindless", made concrete 2026-09-06): every shader-visible buffer travels as a 64-bit pointer in the push constant block; the pipeline layout declares zero descriptor sets. Sampled images, when the first one appears, get ONE `UPDATE_AFTER_BIND` partially-bound array in set 0 — the address table does not change | this renderer owns no textures at all, so a descriptor heap would be ceremony around three storage buffers; addresses cost nothing per frame, make buffer capacity a runtime property instead of a layout property, and let a future 3D or per-draw material table be a struct field rather than a new set layout |

## Architecture

```
src/
├── core/       # main loop, time, frame arena, SPSC rings, math (incl. camera for future 3D)
├── gpu/        # Vulkan backend: device/swapchain/pipelines/allocator; Renderer seam interface
├── buffer/     # persistent sum-tree rope, snapshots, marks/anchors
├── text/       # stb outline extraction, shaped runs and line layout
├── ui/         # quad batcher, springs, widgets (we own them), animation layer
│              # (shaders emit linear light; the attachment encodes — SDR sRGB or scRGB HDR)
├── editor/     # view model, input map, commands, staging layer for AI edits
├── lsp/        # JSON-RPC client
└── ai/         # sidecar protocol (comptime-shared structs), staged edit machinery
sidecar/        # AI daemon binary: HTTPS/SSE providers → JSON-lines over stdio
```

Frame loop: `reset arena → input → mutate state → build quads (batch) → upload ring → submit → present`,
with present-timing capture feeding the latency overlay.

## Risk register — what bites later, and the standing mitigations

Ranked by (probability × retrofit cost). Every item below has a mitigation that is already baked into a
core decision or roadmap item; this section exists so no agent "optimizes away" a mitigation.

1. **Layout retrofit trap** — a layout engine that assumes one char = one glyph cannot grow shaping,
   ligatures, bidi, or CJK fallback without a rewrite. Mitigation: decision #16 (shaped runs day 1).
2. **Rope memory bloat** — persistent trees accumulate dead versions; a leak here is invisible until a
   4-hour session eats a gigabyte. Mitigation: decision #17 (refcounts + retention policy); debug build
   reports live/dead node counts; a leak check runs in the replay tests.
3. **Animation blur/shimmer** — raster glyphs sampled at fractional positions. Mitigation: Phase 5
   removed the atlas entirely; exact analytic outline coverage follows fractional spring motion and
   arbitrary zoom without bitmap resampling (revised implementation 2026-09-06).
4. **Latency-measurement honesty on Wayland** — `VK_GOOGLE_display_timing` is not reliably supported by
   the Wayland WSI. Mitigation: overlay reports input→submit measured exactly + submit→photon estimated
   from vblank math; never present an estimated number as if it were measured. On X11 sessions, use the
   real extension when present.
5. **Vulkan sharp edges** — device loss/driver resets must be handled by a clean recreate-everything
   path from week 1; the sync model (2 frames in flight, per-frame fences, one upload ring) is documented
   in `src/gpu/` and followed; minimum driver test matrix = RADV (AMD) + NVIDIA proprietary. Resize =
   swapchain rebuild, allowed to stutter once.
6. **Async staleness** — LSP/AI results arrive late, out of order, or never. Mitigation: generation
   counters on buffer versions, requests, and streams; stale results are dropped by comparison, never
   by assumption.
7. **Editor-wide invariants erode without transactions** — undo, staging, macros all need command
   semantics. Mitigation: decision #15; a buffer mutation outside the command layer is a review-blocking
   bug.
8. **Data loss from AI agent runs** — an agent editing files + a crash = lost user work. Mitigation:
   crash-safe persistence (write-ahead from rope snapshots, debounced) is a Phase 4 *prerequisite*, gated
   before the sidecar is allowed to commit anything.
9. **IME rot** — dead keys, fcitx5/iBus composition, candidate-window positioning tested in Phase 1,
   not deferred; this is where hand-rolled editors quietly rot for CJK users.
10. **Toolchain churn** — Zig std surface kept minimal (containers, sort, atomics only; no std.http in
    the editor), toolchain pinned in Phase 0, all C deps pinned by hash (SDL3, tree-sitter, stb).
11. **Perf regression creep** — a synthetic scene (large buffer + overlay + AI stream animation) runs in
    the test suite with a frame-time budget; a regression blocks the goal from being marked done.
12. **Scope gravity** — the non-goals list is a design decision, not a TODO list; do not drift into a
    widget framework, plugin marketplace, or port polish before v0.1's DoD is met.

## Roadmap

Work top-down within phases; mark `[x]` + date when verified. DoD = definition of done.

### Phase 0 — Foundation
- [x] Repo scaffold: `build.zig`, pinned Zig version recorded here, dir tree above created — Zig 0.16.0 (2026-09-04)
- [x] CI/verification path: build + `zig build test` green locally; document commands in AGENTS.md (2026-09-04)
- [x] Dependency plan: SDL3 and Vulkan headers vendored/resolved, loader strategy documented (2026-09-04)

### Phase 1 — Skeleton editor (the fun baseline)
- [x] Headless core harness: input queue → editor core → display list, runnable without SDL/GPU;
      deterministic replay + first rope fuzz test (oracle: naive gap buffer) (2026-09-04)
- [x] Command/transaction layer for edits (decision #15) + generation counters (risk #6) (2026-09-04)
- [x] SDL3 window, input, text-events/IME hook (fcitx5 composition verified — risk #9) (2026-09-04;
      live fcitx5 composition check deferred — no IME daemon on this host, plumbing + event classes
      verified, see PROGRESS)
- [x] Vulkan 2D backend: instance/device/swapchain/queues, hand-rolled allocator, 2 pipelines
      (textured quads, solid quads), mailbox/FIFO present, validation in debug, RenderDoc-friendly,
      device-loss recreate path (risk #5), sync model documented in-tree (2026-09-04; validation
      layers present on host — debug path enables them; device-loss recreate path fault-injected
      and verified via NITRO_FAULT_DEVICE_LOST, 2026-09-05 — see PROGRESS)
- [x] Glyph atlas baker (stb_truetype), GPU texture upload; glyph cache keyed (font, size,
      subpixel-bucket) — decision #16 shaped-run layout wired into the batcher (2026-09-04)
- [x] Quad batcher: one arena-built vertex buffer per frame, scissor-per-pane (2026-09-04)
- [x] Persistent sum-tree rope with unit tests (insert/delete/snapshot O(1)) + marks/anchors API
      (decision #17) (2026-09-04)
- [x] Editable view: typing, cursor, blink, scrolling (immediate, no springs yet) (2026-09-04)
- [x] Latency overlay + frame budget instrumentation (input-processing→queue-submit measured;
      submit→photon estimated on Wayland, real timing on X11 — risk #4) (2026-09-04; X11
      display_timing still TODO — estimate labeled as estimate everywhere for now)
- DoD met (2026-09-04): sustained input exceeded 120Hz; ReleaseFast input-processing→submit p99
      measured 1.29–4.54ms over a full 120-sample window; zero-allocation frame architecture retained;
      82/82 tests and deterministic headless replay green

### Phase 2 — Fluidity
- [x] Spring engine; all scrolling/cursor/panel motion spring-driven (2026-09-04; no panel state
      exists yet — the shared scalar spring is the required primitive when panels land)
- [x] Layout-stable animation layer (span shrink/expand) (2026-09-04; shaped-run advances/bearings
      scale under a fixed 128-span critically damped spring animator)
- [x] Staged/shadow buffer layer mechanics (visible-chars = f(time) typewriter, staged→commit morph)
      (2026-09-04; O(1) branch/debug shadow plus arena-owned frame preview, generation-stale checks,
      and one-transaction commit/undo)
- DoD met (2026-09-04): deterministic headless insert proved frames=51, revealed=41B,
      prefix_step_max=0.0000px, nonmonotonic=0, vshift=0, static_match=true, arena_growth=0; collapse
      proved frames=12, collapsed=18cp, prefix_step_max=0.0000px, slide=169.6392px versus
      range_advance=169.6393px, nonmonotonic=0, vshift=0, shortened_match=true. A live ReleaseFast
      154-byte multiline stream committed over 40000 frames at frame p99 0.34ms.

### Phase 3 — Intelligence plumbing
- [x] tree-sitter incremental highlighting on rope (2026-09-05)
- [x] LSP client (stdio JSON-RPC): diagnostics, hover, completion basics (2026-09-05)
- DoD: editing a Zig/C file shows live highlights + diagnostics with no frame stalls
- DoD met (2026-09-05): live clangd diagnostics + tree-sitter highlights on a typed C file — frame p99 1.40ms, input-process→submit p99 1.29ms (ReleaseFast, full 120-sample window).

### Phase 4 — AI-native editing
- [x] Crash-safe persistence (write-ahead from rope snapshots, debounced) — **prerequisite gate**,
      nothing is committed to disk by the sidecar before this lands (risk #8) (2026-09-05)
- [x] Sidecar binary: provider streaming (SSE) → JSON-lines stdio protocol; versioned schema shared
      via comptime-imported module; cancellation semantics (editor cancel → sidecar aborts request);
      API keys via env/config, never in repo (2026-09-05)
- [x] Ghost-text completions (multi-line, spring fade-in) (2026-09-05)
- [x] Streaming AI edits: token typewriter, deletion collapse, char-diff morph, stable anchoring;
      adversarial-stream tests (model revising earlier text mid-stream → re-anchor tail only) (2026-09-06)
- [x] Per-hunk accept/reject UI drawn inline (2026-09-06)
- DoD: an AI edit streams into a file with the animations this project exists for, at full frame rate;
      kill -9 on sidecar or editor mid-stream loses no user work
- DoD met (2026-09-06): ReleaseFast file-backed streamed edit through inline review and mixed
      commit — frames p50=0.07ms p99=1.44ms, input-process→submit p99=0.04ms over the 2 injected
      review decisions (typing deliberately invalidates a proposal, so review keys are the real
      input path), edit animation+review rendered on 699 of 1600 frames, committed file
      byte-exact. kill -9 on the editor mid-stream, parked in review with all hunks undecided,
      and after a partial decision: source byte-identical, no WAL — staged bytes are never
      journaled; kill -9 immediately after the mixed commit (busy-wait on the WAL's appearance,
      source still original): reopen recovered the exact committed bytes via WAL and removed it.
      kill -9 on a sidecar child mid-request (fake sidecar speaking the real protocol v1; the
      live Ctrl+E provider leg is keyboard-blocked on this host): editor cancelled the in-flight
      request, survived to a clean exit with the file unchanged. 311/311 tests.
      (Revised 2026-09-06: persistence is explicit-save — Ctrl+S / --save-frame
      run WAL→durable→checkpoint→WAL-removed, and nothing touches disk between
      saves; a kill -9 after an accepted AI edit but before an explicit save now
      loses that commit (file intact, in-memory work gone — like any
      conventional editor), while scripted `run` sessions keep batch-driver
      flush-on-exit. See PROGRESS.md 2026-09-06.)

### Phase 5.5 — Editor essentials (not originally on the roadmap; requested 2026-09-06)
- [x] Text rendering fixed: `font_px` is the em, monospace default face (2026-09-06 — see PROGRESS.md)
- [x] Vertical cursor movement (arrow keys, byte-column preserving) (2026-09-06)
- [x] Status bar: file, modified marker, cursor position, line count, font size, mode (2026-09-06)
- [x] Runtime font scaling, Ctrl+= / Ctrl+- / Ctrl+0 (2026-09-06)
- [x] Fuzzy file picker on Ctrl+P, over a cached recursive scan (2026-09-06)
- [x] Command palette on M-x over a named-command table (2026-09-06)
- [x] Vim-style modal editing: normal/insert/visual/command-line, motions, operators, registers, `:w`/`:q` (2026-09-06)
- [x] Selection model (`EditorState.selection_anchor`) + visual/visual-line mode with a rendered highlight (2026-09-06)
- [x] Language server follows an opened file (`didClose` → re-point → `didOpen`) instead of being torn down (2026-09-06)
- [x] Measured coverage sharpening for analytic text (`--text-sharpen`, default from a FreeType comparison) (2026-09-06)
- [x] Framebuffer capture (`--capture`) and scripted input (`--script`) so UI work is verifiable on-device (2026-09-06)

### Phase 5 — Frontier
- [x] MSDF atlas → Slug-style analytic glyph rendering (zoom-perfect text, compute queue overlap) (2026-09-06; final analytic path landed directly, temporary MSDF stage skipped — see revision above and PROGRESS.md)
- [x] HDR output on Wayland (`VK_EXT_hdr_metadata`) (2026-09-06; scRGB `EXTENDED_SRGB_LINEAR` swapchain + mastering metadata, negotiated and measured on-device — display-side HDR unconfirmed, the reference monitors stayed in SDR mode. HDR10/PQ deliberately not a direct output path — see PROGRESS.md)
- [x] Bindless descriptor path (2026-09-06; buffer-device-address resource table — zero descriptor sets, pools or set layouts; shaders dereference 64-bit pointers pushed with the screen transform — see PROGRESS.md)
- [x] 3D capability: depth-tested pipeline + camera; demo 3D codebase-graph view (proof of headroom) (2026-09-06; reverse-Z depth pass as a per-pass toggle, camera math in `core/math.zig`, `nitro graph` renders the scanned source tree with 2D labels composed over it — see PROGRESS.md)
- [x] Multi-cursor on rope snapshots (2026-09-07; right-gravity rope anchors, one transaction across all cursors, Ctrl+Alt+Up/Down add adjacent-line cursors, Ctrl+Alt+Backspace removes the newest secondary cursor)
- [ ] Agent workspace view: "what the AI is looking at" live visualization, diff timeline scrubbing

### Phase 6 — Editor depth (gaps found by using it; none are blocked)

Each of these is something the editor visibly lacks or does at v1 quality, with
the reason it was left. Ordered roughly by how often a user would hit it.

- [x] Search and replace: `/`, `?`, `n`, `N`, `*` and `#` search in modal mode; `:s`
      substitution and a non-modal find bar (2026-09-09)
- [x] Non-modal selection: Shift+arrows, mouse click/drag, replace/delete through one undoable
      transaction, and spring-driven fractional wheel scrolling (2026-09-07)
- [x] Goal column across vertical movement — vertical moves retain the intended byte column
      across short lines and restore it when a later line permits it (2026-09-09)
- [ ] Visual block mode (`Ctrl+V`) — needs a rectangular selection, a different shape from the
      single byte range everything (including multi-cursor) is built on
- [x] Multiple open buffers: every opened file keeps its own text, undo history, cursor, journal
      and modified flag in `editor/buffers.zig`; `Ctrl+Shift+B`, `:buffers`/`:ls` and `:bn`/`:bp`
      switch between them and unsaved work survives the switch (2026-09-08)
- [x] Spawn a language server when a file is opened into a session that started without one; a
      running server is re-pointed when the new file uses the same server command and replaced when
      it does not (2026-09-08)
- [x] Re-take a session lock without restarting — read-only buffers retry the kernel-validated
      flock during file checks and buffer switch-in, adopt changed/recovered bytes safely, and
      become editable when the prior owner exits (2026-09-09)
- [x] Follow external writes: anything that rewrites an open file — another nitro, an agent, a
      formatter, `git checkout` — is adopted within ~250ms as one undoable transaction, with no
      prompt, in the foreground buffer and on switch-in for background ones (2026-09-08)
- [x] Stop rendering when nothing changes — an idle editor drew 2720 fps on a 120Hz display and
      kept a core and the GPU busy doing it; it now draws only when the frame would differ, and
      blocks for input in between (2026-09-08)
- [x] Pace frames to the display — MAILBOX never throttles, so anything animating rendered ~2200 fps
      while typing; drawn frames are now spaced one refresh period apart, waking early only for real
      input, and p99 input→submit improved rather than regressed (2026-09-08)
- [x] Skip the layout and batch build too when idle — a pre-layout state fingerprint skips
      both stages when the displayed state is unchanged (2026-09-09)
- [x] Background file scan for the picker — Ctrl+P opens immediately while a bounded worker
      scan streams deterministic chunks into the cached result list (2026-09-09)
- [x] Incremental `textDocument/didChange` — negotiated incremental sync uses strict UTF-16
      range mapping and falls back to full text when a change cannot be mapped (2026-09-09)
- [x] Answer the server→client LSP requests that matter — `workspace/configuration` and
      `window/workDoneProgress/create`; anything else still gets MethodNotFound (2026-09-08)
- [ ] Selection survives undo — it is cleared by every transaction today, which is what lets it be
      a plain offset; a surviving selection needs the rope anchors decision #17 already provides
- [x] `Ctrl+R` as redo in normal mode (2026-09-08)
- [ ] Grid-fitting or hinting for small text — deliberately absent (exact outlines at fractional
      positions is the point), with `--text-sharpen` as the measured lever. Revisit only if the
      sharpening dial stops being enough

### Verification debt (things claimed but not proven on this host)

- [ ] RADV (AMD) half of the risk-#5 driver matrix: device loss, bindless addresses, the depth
      pass and HDR negotiation have only ever run on NVIDIA proprietary
- [ ] Display-side HDR: the swapchain, colour space and mastering metadata are proven, but both
      reference monitors have stayed in SDR mode, so nothing has been seen in HDR
- [ ] `VK_GOOGLE_display_timing` on X11 — submit→photon is an estimate on Wayland and is labelled
      as one everywhere
- [ ] Live IME daemon (fcitx5) composition — plumbing and event classes are verified, a running
      daemon is not
- [ ] Ctrl+E streamed AI edit against a real model backend — proven end to end against a local
      fake-SSE provider only
- [ ] Golden-frame visual regression in the test suite — `--capture` now makes this possible and
      nothing uses it yet; every visual claim is checked by hand at the time it is made

### Verification debt — Windows/D3D12 port (2026-09-12)

The D3D12 backend renders and verifies end to end on ONE machine (Windows 11
26200, RTX 5070 driver 32.0.16.1664, plus WARP). Full detail per item:
`src/gpu/shaders/D3D12-NOTES.md` §7. The headline items:

- [x] Input→submit p99 rechecked with a full window: ReleaseFast 1800-frame
      typing on RTX 5070 measured frame p99 1.18ms and input-process→submit
      p99 1.43ms over n=120. The earlier 5.84–6.01ms n=19 result was the
      cold-start maximum, not a steady-state submit regression; see D3D12-NOTES §7.
- [ ] Present timing is wired through `GetLastPresentCount` plus
      `IDXGISwapChainMedia::GetFrameStatisticsMedia`/base
      `GetFrameStatistics`, but this FLIP_DISCARD runtime supplies DISJOINT or
      zeroed statistics in most probes. One sample was accepted; stable
      display-side proof or a PresentMon/ETW path remains.
- [ ] Debug layer unavailable on this host ("Graphics Tools" absent) — every
      runtime claim so far is validation-layer-less
- [ ] Root descriptors rejected by this runtime (E_NOINTERFACE, probed) —
      descriptor tables are the shipped binding; behavior on other
      machines/drivers unknown in both directions
- [ ] Frame pacing / idle-skip is shared code but not interactively benchmarked
      on D3D12. `NITRO_D3D12_VSYNC=1` measured 300 frames at p50 4.16ms /
      p99 4.51ms; default tearing uses the waitable object and SyncInterval 0.
      DXGI has no MAILBOX analogue; tearing-off degrades to vsync.
- [x] Resize path exercised with `run --frames 400 --script
      "wait:30|resize:900x600|wait:120" --capture resize_capture.png`;
      swapchain rebuilt and the capture was 900x600 (frame p99 1.85ms,
      max 9.49ms). Per-monitor DPI remains unverified.
- [ ] IME (TSF) composition, candidate positioning, dead keys — untested
- [ ] Auth-store privacy is `.default_file` on Windows (no owner-only ACL) —
      the mode-0600 guarantee is POSIX-only
- [ ] Grammar packs (dlopen .dll), `tools/lsp/install.sh` (bash), LSP servers
      — none driven on Windows; C highlighting (compiled-in tree-sitter)
      works
- [ ] AI/persistence is only partially driven on D3D12: reviewed `--edit`
      committed a hunk and file `--save-frame` persisted bytes, while live
      sidecar/provider, external-write follow, and WAL recovery remain.
- [ ] 33 tests SKIP on Windows (POSIX mode bits, `/bin/cat`, symlink refusal)
      with no Windows-equivalent replacements; only one Windows host exists
- [ ] Display-side HDR (shared with the Vulkan debt above): negotiation and
      metadata run; nothing has been SEEN in HDR; `--hdr auto` on an SDR
      desktop tone-maps scRGB via DWM, visually unverified

## Non-goals (until further notice)

- macOS port (the Windows port shipped 2026-09-12 behind the `gpu/root.zig` seam with a raw D3D12
  backend — REVISION, see PROGRESS.md; the seam is the same one the SDL3_gpu fallback slot was held for)
- Web/Electron anything
- A general-purpose widget framework — we own exactly the widgets the editor needs
- Plugin marketplace — a local Lua extension API ships (see `EXTENDING.md`, REVISED 2026-09-08 —
  see PROGRESS.md), but discovery, distribution, sandboxed third-party code and versioning do not
- Huge-file (GB-scale) lazy loading — sum-tree handles it structurally; mmap/streamed loading is later
- Accessibility (AT-SPI/screen readers) — tracked as future work, deliberately not silently ignored
- Multi-window, remote/SSH editing — after v0.1

## Editor v0.1 — definition of done

Phase 1–4 all checked. A user types, gets syntax highlighting, LSP diagnostics, ghost completions, and
accepts a streamed AI edit with fluid animations — while the latency overlay stays under 5ms p99.
