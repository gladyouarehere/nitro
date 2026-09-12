# PROGRESS — nitro work log

## Current Status

- **Phase:** 6 — Editor depth (2026-09-12). Search/replace, cursor
  navigation, file/session resilience, incremental LSP sync, idle work
  elimination, and the Windows/D3D12 renderer follow-up are implemented or
  explicitly tracked below.
- **Completed this session:** D3D12 present-statistics plumbing with honest
  measured/estimated photon labeling; scripted resize coverage; full-window
  latency recheck; and Windows device-loss, streamed-edit, and explicit-save
  smokes.
- **Remaining roadmap items:** the agent workspace view, visual block mode, and
  selection surviving undo. Grid-fitting remains deliberately absent; the
  verification-debt items remain host/display dependent.
-
  **Windows/D3D12 status:** input→submit is 1.43ms p99 over n=120 on the
  reference RTX 5070 smoke; resize and device-loss recovery are verified.
  DXGI display timing is wired but this runtime supplies too few usable samples
  for stable photon proof. Graphics Tools, HDR display mode, Windows IME,
  owner-only auth ACL, Windows LSP/provider flows, and cross-machine coverage
  remain open.
- **Working code:** `text/outline.zig` pre-extracts every font line,
  quadratic, and cubic segment once into a flat immutable curve table.
  Shaping returns exact fractional metrics at any scale. The editor emits a
  compact glyph job per visible outline; a dedicated compute queue (when
  exposed by the driver) transforms those curves into screen-local polynomial
  coefficients while the previous frame renders. The fragment shader computes
  exact signed box-filter coverage from the curves — no texture, distance
  field, flattening tolerance, subpixel bucket, or frame-time glyph bake.
  Binary-semaphore synchronization waits at the fragment consumer so vertex
  work can overlap compute; per-slot fences cover job/prepared-buffer reuse.
  Fence-completed timestamps expose compute, graphics, and actually observed
  cross-frame overlap rather than inferring it from queue topology.
- **Resource binding:** bindless by buffer device address. The pipeline
  layout declares ZERO descriptor sets — there is no set layout, no pool, no
  per-frame set, and no `vkCmdBindDescriptorSets` anywhere. Every
  shader-visible buffer is allocated with SHADER_DEVICE_ADDRESS, its address
  resolved once at allocation, and reaches the shaders in a 56-byte push
  constant block shared by all three stages (screen transform 0, output scale
  16, `outlines` 32, `jobs` 40, `prepared` 48). Each stage declares only the
  pointers it dereferences, at those explicit offsets; a unit test reads the
  member offsets back out of the committed SPIR-V and matches them against the
  Zig struct. `bufferDeviceAddress` is a hard device requirement (no
  descriptor fallback path exists) and every memory pool is allocated
  address-capable because pools are bump-shared. Adding a GPU buffer is a
  field in `vulkan.Resources` plus a member in the shader block. Sampled
  images cannot be addressed this way; the first one gets a single
  UPDATE_AFTER_BIND partially-bound array in set 0 and the address table stays
  as it is. `run` reports `bindless=bda descriptor_sets=0 push_bytes=56
  resources=3/3`.
- **3D:** depth is a per-pass toggle, not a mode. `Renderer.Options.depth` is
  off for the editor, which allocates no depth image, builds no mesh pipeline
  and renders the single clearing pass it always did; replay hashes and the
  2D frame numbers are unchanged. With it on, `drawScene` renders pass 1
  (colour CLEAR + depth CLEAR, reverse-Z `GREATER`, back faces culled) then
  the 2D pass with loadOp LOAD, so UI composes over the geometry. Conventions
  are core decision #19: reverse-Z with an infinite far plane (near→1,
  distance→0, clear 0), `D32_SFLOAT` preferred, and outward faces wound CCW in
  the y-up world reach the rasterizer CLOCKWISE. Camera/projection math lives
  in `core/math.zig` and is shared by the GPU and the CPU label projection.
  Mesh vertices are pulled by device address (no vertex input state at all);
  the pass owns a second 88-byte push block and its own layout. `nitro graph`
  scans this repo (49 files, 123 import edges), lays it out with a
  deterministic RNG-free force solve, and reports
  `depth_samples_passed=N/frame` from a real occlusion query — a depth pass
  that silently drew nothing would validate clean and cost the same, so that
  number is the evidence.
- **Colour/HDR:** one linear-light pipeline. The fragment shaders always emit
  linear light and the attachment encodes it: SDR uses `B8G8R8A8_SRGB` +
  SRGB_NONLINEAR (hardware OETF), HDR uses `R16G16B16A16_SFLOAT` +
  `EXTENDED_SRGB_LINEAR` (scRGB, stored linear, >1.0 is signal above the
  80-nit reference). Both blend in linear light; a driver offering neither
  falls back to `_UNORM` where fragment specialization constant 0 makes the
  shader encode, reproducing the pre-HDR look. `--hdr off|auto|on` selects the
  request (`on` errors rather than silently presenting SDR) and `--sdr-white
  NITS` (default 203) places UI white in the HDR container.
  `vkSetHdrMetadataEXT` declares BT.709/D65 primaries with a peak equal to the
  signal actually emitted, and is re-declared on every swapchain rebuild.
  HDR10/PQ is deliberately not a direct path — hardware blending would run in
  PQ-encoded space. **Caveat:** the HDR swapchain, colour space and metadata
  are proven on-device, but display-side HDR is unconfirmed — both reference
  monitors stayed in SDR mode, where `--hdr` correctly looks over-bright.
- **Zoom/performance proof:** `run --zoom FLOAT` changes exact outline scale
  without regenerating or uploading glyph data, and line/caret/overlay
  geometry follows a pixel-crisp rounded cadence. On the reference host
  (NVIDIA RTX 5070, proprietary driver 610.57.04 — the 2026-09-06 analytic log
  entry below calls it "RADV" in error; the RADV half of the risk-#5 matrix is
  still pending a second GPU),
  a ReleaseFast 900-frame 2.75× run with a full 120-sample typing window
  measured frame p99 2.79ms and input-process→submit p99 2.45ms; compute
  averaged 0.009ms, graphics 0.123ms, with 6.063ms of timestamp-observed
  overlap across 772/898 completed samples on an independent compute queue.
  A 1.333× streamed edit resolved 8/8 inline hunks and committed through the
  unchanged transaction path at frame p99 3.64ms; review-arena growth was 0.
  The bindless change was measured as an interleaved A/B against the previous
  commit on one identical workload (ReleaseFast, 900 frames, zoom 2.75, same
  141-char typing string, runs alternating): frame p99 2.16/2.39/2.29ms with
  descriptors vs 2.04/2.08/2.25ms bindless, p50 0.13ms in all six runs,
  gpu_graphics_avg 0.109–0.111ms both ways. Removing two descriptor binds per
  frame is below measurement resolution — the change is structural, not a
  speed-up, and it regresses nothing.
  The HDR fp16 attachment costs about +0.008ms/frame (~7%) of GPU graphics
  time versus SDR; CPU frame p99 (1.45–4.00ms) is scheduling noise in both
  modes, and input-process→submit p99 stayed 1.54–2.50ms. Debug Vulkan
  validation was clean, and two consecutive injected submit-site device losses
  rebuilt the device, restored the immutable outline table and re-declared the
  HDR mastering metadata.
- **Text rendering:** `font_px` is the EM size. It used to be handed to stb's
  `ScaleForPixelHeight`, which maps ascent−descent, so "20" rendered JetBrains
  Mono at em 15.2px — a quarter smaller than the number said, with thin stems
  smeared over three partially covered pixels. That was the "blurry text" bug;
  a stem now measures `18 144 163 103 18` against FreeType's `18 25 156 148 26`
  for the same face and size. The default face is monospace, resolved from a
  candidate list. Ctrl+= / Ctrl+- / Ctrl+0 rescale at runtime, which on the
  analytic path is a scale change and nothing else.
- **Selection:** `EditorState.selection_anchor` is one byte offset that any
  mutation clears; `selectionRange()` normalizes it and the display list
  carries it (plus `line_offsets`, so a byte range maps onto drawn rows).
  Visual mode drives it through two effects and nothing else touches it, so
  multi-cursor extends this field rather than replacing it. The view
  highlights `Modal.highlightRange` — the SAME range the operators consume,
  inclusive of the character under the cursor.
- **Editor surface:** arrows move the cursor (Up/Down keep the byte column and
  scan in 4KB windows); a status bar reports file, `[modified]`, cursor
  position, line count, font size and mode; Ctrl+P is a fuzzy file picker over
  a cached recursive scan and Alt+X a command palette, both built on one
  `picker.zig` widget and `fuzzy.zig` matcher (`ve.c` finds `vector.cpp`;
  basename matches outrank directory ones); `--vim` enables `modal.zig`, a
  pure key→`Effect` state machine covering normal/insert/command-line,
  motions with counts, d/c/y operators, one register, and `:w`/`:q`/`:wq`/`:q!`
  routed through the runner's existing save and close paths. Left mouse click/drag now moves the
  caret and selects; Shift navigation extends the same byte range, edits replace/delete it
  atomically, Vim drags enter visual mode, and wheel/trackpad deltas glide through a fractional
  scroll spring.
- **Verification tooling:** `--capture PATH` writes a presented frame as a PNG
  read back from the swapchain image (no visible window required), and
  `--script "C-p|type:ve.c|enter|wait:20"` drives real key events through the
  same `mapKey` table a keyboard uses, one action per presented frame. Every
  UI claim in the entries below was checked with those two.
- **Persistence model:** unchanged: file-backed sessions write only on
  explicit Ctrl+S / --save-frame (plus documented scripted batch-driver exit
  flush); staged AI bytes never enter the journal before commit.
- **Blockers:** none. Open work is enumerated in GOAL.md: the agent workspace
  view, visual block mode, and selection surviving undo; grid-fitting remains
  deliberately out of scope unless exact outlines stop being sufficient.
  Verification debt remains the RADV half of the risk-#5 matrix, display-side
  HDR, X11 presentation timing, a live IME daemon, Ctrl+E against a real model
  backend, and golden-frame visual regression.
- **Closed this session:** modal substitution and non-modal find, goal-column
  movement, lock re-take, asynchronous picker scanning, incremental LSP
  changes, and layout/batch skipping on idle. One repo-hygiene wart survives:
  `src/buffer/gap_oracle.zig` has no trailing newline, so `zig fmt --check
  src/` flags it (pre-existing, commit 22fca23, deliberately left out of
  unrelated diffs).

## Log
> Newest first. Append-only — see AGENTS.md rule 5 for entry format. Fix mistakes with a new entry.

## 2026-09-12 — D3D12 latency and presentation verification
- Phase: Windows/D3D12 port follow-up — Goal: resolve the DX12 open issues
- Did: profiled the apparent input→submit regression and found the old n=19
  result was a cold-start percentile artifact; added DXGI present-count stamps
  with `IDXGISwapChainMedia`/base `GetFrameStatistics` fallback and explicit
  measured-versus-estimated photon reporting; added scripted resize parsing and
  smoke coverage.
- Changed/deleted: `src/gpu/dx12.zig`, `src/gpu/types.zig`,
  `src/editor/run.zig`, `src/gpu/shaders/D3D12-NOTES.md`, `GOAL.md`, and
  `PROGRESS.md`.
- Verified: `zig build` and `zig build -Doptimize=ReleaseFast` exited 0;
  `zig build test --summary all` passed **413/446** with 33 documented Windows
  skips; 1800-frame ReleaseFast typing measured frame p99 1.18ms and
  input-process→submit p99 1.43ms over n=120; `NITRO_D3D12_VSYNC=1` measured
  300 frames at p50 4.16ms / p99 4.51ms; scripted
  `wait:30|resize:900x600|wait:120` rebuilt the swapchain and produced a
  visually verified 900x600 capture (frame p99 1.85ms, max 9.49ms);
  `NITRO_FAULT_DEVICE_LOST=100` completed with
  `device_lost_recoveries=1`; reviewed `--edit` completed with
  `accepted=1` and `arena_growths=0`; file-backed `--save-frame` completed
  with `explicit_saves=1` and read back 33 saved bytes.
- Notes/deviations: DXGI media-interface QI was refused for this FLIP_DISCARD
  swapchain; base statistics returned DISJOINT or zeroed counters in most
  probes, so the overlay remains an estimate until an accepted sample exists.
  One file smoke accepted a 10.68ms sample (`n=1`) and reported the remaining
  unavailable frames as misses. The debug layer still reports 0x887a002d
  because Graphics Tools is absent; installing that optional feature requires
  administrator rights.

## 2026-09-12 — Windows/D3D12 known-issues documentation pass
- Phase: Windows port follow-up — Goal: requested directly ("write everything in the documentation the problems with dx12 still to solve etc")
- Did: wrote the open-problems inventory into all three documentation homes:
  `src/gpu/shaders/D3D12-NOTES.md` §7 (13 ranked items with evidence) and a
  corrected §6 (the root-descriptor binding note is superseded — the shipped
  backend binds descriptor tables out of one shader-visible heap, DEFAULT-heap
  staging required for raw/structured SRVs); GOAL.md gained a "Verification
  debt — Windows/D3D12 port" subsection with the headline items; AGENTS.md and
  DEPENDENCIES.md already carry the Windows build recipe from the previous
  entry. Headline items: input→submit p99 gap (5.84–6.01ms vs 1.29–4.54ms
  reference, submit path unprofiled), no present-timing API (submit→photon
  stays an estimate), debug layer absent on this host (no validation
  messages), machine-specific rejection of root descriptors, Vulkan-only
  pacing/idle/resize numbers, TSF IME untested, Windows auth-store privacy
  gap (no owner-only ACL), grammar packs + LSP + AI streaming flows
  unexercised on D3D12, 33 POSIX-only test skips without Windows equivalents,
  hand-pinned COM declarations as maintenance debt pending a translate-c fix.
- Changed/deleted: `src/gpu/shaders/D3D12-NOTES.md`, `GOAL.md`, `PROGRESS.md`.
- Verified: doc-only change — no code paths touched; the §6 rewrite is
  anchored in the shipped dx12.zig behavior and the C-probe evidence from the
  same day.
- Notes/deviations: none — the D3D12 runtime's root-descriptor rejection and
  the CreateSwapChainForHwnd queue-pDevice requirement remain
  machine-specific observations, not upstream-confirmed behavior.

