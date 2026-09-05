# PROGRESS — nitro work log

## Current Status

- **Phase:** 4 — AI-native editing; crash-safe persistence, sidecar binary, and
  multi-line spring-faded ghost-text completions complete; next roadmap item:
  streaming AI edits
- **Working code:** the editor now owns a worker-threaded sidecar client with fixed
  SPSC result events and double staleness guards (latest request id plus document
  generation/cursor seam). Ctrl+Space or a 450ms idle debounce requests a
  completion when configured; streamed multi-line ghost bytes render inline from
  frame-arena previews with a critically damped opacity spring, never touching the
  rope/history; Tab accepts through one typed insert transaction and the existing
  persistence schedule, while Escape/ordinary input/replacement cancel cleanly.
  `nitro ghost` and `run --ghost` exercise the lifecycle offline. The sidecar and
  crash-safe WAL/checkpoint path remain complete, as do tree-sitter highlighting,
  clangd diagnostics, and all prior phases.
- **Blockers:** none on the roadmap. Residuals (deferred, tracked): X11 real presentation timing,
  live IME daemon check; server→client requests are answered MethodNotFound (no workspace/
  configuration support yet); full-document didChange sync copies the text once per change (v1,
  documented).

## Log
> Newest first. Append-only — see AGENTS.md rule 5 for entry format. Fix mistakes with a new entry.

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