# EXPERIMENTAL 00: settled decisions (X1–X17)

These are settled for the experiment. To change one, add a `REVISED YYYY-MM-DD` note under
it and tell the user. The main plan's D7 (paths), D16 (performance) and D17 (caching) apply
too.

---

## X1. Branches and starting points

- **nitrostack:** once S-A1 is done, create the branch in its own worktree (E9):
  `git -C ~/Projects/nitrostack worktree add -b experimental ~/Projects/nitrostack-experimental main`.
  The branch's first
  commit deletes the Zig sources, `build.zig`, `build.zig.zon`, `build_sdl3_sources.zig`,
  `vendor/SDL3/` (1453 files) and `vendor/Vulkan-Headers/`. It keeps
  `vendor/fonts/`, `vendor/stb/stb_truetype.h`, `vendor/SDL3-windows-3.4.14/` (for C-8),
  and `src/gpu/shaders/*.glsl` / `*.hlsl` as porting sources.
- **nitroreverse:** once R-A1 is done:
  `git -C ~/Projects/nitroreverse worktree add -b experimental ~/Projects/nitroreverse-experimental main`.
  The first commit
  deletes `src/*.zig` and `src/compat/`. It keeps `src/testdata/`, which moves to
  `tests/fixtures/src/`, plus `tools/build-fixtures.sh` and `REVERSE_ENGINEERING.md` as
  the behaviour spec.
- **Why:** agents on the branch see only the new code, which keeps context small. The
  reference stays one command away: `git show main:<path>`.
- **Pushing early is fine.** Pushing `experimental` before S-A8 / R-A7 also uploads the
  imported `main` history as the branch's ancestry. `main` itself is still pushed only by
  its own Phase A goal.

## X2. The parity oracle is the Zig reverse-engineering program at SOURCE

- Build it once:

  ```sh
  git -C ~/nitro worktree add ~/Projects/.oracle/nitro-source 0b1bfc48
  zig build -Doptimize=fast -Dsystem-install=false --prefix ~/Projects/.oracle/bin
  ```

  The second command runs in the worktree. Record the sha256 of
  `~/Projects/.oracle/bin/bin/nitro` in L-0.
- Use it as `~/Projects/.oracle/bin/bin/nitro re …`, always with temporary
  `NITRO_RE_CONFIG` and `NITRO_RE_SOCKET`.
- Once R-A7 is done, `nitroreverse` built from nitroreverse `main` is equivalent; either may
  be used. Record which one in each parity log.

## X3. The C stack: language and toolchain

- **C17** (`-std=c17`), compiled with `gcc` or `clang`, built with `make` and
  `pkg-config`. No C++, no CMake, no other build system.
- Warnings: `-Wall -Wextra -Wpedantic`, clean on both compilers.
- Debug and test builds run under `-fsanitize=address,undefined`.
- **Why:** the user's original wish for a minimal toolchain; a universal ABI any
  language can call (user discussion 2026-11-17); a stable language with no churn.

## X4. SDL3 from the system, SDL_gpu for rendering

- **Linux:** system SDL3 ≥ 3.2 via `pkg-config sdl3` (host: 3.4.18). All rendering goes
  through SDL_gpu.
- **Windows:** the vendored `vendor/SDL3-windows-3.4.14/` devel package (C-8).
- **What is lost** versus the raw renderers (accepted 2026-11-17):
  - bindless device addresses;
  - async compute overlap;
  - GPU timestamp and occlusion queries (SDL_gpu offers only fence queries:
    `SDL_gpu.h` 4089 at 3.2.16);
  - explicit device-loss recovery and its fault injection;
  - Vulkan display timing and HDR mastering metadata.
- **What stays:**
  - MAILBOX presentation (1253), `SDL_SetGPUAllowedFramesInFlight` (3824);
  - the scRGB `HDR_EXTENDED_LINEAR` swapchain composition (1286);
  - storage buffers and compute.

## X5. Shaders

- Sources are GLSL 450 in `shaders/`, ported from nitro `src/gpu/shaders/*.glsl`:
  `quad.vert`, `text.vert`, `glyph.comp`, `quad_text.frag`, `quad_solid.frag`,
  `image.frag`. The mesh shaders are only needed if a 3D view returns.