## 2026-09-12 — REVISION + Windows port: native build, D3D12 renderer backend
- Phase: outside the numbered roadmap — Goal: requested directly ("i want to make this editor running on windows too, so we need a dx12 backend"). REVISION rationale: GOAL.md's non-goals said "macOS/Windows ports (renderer seam + SDL3_gpu fallback slot exist for the day this changes)"; the user invoked exactly that seam for Windows. The seam decision (decision #3) held — the port is a new backend behind `gpu/root.zig`, not a rewrite; only the renderer swaps.
- Did: native Windows build (x86_64-windows-msvc default on Windows hosts; Linux glibc-2.43 pin untouched) with vendored SDL3 3.4.14 win64 devel + Lua 5.4.9 (static, 32 TUs) and the same tree-sitter/stb TUs as Linux; comptime renderer seam in `gpu/root.zig` (dx12 on Windows / vulkan on Linux) over shared `gpu/types.zig`; complete D3D12 backend `src/gpu/dx12.zig` (~5.6k lines) mirroring vulkan.zig: debug layer, adapter pick + `NITRO_D3D12_WARP=1` software device, flip-model swapchain (waitable, MaxFrameLatency 1, SyncInterval 0 + ALLOW_TEARING where supported), SDR = B8G8R8A8_UNORM + RGB_FULL_G22_NONE_P709 + in-shader sRGB encode (`*_srgb.cso`), HDR = R16G16B16A16_FLOAT + scRGB + SetHDRMetaData, direct + COMPUTE queues with per-slot fence waits (compute/graphics overlap preserved), one shader-visible CBV/SRV/UAV heap with descriptor-table bindings (root descriptors are rejected by this machine's D3D12 runtime — verified with standalone C probes), committed .cso blobs compiled by SDK dxc (SM 6.3, signed), analytic glyph compute prepass on the compute queue, frozen 20-byte Vertex input layout, mesh pipeline D32_FLOAT reverse-Z GREATER CW-front, occlusion + timestamp queries resolved into per-frame readback for the same analytic/scene stats, capture via pre-Present placed-footprint readback copy, device-loss recovery (device-scoped recreate, re-upload, `device_lost_recoveries++`, `error.DeviceLost`) with the NITRO_FAULT_DEVICE_LOST/SITE/REPEAT fault injector ported semantics-exact. Windows runtime guards: fonts (Segoe/Cascadia/Consolas), %APPDATA%/%LOCALAPPDATA% config + server-bin paths, Win32 Sleep/WriteFile/ReadFile/WaitForSingleObject/shutdown externs, UCRT `_access`, per-process environ maps for the sidecar child. Fixed on the way: a QPC→ns overflow after ~30 min uptime (4 copies), zig 0.16 std bugs hit on Windows (dirOpenFileWtf16 opens `follow_symlinks=false` handles ASYNCHRONOUS while reporting nonblocking=false — persistence now corrects the flag; write-only temp opens break stat → WAL temps open read+write; AFD socket handles have NO winsock readiness API — sidecar fake-server accept loop is blocking with a wake-connect shutdown, OAuth callback waits via a bounded helper-thread accept), picker paths normalized to `/` on Windows.
- Changed/deleted: `build.zig`, `vendor/SDL3/`, `vendor/lua-5.4.9/`, `vendor/VENDOR.md` (SDL3 zip 2fe279e7…, lua-5.4.9 2335b6c5…), `src/gpu/root.zig`, `src/gpu/types.zig` (new), `src/gpu/dx12.zig` (new), `src/gpu/shaders/*.hlsl` + `*.cso` (new), `src/gpu/shaders/D3D12-NOTES.md` (new), `src/platform/sdl.zig`, `src/editor/run.zig`, `src/editor/graph.zig`, `src/editor/persistence.zig`, `src/editor/picker.zig`, `src/editor/highlight.zig`, `src/editor/extensions.lua`, `src/extensions/languages.lua`, `src/lsp/client.zig`, `src/lsp/check.zig`, `src/ai/client.zig`, `src/main.zig`, `sidecar/src/session.zig`, `sidecar/src/auth.zig`, `src/gpu/vulkan.zig` (types moved to types.zig, re-exported), `.gitignore`.
- Verified: `zig build` green (nitro.exe + sidecar.exe, SDL3.dll installed); `zig build test --summary all`: 410/443 passed, 33 skipped (POSIX-only mode/`/bin/cat`/symlink tests), 0 failed. Smokes on this host (RTX 5070, driver 32.0.16.1664): `run --frames 600 --type "orchestrator verify" --capture` → frame p50=0.32ms p99=1.44ms, input-process→submit p99=5.84ms, device_lost_recoveries=0; capture PNG vision-verified (crisp analytic glyphs, latency overlay with measured submit + estimated photon, caret, status bar). WARP: 300 frames, p50≈9ms (software), same capture proof. Fault injection `NITRO_FAULT_DEVICE_LOST=100`: synthetic DXGI_ERROR_DEVICE_REMOVED at submit, recovery #1, full frame budget reached (RTX and WARP). `graph --frames 200` (D3D12): `depth_samples_passed=237676/frame(precise,n=298)` — depth pass + mesh + occlusion queries live. `--hdr on` on this SDR display errors honestly (HdrColorSpaceUnsupported); `--hdr auto` negotiates scRGB (the compositor tone-maps on SDR, same negotiation philosophy as the Vulkan auto path).
- Notes/deviations: (1) this machine's D3D12 runtime rejects SRV/UAV ROOT DESCRIPTORS at CreateRootSignature (E_NOINTERFACE, standalone-probe-verified) — the Vulkan "bindless by device address" became one shader-visible descriptor heap + descriptor tables on D3D12; the Vulkan backend is unchanged. (2) CreateSwapChainForHwnd requires the COMMAND QUEUE as pDevice, not the device. (3) D3D12 clip space is y-up: u_screen is (2/w, −2/h, −1, +1) and the mesh camera y-row is negated (documented in D3D12-NOTES.md). (4) this host's out-of-process translate-c crashes on d3d12.h — the COM declarations are hand-pinned in dx12.zig. (5) input→submit p99 on the new backend (5.8–6.0ms, n=19) is not yet at the Linux reference numbers (1.3–4.5ms); frame p99 1.44ms is at par. Not yet investigated; the overlay's photon estimate stays labelled as an estimate (no DXGI display-timing equivalent wired). (6) runtime dlopen'd grammar packs and fcitx5-style IME remain unverified on Windows (tree-sitter-c highlighting works — it is compiled in).

## 2026-09-09 — Search, resilience, and idle build elimination
- Phase: 6 — Goal: editor depth
- Did: added modal `:s`/`:%s` literal substitution with ranges, escaped
  separators, global replacement, one-transaction undo, and status feedback;
  added a non-modal `Ctrl+F` find bar with live match highlighting, count,
  next/previous navigation, and wraparound; made vertical movement retain a
  goal byte column across short lines; added kernel-validated session-lock
  re-take on file checks and buffer switch-in; moved picker scanning to a
  generation-tagged worker stream; negotiated incremental LSP changes with
  strict UTF-16 mapping and full-sync fallback; and skipped idle layout/batch
  builds with a complete pre-layout fingerprint. The idle audit caught and
  drove a fix for blink read timing and overlay curve-offset churn.
- Changed/deleted: modified `src/editor/modal.zig`, `src/editor/run.zig`,
  `src/editor/state.zig`, `src/editor/picker.zig`,
  `src/editor/persistence.zig`, `src/editor/buffers.zig`,
  `src/editor/find.zig`, `src/core/harness.zig`, `src/platform/sdl.zig`,
  `src/editor/extensions.zig`, `src/lsp/client.zig`, `src/lsp/protocol.zig`,
  `AGENTS.md`, `GOAL.md`, and `PROGRESS.md`; created `src/editor/find.zig`;
  no repository files deleted. The unrelated untracked `main.py` remains
  untouched.
- Verified: `zig build` passed; `zig build test --summary all` passed with
  **448/448 tests** and zero leaks; changed-file `zig fmt --check` passed
  (the documented pre-existing `gap_oracle.zig` newline wart was excluded).
  `./tools/lsp/test.sh` passed 15 configured servers, with the documented
  rust-analyzer shim failure and 3 unavailable-server skips. A real `:s`
  smoke saved lines 1–2 only with `explicit_saves=1`; a two-session lock
  smoke opened the second session read-only, killed the first owner, then
  saved accepted `XYZ` as `XYZbase`; picker capture showed its overlay and
  218/218 results; find-bar capture showed `/ aaa`, `1/2`, and the highlighted
  wrapped match. `NITRO_IDLE_AUDIT=1 ./zig-out/bin/nitro` ran for 10 seconds
  with zero incomplete-fingerprint warnings; normal idle reported
  `idle_frames=2174 skipped_builds=2174`, with settled CPU at 1.6–1.8%.
- Notes/deviations: `Ctrl+F` is exposed as `InputEvent.find_open`, including
  SDL and Lua binding tables. Up navigates to the previous find match because
  SDL does not distinguish Shift+Enter in the existing event model. The final
  idle audit is clean after evaluating blink visibility once per frame and
  drawing the self-reporting latency overlay last; capture runs still emit
  the pre-existing Vulkan present-layout validation warning while completing
  successfully.

## 2026-09-08 — Language catalog and browser provider login
- Phase: 5 — Goal: language support and user-friendly AI provider access
- Did: added optional tree-sitter highlighting/query loading for Python, JavaScript, Bash, Rust, Lua and Markdown; expanded standard capture-family mapping and host-side `eq?`/`any-of?` predicate evaluation; added browser PKCE login, refresh, status and logout for OpenRouter, ChatGPT Codex and Claude; routed ChatGPT through its Responses backend and Claude OAuth through its direct-inference headers.
- Changed/deleted: `src/editor/highlight.zig`, `src/editor/extensions.zig`, `src/editor/run.zig`, `src/extensions/languages.lua`, `install_arch_packages.sh`, `sidecar/src/auth.zig`, `sidecar/src/keys.zig`, `sidecar/src/provider.zig`, `sidecar/src/session.zig`, `sidecar/src/main.zig`, `src/ai/protocol.zig`, `src/main.zig`, `AGENTS.md`, `PROGRESS.md`.
- Verified: `zig build` passed; `zig build test --summary all` passed with 411/411 tests; `./zig-out/bin/nitro extensions` listed 20 languages; real `nitro run --frames 120 --file /tmp/nitro-language-smoke.lua --capture /tmp/nitro-language-smoke.png --capture-frame 60` rendered Lua highlighting and reported `resources=3/3`; `NITRO_AUTH_FILE=/tmp/nitro-auth-smoke.json ./zig-out/bin/nitro logout openrouter` created mode-600 storage and `nitro auth` reported all three providers signed out.
- Notes/deviations: live OAuth token exchange was not performed because it would use the user's provider accounts; callback contracts and token/store parsing are covered by unit tests. ChatGPT login requires its allowlisted localhost port 1455; OpenRouter and Claude use loopback callback ports. The GUI capture emitted pre-existing validation warnings because the capture path transitions a swapchain image without transfer-src usage; the process completed and rendered the requested frame.

## 2026-09-08 — Finished the interrupted extension and buffer session
- Phase: 5.5 — Goal: readable extensions, extension-owned language policy, and lossless file switching
- Did: completed the interrupted worktree rather than starting a second implementation. Fixed the
  stale one-argument `blinkVisible` test left after `caret_blink` became a setting, exposed that
  setting in `nitro extensions` and `EXTENDING.md`, and pinned idle scheduling to the nearest real
  deadline with a regression test. Re-exercised the shipped Lua surface (`editor.settings`,
  `editor.command`, `editor.bind`, `editor.on`, `editor.language`), the C extension's highlight
  package, and the buffer picker round trip that must retain an unsaved document.
- Changed/deleted: modified `src/editor/run.zig`, `src/main.zig`, `EXTENDING.md`, `AGENTS.md`,
  `GOAL.md`, and `PROGRESS.md`. No repository file was created or deleted; the unrelated untracked
  `main.py` remains untouched.
- Verified:
  - `zig build test --summary all` → **404/404 tests passed**; `zig build` and
    `zig build -Doptimize=ReleaseFast` exit 0; `zig fmt --check` on every changed Zig file and
    `git diff --check` pass.
  - With a scratch config and plugin, `nitro extensions` reported `caret_blink=false`,
    `font_size=18`, the `wrap document` command and its `Ctrl+Alt+W` bind, and an added Ruby language.
    A real-window scripted keypress ran that Lua command through the editor and an explicit save
    wrote `wrapped by extension`.
  - A captured real Vulkan frame of `nitro-lang-smoke.c` visibly rendered the comment, C
    types/keywords, function name, and number in distinct colours from
    `src/extensions/c/highlights.scm`.
  - The buffer smoke typed `X` into `a.txt`, opened `b.txt` through Ctrl+P, returned through
    Ctrl+Shift+B, and saved: disk ended as `a.txt = XAAA`, `b.txt = BBB`.
  - `./tools/lsp/test.sh` → **15 passed, 1 failed, 3 skipped**. The failure remains this host's
    rustup shim without the rust-analyzer component; zls, gopls and lua-language-server are not
    installed. Every installed configured server completed its real initialize/open/query/change/
    close path.
  - A 74-second interactive `caret_blink=false` run drew 20 frames, skipped 903 identical frames,
    and `ps` reported 1.0% of one core after settling. The temporary Hyprland routing rule was
    removed immediately after the smoke; `hyprctl configerrors` stayed clean.
- Notes/deviations: no roadmap checkbox changed — the requested extension, language and buffer goals
  were already checked by the interrupted session. This pass closed its compile break and supplied
  fresh end-to-end evidence.

## 2026-09-08 — Frame pacing: typing rendered 2200 fps, now 119
- Phase: 5.5 — Goal: reported by the user ("when i write a sentence it jumps to 90%")
- Did: skipping identical frames fixed the IDLE cost but nothing else — MAILBOX never blocks the
  presenter, so the moment anything animated (a moving caret, the blink, an insert expanding) the
  loop rendered as fast as the GPU allowed: **frame p50 0.45ms, ~2200 fps**, 18 frames for every one
  a 120Hz display can show. Drawn frames are now spaced one refresh period apart by `paceFrame`,
  which advances a running target and returns the wait that reaches it. Two things had to be right:
  the wait comes off that TARGET, not off the frame just finished (a frame's duration already
  contains the previous wait, so pacing against it alternates a full period with none and settles at
  twice the refresh rate — measured, before the fix); and the wait is a DEADLINE LOOP inside `pump`
  rather than one `SDL_WaitEventTimeout`, because the compositor posts an event after every present,
  so a single call returns immediately and paces nothing. The loop keeps waiting until the deadline
  unless the event produced an actual editor event, so real input still breaks out at once. A frame
  more than a period late re-bases instead of banking a debt of instant frames. Scripted and
  benchmark runs (`--frames N`) are not paced, so their throughput measurements are unchanged.
- Changed/deleted: modified `src/editor/run.zig` (`refreshPeriodNs`, `paceFrame`, the pacing target),
  `src/platform/sdl.zig` (deadline loop in `pump`), `AGENTS.md`, `GOAL.md`. Nothing created or
  deleted.
- Verified (exact):
  - Continuous typing of the same 176-character sentence: interactive **frame p50 8.37ms (119 fps)**
    against **0.45ms (2200 fps)** on the unpaced `--frames` path. 8.37ms is one 120Hz period.
  - p99 input→submit **0.82ms**, better than both the 2.89ms it measured with idle-skipping alone and
    the 3.96ms of the unpaced path: a submit no longer queues behind frames nobody will see. Well
    inside the <5ms contract.
  - Idle CPU 1.2% of one core over a 10s window (was 16.3% before any of this work).
  - `zig build test --summary all` → `403/403 tests passed`, no leaks, including a new test pinning
    `refreshPeriodNs` (120Hz → 8_333_333ns; 0/1/negative/2000Hz/NaN/inf → no pacing) and `paceFrame`
    across first frame, on-schedule, exactly-a-full-period, far-behind re-base, a 10Hz display
    clamped to the 16ms idle timeout, and the no-usable-period case.
  - A captured frame from a paced interactive session renders the typed text correctly and the
    matching Ctrl+S wrote `ABCDEFGHstart` to disk, so pacing did not cost input or drawing.
- Notes/deviations:
  - The first attempt paced off `frame_end - frame_start` and produced a clean-looking 8.19ms median
    that was actually a mix of ~0.5ms drawn frames and 16ms idle ones. Median frame time is a
    misleading statistic for a loop with two modes; the honest measurement was typing continuously so
    every frame is a drawn frame.
  - MAILBOX is kept. Pacing gives the frame rate FIFO would give without blocking in the presenter,
    and the deadline loop means input still wakes the editor immediately, which is the whole reason
    MAILBOX was chosen in the first place.

## 2026-09-08 — An idle editor stops drawing: 2720 fps down to the caret blink
- Phase: 5.5 — Goal: reported by the user ("1 editor uses 90% of gpu, is that normal?")
- Did: it was not normal. An untouched session rendered **2720 frames per second** on a 120Hz
  display (3000 frames in 1103ms, measured) — about 96% of that work thrown away by the compositor,
  with MAILBOX present mode never throttling it and nothing in the loop asking whether anything had
  changed. Now an interactive frame is drawn only when it would differ from what is already on
  screen: `Batcher.fingerprintExcluding` hashes everything emitted this frame and the loop compares
  it against the last frame actually drawn. When they match it skips the draw and `pump` blocks in
  `SDL_WaitEventTimeout(16ms)` rather than spinning. Hashing the DRAW INPUT instead of tracking
  which subsystem dirtied what means there is no signal to forget — anything visible is in the batch
  — and a hash mismatch can only cause an extra draw, never a stale screen. A resize, a device-loss
  recovery and the first frame force one through. Scripted/benchmark runs (`--frames N`) never idle,
  so every existing measurement and capture is unchanged. `run` reports `idle_frames=N`.
- Changed/deleted: modified `src/platform/sdl.zig` (event handling extracted to `handleEvent`, shared
  by a new blocking wait and the drain loop; `idle_wait_ms`), `src/ui/batcher.zig` (`mark`,
  `fingerprintExcluding`), `src/editor/run.zig`, `AGENTS.md`, `GOAL.md`. No files created or deleted.
- Verified (exact):
  - Before: 3000 frames in 1103 ms = 2720 fps with no input at all, on `vsync=120Hz`.
  - After: idle CPU **1.6% of one core** over a 10s window (0.16s), against **16.3%** for the same
    session with idling disabled (`--frames 100000`). Steady-state drawing is the caret blink's
    ~2/s. GPU busy percent could not be read directly on this machine (Intel Arc Pro 130T,
    `intel_gpu_top` not installed), so the evidence is the draw rate and CPU, not a GPU counter.
  - Latency did not regress — it improved, because the GPU is no longer saturated with discarded
    frames: p99 input→submit **2.89ms idling** vs **3.96ms always-drawing** on the same scripted
    typing, both inside the <5ms contract.
  - `zig build test --summary all` → `402/402 tests passed`, no leaks. A captured frame from an
    idling interactive session shows the typed text on screen, and a scripted type+save in an
    interactive (idling) session wrote the file, so input still flows and pixels still land.
- Notes/deviations:
  - The first attempt hashed the whole batch and barely helped (16.3% → 12.6%). The reason is worth
    remembering: the latency overlay prints `photonEstimateMs(..., acquire_wait_ns)`, which changes
    on every present — the HUD reports the cost of drawing, so drawing it changes it, and the editor
    stayed awake forever describing its own redraws. The overlay's emission is now bracketed by two
    `Batcher.mark()`s and excluded from the comparison, so it updates on frames that were drawn for
    some other reason and freezes when the screen is still. That is also the honest reading: it
    describes frames that are happening.
  - Not done, and tracked in GOAL.md: the ~62 wakeups/second still rebuild the display list and
    batch before discovering it is identical. That is the remaining 1.6%; skipping the build needs
    real dirty tracking, which is exactly the fragile thing this approach was chosen to avoid.

## 2026-09-08 — Buffers follow the file: external writes are adopted, not announced
- Phase: 5.5 — Goal: requested directly (external tools/LLMs rewrite files; the editor should just
  show the new content, no reload prompt)
- Did: the open file's identity is re-stat'd every 250ms off the hot path
  (`persistence.SourceStamp` — inode, size and mtime, because an atomic-replace save swaps the
  inode, so mtime alone would miss it). When it moves, `adoptExternalChange` reads the file and
  applies the difference; `changedRange` trims the common prefix and suffix (pulled back to UTF-8
  boundaries) so rewriting one function produces a transaction the size of that function. It goes
  through the command layer as ONE transaction, so there is no prompt AND no loss: `Ctrl+Z` restores
  the user's version and continues into their earlier history. Background buffers carry their stamp
  and adopt on switch-in. Our own saves re-stamp, so a save is never mistaken for someone else's
  write. A live staged or reviewed AI edit defers adoption and leaves the stamp alone so the next
  check retries — its hunks were computed against the old text. `Journal.rebase` moves the WAL's
  base hash to the adopted content through the worker request ring (`worker_base_hash` is
  worker-owned; writing it from the frame thread would be a data race), with `poll` retrying if the
  ring was full, so crash recovery after a reload recovers from what the file actually holds.
  `run --file` reports `external_reloads=N`, and the status bar says
  "file changed on disk — reloaded (Ctrl+Z restores your version)".
- Changed/deleted: modified `src/editor/persistence.zig`, `src/editor/run.zig`,
  `src/editor/buffers.zig`, `src/editor/highlight.zig`, `AGENTS.md`, `GOAL.md`, `EXTENDING.md`.
  No files created or deleted.
- Verified (exact):
  - `zig build test --summary all` → `402/402 tests passed`, no leaks. New tests: `changedRange`
    against append/prepend/middle/deletion/identical inputs plus the "aé" → "aè" case whose naive
    common prefix stops inside a two-byte codepoint; adoption applying, being undoable back to the
    exact local text, reporting `unchanged` for content the buffer already has, and `failed` for a
    file that vanished; and a parked buffer adopting a file rewritten while it was in the background
    with its local edit still one undo away.
  - Live: a 2500-frame session on `agent.py` while an outside process atomically replaced the file
    reported `external_reloads=1`, and the captured frame shows the agent's text in the document and
    the reload message in the status bar.
  - Round trip: `--script "type:LOCAL |wait:2000|C-z|wait:60|C-s|wait:200"` with an external
    overwrite mid-run gave `external_reloads=1 explicit_saves=1` and left `LOCAL original` on disk —
    the reload was adopted, one undo restored the local version, and saving afterwards worked, which
    is what proves the journal rebase did not break the write path.
  - Two real instances on one file: A (lock holder) typed and saved; B, which had opened the same
    file read-only, reported `external_reloads=1` without being touched. That is the reported
    scenario end to end.
- Notes/deviations:
  - Deliberate deviation from "discard local changes": the reload IS immediate and unconditional, as
    asked, but it is applied as a transaction rather than a raw buffer swap. Same fluency, and the
    replaced text is one keystroke away instead of gone. Nothing about it asks the user anything.
  - Found and fixed a pre-existing leak this exercised: `Highlighter.destroy` freed `unsent_seed` and
    drained results but never drained the REQUEST ring, so a queued full-reparse request's seed
    leaked whenever the editor shut down with one pending (opening a file then quitting, for
    instance). It now frees them after joining the worker.
  - Detection is a 250ms stat rather than inotify. inotify would need a directory watch with
    basename filtering to survive the atomic renames that saves are made of; one stat on a timer is
    invisible in the frame budget and correct across renames by construction. Worth revisiting if
    the watched set ever grows past a handful of paths.

## 2026-09-08 — A file open in another nitro opens read-only instead of killing the editor
- Phase: 5.5 — Goal: reported by the user
- Did: `Journal.create` refused a file whose session lock another nitro process holds, and both
  callers used `try`, so the raw `error.WouldBlock` escaped. At startup that meant
  `nitro run --file main.py` built the whole GPU stack and then exited with `error: WouldBlock` and
  no window; picking an already-open file from the picker propagated the same error out of the frame
  loop and **killed a running session, losing every unsaved buffer**. Reading a file never needed the
  lock — only the write-ahead save protocol does. So: `acquireSessionLock`'s errno-flavoured
  `WouldBlock` is mapped to `error.AlreadyOpenElsewhere` at the `Journal.create` boundary, both open
  paths catch exactly that and open the file with no journal, and a new per-buffer `read_only` flag
  (parked and restored with the rest of the buffer's state) drives what the user is told: a startup
  line on stderr, a status message on switch, `[read-only: open elsewhere]` in the status bar, and
  `read-only` in the buffer list. A save attempt now says "another nitro session owns this file —
  close it there to save here" rather than the generic no-path message, and the file is not written.
  A read-only buffer's edits also count as modified again, so quitting still warns about them.
- Changed/deleted: modified `src/editor/persistence.zig`, `src/editor/buffers.zig`,
  `src/editor/run.zig`, `EXTENDING.md`, `GOAL.md`. No files created or deleted.
- Verified (exact):
  - `zig build test --summary all` → `399/399 tests passed`, including a new run test that holds the
    lock with a real second `Journal` and asserts the locked file still opens with its true contents,
    with `journal == null` and `read_only` set, and that the flag parks and restores across switches;
    a new `formatStatusLeft` test for the read-only and read-only+modified markers; and the
    persistence lock test updated to expect `error.AlreadyOpenElsewhere`.
  - Reproduced both failures before the fix with `flock -x 9 … 9>FILE.nitro-lock`: startup printed
    `error: WouldBlock`, and the mid-session picker switch printed the same and exited.
  - After: startup prints `nitro: locked.py is open in another nitro session — opened read-only` and
    runs; the picker switch opens `beta.txt` (content shown), typing `Z` and pressing Ctrl+S leaves
    `beta.txt` byte-identical on disk, and a captured frame shows the status bar reading
    `another nitro session owns this file — close it there to save here`.
- Notes/deviations:
  - The captured frame is what caught the real bug in the first fix: a SECOND, unconditional
    `status_message = "this buffer has no file path"` further down the same frame overwrote the
    correct message. The duplicate is gone; that reason is now stated in exactly one place.
  - Not done, and tracked in GOAL.md: re-taking the lock once the other session exits. It requires
    re-reading the file, which would silently overwrite whatever that session wrote, so it needs a
    reload prompt first. Today the read-only view lasts until nitro restarts.

## 2026-09-08 — REVISION: extensibility is a shipped API, not a deferred phase
- Phase: 5.5 — Goal: requested directly
- Rationale: GOAL.md's non-goals said "extensibility comes after the core experience is unmatched".
  The user asked for a plugin system for language servers, settings and commands, and asked that
  adding commands and keybinds be easy and encouraged. Shipping it now is a deliberate reversal of
  the ordering, not of the non-goal itself: the marketplace half — discovery, distribution,
  third-party sandboxing, versioning — stays out, and the extension surface is one local Lua file
  the user writes themselves.
- Changed: GOAL.md non-goals line marked `(REVISED 2026-09-08 — see PROGRESS.md)`.

## 2026-09-08 — Extension API, buffer list, more modal editing, and a tested language-server set
- Phase: 5.5 — Goal: requested directly (plugin system, buffer list, vim keys, tested LSPs)
- Did:
  - **Extensions.** `src/editor/extensions.zig` embeds one Lua 5.4 state whose whole public surface
    is `src/editor/extensions.lua`: `editor.settings`, `editor.command`, `editor.bind`, `editor.on`
    and `editor.language`. Names are nitro's own — no `BufWritePost`, no autocmd vocabulary.
    Callbacks return requested actions (`insert`, `replace`, `notify`, `run`) which the runner
    applies through the command layer, so an extension edit is undoable and UTF-8-checked. Every
    entry point runs under `nitro_lua_call` (`src/editor/lua_budget.c`), a count hook that errors
    out of a runaway callback instead of hanging the editor. `~/.config/nitro/init.lua` plus its
    `plugins/` directory are the only code loaded; a project directory never executes anything.
    Extension commands appear in the palette and on the `:` line beside the built-ins.
  - **Language packages.** `src/extensions/languages.lua` carries 19 language/server entries and
    `src/extensions/c/highlights.scm` the C highlight query the core used to embed; `editor.language`
    can point a language at a tree-sitter grammar `.so` plus its own query, so highlighting is now
    configuration with a core engine rather than a hard-coded language.
  - **Buffers.** `src/editor/buffers.zig` keeps every opened file's `EditorState`, highlighter,
    journal and modified flag. Opening a file swaps those wholesale instead of refusing the switch,
    so unsaved work survives. `Ctrl+Shift+B`, `:buffers`/`:ls` and `:bn`/`:bp` reach the list;
    quitting warns while any buffer is modified.
  - **Language servers.** Spawned per opened file from the language table, re-pointed with
    didClose/didOpen when the new file uses the same server command (`serverServes`) and only
    restarted otherwise. The client now declares real capabilities, answers `workspace/configuration`
    with `{}` per item, answers `window/workDoneProgress/create`, sends `shutdown`/`exit` before
    teardown, inherits the environment, and keeps server stderr out of the editor's terminal.
    A server that dies names itself once and points at `nitro lsp-check`; editing continues.
  - **Modal editing.** Text objects (`iw`/`aw`/`i(`/`a{`/`i"`…, so `ciw`, `daw`, `di(` work) with
    counts that multiply an operator count; `f`/`F`/`t`/`T` with `;`/`,`; `r`; `s`/`S`/`X`; `/` and
    `?` search with `n`/`N` and `*`/`#`; `J`; `%`; `Ctrl+R` redo; `:w!`/`:wq!`/`:x!`/`:write`.
  - **Tooling.** `nitro extensions` prints what a config actually loaded and names every keybind it
    had to reject; `nitro lsp-check PATH [diagnostics|hover]` drives one real server through the
    editor's own client; `tools/lsp/test.sh` runs the whole matrix; `tools/lsp/install.sh` installs
    the pinned npm set; `install_arch_packages.sh --with-lsp` installs the distro half.
- Changed/deleted: created `EXTENDING.md`, `src/editor/extensions.zig`, `src/editor/extensions.lua`,
  `src/editor/lua_budget.c`, `src/editor/buffers.zig`, `src/lsp/check.zig`, `src/extensions/`
  (`languages.lua`, `c/init.lua`, `c/highlights.scm`), `tools/lsp/` (`package.json`,
  `package-lock.json`, `install.sh`, `test.sh`, 19 fixtures). Modified `build.zig`,
  `install_arch_packages.sh`, `AGENTS.md`, `GOAL.md`, `src/main.zig`, `src/core/harness.zig`,
  `src/editor/{run,modal,highlight,palette,picker,root}.zig`, `src/lsp/{client,protocol}.zig`,
  `src/platform/sdl.zig`. Nothing deleted.
- Verified (exact):
  - `zig build test --summary all` → `397/397 tests passed` (369 editor + 28 sidecar), including new
    tests for buffer switching preserving dirty text/cursor/undo/disk contents, text objects and
    counts, search and find operators, extension commands editing through undo, a Lua instruction
    budget, keybind precedence by mode and declaration order, and the server-reuse decision.
  - `zig build -Doptimize=ReleaseFast` → exit 0; `zig fmt --check` clean on every file touched.
  - `./tools/lsp/test.sh` → **15 passed, 1 failed, 3 skipped**. Passing, each spawn → initialize →
    didOpen → real diagnostics → edit → diagnostics cleared → close: python, typescript,
    typescriptreact, javascript, javascriptreact, json, jsonc, css, scss, less, yaml, c, cpp; hover:
    html, shellscript. Skipped because not installed here: zls, gopls, lua-language-server. Failing:
    rust-analyzer — this machine's `~/.cargo/bin/rust-analyzer` is a rustup shim for a component that
    is not installed (`Unknown binary 'rust-analyzer' in official toolchain`), so the server exits at
    startup. That is an environment fault the runner is right to report, and the editor survives it.
  - Real-window smokes on this Hyprland session: `run --vim --frames 60 --file vim.txt --save-frame 40
    --script "type:ciw|type:bye|escape|type:j|type:f,|type:di(|wait:5"` turned
    `hello world` / `keep(this, line)` into `bye world` / `keep()` on disk. A 90-frame run typing `X`
    into `alpha.txt`, switching to `beta.txt` through Ctrl+P, returning through Ctrl+Shift+B and
    saving wrote `XAAA` with `beta.txt` untouched — the unsaved edit survived the round trip.
    With a scratch `XDG_CONFIG_HOME`, a config defining a command, binding `Ctrl+Alt+W` to it and
    requiring a `plugins/greet.lua` package loaded, and the scripted chord ran the command
    (`nitro extension: wrapped`).
- Notes/deviations:
  - The empty `capabilities` object was why css/scss/less/typescript/javascript published no
    diagnostics at all: servers gate features on what the client declares. Declaring the real set is
    what turned those five from FAIL to PASS.
  - Replying `null` to `workspace/configuration` crashed vscode-css-language-server inside its lint
    settings (`Cannot read properties of null (reading 'validProperties')`). An empty object per item
    is the compatible reply and is what the client sends now.
  - bash-language-server lints only through `shellcheck`; without it, it publishes an empty
    diagnostics array. The runner holds it to hover in that case and `--with-lsp` installs shellcheck.
  - `typescript` had to be pinned to 5.9.3: 7.0.2 no longer ships the `tsserver` build
    typescript-language-server 6.0.0 expects, and the bundle test is what caught it.
  - `--script` keys now resolve through the user's keybind table before the built-in map, so a
    scripted run exercises the same path a real keypress takes.

## 2026-09-08 — Keep Vim visual caret modal
- Phase: 6 — Goal: Non-modal selection: Shift+arrows, and mouse click/drag
- Did: fixed block-caret classification so Vim normal, visual, and visual-line modes use character-width block carets; only insert and command-line modes use thin carets. Added a regression test.
- Changed/deleted: modified `src/editor/run.zig` and `PROGRESS.md`. No files created or deleted.
- Verified: `zig fmt --check src/editor/run.zig src/platform/sdl.zig` → pass; `zig build -Doptimize=ReleaseFast` → exit 0; `zig build test --summary all` → editor tests 361/361 pass, sidecar tests 23/28 pass with 5 localhost fake-server bind failures (`unexpected errno: 1`) imposed by this sandbox.
- Notes/deviations: mouse drag intentionally enters Vim visual mode; modal navigation remains active and now matches the caret shape.

## 2026-09-07 — Harden mouse event delivery
- Phase: 6 — Goal: Non-modal selection: Shift+arrows, and mouse click/drag
- Did: made button classification derive from SDL's event type, guarded the drawable/window DPI scale against transient zero or non-finite values, and added a polled SDL left-button fallback that synthesizes missing transitions and held-drag motion once per pump.
- Changed/deleted: modified `src/platform/sdl.zig` and `src/editor/run.zig`. No files created or deleted.
- Verified: `zig fmt --check src/platform/sdl.zig src/editor/run.zig` → pass; `zig build -Doptimize=ReleaseFast` → exit 0. The compositor was still unavailable for a live pointer smoke (`hyprctl eval` socket timeout), so this hardening is compile-verified but not visually exercised on this host.
- Notes/deviations: normal SDL events remain the primary path; polling only emits a transition when its state differs from the event-updated state, and refreshes motion while the left button is held.

## 2026-09-07 — Mouse editing and smooth wheel scrolling
- Phase: 6 — Goal: Non-modal selection: Shift+arrows, and mouse click/drag
- Did: added typed SDL mouse button, drag-motion, and normalized wheel events; left-click maps drawable coordinates back to UTF-8-safe document offsets, drag selection uses the existing `EditorState.selection_anchor`, and Vim drags promote the modal engine to visual mode. Shift+arrows/Home/End extend selections, plain navigation clears them, and typing/Backspace/Delete replace or remove a selection as one command-layer transaction. Wheel/trackpad deltas now target fractional document pixels and are rendered by the existing critically damped scroll spring until the next caret action resumes follow.
- Changed/deleted: modified `src/core/harness.zig`, `src/editor/state.zig`, `src/editor/run.zig`, `src/platform/sdl.zig`, `AGENTS.md`, `GOAL.md`, and `PROGRESS.md`. No files created or deleted.
- Verified: `zig fmt --check src/core/harness.zig src/editor/state.zig src/editor/run.zig src/platform/sdl.zig` → pass; `zig build` and `zig build -Doptimize=ReleaseFast` → exit 0; source test binary in `zig build test --summary all` → 360/360 pass, including selection replacement/deletion, mouse hit-test, and fractional wheel-target tests. The separate sidecar test binary remains 23/28 because its five localhost fake-server tests fail to bind with `unexpected errno: 1` in this sandbox. `./zig-out/bin/nitro replay 7 200` and `./zig-out/bin/nitro stream` → exit 0 with deterministic replay and animation invariants green; `git diff --check` → pass.
- Notes/deviations: a real SDL/Vulkan window smoke could not be launched because `hyprctl eval` returned `Couldn't set socket timeout (2)` on this session, so no compositor-routed visual capture was claimed. The editor binary remains platform-agnostic; mouse events are intercepted by the interactive runner and never alter headless replay hashes.

## 2026-09-07 — Missing-file open and Vim block caret
- Phase: 5.5 — Goal: editor essentials
- Did: changed file-backed startup so an absent source is created exclusively as an empty regular file, then follows the existing load, journal, save, and LSP initialization path. Added a persistence regression test. The existing `--vim` modal mode now draws a block caret using the current codepoint's glyph advance in normal mode, including a space-width block at line end; insert and ordinary modes retain the thin caret.
- Changed/deleted: modified `src/editor/persistence.zig`, `src/editor/run.zig`, and `PROGRESS.md`. No repository files created or deleted; the existing untracked `main.py` was left untouched.
- Verified: `zig build test --summary all` → 384/384 pass; `zig build` and `zig build -Doptimize=ReleaseFast` exit 0; `zig fmt --check src/editor/persistence.zig src/editor/run.zig` passes. A 120-frame `--vim --file /tmp/nitro-missing-vim.py` smoke with `type:iabc|escape|wait:20` created the previously absent file, wrote 3 bytes, and the captured frame visibly showed `NORMAL` with a filled block caret. A 600-frame ReleaseFast Vim smoke measured frame p50=0.39ms, p99=2.45ms, max=2.56ms, input-process→submit p99=43.94ms over 5 samples; `resources=3/3`, validation-silent.
- Notes/deviations: concurrent creation retries the no-symlink regular-file opener on `PathAlreadyExists`; missing parent directories still fail normally. No roadmap checkbox changed because this closes editor behavior rather than a new Phase 5 item.

## 2026-09-07 — Multi-cursor editing on rope anchors
- Phase: 5 — Goal: Multi-cursor on rope snapshots
- Did: added right-gravity rope anchors for a primary cursor plus secondary cursors; Ctrl+Alt+Up/Down adds an adjacent-line cursor at the same byte column and Ctrl+Alt+Backspace removes the newest secondary cursor. Typing, deletion, newline, movement and Home/End operate on every cursor as one descending-offset transaction, with anchor-safe undo/redo and UTF-8 boundary preservation. The harness exposes arena-owned display cursor points, and the renderer draws committed-document secondary carets without changing the animated primary caret or IME anchor.
- Changed/deleted: modified `src/editor/state.zig`, `src/core/harness.zig`, `src/platform/sdl.zig`, `src/editor/run.zig`, `GOAL.md`, `AGENTS.md`, and `PROGRESS.md`. No files created or deleted.
- Verified: `zig build test --summary all` → 382/382 pass; `zig build` and `zig build -Doptimize=ReleaseFast` exit 0; `zig fmt --check src/editor/state.zig src/core/harness.zig src/platform/sdl.zig src/editor/run.zig` passes. A 600-frame ReleaseFast GPU smoke using scripted multi-cursor insertion measured frame p50=0.45ms, p99=1.62ms, max=1.75ms, input-process→submit p99=1.70ms over 120 input samples; `resources=3/3`, validation-silent, and the captured settled frame visibly showed `aX` and `bX` with a caret after each.
- Notes/deviations: the legacy primary `cursor` cache and seam contract remain for existing staging, modal, ghost and persistence callers; secondary display points are omitted from the existing replay hash so single-cursor fingerprints stay stable. Secondary carets are suppressed during staged, ghost and review previews because those presentation documents have different line maps.

## 2026-09-06 — Write down what is left
- Phase: bookkeeping — Goal: enumerate open work so the next session starts from a list, not a read
- Did: turned this session's scattered "not done, and here is why" notes into two checklists in
  GOAL.md. **Phase 6 — Editor depth** is the work a user would actually hit, each line carrying the
  reason it was left: no search/replace at all (the largest single gap — there is currently no way
  to find text); no non-modal selection, though `EditorState.selection_anchor` already exists and
  nothing outside visual mode reads it; no goal column across vertical movement; no visual block
  mode (it needs a rectangular selection, a different shape from the single byte range multi-cursor
  will also use); one buffer at a time, since the picker replaces the document in place; no
  spawn-on-open for a language server when the session started without one (re-pointing a live one
  works); a synchronous picker scan capped at 20000 files; full-document didChange; MethodNotFound
  for server→client LSP requests; a selection cleared by every transaction; no Ctrl+R; and
  grid-fitting, which stays deliberately absent behind the measured `--text-sharpen` lever.
  **Verification debt** lists what is claimed but unproven on this host: the RADV half of the
  risk-#5 driver matrix, display-side HDR, X11 presentation timing, a live IME daemon, Ctrl+E
  against a real model backend, and — newly possible now that `--capture` exists — a golden-frame
  visual regression in the test suite, which nothing uses yet.
  Also rewrote the Current Status blockers bullet, which still listed the DebugAllocator leak and
  said nothing about the two bugs closed with it.
- Changed/deleted: modified GOAL.md, PROGRESS.md. No code.
- Verified: `zig build test --summary all` 379/379, replay hashes unchanged. No code changed, so
  this is a consistency check rather than evidence of anything new.
- Notes/deviations:
  1. The two Phase 5 roadmap items (multi-cursor on rope snapshots, the agent workspace view) are
     untouched and still the top of the list; Phase 6 is deliberately BELOW them, because it is
     depth on an editor whose frontier work is what the project is actually for.
  2. Nothing in either list is blocked. Every item is a decision that was made for a stated reason,
     not something waiting on an answer.

## 2026-09-06 — Closing the three deferrals: visual mode, LSP follow, measured sharpening
- Phase: 5.5 — Goal: implement the three things the previous entries shipped as deliberate gaps
- Did: the previous three entries each ended with a documented deferral. All three were then asked
  for directly, so all three are now implemented.
  1. **Visual mode, on a real selection model.** `EditorState.selection_anchor` is a single byte
     offset; `applyTransaction` clears it, which is what lets it be a plain offset rather than a
     rope anchor — a visual selection does not survive the edit it describes. `DisplayList` carries
     the normalized range and, new alongside it, `line_offsets`, so the view can map a byte range
     onto the rows it draws (multi-cursor will want the same mapping). `modal.zig` gains `visual`
     and `visual_line` modes: `v`/`V` enter (and toggle off), motions extend, `d`/`c`/`y`/`x`
     consume the selection, Escape drops it. The engine owns no selection state — it emits
     `select_anchor`/`select_clear` and the runner applies them, so there is exactly one place the
     selection lives. The view highlights `Modal.highlightRange`, which is the same function the
     operators use: vim's visual range includes the character under the cursor, and an earlier
     version drew the raw anchor↔cursor span, which showed one character less than `d` removed.
  2. **The language server follows the file.** `Client.closeDocument` (a new `did_close` outbound
     and `textDocument/didClose` on the wire) and `Client.setDocument` re-point a live client:
     close the old document, swap uri and language id, `openDocument` the new text. Held
     diagnostics are dropped at the swap rather than left to expire, since the version guard in
     `poll` only helps for servers that stamp a version. Switching to a file the running server
     does not handle closes the document and leaves the client idle instead of feeding clangd a
     .zig file; switching back re-opens.
  3. **Measured coverage sharpening.** `quad_text.frag` bends coverage through
     `a² / (a² + (1-a)²)`, an S fixed at 0, ½ and 1, blended by `--text-sharpen K`. The dial rides
     in the previously unused `output.y` push constant slot: no new bytes, no specialization
     constant, no pipeline rebuild.
  Two bugs fell out of doing (2) properly, both older than this session:
  - `fileUriFor` sliced the raw `getcwd` result at its returned length, which INCLUDES the NUL
    terminator. Every relative `--file` produced `file:///path\x00/name.c`; clangd logged "Failed
    to find compilation database" and "Could not build CompilerInvocation" and never produced a
    single diagnostic. Diagnostics for relatively-named files have never worked until now.
  - `Client.init` duplicates the uri it is given, and the setup path never freed its own copy.
    That is the "pre-existing DebugAllocator leak on `run --file`" this log has carried since
    Phase 3. Now zero leak reports.
- Changed/deleted: modified src/editor/modal.zig, src/editor/state.zig, src/core/harness.zig,
  src/editor/run.zig, src/lsp/client.zig, src/gpu/vulkan.zig, src/gpu/shaders/quad_text.frag(.spv),
  src/main.zig, AGENTS.md, GOAL.md, PROGRESS.md. No files created or deleted.
- Verified: `zig build test --summary all` green, 379/379 (+8: five visual-mode tests written
  against plain strings, three LSP re-point tests against the fake server — didClose then didOpen
  with the new uri, diagnostics dropped on re-point, and closing a never-opened document being a
  no-op rather than a crash).
  Sharpening was chosen by measurement, not taste. Rendering "the quick brown fox jumps over" at
  em 20 and measuring what share of the line's ink lands in half-covered fringe pixels rather than
  solid ones:
      FreeType (hinted)  fringe 0.409  solid 0.579
      K=0 (exact area)   fringe 0.470  solid 0.523
      K=0.3              fringe 0.417  solid 0.575
      K=0.5              fringe 0.399  solid 0.590
      K=1.0              fringe 0.293  solid 0.691
  0.4 interpolates onto FreeType's balance and is the default; higher is harder than hinted text,
  which is a different lie, and K=0 restores exact area.
  On-device: `--vim --script "type:V|type:j|type:d"` on a four-line file left exactly lines 3-4;
  `type:v|type:l|type:l|type:c|type:XY` turned "alpha" into "XYha"; a captured frame shows the
  highlight covering "second" — six characters, inclusive of the one under the cursor, which is
  exactly what `d` would take. With a real clangd, `--file broken.c` then Ctrl+P to clean.c logged
  `didOpen(broken.c) → didClose → didOpen(clean.c) version 2`, clangd actually built both files
  (it could not before the NUL fix), and `lsp_diag_spans` went 1 → 0 with 118 frames of
  diagnostics rendered before the switch. Zero DebugAllocator leak reports.
  Regressions: replay hashes UNCHANGED both seeds, stream/collapse/morph invariants pass, Debug
  editor smoke emitted no validation diagnostics, `nitro graph` renders, and ReleaseFast
  900-frame zoom-2.75 typing over a full 120-sample window measured frame p99 0.46ms and
  input-process→submit p99 0.48ms.
- Notes/deviations:
  1. Visual block mode (`Ctrl+V`) is not implemented — it needs a rectangular selection, which is a
     different shape from the single range everything here (and multi-cursor) is built on.
  2. The selection is cleared by ANY transaction, including undo. That is deliberate and is what
     keeps a plain offset honest; a selection that survives edits needs rope anchors, which
     decision #17 already provides for when something needs them.
  3. Re-pointing does not spawn a server when the session started without one (opening a .c file
     from a .zig session gets no diagnostics until restart). Spawning mid-session is a bigger
     change than re-pointing and belongs with multi-file sessions.

## 2026-09-06 — Vim-style modal editing
- Phase: 5.5 — Goal: modal editing (user request)
- Did: added `src/editor/modal.zig`, a pure state machine: keys in, `Effect`s out, no rope access.
  Normal, insert and command-line modes; motions `h j k l w b e 0 ^ $ gg G` with counts; `d`/`c`/`y`
  over those motions and their doubled line forms; `x D C Y`; `p`/`P` through one unnamed register
  that records whether it holds whole lines; `i a I A o O`; `u`; and `:w`, `:q`, `:wq`/`:x`, `:q!`.
  The runner applies each effect through the command layer (decision #15), so every modal edit is
  one undoable transaction, and `:w`/`:q` reach the SAME save and close paths Ctrl+S and the window
  close button do — `:q!` arms the existing close-confirm generation rather than adding a second
  way to discard work. Enabled by `--vim` or the palette's "toggle modal editing"; the status bar
  shows the mode, and a `:` line displaces the file name while it is being typed.
  Also fixed: opening a file left the cursor at the END of the buffer (a seed `insertText` leaves it
  past what it inserted, which is right for typing and wrong for opening). It starts at the top now.
- Changed/deleted: created src/editor/modal.zig; modified src/editor/run.zig, src/editor/root.zig,
  src/main.zig, AGENTS.md, GOAL.md, PROGRESS.md.
- Verified: `zig build test --summary all` green, 371/371 (+14 modal tests, all written against
  plain strings). On-device with the new scripted driver: `run --vim --file f --script
  "type:j|type:w|type:dw|type:o|type:inserted!|escape"` on a four-line file produced exactly what
  vim produces — `second line here` became `second here` and `inserted!` opened as a new line below
  it. `type:yy|type:j|type:p` duplicated the first line after the second, and the captured frame
  shows `:w` in the status bar with `COMMAND  Ln 4, Col 1  (6 lines)`. `type:dd|type::|type:w|enter`
  reported `explicit_saves=1`, left the file holding the post-delete text, and left no WAL — the
  full durability protocol, not a shortcut. Regressions: replay hashes UNCHANGED both seeds,
  morph/ghost invariants pass, Debug editor smoke validation-silent, `nitro graph` renders (54 nodes
  now), ReleaseFast 900-frame zoom-2.75 typing over a full 120-sample window measured
  input-process→submit p99 1.34/1.52ms and frame p99 1.46/2.64ms — inside the contract.
- Notes/deviations:
  1. **Visual mode is not implemented.** A selection is a view concept this editor does not have,
     and building a half-working `v` that cannot highlight what it covers would be worse than not
     having it. It belongs with multi-cursor, which is the next roadmap item and brings the same
     machinery.
  2. Normal-mode keys arrive as `insert_text` events, so the document is re-read once per key byte
     (a motion does not change it; an operator does, and the next key must see the result). One
     allocation per normal-mode keypress, on the input path, never the frame path.
  3. `Ctrl+R` is not bound to redo; the existing Ctrl+Shift+Z / Ctrl+Y bindings still are.

## 2026-09-06 — Editor essentials: status bar, fuzzy picker, command palette, cursor up/down
- Phase: 5.5 — Goal: basic editor features (user request)
- Did: the editor had no vertical cursor movement, no indication of what was open or whether it was
  saved, and no way to reach a file or a command by name. Added, in dependency order:
  `EditorState.moveCursorLine` (arrow Up/Down, byte column preserved, 4KB window scans so a
  keypress costs a line rather than a file); a bottom status bar (file, `[modified]` in a colour
  that is hard to miss, cursor line/column, line count, font size, mode); `editor/fuzzy.zig`,
  subsequence matching with fzf-style bonuses — boundary, camelCase, consecutive, exact case,
  a basename preference, and a length penalty charged on the full path so a buried file cannot tie
  with the same name at the root; `editor/picker.zig`, one overlay widget (query, ranking,
  selection, scrolling window, no drawing) that both pickers use; Ctrl+P over a cached recursive
  scan; and M-x over `editor/palette.zig`, a plain table of named commands with their bindings.
  Accepting a file swaps the buffer in ONE transaction, rebinds the journal, and refuses while
  there are unsaved changes rather than discarding them.
- Changed/deleted: created src/editor/fuzzy.zig, src/editor/picker.zig, src/editor/palette.zig;
  modified src/editor/run.zig, src/editor/state.zig, src/core/harness.zig, src/platform/sdl.zig,
  src/editor/root.zig, src/main.zig.
- Verified: 357/357 tests. Captured frames confirm each: `C-p|type:ve.c` shows 17/177 matches, all
  `vendor/**/*.c`; `C-p|type:runzig` puts `src/editor/run.zig` first of 5/177; `M-x|type:font` shows
  3/11 commands with `Ctrl+0`/`Ctrl+=`/`Ctrl+-` right-aligned; and `C-p|type:buildzigzon|enter`
  opened build.zig.zon with the status bar reading `build.zig.zon  Ln 1, Col 1  (14 lines)  20px`.
  Replay hashes unchanged; stream/collapse advance numbers moved (a different font at a different
  em) while every invariant they assert — nonmonotonic=0, vshift=0, static_match, arena_growth=0 —
  held.
- Notes/deviations:
  1. Opening a file tears the language server down rather than re-pointing it: its document URI is
     fixed when the client is constructed, so keeping it would publish the old file's diagnostics
     over the new file's text. Losing diagnostics on a switch is a visible gap; showing wrong ones
     is a lie. Re-attaching belongs with real multi-file sessions.
  2. The file scan is synchronous and cached for the session. 177 files here is instant; a large
     tree would want it on a worker, and `picker.max_files` caps it at 20000 meanwhile.

## 2026-09-06 — Blurry text: font size meant ascent−descent, not em
- Phase: 5.5 — Goal: fix text rendering (user report: "the font was very blurry and not crisp")
- Did: root-caused the report rather than guessing at it. `font_px` was passed to
  `stbtt_ScaleForPixelHeight`, which maps the ascent−descent span to that many pixels; every other
  program means the EM by "font size". Asking for 20 rendered JetBrains Mono at em 15.2px and
  DejaVu Sans at 17.2px — about a quarter smaller than the number said. Small unhinted text has
  thin stems that land on fractional pixel positions, so the strokes smeared over three partially
  covered pixels. Switched to `ScaleForMappingEmToPixels`, moved line height 1.4→1.5 em and the
  baseline 1.1→1.15 em so the taller face's ascender and descender fit the line box, and replaced
  the single hard-coded DejaVu **Sans** path (a proportional UI face, in a code editor) with a
  monospace candidate list. Added Ctrl+= / Ctrl+- / Ctrl+0.
  To see the problem at all, added `--capture PATH [--capture-frame N]`: the presented frame read
  back out of the swapchain image and written as a PNG (`src/gpu/capture.zig`, a stored-deflate
  encoder with no dependency). Previously the only way to see a frame was a compositor screenshot
  of a window someone could look at; this works for a window nobody can see, which is the only kind
  an agent smoke produces.
- Changed/deleted: created src/gpu/capture.zig; modified src/text/outline.zig, src/editor/run.zig,
  src/gpu/vulkan.zig, src/gpu/root.zig, src/core/harness.zig, src/platform/sdl.zig, src/main.zig.
- Verified: measured, not eyeballed. One stem across "render", captured at 20px:
  before `18 49 163 95 18` (one solid pixel, one partial); after `18 144 163 103 18`; FreeType
  rendering the same face at the same size for reference, `18 25 156 148 26`. 340/340 tests green
  (the layout tests' expectations moved with the metrics and now also assert the line box contains
  the face). Replay hashes unchanged.
- Notes/deviations:
  1. The compositor was ruled out first: Hyprland blur is disabled and both opacity settings are
     1.0 on this host, so the softness was ours.
  2. Not done, and worth knowing: there is still no grid-fitting or hinting, by design — the
     analytic path's whole point is exact outlines at fractional positions. At small sizes that
     costs some crispness against a hinted renderer. Stem darkening on coverage is the lever if it
     ever matters, and it is a shader constant, not an architecture change.

## 2026-09-06 — 3D capability: reverse-Z depth pass, camera math, codebase-graph view
- Phase: 5 — Goal: 3D capability: depth-tested pipeline + camera; demo 3D codebase-graph view
- Did: added a depth-tested pass as an ADDED pipeline, which is what decision #4 predicted it had to
  be. Four parts. (1) `core/math.zig`: Vec3, column-major Mat4 laid out exactly like a GLSL mat4,
  `lookAt`, `perspectiveReverseZ` (infinite far plane, Vulkan y-down clip), an orbit `Camera` and
  `projectToScreen` — headless and unit-tested, and used by BOTH the GPU matrix and the CPU label
  projection so a label cannot drift off its node. (2) `ui/mesh.zig`: the 3D counterpart of the quad
  batcher, with its own frozen 20-byte vertex (pos f32x3, snorm8x4 normal, unorm8x4 sRGB colour) and
  box/beam/quad builders. Scalar members, not a `vec3`, because a vec3 in a std430 struct pads to 16
  and the strides would silently disagree — `spirv-dis` confirms ArrayStride 20 on both sides.
  (3) The renderer: `Options.depth` (off for the editor), per-frame-slot depth attachments,
  `pickDepthFormat`, a mesh pipeline (reverse-Z GREATER, depth write, back faces culled,
  `VK_FRONT_FACE_CLOCKWISE`) with its own smaller pipeline layout, `uploadMesh`, and
  `drawScene(scene, batch, clear)` — `draw` is now `drawScene(null, …)`. A scene renders pass 1 with
  colour+depth CLEAR and pass 2 (the existing 2D pass) with loadOp LOAD; with no scene the frame is
  byte-for-byte the single pass it always was. Mesh vertices are pulled by device address in
  mesh.vert (no vertex input state); only indices are bound. (4) `editor/graph.zig` + `nitro graph`:
  scans the source tree, links files by their own `@import`/`#include` graph, lays them out with a
  fixed-iteration 3D force solve seeded from a Fibonacci sphere (no RNG anywhere — sorted paths,
  fixed iterations, so the same tree always renders the same shape), builds a box per file sized by
  log file size and a beam per import, and orbits a camera around it with file-name labels drawn
  through the ordinary analytic text path on top. Also added an occlusion query around the depth
  draw: `depth_samples_passed=N/frame(precise,n=…)` is fence-collected evidence that geometry
  actually rasterized and passed the depth test.
- Changed/deleted: created src/core/math.zig, src/ui/mesh.zig, src/editor/graph.zig,
  src/gpu/shaders/mesh.vert(.spv), src/gpu/shaders/mesh.frag(.spv); modified src/gpu/vulkan.zig,
  src/main.zig, src/core/root.zig, src/ui/root.zig, src/editor/root.zig, AGENTS.md, GOAL.md,
  PROGRESS.md. No files deleted; the 2D shaders and their blobs are untouched.
- Verified: `zig fmt --check` clean on every touched tree, `git diff --check` clean; all SEVEN
  SPIR-V blobs regenerate byte-identically with `glslangValidator -V --target-env vulkan1.3` and
  pass `spirv-val`. `zig build`, `zig build -Doptimize=ReleaseFast` and `zig build test --summary
  all` green — 336/336, +19 over 317 (6 math, 5 mesh, 2 renderer, 6 graph). Two of those tests are
  the load-bearing ones: the winding test runs real box geometry through the real projection and
  asserts the Vulkan signed area is negative (clockwise), which is the entire culling convention;
  the framing test projects every node at eight orbit angles and asserts each stays on screen, is
  more than 8 pixels tall, and that the graph covers >35% of the frame at some angle.
  On-device (NVIDIA RTX 5070, driver 610.57.04, Hyprland 0.56.2, Wayland), Debug build with
  VK_LAYER_KHRONOS_validation: `nitro graph --frames 240` and a 25000-frame run with EIGHT live
  window resizes issued through `hyprctl dispatch resizewindowpixel` were both completely silent —
  no validation message, no device loss, no leak report at exit, and the depth attachments were
  destroyed and rebuilt on every resize. Scene: 49 files, 123 import edges, 3144 mesh vertices,
  4716 indices, depth_format=126 (`D32_SFLOAT`), 49/49 labels projected in front of the eye.
  The occlusion query reports 175,276 and 175,360 samples per frame (precise) across two ReleaseFast
  900-frame runs — the depth pass rasterizes and its fragments pass a GREATER test against a buffer
  cleared to 0. ReleaseFast `graph --frames 900` twice: frame p50 0.12ms, p99 1.68/1.83ms,
  gpu_graphics_avg 0.100ms. `--no-labels` drops gpu_graphics_avg 0.095→0.049ms while
  depth_samples_passed is unchanged, i.e. the two passes are independent. Two injected submit-site
  device losses during a 3D run (`NITRO_FAULT_DEVICE_LOST=20 REPEAT=2`) recovered with
  device_lost_recoveries=2 and 130,656 samples/frame afterwards — both immutable uploads (outlines
  AND mesh) were re-published with fresh addresses and the depth attachments rebuilt. `--dir
  src/core` renders a 4-node subgraph. 2D regression: ReleaseFast `run --frames 900 --zoom 2.75`
  gives frame p99 1.23ms, input-process→submit p99 1.26ms, gpu_graphics_avg 0.111ms, overlap
  834/898, `bindless=bda descriptor_sets=0 resources=3/3` — unchanged from this morning's numbers;
  the Debug editor smoke is validation-silent; headless stream/collapse/morph invariants pass and
  replay hashes are UNCHANGED (`7 500` → 14787283938390550478 / 3303601275975989653 / 355,
  `42 1000` → 16639508288403462086 / 7361550693311097886 / 667). Hyprland test rule installed before
  each GUI batch and dropped with `hyprctl reload` after; `hyprctl configerrors` empty, 0 nitro
  clients left.
- Notes/deviations:
  1. **The occlusion query caught a real bug that every other number hid.** The first working build
     reported healthy frame times, 44/44 labels and a clean validation log — and 1020 depth samples
     per frame, because the force solve settles at a radius that grows with node count, so the boxes
     rendered as specks. `layout` now normalizes to a fixed extent (a uniform scale, so the shape
     the solver found is preserved) and the count went to ~125k. This is exactly the failure mode a
     3D pass has that a 2D one does not, and it is now pinned by the framing test.
  2. Depth attachments are PER FRAME SLOT, not one shared image: two frames are in flight and a
     single depth buffer would be a write-write race between them.
  3. Attachment images get their own `vkAllocateMemory` rather than a bump-pool slot. The pool
     allocator deliberately has no free, and a depth buffer is rebuilt on every resize — from a pool
     that would leak a screenful of memory per resize.
  4. The 3D pass owns a SEPARATE pipeline layout and push constant block (88 bytes). One combined
     block would be 56 + 72 = 128 bytes, the entire portable guarantee; a test asserts that.
  5. The scan, layout and mesh are deterministic; the camera orbit is wall-clock driven, so
     per-frame occlusion counts vary under 1% between runs. The binary stays test-agnostic — there
     is no fixed-delta smoke mode.
  6. `sidecar/` is scanned (it is our second binary and forms its own cluster, since nothing imports
     across the two); `vendor/` and `zig-out/` are skipped, and dot-directories by a leading-dot
     rule.
  7. No screenshot again, for the same reason as the bindless entry: smoke windows are routed
     off-screen by the workspace-10 rule and this host has no nested/headless compositor to capture
     from. The evidence is the occlusion count, the winding and framing tests, 25000 validation-clean
     frames across eight resizes, and label projection counts. A human can see it with
     `./zig-out/bin/nitro graph` or Super+0 while a smoke runs.

## 2026-09-06 — Bindless resource path: device addresses replace every descriptor
- Phase: 5 — Goal: Bindless descriptor path
- Did: deleted the descriptor subsystem and replaced it with buffer device addresses. The pipeline
  layout now declares `setLayoutCount = 0` and one push constant range spanning VERTEX | FRAGMENT |
  COMPUTE, 56 bytes: the pixel→NDC transform (offset 0), the output luminance scale (16), and a
  `Resources` table of three 64-bit GPU addresses — `outlines` (32), `jobs` (40), `prepared` (48).
  The GLSL side uses `GL_EXT_buffer_reference`/`buffer_reference2`: each stage declares a reference
  type per table it touches and takes ONLY the pointers it dereferences, at explicit push-constant
  offsets (compute takes all three, text.vert takes `jobs`, quad_text.frag takes `prepared`, the
  solid pipeline takes none — quad.vert and quad_solid.frag are untouched and their .spv blobs are
  byte-identical to before). Gone: `VkDescriptorSetLayout`, `VkDescriptorPool`, the per-frame
  `VkDescriptorSet`, the `vkUpdateDescriptorSets` fan-out that `uploadOutlines` ran over both frame
  slots, and both per-frame `vkCmdBindDescriptorSets` calls. Added: `bufferDeviceAddress` queried in
  `chooseDevice` (a device without it is rejected with a message — there is deliberately no
  descriptor fallback) and enabled through `VkPhysicalDeviceVulkan12Features` at device creation;
  a shared `storage_usage` (STORAGE_BUFFER | SHADER_DEVICE_ADDRESS) for every shader-visible
  buffer; `VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT` on every pool, because pools are bump-shared and
  a pool that later hands a slot to an addressable buffer must already be address-capable; and
  `BufferAlloc.address`, resolved once by `vkGetBufferDeviceAddress` at allocation, so building the
  per-submission table is three loads and no Vulkan call. `uploadOutlines` now publishes nothing —
  allocating the curve table IS publishing it. Renderer exposes `bindlessStats`, and the stats line
  gained ` bindless=bda descriptor_sets=0 push_bytes=56 resources=3/3` (a count below 3/3 would mean
  an address never reached the shaders).
- Changed/deleted: modified src/gpu/vulkan.zig, src/gpu/shaders/glyph.comp, src/gpu/shaders/glyph.comp.spv,
  src/gpu/shaders/text.vert, src/gpu/shaders/text.vert.spv, src/gpu/shaders/quad_text.frag,
  src/gpu/shaders/quad_text.frag.spv, src/editor/run.zig, AGENTS.md, GOAL.md, PROGRESS.md; no files
  created or deleted. quad.vert/quad_solid.frag and their blobs deliberately unchanged.
- Verified: `zig fmt --check` clean on every file this change touches and `git diff --check` clean
  (repo-wide, `zig fmt --check src/` also flags src/buffer/gap_oracle.zig for a missing trailing
  newline — pre-existing since commit 22fca23, untouched here); the three edited shaders recompile with
  `glslangValidator -V --target-env vulkan1.3` and pass `spirv-val --target-env vulkan1.3`, and the
  two untouched blobs still regenerate byte-identically (this host's glslang now reports
  `Glslang Version: 11:16.4.0`, was `1:1.4.357.0-1` — the version string changed, the codegen did
  not). `spirv-dis` confirms `OpMemoryModel PhysicalStorageBuffer64` and push-constant member
  offsets 32/40/48 (glyph.comp), 0/16/40 (text.vert), 48 (quad_text.frag). `zig build`,
  `zig build -Doptimize=ReleaseFast` and `zig build test --summary all` green — 317/317, +3 over 314
  (resource-table layout, the 128-byte push-constant floor, and a SPIR-V walker that reads the
  push-constant member offsets out of the committed blobs and matches them against `PushConstants`;
  that test is the only thing standing between a mis-declared offset and a wild pointer, since
  neither compiler can see the other side).
  On-device (NVIDIA RTX 5070, driver 610.57.04, Hyprland 0.56.2, Wayland): Debug 300-frame typing
  smoke — VK_LAYER_KHRONOS_validation completely silent, including the dedicated compute-only queue
  (family 2) accepting a `vkCmdPushConstants` that names VERTEX | FRAGMENT | COMPUTE, which is what
  the single shared range requires. Interleaved A/B against HEAD built in a scratch worktree, same
  141-char typing string, ReleaseFast, 900 frames, zoom 2.75, runs alternating base/bindless: frame
  p50 0.13ms in all six; frame p99 2.16/2.39/2.29ms (descriptors) vs 2.04/2.08/2.25ms (bindless);
  input-process→submit p99 0.44/1.72/0.38ms vs 0.57/1.93/0.32ms; gpu_compute_avg 0.011–0.012ms and
  gpu_graphics_avg 0.109–0.111ms on both sides; observed overlap 738–836/898 vs 828–838/898 frames.
  Two descriptor binds per frame are below measurement resolution — no regression, no speed-up
  claimed. `--hdr auto` still negotiates format=97 colorspace=1000104002 encode=passthrough
  lum_scale=2.5375 hdr_metadata=set, `--hdr on --sdr-white 400` gives lum_scale=5.0000: the same push
  constant now carries the luminance scale AND the address table. Two consecutive injected
  submit-site device losses (`NITRO_FAULT_DEVICE_LOST=15 REPEAT=2`, `--hdr on`) rebuilt the device
  and came back `device_lost_recoveries=2 resources=3/3 hdr_metadata=set` — every address in the
  table is a fresh one from the recreated device (the 5.63ms input→submit p99 in that run is the
  device-recreate stall inside a 78-sample window, not steady state). Streamed-edit review at zoom
  1.333 over 1600 frames: hunks=8 accepted=8 rejected=0 control_draw_frames=8 arena_growths=0
  edit_committed=true, frame p99 2.48ms, and the file on disk carried all eight edits. Headless
  stream/collapse/morph/ghost invariants pass and replay hashes are UNCHANGED (`7 500` →
  14787283938390550478 / 3303601275975989653 / 355, `42 1000` → 16639508288403462086 /
  7361550693311097886 / 667).
  No screenshot this session: the workspace-10 rule keeps smoke windows off-screen by design and
  this host has no nested/headless compositor (no sway/cage/weston) to capture from, so instead the
  compiled shader bodies were compared instruction-by-instruction against HEAD with the memory-access
  opcodes (OpLoad/OpStore/OpAccessChain/OpBitcast/…) filtered out: glyph.comp 85/85, text.vert 52/52,
  quad_text.frag 504/504 — arithmetic and control flow identical. Identical shader math plus
  identical display-list hashes means the rendered image is unchanged by construction. Hyprland test
  rule installed immediately before the GUI batch and dropped with `hyprctl reload` after;
  `hyprctl configerrors` empty, 0 nitro clients left behind.
- Notes/deviations:
  1. **"Bindless" here is buffer device address, not a descriptor-indexing heap.** Recorded as core
     decision #18. After the atlas removal this renderer owns no images at all, so the only
     bindless-able resources are three storage buffers; a descriptor heap around them would be
     ceremony. Sampled images genuinely cannot be reached by address — the first one gets ONE
     UPDATE_AFTER_BIND partially-bound array in set 0, and the address table is unaffected. That
     seam is documented in the vulkan.zig header rather than built now, because an unused image
     array is untestable code.
  2. `bufferDeviceAddress` is now a hard requirement. It is core in Vulkan 1.2 and present on this
     host's driver; the RADV half of the risk-#5 driver matrix still has not been run, and this is
     one more thing it should confirm.
  3. Push constants are pushed from BOTH command buffers with the full VERTEX|FRAGMENT|COMPUTE mask.
     `vkCmdPushConstants` must name every stage of every range it covers, so a subset push would be
     invalid; the dedicated compute-only queue accepts the graphics stage bits and validation is
     silent on it.
  4. The zero-allocation frame path is unchanged: buffers are still fixed-size and allocated once.
     Bindless makes growable per-frame buffers cheap (a new address is a struct field, where before
     it was a descriptor rewrite), but that was deliberately NOT taken this session — it would put a
     GPU allocation on the frame path, which the renderer's contract forbids.
  5. Untouched residuals: the pre-existing DebugAllocator leak report at exit on `run --file`
     sessions, X11 real presentation timing, the live IME daemon check, and the live-provider Ctrl+E
     path.

## 2026-09-06 — HDR output on Wayland: one linear-light pipeline, scRGB swapchain, mastering metadata
- Phase: 5 — Goal: HDR output on Wayland (`VK_EXT_hdr_metadata`)
- Did: unified the colour pipeline on linear light so HDR and SDR share one compositing model, then
  added the HDR swapchain on top. The fragment shaders now always emit LINEAR light and the
  attachment decides the encoding: SDR negotiates `B8G8R8A8_SRGB` + SRGB_NONLINEAR (hardware OETF),
  HDR negotiates `R16G16B16A16_SFLOAT` + `EXTENDED_SRGB_LINEAR` (scRGB — stored linear, values above
  1.0 are legal signal above the 80-nit scRGB reference). Both blend in linear light, which is the
  physically correct composite for the analytic coverage Phase 5 already computes as a true geometric
  area. A driver offering neither still works: fragment specialization constant 0 switches the shader
  to apply the sRGB OETF itself, reproducing the pre-HDR encoded-space blend exactly. quad.vert and
  text.vert apply the sRGB EOTF once per vertex (four evaluations per quad, not one per covered
  fragment) and scale by a push-constant luminance factor; `clearColorFor` converts the clear value
  the same way, so UI colours stay authored in the sRGB-encoded terms the editor already uses.
  `VK_EXT_swapchain_colorspace` is enabled on the instance (without it the WSI enumerates only
  SRGB_NONLINEAR pairs and HDR is invisible), `VK_EXT_hdr_metadata` on the device, and
  `vkSetHdrMetadataEXT` declares BT.709 primaries at D65 with a peak equal to the configured SDR
  white — the brightest signal the UI can actually emit. Metadata is per-swapchain, so it is
  re-declared on every rebuild including device-loss recovery. Added `--hdr off|auto|on` (`on` is a
  hard requirement that errors rather than silently presenting SDR) and `--sdr-white NITS`
  (default 203, BT.2408 graphics white), and RunStats now reports the negotiated output verbatim.
  Also replaced the fixed-buffer device-extension scan with a heap-queried one: NVIDIA exposes well
  over 200 device extensions and the old 128-entry scan silently truncated, which would have hidden
  VK_EXT_hdr_metadata.
- Changed/deleted: modified src/gpu/vulkan.zig, src/gpu/shaders/quad.vert, src/gpu/shaders/quad.vert.spv,
  src/gpu/shaders/text.vert, src/gpu/shaders/text.vert.spv, src/gpu/shaders/quad_solid.frag,
  src/gpu/shaders/quad_solid.frag.spv, src/gpu/shaders/quad_text.frag,
  src/gpu/shaders/quad_text.frag.spv, src/editor/run.zig, src/main.zig, AGENTS.md, GOAL.md,
  PROGRESS.md; no files created or deleted.
- Verified: `zig fmt --check` and `git diff --check` clean; all five SPIR-V blobs regenerate
  byte-identically with `glslangValidator -V --target-env vulkan1.3` (glslang 1:1.4.357.0-1) and pass
  `spirv-val --target-env vulkan1.3`; `zig build`, `zig build -Doptimize=ReleaseFast` and
  `zig build test --summary all` green (314/314, +8 over the previous 309 — output negotiation,
  scRGB selection, luminance scale, sRGB EOTF, clear-colour conversion and push-constant layout).
  On-device (NVIDIA RTX 5070, driver 610.57.04, Hyprland 0.56.2, Wayland): `--hdr auto` and
  `--hdr on` both negotiated format=97 (`R16G16B16A16_SFLOAT`) colorspace=1000104002
  (`EXTENDED_SRGB_LINEAR_EXT`) encode=passthrough with `hdr_metadata=set`, i.e. vkSetHdrMetadataEXT
  accepted the mastering volume; `--sdr-white 400` produced lum_scale=5.0000, signal five times the
  scRGB SDR reference. Default SDR negotiated format=50 (`B8G8R8A8_SRGB`) encode=passthrough
  lum_scale=1.0000. Debug Vulkan validation (VK_LAYER_KHRONOS_validation, present on this host) was
  silent in both SDR and HDR. Two consecutive injected submit-site device losses
  (NITRO_FAULT_DEVICE_LOST=15 REPEAT=2, `--hdr on`) rebuilt the device and came back still
  hdr-scrgb with hdr_metadata=set. ReleaseFast 900-frame runs with a full 120-sample typing window:
  CPU frame p99 ranged 1.45–4.00ms in BOTH modes across repeats (scheduling noise, not mode
  dependent) and input-process→submit p99 stayed 1.54–2.50ms, inside the <5ms contract; the stable
  GPU-side signal is gpu_graphics_avg 0.121–0.124ms SDR vs 0.130–0.132ms HDR, so the fp16 attachment
  costs about +0.008ms/frame (~7%) for doubled swapchain bandwidth. Compute stayed 0.008–0.009ms and
  independent_compute=true throughout. HDR streamed-edit smoke at zoom 1.333: 8/8 hunks accepted,
  edit_committed=true, control_draw_frames=8, arena_growths=0, frame p99 1.40ms. Headless
  stream/collapse/morph/ghost invariants pass and replay hashes are UNCHANGED (`7 500` →
  14787283938390550478 / 3303601275975989653 / 355, `42 1000` → 16639508288403462086 /
  7361550693311097886 / 667), confirming the colour work never touched the display list.
  Visual before/after (grim capture of the real window, cropped to the client area, pre-HDR commit
  vs this change, SDR both): window RMSE 1.6%, mean luma 0.0785 → 0.0788 — background and syntax
  colours identical, the difference confined to antialiased edge weight, as the linear-light blend
  predicts. Hyprland test rule installed immediately before each smoke batch and dropped with
  `hyprctl reload` after; `hyprctl configerrors` empty and no nitro clients left behind.
- Notes/deviations:
  1. HDR10/PQ is deliberately NOT a direct output path. Hardware blending happens in whatever the
     attachment stores, and PQ is steeply non-linear, so alpha-blending antialiased glyph edges and
     ghost/hunk fades in PQ space is visibly wrong. Correct PQ output needs an offscreen linear
     target plus a composite pass; scRGB reaches the same displays correctly in a single pass and is
     the standard UI HDR path. The surface here does advertise HDR10_ST2084, and `pickOutputFormat`
     explicitly refuses it — a PQ-only surface degrades to SDR and `--hdr on` errors.
  2. SDR blending changed from gamma-space to linear-light. This is a deliberate behaviour change on
     the DEFAULT path, taken so HDR and SDR share one compositing model rather than diverging. It is
     measured above as 1.6% window RMSE with unchanged mean luma; text is a touch crisper/thinner at
     antialiased edges. If a future session wants the old weight back, the lever is stem darkening on
     coverage, not a return to encoded-space blending.
  3. **Display-side HDR is unconfirmed.** Both reference monitors stayed in SDR mode
     (`colorManagementPreset: srgb`) — flipping one to HDR is a very visible change to the user's
     desktop and was explicitly declined this session. What IS proven on-device: the HDR colour space
     is negotiated, the swapchain is created with it, the driver accepts the mastering metadata, and
     the pipeline emits signal above the scRGB SDR reference. What is NOT proven: how the panel
     renders it. Captured evidence of the gap — the HDR window on an SDR-mode display measures mean
     luma 0.1232 vs 0.0785 for SDR, i.e. visibly over-bright and desaturated, exactly as expected
     when 203-nit-referred signal is shown where scRGB 1.0 means 80 nits. Do not run `--hdr` for
     appearance on an SDR-mode display; it is correct signal on the wrong display state.
  4. Smoke windows are NOT vsync-throttled (MAILBOX present mode): 1200 frames complete in 0.89s,
     ~1350fps. A screenshot-based check needs a frame budget in the hundreds of thousands, not
     hundreds — the first capture attempts silently photographed an already-closed window.
  5. `vsync=60Hz` in the stats line is the reported display refresh, not evidence the run was paced
     by it; see 4.

## 2026-09-06 — REVISION — direct atlas-free analytic text with measured compute overlap
- Phase: 5 — Goal: MSDF atlas → Slug-style analytic glyph rendering (zoom-perfect text,
  compute queue overlap)
- Did: replaced the fixed R8 stb_truetype bitmap atlas, subpixel buckets, lazy frame-time baking,
  texture staging, sampling descriptors, and dirty-region uploads with the final analytic path.
  `outline.Font` extracts every glyph's exact line/quadratic/cubic contours and unrounded metrics
  once at startup into a 48-byte std430-compatible curve table (149,799 curves for DejaVu Sans);
  zoom only changes the metric scale. The shaped-run and spring animation contracts are retained,
  now with continuous outline positions. Each visible glyph emits a 32-byte job; compute transforms
  its source curves once into screen-local polynomial coefficients/conservative bounds, and the
  fragment shader integrates clipped `x dy` exactly over each pixel's box to preserve winding and
  holes without flattening or a resolution-dependent field. The renderer prefers a dedicated
  compute family, falls back to a second graphics-family queue or the shared queue, uses CONCURRENT
  buffers cross-family, and makes graphics wait on `compute_done` only at FRAGMENT_SHADER. Two
  frame slots/fences protect all reuse. Four timestamp queries per slot report real compute time,
  fragment→completion time, and intersection with the previous graphics interval. Added `--zoom`,
  propagated its rounded layout cadence through scrolling/caret/overlay geometry, exposed analytic
  GPU evidence in RunStats, and preserved device-loss by re-uploading the immutable table after
  recreation.
- Changed/deleted: created src/text/outline.zig, src/gpu/shaders/glyph.comp,
  src/gpu/shaders/glyph.comp.spv, src/gpu/shaders/text.vert,
  src/gpu/shaders/text.vert.spv; modified src/main.zig, src/editor/run.zig,
  src/editor/stream.zig, src/text/root.zig, src/text/shape.zig, src/ui/anim.zig,
  src/ui/batcher.zig, src/gpu/vulkan.zig, src/gpu/shaders/quad_text.frag,
  src/gpu/shaders/quad_text.frag.spv, build.zig, install_arch_packages.sh,
  DEPENDENCIES.md, AGENTS.md, GOAL.md, PROGRESS.md; deleted src/text/atlas.zig.
- Verified: `zig fmt --check` and `git diff --check` clean; all three new/changed SPIR-V blobs
  regenerate byte-identically with `glslangValidator -V --target-env vulkan1.3` (Arch package
  glslang 1:1.4.357.0-1; SHA-256 glyph.comp 1a65ed99..., text.vert 970416f6...,
  quad_text.frag b2e3084b...) and pass `spirv-val --target-env vulkan1.3`; `zig build`,
  `zig build -Doptimize=ReleaseFast`, and `zig build test --summary all` green (309/309 tests).
  ReleaseFast `run --frames 900 --zoom 2.75 --type` (300 ASCII bytes) → frame p50=0.38ms
  p99=2.79ms max=2.99ms, input-process→submit p99=2.45ms over 120 samples,
  analytic_curves=149799, compute avg=0.009ms, graphics avg=0.123ms, observed overlap=6.063ms
  on 772/898 samples, independent_compute=true. ReleaseFast streamed-edit smoke at zoom 1.333 →
  frames=1600, frame p99=3.64ms, 8/8 hunks accepted, edit_committed=true,
  control_draw_frames=8, arena_growths=0. Debug validation smoke at zoom 2.75 emitted no validation
  diagnostics. Submit-site `NITRO_FAULT_DEVICE_LOST=10` with repeat=2 survived two device rebuilds,
  restored outlines, and presented 180 frames. Headless stream/collapse/morph/ghost invariants pass;
  replay hashes remain `7 500` → 14787283938390550478 / 3303601275975989653 / 355 and `42 1000`
  → 16639508288403462086 / 7361550693311097886 / 667. Hyprland test rule was removed immediately
  after both smoke batches; `hyprctl configerrors` empty.
- Notes/deviations: Core Decision #6 is revised: the temporary HarfBuzz-before-renderer/MSDF
  intermediate sequence was skipped because the final owned analytic representation is now
  implemented and measured; retaining an atlas/MSDF transition would add cache/upload complexity
  that the end state deletes. This does not remove HarfBuzz from the shaping roadmap: layout still
  consumes shaped runs, and HarfBuzz remains the next shaping upgrade for ligatures/bidi/fallback.
  The first short (39-input-sample) ReleaseFast smoke included startup acquire outliers and reported
  10.16ms input p99; the contract run therefore used the required full 120-sample rolling window and
  measured 2.45ms. The compositor rule was runtime-only; no user config file was changed.

## 2026-09-06 — Explicit-save follow-up: teardown no longer writes (the last implicit save path)
- Phase: 4 — Goal: close the hole left by the explicit-save change — teardown still persisted
  unsaved work, so "nothing touches disk between explicit saves" was not actually true
- Did: `Journal.destroy` began with `self.flush() catch { self.flushWalOnly() catch {} }`, so
  EVERY teardown wrote: any internal error exit (renderer/device error, LSP or AI failure, OOM)
  silently persisted unsaved edits — the exact surprise the explicit-save order was meant to
  eliminate — and run.zig still carried an errdefer that pinned the newest generation "before
  journal teardown". Fixes: (1) `destroy` now releases the worker and every owner-held snapshot
  without touching the filesystem, leaving a crashed session's WAL on disk so `load` still
  recovers it; the redundant `discard` twin (identical semantics after the change) was deleted
  and its call sites moved to `destroy`. (2) `flush` now calls `flushWalOnly` for the durable
  half instead of duplicating that loop, which also keeps `flushWalOnly` a production path rather
  than test-only code. (3) run.zig dropped the teardown errdefer (pinning buys nothing when
  teardown cannot write) and the post-loop flush is now gated on `options.max_frames != null`, so
  only a scripted batch driver can write at exit. (4) Dirty tracking switched from
  `generation != saved_generation` to an explicit `unsaved` flag set by any generation change AND
  by a WAL recovery, cleared only by a successful save: a recovered session now correctly shows
  `[modified]` instead of looking clean while its bytes differ from the file on disk.
- Changed/deleted: modified src/editor/persistence.zig (destroy rewritten, discard deleted, flush
  refactored, header updated), src/editor/run.zig (errdefer removed, `unsaved` flag, scripted-only
  exit flush, overlay/close/stats wiring), AGENTS.md, PROGRESS.md; no files created.
- Verified: `zig fmt --check src/editor/persistence.zig src/editor/run.zig` clean; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig build test --summary all` → 314/314 pass (286 src
  + 28 sidecar), +1 for the new contract test "explicit save: destroy writes nothing and preserves
  a crash WAL" (unsaved work at teardown leaves the source byte-identical with no WAL; a
  pre-existing crash WAL survives destruction and still recovers byte-exact through `load`).
  Black-box: `run --frames 400 --file TMP --save-frame 2 --type "ABCD"` → explicit_saves=1
  unsaved_close_discards=1, disk holds the state at the save frame (`seed\nABC`) and the `D` typed
  after the save was never written, no WAL; `run --frames 200 --file TMP --type "BB"` (no explicit
  save) still batch-flushes `seed\nBB` at exit. Per-hunk file smokes unchanged and byte-exact with
  no WAL: `--edit-all --edit-decisions ar|aa|rr` → hunks=2 accepted=1/2/0 rejected=1/0/2,
  control_draw_frames=2, arena_growths=0. Oracles byte-identical: morph (anchored=7B,
  final_match/committed=true, arena_growth=0), ghost, stream+collapse, `replay 7 500` →
  14787283938390550478 / 3303601275975989653 / 355, `replay 42 1000` → 16639508288403462086 /
  7361550693311097886 / 667, and plain `run --frames 1` stats head unchanged.
- Notes/deviations: an error-exit path is not directly triggerable from the CLI, so the
  no-write-on-teardown guarantee is pinned by the unit test plus the `--save-frame` discard
  evidence rather than by a forced crash smoke. Live Ctrl+S keystrokes and the interactive
  close-confirm were NOT re-tested with real key injection this session (the compositor rule that
  made that safe is gone, and focusing a window would disturb the user); both paths are covered by
  the unit-tested `closeDecision` matrix and the `--save-frame` E2E through the real .save event
  dispatch.

## 2026-09-06 — Explicit-save persistence: Ctrl+S writes, nothing autosaves, interactive close confirms discards
- Phase: 4 — Goal: crash-safe persistence revised to an explicit save model after an accidental
  typing session persisted garbage to a --file session with no way back (git was the recovery)
- Did: replaced the debounced autosave journal with explicit-save persistence. In
  persistence.zig: `note` now only pins the newest generation's O(1) rope snapshot in memory
  (no SPSC handoff, no worker message); `poll` only drains worker acknowledgements and surfaces
  async errors; the debounce clock, retry-backoff state, and autosave checkpoint scheduling are
  deleted. `flush` is THE durability path — WAL write-ahead, wait durable, checkpoint source,
  wait applied, WAL removed — reused unchanged for Ctrl+S, --save-frame, and close; a double
  flush is a no-op (`checkpointed_generation` gate). `Journal.create` lost its `debounce_ns`
  parameter; added `discard()` (teardown with zero writes: worker joined, snapshots released, a
  pre-existing crash WAL left intact for the next `load`; `load` untouched). In run.zig: new
  `saved_generation` tracks the durable-in-source generation (dirty = journal exists and live
  generation moved past it); the `.save` event runs one blocking frame-thread flush (same
  accepted cost as close-flush) and bumps `explicit_saves`; overlay line 1 grows " [modified]"
  while dirty and " [modified - close again discards]" while the close warning is armed
  (non-dirty and memory-only sessions render byte-identical to before — `formatTitleLine` grew a
  suffix parameter); RunStats gained conditional `explicit_saves`/`unsaved_close_discards`
  (segment only when nonzero). Close semantics: interactive close with unsaved changes stays
  open, prints one stderr line, and discards on a second close at the same generation (pure
  `closeDecision` matrix, unit-tested; any edit re-arms); scripted runs keep batch-driver
  flush-on-exit — documented as driver semantics, not test-only — and once a scripted run
  explicitly saved, unsaved tail work is discarded and counted instead of auto-persisted.
  In harness.zig: non-mutating `save` InputEvent; in sdl.zig: Ctrl+S → .save (no repeat,
  suppressed during IME composition) + 4 matrix rows; in main.zig: `--save-frame N` (guarded to
  --file) triggers the same `.save` input event path at presented frame N, mirroring
  --ghost-accept-frame. GOAL.md Phase 4 DoD met line gained the dated revision parenthetical;
  AGENTS.md documents Ctrl+S, --save-frame, the persistence model, and the close-confirm behavior.
- Changed/deleted: modified src/editor/persistence.zig (autosave path deleted: debounce field/
  constant, retry backoff fields, `destroyWithoutCheckpoint` — its crash-window role is now
  `flushWalOnly()` + `discard()`), src/editor/run.zig, src/core/harness.zig, src/platform/sdl.zig,
  src/main.zig, GOAL.md, AGENTS.md, PROGRESS.md; no files created or deleted.
- Verified: `zig fmt --check` clean on all five touched sources; `zig build`;
  `zig build -Doptimize=ReleaseFast`; `zig build test --summary all` → 313/313 pass (285 src +
  28 sidecar; +2 net vs the 311 baseline: new explicit-save contract test (100 polls past the old
  debounce leave source AND no WAL untouched; flush checkpoints exactly once with
  checkpointed_generation null→1 and durable_snapshot released; double flush is a no-op), a
  reworked WAL-retry test (poll-driven retry is gone; flush's one in-call retry proven via a
  colliding wal_tmp), a `closeDecision` matrix test, and a stats-segment conditional test;
  the old debounce test was deleted with the feature). ReleaseFast oracles, all unchanged:
  the three per-hunk file smokes on TMP=`alpha old\nkeep\nomega old\n`
  (`run --frames 1600 --file TMP --edit $'alpha new\nkeep\nomega new\n' --edit-all
  --edit-decisions D`): ar → hunks=2 accepted=1 rejected=1 edit_committed=true
  control_draw_frames=2 arena_growths=0 frame p99=2.24ms, `cmp` exact mixed bytes, no WAL;
  aa → accepted=2 committed=true p99=2.28ms, file exactly the proposal, no WAL; rr →
  rejected=2 committed=false p99=2.01ms, file byte-identical to the original, no WAL —
  each stats line byte-identical to the established format (no save segment, exit flush is the
  batch driver); `nitro morph` byte-identical (anchored=7B rediff_start=7 typewriter_runs=6
  delete_runs=2 insert_runs=6 morphs=6 prefix_wiggle=0B final_match/committed=true
  arena_growth=0); `nitro ghost` and `nitro stream` byte-identical; `replay 7 500` →
  14787283938390550478 / 3303601275975989653 / 355; `replay 42 1000` → 16639508288403462086 /
  7361550693311097886 / 667; plain `run --frames 1` stats head byte-identical with no edit or
  save tail. --save-frame smoke: `run --frames 400 --file T --save-frame 200 --type` 300×'a'
  → stats `explicit_saves=1 unsaved_close_discards=1`, T = "seed\n"+201 a's (the buffer at the
  save frame, cmp-exact), the 99 post-save typed chars NOT on disk, no WAL; control variant
  with no post-save typing → `explicit_saves=1 unsaved_close_discards=0`; `--save-frame`
  without --file prints "--save-frame requires --file" + usage. Revised crash story proven live:
  kill -9 (pid via pgrep) 1.2s into `run --frames 200000 --file T --type` 4000×'x' → exit via
  SIGKILL, file byte-identical, no WAL — between explicit saves nothing touches disk and
  in-memory work is lost, as documented. Live window check (AGENTS.md recipe): rule installed
  via `hyprctl eval 'hl.window_rule({...workspace = "10 silent"...})'`, a pid-matched
  `run --frames 100000 --file T` client sat on workspace 10 unfocused while the user's active
  window stayed steam_app_1238860; window killed, `hyprctl reload` dropped the rule,
  `configerrors` clean, no windows left. Ctrl+S keystroke and the interactive close-confirm
  click path were NOT verified live — this host's no-focus routing rule makes key/window
  injection into the smoke window impossible (same keyboard-block as the Ctrl+E live leg in the
  earlier entry); the confirm logic is covered by the closeDecision unit test plus the
  --save-frame E2E through the real event dispatch.
- Notes/deviations: (a) the brief's "gate the worker's debounce behind an explicit mode" became
  a full autosave removal instead of a mode flag: run.zig is the only Journal consumer and every
  file-backed session is now explicit-save, so a permanent autosave/explicit enum would have been
  dead code; scripted flush-on-exit still flows through the unchanged `flush`, so the
  "batch/session driver" semantics the brief required are preserved (documented in AGENTS.md).
  (b) The brief's scripted-exit rule and the --save-frame smoke ("post-save edits are NOT in
  TMP") are in tension: a batch-driver exit flush would persist the tail over the saved point.
  Resolution: once a scripted run performed an explicit save, the exit flush is suppressed and
  the dirty tail is discarded (counted in unsaved_close_discards) — "the owner decides when to
  write" extends to the driver; runs without an explicit save keep today's flush-on-exit, so
  every existing byte-exact smoke passes unchanged. (c) A tiling-WM close (kill) cannot deliver
  the interactive "close again" second event; the confirm protocol helps pointer/X-close flows
  and repeated close requests, not a forced kill — stated honestly. (d) The batcher u16 quad
  panic observed while probing the kill -9 smoke with a 50000-char --type is a PRE-EXISTING
  product limit (16384 quads per finish), unrelated to this change; the kill proof was redone
  with a 4000-char document. (e) `zig fmt src/` added a trailing newline to
  src/buffer/gap_oracle.zig (pre-existing unformatted file, not touched otherwise); the
  newline was reverted to keep that file byte-identical.


## 2026-09-06 — Test-window routing moved out of the product and user config into an agent-installed runtime rule
- Phase: infra — Goal: keep agent-launched GUI smokes away from the user's foreground without
  test-only behavior in the editor or a persistent user config rule
- Did: removed the class-`nitro` window rule (`workspace = "10 silent"`, `no_focus`,
  `no_initial_focus`) and its comment from `~/.config/hypr/hyprland.lua` entirely. An earlier
  same-session attempt instead gave the editor a distinct "nitro-smoke" window title so a
  class+title rule could target smokes only — reverted in full before anything was committed:
  the product must not know an agent harness exists. Final design: routing is a runtime rule an
  agent installs only while it runs GUI smokes and drops afterwards —
  `hyprctl eval 'hl.window_rule({ match = { class = "^nitro$" }, workspace = "10 silent",
  no_focus = true, no_initial_focus = true })'` to install, `hyprctl reload` to drop (runtime
  rules do not survive reload; only the file config does). AGENTS.md's Test-window routing
  paragraph now documents the recipe, including the compositor-global caveat: while installed
  the rule routes every nitro window, the user's included, so it must never be left in place.
