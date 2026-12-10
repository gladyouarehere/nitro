# nitro — GOAL

**One sentence:** a Linux-first, GPU-owned, AI-native code editor that makes Cursor look like software
from 20 years ago — built bottom-up in Zig + SDL3 + raw platform GPU APIs, with every layer owned by us.

## Delivery rule

Completed project changes must be committed and pushed to the configured upstream branch, not
left only in a local commit. See `AGENTS.md` rule 10 for the session workflow and failure reporting.

## Vision

- An editor where **latency is the product**: every keystroke renders within the frame budget, every
  animation is spring-driven, every AI token streams into view as fluid motion.
- **AI-native, not AI-bolted-on**: AI edits stream into the buffer with typewriter inserts, collapsing
  deletions, and character-level diff morphing — never "red flash, reflow, jump". Speculative agent edits
  are O(1) staged branches of the buffer, accepted or rejected per hunk, visualized inline.
- **GPU-owned**: we render every pixel ourselves through raw Vulkan on Linux and raw D3D12 on Windows. No UI framework, no scene-graph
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
| 2 | Window/input/IME | **SDL3**, forever | best-in-class input, IME/text-events, and DPI; it owns the native window while the selected renderer creates its platform surface |
| 3 | Rendering | **Raw Vulkan 1.3 on Linux; raw D3D12 on Windows**, selected at comptime behind one renderer seam (REVISED 2026-09-12 — see PROGRESS.md) | both backends own presentation, async compute, analytic text, bindless resources, HDR negotiation, capture, resize, and device-loss recovery without a middleware renderer; Linux uses Vulkan timing/extensions and Windows uses flip-model DXGI/D3D12 |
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
| 18 | GPU resource binding | **Backend-native bindless resources** (REVISED 2026-09-12 — see PROGRESS.md): Vulkan passes every shader-visible buffer by device address in a push block and declares zero descriptor sets; D3D12 places SRV/UAV views in one shader-visible descriptor heap and binds one-entry tables at the same logical registers. Sampled images, when added, extend the same backend-owned tables | Vulkan device addresses are the lowest-ceremony form for its three storage buffers; D3D12 root descriptors were rejected on the reference runtime, while one persistent descriptor heap preserves fixed-capacity, allocation-free frame submission without leaking API types through the renderer seam |
| 20 | Programs | **One reusable program layer** (`src/framework/`): `platform.Window` emits generic events, and `App` composes window + renderer + batcher + font + pacing for any graphical program. Editor-specific input mapping lives in `editor/keymap.zig` and `editor/input.zig`; the editor, the 3D graph view, and `nitro demo` consume the same modules | the GPU/UI stack is the project's moat; a second program (reverse-engineering view, simulation, game, viewer) must not fork a 17k-line editor loop or an editor-only window/input layer |

## Architecture

