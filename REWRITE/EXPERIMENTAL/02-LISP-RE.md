# EXPERIMENTAL 02: nitroreverse@experimental, the reverse-engineering program in Common Lisp

Read first: `README.md` (this folder), `00-DECISIONS.md` (X1–X17), the main plan's D7,
D16 and D17, and `~/Projects/nitroreverse/REVERSE_ENGINEERING.md` on `main`, which is the
behaviour spec for everything below.

## Mission

`nitroreverse` as a live SBCL image.
- **Verbs** (X15) are the single API: every action the UI offers is a documented function
  that keys, menus, the agent socket and the user's REPL all call.
- **An agent** connects to `agent.sock`, sends `(callers "main")` or
  `(batch (rename #x401020 "parse_header") (highlight "len"))`, and gets data back. It
  can do everything the UI can do, and nothing else (X14).
- **The user** gets the full REPL on `repl.sock`.
- **The look** comes from `libnitrostack` (C), with the same widgets as every other
  program (X10).

**Rules that carry over unchanged** from the Zig program (`REVERSE_ENGINEERING.md`):
1. Binary analysis never runs on the frame thread and never executes the target.
2. Every operation where undo makes sense joins the C-o/C-u (M-o/M-u) timeline. That
   covers marks, renames, type changes, layout and tab changes. Pure navigation stays as
   plain jumps; read-only actions are not recorded (§Jump history, lines 387–410).
3. Caching per D17. Revisits are served from a pane cache keyed by `(address, library)`
   and never re-run radare2 or Ghidra (§Jump history, `DEPENDENCIES.md` 233–238). Count
   runs and hits (verb `stats`).

**Responsiveness (D16):** never block the UI; analysis, tools and disk IO run on workers.

## Target layout (suggested; record changes in `GOAL.md`)

```
nitroreverse (branch experimental)
├── AGENTS.md  GOAL.md  PROGRESS.md  README.md  DEPENDENCIES.md  THIRD_PARTY.md  LICENSE
├── REVERSE_ENGINEERING.md      # behaviour spec; updated as the Lisp version reaches parity
├── Makefile                    # build/nitroreverse, test, oracle-parity
├── nitroreverse.asd                # systems nitroreverse, nitroreverse/tests
├── NITROSTACK_REV              # pinned nitrostack@experimental commit (D4 rule, other branch)
├── src/
│   ├── package.lisp            # package nitroreverse (exported verbs), nitroreverse.agent-reader
│   ├── ffi.lisp                # CFFI definitions for include/nitrostack.h; library loading (X12)
│   ├── loop.lisp               # frame loop, queues, float traps (X12, X13)
│   ├── verbs.lisp              # verb definitions, the command layer, undo timeline
│   ├── agent.lisp  repl.lisp   # sockets (X14)
│   ├── json.lisp               # own JSON (X11)
│   ├── model.lisp  analysis.lisp  decompile.lisp  persistence.lisp  mirror.lisp
│   ├── callgraph.lisp  callview.lisp  dataflow.lisp
│   └── ui/                     # project menu, sidebar, panes, overlays, keymap
├── tests/
│   ├── harness.lisp  test-*.lisp
│   ├── parity/                 # oracle comparison runner and normalizers
│   └── fixtures/src/           # demo.c demo_cpp.cpp demo_linked.c libfixture.c (from main)
├── tools/                      # build-fixtures.sh, check-stack.sh
└── vendor/                     # cffi alexandria babel trivial-features + VENDOR.md (X11)
```

## Reference code (`git show main:<path>` in nitroreverse; lines at SOURCE)

| Lisp area | Zig reference |
|---|---|
| model: nm/objdump/readelf parsing, symbols, jump history | `src/model.zig` (2412) |
| workers: binutils capture, per-symbol disassembly, r2/Ghidra, xrefs, metadata writer | `src/analysis.zig` (1671) |
| call graph | `src/callgraph.zig` (401) |
| call-chain / value-trace canvas | `src/callview.zig` (1730) |
| value traces (x86-64 decoder, taint, R/W flow graph) | `src/dataflow.zig` (2416) |
| registry, overlays, atomic writes, socket path | `src/projects.zig` (623), `src/preferences.zig` (126) |
| control protocol | `src/control.zig` (464), `src/cli.zig` (681) |
| agent mirror | `src/mirror.zig` (165) |
| UI and every interaction | `src/ui.zig` (7749) |
| fixture tests | `src/fixture_tests.zig` (103), `src/test_support.zig` (129) |