- Resource bindings follow SDL_gpu's SPIR-V set rules, documented in the vendored
  `SDL_gpu.h` 3.2.16:
  - graphics shaders (2366–2380): vertex set 0 = textures, then storage buffers; set 1 =
    uniforms. Fragment set 2 / set 3 likewise;
  - compute shaders (2261–2266): set 0 read-only resources, set 1 read-write, set 2
    uniforms.
- Compile to SPIR-V with `glslangValidator -V`. Commit the blobs, as nitro does.
- DXIL for Windows comes in C-8. Metal is not a goal.

## X6. Embedded assets, without extra tools

- The bundled font (`vendor/fonts/jetbrains-mono-nerd/JetBrainsMonoNerdFont-Regular.ttf`)
  and the shader blobs are compiled into the library as C arrays.
- The arrays are generated during the build by `tools/bin2c.c`, compiled first by the same
  compiler. No `xxd`, no `ld -b binary`.
- `libnitrostack.so` is self-contained.

## X7. C API rules (FFI first)

- **One header,** `include/nitrostack.h`, is the entire public API. It compiles as C17
  and as C++.
- **Naming:** everything is prefixed `ns_`.
- **Data:**
  - opaque handles for owned objects (`ns_app *`, `ns_tree *`, …), with explicit
    `_create` / `_destroy`;
  - plain structs, always passed **by pointer**, never by value. This is why CFFI needs
    no libffi;
  - fixed-width integers and `float`;
  - text as `const uint8_t *utf8, size_t len`, never NUL-terminated by contract.
- **Forbidden:** varargs, function-like macros required for use, callbacks, global
  mutable state outside the app object.
- **Errors:** functions return `ns_status` (an enum); `ns_last_error(app)` returns text.
- **Ownership:** the stack copies whatever it keeps. Pointers passed in are borrowed only
  for the duration of the call.
- **Versioning:** `ns_api_version()` and a `NS_API_VERSION` constant. Callers refuse a
  mismatch.

## X8. One thread calls the stack

Every `ns_` call happens on the thread that created the app. That must be the process
main thread, which SDL video requires. The stack starts no threads that call back into
callers.

## X9. Memory in the stack

- A per-frame arena inside the app holds transient frame data.
- Callers pass rows, labels and spans per frame; the stack copies what it keeps.
- No `malloc` in the frame loop after warm-up (D16 practice). A test runs a frame under a
  counting allocator.

## X10. Widgets

- Behaviour is `../04-WIDGETS.md`, canonical tables, verbatim. This is the same spec the
  Zig plan uses, so the decision survives whichever implementation wins.
- Focus follows the pointer between panes (main D19, 04 §0 "Focus"). Colours come from
  theme tokens (04 §0). TabStack and MenuBar are reusable stack widgets (main D20).
- Contract per widget, the same as `../01-NITROSTACK.md` "Widget API contract":
  - state handle;
  - data per frame;
  - `ns_<widget>_handle(widget, const ns_event *, uint64_t now_ns, ns_<widget>_outcome *)`;
  - `ns_<widget>_draw(...)`;
  - options from a closed set;
  - headless tests and a gallery golden.
- Low-level drawing (quads, text runs, scissor, images) is public too, so apps can draw
  custom canvases such as the RE call graph.

## X11. Lisp: SBCL, ASDF, vendored dependencies, no network

- **SBCL only.** The code may use `sb-ext`, `sb-thread`, `sb-sys` and `sb-unix`.
  Portability is not a goal.
- **Build:** ASDF systems `nitroreverse` and `nitroreverse/tests`.
- **Dependencies:** exactly CFFI and its dependencies, alexandria, babel and
  trivial-features.
  - Copy them into `vendor/` from the Quicklisp dist versions present on this host
    (README "Prerequisites").
  - Record each source directory name and a sha256 of each copied tree in
    `vendor/VENDOR.md`.
  - Do not use the CFFI groveller (no C compiler at Lisp build time). Do not load
    `cffi-libffi` (X7 forbids structs by value).
- **No network and no `~/quicklisp` at build or test time.** `CL_SOURCE_REGISTRY` points
  only at the repo and its `vendor/`. L-1 verifies this with a temporary `HOME`.
- **JSON:** a small module of our own, written for the documented formats
  (`REVERSE_ENGINEERING.md` §Persistence, the control protocol). No JSON library.
- **Tests:** a small harness of our own (a test-definition macro, assertions, a runner
  that exits non-zero on failure). No test framework dependency.

## X12. Executable and foreign library loading