- Changed/deleted: repo source untouched in the end (the title change to src/platform/sdl.zig
  and src/editor/run.zig was hand-reverted line-for-line — no git restore/stash used; `git diff`
  on both files shows only pre-existing uncommitted work and `grep -rn nitro-smoke src/` finds
  nothing); modified AGENTS.md and this entry; deleted the nitro rule block from the user's
  hyprland.lua (timestamped backups kept alongside the file per the omarchy skill).
- Verified: `zig fmt --check src/platform/sdl.zig src/editor/run.zig` clean; `zig build`;
  `zig build test --summary all` → 311/311 pass. Runtime syntax established live on Hyprland
  0.56.2: `hyprctl keyword windowrule "workspace 10 silent, class:^nitro$"` fails with
  "keyword can't work with non-legacy parsers. Use eval." while the `hl.window_rule` eval form
  returns `ok`. With the eval rule installed: a pid-matched `run --frames 400` smoke client sat
  on workspace id 10 (`hyprctl -j clients`), the active window stayed the user's chromium, and
  monitor views (DP-2 ws 1, DP-1 ws 2) never switched; after `hyprctl reload` (configerrors
  clean) a bare interactive `nitro` opened on the current workspace 2, became the active window
  (pid-matched), and after killing it the focus returned to the user's terminal. Every window I
  launched was killed; the pre-existing nitro client (pid 540685, not mine) was left untouched.
