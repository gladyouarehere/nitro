# Reverse-engineering mode (prototype)

**Status:** proof of concept on branch `feature/reverse-engineering`. The surface is a
separate view loop, not a rewrite of the editor; ordinary editing (`nitro run`, `nitro PATH`)
is unchanged.

**One sentence:** open an executable or shared library, browse its functions and linked
libraries, read targeted disassembly, and let an external agent rename symbols or jump the
view live over a JSON-lines socket.

## Entry points

```sh
nitro                               # this branch's default: RE project menu
nitro run                           # ordinary editor (edit a file, restore the directory session)
nitro re                            # the same RE project menu
nitro re --project PATH             # open a binary immediately
nitro re --project PATH --frames 300 --capture re.png --window 1280x800
```

Plain `nitro` is the branch's default surface on purpose: the prototype should boot where
the demonstration starts. Because that replaces the editor's historical bare-launch
behavior, review it before merging the branch into `main`; `nitro run` is the escape hatch.
`nitro re` starts on the project menu, not on the last project.

## What works

### Project menu

- Existing projects come from `${XDG_CONFIG_HOME:-~/.config}/nitro/re/projects/*.json`.
- `+ Open / new project` opens the same fuzzy picker used by M-q. The picker is usable
  with keyboard and mouse:
  - type to filter; Up/Down or Ctrl-P/Ctrl-N move; Enter opens;
  - click selects, double-click (or a second click on the selected row) opens;
  - wheel scrolls the visible list;
  - the project picker also lists the saved project entries, so M-q itself returns here.
- Choosing the action switches to the file picker. It scans the current directory in the
  background (the existing `picker.FileScan`), appends bounded chunks, filters as you type,
  and accepts a typed path when nothing matches. A single click selects; double-click or
  Enter opens the binary.
- A new project is created on first open. The project name is the binary's basename.

### Symbol sidebar

- Application function symbols are listed in address order with their addresses.
- The bottom edge keeps a pinned **Linked libraries (N)** row, independent of how far the
  function list scrolls; clicking it opens the library group and scrolls to it. Each library
  is a collapsible folder (`▸`/`▾`), and its exported functions are leaves. This is the
  prototype's expansion of the existing collapsible tree idea rather than a second widget
  framework.
- Symbols come from binutils:
  - `nm -S -n -C --defined-only` for the analysed file;
  - `objdump -d -C --no-show-raw-insn` function headers only when nm has no symbols
    (stripped executable/object);
  - `readelf -d` for NEEDED sonames and `ldconfig -p` to resolve them to paths, then
    `nm -D -S -n -C --defined-only` for each library's exported functions. The analysed
    binary is never executed (no `ldd`).
- All analysis runs on a worker thread. The frame thread only receives owned results.
  `max_symbols = 200,000`, `max_libraries = 64`, and `max_library_symbols = 4,000` bound a
  pathological input; a truncated view is reported by the counts, not silently pretended.

### Assembly pane

- Selecting a function requests a targeted objdump range on the analysis worker:
  `objdump -d -C --no-show-raw-insn --start-address=... --stop-address=...`.
  No full instruction materialisation is retained, which keeps a large debug binary
  responsive and makes the same path work for a shared library.
- Addresses and instruction text are drawn in the centre pane. Wheel, PageUp/PageDown,
  Home/End scroll it.
- Clicking a function or library function in the sidebar jumps to its first instruction.
  Goto identifiers and `0x...` addresses are accepted by the agent CLI.

### Jump history

- `C-o` and `M-o` go back; `C-u` and `M-u` go forward. This surface assigns those existing
  editor chords a jump-list meaning; the editor's key table already emits
  `terminal_control 15/21` and `buffer_history_previous` / `run_last_shell_command`, which
  `jumpActionFor` maps here.
- A history entry stores raw symbol name, address and library index, so a later rename
  updates the label without breaking the jump target. Forward history is truncated by a
  new jump, like a browser or vim jumplist.
- History is session-only.

## Agent / external CLI control

The running surface listens on a Unix-domain socket:

|Environment|Path|
|---|---|
|default|`$XDG_RUNTIME_DIR/nitro-re.sock` (`/run/user/<uid>/nitro-re.sock`)|
|`NITRO_RE_SOCKET`|that exact path|
|`--control PATH`|that exact path for this instance|
|missing XDG runtime|`/tmp/nitro-re-<uid>.sock`|

The socket is created `0600`; the `/tmp` fallback therefore does not expose control to
other users. There is no authentication beyond filesystem permissions — treat the socket
as equivalent to editing commands. Only one window may own the default path; a second
instance reports the control socket as unavailable and remains usable.

Protocol: one JSON object per line, one JSON reply per line. A reply is written **after** the
command is applied on the frame thread, so a successful `rename`/`goto` reply means the next
presented frame already shows the change. `open` starts analysis asynchronously and replies
with `analyzing: true`; poll `status` or `symbols` until `analyzing` is false.

### Commands

```json
{"cmd":"status"}
{"cmd":"open","path":"/absolute/or/relative/binary"}
{"cmd":"symbols","filter":"packet"}
{"cmd":"libraries"}
{"cmd":"goto","symbol":"sub_401000"}
{"cmd":"goto","address":"0x401000"}
{"cmd":"rename","symbol":"sub_401000","name":"inspect_packet"}
```

- `status` → mode, project name/binary, `analyzing`, app symbol count, library count,
  current selected symbol.
- `open` → resolves against the editor process' working directory; a missing project entry
  is created automatically.
