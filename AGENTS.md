# nitro — Agent Handbook

**nitro** is a Linux-first, GPU-owned, AI-native code editor: Zig + SDL3 (window/input/IME) + raw Vulkan (rendering).
Mission: make Cursor look like software from 20 years ago. Fluid streaming AI edits, <5ms p99 input-to-photon,
every layer owned by us. Full context: **GOAL.md** (what to build, why, decisions), **PROGRESS.md** (what exists).

## Documents — where to find what

| File          | Purpose                                                                              |
|---------------|--------------------------------------------------------------------------------------|
| `GOAL.md`     | Vision, performance contract, core decisions, phased roadmap. Goals marked `[x]` when done. |
| `PROGRESS.md` | Living log: everything done/changed/deleted, newest first. Append-only.               |
| `AGENTS.md`   | This file. Entry point + workflow rules.                                              |

## Rules for every agent session

1. **Read `GOAL.md` fully before writing any code.** The "Core Decisions" section is settled — do not
   relitigate them. If a decision must change: log rationale in `PROGRESS.md` under a `REVISION` heading,
   then update `GOAL.md` and mark the decision line with `(REVISED YYYY-MM-DD — see PROGRESS.md)`.
2. **Check `PROGRESS.md` → "Current Status"** to see where the project stands before starting.
3. **Work the roadmap in order.** Pick the lowest-numbered unchecked goal you can actually complete and
   verify. One coherent goal per work session; do not leave half-finished states undocumented.
4. **When a goal is implemented and verified:** mark its checkbox `[x]` in `GOAL.md` and append the date
   on the same line, e.g. `- [x] Glyph atlas baker (2026-09-04)`.
5. **Log every session in `PROGRESS.md`** — append at the TOP of the Log section (newest first), using
   this exact format:

   ```markdown
   ## YYYY-MM-DD — short title
   - Phase: N — Goal: <roadmap item name>
   - Did: what was built/fixed
   - Changed/deleted: files created, modified, removed (paths)
   - Verified: exact command(s) run + results (build ok, test output, benchmark numbers)
   - Notes/deviations: surprises, decisions made, anything the next agent must know
   ```

6. **`PROGRESS.md` is append-only.** Never rewrite or delete past entries. Correct mistakes with a new
   entry. The "Current Status" block at the top is the only section you edit in place.
7. **Performance contract is non-negotiable** (see `GOAL.md`). If you touch a hot path (frame loop, quad
   building, layout, rope ops), include measured numbers in your `PROGRESS.md` entry. A change that
   allocates on the frame path or regresses p99 input-to-photon must not be marked done.
8. If you add or change build/dev commands, update the **Commands** section below.
9. If you restructure the repo or these docs, update **Repo layout** below and this rule list.

## Commands

> Agents: keep this section current. `zig build` is the source of truth once Phase 0 lands.

Provision a fresh Arch/CachyOS machine (idempotent; `--check` reports without installing):

```sh
./install_arch_packages.sh              # core + dev packages, auto-detects the GPU's Vulkan ICD
./install_arch_packages.sh --check      # report prerequisite state only
./install_arch_packages.sh --with-zig   # also install pinned zig 0.16.0 (sha256-verified tarball)
./install_arch_packages.sh --with-ime   # also install fcitx5, for IME/CJK verification (risk #9)
```

```sh
zig build                        # build editor (./zig-out/bin/nitro) + sidecar (./zig-out/bin/sidecar)
zig build -Doptimize=ReleaseFast # release
zig build test                   # unit tests (use --summary all — silent on success)
./zig-out/bin/nitro                              # launch the editor (window)
./zig-out/bin/nitro run --frames 300 --type "…"  # self-terminating smoke w/ injected typing
./zig-out/bin/nitro run --frames 900 --file foo.c     # file-backed crash-safe autosave; C-family highlighting + live clangd diagnostics
./zig-out/bin/nitro run --frames 40000 --stream "…" --cps 45  # live streamed AI-edit demo to commit
./zig-out/bin/nitro run --frames 300 --ghost $'one\n two' --ghost-accept-frame 120  # offline live ghost render/accept
./zig-out/bin/nitro run --ai-provider llama_cpp --ai-model MODEL --ai-base-url http://127.0.0.1:8080/v1/chat/completions  # Ctrl+Space request, Tab accept, Esc dismiss
./zig-out/bin/nitro ghost                        # deterministic offline ghost lifecycle smoke
./zig-out/bin/nitro stream                       # headless Phase 2 DoD: insert-expand + deletion-collapse invariant lines
./zig-out/bin/nitro replay [seed] [events]       # headless deterministic replay
./zig-out/bin/sidecar                            # stdio JSON-lines AI daemon, protocol v1 (src/ai) — driven by the editor; probe manually by piping JSON lines
```
Device-loss fault injection for the editor binary (risk #5): `NITRO_FAULT_DEVICE_LOST=<frame>` fires
a real VK_ERROR_DEVICE_LOST on that frame; `NITRO_FAULT_DEVICE_LOST_SITE=fence|acquire|submit|present`
selects the call site (default submit); `NITRO_FAULT_DEVICE_LOST_REPEAT=<n>` repeats it (default 1).

Regenerate the committed SPIR-V blobs after editing `src/gpu/shaders/*.glsl`
(glslang 1.4.357; blobs are pinned artifacts — commit what you generate):

```sh
cd src/gpu/shaders
for s in quad.vert quad_text.frag quad_solid.frag; do
  glslangValidator -V --target-env vulkan1.3 -o $s.spv $s
done
```

## Repo layout

> Materialized through Phase 1; update as it grows.

```
nitro/
├── AGENTS.md          # this file
├── GOAL.md            # spec + roadmap
├── PROGRESS.md        # work log
├── HANDOFF.md         # restart handoff note (deletable)
├── DEPENDENCIES.md    # measured host deps + linker recipe
├── install_arch_packages.sh  # provision an Arch host (pacman deps + pinned zig)
├── vendor/            # hash-pinned: Vulkan-Headers, stb_truetype, tree-sitter + tree-sitter-c (see vendor/VENDOR.md)
├── src/
│   ├── main.zig       # dispatch: default=editor, run, stream, ghost, replay, version
│   ├── core/          # headless harness: input queue → editor core → display list; shared SPSC primitive
│   ├── gpu/           # raw Vulkan 1.3 renderer + shaders/ (GLSL sources + pinned .spv)
│   ├── buffer/        # persistent sum-tree rope + gap-buffer fuzz oracle
│   ├── text/          # stb_truetype atlas, identity shaper, line layout
│   ├── ui/            # quad batcher (frozen 20-byte Vertex, scissor ops), spring.zig
│   ├── editor/        # commands, state/run loop, staging, highlighting, ghost completions, crash-safe persistence
│   ├── lsp/           # JSON-RPC client (Phase 3; transports shared with the AI client)
│   └── ai/            # sidecar protocol + editor-side sidecar client (Phase 4)
└── sidecar/           # AI sidecar binary (Phase 4)
```
