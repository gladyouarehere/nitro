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
| `EXTENDING.md`| User-facing extension API: settings, commands, keys, events, languages.               |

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
./install_arch_packages.sh --with-languages # also install shipped tree-sitter grammars/queries
```

```sh
zig build                        # build editor (./zig-out/bin/nitro) + sidecar (./zig-out/bin/sidecar)
zig build -Doptimize=ReleaseFast # release
zig build test                   # unit tests (use --summary all — silent on success)
./zig-out/bin/nitro                              # launch the editor (window)
./zig-out/bin/nitro run --frames 300 --type "…"  # self-terminating smoke w/ injected typing
./zig-out/bin/nitro run --vim                    # start in modal (vim-style) editing
./zig-out/bin/nitro run --frames N --script "C-p|type:ve.c|enter|wait:20"  # scripted keys, one action per presented frame
./zig-out/bin/nitro run --frames N --capture out.png [--capture-frame M]   # write a presented frame as a PNG, read back from the swapchain
./zig-out/bin/nitro run --frames 900 --zoom 2.75 --type "…"  # fractional analytic-outline zoom smoke
./zig-out/bin/nitro run --frames 900 --hdr auto --type "…"   # scRGB HDR swapchain when the surface offers one (silently SDR otherwise)
./zig-out/bin/nitro run --frames 900 --hdr on --sdr-white 400 --type "…"  # HDR required (errors instead of presenting SDR); SDR white at 400 nits
./zig-out/bin/nitro run --frames 900 --file foo.c     # file-backed session, explicit-save persistence (Ctrl+S/--save-frame writes; nothing autosaves); C-family highlighting + live clangd diagnostics
./zig-out/bin/nitro run --frames 40000 --stream "…" --cps 45  # live streamed AI-edit demo to commit
./zig-out/bin/nitro run --frames 1600 --edit "TEXT" [--edit-revise "TEXT"]  # offline stream into interactive per-hunk review
./zig-out/bin/nitro run --frames 1600 --file foo.c --edit "TEXT" --edit-all --edit-decisions ar  # whole-file deterministic review smoke; a=accept, r=reject after a rendered control frame
./zig-out/bin/nitro run --frames N --file foo.c --save-frame M --type "…"  # deterministic explicit-save smoke: the real .save event path fires at presented frame M; post-save edits stay in memory (requires --file)
./zig-out/bin/nitro graph [--frames N] [--dir PATH] [--no-labels]  # 3D codebase-graph view: the scanned source tree as depth-tested geometry, 2D labels composed on top
./zig-out/bin/nitro morph                       # deterministic adversarial-stream demo (headless)
./zig-out/bin/nitro ghost                        # offline live ghost render/accept
./zig-out/bin/nitro stream                       # headless Phase 2 DoD: insert-expand + deletion-collapse invariant lines
./zig-out/bin/nitro replay [seed] [events]       # headless deterministic replay
./zig-out/bin/nitro extensions                   # what ~/.config/nitro/init.lua loaded: settings, commands, keys, languages, and any error
./zig-out/bin/nitro lsp-check PATH [diagnostics|hover]  # drive one real language server through the editor's own client
./zig-out/bin/nitro login openrouter|chatgpt|claude    # browser OAuth; stores a mode-0600 credential in ~/.config/nitro/auth.json
./zig-out/bin/nitro logout openrouter|chatgpt|claude   # remove one browser-login credential
./zig-out/bin/nitro auth                              # show browser-login status without exposing tokens
./tools/lsp/install.sh                           # install the pinned npm language servers into ~/.local/share/nitro/lsp
./tools/lsp/test.sh [--download] [--strict]      # every configured server against a fixture; SKIP for ones not installed
./zig-out/bin/sidecar                            # stdio JSON-lines AI daemon, protocol v1 (src/ai) — driven by the editor; probe manually by piping JSON lines
```

On Windows hosts (2026-09-12 port; backend switch is comptime — `gpu/root.zig` picks D3D12 on
Windows, Vulkan on Linux; the Linux recipe above is unchanged). Windows needs the pinned zig 0.16.0
tarball (unzip to e.g. `%USERPROFILE%\nitro-toolchain`; `zig build` defaults to
x86_64-windows-msvc and reads the Windows SDK for d3d12/dxgi import libs) — SDL3 and Lua come from
`vendor/` (see vendor/VENDOR.md), SDL3.dll is copied next to nitro.exe by the install step. Note
this host's Git Bash cannot exec zig.exe directly — run it via PowerShell or a .ps1 script.

```powershell
zig build                        # zig-out\bin\nitro.exe + sidecar.exe (+ SDL3.dll)
zig build -Doptimize=ReleaseFast # release
zig build test --summary all     # unit tests; POSIX-only tests report SKIP
zig-out\bin\nitro.exe run --frames 300 --type "…" --capture out.png   # self-terminating D3D12 smoke
$env:NITRO_D3D12_WARP='1'; zig-out\bin\nitro.exe run --frames 300 --type "…"  # software adapter smoke
zig-out\bin\nitro.exe graph --frames 200   # 3D graph on D3D12 (depth_samples_passed is the evidence)
NITRO_FAULT_DEVICE_LOST=100 zig-out\bin\nitro.exe run --frames 900 --type "…"  # device-loss recovery smoke
```

Note: `--edit-decisions` only injects a decision after a presented frame actually drew a hunk's
inline controls on screen — an off-screen selected hunk receives no decision until review
scroll-follow brings it into view.

Keybinds (interactive): arrows move the cursor (Up/Down keep the byte column); Ctrl+Alt+Up/Down add a cursor on the adjacent line at the same byte column, and Ctrl+Alt+Backspace removes the newest secondary cursor. While multiple cursors exist, ordinary typing, deletion, newline, movement and Home/End apply to every cursor; undo/redo remains one transaction.
Mouse input: left-click places the caret, left-drag selects text, and typing or Backspace/Delete replaces/removes the selection through one undo step. Shift+arrows extend a selection. Wheel and trackpad deltas drive the same critically damped scroll spring, preserving fractional-pixel motion; a new keyboard/caret action resumes cursor-follow.
Ctrl+= / Ctrl+- / Ctrl+0 scale the font at runtime (exact outlines, no re-upload);
Ctrl+P opens the fuzzy file picker and Alt+X (M-x) the command palette — inside
either, Ctrl+P/Ctrl+N and the arrows move the selection, Enter accepts, Escape
closes. Ctrl+Space requests a ghost completion, Tab accepts, Escape dismisses;
Ctrl+F opens the non-modal find bar; typing highlights literal matches and
shows the current/total count, Enter advances with wraparound, Up moves to the
previous match, and Escape or Ctrl+F closes it while keeping the current match selected.
Ctrl+S explicitly saves a file-backed session (Ctrl+E requests a streamed AI edit of the
cursor's current line; live sidecar session required — `--ai-provider`/`--ai-model`/`--ai-base-url`
as with completions). Once its post-stream hunk review
appears, Alt+Up selects the previous hunk, Alt+Down selects the next hunk, Alt+Enter accepts the
selected hunk, and Alt+Backspace rejects it.

Extensions (2026-09-08): `src/editor/extensions.zig` runs one Lua 5.4 state for
configuration and explicit editor events — never on the frame path, never in
drawing. `src/editor/extensions.lua` is the whole public API (`editor.settings`,
`editor.command`, `editor.bind`, `editor.on`, `editor.language`), documented for
users in `EXTENDING.md`; deliberately none of it is named after vim's autocmd
vocabulary. Callbacks return a list of requested actions, which the runner
applies through the command layer like any other mutation, so an extension edit
is undoable and cannot corrupt UTF-8. Every Lua entry point goes through
`nitro_lua_call` (`src/editor/lua_budget.c`), which arms a count hook and errors
out of a runaway callback instead of hanging the editor. Only
`~/.config/nitro/init.lua` and its `plugins/` directory are loaded — a project
directory never executes code. Language packages live in `src/extensions/`;
`src/extensions/languages.lua` carries the 20 shipped language/server entries and
`src/extensions/c/highlights.scm` the C highlight query the core used to embed.

Buffers (2026-09-08): `src/editor/buffers.zig` holds every file the session has
opened but is not showing — each with its own `EditorState` (text, undo history,
cursors), highlighter, journal and modified flag. Opening a file swaps those
wholesale, so switching away from unsaved work no longer refuses or discards it;
`Ctrl+Shift+B`, `:buffers`/`:ls`, and `:bn`/`:bp` reach the list, and quitting
warns while any buffer is modified. A language server is re-pointed with
didClose/didOpen when the new file uses the same server command (`serverServes`)
and only restarted when it does not.

Idle cost (2026-09-08): an interactive session draws only when the frame would
differ from the one already on screen. `Batcher.fingerprintExcluding` hashes
everything emitted this frame EXCEPT the latency overlay — that readout reports
the cost of drawing, so it changes every time it is drawn and would keep the
editor redrawing forever to describe its own redraws. When the fingerprint
matches the last drawn frame, the loop skips the draw entirely and `pump`
blocks until the next real deadline instead of spinning: 16ms while async
responses are likely, a caret phase boundary while it is blinking, or the
250ms external-file check. The default caret settles solid after 10 seconds;
`editor.settings.caret_blink = false` keeps it solid from startup. Input returns
from the wait immediately, so latency is unaffected (measured p99
input→submit 2.89ms idling vs 3.96ms always-drawing). A resize, a device-loss
recovery, or the first frame forces one through. Hashing the DRAW INPUT rather
than tracking which subsystem dirtied what means there is no signal to forget:
anything visible is in the batch. Scripted and benchmark runs (`--frames N`)
never idle — their frame count and captures are the measurement — so every
existing perf number is unchanged. `run` reports `idle_frames=N`. Before this,
an untouched editor rendered 2720 fps on a 120Hz display, ~96% of it discarded;
idle CPU went from 16.3% of a core to 1.2%, drawing stops entirely after the
blink settles, and settled idle rebuilds at the file check's ~4Hz rather than
the original 62Hz timeout.

Frame pacing (2026-09-08): skipping identical frames fixes idle, not motion.
MAILBOX never blocks the presenter, so anything animating — a moving caret, a
blink, an insert expanding — rendered as fast as the GPU allowed: ~2200 fps
while typing, 18 frames for every one a 120Hz display can show. `paceFrame`
advances a running target by one refresh period and returns the wait that gets
there. It has to come off that target and not off the frame just finished: a
frame's duration already CONTAINS the previous wait, so pacing against it
alternates a full period with none and settles at twice the refresh rate. A
frame more than a period late re-bases instead of banking a debt of instant
frames. The wait itself is a DEADLINE loop in `pump`, not one
`SDL_WaitEventTimeout`: the compositor posts an event after every present, so a
single call returns immediately and paces nothing — the loop keeps waiting until
the deadline unless an event produced an actual editor event, which is what
keeps input latency at zero cost. Typing went from 2200 fps to 119 (frame p50
0.45ms → 8.37ms, one 120Hz period) and p99 input→submit IMPROVED to 0.82ms,
because a submit no longer queues behind frames nobody will see.

Following the file (2026-09-08): the open source's identity (`persistence.SourceStamp` — inode,
size, mtime, because an atomic-replace save swaps the inode) is re-stat'd every 250ms off the hot
path. When it moves, `adoptExternalChange` reads the file and applies the difference through the
command layer as ONE transaction, so an external write is adopted with no prompt and `Ctrl+Z` still
restores what the user had. `changedRange` narrows the transaction to the bytes that actually
differ, pulled back to UTF-8 boundaries, so an agent rewriting one function does not rebuild the
rope. Our own saves re-stamp so they are never mistaken for someone else's; a live staged/reviewed
AI edit defers adoption (its hunks were computed against the old text) and the stamp is left alone
so the next check retries. Background buffers carry their stamp and adopt on switch-in.
`Journal.rebase` moves the WAL's base hash to the adopted content through the worker request ring —
mutating `worker_base_hash` from the frame thread would be a data race — so crash recovery after a
reload recovers from what the file actually holds. `run --file` reports `external_reloads=N` when it
happened.

Modal editing (2026-09-06): `--vim`, or "toggle modal editing" in the palette.
`src/editor/modal.zig` is a pure state machine — keys in, `Effect`s out — so
every motion, operator and count is tested against a plain string, and the
runner applies each effect through the command layer like any other mutation.
Implemented: normal/insert/visual/visual-line/command-line modes; motions
`h j k l w b e 0 ^ $ gg G` with counts; the `d`/`c`/`y` operators over those
motions plus their doubled line forms (`dd`, `cc`, `yy`); `x D C Y`; `p`/`P`
through one unnamed register that knows whether it holds whole lines; the
insert entries `i a I A o O`; `u`; and `:w`, `:q`, `:wq`/`:x`, `:q!` — which
reach the same save and close paths the keyboard shortcuts do, never a parallel
one. `v`/`V` select, motions extend, and `d`/`c`/`y`/`x` act on the selection.
Added 2026-09-08: text objects (`iw aw i( a{ i" …`, so `ciw`/`daw`/`di(` work)
with counts that multiply an operator count; `f`/`F`/`t`/`T` with `;`/`,`;
`r`; `s`/`S`/`X`; `/` and `?` search with `n`/`N` and `*`/`#`; `J`; and `%`.

The selection lives in `EditorState.selection_anchor` — one offset that any
mutation clears — not in the modal engine, so the view has one place to read
and a future non-modal selection uses the same field. The engine only says when
to set and drop it. What the view HIGHLIGHTS is `Modal.highlightRange`, the
same range the operators consume: vim's visual range includes the character
under the cursor, and drawing the raw anchor↔cursor span would show one
character less than `d` removes.

Text crispness (2026-09-06): exact analytic coverage is geometrically right and
visually soft — without grid-fitting, a 1.5px stem at a fractional position
spreads its ink over three partly covered pixels. `--text-sharpen K` (0..1,
default 0.4) bends the coverage curve through `a² / (a² + (1-a)²)`, an S fixed
at 0, ½ and 1, so total ink is preserved and only its concentration changes.
The default was measured, not chosen: sweeping K against FreeType rendering the
same face at the same em size and comparing what share of a line's ink lands in
half-covered "fringe" pixels gives FreeType 0.409, K=0 0.470, K=0.3 0.417,
K=0.5 0.399, K=1.0 0.293 — so 0.4 interpolates onto a hinted renderer's
balance, and anything higher is HARDER than hinted text, which is a different
lie. K=0 restores exact area. The dial rides in the unused `output.y` push
constant slot, so it costs no bytes and no pipeline rebuild.

Fonts (2026-09-06): `font_px` is the EM size, which is what every other program
means by "font size". stb's `ScaleForPixelHeight` maps ascent−descent instead
and rendered a quarter smaller than the number said — thin stems on fractional
pixel positions, which is what "the text looks blurry" turned out to be. The
default face is monospace, resolved from `run.font_candidates` (JetBrains Mono,
then DejaVu Sans Mono, Liberation Mono, DejaVu Sans) rather than one hard-coded
path.

Persistence model (2026-09-06): file-backed sessions are explicit-save. Between saves nothing is
written to disk — no debounced WAL, no auto-checkpoint. Ctrl+S runs the full durability protocol
(WAL write-ahead, wait durable, checkpoint source, wait applied, WAL removed); a crash mid-save
recovers byte-exact from the WAL on reopen. Close semantics: an interactive session closing with
unsaved changes stays open with a stderr warning and a "[modified - close again discards]" overlay
marker; closing again without editing discards and exits, and any edit re-arms the warning. It
never silently saves on close. Exception (batch-driver semantics, not test-only): a self-terminating
scripted `run --frames N` session flushes the newest generation once at exit, so deterministic
file smokes persist; once such a run performed an explicit save (--save-frame), unsaved tail work
is discarded at exit instead. Teardown itself never writes: `Journal.destroy` releases everything
without touching the filesystem (there is no `discard` twin any more), so an internal error exit
leaves the source exactly as the last explicit save left it, while a WAL from a crashed session
still recovers on the next open. A recovered session opens marked `[modified]`, because its bytes
differ from the file on disk until you save. A kill -9 between an accepted edit and the next
explicit save loses that commit (file intact, in-memory work gone — same as any conventional
editor).

Test-window routing (this host): agent-launched `nitro` smokes open real SDL/Vulkan windows, and
the routing that keeps them away from the user's foreground is an agent-installed runtime rule —
not persistent config and not app behavior. The editor binary is test-agnostic (no smoke titles,
no test-only behavior), and `~/.config/hypr/hyprland.lua` carries no nitro rule, so a
user-launched interactive nitro is an ordinary focusable window on the current workspace. Before
running GUI smokes, install the rule yourself:

```sh
hyprctl eval 'hl.window_rule({ match = { class = "^nitro$" }, workspace = "10 silent", no_focus = true, no_initial_focus = true })'
hyprctl reload   # drop the rule again as soon as your smokes are done
```

The rule is compositor-global while installed: EVERY nitro window, including one the user
launches, is routed to workspace 10 and made unfocusable — so install it right before the smoke
batch and reload immediately after; never leave it in place. Runtime rules vanish on reload (only
the file config survives), which is the drop mechanism; `hyprctl configerrors` confirms clean.
Workspace 10 is the slot the user's Super+0 keybind shows: Omarchy's tiling.lua maps Super+0 →
`hl.dsp.focus(workspace="10")` and the bar labels that slot "0", so the agent's smoke windows
are one Super+0 away without ever disturbing the current view. Host specifics (Hyprland 0.56.2,
Lua config): `hyprctl keyword windowrule "workspace 10 silent, class:^nitro$"` FAILS here with
"keyword can't work with non-legacy parsers. Use eval." — use the `hl.window_rule` eval form
above. Hyprland 0.56.2 also has no workspace 0 — a rule requesting `"0 silent"` parses cleanly
but the client is silently placed on workspace 1 and no workspace 0 is ever created (the first
attempt hit exactly that), hence 10. The rule matches the window class `nitro`; renaming the
binary changes the class and would bypass it.

Device-loss fault injection for the editor binary (risk #5): `NITRO_FAULT_DEVICE_LOST=<frame>` fires
a real VK_ERROR_DEVICE_LOST on that frame; `NITRO_FAULT_DEVICE_LOST_SITE=fence|acquire|submit|present`
selects the call site (default submit); `NITRO_FAULT_DEVICE_LOST_REPEAT=<n>` repeats it (default 1).

Regenerate the committed SPIR-V blobs after editing `src/gpu/shaders/*.glsl`
(glslang 1.4.357; blobs are pinned artifacts — commit what you generate):

```sh
cd src/gpu/shaders
for s in quad.vert text.vert glyph.comp quad_text.frag quad_solid.frag mesh.vert mesh.frag; do
  glslangValidator -V --target-env vulkan1.3 -o $s.spv $s
done
```

Resource model (2026-09-06): **bindless via buffer device address**. The pipeline layout declares
zero descriptor sets; every buffer a shader reads arrives as a 64-bit address in the shared push
constant block (56 bytes: screen transform 0, output scale 16, then `outlines` 32, `jobs` 40,
`prepared` 48 — the same offsets the GLSL `PC` blocks declare, guarded by a test that reads the
member offsets out of the committed SPIR-V). Adding a GPU buffer means a field in
`vulkan.Resources` plus a member in the shader block; there is no set layout, pool size, descriptor
write, or per-frame bind to update. Buffers that need an address are allocated with
`storage_usage` (STORAGE_BUFFER | SHADER_DEVICE_ADDRESS), and every memory pool carries
`VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT` because pools are bump-shared. `bufferDeviceAddress` is a
hard device requirement — `chooseDevice` rejects a device without it, there is no descriptor
fallback. `run` reports `bindless=bda descriptor_sets=0 push_bytes=56 resources=N/3`; a
`resources` count below 3/3 means an address never reached the shaders.

3D pass (2026-09-06): depth is a genuine **per-pass toggle** (decision #4). `Renderer.Options.depth`
is off for the editor, which therefore allocates no depth image, builds no mesh pipeline and renders
the single clearing pass it always did. With it on, `drawScene(scene, batch, clear)` renders pass 1
(colour CLEAR + depth CLEAR, reverse-Z `GREATER`, back faces culled) and then the 2D pass with
loadOp LOAD, so UI and labels compose over the geometry; `draw` is `drawScene(null, …)`. Conventions
are decision #19: reverse-Z, infinite far plane, clear depth to 0, `D32_SFLOAT` preferred, and
outward-facing geometry is wound counter-clockwise in the y-up world which reaches the rasterizer
CLOCKWISE. Mesh vertices are pulled by device address (mesh.vert has no vertex input state); only
indices are bound. The pass owns a second, smaller pipeline layout so neither push constant block
constrains the other. `nitro graph` reports `depth_samples_passed=N/frame(precise,n=…)` from a real
occlusion query — a depth pass that silently drew nothing would still validate clean and cost the
same, so that number is the evidence it rendered.

Color pipeline (2026-09-06): the fragment shaders always emit **linear light**;
the attachment decides how it is encoded. SDR negotiates `B8G8R8A8_SRGB` +
SRGB_NONLINEAR (hardware OETF), HDR negotiates `R16G16B16A16_SFLOAT` +
EXTENDED_SRGB_LINEAR (scRGB, stored linear, values above 1.0 are signal above
the 80-nit scRGB reference). Both blend in linear light. A driver offering
neither falls back to `_UNORM` + SRGB_NONLINEAR, where fragment specialization
constant 0 switches the shader to apply the sRGB OETF itself and blending
happens in encoded space, exactly as it did before HDR landed. UI colors and
clear colors stay authored in sRGB-encoded terms; quad.vert/text.vert apply
the EOTF once per vertex and `clearColorFor` converts the clear value.
HDR10/PQ is deliberately NOT a direct output path: hardware blending would run
in PQ-encoded space, which mangles antialiased edges and alpha fades, and
correcting that needs an offscreen linear pass this renderer does not have.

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
│   ├── core/          # headless harness: input queue → editor core → display list; SPSC primitive; math.zig (Vec3/Mat4/Camera)
│   ├── gpu/           # renderer seam (root.zig → vulkan.zig on Linux / dx12.zig on Windows) + shaders/ (GLSL + .spv, HLSL + .cso, D3D12-NOTES.md)
│   ├── buffer/        # persistent sum-tree rope + gap-buffer fuzz oracle
│   ├── text/          # stb_truetype outline extraction, identity shaper, line layout
│   ├── ui/            # solid + analytic-glyph batcher (frozen 20-byte Vertex, scissor ops), mesh.zig (3D builder, frozen 20-byte Vertex), spring.zig
│   ├── editor/        # commands, state/run loop, staging, highlighting, ghost completions, crash-safe persistence,
│   │                  #   graph.zig (3D codebase view), modal.zig (vim), fuzzy.zig + picker.zig (Ctrl+P / M-x), palette.zig
│   ├── lsp/           # JSON-RPC client (Phase 3; transports shared with the AI client). `setDocument`
│   │                  #   re-points a live client at another file: didClose, new uri/language, didOpen
│   └── ai/            # sidecar protocol + editor-side sidecar client (Phase 4)
└── sidecar/           # AI sidecar binary (Phase 4)
```