- Notes/deviations: with the rule dropped, an interactive nitro is a plain focusable window —
  the original unfocusable-editor problem is gone at the root because no nitro rule lives in
  persistent config anymore. Workspace 10 stays the routing target (no workspace 0 exists in
  Hyprland 0.56.2; a `"0 silent"` request silently degrades to workspace 1), and class `nitro`
  remains the match key, so renaming the binary bypasses the rule.

## 2026-09-06 — Phase 4 DoD re-proven for the review lifecycle (perf, editor kill -9 x4, sidecar kill -9)
- Phase: 4 — Goal: DoD — an AI edit streams into a file with the animations this project exists
  for, at full frame rate; kill -9 on sidecar or editor mid-stream loses no user work
- Did: removing auto-commit parked fully streamed proposals in interactive review, so the DoD was
  re-proven against the new lifecycle instead of cited from the earlier entry. (1) Perf leg:
  ReleaseFast file-backed streamed edit + inline review + mixed commit. (2) Crash-safety leg:
  kill -9 on the editor in four lifecycle states — mid-stream, parked in review with every hunk
  undecided, after a partial decision with review still pending, and immediately after the mixed
  commit (busy-wait on the WAL's appearance, so the checkpoint debounce always loses the race);
  the post-commit kill is followed by a reopen run to prove WAL recovery. (3) Sidecar leg: kill
  -9 on a real sidecar child mid-request under the editor, proving the editor-side death handling
  (sidecar_exited → cancel, no document mutation, editor survives); the live Ctrl+E provider leg
  is keyboard-blocked on this host and no editor-side fake-SSE harness exists in-repo (the
  in-process std.http/SSE fake lives only inside the sidecar's own test binary) — stated plainly,
  no E2E claimed that was not run. Added the "- DoD met (2026-09-06)" line under Phase 4 in
  GOAL.md in the style of Phases 1-3.
- Changed/deleted: modified GOAL.md, PROGRESS.md; NO source files touched (no behavior change
  surfaced — every crash/cancel path behaved correctly); the fake-sidecar/kill harness lived in
  /tmp only and was deleted afterwards.
- Verified: (1) `./zig-out/bin/nitro run --frames 1600 --file TMP --edit $'alpha new\nkeep\n
  omega new\n' --edit-all --edit-decisions ar` (ReleaseFast, TMP=`alpha old\nkeep\nomega old\n`)
  → frames=1600 frame p50=0.07ms p99=1.44ms max=1.77ms input-process->submit p99=0.04ms
  input_samples=2 edit_visible_frames=699 edit_committed=true hunks=2 accepted=1 rejected=1
  control_draw_frames=2 arena_growths=0; `cmp` → exact mixed bytes, no WAL. The 2 input samples
  are the injected Alt+Enter/Alt+Backspace-equivalent review decisions through the same harness
  dispatch as real keys; `--type` cannot supply samples by design — control run `--edit
  --edit-all --type 'typed user work'` cancelled the proposal before a single edit frame
  rendered (no edit segment in stats) and persisted only the typed user work. (2) kill -9 legs,
  each `kill -9 $EDITOR_PID; wait` → exit 137 with NO stats line (no clean shutdown), then
  `cmp` against the original plus `test ! -e TMP.nitro-wal`: (a) mid-stream — slow chunks
  (`--chunk 1 --chunk-frames 60`, 26 chunks over frames 0..1500, bracket `--frames 780` shows
  hunks=0 edit_visible_frames=780; 1560 frames = 0.474s wall) killed at 0.2s ≈ frame 660
  (11/26 chunks): file byte-identical, no WAL; (b) parked in review (no decisions; bracket
  `--frames 2000` shows hunks=2 control_draw_frames=1519 committed=false, review parked from
  ~frame 481) killed at 3s ≈ frame 9500: byte-identical, no WAL; (c) after one accept
  (`--edit-decisions a`; bracket shows accepted=1 rejected=0 committed=false, decision by ~frame
  810) killed at 3s: byte-identical, no WAL; (d) immediately after commit (`--edit-decisions
  ar`, busy-wait on TMP.nitro-wal appearing at 0.259s, kill within ~1ms): source still the
  ORIGINAL bytes (checkpoint lost the race), WAL present (133B, 0600) containing the committed
  mixed bytes and NOT the rejected proposal bytes (`grep 'omega new'` → 0 hits); reopen
  (`run --frames 300 --file TMP`, clean exit) recovered the exact committed bytes (`cmp` OK)
  and removed the WAL — committed work is not lost. Staged bytes never journaled in any state
  (no WAL at all in (a)-(c)). (3) Sidecar kill: `run --frames 20000 --file TMP --ai-provider
  openai --ai-model m --sidecar /tmp/nitro-fake-sidecar.py` (fake speaks protocol v1: ready,
  then one chunk per generate, then parks; the editor's idle debounce issues the request at
  0.62s), `kill -9 $(pgrep -P $EDITOR_PID | head -1)` on the sidecar child mid-request →
  editor exit 0 with full stats: ghost_frames=498 ghost_lines=1 ghost_alpha=0.007->0.817
  ghost_accepted=false ghost_cancelled=1, frame p99=0.34ms, file byte-identical, no WAL — the
  sidecar_exited handler cancelled the in-flight request and the editor kept running. The
  edit-controller half of the same handler is CLI-unreachable live (`--edit`+`--ai-model` are
  mutually exclusive by design; Ctrl+E needs a real keypress and this host's no-focus window
  rule blocks injection), so its no-mutation cancel contract rests on the permanent controller
  tests ("range-invalidated review is discarded without applying staged bytes" asserts bytes +
  generation on a stale-triggered cancel). `zig build test --summary all` → 311/311 pass.
- Notes/deviations: frame-rate gate holds with margin (p99 1.44ms vs the 5ms contract; p50
  0.07ms). The kill timing method: deterministic chunk cadence brackets the streaming window in
  FRAMES, capped clean runs bracket review-start/decision/commit in FRAMES plus wall time, and
  the kill fires on a calibrated wall sleep (a-c) or a busy-wait on the WAL's appearance (d),
  which pins (d) to the exact commit instant. `.nitro-lock` files persist after both clean exits
  and kill -9 (flock is released by the kernel; a leftover lock file never blocks reopen —
  verified by every reopen run). Residual: a true live-provider Ctrl+E mid-stream sidecar kill
  remains unproven on this host (keyboard-blocked); the editor-side death handling it would
  exercise is proven above. The pre-existing `run --file` exit leak (LSP uri allocPrint) did
  not appear in these runs (.txt files spawn no LSP).

## 2026-09-06 — Phase 4 review fixes: guarded freeze, honest arena evidence, review scroll-follow
- Phase: 4 — Goal: Per-hunk accept/reject UI drawn inline (post-implementation fix pass)
- Did: (1) `freezeReview` no longer trusts a bare `std.debug.assert` — ReleaseFast strips
  asserts, so an oversized final plan would have silently corrupted `frozen_runs`; it now
  returns `error.TooManyRuns` and the frame path degrades like any other preview failure.
  Documented `diff.max_runs` from `myersChars`' own guard: the search rejects
  `max = n + m > 4096` and every coalesced run consumes at least one codepoint of old or
  new, so runs <= n + m and `begin`'s one-time reservation always suffices. (2) Honest
  review-arena evidence: the baseline is `frame_arena.queryCapacity()` captured EVERY
  frame before the per-frame `reset(.retain_capacity)` and compared after
  `batcher.finish()` on frames where review is active or controls drew; the old baseline,
  seeded only after the first control-draw frame, structurally could not see growth
  caused by the FIRST review/control frame. `hunk_arena_growths` keeps its name/format.
  (3) Review scroll-follow: while `reviewing()`, the presentation scroll retargets
  (clampScroll, `scroll_margin_lines`) to the selected hunk's composite line so its
  inline controls are reachable; cursor, editor history, display list and replay hashes
  are untouched and non-review frames keep the exact cursor-follow target. (4) Two
  permanent regression tests: steady review previews never re-diff (`diff_computations`
  frozen; hunk count/ranges/composite bytes stable across repeated step+preview) and
  review never arms while the final plan is unreconciled (1000 post-terminal steps with
  NO preview leave `review_ready == false` and `reviewing() == false`; once previews run,
  review starts with every tracked span at rest — no span is born frozen at its origin).
  (5) Docs: staging.zig's header staleness paragraph rewritten to the anchor-based truth
  (unrelated edits rebase via anchors; only an anchored-range length change is stale);
  AGENTS.md notes `--edit-decisions` only fires after a presented frame drew a hunk's
  inline controls on screen.
- Changed/deleted: modified src/editor/diff.zig, src/editor/streaming.zig,
  src/editor/run.zig, src/editor/staging.zig, AGENTS.md, PROGRESS.md; no files created
  or deleted.
- Verified: `zig fmt --check src/editor/diff.zig src/editor/streaming.zig
  src/editor/run.zig src/editor/staging.zig` clean; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig build test --summary all` → 311/311
  pass (283 src + 28 sidecar; +2 vs the 309/309 baseline observed at handoff).
  ReleaseFast file-backed smokes, each `./zig-out/bin/nitro run --frames 1600 --file TMP
  --edit $'alpha new\nkeep\nomega new\n' --edit-all --edit-decisions D` on
  TMP=`alpha old\nkeep\nomega old\n`: `ar` → hunks=2 accepted=1 rejected=1
  edit_committed=true control_draw_frames=2 arena_growths=0 frame p99=0.20ms, file
  `alpha new\nkeep\nomega old\n`; `aa` → accepted=2 rejected=0 committed=true p99=1.52ms,
  file exactly the proposal; `rr` → accepted=0 rejected=2 committed=false p99=1.37ms,
  file byte-identical to the original. All three `cmp`-exact and `test ! -e
  TMP.nitro-wal` passed. Scroll-follow proof (task 3): doc = `alpha old\nkeep\nomega
  old\n` + `f\n`×80 (hunks at lines 0/2; file sessions open with the cursor at the END,
  so the view starts pinned to the bottom and the selected hunk is off screen),
  `--frames 8000 --edit-decisions ar` → committed=true control_draw_frames=2
  arena_growths=0 p99=1.88ms, exact mixed bytes; counterfactual with the follow disabled
  → control_draw_frames=0 accepted=0 rejected=0 committed=false, file byte-unchanged —
  decisions can only land because the follow brought the selected hunk on screen. Arena
  evidence honesty: the three standard smokes measure arena_growths=0 on the final
  binary; a forced `.free_all` per-frame reset still measures 0 (proving the baseline is
  the pre-reset watermark — a post-reset baseline would have counted ~900), and a
  12-visible-hunk document with 915 control-draw frames also measures 0, because every
  streaming frame's Myers trace (O((n+m)²) isizes) sets the retained watermark far above
  review-phase label allocations. Oracles unchanged: `nitro morph` (anchored=7B,
  rediff_start=7, typewriter_runs=6, delete_runs=2, insert_runs=6, morphs=6,
  prefix_wiggle=0B, final_match/committed=true, arena_growth=0); `nitro ghost` and
  `nitro stream` byte-identical; `replay 7 500` → 14787283938390550478 /
  3303601275975989653 / 355; `replay 42 1000` → 16639508288403462086 / 7361550693311097886
  / 667; plain `run --frames 1` has no edit tail and no DBG-ENV line.
- Notes/deviations: (a) the handoff's "does not compile" premise was stale —
  `diff.max_codepoints`/`max_runs` had already landed and the tree built green at
  309/309, so task 1 reduced (per the user's correction) to the freeze guard + doc
  comment. (b) frame p99 today (0.20–1.88ms) sits above the previous entry's 0.22–0.99ms
  range under current host load (p50 0.07–0.09ms; the 5ms contract holds); `--frames 1`
  p99 9.81ms is first-frame Vulkan/atlas warmup on a single sample. (c) file-backed
  sessions open with the cursor at the document END, so off-screen-hunk smokes must put
  the hunks at the TOP with filler below (the first far-apart attempt put them at the
  bottom and was inconclusive for exactly this reason). (d) `hunk_arena_growths > 0` is
  only reachable when a review frame allocates more than every prior streaming frame;
  the Myers trace makes that structurally near-impossible, so 0 is the honest steady
  answer. (e) `.nitro-lock` files linger after clean exits (pre-existing pattern).

## 2026-09-06 — Phase 4: inline per-hunk streamed-edit review
- Phase: 4 — Goal: Per-hunk accept/reject UI drawn inline
- Did: replaced the streaming controller's terminal auto-commit with a real review lifecycle;
  froze maximal adjacent non-equal Myers runs into fixed-capacity UTF-8-safe hunks; added
  independent accept/reject composites, wrapping selection navigation, stale-range discard, and
  one-transaction mixed commit with reject-all/no-op history preservation. Added compact selected
  and accepted/rejected/unresolved hunk chips plus state-colored bytes inside the content scissor;
  Alt+Up/Down navigate, Alt+Enter accepts, Alt+Backspace rejects. Added conditional hunk RunStats
  (total/accepted/rejected/control frames/arena growth), whole-document `--edit-all`, and
  post-render `--edit-decisions`; removed the accidental `DBG-ENV` stderr print. Added permanent
  invariants for exact two-hunk mixed bytes + one undo, reject-all generation stability, UTF-8 pure
  insert/delete, and stale review discard.
- Changed/deleted: modified src/editor/streaming.zig, src/editor/staging.zig, src/editor/run.zig,
  src/core/harness.zig, src/platform/sdl.zig, src/main.zig, GOAL.md, AGENTS.md, PROGRESS.md; no
  files created or deleted.
- Verified: `zig fmt --check src/editor/streaming.zig src/editor/staging.zig src/editor/run.zig
  src/core/harness.zig src/platform/sdl.zig src/main.zig` clean; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig build test --summary all` → 309/309 pass (281
  src + 28 sidecar). Actual ReleaseFast SDL/Vulkan runs, each `--frames 1600 --file ... --edit
  $'alpha new\nkeep\nomega new\n' --edit-all`: decisions `ar` → hunks=2 accepted=1 rejected=1,
  committed=true, frame p99=0.22ms, input p99=0.04ms; `aa` → 2/2 accepted, committed=true,
  frame p99=0.32ms, input p99=0.06ms; `rr` → 2/2 rejected, committed=false, frame p99=0.99ms,
  input p99=0.05ms. All reported control_draw_frames=2 and arena_growths=0; `cmp` matched exact
  mixed/accepted/original expected files and `test ! -e FILE.nitro-wal` passed for all three.
  `nitro morph` unchanged (anchored=7B, rediff_start=7, typewriter_runs=6, delete_runs=2,
  insert_runs=6, morphs=6, prefix_wiggle=0B, final_match/committed=true, arena_growth=0);
  `nitro stream` and `nitro ghost` outputs unchanged. Replay fingerprints unchanged:
  7/500 → 14787283938390550478 / 3303601275975989653 / 355; 42/1000 →
  16639508288403462086 / 7361550693311097886 / 667. A non-edit `run --frames 1` retained the
  prior stats shape with no edit tail and no `DBG-ENV` line.
- Notes/deviations: no `nitro hunks` command was added because controller tests plus real
  SDL/Vulkan file-backed runs provide the history, byte, persistence, render, and latency oracles.
  Review metadata is capped at 2048 hunks (the Myers plan already caps total codepoints at 4096);
  proposals beyond an existing bound degrade by discarding review. The unthrottled offline loop
  still needs generous frame counts for springs to accumulate time; interactive 60Hz behavior is
  unchanged.

## 2026-09-06 — Hyprland test-window routing retargeted to workspace 10
- Phase: infra — Goal: correction to the same-day routing entry below (append-only: new entry,
  history preserved)
- Did: the user retargeted the routing rule in `~/.config/hypr/hyprland.lua` from workspace 1 to
  workspace 10: `o.window({ class = "nitro" }, { workspace = "10 silent", no_focus = true,
  no_initial_focus = true })`. Rationale: workspace 10 is the slot the user's Super+0 keybind
  shows — Omarchy's tiling.lua maps Super+0 → `hl.dsp.focus(workspace="10")` and the bar labels
  that slot "0" — so the agent's smoke windows are one Super+0 away without disturbing the
  current view. AGENTS.md's Test-window routing paragraph updated to match.
- Verified (live): a nitro smoke client appeared on workspace id 10 (hyprctl -j clients); the
  focused window stayed on the user's game on workspace 4 and the view never switched;
  `hyprctl configerrors` clean. The workspace-0 finding stands: Hyprland 0.56.2 has no workspace
  0, and a `"0 silent"` request silently degrades to workspace 1 — that is why the earlier
  attempt landed on 1 and why the rule now targets 10 explicitly.
- Changed/deleted: repo source untouched; only AGENTS.md and PROGRESS.md were modified.
- Notes/deviations: the "observe smoke windows on workspace 1" note in the earlier entry is
  superseded — smoke windows live on workspace 10 now. Class-`nitro` caveat unchanged.

## 2026-09-06 — Hyprland test-window routing (agent smoke windows)
- Phase: infra — Goal: keep agent-launched GUI smokes from disturbing the user's foreground work
- Did: documented (AGENTS.md, Commands section) the user window rule that routes agent-launched
  nitro windows away from the foreground: `~/.config/hypr/hyprland.lua` maps window class
  `nitro` to `workspace = "1 silent", no_focus = true, no_initial_focus = true`, so smoke windows
  (SDL/Vulkan open in every `run` invocation) open hidden on workspace 1 and never take focus.
  Empirically established on Hyprland 0.56.2 that workspace 0 does not exist: a rule requesting
  `"0 silent"` loads with clean configerrors, but the client is silently placed on workspace 1
  and no workspace 0 is ever created — 1 is the effective quiet workspace. Verified the intended
  behavior end to end: the active window stayed on the user's game workspace (focus never moved
  to nitro) and the compositor view never switched while smokes ran.
- Changed/deleted: repo source untouched — this is a user-side Hyprland config rule outside the
  repository; only AGENTS.md and PROGRESS.md were modified.
- Verified: launched `run` smokes repeatedly during the streaming-edit work; hyprctl showed the
  nitro client on workspace 1 with no focus taken, the focused window unchanged on the game
  workspace, and `hyprctl configerrors` clean (including for the rejected "0 silent" variant).
- Notes/deviations: the rule keys on the window class `nitro`; renaming the binary changes the
  class and would bypass the routing. If a future task needs to observe or focus smoke windows,
  do it via `hyprctl -j clients` on workspace 1, not by disabling this rule.

## 2026-09-06 — Phase 4: streaming AI edits (controller, live wiring, proof)
- Phase: 4 — Goal: Streaming AI edits (token typewriter, deletion collapse, char-diff morph,
  stable anchoring; adversarial-stream tests)
- Did: (1) Turn-1 coherence: registered editor/streaming.zig; rewrote the controller's animation
  model — a keyed span table (kind + absolute byte offset) so unchanged runs keep their in-flight
  spring across dirty re-diffs, new runs begin, disappeared runs drop; at-rest spans persist until
  their bytes leave the plan (delete spans hold scale 0 until commit); capacity eviction mirrors
  anim.Animator (oldest insert first); commit decided by step() alone (terminal + fully revealed +
  settled), never gated on a render; fixed collectDelete segment-start columns; staging.rebase lost
  its vestigial parameters. (2) Turn-2 wiring: Ctrl+E → requestEdit → controller.begin on the
  cursor's line; chunk/done/failure/sidecar-exit routing by request id; generation/cursor
  invalidation; composite preview drives visible lines, controller.lineSpans drives spans
  (staged_color semantics, highlight/diagnostics suppressed); Escape dismisses; ghost suppressed
  while an edit streams; RunStats edit_* fields in a conditional stats segment; `nitro morph`;
  `--edit`/`--edit-revise` offline smokes with deterministic chunking + mid-stream revise.
  (3) Turn-3 proof: measured the streamed-edit path (frame p99 0.10–0.13ms ReleaseFast, far under
  the 5ms contract; input-process→submit p99 0.07ms/120 samples on the typed reference run);
  H5 stress on a 672KB C file — active edit p50 0.25ms p99 0.27ms vs no-edit baseline p50 0.30ms
  p99 0.39ms, no regression, no windowed preview needed; crash-safety E2E — kill -9 the sidecar
  mid-stream (editor survives, proposal discarded, file intact, clean self-exit) and kill -9 the
  editor mid-stream (file unchanged, no WAL, staged bytes never journaled, reopen clean). The E2E
  exposed a real ghost-phase bug: the Io spawn layer hands children an EMPTY environment, so the
  sidecar never saw API keys (missing_api_key); fixed by installing the parent environment
  explicitly (Client.child_environ, built in main.zig). Also fixed en route: reconcile could write
  past the fixed span table when a matched span arrived at capacity (caught by the new eviction
  test). (4) Docs: GOAL checkbox, AGENTS commands, this entry.
- Changed/deleted: created none (streaming.zig/staging.zig/diff.zig landed in the prior session);
  modified src/editor/run.zig, src/main.zig, src/ai/client.zig, src/core/harness.zig,
  src/platform/sdl.zig, src/editor/root.zig, src/editor/streaming.zig, src/editor/staging.zig,
  GOAL.md, AGENTS.md, PROGRESS.md; no files deleted.
- Verified: `zig fmt --check` clean on all touched files; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig build test --summary all` → 305/305 pass
  (277 src + 28 sidecar; +14 vs the 291 baseline). `nitro morph` → anchored=7B rediff_start=7
  typewriter_runs=6 delete_runs=2 insert_runs=6 morphs=6 prefix_wiggle=0B final_match=true
  committed=true arena_growth=0. `nitro stream` / `nitro ghost` byte-identical claims; replay
  fingerprints unchanged (7/500 → 14787283938390550478 / 3303601275975989653 / 355; 42/1000 →
  16639508288403462086 / 7361550693311097886 / 667). Stats line byte-identical for non-edit
  invocations (no edit segment unless edit evidence exists). Crash E2E numbers above.
- Notes/deviations: the un-throttled headless loop accumulates spring time slowly (~0.23ms dt per
  frame on this host), so `--edit` smokes need generous --frames (≥1600) before commit lands; a
  real 60Hz session settles in ~0.3s of wall time. Ctrl+E E2E used a local fake-SSE provider
  (wtype keyboard injection was blocked by compositor window-focus automation); no real model
  backend was exercised. `--edit` + `--type` is deliberately unguarded: typing changes the
  generation, which invalidates the streamed edit exactly like live typing would. The pre-existing
  `run --file` exit leak (LSP uri allocPrint) reproduces without --edit and is left as a residual.


## 2026-09-05 — Phase 4: ghost-text review fixes (degrade-not-die, CLI guard, teardown hardening)
- Phase: 4 — Goal: Ghost-text completions (multi-line, spring fade-in)
- Did: src/editor/run.zig — honest comment rewrite on the ghost controller (request assembly is
  the documented allocation exception, same v1 posture as LSP didChange); issueCompletion now
  degrades instead of killing the editor (one stderr line per session via
  completion_warning_reported; the requested generation/cursor is marked on failure to prevent
  retry-spin). src/main.zig — new guard rejecting --ghost + --ai-model (mirrors the --stream
  mutual-exclusion guard, clean exit before Vulkan init). src/ai/client.zig — attachWorker
  errdefer now calls worker.deinit() before destroy on Thread.spawn failure, plus an
  editor-tree-only import comment. AGENTS.md — repo-layout descriptions updated (core/ + shared
  SPSC primitive, editor/ + ghost completions, lsp/ transports shared, ai/ + editor-side client,
  main.zig + stream,ghost).
- Changed/deleted: modified src/editor/run.zig, src/main.zig, src/ai/client.zig, AGENTS.md,
  PROGRESS.md; no files created or deleted.
- Verified: gate re-run all green: `zig fmt --check` clean; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig build test --summary all` → 291/291 pass.
  `nitro ghost` identical output; `run --ghost` smoke identical claims (ghost_frames=120
  ghost_lines=3 ghost_accepted=true). New guard exercised: --ghost + --ai-model prints
  "--ghost and --ai-model are mutually exclusive..." + usage, exit 0, no window. Replay
  fingerprints unchanged: `replay 7 500` → 14787283938390550478 / 3303601275975989653 / 355;
  `replay 42 1000` → 16639508288403462086 / 7361550693311097886 / 667.
- Notes/deviations: no stats-line or behavior drift on normal paths (verified via unchanged
  smoke/replay outputs).

## 2026-09-05 — Phase 4: ghost-text completions (multi-line, spring fade-in)
- Phase: 4 — Goal: Ghost-text completions (multi-line, spring fade-in)
- Did: Sidecar client (src/ai/client.zig): worker-threaded stdio JSON-lines over child pipes
  reusing src/ai/protocol.zig parse/write with zero new wire code; fixed SPSC result events via
  the SPSC primitive moved to src/core; request-id staleness drops by comparison. Ghost layer
  (src/editor/ghost.zig): request+generation+cursor triple guard, bounded setup-reserved preview
  buffer, critically damped opacity spring fade-in, arena-owned previewBytes composition, accept
  as ONE insertText transaction, Escape/typing/supersede cancellation. run.zig wiring:
  Ctrl+Space or a 450ms idle debounce when --ai-provider/--ai-model are configured; preview
  renders inline multi-line dimmed. Offline paths: `nitro ghost` deterministic lifecycle demo
  and `run --ghost TEXT --ghost-accept-frame N` smoke.
- Changed/deleted: created src/editor/ghost.zig, src/ai/client.zig; moved src/lsp/spsc.zig →
  src/core/spsc.zig; modified src/core/root.zig, src/core/harness.zig, src/platform/sdl.zig,
  src/editor/root.zig, src/editor/run.zig, src/main.zig, src/lsp/root.zig, src/lsp/client.zig,
  src/tests.zig, AGENTS.md, GOAL.md, HANDOFF.md, PROGRESS.md.
- Verified: `zig fmt --check` clean on all 12 touched source files; `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig build test --summary all` → 291/291 pass
  (263 src + 28 sidecar), 0 fail. `./zig-out/bin/nitro ghost` → lines=3 rope_unchanged=true
  fade=0.053->1.000 monotonic=true replaced=true stale_drops=1 cancellations=1 accepted=true
  generation=3, exit 0. `run --frames 240 --ghost $'first line\nsecond line\nthird line'
  --ghost-accept-frame 120` → ghost_frames=120 ghost_lines=3 ghost_alpha=0.000->0.216
  ghost_accepted=true, exit 0. File-backed smoke: temp 33-byte .c file,
  `run --frames 600 --file <tmp> --ghost $'one\ntwo\nthree' --ghost-accept-frame 200` →
  ghost_accepted=true and the file afterwards contains the accepted three-line text appended
  after the original content. Replay fingerprints unchanged: `replay 7 500` →
  14787283938390550478 / 3303601275975989653 / 355; `replay 42 1000` →
  16639508288403462086 / 7361550693311097886 / 667.
- Notes/deviations: sidecar death disables ghost without respawn; ghost never mutates
  rope/history until accept; preview bounded by max_completion_bytes; X11 real presentation
  timing and live IME daemon residuals unchanged. No model backend was exercised (offline
  verification only; --ai-provider/--ai-model paths compile and are wired but need a live
  provider to exercise).

## 2026-09-05 — Phase 4: sidecar binary (SSE providers → versioned JSON-lines stdio)
- Phase: 4 — Goal: Sidecar binary: provider streaming (SSE) → JSON-lines stdio protocol; versioned
  schema shared via comptime-imported module; cancellation semantics; API keys via env/config
- Did: The versioned editor↔sidecar wire schema lives in src/ai/{root,protocol,jsonlines}.zig
  (protocol v1; `\n`-framed JSON lines; every message carries `"v"`; version mismatch is an explicit
  terminal error + exit 1; exactly one terminal (`done`/`error`) per request id ever; unknown,
  duplicate, and stale ids are dropped, stale get one `stale_id` terminal). The sidecar binary is
  sidecar/src/main.zig + sidecar/src/session.zig: stdio pump, handshake hello→ready with capabilities
  + authenticated providers, bounded 8-slot request table, one worker thread per generate, and
  std.http.Client TLS with incremental (never buffered) body reads → sidecar/src/sse.zig parser →
  sidecar/src/provider.zig StreamDecoder → `chunk` lines flushed per message. Cancellation:
  `cancel {id}` sets an atomic slot flag and shuts the provider socket down, waking a kernel-parked
  read; the worker emits that id's single terminal and the session stays healthy. Providers: openai,
  anthropic (SSE event dialect), openrouter, llama_cpp. Keys come from env (OPENAI_API_KEY /
  ANTHROPIC_API_KEY / OPENROUTER_API_KEY) or NITRO_SIDECAR_CONFIG JSON, env wins; keys are wiped
  after use and `redact()`ed out of any provider-derived error text. std.http exists ONLY in the
  sidecar (risk #10). build.zig: `ai` module from src/ai/root.zig comptime-imported by the sidecar;
  sidecar test step wired into `zig build test`.
- Changed/deleted: created src/ai/root.zig, src/ai/protocol.zig, src/ai/jsonlines.zig,
  sidecar/src/main.zig, sidecar/src/session.zig, sidecar/src/sse.zig, sidecar/src/provider.zig;
  modified build.zig, AGENTS.md, GOAL.md, PROGRESS.md; no files deleted.
- Verified: `zig build` and `zig build -Doptimize=ReleaseFast` → exit 0. `zig build test --summary
  all` → 285/285 pass, 0 fail, 0 leaks (257 src + 28 sidecar; sidecar tests run an in-process
  std.http.Server on 127.0.0.1:0 — offline, deterministic: handshake ordering, OpenAI/Anthropic
  chunk-boundary-hostile streams dribbled in 1–7 byte writes, junk-frame recovery, cancel latency,
  stale/duplicate ids, version mismatch, HTTP 500 / missing key / invalid base URL). `zig fmt
  --check` clean (build.zig, src/ai/*, src/tests.zig, sidecar/src/*). Real-binary E2E (child
  process, JSON lines over pipes, local SSE fake provider): handshake `ready` with capabilities;
  OpenAI-shaped stream → 2 chunks (seq 0,1) "Hello, E2E world" then done{stop,usage};
  Anthropic-shaped → 2 chunks "Bonjour E2E" then done{stop,usage}; never-ending stream → first
  chunk observed, cancel → done{finish_reason:cancelled} ~0.4ms after the cancel line; a subsequent
  request on the same process streamed fully and finished; sidecar exit 0.
- Notes/deviations: keys are env-first over NITRO_SIDECAR_CONFIG and never persist anywhere;
  std.http is confined to the sidecar per risk #10. Editor-side consumption (ghost text, streaming
  AI edits, per-hunk accept/reject UI) remains — Phase 4 is not done.

## 2026-09-05 — risk #5 residual closed: device-loss fault injection + verified recreate path
- Phase: 1 — Goal: Vulkan device-loss recreate path fault-injected and verified (risk #5 residual)
- Did: src/gpu/vulkan.zig gained a FaultInjector (env `NITRO_FAULT_DEVICE_LOST=<frame>`,
  `NITRO_FAULT_DEVICE_LOST_SITE=fence|acquire|submit|present` — default submit,
  `NITRO_FAULT_DEVICE_LOST_REPEAT=<n>` — default 1; parsed once at init, fail-closed on any garbage
  spec; disarmed frame-path cost is one integer compare). faultFires() wraps all four call sites
  (fence/acquire/submit/present), substituting a real VK_ERROR_DEVICE_LOST VkResult so the mapping →
  recoverFromDeviceLoss (device-scoped destroy + re-init, instance/surface survive) → counted
  recovery → frame dropped is the identical path a real driver reset takes.
  RunStats.device_lost_recoveries is surfaced in the stats line (src/editor/run.zig). gpu tests are
  now registered in src/tests.zig (they previously were not built).
- Changed/deleted: modified src/gpu/vulkan.zig, src/editor/run.zig, src/tests.zig, AGENTS.md,
  GOAL.md, PROGRESS.md; no files deleted.
- Verified: `zig build`, `zig build -Doptimize=ReleaseFast` exit 0; `zig fmt --check` clean on the
  three touched files; `zig build test --summary all` → 285/285, 0 fail. Each site
  (fence/acquire/submit/present) with `NITRO_FAULT_DEVICE_LOST=120 … run --frames 300 --type
  "hello world"`: exit 0, recovery #1 logged, device_lost_recoveries=1; frame p50 0.05–0.08ms,
  p99 0.67–0.99ms. Stress `_REPEAT=25`: device_lost_recoveries=25, exit 0. Control (env unset):
  device_lost_recoveries=0, frame p50 0.08ms p99 2.01ms. Replay fingerprints unchanged: `replay 7
  500` → 14787283938390550478 / 3303601275975989653 / 355; `replay 42 1000` →
  16639508288403462086 / 7361550693311097886 / 667.
- Notes/deviations: the injected VkResult takes the exact production recovery path, so a real
  driver reset is now exercised end to end on demand; the env vars are documented in AGENTS.md
  Commands.

## 2026-09-05 — Phase 4: crash-safe persistence prerequisite
- Phase: 4 — Goal: Crash-safe persistence (write-ahead from rope snapshots, debounced)
- Did: Added `Rope.contentSnapshot`, an allocation-free O(1) content-only root pin whose refcount
  lifetime stays on the owner thread while a worker may read immutable nodes. Added
  `src/editor/persistence.zig`: bounded SPSC snapshot/completion handoff; immediate per-generation
  versioned WAL records (SHA-256 base/payload hashes plus session identity); 250ms-debounced source
  checkpoints; clean-shutdown flush; startup recovery/stale-WAL cleanup; bounded retry while the
  newest snapshot remains pinned; and finite conflict handling. Filesystem hardening holds an
  exclusive per-source lock, rejects non-regular/symlink sources, uses unique exclusive 0600
  same-directory temps, syncs files plus the real parent-directory fd, preserves source mode and
  safe ownership, strips setuid/setgid if foreign ownership cannot be reproduced, caps payloads at
  the existing 16 MiB file-open limit, and binds every checkpoint to the exact session/base/payload.
  Integrated file-backed loading/recovery and generation scheduling into `run.zig` after ordinary
  input and staged commits; staged previews never enter the journal. Async persistence errors keep
  the interactive document alive and retry; a close is refused until flush succeeds.
- Changed/deleted: created `src/editor/persistence.zig`; modified `src/buffer/rope.zig`,
  `src/editor/root.zig`, `src/editor/run.zig`, `AGENTS.md`, `GOAL.md`, `PROGRESS.md`; no files deleted.
- Verified: `zig fmt src/buffer/rope.zig src/editor/persistence.zig src/editor/root.zig
  src/editor/run.zig` and the matching `zig fmt --check` → clean. `zig build test --summary all` →
  229/229 pass, 0 fail; `zig build` and `zig build -Doptimize=ReleaseFast` → exit 0. Supervised
  ReleaseFast crash smoke opened a 14-byte C file, continuously typed 4,000 sequential `/*eNNNN*/`
  records, produced a 14.4 KiB WAL while the source stayed unchanged, then received SIGKILL after
  11.7s; reopening with `run --frames 5 --file ...` exited 0, restored the durable WAL payload to a
  14,660-byte source, and removed the WAL. Persisted-input smoke:
  `run --frames 600 --file .../latency.txt --type <288 ASCII bytes>` → frame p50 0.08ms, p99 0.97ms,
  max 1.03ms; input-process→submit p99 1.20ms over 120 samples; source grew exactly 17→305 bytes and
  no WAL remained. `replay 7 500` unchanged at 14787283938390550478 / 3303601275975989653 / 355;
  `replay 42 1000` unchanged at 16639508288403462086 / 7361550693311097886 / 667.
- Notes/deviations: Persistence currently supports regular files up to 16 MiB, matching `--file`;
  a second Nitro session for the same source is rejected instead of sharing a journal. The durable
  process-crash recovery path is now the gate the sidecar must use; provider/sidecar work remains the
  next roadmap item. The zero-byte `.nitro-lock` file is persistent by design; the OS lock is held
  only for the live session.

## 2026-09-05 — Phase 3: LSP client (stdio JSON-RPC) + clangd diagnostics in the editor
- Phase: 3 — Goal: LSP client (diagnostics, hover, completion basics)
- Did: src/lsp/{jsonrpc,protocol,position,client,spsc}.zig — Content-Length framed JSON-RPC with
  partial/garbage-stream recovery; UTF-16↔byte position mapping with CRLF/CR/LF terminators and
  surrogate-snap semantics (oracle property tests); worker-threaded client over a Transport seam with
  SPSC handoff both directions, singly-owned ring payloads, generation counters + deadlines (stale
  diagnostics/responses dropped by comparison), initialize/didOpen/didChange full sync, hover and
  completion request plumbing, cancellation, and JSON-RPC -32601 MethodNotFound answers to
  server→client requests; PipeTransport over child fds (poll-based read, raw linux write) with a
  Client.spawn factory that owns child + Io.Threaded + worker teardown. Editor integration in
  run.zig: `--file` with a C-family extension spawns clangd, handshake → didOpen → 300ms-debounced
  full didChange (version = doc_version) → diagnostics snapshotted to byte spans (view-side
  staleness gate on display generation) → severity underlines drawn as solid quads; server_exited
  freezes all syncing without respawn; teardown on every exit path. Fixed during cutover:
  PipeTransport.write did not compile on Zig 0.16 (std.posix.write removed), Client.spawn's errdefer
  captured a const local; a real /bin/cat child test now forces the write-path analysis.
- Changed/deleted: created src/lsp/spsc.zig, src/lsp/jsonrpc.zig, src/lsp/position.zig,
  src/lsp/protocol.zig, src/lsp/client.zig; modified src/lsp/root.zig, src/editor/run.zig (LSP
  integration; the temporary editor-side transport shim was deleted in favor of the lsp API),
  src/main.zig (--file), AGENTS.md, GOAL.md, PROGRESS.md; no files deleted.
- Verified: `zig build test --summary all` → 212/212 pass, 0 fail, 0 leaks (38→40 lsp tests
  including the real-child /bin/cat transport test; +4 editor helper tests); `zig build` and
  `zig build -Doptimize=ReleaseFast` exit 0; `zig fmt --check` clean. Live clangd 22.1.8:
  `run --frames 900 --file /tmp/diag.c` (intentional missing semicolon) → lsp_diag_spans=2
  lsp_diag_frames=373, frame p99 2.15ms over the 900-frame window (includes the documented
  first-frame outlier; steady state ≈1.1ms); Phase 3 DoD typed smoke (ReleaseFast, 40000 frames,
  20 statements typed, highlights + diagnostics live): frame p50 0.09ms p99 1.40ms max 1.51ms,
  input-process→submit p99 1.29ms (n=120), lsp_diag_spans=21 lsp_diag_frames=37075. `replay 7 500`
  unchanged (14787283938390550478 / 3303601275975989653 / 355); `replay 42 1000` →
  16639508288403462086 / 7361550693311097886 / 667 (the rope-fix fingerprint from the entry below).
- Notes/deviations: diagnostics render only after the debounce fires and the snapshot generation
  matches the display generation, so short runs ending inside the debounce window legitimately show
  lsp_diag_frames=0; full-document sync copies the text once per change (accepted v1 cost);
  server→client requests are answered MethodNotFound — no workspace/configuration support yet;
  Client stays value semantics (the editor's heap wrapper frees the struct).

## 2026-09-05 — Phase 3: tree-sitter incremental highlighting on the rope
- Phase: 3 — Goal: tree-sitter incremental highlighting
- Did: vendored tree-sitter v0.26.13 (C runtime) and tree-sitter-c v0.24.2 (grammar), hash-pinned in
  vendor/VENDOR.md. src/editor/highlight.zig: all tree-sitter state (parser/tree/query/cursor + a
  private byte buffer) lives on one worker thread; the frame thread receives per-op events through a
  new commands.History MutationObserver (fires on apply/undo/redo after the rope op succeeds —
  decision #15), coalesces them into inline TSInputEdit records in a bounded lock-free SPSC ring,
  and drains results with strict generation comparison (risk #6). Chained ts_tree_edit + incremental
  reparse per request; oversized inserts (>32B) or chain poisoning fall back to a documented rare
  full-reparse path. A minimal predicate-free adaptation of the grammar's highlights.scm maps
  captures to TokenKind → a fixed 8-color palette painted through the existing glyph color
  parameter; per-codepoint lineKinds mapping with overlap precedence. run.zig lifecycle plus
  `--file` seeding (including an h.refreshDisplay() fix so the display list reflects the seeded
  generation). REAL BUG FIX: rope insertNode with at == length inserted at the LAST LEAF'S START
  instead of its end, corrupting multi-leaf appends; fixed in src/buffer/rope.zig
  (found=false ⇒ off -= children[idx].bytes) with a regression test that fails pre-fix. The old
  replay 42/1000 fingerprint encoded the corrupted content.
- Changed/deleted: created src/editor/highlight.zig, vendor/tree-sitter/**, vendor/tree-sitter-c/**;
  modified build.zig, vendor/VENDOR.md, src/buffer/rope.zig, src/editor/{commands,state,root,run}.zig,
  src/main.zig, AGENTS.md, GOAL.md, PROGRESS.md; no files deleted.
- Verified: `zig build test --summary all` → 206/206 at landing (210 after the integration's helper
  tests), 0 fail; property test proves incremental tokens == from-scratch reparse tokens over 120
  seeded randomized edits through the real command layer; TSInputEdit chains verified across
  multi-byte UTF-8 (2-byte and 4-byte codepoints, insert/delete/backspace); threaded worker
  end-to-end test; generation staleness drop test. `zig build`, `zig build -Doptimize=ReleaseFast`,
  `zig fmt --check` all clean. Live ReleaseFast smoke: seeded 596B C file + 172-char typed stream →
  frame p50 0.10ms p99 1.00ms max 1.11ms, input-process→submit p99 0.86ms (n=120). `replay 7 500`
  byte-identical (14787283938390550478 / 3303601275975989653 / 355); `replay 42 1000` NEW fingerprint
  16639508288403462086 / 7361550693311097886 / 667 (pre-fix content was corrupt; do not "restore"
  the old hash).
- Notes/deviations: rope refcounts are non-atomic, so the worker never touches the rope — it owns a
  private byte buffer and receives ownership-transferring edit records; worker wakeup is an adaptive
  50µs–2ms sleep-poll (Zig 0.16 has no Io-free semaphore); upstream's ALL-CAPS @constant rule is
  dropped (its regex predicate is unsupported); C grammar only — a Zig grammar is deliberately out
  of Phase 3 scope.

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