```
src/
├── core/       # main loop, time, frame arena, SPSC rings, math (incl. camera for future 3D)
├── gpu/        # Renderer seam + raw Vulkan (Linux) and D3D12 (Windows) backends
├── buffer/     # persistent sum-tree rope, snapshots, marks/anchors
├── text/       # stb outline extraction, shaped runs and line layout
├── ui/         # quad batcher, springs, widgets (we own them), animation layer
│              # (shaders emit linear light; the attachment encodes — SDR sRGB or scRGB HDR)
├── platform/   # generic SDL3 window: generic events, IME, clipboard, pointer capture
├── framework/  # reusable program layer: App composition, pacing, demo, public root
├── editor/     # view model, editor keymap/input adapter, commands, staging for AI edits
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
5. **GPU API sharp edges** — device loss/driver resets must be handled by a clean recreate-everything
   path from week 1; the sync model (2 frames in flight, per-frame fences, persistent upload resources)
   is documented in `src/gpu/` and followed. Linux's minimum matrix is RADV (AMD) + NVIDIA proprietary;
   Windows must cover hardware D3D12 + WARP. Resize = swapchain rebuild, allowed to stutter once.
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
- [x] Repo scaffold: `build.zig`, pinned Zig version recorded here, dir tree above created — Zig 0.17.0 (2026-10-22; upgraded from 0.16.0 — see PROGRESS.md)
- [x] CI/verification path: build + `zig build test` green locally; document commands in AGENTS.md (2026-09-04)
- [x] Dependency plan: SDL3 and Vulkan headers vendored/resolved, loader strategy documented (2026-09-04)

### Phase 1 — Skeleton editor (the fun baseline)
- [x] Headless core harness: input queue → editor core → display list, runnable without SDL/GPU;
      deterministic replay + first rope fuzz test (oracle: naive gap buffer) (2026-09-04)
- [x] Command/transaction layer for edits (decision #15) + generation counters (risk #6) (2026-09-04)
- [x] SDL3 window, input, text-events/IME hook on Wayland and X11 (fcitx5 composition verified —
      risk #9) (2026-09-04; X11 window/input/clipboard + Vulkan surface added and forced through
      XWayland 2026-09-11; live fcitx5 composition check deferred — no IME daemon on this host,
      plumbing + event classes verified, see PROGRESS)
- [x] Installed Linux terminal launcher detaches bare/path launches, survives terminal
      closure, and preserves foreground tools plus an explicit attached mode (2026-10-22)
- [x] Prefer native Wayland with X11 fallback on Linux, preserving backend overrides
      and full-resolution HiDPI rendering on Sway without `fifo-v1` (2026-10-06)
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
      submit→photon estimated on Wayland and X11 until X11 display timing lands — risk #4)
      (2026-09-04; estimate labeled as estimate everywhere)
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
- [x] LSP client (stdio JSON-RPC): diagnostics, hover, automatic fuzzy-ranked
      completion with context-preserving LSP order, goto-definition, and
      multi-result references (2026-09-05; editor completion/references UX 2026-09-12)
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
- [x] Runtime font scaling, Ctrl+= / Ctrl+- / Ctrl+0 scoped to the active pane, with Shift applying
      the same scale to every pane and shared chrome in the active workspace (2026-09-10)
- [x] Fuzzy file picker on M-q, over a cached recursive scan (2026-09-06; key revised 2026-09-10 — see PROGRESS.md)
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
- [x] Agent workspace view: "what the AI is looking at" live visualization, diff timeline scrubbing (2026-09-09)

### Phase 6 — Editor depth (gaps found by using it; none are blocked)

Each of these is something the editor visibly lacks or does at v1 quality, with
the reason it was left. Ordered roughly by how often a user would hit it.

- [x] Search and replace: `/`, `?`, `n`, `N`, `*` and `#` search in modal mode; `:s`
      substitution and a non-modal find bar (2026-09-09)
- [x] Non-modal selection: Shift+arrows, mouse click/drag, replace/delete through one undoable
      transaction, and spring-driven fractional wheel scrolling (2026-09-07)
- [x] Goal column across vertical movement — vertical moves retain the intended byte column
      across short lines and restore it when a later line permits it (2026-09-09)
- [x] Visual block mode (`Ctrl+Alt+V`) — rectangular line/byte-column selection with
      newline-excluding multi-range d/c/y/x operations and block highlighting (2026-09-09;
      shortcut revised 2026-10-26 to reserve Ctrl+V for clipboard paste)
- [x] Shared system clipboard: Ctrl+C/Ctrl+Shift+C, Ctrl+V/Ctrl+Shift+V and Vim
      yanks/deletes/changes plus p/P, with literal one-undo paste and retained
      local linewise-register semantics (2026-10-26).
- [x] Multiple open buffers: every opened file keeps its own text, undo history, cursor, journal
      and modified flag in `editor/buffers.zig`; `M-w` opens the same fuzzy picker,
      `M-o` walks backward in visited-buffer history, `forward in buffer history` (M-x)
      walks forward, and `Ctrl+Shift+B`, `:buffers`/`:ls` and
      `:bn`/`:bp` switch between them and unsaved work survives the switch (2026-09-10;
      key revision — see PROGRESS.md)
- [x] Stable buffer tab positions across file switches; Tab inserts spaces to the next four-column
      stop when no ghost is visible, and Python Enter/normal-mode `o` preserve leading whitespace
      plus one block level after `:` (2026-09-10)
- [x] Consistent C/C++ indentation across Enter, Vim `o`/`O`, and formatting:
      exact prefix preservation, brace-aware tab insertion, one-step undo,
      literal/comment handling, and shared configured tab width (2026-10-30).
