# teditor — GOAL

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
6. Sprites of truth over vibes: any perf claim in `PROGRESS.md` needs a measured number.

## Core decisions (settled — do not relitigate; see AGENTS.md rule 1)

| # | Area | Decision | Why |
|---|------|----------|-----|
| 1 | Language | **Zig**, toolchain pinned in Phase 0 | comptime specialization, best-in-class cross-compilation (kept for future), C interop for tree-sitter/SDL, one toolchain for editor + sidecar |
| 2 | Window/input/IME | **SDL3**, forever | best-in-class input, IME/text-events, DPI; `SDL_Vulkan_CreateSurface` hands us the VkSurface |
| 3 | Rendering | **Raw Vulkan 1.3**, Linux-only for now | presentation-timing control (`VK_GOOGLE_display_timing`) makes input-to-photon measurable; async compute queue enables Slug/GPU shaping; bindless; HDR (`VK_EXT_hdr_metadata`); no middleman. Behind a `Renderer` interface seam with a future SDL3_gpu fallback slot as the port shim |
| 4 | 3D-readiness | Depth buffer = per-pass toggle; camera/projection math in core; pipelines pluggable | future 3D agent-workspace / codebase-graph views must be an added pipeline, not a rewrite |
| 5 | Text buffer | **Xi-style persistent sum-tree rope** | O(1) snapshots power undo, multi-cursor, and — critically — AI speculative edits as staged buffer branches |
| 6 | Fonts/shaping | stb_truetype atlas (v1) → HarfBuzz shaping → MSDF → **Slug analytic** (endgame) | ship crisp text fast; upgrade path to atlas-free GPU glyphs |
| 7 | Syntax | tree-sitter, C interop | incremental parsing, industry standard |
| 8 | LSP | hand-rolled JSON-RPC over stdio | local, no TLS needed; every language support for free |
| 9 | AI plumbing | separate **Zig sidecar** binary, JSON-lines over stdio; owns HTTPS/SSE/provider APIs (OpenAI, Anthropic, OpenRouter, local llama.cpp) | crash-isolated, provider churn never touches core, hot-swappable behind protocol |
| 10 | Animation | critically damped spring solver (~60 lines) drives all motion; span-level animation state between buffer and quad batcher | the "fluid" secret; springs never feel late or dead |
| 11 | Diffing | patience diff (lines) + intraline Myers (chars), streaming re-diff of active tail only, stable anchoring so committed text never wiggles | Cursor-feel without DOM hacks |
| 12 | Threading | main thread (frame build + submit), IO pool, shaping workers; SPSC ring handoff; no locks on frame path | latency discipline |
| 13 | Memory | per-frame arena + persistent allocators; persistent-mapped GPU upload ring | zero-alloc frame path |

## Architecture

```
src/
├── core/       # main loop, time, frame arena, SPSC rings, math (incl. camera for future 3D)
├── gpu/        # Vulkan backend: device/swapchain/pipelines/allocator; Renderer seam interface
├── buffer/     # persistent sum-tree rope, snapshots, marks/anchors
├── text/       # glyph atlas, shaping, layout, MSDF/Slug (later)
├── ui/         # quad batcher, springs, widgets (we own them), animation layer
├── editor/     # view model, input map, commands, staging layer for AI edits
├── lsp/        # JSON-RPC client
└── ai/         # sidecar protocol (comptime-shared structs), staged edit machinery
sidecar/        # AI daemon binary: HTTPS/SSE providers → JSON-lines over stdio
```

Frame loop: `reset arena → input → mutate state → build quads (batch) → upload ring → submit → present`,
with present-timing capture feeding the latency overlay.

## Roadmap

Work top-down within phases; mark `[x]` + date when verified. DoD = definition of done.

### Phase 0 — Foundation
- [ ] Repo scaffold: `build.zig`, pinned Zig version recorded here, dir tree above created
- [ ] CI/verification path: build + `zig build test` green locally; document commands in AGENTS.md
- [ ] Dependency plan: SDL3 and Vulkan headers vendored/resolved, loader strategy documented

### Phase 1 — Skeleton editor (the fun baseline)
- [ ] SDL3 window, input, text-events/IME hook
- [ ] Vulkan 2D backend: instance/device/swapchain/queues, hand-rolled allocator, 2 pipelines
      (textured quads, solid quads), mailbox/FIFO present, validation in debug, RenderDoc-friendly
- [ ] Glyph atlas baker (stb_truetype), GPU texture upload
- [ ] Quad batcher: one arena-built vertex buffer per frame, scissor-per-pane
- [ ] Persistent sum-tree rope with unit tests (insert/delete/snapshot O(1))
- [ ] Editable view: typing, cursor, blink, scrolling (immediate, no springs yet)
- [ ] Latency overlay + frame budget instrumentation (input-to-photon measured via present timing)
- DoD: type into a buffer at 120Hz, overlay shows p99 < 5ms, zero hot-path allocations confirmed

### Phase 2 — Fluidity
- [ ] Spring engine; all scrolling/cursor/panel motion spring-driven
- [ ] Layout-stable animation layer (span shrink/expand)
- [ ] Staged/shadow buffer layer mechanics (visible-chars = f(time) typewriter, staged→commit morph)
- DoD: scripted streaming-insert demo animates fluidly with zero reflow jumps

### Phase 3 — Intelligence plumbing
- [ ] tree-sitter incremental highlighting on rope
- [ ] LSP client (stdio JSON-RPC): diagnostics, hover, completion basics
- DoD: editing a Zig/C file shows live highlights + diagnostics with no frame stalls

### Phase 4 — AI-native editing
- [ ] Sidecar binary: provider streaming (SSE) → JSON-lines stdio protocol
- [ ] Ghost-text completions (multi-line, spring fade-in)
- [ ] Streaming AI edits: token typewriter, deletion collapse, char-diff morph, stable anchoring
- [ ] Per-hunk accept/reject UI drawn inline
- DoD: an AI edit streams into a file with the animations this project exists for, at full frame rate

### Phase 5 — Frontier
- [ ] MSDF atlas → Slug-style analytic glyph rendering (zoom-perfect text, compute queue overlap)
- [ ] HDR output on Wayland (`VK_EXT_hdr_metadata`)
- [ ] Bindless descriptor path
- [ ] 3D capability: depth-tested pipeline + camera; demo 3D codebase-graph view (proof of headroom)
- [ ] Multi-cursor on rope snapshots
- [ ] Agent workspace view: "what the AI is looking at" live visualization, diff timeline scrubbing

## Non-goals (until further notice)

- macOS/Windows ports (renderer seam + SDL3_gpu fallback slot exist for the day this changes)
- Web/Electron anything
- A general-purpose widget framework — we own exactly the widgets the editor needs
- Plugin marketplace — extensibility comes after the core experience is unmatched

## Editor v0.1 — definition of done

Phase 1–4 all checked. A user types, gets syntax highlighting, LSP diagnostics, ghost completions, and
accepts a streamed AI edit with fluid animations — while the latency overlay stays under 5ms p99.