- **Build:** `make` builds `build/nitroreverse` with `sb-ext:save-lisp-and-die … :executable t`.
- **Library:** load `libnitrostack` **at startup, not at build time**, because a saved
  image would otherwise reopen a path baked in during the build. Resolution order:
  1. `$NITROSTACK_LIB`;
  2. `../nitrostack-experimental/build/libnitrostack.so` relative to the worktree, for
     development;
  3. later, a path beside the installed executable.
- **Float traps:** SBCL traps floating-point exceptions by default; SDL and GPU drivers
  can raise them. The frame thread runs foreign calls with traps masked
  (`sb-int:with-float-traps-masked`, or masked once for the whole loop). This is
  documented and tested, because the symptom is a random `FLOATING-POINT-INVALID-OPERATION`
  inside a driver.
- **Text to C:** pinned UTF-8 octet vectors, or foreign buffers. C never keeps a Lisp
  pointer beyond a call (X7 ownership).

## X13. Lisp threading: one writer

- The process main thread runs the frame loop and is the **only writer** of program state.
- Socket servers and analysis workers are `sb-thread` threads. They communicate through
  queues:
  - a socket request is parsed off-thread, queued, executed on the frame thread between
    frames, and its result sent back on the requesting connection;
  - workers send results back the same way.
- This is the design nitro already uses (SPSC rings, single writer), expressed in Lisp.

## X14. Two doors: agent socket and REPL socket

- Both are Unix sockets under `$XDG_RUNTIME_DIR/nitroreverse-lisp/` (directory 0700, sockets
  0600): `agent.sock` and `repl.sock`. There is **no TCP** by default.
- **`repl.sock`: full evaluation, for the user.** Optional Swank or Slynk only with an
  explicit `--swank PORT` (localhost), and only if the library is available on the system.
  It is never vendored and never on by default.
- **`agent.sock`: restricted evaluator.**
  - One s-expression per request, read with `*read-eval*` nil into a dedicated reader
    package.
  - Allowed: a call to an **exported verb** (X15), whose arguments are literal data
    (numbers, strings, keywords, characters, lists of these, quoted symbols) or nested
    allowed verb calls.
  - Rejected: `lambda`, special forms, macros, `function`/`#'`, `eval`, and any
    non-verb symbol in operator position.
  - `(batch FORM…)` runs several verb calls as **one** undo step.
  - Results are printed as readable data; errors come back as `(:error "message")`.
- **Why:** strings from hostile binaries end up in front of agents. A prompt-injected
  agent must not be able to run arbitrary code as the user (chat 2026-11-17). The verbs
  are the same functions as the UI's, so there is still no second API.
- **CLI:** `nitroreverse eval 'FORM'` sends FORM to `agent.sock` and prints the reply.

## X15. Verbs are the product API

- One function per user-visible action. Keybindings, menus, the agent socket and the JSON
  compatibility layer (L-10) all call the same verbs. No action exists only in the UI.
- Every mutating verb goes through the command layer and records an entry in the
  C-o/C-u, M-o/M-u timeline (the nitro rule "every RE operation where undo makes sense").
  An agent's 200 renames are one `batch`, undone with one C-o.
- A docstring is mandatory. `(help)` lists verbs; `(help 'verb)` describes one. Agents
  discover the API themselves.
- Verbs live in package `nitroreverse` and are exported. The agent reader package can see only
  those.

## X16. Coexistence with the Zig version during the experiment

- Same file formats and paths as D7. The registry, the hidden `.<binary>.nitro-re.json`
  files and r2ghidra auto-detection are all unchanged.
- **Read-only on project files until L-6 passes** (E7).
- The executable is called `nitroreverse`, but it is **not installed** until L-11. Its sockets
  live in `nitroreverse-lisp/`, so they never collide with the Zig version's socket.
- Running both versions on the same project at the same time is unsupported. Document
  this.

## X17. The L-2 gate decides whether the experiment continues

- Before any real porting, L-2 measures, with a realistically large heap:
  - GC pauses;
  - frame times during scripted scrolling;
  - the number of FFI calls per frame.

  It reports these to the user.
- **Guide (not a hard threshold, D16):** during interaction, GC pauses rarely exceed one
  frame, about 8 ms at 120 Hz, and scrolling shows no visible hitch.
- The user decides: continue, adjust (heap tuning, allocation discipline), or stop.