- [x] Source line numbers enabled by default, retaining the remembered gutter toggle (2026-10-30).
- [x] Spawn a language server when a file is opened into a session that started without one; a
      running server is re-pointed when the new file uses the same server command and replaced when
      it does not (2026-09-08)
- [x] Multiple writable sessions per file: each instance edits in memory,
      save-time locking serializes atomic checkpoints, and save conflicts remain
      non-modal without discarding local text (2026-09-10)
- [x] Follow external writes: anything that rewrites an open file — another nitro, an agent, a
      formatter, `git checkout` — is adopted within ~250ms as one undoable transaction, with no
      prompt, in the foreground buffer and on switch-in for background ones (2026-09-08)
- [x] Stop rendering when nothing changes — an idle editor drew 2720 fps on a 120Hz display and
      kept a core and the GPU busy doing it; it now draws only when the frame would differ, and
      blocks for input in between (2026-09-08)
- [x] Pace frames to the display — MAILBOX never throttles, so anything animating rendered ~2200 fps
      while typing; drawn frames are now spaced one refresh period apart, waking early only for real
      input, and p99 input→submit improved rather than regressed (2026-09-08)
- [x] Keep scrolling clock-correct under power saver: early input wakes share the next refresh
      deadline; ongoing wheel motion uses elapsed time rather than a one-refresh cap (2026-10-26).
- [x] Skip the layout and batch build too when idle — a pre-layout state fingerprint skips
      both stages when the displayed state is unchanged (2026-09-09)
- [x] Background file scan for the picker — M-q opens immediately while a bounded worker
      scan streams deterministic chunks into the cached result list (2026-09-09)
- [x] Incremental `textDocument/didChange` — negotiated incremental sync uses strict UTF-16
      range mapping and falls back to full text when a change cannot be mapped (2026-09-09)
- [x] Answer the server→client LSP requests that matter — `workspace/configuration` and
      `window/workDoneProgress/create`; anything else still gets MethodNotFound (2026-09-08)
- [x] Selection survives undo — the selection origin is backed by a persistent rope anchor; edits
      still dismiss their live selection, undo restores a consumed selection and preserves a live
      selection while both endpoints follow the undone bytes (2026-09-10)
- [x] `Ctrl+R` as redo in normal mode (2026-09-08)
- [ ] Grid-fitting or hinting for small text — deliberately absent (exact outlines at fractional
      positions is the point), with `--text-sharpen` as the measured lever. Revisit only if the
      sharpening dial stops being enough

### Phase 6.1 — Workspace surfaces and language depth

- [x] Persistent split-pane layout: vertical/horizontal splits, directional focus
      (`M-hjkl`), directional swaps (`M-HJKL`), fullscreen (`M-f`), close/reopen,
      and bounded undo/redo of layout state (2026-09-09; focused editor/terminal
      fullscreen presentation and exact surface restoration verified 2026-10-26)
- [x] VS Code-style file tree model and sidebar toggle (`M-e`), with bounded
      worker-fed scans, deterministic sorting, click expansion, selection, file
      open integration, parent/forward directory history, and icon-only creation
      controls (2026-09-10)
- [x] Modern file sidebar: project heading, rounded controls and selection,
      folder/file icons, active-file and modified indicators, padded rows,
      UTF-8-safe name truncation, proportional icons, lazy atomic directory navigation,
      reliable idle redraw on folding, and verified zoom/resize behavior (2026-09-11)
- [x] Compact empty-folder sidebar indicator: muted outline and centered `Empty`
      caption fit the clipped list region; loading remains distinct (2026-10-06)
- [x] Explorer right-click menu: open folders in the desktop file manager or
      terminal, and copy workspace-relative or absolute paths for files/folders
      (2026-10-25).
- [x] Bottom terminal surface (`M-m`) with real Linux PTY sessions and a
      Windows ConPTY transport, bounded
      sanitized scrollback, terminal tabs (`Ctrl-T`; clickable tab strip),
      immediate redraw on PTY output, detected-shell startup, visible terminal
      focus/caret handoff, shell line-editing chords, global editor shortcuts, and
      lifecycle teardown outside the frame path (2026-09-10; key routing revised —
      see PROGRESS.md; Windows transport added 2026-09-13;
      compact clickable `Terminal  M-m` tab attached above the divider, retained
      above the status bar while hidden, without a reserved output row (2026-10-30))