## Verbs: the initial vocabulary

This is the agent and REPL API. Each verb has a docstring and is listed by `(help)`.
Mutating verbs record undo (rule 2). Targets accept a name, an address integer
(`#x401020`), or `(:library "libc.so.6" :address #x…)`.

| Verb | Does | Today in the Zig version |
|---|---|---|
| `(projects)` | list known projects | `nitro re projects` |
| `(open path)` | open a binary | `nitro re open PATH`, project menu |
| `(status)` | project, analysis state, current view | `nitro re status` |
| `(view)` | what the window shows: tab, function, C line, call tree | `nitro re view` |
| `(symbols &key filter library)` | symbol list | `nitro re symbols [FILTER]`, sidebar |
| `(libraries)`, `(strings &key filter)` | linked libraries; strings | sidebar tabs |
| `(goto target)` | jump (recorded in jump history) | `nitro re goto`, Enter/click |
| `(back)`, `(forward)` | history, with mark/rename undo first | C-o / M-o, C-u / M-u |
| `(disassembly target)` | instruction list | `nitro re disassembly` |
| `(decompile target)` | complete Ghidra C | `nitro re decompile` |
| `(xrefs target)`, `(callers target)`, `(callees target)` | references | `x`, call graph |
| `(rename target name)` | function or global rename | `nitro re rename`, context menu |
| `(rename-var function old new)` | local or parameter rename | `nitro re rename-var` |
| `(retype function original new)` | type-spelling overlay | context menu "Change type" |
| `(highlight word &key color)`, `(unhighlight word)`, `(clear-highlights)` | word marks | `h`, `H` |
| `(callgraph target &key up down open)` | call tree as data; optional tab | `nitro re callgraph`, `c` |
| `(trace target &key arg ret const depth open)` | value trace | `nitro re trace`, `t` |
| `(batch form…)` | several verbs, one undo step | `nitro re rename-batch` |
| `(help &optional verb)`, `(verbs)` | discovery | new |
| `(stats)` | cache runs and hits, worker queue, GC and frame stats | new (D17 visibility) |

## Goals

Each goal ends with: log in `PROGRESS.md`, commit, `git push origin experimental`, then
tick the box in `~/nitro/REWRITE/EXPERIMENTAL/README.md`.

### L-0. Branch, clean slate, oracle, documents

1. R-A1 done. Create the worktree (E9):
   `git -C ~/Projects/nitroreverse worktree add -b experimental ~/Projects/nitroreverse-experimental main`.
   Work only in `~/Projects/nitroreverse-experimental`.
2. One commit deleting `src/*.zig` and `src/compat/`. A second, move-only commit moving
   `src/testdata/` to `tests/fixtures/src/`. Then adapt `tools/build-fixtures.sh`:
   - line 10: the source path becomes `$script_dir/../tests/fixtures/src`;
   - the branch needs no Zig, so replace the `ZIG_EXE` argument and the `zig cc` /
     `zig c++` calls (lines 7, 20–21) with `CC` / `CXX`, defaulting to `cc` / `c++`.

   Fixtures built with gcc differ in bytes from the oracle's zig-cc fixtures. That is
   fine as long as parity always runs both programs on the **same** files.
3. Build the oracle per X2, and record its sha256.
4. Documents:
   - **`AGENTS.md`:**
     - main rules 1–6 and 8–11 adapted to branch `experimental`;
     - rule 7 = the D16 responsiveness rule; rule 12 = D17 caching;
     - E1–E8, the three RE rules above, X13 (one writer), X14 (two doors), X15 (verbs);
     - commands; layout.
   - **`GOAL.md`:** vision, decisions, the verb table, L-1…L-11 as unchecked items.
   - **`README.md`**, **`DEPENDENCIES.md`** (SBCL, a C compiler for fixtures, binutils,
     radare2 + r2ghidra, the sibling worktree `../nitrostack-experimental`), **`PROGRESS.md`**
     (fresh).
5. `git push -u origin experimental`.

### L-1. SBCL project skeleton, vendored dependencies, executable, tests

1. Copy `cffi`, `alexandria`, `babel` and `trivial-features` from
   `~/quicklisp/dists/quicklisp/software/` into `vendor/`. Record each directory name
   and a sha256 of the copied tree in `vendor/VENDOR.md`, and their licences in
   `THIRD_PARTY.md`.
2. `nitroreverse.asd` with `nitroreverse` and `nitroreverse/tests`.
3. `Makefile`:
   - `make` → `build/nitroreverse`, an SBCL executable via `save-lisp-and-die`, with
     `CL_SOURCE_REGISTRY` limited to the repo and `vendor/`;
   - `make test`;
   - `make repl`, a development image with everything loaded.
