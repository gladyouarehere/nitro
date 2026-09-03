# PROGRESS — nitro work log

## Current Status

- **Phase:** 0 — Foundation (not started)
- **Next up:** repo scaffold, pinned Zig toolchain, `build.zig`, dependency plan (see GOAL.md → Phase 0)
- **Working code:** none yet
- **Blockers:** none

## Log

> Newest first. Append-only — see AGENTS.md rule 5 for entry format. Fix mistakes with a new entry.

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