- [x] Contextual AI surfaces: current-line inline requests (`Ctrl-K`), right chat
      pane (`Ctrl-L`), bounded generation-tagged project context, streamed chunks,
      stale-request rejection, and transaction-only inline application (2026-09-09)
- [x] Python environment discovery for uv, `.venv`, `venv`, and global interpreters;
      pyright/pylsp selection, stdio startup, automatic fuzzy completion with
      Tab acceptance and Ctrl-P/Ctrl-N navigation, F12 goto-definition, and
      Shift-F12 multi-reference navigation
      navigation with UTF-16 range conversion; missing Pyright is provisioned in
      the background when the first Python file opens (2026-09-10)
- [x] SSH and Docker workspace targets with safe argv construction, path mapping,
      bounded worker request/response queues, and explicit remote file operations
      (2026-09-09)
- [x] Chez Scheme live environment: vendored tree-sitter grammar/highlights,
      crash-isolated stateful evaluator, form/buffer evaluation, macroexpand,
      symbol describe, raw REPL terminal tab, and generation-anchored inline
      results (2026-09-09)
- [x] Clojure/Babashka live environment: vendored tree-sitter grammar/highlights,
      crash-isolated stateful `bb`/Clojure evaluator, form/buffer evaluation,
      macroexpand, symbol describe, captured stdout, raw REPL terminal tab, and
      generation-anchored inline results for `.clj`, `.cljs`, `.cljc`, and `.bb`
      files (2026-09-09)
- [x] Format on explicit save for C/C++ (`clang-format`), Python (`ruff` with
      `black` fallback), and Rust (`rustfmt`), preserving one undoable buffer
      transaction and saving original bytes when no formatter is available or
      formatting fails; Python formatters are provisioned on first Python open
      (2026-09-10)
- [x] One-command Arch/CachyOS and Fedora provisioning installs every server, formatter,
      dynamic grammar, and evaluator runtime used by the shipped language table;
      managed npm, Babashka, and Chez tools are resolved without PATH edits
      (2026-09-10; Fedora with existing Zig added 2026-10-05)
- [x] Automatic Linux Go toolbox setup: shared install-time/first-open provisioning
      of Go/gofmt and documentation, formatting, debugging, testing, analysis and
      generation tools; start gopls promptly while the remaining tools install (2026-10-21).
- [x] Workspace chrome reserves document space: the `M-e` tree owns a
      horizontal sidebar with SSH/Docker connect tiles, icon-led rows, a
      count footer, icon-only create controls, expandable directories, and
      back/forward navigation; picker/palette overlays do not
      reflow text; the minimal bottom bar contains spaced workspaces, centered
      basename when space permits, and right-aligned time; buffer tabs expose
      padded boundaries and truncation; shared tabs, status, and overlays retain
      fixed chrome metrics during pane-local zoom and follow workspace-wide zoom
      (2026-09-10; key/scale revision — see PROGRESS.md)
- [x] Nine editor workspaces (`M-1..9`, command-palette selector) with first-visit
      pane-tree cloning and independently owned split geometry, focus, fullscreen
      state, layout history, file-tree presentation, terminal selection, and
      terminal visibility/focus plus pane-local font scales (2026-09-10)
- [x] Restore normally closed directory sessions: workspace split layouts,
      pane/font/chrome sizes, sidebar width, surface visibility/focus, ordered
      file buffers and cursors, keyed by the canonical startup directory in
      Linux/Windows/macOS-native configuration storage; explicit filenames
      take precedence and document contents remain explicit-save (2026-10-06;
      Linux runtime verified, Windows cross-built, macOS storage cross-built)
- [x] Deterministic Python editing depth: vendored tree-sitter-python grammar and
      predicate-free highlights, managed Pyright installation/startup, and
      discoverable M-x commands for LSP status, restart, and goto-definition
      (2026-09-10)
- [x] Project ctags definitions as an LSP-independent navigation mode: worker
      generation/reload, F12 lookup, mutually exclusive LSP mode, and visible
      bottom-bar mode indicator (2026-09-27)