4. Test harness (X11). The first tests cover the harness itself and the JSON module's
   round trip.
5. **Verify:** `HOME=$(mktemp -d) make && make test` succeeds, so nothing uses
   `~/quicklisp` or the network. `build/nitroreverse --version` prints. Startup time of the
   executable is recorded.

### L-2. FFI to the C stack and the decision gate (needs C-3)

1. `ffi.lisp`: CFFI definitions for the `ns_` API, written from `include/nitrostack.h`
   (no groveller). Load the library at startup (X12). Mask float traps on the frame
   thread (X12). Check `ns_api_version`.
2. `loop.lisp`: the frame loop on the main thread (X8, X13). Open the window
   (`app_id` "nitroreverse"), draw text and quads, honour `--frames`, `--capture` and
   `--window` through `ns_args_parse`.
3. **Spike measurements**, with routed smoke windows:
   - **Heap:** build a synthetic heap the size of a large real binary: about 1M symbol
     records, 50k cached disassembly lines, and a few MB of decompiled C strings. Record
     the heap size.
   - **Scrolling:** script a scroll over a 100k-row list drawn with the stack's
     low-level text API. Record frame p50/p99 from `ns_app_stats`.
   - **GC pauses:** log every collection (`sb-ext:*after-gc-hooks*` with the real-time
     delta) during the scroll, and during a forced allocation burst like a big analysis
     result arriving. Record the distribution and the maximum.
   - **FFI calls per frame**, and the time spent in them.
   - **Idle CPU** with the window open and static.
4. **Gate (X17):** write the numbers into `PROGRESS.md` and **stop**. Tell the user what
   you measured, the guide from X17, and options if pauses are visible: smaller nursery
   (`bytes-consed-between-gcs`), allocation discipline in the loop, or moving data into
   foreign memory. Continue only on the user's decision, and record it.

### L-3. Core: frame-thread rule, verbs, undo timeline, sockets

1. Queues: socket and worker threads enqueue; the frame thread executes between frames
   and replies (X13). Add a test that a verb called from another thread runs on the
   frame thread.
2. **`define-verb`:** registers the function, docstring, whether it mutates, and its
   undo inverse. **Command layer:** a mutating verb records a timeline entry following
   the `MarkEdit` pattern (`ui.zig`; `REVERSE_ENGINEERING.md` 404–408). **`batch`** forms
   one entry.
3. **`agent.sock`:** the restricted evaluator per X14. Add tests that each rejected class
   (lambda, `#.`, special forms, non-verb operators, `function`) is refused and that
   allowed nesting works.
4. **`repl.sock`:** full evaluation; output and conditions are returned. Optional
   `--swank`.
5. **`nitroreverse eval 'FORM'`:** the client. Measure its round-trip time, which includes
   executable startup.
6. Initial verbs: `help`, `verbs`, `stats`, `status`.

### L-4. Model and binutils analysis, with parity

1. Port the model and the binutils parts of the analysis worker: `nm` / `nm -D`,
   `objdump -d -M intel`, `readelf`, `strings`, stripped-binary recovery, function
   extents. Tools run on worker threads via `sb-ext:run-program`, with a 30 s bound
   (`REVERSE_ENGINEERING.md` §Limits).
2. Verbs: `open`, `symbols`, `libraries`, `strings`, `goto`, `disassembly`, `back`,
   `forward`, `view`.
3. **Parity harness** (`tests/parity/`):
   - for each fixture built by `tools/build-fixtures.sh build/fixtures`, run the
     oracle's `nitro re symbols` / `disassembly` JSON and the Lisp verbs on that same
     file;
   - normalize both (ordering, field names) and compare;
   - list every difference as fixed or deliberate.
4. **Caching (D17):** a per-symbol disassembly cache with a size bound, plus counters.
   Test that a revisit does not re-run `objdump`.

### L-5. Decompiler worker and pane cache

- r2/r2ghidra request: `aa` then `pdgj`, with a 120 s bound, on the worker, never the
  frame thread (`DEPENDENCIES.md` 202–238). Keep the auto-detection of
  `~/.local/share/nitro/r2ghidra`, and the explicit `SLEIGHHOME` / `R2_LIBR_PLUGINS`
  precedence.
- **Pane cache** keyed by `(address, library)`, 8 entries as today. Test with counters
  that back/forward never re-runs r2.