- `symbols` → up to 200 application symbols first, then library exports; `name`, `raw`
  and `address` are included. Filter matches display or raw names. `libraries` lists each
  linked library, its resolved path, and how many exports were indexed.
- `goto` → name, raw name, plain versioned name (`printf` matches
  `printf@@GLIBC_2.2.5`), or an address/address inside a symbol's extent.
- `rename` → updates every alias with that raw name, redraws the sidebar immediately,
  relabels the assembly header if it is the current symbol, and persists the overlay.

### CLI wrappers

```sh
nitro re projects
nitro re open ./target
nitro re status
nitro re symbols packet
nitro re goto sub_401000
nitro re rename sub_401000 inspect_packet
nitro re ctl '{"cmd":"status"}'
```

All output is JSON (except the usage text), so an agent can pipe it directly. `projects`
works without a running window; the rest require one and report
`no running reverse-engineering window` otherwise.

Safe rename example for an agent:

```sh
nitro re status
nitro re symbols parse
nitro re rename parse parse_header_v2
nitro re goto parse_header_v2
```

The user sees the sidebar label change and the assembly pane navigate without restarting or
saving/reloading the binary.

## Persistence

- One JSON file per binary, keyed by SHA-256 of the absolute binary path:
  `.../nitro/re/projects/<sha256>.json`.
- Contents: version, display name, absolute binary path, rename overlay (`raw` → display).
  Symbol data is always re-derived on open; an executable changing on disk cannot be shown
  through a stale parse.
- Rename writes happen on the analysis worker (atomic temp + fsync + rename), not on the
  frame thread. A new project is persisted at open.
- No instruction edits, comments, or history are persisted in this prototype. There is no
  autosave of decompiler state because there is no decompiler state yet.

## Architecture / files

|File|Role|
|---|---|
|`src/reverse/model.zig`|Owned symbol/library/assembly model, nm/objdump/readelf parsers, renames, jump history|
|`src/reverse/analysis.zig`|Worker thread: binutils capture, nm/objdump header fallback, per-symbol disassembly, metadata writes|
|`src/reverse/projects.zig`|XDG project registry, atomic metadata save, socket path|
|`src/reverse/control.zig`|Unix socket accept loop, SPSC command/reply handoff, blocking CLI client|
|`src/reverse/ui.zig`|Project menu, mouse+keyboard picker, symbol sidebar, assembly pane, jump keys, control dispatch|
|`src/reverse/cli.zig`|`nitro re` window options, CLI wrappers, project listing|
|`src/reverse/root.zig`|Test aggregator and public imports|

Reused unchanged: `platform/sdl.zig` (plus a `logicalSize()` accessor), `gpu/root.zig`,
`ui/batcher.zig`, `text/outline.zig`, `text/shape.zig`, `editor/picker.zig` (picker model,
fuzzy ranking, background `FileScan`), `core/spsc.zig`, and the bundled/default font path.

The RE surface uses a fixed sidebar/assembly split for the prototype, not the editor's
`panes.PaneTree`. That is deliberate: adding new pane payload kinds would touch the
17k-line editor runner and its session schema for a two-pane screen. The next merge can
promote these fixed regions to pane leaves once the interaction set is stable.

## Limits and next steps

- **No decompiler yet.** Ghidra headless, rizin/radare2, Binary Ninja, or an owned lifter
  can replace/augment the analysis worker behind the same model. Keep it out of the frame
  loop and keep the disassembly request targeted.
- **No xrefs, strings, data symbols, sections, types, or call graph.** Only text/function
  symbols are listed.
- **No relocations/base address adjustment.** libc symbols show their link-time addresses;
  ASLR slide is not applied to labels.
- **Stripped library fallback is limited.** `nm -D` is the library path; a library with no
  dynamic function symbols appears as an empty folder.
- **Function extents are heuristics** for objdump-only binaries (next header, or 0x400 for
  the last). nm sizes are used when present.
- **No rename undo.** Rename again or edit the project JSON (symbols are re-derived; raw
  names in the overlay are authoritative).
- **No idle-frame fingerprint.** The surface presents at roughly 60 Hz while open. Input
  arrives immediately through SDL's wake path, but an untouched window still burns frames.
- **Single default socket.** Use `--control PATH`/`NITRO_RE_SOCKET` for isolated instances.
- **No analysis cancellation.** A worker tool call is bounded at 30 seconds, but closing the
  window waits for an in-flight analysis request to finish.
- **No automatic reopen of the last project.** The menu is the default page; this is a
  deliberate prototype choice, not session restoration.

## Verification performed

```sh
# unit tests: 713 pass, 31 environment/platform skips
zig build test -Dsystem-install=false --summary all

# real optimized/debug Vulkan window, with the documented Hyprland smoke rule
./zig-out/bin/nitro re --project ./zig-out/bin/nitro \
  --frames 180 --capture /tmp/re-final.png --capture-frame 150 --window 1280x800
# exit 0, capture 2560x1600, 17,970 app symbols, 3 linked libraries,
# persisted rename agent_main visible after restart

# live agent path while the window is running
./zig-out/bin/nitro re status
./zig-out/bin/nitro re rename main agent_main
./zig-out/bin/nitro re goto printf       # library target, lazy libc disassembly
./zig-out/bin/nitro re open ./zig-out/bin/nitro  # menu -> project live
```

The captured frames confirm: project menu and existing-project row; symbol list with
addresses; pinned linked-libraries group; assembly header/instructions; libc disassembly
with a `libc` tag; status/footer hints.