- [x] Unified named-command/keymap surface: every M-x built-in is bindable by
      its displayed name; general, registered-language, and Vim-state scopes
      compose with specificity precedence and intentional bare-key overrides
      (2026-09-14)
- [x] Replaceable file-tree previews: single click shows one transient buffer;
      double click or the first edit pins it, while another single click
      replaces it without growing the open-buffer list (2026-09-14)
- [x] Newly created files open as pinned buffers immediately through the sidebar,
      command palette, and missing-query file picker; untouched files survive
      Scratch and file switches with their own cursor and undo state (2026-10-07)
- [x] Completion keyboard ownership and lifecycle: Ctrl-P/N select without moving
      the caret; Tab accepts one undoable whole-identifier replacement while
      respecting explicit server ranges; Enter inserts newline; Escape exits insert
      mode; navigation/focus/mode changes reject late responses, with fresh typing
      and manual requests still supported (2026-10-07)
- [x] Forgiving completion: normal matches before bounded identifier typo/suffix
      corrections; worker-cached selected-interpreter/project root modules recover
      `pytorch` → `torch` despite server filtering, with whole-identifier acceptance,
      one-step undo, and safe delayed discovery/dismissal (2026-10-07)
- [x] Pointer capture recovery: independent timed clicks place the caret,
      deliberate drags select, and release/focus loss/overlay routing cannot
      retain an old document gesture (2026-10-07; native virtual-pointer input,
      not physical-touchpad verification)
- [x] Notification copy feedback: successful full-message copy turns the glyph
      light green; changed/expired messages reset feedback and selection before
      drawing (2026-10-07)
- [x] Quiet right-side diagnostic explanations: error-first, first-line,
      UTF-8-safe clipping; accepted same-version publications refresh owned
      snapshots, stale/foreign publications are rejected (2026-10-07;
      buffer-owned snapshots, explicit LSP attribution and pane-right alignment 2026-10-26)
- [x] Unambiguous surface focus and full-height sidebar: opening a file hands
      input to the document, only the keyboard-owning surface draws a caret or
      focus frame, and the file tree rises alongside the buffer tabs instead of
      reserving a decorative cap (2026-09-14; single focus-aware Explorer
      selection highlight verified 2026-10-26)
- [x] Editor-first startup keyboard focus across launch paths, overriding restored
      focus with AI/terminal/Explorer fallback while preserving interactive workspace
      focus restoration (2026-10-22).
- [x] Hover scrolling across the file tree, document/preview, AI pane,
      terminal history, picker, and completions without changing keyboard focus;
      clipped, spring-driven tree rows remain reachable through resizing/folding,
      with a bounded preorder viewport walk for large projects (2026-09-17)
- [x] Mouse-resizable terminal and AI panes: drag their top/left dividers using
      the Explorer interaction, with workspace-owned sizes, bounded geometry,
      and remembered UI/directory-session presentation (2026-10-24;
      full-length wide borders and buffered drag targets verified 2026-10-26).
- [x] Markdown presentation: a top-right Raw | Preview selected-mode control, native rendered
      headings, emphasis, lists/tasks, quotes, code, links, tables, rules, and
      entities; worker-built wrapping and bounded cached drawing preserve the
      editable source, undo history, and buffer presentation state (2026-09-17)
- [x] PDF presentation: read-only rendered pages with previous/next controls,
      page count, zoom, and smooth vertical/horizontal scrolling; Poppler runs
      on a cancellable worker and PDF bytes never enter text recovery/save
      paths (2026-09-17)
- [x] Native Python notebook workflow: editable percent cells, real selected-
      interpreter Jupyter execution with text/errors/PNG plots, JSON-safe durability,
      and self-contained loss-preserving `.ipynb` ↔ `.py` conversion (2026-10-07).
- [x] Native visual notebook canvas: editable cell cards and execution controls,
      rendered Markdown, inline text/error/PNG output, shared source hit testing,
      cell-boundary protection and spring presentation (2026-10-08).
- [x] Experiment notebook workspace: bounded native data/schema/distribution
      lenses, persistent result baselines and scalar deltas, undoable pinned-source
      restoration, upstream source provenance and scoped prefix execution (2026-10-08;
      comparison/Data Lens controls and automatic namespace capture removed at user request,
      2026-10-13; existing saved metadata still round-trips).
