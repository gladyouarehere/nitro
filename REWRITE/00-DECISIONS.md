# 00 — Settled migration decisions

These decisions are settled. Do not reopen them during a migration session. To change
one, write the reason into this file as a `REVISED YYYY-MM-DD` note under the decision,
and tell the user. Each decision lists the evidence it rests on, so a later agent can
re-check it (rule M1).

---

## D1. Three repositories, one dependency direction

- **Decision:** `nitrostack`, `nitroedit` and `nitroreverse`, as three git repositories,
  checked out side by side in `~/Projects/`. Dependencies point only from an app to the
  stack. The stack never imports app code, and the apps never import each other.
- **Why:** the user's request (2026-11-17): separate context per product, and one
  graphical stack for all future programs.
- **Consequence:** code needed by two apps lives in the stack, or is duplicated only
  temporarily and with a deletion goal. The only such duplicate is `nitroreverse/src/compat/`,
  which W-0.R deletes.
- **Enforcement:** each repo is its own Zig module. Zig rejects
  `@import("../x.zig")` above a module's root directory with `error: import of file outside
  module path`. Verified with Zig 0.17.0 on 2026-11-17 in a scratch project.

## D2. One frozen source commit

- **Decision:** every repo is extracted from `~/nitro` at SOURCE
  `0b1bfc4809e6e7940cf99a4461ef8df705975b17`. From now on `~/nitro` receives no feature work.
  It stays readable as the archive.
- **Why:** three extractions from one commit cannot disagree. A moving source would
  require re-filtering.
- **Consequence:** anything committed to `~/nitro` after SOURCE outside `REWRITE/` goes into
  the README's "Source delta" table and is ported by hand.

## D3. Zig 0.17.0 stays; no language rewrite

- **Decision:** all three repos pin Zig 0.17.0 (`minimum_zig_version = "0.17.0"`). There is
  no port to C, C++ or Rust.
- **Why:** user discussion of 2026-11-17. The 0.16 → 0.17 migration (`161ade10`) cost one
  session and about 440 changed lines in 41 files. A rewrite would throw away about 100k
  lines and the 883 tests that serve as the parity oracle.
- **Consequence:** a toolchain upgrade is one goal in each repo. Upgrade the stack first,
  then the apps.

## D4. Apps consume the stack as a sibling path dependency, pinned by a rev file

- **Decision:**
  - Each app's `build.zig.zon` declares `.nitrostack = .{ .path = "../nitrostack" }`.
  - Its `build.zig` takes `b.dependency("nitrostack", .{ .target = target, .optimize =
    optimize }).module("nitrostack")`.
  - Each app commits a one-line file `NITROSTACK_REV` holding the stack commit it was last
    verified against.
  - Each app has `tools/check-stack.sh`. It prints the sibling stack's `HEAD` and whether
    its tree is clean, and exits non-zero when `HEAD` differs from `NITROSTACK_REV` or the
    stack tree is dirty.
  - Agents run `tools/check-stack.sh` before committing an app. When the stack moved on
    purpose, they update `NITROSTACK_REV` in that commit.
- **Why:**
  - `zig fetch` rejects `git+ssh` (`error: unsupported URL scheme: git+ssh`, Zig 0.17.0,
    measured 2026-11-17). The remotes are ssh, and their visibility is unknown.
  - The user wants a `git pull` workflow for the stack.
  - A path dependency with C sources and translate-c modules builds correctly. Verified in
    a scratch project on 2026-11-17: the app printed `sum=5` through a C function compiled
    inside the dependency module.
- **Consequence:** a fresh machine needs all three repos checked out side by side. If the
  repos ever become public over https, switch to `git+https` URL + hash. For a local
  override, `zig build --fork=../nitrostack` exists in Zig 0.17.0 (`zig build --help`,
  line 102).

## D5. Keep git history with `git filter-repo`, on fresh clones only

- **Decision:** each repo starts as a `git clone --no-local --single-branch` of `~/nitro`,
  reset to SOURCE, then filtered with `git filter-repo --paths-from-file <list>`. The lists
  are in `05-MANIFEST.md`.
- **Why:** blame and `git log --follow` keep years of context. filter-repo keeps every
  commit that touched a selected path, with its message and date.
- **Facts:** `git-filter-repo` is **not installed** on this host (checked 2026-11-17). Arch
  package `extra/git-filter-repo 2.47.0-3`. The user installs it:
  `! sudo pacman -S git-filter-repo`.
- **Limit:** history from before a file's earlier rename is cut, unless the old path is
  also listed. This is accepted.
- **Never** run filter-repo in `~/nitro` (rule M3). It rewrites the repository in place.

## D6. Names: binaries, window app ids, CLI

| Program | Binary | Window app id (Wayland app_id / X11 class) | CLI |
|---|---|---|---|
| editor | `nitro` (+ `sidecar`) | `nitro` | unchanged |
| reverse | `nitro-re` | `nitro-re` | `nitro re X` → `nitro-re X`; bare `nitro-re` opens the project menu (as `nitro re` does today) |
| stack sample | `nitrostack-demo` | `nitrostack-demo` | was `nitro demo` |

- **Why:** the user's muscle memory and installed launcher keep working for the editor,
  and the RE commands map one to one. Today the window class comes from the binary name
  (`~/nitro/AGENTS.md` lines 820–823 say renaming the binary changes the class). An
  explicit app id keeps routing rules predictable.
- **Consequence:**
  - S-A3 adds an `app_id` option to `platform.Window` and `App`.
  - `with-routing.sh` gains a `--class` option (S-A6).
  - nitroedit keeps `re` in its reserved-subcommand list and prints a one-line
    "moved to nitro-re" error (exit 2). Otherwise `nitro re` would open a file named `re`.
    It contains no import of reverse code.
- Open question Q3 in README can rename `nitro-re`. Until answered, use `nitro-re`.

## D7. On-disk paths and environment variables do not change

- **Decision:** no data migration. The following keep their exact paths:
  - Editor: `~/.config/nitro/` (`ui.json`, `sessions/`, `auth.json`, `language-support/`,
    `init.lua`, `plugins/`) and `~/.local/share/nitro/` (lsp, go, tree-sitter, python
    tools).
  - RE: `${XDG_CONFIG_HOME:-~/.config}/nitro/re/` (projects registry, preferences), the
    control socket under `$XDG_RUNTIME_DIR`, `~/.local/share/nitro/r2ghidra`, and hidden
    `.<binary>.nitro-re.json` files.
  - Variables `NITRO_RE_CONFIG`, `NITRO_RE_SOCKET`, `NITRO_RE_FIXTURES`, `NITRO_PYTHON`,
    `NITRO_FAULT_DEVICE_LOST*`.
- **Evidence:** `src/reverse/projects.zig` lines 1–5, 56–61, 99; `REVERSE_ENGINEERING.md`
  §Persistence (lines 576–622); `DEPENDENCIES.md` lines 202–238.
- **Why:** the user's existing projects, renames and sessions must open unchanged.

## D8. The in-process mode host is not carried over

- **Decision:** none of the three repos receives the following:
  - `src/framework/modes.zig` (889 lines), `src/framework/fiber.zig` (110) and
    `src/modes_setup.zig` (104);
  - the Programs/Running menu and the `Shift+Alt+E` / `Shift+Alt+R` program switching;
  - the `editor_mode`, `reverse_mode`, `program_editor` and `program_reverse` events, and
    the M-x `editor-mode` / `reverse-mode` commands;
  - the `c_ucontext` binding.
- **Why:**
  - A one-window host would need a fourth repo that depends on both apps.
  - It is the main runtime coupling: the process-wide cwd changes on every tab switch
    (`AGENTS.md` "Background workers must use absolute paths"), and the shared surface,
    renderer and font table are passed between programs.
  - `modes.zig` imports the editor's `harness.InputEvent`.
  - It is Linux-only (ucontext).
- **Consequence:**
  - The apps lose `modes.park()`, `hosted()`, `publishSurface()`, `publishOutlines()`,
    `setCwd()`, `requestQuit()` and `signature()` call sites. Phase A removes the hosted
    branches, keeping the standalone behaviour.
  - `Shift+Alt+R` in the editor becomes unbound. Today `keymap.zig` lines 279–281 map it to
    `program_reverse`; plain `Alt+R` stays `scheme_repl`.
  - A process-level replacement is optional (open question Q2).

## D9. Two phases, never mixed

- **Phase A (split):** behaviour is identical to SOURCE, except D6 renames and D8 removals.
  Verified by test-count parity, headless determinism hashes, golden captures and scripted
  smokes (README baseline).
- **Phase B (unify):** stack widgets implement the canonical behaviour from `04-WIDGETS.md`.
  The apps adopt them and delete their own implementations. Behaviour changes only in the
  ways `04-WIDGETS.md` lists under "changes vs today".
- **Why:** if a split and a behaviour change break something together, nobody can tell
  which caused it.

## D10. Widgets own their behaviour (the user's rule)

- **Decision:** every interactive component lives in nitrostack and owns all of its
  interaction:
  - key handling, mouse and wheel handling, timing (double-click, hover settle, caret
    blink), animation springs, hit testing, layout metrics and drawing;
  - colours, which come from stack theme tokens.

  An app supplies data (rows, labels, entries, text) and options from a closed list. It
  receives outcome events (`activated`, `opened`, `accepted`, `cancelled`, `changed`,
  `context_requested`, …).
- **Forbidden in apps:**
  - handling a widget's navigation keys or mouse gestures itself;
  - drawing a widget's parts itself;
  - hard-coding chrome colours;
  - overriding widget key bindings per app;
  - copying a widget "to tweak it".

  A needed variation is added to the stack widget as an option, with tests, and is then
  available to every app.
- **Allowed in apps:** the meaning of outcome events (what "opened" does), app commands
  and their key bindings outside widgets (M-x, vim, RE `x`/`d`/`h`), and content rendering
  inside a widget's content slot (for example source text inside a scroll view).
- **Why:** the user observed the same component behaving differently in the two programs,
  for example collapsing and expanding (`04-WIDGETS.md` §4). That happens today because
  `editor/picker.zig` is a model only ("drawing, key bindings, what an accepted entry does
  … belongs to the runner", lines 1–7), so every runner rebuilt the interaction.

## D11. Documents per repo; no copied history log

- **Decision:**
  - Each repo has `AGENTS.md`, `GOAL.md`, `PROGRESS.md`, `README.md`, `DEPENDENCIES.md`,
    `THIRD_PARTY.md` and `LICENSE`, plus its own reference documents: `EXTENDING.md` in
    nitroedit, `REVERSE_ENGINEERING.md` in nitroreverse.
  - Each new `PROGRESS.md` starts fresh. Its first entry names `nitro@0b1bfc48` as the
    prior history. The 6160-line nitro log is not copied.
- **Why:** context size is the reason for the split. The old log stays in `~/nitro` and in
  each repo's git history.
- **Consequence:** the old AGENTS rules are kept in every repo, in particular rules 1–11.
  The PROGRESS entry format and the performance contract stay identical.

## D12. Commit and push discipline

- The nitro rules 10 and 11 apply in every repo: commit and push every completed session;
  merge completed branches into `main` and push `main`.
- First push of each new repo: `git push -u origin main`, only after `git ls-remote
  origin` printed nothing (empty remote). If the remote has content, stop and ask (M10).
- Commit attribution follows the session's attribution instructions.

## D13. `main` is the primary branch in every new repo

The filtered history is checked out as `main`, with no other branches. Feature branches
are optional and get merged into `main` per rule 11.

## D14. `~/nitro` becomes the archive

After X-A1 `~/nitro` only receives `REWRITE/` status updates and the archive notice in
`README.md`. Nothing is deleted. Branch and merge policy for `feature/reverse-engineering`
stays with the user.

## D15. Platform scope

- **nitrostack:** Linux (Vulkan) and Windows (D3D12), as at SOURCE. The Windows cross build
  passed at SOURCE on 2026-11-17. `nitrostack-demo` must keep building for
  `x86_64-windows-gnu`.
- **nitroedit:** Linux and Windows, as at SOURCE (`build_windows.ps1`, ConPTY, D3D12).
- **nitroreverse:** Linux. A Windows build is not a goal. It has Unix-socket control,
  binutils and r2 workers. Do not add Windows work. If a Windows build happens to work,
  record that and nothing more.

## D16. The performance contract applies to all three repos

`~/nitro/GOAL.md` lines 24–36 (p99 input-to-photon < 5ms, zero frame-path allocations, no
blocking syscalls on the main thread, no reflow during animation, springs not tweens,
numbers over vibes) are copied verbatim into every repo's `GOAL.md`. The stack is
responsible for keeping them achievable. A widget that allocates on the frame path, or
animates with anything but a spring, is not done.