- Verbs `decompile` and `xrefs` (radare2 `axtj`). Parity with the oracle's
  `nitro re decompile main` JSON on `demo_debug`.

### L-6. Persistence: the same files, with round-trip parity

- Implement the formats exactly as `REVERSE_ENGINEERING.md` §Persistence (576–622):
  - the registry `…/nitro/re/projects/<sha256>.json` and the hidden
    `.<basename>.nitro-re.json`;
  - metadata v3 (`addresses`, `variables`, `types`, `highlights`, legacy `renames`);
  - sorted entries, 64 MiB cap;
  - v1/v2 migration;
  - an unreadable file is never overwritten;
  - atomic temp + fsync + rename on a writer thread, coalesced per path, drained on
    shutdown.
- **Round-trip test:**
  1. the oracle writes a project with renames, variables, types and highlights;
  2. Lisp reads it, writes it back, and the bytes are identical (or the difference is
     explained);
  3. the oracle reads Lisp's file and shows the same names.
- Only after this passes may the Lisp version write real project files (E7, X16).

### L-7. Renames, types, highlights, agent mirror

- Verbs `rename`, `rename-var`, `retype`, `highlight`, `unhighlight`, `clear-highlights`,
  `batch`. All are undoable on the timeline.
- Port the agent mirror (`mirror.zig`): `names.tsv` (editable, live), `functions.tsv`,
  `callgraph.txt`, `view.txt`, `c/0x<addr>.c` (nitro AGENTS 141–143). It is an adapter
  over the verbs, not a second implementation.
- Parity: the same rename sequence through the oracle's CLI and through Lisp verbs
  produces the same project file and the same decompiled text.

### L-8. UI on stack widgets (needs C-6, C-7)

Rebuild the surface from `REVERSE_ENGINEERING.md` "What works" with nitrostack widgets.
Behaviour follows `../04-WIDGETS.md`, including its "Changes vs today: RE" lists:
- project menu;
- symbol sidebar (TreeView with filter field, Symbols/Strings tabs);
- assembly and C panes (CodeView);
- tabs: a TabStack with Assembly as the `home` tab; call-chain and trace tabs stack
  behind it (D20);
- context menus, rename/type (TextField), confirms (ConfirmDialog);
- pane focus follows the pointer (D19), so `x`, `d`, `h`, `c`, `t` act on the hovered pane;
- toasts and status (W-9 split);
- splits, zoom;
- jump keys C-o/C-u, M-o/M-u; `x`, `d`, `h`, `H`, `c`, `t`.

**The keymap maps keys to verbs**: no logic lives in key handlers.

**Verify:** scripted smokes with captures for each scene of the Zig verification
(`REVERSE_ENGINEERING.md` 732–759). Compare with oracle captures. The expected
differences are only those 04-WIDGETS predicts.

### L-9. Call graph, call-chain canvas, value traces

- Port `callgraph.zig` (direct, tail and GOT-indirect calls; the 256 MiB objdump
  refusal) and `callview.zig`. The canvas is drawn with the stack's low-level API,
  springs and camera.
- Port `dataflow.zig`: the x86-64 operand decoder, basic blocks, stack/constant-address
  pass, call arity, forward/backward taint, the flow graph with R/W access. This is the
  largest pure-logic port. Reuse the Zig tests as test cases; translate their inputs and
  expected outputs.
- Verbs `callgraph`, `trace`, `callers`, `callees`. Parity with the oracle's
  `nitro re callgraph` / `trace` JSON on the fixtures.

### L-10. Compatibility adapters and the full parity run

- Re-implement the JSON-lines control protocol (`control.zig`, `cli.zig`) **as an
  adapter over the verbs**, on its own socket under `nitroreverse-lisp/`. Then existing
  agent workflows, and every `nitro re …` CLI command (as `nitroreverse …`), work against the
  Lisp version.
- Run the whole parity suite against the oracle and write a report: verbs, outputs,
  captures, timings and D17 counters. Note any remaining differences.

### L-11. The user decides

Present the report: parity, the L-2 numbers re-measured on the full program, and what is
better or worse. **The user decides** whether the Lisp version replaces the Zig one.

- **If yes:**
  - merge `experimental` into `main` in nitroreverse, with the Zig sources removed;
  - socket defaults move from `nitroreverse-lisp/` to the documented paths;
  - install `nitroreverse`;
  - update `REVERSE_ENGINEERING.md` and the main REWRITE board.
- **If no:** the branch stays as it is, and the reasons go into its `GOAL.md`.