- [x] Reliable C++ editing and persistent appearance (2026-10-08): built-in C++
      highlighting, discoverable formatting, remembered workspace/pane typography
      and sidebar choices, and bundled JetBrains Mono Nerd Font across native surfaces.
- [x] C source/header editing parity (2026-10-08): preprocessor, modern qualifier,
      boolean and enum highlighting; verified project-style save/manual formatting,
      one-step undo and shared remembered appearance for `.c` and `.h`.

- [x] Responsive cross-language file switching: language-server process lifecycle and
      syntax-query preparation run on workers, including replaceable sidebar previews (2026-10-13).
- [x] Straightforward notebook outputs: remove experiment/inspection controls and automatic
      namespace snapshots, add click-to-copy, and allow final-cell result expressions without
      unused-expression warnings while retaining real Python errors (2026-10-13).
- [x] Lazy language support: setup installs no language tooling; the first file of a
      language checks on a worker and prompts **Yes / No / Never** (Never persists),
      and M-x `install language support` installs the current file's language or opens
      the full language picker when no typed file is open (2026-11-16).

### Phase 7 — Programs on the same stack

- [x] Reusable program layer (`src/framework/`): the SDL window emits generic events, and
      `App` composes window + renderer + batcher + font + pacing for any graphical program.
      Editor input mapping moved to `editor/keymap.zig` + `editor/input.zig`; the 3D graph view
      consumes the generic window directly, and `nitro demo` is a complete sample program
      (2026-11-16).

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
- [x] Golden-frame visual regression — `tools/visual/regress.sh` renders eight deterministic
      scenes (editor, file tree, animated tree header, file picker, project search, enlarged tree, parent, forward) on a self-generated /tmp fixture,
      routes and pins the window with a Hyprland rule, crops the live regions (performance strip,
      clock) and hashes the remaining band against committed goldens; `--update` refreshes them
      after intended visual changes (2026-09-11; animated-header scene added 2026-09-14)
- [ ] Windows D3D12 cross-machine verification: the source branch proved an RTX 5070 and WARP,
      resize, device-loss recovery, capture, streamed edit, and explicit save; another GPU/driver,
      Graphics Tools validation, per-monitor DPI/IME, HDR output, and stable DXGI photon timing remain
- [ ] Windows ConPTY runtime verification — the adapter, process-attribute setup, nonblocking SPSC
      transport, deadlock-safe lifecycle, and native integration test are implemented and cross-compiled;
      the Windows-only round trip still needs to run on Windows hardware
- [ ] Windows document presentation runtime verification — Markdown/PDF support,
      the fixed-capacity D3D12 image pipeline, and its DXC-built shaders
      cross-compile; actual Windows Poppler discovery, page rendering, tab
      switching, resize, and device-loss recovery still need a Windows run
- [ ] Windows notebook runtime verification — conversion, the kernel bridge,
      native cell canvas and PNG decoding cross-compile; actual Windows Python/kernel
      discovery, busy interrupt/restart, process teardown and plotted output need
      a Windows run.

## Non-goals (until further notice)

- macOS port (the renderer seam exists for the day this changes)
- Web/Electron anything
- A general-purpose **widget toolkit** — the reusable layer is window, GPU, text, batching and the
  `App` composition (`src/framework/`); programs draw their own widgets, and the editor keeps the
  widgets it needs (REVISED 2026-11-16 — see PROGRESS.md)
- Plugin marketplace — a local Lua extension API ships (see `EXTENDING.md`, REVISED 2026-09-08 —
  see PROGRESS.md), but discovery, distribution, sandboxed third-party code and versioning do not
- Huge-file (GB-scale) lazy loading — sum-tree handles it structurally; mmap/streamed loading is later
- Accessibility (AT-SPI/screen readers) — tracked as future work, deliberately not silently ignored
- Multi-window editing and remote collaboration/multi-user synchronization (SSH/Docker
  workspace access is now part of Phase 6.1, REVISED 2026-09-09 — see PROGRESS.md)

## Editor v0.1 — definition of done

Phase 1–4 all checked. A user types, gets syntax highlighting, LSP diagnostics, ghost completions, and
accepts a streamed AI edit with fluid animations — while the latency overlay stays under 5ms p99.
